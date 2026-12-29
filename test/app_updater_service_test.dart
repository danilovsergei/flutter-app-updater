import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_updater/flutter_app_updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _FakeBridge implements UpdatePlatformBridge {
  UpdateDeviceTarget target;
  String filesDir;
  bool allowInstalls;
  String installResult;
  bool openSettingsCalled = false;
  String? installedPath;
  String? launchedUrl;

  _FakeBridge({required this.filesDir, this.allowInstalls = true})
    : target = const UpdateDeviceTarget(isTv: false, abi: 'arm64-v8a'),
      installResult = 'INSTALLING';

  @override
  Future<UpdateDeviceTarget> getDeviceTarget() async => target;

  @override
  Future<String> getFilesDir() async => filesDir;

  @override
  Future<bool> canInstallPackages() async => allowInstalls;

  @override
  Future<void> openInstallSettings() async {
    openSettingsCalled = true;
  }

  @override
  Future<String> installApk(String filePath) async {
    installedPath = filePath;
    return installResult;
  }

  @override
  Future<bool> launchExternalUrl(String url) async {
    launchedUrl = url;
    return true;
  }
}

UpdatePackageSpec _playerSpec({required AppVersionDetails installed}) =>
    UpdatePackageSpec(
      id: 'player',
      title: 'Player App',
      isPrimary: true,
      targetApkName: 'player.apk',
      installActionLabel: 'Update Player App',
      loadInstalledVersion: () async => installed,
      selectGithubAsset: (assets, target) {
        for (final asset in assets) {
          if (!asset.name.contains('server') && asset.name.endsWith('.apk')) {
            return asset;
          }
        }
        return null;
      },
      extractProxyPackage: (payload, proxyBaseUrl) => ProxyPackageRelease(
        versionName: (payload['version_name'] ?? '1.0.0').toString(),
        buildNumber: (payload['build_number'] ?? '').toString(),
        gitCommit: payload['git_commit']?.toString(),
        apkName: 'player.apk',
        sizeBytes: (payload['size_bytes'] as num?)?.toInt() ?? 0,
        downloadUrl: (payload['download_url'] ?? '').toString(),
      ),
    );

