import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/utils/app_update_service.dart';
import 'package:graphite_orbit/widgets/dialogs.dart';
import 'package:graphite_orbit/widgets/settings_page.dart';

class _UpdateTestBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({
        'platform': 'windows',
        'hosts': const <dynamic>[],
        'groups': const <dynamic>[],
        'knownHosts': const <dynamic>[],
      });

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
      return const <dynamic>[];
    }
    return const <String, dynamic>{};
  }

  @override
  ViewportSnapshot? getViewportSnapshot(
    String sessionId,
    int lastGeneration, {
    void Function()? onBusy,
  }) =>
      null;

  @override
  Future<void> shutdown() async {}

  @override
  void dispose() {
    _events.close();
  }
}

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-app-update-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppUpdateService pure helpers', () {
    test('compareSemanticVersions handles tags, build metadata, and prereleases', () {
      expect(compareSemanticVersions('1.0.0', '1.0.1'), lessThan(0));
      expect(compareSemanticVersions('1.2.0', '1.10.0'), lessThan(0));
      expect(compareSemanticVersions('v2.0.0', '2.0.0+5'), equals(0));
      expect(compareSemanticVersions('1.2.0-beta.1', '1.2.0'), lessThan(0));
      expect(compareSemanticVersions('1.2.0-alpha.1', '1.2.0-beta.1'), lessThan(0));
      expect(compareSemanticVersions('1.2.0-beta.2', '1.2.0-beta.10'), lessThan(0));
      expect(compareSemanticVersions('1.3.0', 'v1.2.9'), greaterThan(0));
    });

    test('selectPlatformReleaseAsset matches installer per OS', () {
      const assets = [
        AppReleaseAsset(
          name: 'Graphite-Orbit-1.2.0-x64.msi',
          downloadUrl: 'https://example.com/win.msi',
          size: 1000,
        ),
        AppReleaseAsset(
          name: 'Graphite-Orbit-1.2.0-amd64.deb',
          downloadUrl: 'https://example.com/linux.deb',
          size: 1000,
        ),
        AppReleaseAsset(
          name: 'app-release.apk',
          downloadUrl: 'https://example.com/android.apk',
          size: 1000,
        ),
        AppReleaseAsset(
          name: 'Graphite-Orbit-1.2.0.dmg',
          downloadUrl: 'https://example.com/mac.dmg',
          size: 1000,
        ),
      ];

      expect(
        selectPlatformReleaseAsset(assets, operatingSystem: 'windows')?.name,
        'Graphite-Orbit-1.2.0-x64.msi',
      );
      expect(
        selectPlatformReleaseAsset(assets, operatingSystem: 'linux')?.name,
        'Graphite-Orbit-1.2.0-amd64.deb',
      );
      expect(
        selectPlatformReleaseAsset(assets, operatingSystem: 'android')?.name,
        'app-release.apk',
      );
      const splitAndroidAssets = [
        AppReleaseAsset(
          name: 'Graphite-Orbit-2.2.2-android-x86_64.apk',
          downloadUrl: 'https://example.com/android-x86_64.apk',
          size: 1000,
        ),
        AppReleaseAsset(
          name: 'Graphite-Orbit-2.2.2-android-arm64-v8a.apk',
          downloadUrl: 'https://example.com/android-arm64-v8a.apk',
          size: 1000,
        ),
      ];
      expect(
        selectPlatformReleaseAsset(
          splitAndroidAssets,
          operatingSystem: 'android',
          platformVersion: '3.10.4 (stable) on "android_arm64"',
        )?.name,
        'Graphite-Orbit-2.2.2-android-arm64-v8a.apk',
      );
      expect(
        selectPlatformReleaseAsset(
          splitAndroidAssets,
          operatingSystem: 'android',
          platformVersion: '3.10.4 (stable) on "android_x64"',
        )?.name,
        'Graphite-Orbit-2.2.2-android-x86_64.apk',
      );
      expect(
        selectPlatformReleaseAsset(assets, operatingSystem: 'macos')?.name,
        'Graphite-Orbit-1.2.0.dmg',
      );
    });

    test('sha256Hex matches FIPS 180-4 test vectors and parseSha256Checksum extracts hashes', () {
      expect(
        sha256Hex(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Hex(
          utf8.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );

      const sample =
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  other.zip\n'
          'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD  Graphite-Orbit-1.2.0-x64.msi\n';
      expect(
        parseSha256Checksum(sample, expectedFileName: 'Graphite-Orbit-1.2.0-x64.msi'),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      // A checksum file listing several files must never yield another file's digest.
      expect(
        parseSha256Checksum(sample, expectedFileName: 'Graphite-Orbit-1.2.0-arm64.deb'),
        isNull,
      );
      // A bare digest without a file name is still usable.
      expect(
        parseSha256Checksum(
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  \n',
          expectedFileName: 'Graphite-Orbit-1.2.0-x64.msi',
        ),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });
  });

  group('AppUpdateService HTTP integration', () {
    test('fetches release, downloads MSI with SHA-256 verification, and rejects tampered files', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
      final msiBytes = List<int>.generate(4096, (i) => (i * 31 + 7) & 0xff);
      final validSha = sha256Hex(msiBytes);
      var serveTamperedSha = false;
      var serveNotFound = false;
      var downloadHits = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final base = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        if (req.uri.path == '/releases/latest') {
          if (serveNotFound) {
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'tag_name': 'v1.2.0',
              'name': '剑来 v1.2.0',
              'body': '- 修复终端切换重绘卡顿\n- 新增剪贴板历史与软件更新',
              'html_url': 'https://github.com/1823616178/termius-app-flutter/releases/tag/v1.2.0',
              'published_at': '2026-12-03T08:00:00Z',
              'assets': [
                {
                  'name': 'Graphite-Orbit-1.2.0-x64.msi',
                  'browser_download_url': '$base/download/Graphite-Orbit-1.2.0-x64.msi',
                  'size': msiBytes.length,
                },
                {
                  'name': 'Graphite-Orbit-1.2.0-x64.msi.sha256',
                  'browser_download_url': '$base/download/Graphite-Orbit-1.2.0-x64.msi.sha256',
                  'size': 96,
                },
              ],
            }),
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/download/Graphite-Orbit-1.2.0-x64.msi') {
          downloadHits++;
          req.response.headers.contentLength = msiBytes.length;
          req.response.add(msiBytes);
          await req.response.close();
          return;
        }
        if (req.uri.path == '/download/Graphite-Orbit-1.2.0-x64.msi.sha256') {
          final hash = serveTamperedSha ? '0' * 64 : validSha;
          req.response.write('$hash  Graphite-Orbit-1.2.0-x64.msi\n');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final tempDir = Directory.systemTemp.createTempSync('orbit-update-dl-');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final service = AppUpdateService(
        currentVersion: '1.0.0',
        operatingSystem: 'windows',
        latestReleaseEndpoint: Uri.parse('$base/releases/latest'),
        updatesDirResolver: () async => tempDir,
      );

      final release = await service.fetchLatestRelease();
      expect(release, isNotNull);
      expect(release!.version, '1.2.0');
      expect(release.installerAsset?.name, 'Graphite-Orbit-1.2.0-x64.msi');
      expect(release.checksumAsset?.name, 'Graphite-Orbit-1.2.0-x64.msi.sha256');

      var lastReceived = 0;
      var lastTotal = 0;
      final savedPath = await service.downloadInstaller(
        release,
        onProgress: (r, t) {
          lastReceived = r;
          lastTotal = t;
        },
      );
      expect(File(savedPath).existsSync(), isTrue);
      expect(lastReceived, msiBytes.length);
      expect(lastTotal, msiBytes.length);
      expect(downloadHits, 1);

      // Second call reuses the verified cached file without hitting the server again.
      final cachedPath = await service.downloadInstaller(release);
      expect(cachedPath, savedPath);
      expect(downloadHits, 1);

      // Tampered checksum must fail verification and leave no .part file behind.
      File(savedPath).deleteSync();
      serveTamperedSha = true;
      await expectLater(
        service.downloadInstaller(release),
        throwsA(isA<AppUpdateException>()),
      );
      expect(File('$savedPath.part').existsSync(), isFalse);
      expect(File(savedPath).existsSync(), isFalse);

      // 404 returns null cleanly (no releases yet).
      serveNotFound = true;
      expect(await service.fetchLatestRelease(), isNull);
      }, _DirectHttpOverrides());
    });

    test('refuses plain-HTTP installers and releases without a checksum', () async {
      final tempDir = Directory.systemTemp.createTempSync('orbit-update-policy-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final service = AppUpdateService(
        currentVersion: '1.0.0',
        operatingSystem: 'windows',
        updatesDirResolver: () async => tempDir,
      );
      const sha =
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

      const insecure = AppReleaseInfo(
        tagName: 'v1.2.0',
        version: '1.2.0',
        title: 'v1.2.0',
        notes: '',
        htmlUrl: 'https://example.com/releases/tag/v1.2.0',
        publishedAt: '2026-12-03T08:00:00Z',
        installerAsset: AppReleaseAsset(
          name: 'Graphite-Orbit-1.2.0-x64.msi',
          downloadUrl: 'http://example.com/Graphite-Orbit-1.2.0-x64.msi',
          size: 10,
          sha256: sha,
        ),
      );
      await expectLater(
        service.downloadInstaller(insecure),
        throwsA(
          isA<AppUpdateException>().having(
            (e) => e.message,
            'message',
            contains('HTTPS'),
          ),
        ),
      );

      const noChecksum = AppReleaseInfo(
        tagName: 'v1.2.0',
        version: '1.2.0',
        title: 'v1.2.0',
        notes: '',
        htmlUrl: 'https://example.com/releases/tag/v1.2.0',
        publishedAt: '2026-12-03T08:00:00Z',
        installerAsset: AppReleaseAsset(
          name: 'Graphite-Orbit-1.2.0-x64.msi',
          downloadUrl: 'https://example.com/Graphite-Orbit-1.2.0-x64.msi',
          size: 10,
        ),
      );
      await expectLater(
        service.downloadInstaller(noChecksum),
        throwsA(
          isA<AppUpdateException>().having(
            (e) => e.message,
            'message',
            contains('SHA-256'),
          ),
        ),
      );
    });

    test('validates redirects and refuses plain-HTTP downgrade hops', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final payloadBytes = utf8.encode('REDIRECTED_MSI_PAYLOAD_v1_3_0');
        final payloadSha = sha256Hex(payloadBytes);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((HttpRequest req) async {
          if (req.uri.path == '/downgrade.msi') {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://example.com/Graphite-Orbit-1.3.0-x64.msi',
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/downgrade.sha256') {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://example.com/Graphite-Orbit-1.3.0-x64.msi.sha256',
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/ok-redirect.msi') {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(HttpHeaders.locationHeader, '/actual.msi');
            await req.response.close();
            return;
          }
          if (req.uri.path == '/actual.msi') {
            req.response.headers.contentLength = payloadBytes.length;
            req.response.add(payloadBytes);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final baseUrl = 'http://127.0.0.1:${server.port}';
        final tempDir = Directory.systemTemp.createTempSync(
          'orbit-update-redirect-',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final service = AppUpdateService(
          currentVersion: '1.0.0',
          operatingSystem: 'windows',
          updatesDirResolver: () async => tempDir,
        );

        // Installer redirecting to a non-loopback plain HTTP host must be rejected.
        final downgradeInstaller = AppReleaseInfo(
          tagName: 'v1.3.0',
          version: '1.3.0',
          title: 'v1.3.0',
          notes: '',
          htmlUrl: 'https://example.com/releases/tag/v1.3.0',
          publishedAt: '2026-12-03T08:00:00Z',
          installerAsset: AppReleaseAsset(
            name: 'Graphite-Orbit-1.3.0-x64.msi',
            downloadUrl: '$baseUrl/downgrade.msi',
            size: payloadBytes.length,
            sha256: payloadSha,
          ),
        );
        await expectLater(
          service.downloadInstaller(downgradeInstaller),
          throwsA(
            isA<AppUpdateException>().having(
              (e) => e.message,
              'message',
              contains('HTTPS'),
            ),
          ),
        );

        // Checksum file redirecting to plain HTTP must be ignored so install is refused.
        final downgradeChecksum = AppReleaseInfo(
          tagName: 'v1.3.0',
          version: '1.3.0',
          title: 'v1.3.0',
          notes: '',
          htmlUrl: 'https://example.com/releases/tag/v1.3.0',
          publishedAt: '2026-12-03T08:00:00Z',
          installerAsset: AppReleaseAsset(
            name: 'Graphite-Orbit-1.3.0-x64.msi',
            downloadUrl: '$baseUrl/actual.msi',
            size: payloadBytes.length,
          ),
          checksumAsset: AppReleaseAsset(
            name: 'Graphite-Orbit-1.3.0-x64.msi.sha256',
            downloadUrl: '$baseUrl/downgrade.sha256',
            size: 100,
          ),
        );
        await expectLater(
          service.downloadInstaller(downgradeChecksum),
          throwsA(
            isA<AppUpdateException>().having(
              (e) => e.message,
              'message',
              contains('SHA-256'),
            ),
          ),
        );

        // Legitimate relative redirect on an allowed host succeeds with SHA-256 verification.
        final validRedirect = AppReleaseInfo(
          tagName: 'v1.3.0',
          version: '1.3.0',
          title: 'v1.3.0',
          notes: '',
          htmlUrl: 'https://example.com/releases/tag/v1.3.0',
          publishedAt: '2026-12-03T08:00:00Z',
          installerAsset: AppReleaseAsset(
            name: 'Graphite-Orbit-1.3.0-x64.msi',
            downloadUrl: '$baseUrl/ok-redirect.msi',
            size: payloadBytes.length,
            sha256: payloadSha,
          ),
        );
        final saved = await service.downloadInstaller(validRedirect);
        expect(File(saved).readAsBytesSync(), payloadBytes);
      }, _DirectHttpOverrides());
    });
  });

  group('SettingsPage, AppUpdateDialog & startup update badge UI', () {
    testWidgets('checks, downloads, verifies, launches MSI installer, and toggles auto-check', (
      tester,
    ) async {
      final msiBytes = utf8.encode('FAKE_MSI_BINARY_PAYLOAD_1_2_0');
      final msiSha = sha256Hex(msiBytes);
      final tempDir = Directory.systemTemp.createTempSync('orbit-update-ui-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final launchedPaths = <String>[];
      var quitCalled = false;

      final fakeRelease = AppReleaseInfo(
        tagName: 'v1.2.0',
        version: '1.2.0',
        title: '剑来 v1.2.0',
        notes: '支持自动检查更新与 Windows MSI 升级。',
        htmlUrl: 'https://github.com/1823616178/termius-app-flutter/releases/tag/v1.2.0',
        publishedAt: '2026-12-03T08:00:00Z',
        installerAsset: AppReleaseAsset(
          name: 'Graphite-Orbit-1.2.0-x64.msi',
          downloadUrl: 'https://example.com/Graphite-Orbit-1.2.0-x64.msi',
          size: msiBytes.length,
          sha256: msiSha,
        ),
      );

      final service = _StubUpdateService(
        currentVersion: '1.0.0',
        release: fakeRelease,
        msiBytes: msiBytes,
        updatesDir: tempDir,
        onLaunch: (path) async {
          launchedPaths.add(path);
          return true;
        },
      );

      final bridge = _UpdateTestBridge();
      final controller = WorkbenchController(bridge, updateService: service);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: AnimatedBuilder(
              animation: controller,
              builder: (_, _) => SettingsPage(
                controller: controller,
                onQuitForUpdate: () async {
                  quitCalled = true;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Current version & auto-check switch render in Settings.
      await tester.ensureVisible(find.text('当前版本 v1.0.0'));
      expect(find.text('当前版本 v1.0.0'), findsOneWidget);
      expect(controller.preferences.autoCheckUpdates, isTrue);

      // Toggle auto-check switch off and verify persistence.
      final autoRow = find.ancestor(
        of: find.text('启动时自动检查更新'),
        matching: find.byType(Container),
      );
      final autoSwitch = find.descendant(of: autoRow.first, matching: find.byType(Switch));
      await tester.ensureVisible(autoSwitch);
      await tester.tap(autoSwitch);
      await tester.pumpAndSettle();
      expect(controller.preferences.autoCheckUpdates, isFalse);
      expect(
        bridge.calls.where((c) => c.$1 == 'savePreferences').last.$2['autoCheckUpdates'],
        isFalse,
      );

      // Click "检查更新" -> discovers v1.2.0 and opens AppUpdateDialog.
      await tester.ensureVisible(find.text('检查更新'));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();

      expect(find.byType(AppUpdateDialog), findsOneWidget);
      expect(find.textContaining('支持自动检查更新与 Windows MSI 升级'), findsOneWidget);

      // Download inside dialog -> transitions to readyToInstall.
      final dialogDownloadBtn = find.descendant(
        of: find.byType(AppUpdateDialog),
        matching: find.text('下载更新'),
      );
      await tester.tap(dialogDownloadBtn);
      await tester.pumpAndSettle();

      expect(controller.updateState.phase, AppUpdatePhase.readyToInstall);
      expect(find.text('安装包已下载并校验通过'), findsOneWidget);

      // Click "立即安装并重启" -> launches MSI and triggers quit callback.
      final installLabel = Platform.isWindows ? '立即安装并重启' : '打开安装包';
      final dialogInstallBtn = find.descendant(
        of: find.byType(AppUpdateDialog),
        matching: find.text(installLabel),
      );
      await tester.tap(dialogInstallBtn);
      await tester.pumpAndSettle();

      expect(launchedPaths, hasLength(1));
      expect(launchedPaths.single, endsWith('Graphite-Orbit-1.2.0-x64.msi'));
      if (Platform.isWindows) {
        expect(quitCalled, isTrue);
      }
    });

    testWidgets('Startup silent auto-check surfaces StatusBar update pill and honors skip', (
      tester,
    ) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('orbit-update-startup-');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final fakeRelease = AppReleaseInfo(
        tagName: 'v1.3.0',
        version: '1.3.0',
        title: '剑来 v1.3.0',
        notes: '新版本说明',
        htmlUrl: 'https://github.com/1823616178/termius-app-flutter/releases/tag/v1.3.0',
        publishedAt: '2026-12-03T09:00:00Z',
        installerAsset: const AppReleaseAsset(
          name: 'Graphite-Orbit-1.3.0-x64.msi',
          downloadUrl: 'https://example.com/Graphite-Orbit-1.3.0-x64.msi',
          size: 128,
        ),
      );

      final service = _StubUpdateService(
        currentVersion: '1.0.0',
        release: fakeRelease,
        msiBytes: const [1, 2, 3, 4],
        updatesDir: tempDir,
      );
      final bridge = _UpdateTestBridge();
      final controller = WorkbenchController(bridge, updateService: service);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        GraphiteOrbitApp(
          controller: controller,
          autoCheckUpdatesOnStartup: true,
        ),
      );
      await tester.pumpAndSettle();

      expect(controller.hasUnignoredUpdate, isTrue);
      expect(find.text('新版本 v1.3.0'), findsOneWidget);

      // Clicking the StatusBar pill opens AppUpdateDialog; skipping hides the badge.
      await tester.tap(find.text('新版本 v1.3.0'));
      await tester.pumpAndSettle();
      expect(find.byType(AppUpdateDialog), findsOneWidget);

      await tester.tap(find.text('忽略此版本'));
      await tester.pumpAndSettle();

      expect(controller.preferences.skippedUpdateVersion, '1.3.0');
      expect(controller.hasUnignoredUpdate, isFalse);
      expect(find.text('新版本 v1.3.0'), findsNothing);
    });
  });
}

class _StubUpdateService extends AppUpdateService {
  _StubUpdateService({
    required super.currentVersion,
    required this.release,
    required this.msiBytes,
    required this.updatesDir,
    this.onLaunch,
  }) : super(
          operatingSystem: 'windows',
          updatesDirResolver: () async => updatesDir,
          installerLauncher: onLaunch,
        );

  final AppReleaseInfo? release;
  final List<int> msiBytes;
  final Directory updatesDir;
  final UpdateInstallerLauncher? onLaunch;

  @override
  Future<AppReleaseInfo?> fetchLatestRelease() async => release;

  @override
  Future<String> downloadInstaller(
    AppReleaseInfo release, {
    void Function(int receivedBytes, int totalBytes)? onProgress,
    AppUpdateCancelToken? cancelToken,
  }) async {
    final file = File('${updatesDir.path}${Platform.pathSeparator}${release.installerAsset!.name}');
    file.writeAsBytesSync(msiBytes, flush: true);
    onProgress?.call(msiBytes.length, msiBytes.length);
    return file.path;
  }
}

class _DirectHttpOverrides extends HttpOverrides {}
