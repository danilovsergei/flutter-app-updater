import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef LanInterfaceAddress = ({String name, String address});
typedef LanSubnet = ({String prefix, String selfAddress});

/// Discovered LAN proxy descriptor returned by [discoverLanProxy].
class LanProxyCandidate {
  final String host;
  final int httpPort;
  final String? instanceId;
  final String? hostname;
  final String? platform;
  final bool hasUpdates;
  final Map<String, dynamic> rawPayload;

  const LanProxyCandidate({
    required this.host,
    required this.httpPort,
    this.instanceId,
    this.hostname,
    this.platform,
    this.hasUpdates = false,
    this.rawPayload = const {},
  });

  String get baseUrl {
    final formattedHost = host.contains(':') && !host.startsWith('[')
        ? '[$host]'
        : host;
    return 'http://$formattedHost:$httpPort';
  }
}

/// Protocol parameters for passive UDP LAN proxy discovery.
class LanDiscoveryConfig {
  final int udpPort;
  final String pingMessage;
  final String expectedServiceName;
  final int defaultHttpPort;
  final bool excludeLoopback;

  const LanDiscoveryConfig({
    required this.udpPort,
    required this.pingMessage,
    required this.expectedServiceName,
    this.defaultHttpPort = 8080,
    this.excludeLoopback = true,
  });
}

const int _maxFallbackSubnets = 2;
final RegExp _virtualInterfaceRegex = RegExp(
  r'^(lo|tun|tap|wg|ppp|utun|docker|br-|veth|virbr|cni|flannel|tailscale|zt)',
  caseSensitive: false,
);

int? _rfc1918Priority(List<int> octets) {
  if (octets.length != 4) return null;
  if (octets[0] == 192 && octets[1] == 168) return 0;
  if (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) return 1;
  if (octets[0] == 10) return 2;
  return null;
}

/// Returns true when [host] matches loopback or any local interface address in [localIps].
bool isLocalSelfHost(String? host, Set<String> localIps) {
  final normalized = host?.trim().toLowerCase() ?? '';
  if (normalized.isEmpty) return false;
  final unbracketed = (normalized.startsWith('[') && normalized.endsWith(']'))
      ? normalized.substring(1, normalized.length - 1)
      : normalized;
  return localIps.contains(unbracketed);
}

/// Filters IPv4 interface addresses down to deduplicated private physical LAN `/24`
/// subnets (skipping loopback, link-local, public IPs, and VPN/container tunnels).
List<LanSubnet> selectLanIpv4Subnets(List<LanInterfaceAddress> interfaces) {
  final ranked = <({int priority, String prefix, String selfAddress})>[];
  final seenPrefixes = <String>{};
  for (final iface in interfaces) {
    if (_virtualInterfaceRegex.hasMatch(iface.name)) continue;
    final parts = iface.address.split('.');
    if (parts.length != 4) continue;
    final octets = parts.map(int.tryParse).toList();
    if (octets.any((o) => o == null || o < 0 || o > 255)) continue;
    final values = octets.cast<int>();
    final priority = _rfc1918Priority(values);
    if (priority == null) continue;
    final prefix = '${values[0]}.${values[1]}.${values[2]}';
    if (seenPrefixes.add(prefix)) {
      ranked.add((
        priority: priority,
        prefix: prefix,
        selfAddress: iface.address,
      ));
    }
  }
  ranked.sort((a, b) => a.priority.compareTo(b.priority));
  return ranked
      .take(_maxFallbackSubnets)
      .map((e) => (prefix: e.prefix, selfAddress: e.selfAddress))
      .toList();
}

int _proxyPriorityScore(LanProxyCandidate candidate) {
  if (candidate.hasUpdates) return 3;
  final platform = candidate.platform?.trim().toLowerCase();
  if (platform != null && platform.isNotEmpty && platform != 'android') {
    return 2;
  }
  if (platform == null || platform.isEmpty) return 1;
  return 0;
}

