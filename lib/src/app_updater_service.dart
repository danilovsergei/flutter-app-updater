import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'platform_bridge.dart';

/// Shared multi-package updater checking GitHub Releases and an auto-discovered
/// LAN proxy server in parallel, then selecting whichever build is newer.
class AppUpdaterService {
  static const String sourceGithub = 'GitHub Releases';
  static const String sourceLocal = 'Local Server';
  static const int proxyNewerSkewSeconds = 300;
  static const int sameVersionSkewSeconds = 3600;
  static const int maxApkDownloadBytes = 250 * 1024 * 1024;
  static const int maxRedirectHops = 5;

  final String githubLatestReleaseUrl;
  final String githubReleasesPageUrl;
  final List<UpdatePackageSpec> packages;
  final UpdatePlatformBridge platformBridge;
  final Future<String?> Function()? discoverProxyBaseUrl;
  final http.Client? _injectedHttpClient;
  final String userAgent;
  final Duration checkTimeout;
  final Duration downloadReadTimeout;
  final void Function(String message)? logger;

  AppUpdaterService({
    required this.githubLatestReleaseUrl,
    required this.githubReleasesPageUrl,
    required this.packages,
    required this.platformBridge,
    this.discoverProxyBaseUrl,
    http.Client? httpClient,
    this.userAgent = 'flutter-app-updater',
    this.checkTimeout = const Duration(seconds: 10),
    this.downloadReadTimeout = const Duration(seconds: 30),
    this.logger,
  }) : assert(packages.isNotEmpty, 'packages must not be empty'),
       _injectedHttpClient = httpClient;

  /// Builds a shell one-liner that downloads and reinstalls a user Flatpak bundle.
  static String buildFlatpakInstallCommand({
    String? downloadUrl,
    required String defaultDownloadUrl,
  }) {
    final trimmed = downloadUrl?.trim();
    final url = (trimmed != null && trimmed.isNotEmpty)
        ? trimmed
        : defaultDownloadUrl;
    final safeUrl = url.replaceAll("'", "'\\''");
    return 'TMP_DIR=\$(mktemp -d) && curl -fLo "\$TMP_DIR/app.flatpak" \'$safeUrl\' && flatpak install --user -y --reinstall "\$TMP_DIR/app.flatpak" && rm -rf "\$TMP_DIR"';
  }