UpdatePackageSpec _serverSpec({AppVersionDetails? installed}) =>
    UpdatePackageSpec(
      id: 'server',
      title: 'Server Companion',
      isPrimary: false,
      targetApkName: 'server.apk',
      installActionLabel: 'Update Server',
      notInstalledActionLabel: 'Install Server',
      loadInstalledVersion: () async => installed,
      selectGithubAsset: (assets, target) {
        for (final asset in assets) {
          if (asset.name.contains('server') && asset.name.endsWith('.apk')) {
            return asset;
          }
        }
        return null;
      },
      extractProxyPackage: (payload, proxyBaseUrl) {
        final url = (payload['server_download_url'] ?? '').toString();
        if (url.isEmpty) return null;
        return ProxyPackageRelease(
          versionName: '1.0.0',
          buildNumber: (payload['server_build_number'] ?? '').toString(),
          apkName: 'server.apk',
          downloadUrl: url,
          latestVersionDisplay: payload['server_version']?.toString(),
        );
      },
    );

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('updater_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('AppUpdaterService', () {
    test(
      'checks GitHub and local proxy in parallel and picks newer proxy build for primary while GitHub serves companion',
      () async {
        final bridge = _FakeBridge(filesDir: tempDir.path);
        const nowEpoch = 1798500000;
        final requestedUrls = <String>[];

        final client = MockClient((request) async {
          requestedUrls.add(request.url.toString());
          if (request.url.host == 'api.github.com') {
            return http.Response(
              jsonEncode({
                'tag_name': 'v1.0.0',
                'published_at': DateTime.fromMillisecondsSinceEpoch(
                  (nowEpoch - 1000) * 1000,
                  isUtc: true,
                ).toIso8601String(),
                'assets': [
                  {
                    'name': 'player-release.apk',
                    'size': 50000000,
                    'browser_download_url':
                        'https://github.com/example/repo/releases/download/v1.0.0/player-release.apk',
                  },
                  {
                    'name': 'server-release.apk',
                    'size': 30000000,
                    'browser_download_url':
                        'https://github.com/example/repo/releases/download/v1.0.0/server-release.apk',
                  },
                  {
                    'name': 'app.flatpak',
                    'browser_download_url':
                        'https://github.com/example/repo/releases/download/v1.0.0/app.flatpak',
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.host == '192.168.31.49') {
            return http.Response(
              jsonEncode({
                'version_name': '1.0.0',
                'build_number': '${nowEpoch + 600}',
                'git_commit': 'abc1234',
                'download_url': 'http://192.168.31.49:8080/download/player.apk',
                'server_download_url':
                    'http://192.168.31.49:8080/download/server.apk',
                'server_build_number': '${nowEpoch - 2000}',
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        });

        final service = AppUpdaterService(
          githubLatestReleaseUrl:
              'https://api.github.com/repos/example/repo/releases/latest',
          githubReleasesPageUrl:
              'https://github.com/example/repo/releases/latest',
          packages: [
            _playerSpec(
              installed: AppVersionDetails(
                versionName: '1.0.0',
                buildNumber: '$nowEpoch',
                formattedBuildTime: '',
              ),
            ),
            _serverSpec(installed: null),
          ],
          platformBridge: bridge,
          discoverProxyBaseUrl: () async => 'http://192.168.31.49:8080',
          httpClient: client,
        );

        final result = await service.checkForUpdates();
        expect(result.checkedProxyBaseUrl, equals('http://192.168.31.49:8080'));
        expect(
          result.flatpakDownloadUrl,
          equals(
            'https://github.com/example/repo/releases/download/v1.0.0/app.flatpak',
          ),
        );
        expect(
          requestedUrls.any(
            (u) => u.contains('target=phone') && u.contains('abi=arm64-v8a'),
          ),
          isTrue,
        );

        final player = result.packages[0];
        expect(player.hasUpdate, isTrue);
        expect(player.source, equals(AppUpdaterService.sourceLocal));
        expect(
          player.downloadUrl,
          equals('http://192.168.31.49:8080/download/player.apk'),
        );

        final server = result.packages[1];
        expect(server.isInstalled, isFalse);
        expect(server.hasUpdate, isTrue);
        expect(server.source, equals(AppUpdaterService.sourceGithub));
        expect(
          server.downloadUrl,
          equals(
            'https://github.com/example/repo/releases/download/v1.0.0/server-release.apk',
          ),
        );
      },
    );

    test(
      'falls back cleanly when only GitHub or only proxy succeeds, and throws when both fail',
      () async {
        final bridge = _FakeBridge(filesDir: tempDir.path);
        final installed = const AppVersionDetails(
          versionName: '1.0.0',
          buildNumber: '1798500000',
          formattedBuildTime: '',
        );

        final proxyOnlyService = AppUpdaterService(
          githubLatestReleaseUrl:
              'https://api.github.com/repos/example/repo/releases/latest',
          githubReleasesPageUrl:
              'https://github.com/example/repo/releases/latest',
          packages: [_playerSpec(installed: installed)],
          platformBridge: bridge,
          discoverProxyBaseUrl: () async => 'http://192.168.31.49:8080',
          httpClient: MockClient((request) async {
            if (request.url.host == 'api.github.com') {
              return http.Response('rate limited', 403);
            }
            return http.Response(
              jsonEncode({
                'version_name': '1.0.0',
                'build_number': '1798501000',
                'download_url': 'http://192.168.31.49:8080/download/player.apk',
              }),
              200,
            );
          }),
        );

        final proxyOnlyResult = await proxyOnlyService.checkForUpdates();
        expect(proxyOnlyResult.primaryPackage.hasUpdate, isTrue);
        expect(
          proxyOnlyResult.primaryPackage.source,
          equals(AppUpdaterService.sourceLocal),
        );
        expect(proxyOnlyResult.githubError, contains('403'));

        final bothFailService = AppUpdaterService(
          githubLatestReleaseUrl:
              'https://api.github.com/repos/example/repo/releases/latest',
          githubReleasesPageUrl:
              'https://github.com/example/repo/releases/latest',
          packages: [_playerSpec(installed: installed)],
          platformBridge: bridge,
          discoverProxyBaseUrl: () async => 'http://192.168.31.49:8080',
          httpClient: MockClient(
            (request) async =>
                http.Response(jsonEncode({'error': 'Server offline'}), 503),
          ),
        );

        await expectLater(
          bothFailService.checkForUpdates(),
          throwsA(predicate<Object>((e) => e.toString().contains('503'))),
        );
      },
    );

    test(
      'validates APK URLs and redirects strictly and downloads atomically via .part',
      () async {
        expect(
          AppUpdaterService.isValidGithubApkUrl(
            'https://github.com/a/b/releases/download/v1/app.apk',
          ),
          isTrue,
        );
        expect(
          AppUpdaterService.isValidGithubApkUrl(
            'http://github.com/a/b/releases/download/v1/app.apk',
          ),
          isFalse,
        );
        expect(
          AppUpdaterService.isValidGithubApkUrl(
            'https://evil.example.com/app.apk',
          ),
          isFalse,
        );
        expect(
          AppUpdaterService.isValidProxyApkUrl(
            'http://192.168.31.49:8080/download/app.apk',
            'http://192.168.31.49:8080',
          ),
          isTrue,
        );
        expect(
          AppUpdaterService.isValidProxyApkUrl(
            'http://192.168.31.49:8080/download/../secret.apk',
            'http://192.168.31.49:8080',
          ),
          isFalse,
        );
        expect(
          AppUpdaterService.isValidProxyApkUrl(
            'http://10.0.0.1:8080/download/app.apk',
            'http://192.168.31.49:8080',
          ),
          isFalse,
        );

        final spec = _playerSpec(
          installed: const AppVersionDetails(
            versionName: '1.0.0',
            buildNumber: '1798500000',
            formattedBuildTime: '',
          ),
        );
        final bridge = _FakeBridge(filesDir: tempDir.path, allowInstalls: true);
        final payloadBytes = utf8.encode('PK_FAKE_APK_BYTES');
        final service = AppUpdaterService(
          githubLatestReleaseUrl:
              'https://api.github.com/repos/example/repo/releases/latest',
          githubReleasesPageUrl:
              'https://github.com/example/repo/releases/latest',
          packages: [spec],
          platformBridge: bridge,
          httpClient: MockClient((request) async {
            if (request.url.host == 'github.com') {
              return http.Response(
                '',
                302,
                headers: {
                  'location':
                      'https://objects.githubusercontent.com/assets/player.apk',
                },
              );
            }
            if (request.url.host == 'objects.githubusercontent.com') {
              return http.Response.bytes(
                payloadBytes,
                200,
                headers: {'content-length': '${payloadBytes.length}'},
              );
            }
            return http.Response('forbidden', 403);
          }),
        );

        final progressEvents = <double>[];
        await service.downloadAndInstallUpdate(
          PackageUpdateStatus(
            spec: spec,
            installedVersion: null,
            latestVersionDisplay: 'v2.0.0',
            latestBuildNumber: '1798501000',
            versionName: '2.0.0',
            apkName: 'player.apk',
            hasUpdate: true,
            downloadUrl:
                'https://github.com/example/repo/releases/download/v2.0.0/player.apk',
            source: AppUpdaterService.sourceGithub,
          ),
          onProgress: (p, _) => progressEvents.add(p),
        );

        expect(bridge.installedPath, isNotNull);
        expect(
          File(bridge.installedPath!).readAsBytesSync(),
          equals(payloadBytes),
        );
        expect(File('${bridge.installedPath!}.part').existsSync(), isFalse);
        expect(progressEvents.last, equals(1.0));

        // Disallowed redirect target is blocked
        final badRedirectService = AppUpdaterService(
          githubLatestReleaseUrl:
              'https://api.github.com/repos/example/repo/releases/latest',
          githubReleasesPageUrl:
              'https://github.com/example/repo/releases/latest',
          packages: [spec],
          platformBridge: bridge,
          httpClient: MockClient(
            (request) async => http.Response(
              '',
              302,
              headers: {'location': 'https://evil.example.com/payload.apk'},
            ),
          ),
        );
        await expectLater(
          badRedirectService.downloadAndInstallUpdate(
            PackageUpdateStatus(
              spec: spec,
              installedVersion: null,
              latestVersionDisplay: 'v2.0.0',
              latestBuildNumber: '1798501000',
              versionName: '2.0.0',
              apkName: 'player.apk',
              hasUpdate: true,
              downloadUrl:
                  'https://github.com/example/repo/releases/download/v2.0.0/player.apk',
              source: AppUpdaterService.sourceGithub,
            ),
            onProgress: (_, _) {},
          ),
          throwsA(isA<FormatException>()),
        );

        // Permission denied routes to settings instead of installing
        bridge.allowInstalls = false;
        bridge.installedPath = null;
        await service.downloadAndInstallUpdate(
          PackageUpdateStatus(
            spec: spec,
            installedVersion: null,
            latestVersionDisplay: 'v2.0.0',
            latestBuildNumber: '1798501000',
            versionName: '2.0.0',
            apkName: 'player.apk',
            hasUpdate: true,
            downloadUrl:
                'https://github.com/example/repo/releases/download/v2.0.0/player.apk',
            source: AppUpdaterService.sourceGithub,
          ),
          onProgress: (_, _) {},
        );
        expect(bridge.openSettingsCalled, isTrue);
        expect(bridge.installedPath, isNull);
      },
    );

    test('buildFlatpakInstallCommand quotes explicit URL safely', () {
      final cmd = AppUpdaterService.buildFlatpakInstallCommand(
        downloadUrl: "https://example.com/it's.flatpak",
        defaultDownloadUrl: 'https://example.com/default.flatpak',
      );
      expect(cmd, contains("it'\\''s.flatpak"));
      expect(cmd, contains('flatpak install --user -y --reinstall'));
    });

    test(
      'runs GitHub check in parallel with failing discovery and prefers downloadable proxy build',
      () async {
        final bridge = _FakeBridge(filesDir: tempDir.path);
        final installed = const AppVersionDetails(
          versionName: '1.0.0',
          buildNumber: '1798500000',
          formattedBuildTime: '',
        );

        final throwingDiscoveryService = AppUpdaterService(
          githubLatestReleaseUrl:
              'https://api.github.com/repos/example/repo/releases/latest',
          githubReleasesPageUrl:
              'https://github.com/example/repo/releases/latest',
          packages: [_playerSpec(installed: installed)],
          platformBridge: bridge,
          discoverProxyBaseUrl: () async => throw StateError('UDP denied'),
          httpClient: MockClient((request) async {
            return http.Response(
              jsonEncode({
                'tag_name': 'v2.0.0',
                'published_at': '2026-12-29T00:00:00Z',
                'assets': [
                  {
                    'name': 'player.apk',
                    'browser_download_url':
                        'https://github.com/example/repo/releases/download/v2.0.0/player.apk',
                  },
                ],
              }),
              200,
            );
          }),
        );

        final res = await throwingDiscoveryService.checkForUpdates();
        expect(res.primaryPackage.hasUpdate, isTrue);
        expect(
          res.primaryPackage.source,
          equals(AppUpdaterService.sourceGithub),
        );
        expect(res.proxyError, contains('UDP denied'));

        // Newer GitHub tag WITHOUT matching APK must lose to downloadable LAN proxy APK
        final ghNoAsset = PackageUpdateStatus(
          spec: _playerSpec(installed: installed),
          installedVersion: installed,
          latestVersionDisplay: 'v2.0.0',
          latestBuildNumber: '1798509000',
          versionName: '2.0.0',
          apkName: 'player.apk',
          hasUpdate: true,
          downloadUrl: null,
          source: AppUpdaterService.sourceGithub,
        );
        final proxyWithAsset = PackageUpdateStatus(
          spec: _playerSpec(installed: installed),
          installedVersion: installed,
          latestVersionDisplay: 'v1.0.0',
          latestBuildNumber: '1798501000',
          versionName: '1.0.0',
          apkName: 'player.apk',
          hasUpdate: true,
          downloadUrl: 'http://192.168.31.49:8080/download/player.apk',
          source: AppUpdaterService.sourceLocal,
        );
        final picked = AppUpdaterService.selectPreferredPackageUpdate(
          ghNoAsset,
          proxyWithAsset,
        );
        expect(picked.source, equals(AppUpdaterService.sourceLocal));
        expect(picked.downloadUrl, isNotNull);
      },
    );
  });
}