/// Excludes self-device addresses and prefers update-hosting / non-Android desktop servers.
LanProxyCandidate? selectBestLanProxyCandidate(
  List<LanProxyCandidate> candidates, {
  required Set<String> localIps,
}) {
  final remote = candidates
      .where((c) => !isLocalSelfHost(c.host, localIps))
      .toList();
  if (remote.isEmpty) return null;

  var best = remote.first;
  var bestScore = _proxyPriorityScore(best);
  for (var i = 1; i < remote.length; i++) {
    final candidate = remote[i];
    final candidateScore = _proxyPriorityScore(candidate);
    if (candidateScore > bestScore) {
      best = candidate;
      bestScore = candidateScore;
    }
  }
  return best;
}

Future<Set<String>> _defaultLocalIpv4Addresses() async {
  final ips = <String>{'127.0.0.1', 'localhost', '::1'};
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        ips.add(addr.address.toLowerCase());
      }
    }
  } catch (_) {
    // Proceeding with loopback-only self filter if interface listing fails.
  }
  return ips;
}

/// Passively probes the LAN for a proxy server via UDP broadcast with directed
/// subnet broadcast and `/24` unicast fallback.
Future<LanProxyCandidate?> discoverLanProxy(
  LanDiscoveryConfig config, {
  Duration timeout = const Duration(seconds: 2),
  Duration fallbackDelay = const Duration(milliseconds: 250),
  Duration broadcastGrace = const Duration(milliseconds: 150),
  InternetAddress? discoveryAddressOverride,
  int? udpPortOverride,
  Future<Set<String>> Function()? localIpsProvider,
  void Function(String message)? log,
}) async {
  RawDatagramSocket? socket;
  StreamSubscription<RawSocketEvent>? sub;
  Timer? graceTimer;
  Timer? timeoutTimer;
  Timer? fallbackTimer;
  var closed = false;
  var fallbackStarted = false;
  final targetPort = udpPortOverride ?? config.udpPort;

  try {
    final localIps = localIpsProvider != null
        ? await localIpsProvider()
        : (config.excludeLoopback
              ? await _defaultLocalIpv4Addresses()
              : <String>{});
    socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.broadcastEnabled = true;

    final completer = Completer<bool>();
    final pingBytes = utf8.encode(config.pingMessage);
    final candidates = <LanProxyCandidate>[];
    final seenHosts = <String>{};

    bool trySend(InternetAddress address) {
      if (closed || completer.isCompleted) return false;
      try {
        socket!.send(pingBytes, address, targetPort);
        return true;
      } catch (_) {
        // Per-target send failures (e.g. EPERM on broadcast) are handled by fallback.
        return false;
      }
    }

    Future<bool> runSubnetFallback() async {
      if (fallbackStarted || closed || completer.isCompleted) return false;
      fallbackStarted = true;
      final interfaces = <LanInterfaceAddress>[];
      try {
        final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        );
        for (final iface in ifaces) {
          for (final addr in iface.addresses) {
            interfaces.add((name: iface.name, address: addr.address));
          }
        }
      } catch (e) {
        log?.call('[UPDATER] UDP discovery interface list failed: $e');
      }
      final subnets = selectLanIpv4Subnets(interfaces);
      var sentBroadcast = false;
      for (final subnet in subnets) {
        if (closed || completer.isCompleted) return sentBroadcast;
        if (trySend(InternetAddress('${subnet.prefix}.255'))) {
          sentBroadcast = true;
        }
      }
      // Wait briefly for directed broadcast replies before sending unicast sweeps.
      if (sentBroadcast && !closed && !completer.isCompleted) {
        await Future<void>.delayed(broadcastGrace);
        if (closed || completer.isCompleted) return true;
      }
      var sentAny = sentBroadcast;
      for (final subnet in subnets) {
        for (var host = 1; host <= 254; host++) {
          if (closed || completer.isCompleted) return sentAny;
          final target = '${subnet.prefix}.$host';
          if (target == subnet.selfAddress) continue;
          if (trySend(InternetAddress(target))) sentAny = true;
        }
      }
      return sentAny;
    }

    // Attach onError before send() so async socket errors (e.g. Android EPERM)
    // never escape unhandled and can trigger or continue subnet fallback safely.
    sub = socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        while (!completer.isCompleted) {
          final datagram = socket?.receive();
          if (datagram == null) break;
          try {
            final decoded = jsonDecode(utf8.decode(datagram.data));
            if (decoded is! Map<String, dynamic>) continue;
            if (decoded['service'] != config.expectedServiceName) continue;

            final host =
                (discoveryAddressOverride != null
                    ? decoded['host_override']?.toString()
                    : null) ??
                datagram.address.address;
            if (config.excludeLoopback && isLocalSelfHost(host, localIps)) {
              continue;
            }

            final rawPort = decoded['http_port'];
            final parsedPort = rawPort is num
                ? rawPort.toInt()
                : config.defaultHttpPort;
            final httpPort = (parsedPort >= 1 && parsedPort <= 65535)
                ? parsedPort
                : config.defaultHttpPort;

            final candidate = LanProxyCandidate(
              host: host,
              httpPort: httpPort,
              instanceId: decoded['instance_id']?.toString(),
              hostname: decoded['hostname']?.toString(),
              platform: decoded['platform']?.toString(),
              hasUpdates: decoded['has_updates'] == true,
              rawPayload: decoded,
            );
            if (seenHosts.add(host)) {
              candidates.add(candidate);
            }

            if (_proxyPriorityScore(candidate) >= 2) {
              graceTimer?.cancel();
              if (!completer.isCompleted) {
                completer.complete(true);
              }
            } else {
              graceTimer ??= Timer(const Duration(milliseconds: 350), () {
                if (!completer.isCompleted) {
                  completer.complete(candidates.isNotEmpty);
                }
              });
            }
          } catch (_) {
            // Ignore malformed or unrelated UDP datagrams on the LAN.
          }
        }
      },
      onError: (Object error, StackTrace _) {
        log?.call('[UPDATER] UDP discovery socket error: $error');
        if (discoveryAddressOverride == null && !closed) {
          if (!fallbackStarted) {
            unawaited(
              runSubnetFallback().catchError((Object e) {
                log?.call('[UPDATER] UDP discovery fallback failed: $e');
                return false;
              }),
            );
          }
          // Per-target errors during subnet sweep must not abort remaining probes.
          return;
        }
        if (!completer.isCompleted) {
          completer.complete(candidates.isNotEmpty);
        }
      },
      cancelOnError: false,
    );

    final initialTarget =
        discoveryAddressOverride ?? InternetAddress('255.255.255.255');
    final initialSent = trySend(initialTarget);
    if (!initialSent) {
      if (discoveryAddressOverride != null) return null;
      final fallbackSent = await runSubnetFallback();
      if (!fallbackSent && !completer.isCompleted) return null;
    } else if (discoveryAddressOverride == null &&
        !completer.isCompleted &&
        timeout > fallbackDelay) {
      fallbackTimer = Timer(fallbackDelay, () {
        unawaited(
          runSubnetFallback().catchError((Object e) {
            log?.call('[UPDATER] UDP discovery fallback failed: $e');
            return false;
          }),
        );
      });
    }

    timeoutTimer = Timer(timeout, () {
      graceTimer?.cancel();
      if (!completer.isCompleted) {
        completer.complete(candidates.isNotEmpty);
      }
    });

    final anyFound = await completer.future;
    if (!anyFound) return null;
    return selectBestLanProxyCandidate(candidates, localIps: localIps);
  } catch (e) {
    log?.call('[UPDATER] UDP discovery failed: $e');
    return null;
  } finally {
    closed = true;
    fallbackTimer?.cancel();
    graceTimer?.cancel();
    timeoutTimer?.cancel();
    await sub?.cancel();
    socket?.close();
  }
}