  /// Normalizes a proxy base URL by removing trailing slashes.
  static String normalizeBaseUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    return trimmed.replaceFirst(RegExp(r'/+$'), '');
  }

  static bool isValidGithubApkUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https') return false;
    if ((uri.hasPort && uri.port != 443) || uri.userInfo.isNotEmpty) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (!_isAllowedGithubHost(host)) return false;
    return uri.path.toLowerCase().endsWith('.apk');
  }

  static bool isValidGithubRedirectUri(Uri uri) {
    if (uri.scheme != 'https' || uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    return _isAllowedGithubHost(uri.host.toLowerCase());
  }

  static bool isValidProxyApkUrl(String url, String proxyBaseUrl) {
    final uri = Uri.tryParse(url);
    final base = Uri.tryParse(proxyBaseUrl);
    if (uri == null || base == null) return false;
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;
    if (uri.userInfo.isNotEmpty) return false;
    if (uri.scheme != base.scheme ||
        uri.host.toLowerCase() != base.host.toLowerCase() ||
        uri.port != base.port) {
      return false;
    }
    final segments = uri.pathSegments;
    if (segments.length != 2 || segments.first != 'download') return false;
    if (segments.any(
      (s) =>
          s.isEmpty ||
          s == '.' ||
          s == '..' ||
          s.contains('/') ||
          s.contains(r'\'),
    )) {
      return false;
    }
    return segments.last.toLowerCase().endsWith('.apk');
  }

  static bool _isAllowedGithubHost(String host) =>
      host == 'github.com' ||
      host == 'objects.githubusercontent.com' ||
      host == 'release-assets.githubusercontent.com';

  static bool isRemoteNewer({
    required String currentVersion,
    required String currentBuildStr,
    required String remoteVersion,
    required String remoteBuildStr,
    bool applySameVersionSkewGuard = false,
  }) {
    final remoteBuildNum = int.tryParse(remoteBuildStr);
    final currentBuildNum = int.tryParse(currentBuildStr);
    if (remoteBuildNum != null &&
        currentBuildNum != null &&
        remoteBuildNum > 1000000000 &&
        currentBuildNum > 1000000000) {
      if (remoteBuildNum <= currentBuildNum) return false;
      if (applySameVersionSkewGuard &&
          remoteVersion.isNotEmpty &&
          remoteVersion == currentVersion &&
          (remoteBuildNum - currentBuildNum) <= sameVersionSkewSeconds) {
        return false;
      }
      return true;
    }

    if (remoteVersion.isNotEmpty &&
        currentVersion.isNotEmpty &&
        remoteVersion != currentVersion) {
      return _isNewerSemver(remoteVersion, currentVersion);
    }

    if (remoteBuildNum != null && currentBuildNum != null) {
      return remoteBuildNum > currentBuildNum;
    }
    return remoteBuildStr.isNotEmpty && remoteBuildStr != currentBuildStr;
  }

  static bool _isNewerSemver(String remote, String current) {
    final rParts = remote
        .replaceAll(RegExp(r'[^0-9.]'), '')
        .split('.')
        .where((p) => p.isNotEmpty)
        .map((p) => int.tryParse(p) ?? 0)
        .toList();
    final cParts = current
        .replaceAll(RegExp(r'[^0-9.]'), '')
        .split('.')
        .where((p) => p.isNotEmpty)
        .map((p) => int.tryParse(p) ?? 0)
        .toList();
    if (rParts.isEmpty || cParts.isEmpty) {
      return remote != current;
    }
    for (var i = 0; i < rParts.length && i < cParts.length; i++) {
      if (rParts[i] > cParts[i]) return true;
      if (rParts[i] < cParts[i]) return false;
    }
    return rParts.length > cParts.length;
  }

  /// Selects the preferred status between GitHub Releases and the LAN proxy.
  /// Prefers the proxy when it offers an update newer than GitHub by more than
  /// [proxyNewerSkewSeconds], or when GitHub has no update for this package.
  static PackageUpdateStatus selectPreferredPackageUpdate(
    PackageUpdateStatus githubStatus,
    PackageUpdateStatus proxyStatus,
  ) {
    final ghDownloadable =
        githubStatus.hasUpdate &&
        githubStatus.downloadUrl != null &&
        githubStatus.downloadUrl!.isNotEmpty;
    final proxyDownloadable =
        proxyStatus.hasUpdate &&
        proxyStatus.downloadUrl != null &&
        proxyStatus.downloadUrl!.isNotEmpty;
    if (proxyDownloadable && !ghDownloadable) return proxyStatus;
    if (ghDownloadable && !proxyDownloadable) return githubStatus;

    final ghBuild = int.tryParse(githubStatus.latestBuildNumber) ?? 0;
    final proxyBuild = int.tryParse(proxyStatus.latestBuildNumber) ?? 0;

    if (proxyStatus.hasUpdate &&
        (!githubStatus.hasUpdate ||
            proxyBuild > ghBuild + proxyNewerSkewSeconds)) {
      return proxyStatus;
    }
    if (githubStatus.hasUpdate) {
      return githubStatus;
    }
    return proxyBuild > ghBuild + proxyNewerSkewSeconds
        ? proxyStatus
        : githubStatus;
  }

  /// Checks GitHub Releases and the local LAN proxy (if [proxyBaseUrl] is provided
  /// or discovered via [discoverProxyBaseUrl]) in parallel.
  ///
  /// When [includeLocalProxy] is `false` (e.g. Flatpak mode), only GitHub Releases is queried.
  Future<UpdateCheckResult> checkForUpdates({
    String? proxyBaseUrl,
    bool includeLocalProxy = true,
  }) async {
    final deviceTarget = await platformBridge.getDeviceTarget();
    final installedById = <String, AppVersionDetails?>{};
    for (final spec in packages) {
      installedById[spec.id] = await spec.loadInstalledVersion();
    }

    final client = _injectedHttpClient ?? http.Client();
    try {
      String? githubError;
      String? proxyError;
      String? resolvedProxyUrl;

      final githubFuture = _fetchGithubRelease(client)
          .then<Map<String, dynamic>?>((data) => data)
          .catchError((Object e) {
            githubError = e.toString();
            logger?.call('[UPDATER] GitHub Releases check failed: $e');
            return null;
          });

      Future<Map<String, dynamic>?> resolveAndFetchProxy() async {
        if (!includeLocalProxy) return null;
        final rawProxy = proxyBaseUrl ?? await discoverProxyBaseUrl?.call();
        if (rawProxy == null || rawProxy.trim().isEmpty) return null;
        resolvedProxyUrl = normalizeBaseUrl(rawProxy);
        return _fetchProxyRelease(client, resolvedProxyUrl!, deviceTarget);
      }

      final proxyFuture = resolveAndFetchProxy().catchError((Object e) {
        proxyError = e.toString();
        logger?.call('[UPDATER] Local proxy check failed: $e');
        return null;
      });

      final results = await Future.wait<Map<String, dynamic>?>([
        githubFuture,
        proxyFuture,
      ]);
      final githubPayload = results[0];
      final proxyPayload = results[1];

      if (githubPayload == null && proxyPayload == null) {
        if (githubError != null && proxyError != null) {
          throw Exception('GitHub: $githubError | Local server: $proxyError');
        }
        final primaryError =
            githubError ?? proxyError ?? 'No update sources reachable';
        throw Exception(primaryError);
      }

      String? flatpakUrl;
      final githubAssets = <GithubReleaseAsset>[];
      if (githubPayload != null) {
        final rawAssets = githubPayload['assets'];
        if (rawAssets is List) {
          for (final raw in rawAssets) {
            if (raw is! Map) continue;
            final name = (raw['name'] ?? '').toString().trim();
            final url = (raw['browser_download_url'] ?? '').toString().trim();
            final rawSize = raw['size'];
            final sizeBytes = rawSize is num ? rawSize.toInt() : 0;
            final updatedAt = DateTime.tryParse(
              (raw['updated_at'] ?? '').toString().trim(),
            )?.toUtc();
            if (name.isNotEmpty && url.isNotEmpty) {
              githubAssets.add(
                GithubReleaseAsset(
                  name: name,
                  downloadUrl: url,
                  sizeBytes: sizeBytes,
                  updatedAt: updatedAt,
                ),
              );
              if (name.toLowerCase().endsWith('.flatpak')) {
                flatpakUrl = url;
              }
            }
          }
        }
      }

      final resolvedPackages = <PackageUpdateStatus>[];
      for (final spec in packages) {
        final installed = installedById[spec.id];
        final ghStatus = githubPayload != null
            ? _buildGithubPackageStatus(
                spec,
                installed,
                githubPayload,
                githubAssets,
                deviceTarget,
              )
            : null;
        final proxyStatus = (proxyPayload != null && resolvedProxyUrl != null)
            ? _buildProxyPackageStatus(
                spec,
                installed,
                proxyPayload,
                resolvedProxyUrl!,
              )
            : null;

        if (ghStatus != null && proxyStatus != null) {
          resolvedPackages.add(
            selectPreferredPackageUpdate(ghStatus, proxyStatus),
          );
        } else if (ghStatus != null) {
          resolvedPackages.add(ghStatus);
        } else if (proxyStatus != null) {
          resolvedPackages.add(proxyStatus);
        } else {
          resolvedPackages.add(
            PackageUpdateStatus(
              spec: spec,
              installedVersion: installed,
              latestVersionDisplay: 'Unknown',
              latestBuildNumber: '',
              versionName: installed?.versionName ?? '',
              apkName: spec.targetApkName,
              hasUpdate: false,
              source: githubPayload != null ? sourceGithub : sourceLocal,
            ),
          );
        }
      }

      return UpdateCheckResult(
        packages: resolvedPackages,
        checkedProxyBaseUrl: resolvedProxyUrl,
        githubError: githubError,
        proxyError: proxyError,
        flatpakDownloadUrl: flatpakUrl,
      );
    } finally {
      if (_injectedHttpClient == null) {
        client.close();
      }
    }
  }

  PackageUpdateStatus? _buildGithubPackageStatus(
    UpdatePackageSpec spec,
    AppVersionDetails? installed,
    Map<String, dynamic> payload,
    List<GithubReleaseAsset> assets,
    UpdateDeviceTarget deviceTarget,
  ) {
    final asset = spec.selectGithubAsset(assets, deviceTarget);
    if (asset != null && !isValidGithubApkUrl(asset.downloadUrl)) {
      logger?.call(
        '[UPDATER] Ignored disallowed GitHub asset URL for ${spec.id}',
      );
      return null;
    }

    final rawTag = (payload['tag_name'] ?? '').toString().trim();
    final versionName = rawTag.replaceFirst(RegExp(r'^[vV]'), '');
    final publishedAt = DateTime.tryParse(
      (payload['published_at'] ?? '').toString().trim(),
    )?.toUtc();
    final timestamp = asset?.updatedAt ?? publishedAt;
    final remoteBuildStr = timestamp != null
        ? (timestamp.millisecondsSinceEpoch ~/ 1000).toString()
        : '';
    final formattedRemote = AppVersionDetails.formatEpochTimestamp(
      remoteBuildStr,
    );
    final displayVersion = versionName.isNotEmpty ? versionName : 'unknown';
    final latestDisplay = formattedRemote.isNotEmpty
        ? 'v$displayVersion (Built $formattedRemote)'
        : 'v$displayVersion';

    final bool hasUpdate;
    if (installed == null) {
      hasUpdate = asset != null;
    } else {
      hasUpdate = isRemoteNewer(
        currentVersion: installed.versionName,
        currentBuildStr: installed.buildNumber,
        remoteVersion: versionName,
        remoteBuildStr: remoteBuildStr,
        applySameVersionSkewGuard: true,
      );
    }

    final rawNotes = (payload['body'] ?? '').toString().trim();
    return PackageUpdateStatus(
      spec: spec,
      installedVersion: installed,
      latestVersionDisplay: latestDisplay,
      latestBuildNumber: remoteBuildStr,
      versionName: versionName,
      apkName: asset?.name ?? spec.targetApkName,
      sizeBytes: asset?.sizeBytes ?? 0,
      hasUpdate: hasUpdate,
      downloadUrl: asset?.downloadUrl,
      notes: rawNotes.isNotEmpty ? rawNotes : null,
      source: sourceGithub,
    );
  }

  PackageUpdateStatus? _buildProxyPackageStatus(
    UpdatePackageSpec spec,
    AppVersionDetails? installed,
    Map<String, dynamic> payload,
    String proxyBaseUrl,
  ) {
    final release = spec.extractProxyPackage(payload, proxyBaseUrl);
    if (release == null) return null;

    if (release.downloadUrl.isNotEmpty &&
        !isValidProxyApkUrl(release.downloadUrl, proxyBaseUrl)) {
      logger?.call(
        '[UPDATER] Ignored invalid proxy download URL for ${spec.id}',
      );
      return null;
    }

    final bool hasUpdate;
    if (installed == null) {
      hasUpdate = release.downloadUrl.isNotEmpty;
    } else {
      hasUpdate = isRemoteNewer(
        currentVersion: installed.versionName,
        currentBuildStr: installed.buildNumber,
        remoteVersion: release.versionName,
        remoteBuildStr: release.buildNumber,
      );
    }

    final formattedRemote = AppVersionDetails.formatEpochTimestamp(
      release.buildNumber,
    );
    final commit = release.gitCommit?.trim() ?? '';
    final commitPart = commit.isNotEmpty ? ' • #$commit' : '';
    final latestDisplay =
        (release.latestVersionDisplay != null &&
            release.latestVersionDisplay!.trim().isNotEmpty)
        ? release.latestVersionDisplay!.trim()
        : (formattedRemote.isNotEmpty
              ? 'v${release.versionName} (Built $formattedRemote$commitPart)'
              : 'v${release.versionName}+${release.buildNumber}$commitPart');

    return PackageUpdateStatus(
      spec: spec,
      installedVersion: installed,
      latestVersionDisplay: latestDisplay,
      latestBuildNumber: release.buildNumber,
      latestCommit: commit.isNotEmpty ? commit : null,
      versionName: release.versionName,
      apkName: release.apkName,
      sizeBytes: release.sizeBytes,
      hasUpdate: hasUpdate,
      downloadUrl: release.downloadUrl.isNotEmpty ? release.downloadUrl : null,
      notes: release.notes,
      source: sourceLocal,
    );
  }

  Future<Map<String, dynamic>> _fetchGithubRelease(http.Client client) async {
    final uri = Uri.parse(githubLatestReleaseUrl);
    final resp = await client
        .get(
          uri,
          headers: {
            'Accept': 'application/vnd.github+json',
            'User-Agent': userAgent,
          },
        )
        .timeout(checkTimeout);
    if (resp.statusCode != 200) {
      throw UpdateHttpException(
        resp.statusCode,
        _extractErrorMessage(resp.body),
      );
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object from GitHub Releases');
    }
    return decoded;
  }

  Future<Map<String, dynamic>> _fetchProxyRelease(
    http.Client client,
    String proxyBaseUrl,
    UpdateDeviceTarget deviceTarget,
  ) async {
    final params = <String, String>{
      'target': deviceTarget.isTv ? 'tv' : 'phone',
      if (deviceTarget.abi.trim().isNotEmpty) 'abi': deviceTarget.abi.trim(),
    };
    final uri = Uri.parse(
      '$proxyBaseUrl/api/updates/latest',
    ).replace(queryParameters: params);
    final resp = await client
        .get(uri, headers: {'User-Agent': userAgent})
        .timeout(checkTimeout);
    if (resp.statusCode != 200) {
      throw UpdateHttpException(
        resp.statusCode,
        _extractErrorMessage(resp.body),
      );
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Expected JSON object from update server');
    }
    return decoded;
  }

  static String _extractErrorMessage(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final message = decoded['error']?.toString().trim();
        if (message != null && message.isNotEmpty) return message;
      }
    } catch (_) {
      // Non-JSON error bodies fall back to HTTP status code only.
    }
    return '';
  }

  static Future<void> _drainStream(Stream<List<int>> stream) async {
    try {
      final sub = stream.listen((_) {}, onError: (_) {}, onDone: () {});
      await sub.cancel();
    } catch (_) {
      // Response stream may already be closed on redirect/error teardown.
    }
  }

  /// Downloads and invokes the platform installer for [status] with strict
  /// host/redirect validation, per-chunk timeouts, and atomic `.part` replacement.
  Future<void> downloadAndInstallUpdate(
    PackageUpdateStatus status, {
    String? proxyBaseUrl,
    required void Function(double progress, String status) onProgress,
  }) async {
    final downloadUrl = status.downloadUrl?.trim() ?? '';
    if (downloadUrl.isEmpty) {
      throw ArgumentError('downloadUrl must not be empty');
    }

    final initialUri = Uri.tryParse(downloadUrl);
    if (initialUri == null ||
        initialUri.host.isEmpty ||
        initialUri.userInfo.isNotEmpty ||
        (initialUri.scheme != 'http' && initialUri.scheme != 'https')) {
      throw const FormatException('Invalid update download URL');
    }

    final isGithub = isValidGithubApkUrl(downloadUrl);
    final isAllowedProxy =
        proxyBaseUrl != null && isValidProxyApkUrl(downloadUrl, proxyBaseUrl);
    if (!isGithub && !isAllowedProxy) {
      throw const FormatException('Invalid update download URL');
    }

    if (!await platformBridge.canInstallPackages()) {
      await platformBridge.openInstallSettings();
      onProgress(
        1.0,
        'Enable "Allow from this source" in Settings, then return and tap Update again.',
      );
      return;
    }

    onProgress(0.0, 'Connecting to update server...');

    final client = _injectedHttpClient ?? http.Client();
    File? partFile;
    try {
      http.StreamedResponse? streamedResp;
      var currentUri = initialUri;
      for (var hop = 0; hop <= maxRedirectHops; hop++) {
        final req = http.Request('GET', currentUri)
          ..followRedirects = false
          ..headers['User-Agent'] = userAgent
          ..headers['Accept-Encoding'] = 'identity';
        final resp = await client.send(req).timeout(downloadReadTimeout);
        final isRedirect =
            resp.statusCode == 301 ||
            resp.statusCode == 302 ||
            resp.statusCode == 303 ||
            resp.statusCode == 307 ||
            resp.statusCode == 308;
        if (!isRedirect) {
          streamedResp = resp;
          break;
        }
        final location = resp.headers['location'];
        await _drainStream(resp.stream);
        if (location == null || location.isEmpty) {
          throw const HttpException('Update redirect missing Location header');
        }
        final nextUri = currentUri.resolve(location);
        final allowed = isGithub
            ? isValidGithubRedirectUri(nextUri)
            : isValidProxyApkUrl(nextUri.toString(), proxyBaseUrl!);
        if (!allowed) {
          throw const FormatException('Blocked disallowed update redirect');
        }
        currentUri = nextUri;
      }
      if (streamedResp == null) {
        throw const HttpException('Too many update redirects');
      }

      if (streamedResp.statusCode != 200) {
        await _drainStream(streamedResp.stream);
        throw UpdateHttpException(
          streamedResp.statusCode,
          'Failed to download APK',
        );
      }

      final totalBytes = streamedResp.contentLength ?? 0;
      if (totalBytes > maxApkDownloadBytes) {
        await _drainStream(streamedResp.stream);
        throw const FormatException(
          'Update APK exceeds maximum allowed size (250 MB)',
        );
      }

      final filesDir = await platformBridge.getFilesDir();
      final dir = Directory('$filesDir/updates');
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }

      final sanitized = status.spec.targetApkName.replaceAll(
        RegExp(r'[^A-Za-z0-9._-]'),
        '_',
      );
      final safeName =
          (sanitized.isEmpty ||
              sanitized == '.' ||
              sanitized == '..' ||
              !sanitized.toLowerCase().endsWith('.apk'))
          ? 'app-update.apk'
          : sanitized;
      final targetFile = File('${dir.path}/$safeName');
      partFile = File('${dir.path}/$safeName.part');
      if (partFile.existsSync()) {
        try {
          partFile.deleteSync();
        } catch (_) {
          // Stale partial file may already be gone or locked before retry.
        }
      }

      var receivedBytes = 0;
      final sink = partFile.openWrite();
      final iterator = StreamIterator<List<int>>(streamedResp.stream);
      var closedCleanly = false;
      try {
        while (true) {
          final hasNext = await iterator.moveNext().timeout(
            downloadReadTimeout,
            onTimeout: () => throw TimeoutException(
              'APK download stalled',
              downloadReadTimeout,
            ),
          );
          if (!hasNext) break;
          final chunk = iterator.current;
          receivedBytes += chunk.length;
          if (receivedBytes > maxApkDownloadBytes) {
            throw const FormatException(
              'Update APK exceeds maximum allowed size (250 MB)',
            );
          }
          sink.add(chunk);
          if (totalBytes > 0) {
            final progress = (receivedBytes / totalBytes).clamp(0.0, 1.0);
            final mbRx = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
            final mbTotal = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
            onProgress(
              progress,
              'Downloading update: $mbRx / $mbTotal MB (${(progress * 100).toInt()}%)',
            );
          } else {
            final mbRx = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
            onProgress(0.0, 'Downloading update: $mbRx MB');
          }
        }
        await sink.flush();
        await sink.close();
        closedCleanly = true;
      } finally {
        try {
          await iterator.cancel();
        } catch (_) {
          // Upstream socket may already be torn down after timeout or abort.
        }
        if (!closedCleanly) {
          try {
            await sink.close();
          } catch (_) {
            // Sink may already be torn down after write failure.
          }
        }
      }

      if (receivedBytes == 0) {
        throw const HttpException('Downloaded APK is empty');
      }
      if (totalBytes > 0 && receivedBytes != totalBytes) {
        throw HttpException(
          'Incomplete APK download: received $receivedBytes of $totalBytes bytes',
        );
      }

      try {
        await partFile.rename(targetFile.path);
      } on FileSystemException {
        if (targetFile.existsSync()) {
          targetFile.deleteSync();
        }
        await partFile.rename(targetFile.path);
      }
      partFile = null;

      onProgress(1.0, 'Starting Android package installer...');
      final result = await platformBridge.installApk(targetFile.path);
      logger?.call('[UPDATER] installApk(${targetFile.path}) -> $result');
      if (result == 'NEEDS_PERMISSION') {
        onProgress(
          1.0,
          'Enable "Allow from this source" in Settings, then return and tap Update again.',
        );
      } else if (result == 'INSTALLING') {
        onProgress(1.0, 'Opening Android update prompt...');
      } else {
        onProgress(1.0, 'Downloaded update to ${targetFile.path}');
      }
    } catch (_) {
      if (partFile != null && partFile.existsSync()) {
        try {
          partFile.deleteSync();
        } catch (_) {
          // Cleanup error must not mask the original download failure.
        }
      }
      rethrow;
    } finally {
      if (_injectedHttpClient == null) {
        client.close();
      }
    }
  }
}
