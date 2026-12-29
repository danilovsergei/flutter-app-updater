import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_updater/flutter_app_updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _TestBridge implements UpdatePlatformBridge {
  String? launchedUrl;

  @override
  Future<UpdateDeviceTarget> getDeviceTarget() async =>
      const UpdateDeviceTarget(isTv: true, abi: 'arm64-v8a');

  @override
  Future<String> getFilesDir() async => '/tmp';

  @override
  Future<bool> canInstallPackages() async => true;

  @override
  Future<void> openInstallSettings() async {}

  @override
  Future<String> installApk(String filePath) async => 'INSTALLING';

  @override
  Future<bool> launchExternalUrl(String url) async {
    launchedUrl = url;
    return true;
  }
}

bool _isFocusInside(Finder finder) {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null) return false;
  final targets = finder.evaluate().toSet();
  if (targets.contains(ctx)) return true;
  var inside = false;
  ctx.visitAncestorElements((ancestor) {
    if (targets.contains(ancestor)) {
      inside = true;
      return false;
    }
    return true;
  });
  return inside;
}

UpdatePackageSpec _spec({
  required String id,
  required String title,
  required bool isPrimary,
  bool isPlayStoreRedirectOnly = false,
  AppVersionDetails? installed,
}) => UpdatePackageSpec(
  id: id,
  title: title,
  isPrimary: isPrimary,
  targetApkName: '$id.apk',
  installActionLabel: 'Update $title',
  notInstalledActionLabel: 'Install $title',
  isPlayStoreRedirectOnly: isPlayStoreRedirectOnly,
  loadInstalledVersion: () async => installed,
  selectGithubAsset: (assets, target) {
    for (final a in assets) {
      if (a.name.contains(id) && a.name.endsWith('.apk')) return a;
    }
    return null;
  },
  extractProxyPackage: (payload, baseUrl) => null,
);

void main() {
  testWidgets(
    'Multi-package dialog has zero TextFields/tabs, checks on open, focuses primary update button, and redirects Play Store companion',
    (tester) async {
      final bridge = _TestBridge();
      final service = AppUpdaterService(
        githubLatestReleaseUrl:
            'https://api.github.com/repos/example/repo/releases/latest',
        githubReleasesPageUrl:
            'https://github.com/example/repo/releases/latest',
        packages: [
          _spec(
            id: 'player',
            title: 'Player App',
            isPrimary: true,
            installed: const AppVersionDetails(
              versionName: '1.0.0',
              buildNumber: '1798500000',
              formattedBuildTime: '',
            ),
          ),
          _spec(
            id: 'server',
            title: 'Server Companion',
            isPrimary: false,
            isPlayStoreRedirectOnly: true,
            installed: null,
          ),
        ],
        platformBridge: bridge,
        httpClient: MockClient((request) async {
          return http.Response(
            jsonEncode({
              'tag_name': 'v2.0.0',
              'published_at': '2026-12-29T00:00:00Z',
              'assets': [
                {
                  'name': 'player.apk',
                  'size': 52428800,
                  'browser_download_url':
                      'https://github.com/example/repo/releases/download/v2.0.0/player.apk',
                },
                {
                  'name': 'server.apk',
                  'size': 31457280,
                  'browser_download_url':
                      'https://github.com/example/repo/releases/download/v2.0.0/server.apk',
                },
              ],
            }),
            200,
          );
        }),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AppUpdatesDialog(updaterService: service)),
        ),
      );
      await tester.pumpAndSettle();

      // Zero URL input box and zero GitHub / Local Dev track tabs
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Local Dev'), findsNothing);
      expect(find.text('Release Track:'), findsNothing);

      // Both package cards rendered
      expect(find.text('Player App'), findsOneWidget);
      expect(find.text('Server Companion'), findsOneWidget);
      expect(find.textContaining('50.0 MB'), findsOneWidget);

      // Primary client update button received default focus
      expect(
        _isFocusInside(find.byKey(const Key('updater_primary_action_button'))),
        isTrue,
      );

      // Companion redirects to GitHub releases page
      await tester.tap(find.byKey(const Key('updater_redirect_button_server')));
      await tester.pump();
      expect(
        bridge.launchedUrl,
        equals('https://github.com/example/repo/releases/latest'),
      );
    },
  );

  testWidgets(
    'Flatpak mode renders copyable install command and recovers from HTTP error on Check Again',
    (tester) async {
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>?;
              copied.add(args?['text']?.toString() ?? '');
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      var calls = 0;
      final service = AppUpdaterService(
        githubLatestReleaseUrl:
            'https://api.github.com/repos/example/repo/releases/latest',
        githubReleasesPageUrl:
            'https://github.com/example/repo/releases/latest',
        packages: [
          _spec(
            id: 'player',
            title: 'Player App',
            isPrimary: true,
            installed: const AppVersionDetails(
              versionName: '1.0.0',
              buildNumber: '1798500000',
              formattedBuildTime: '',
            ),
          ),
        ],
        platformBridge: _TestBridge(),
        httpClient: MockClient((request) async {
          calls++;
          if (calls == 1) {
            return http.Response('boom', 500);
          }
          return http.Response(
            jsonEncode({
              'tag_name': 'v2.1.0',
              'assets': [
                {
                  'name': 'wtt.flatpak',
                  'browser_download_url':
                      'https://github.com/example/repo/releases/download/v2.1.0/wtt.flatpak',
                },
              ],
            }),
            200,
          );
        }),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppUpdatesDialog(
              updaterService: service,
              flatpakConfig: const FlatpakUpdateConfig(
                defaultDownloadUrl:
                    'https://github.com/example/repo/releases/latest/download/wtt.flatpak',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('HTTP 500'), findsOneWidget);
      expect(find.text('Check Again'), findsOneWidget);
      expect(
        _isFocusInside(find.byKey(const Key('updater_check_button'))),
        isTrue,
      );

      await tester.tap(find.byKey(const Key('updater_check_button')));
      await tester.pumpAndSettle();

      expect(find.text('Update Available'), findsOneWidget);
      expect(find.text('Latest: v2.1.0'), findsOneWidget);

      await tester.tap(find.byKey(const Key('copy_flatpak_command_button')));
      await tester.pump();
      expect(find.text('Copied!'), findsOneWidget);
      expect(copied.single, contains('releases/download/v2.1.0/wtt.flatpak'));
    },
  );

  testWidgets(
    'Partial source failure shows amber notice and Unavailable badge replaces false Up to date',
    (tester) async {
      final service = AppUpdaterService(
        githubLatestReleaseUrl:
            'https://api.github.com/repos/example/repo/releases/latest',
        githubReleasesPageUrl:
            'https://github.com/example/repo/releases/latest',
        packages: [
          UpdatePackageSpec(
            id: 'player',
            title: 'Player App',
            isPrimary: true,
            targetApkName: 'player.apk',
            installActionLabel: 'Update Player App',
            loadInstalledVersion: () async => null,
            selectGithubAsset: (_, _) => null,
            extractProxyPackage: (_, _) => null,
          ),
        ],
        platformBridge: _TestBridge(),
        discoverProxyBaseUrl: () async => 'http://192.168.31.49:8080',
        httpClient: MockClient((request) async {
          if (request.url.host == 'api.github.com') {
            return http.Response('rate limited', 403);
          }
          return http.Response(jsonEncode({}), 200);
        }),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AppUpdatesDialog(updaterService: service)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('GitHub unreachable'), findsOneWidget);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(find.text('Up to date'), findsNothing);
    },
  );
}
