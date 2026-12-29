import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_updater/flutter_app_updater.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LAN Discovery', () {
    test(
      'selectLanIpv4Subnets filters virtual/public interfaces, prioritizes RFC1918, and caps at 2',
      () {
        final subnets = selectLanIpv4Subnets([
          (name: 'lo', address: '127.0.0.1'),
          (name: 'tun0', address: '10.8.0.2'),
          (name: 'wg0', address: '192.168.99.2'),
          (name: 'docker0', address: '172.17.0.1'),
          (name: 'br-abc', address: '172.18.0.1'),
          (name: 'veth123', address: '172.19.0.1'),
          (name: 'tailscale0', address: '100.64.0.1'),
          (name: 'eth-pub', address: '8.8.8.8'),
          (name: 'eth-bad', address: '192.168.1.999'),
          (name: 'wlan0', address: '10.0.0.15'),
          (name: 'eth1', address: '172.20.5.10'),
          (name: 'eth0', address: '192.168.31.49'),
          (name: 'eth0-alias', address: '192.168.31.50'),
        ]);

        expect(
          subnets,
          equals([
            (prefix: '192.168.31', selfAddress: '192.168.31.49'),
            (prefix: '172.20.5', selfAddress: '172.20.5.10'),
          ]),
        );
      },
    );

    test(
      'selectBestLanProxyCandidate excludes self hosts and prefers update-hosting desktop servers',
      () {
        final best = selectBestLanProxyCandidate(
          const [
            LanProxyCandidate(
              host: '192.168.31.10',
              httpPort: 8080,
              platform: 'linux',
              hasUpdates: true,
            ),
            LanProxyCandidate(
              host: '192.168.31.20',
              httpPort: 8080,
              platform: 'android',
              hasUpdates: false,
            ),
            LanProxyCandidate(
              host: '192.168.31.30',
              httpPort: 8080,
              platform: 'linux',
              hasUpdates: false,
            ),
            LanProxyCandidate(
              host: '192.168.31.40',
              httpPort: 8080,
              platform: 'linux',
              hasUpdates: true,
            ),
          ],
          localIps: {'127.0.0.1', '192.168.31.10'},
        );

        expect(best, isNotNull);
        expect(best!.host, equals('192.168.31.40'));
        expect(best.baseUrl, equals('http://192.168.31.40:8080'));
      },
    );

    test(
      'discoverLanProxy ignores malformed/unrelated payloads and selects highest-priority responder',
      () async {
        final responder = await RawDatagramSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(responder.close);

        responder.listen((event) {
          if (event != RawSocketEvent.read) return;
          final dg = responder.receive();
          if (dg == null) return;
          if (utf8.decode(dg.data) != 'TEST_PING') return;

          // Non-map JSON + wrong service + self IP must be ignored
          responder.send(utf8.encode('"not-a-map"'), dg.address, dg.port);
          responder.send(
            utf8.encode(jsonEncode({'service': 'other-service'})),
            dg.address,
            dg.port,
          );
          responder.send(
            utf8.encode(
              jsonEncode({
                'service': 'test-proxy',
                'http_port': 8080,
                'has_updates': true,
                'host_override': '192.168.31.1',
              }),
            ),
            dg.address,
            dg.port,
          );
          // Lower-priority android responder
          responder.send(
            utf8.encode(
              jsonEncode({
                'service': 'test-proxy',
                'http_port': 8080,
                'platform': 'android',
                'has_updates': false,
                'host_override': '192.168.31.22',
              }),
            ),
            dg.address,
            dg.port,
          );
          // Higher-priority desktop update host
          responder.send(
            utf8.encode(
              jsonEncode({
                'service': 'test-proxy',
                'http_port': 8090,
                'platform': 'linux',
                'has_updates': true,
                'host_override': '192.168.31.49',
              }),
            ),
            dg.address,
            dg.port,
          );
        });

        final found = await discoverLanProxy(
          const LanDiscoveryConfig(
            udpPort: 18081,
            pingMessage: 'TEST_PING',
            expectedServiceName: 'test-proxy',
          ),
          discoveryAddressOverride: InternetAddress.loopbackIPv4,
          udpPortOverride: responder.port,
          localIpsProvider: () async => {'127.0.0.1', '192.168.31.1'},
          timeout: const Duration(milliseconds: 500),
        );

        expect(found, isNotNull);
        expect(found!.host, equals('192.168.31.49'));
        expect(found.httpPort, equals(8090));
        expect(found.baseUrl, equals('http://192.168.31.49:8090'));
        expect(found.hasUpdates, isTrue);
      },
    );
  });
}
