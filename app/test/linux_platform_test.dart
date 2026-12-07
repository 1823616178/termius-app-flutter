import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/utils/app_update_service.dart';
import 'package:graphite_orbit/utils/platform_file_io.dart';
import 'package:graphite_orbit/widgets/identities_page.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/main.dart';
import 'package:window_manager/window_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Linux Secret Service channel injects AES-256-GCM master key into Rust FFI vault',
    () async {
      const vaultChannel = MethodChannel('com.graphite.orbit/linux_vault');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final testKey = Uint8List.fromList(List<int>.generate(32, (i) => (i * 7 + 13) & 0xff));
      messenger.setMockMethodCallHandler(vaultChannel, (call) async {
        expect(call.method, 'getOrCreateMasterKey');
        return <String, dynamic>{
          'backend': 'secret-service',
          'key': Uint8List.fromList(testKey),
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(vaultChannel, null));

      final dir = await Directory.systemTemp.createTemp('orbit_linux_vault_test_');
      final bridge = OrbitBridge.open();
      try {
        final boot = await bridge.initialize(dir.path);
        expect(boot.platform, 'linux');
        expect(boot.encryptionAvailable, isTrue);
        expect(boot.encryptionBackend, 'secret-service');

        final saved = await bridge.invoke('saveHost', {
          'name': 'linux-vault-node',
          'address': '10.20.30.40',
          'port': 22,
          'username': 'ubuntu',
          'auth': 'password',
          'keepalive': 30,
          'group': '',
          'notes': '',
          'favorite': false,
          'password': 'LinuxKeyringSecret!2026',
          'savePassword': true,
          'clearPassword': false,
        }) as Map<String, dynamic>;
        final host = HostModel.fromJson(saved);
        expect(host.hasPassword, isTrue);

        // Verify password is not stored in plaintext in SQLite.
        final dbBytes = await File('${dir.path}/orbit.sqlite').readAsBytes();
        expect(
          utf8.decode(dbBytes, allowMalformed: true),
          isNot(contains('LinuxKeyringSecret!2026')),
        );
      } finally {
        await bridge.shutdown();
        await dir.delete(recursive: true);
      }
    },
    skip: !Platform.isLinux,
  );

  test(
    'Linux AppUpdateService verifies linuxAmd64 checksum from latest.json manifest',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final debBytes = List<int>.generate(2048, (i) => (i * 17 + 3) & 0xff);
        final validSha = sha256Hex(debBytes);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        final base = 'http://127.0.0.1:${server.port}';

        server.listen((req) async {
          if (req.uri.path == '/releases/latest') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({
              'tag_name': 'v2.1.0',
              'name': '剑来 v2.1.0',
              'body': 'Linux DEB manifest test',
              'html_url': 'https://github.com/1823616178/termius-app-flutter/releases/tag/v2.1.0',
              'published_at': '2026-12-07T08:00:00Z',
              'assets': [
                {
                  'name': 'Graphite-Orbit-2.1.0-arm64.deb',
                  'browser_download_url': '$base/download/arm64.deb',
                  'size': 100,
                },
                {
                  'name': 'Graphite-Orbit-2.1.0-amd64.deb',
                  'browser_download_url': '$base/download/amd64.deb',
                  'size': debBytes.length,
                },
                {
                  'name': 'latest.json',
                  'browser_download_url': '$base/download/latest.json',
                  'size': 256,
                },
              ],
            }));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/download/latest.json') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({
              'version': '2.1.0',
              'linuxAmd64': {
                'fileName': 'Graphite-Orbit-2.1.0-amd64.deb',
                'sha256': validSha,
              },
            }));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/download/amd64.deb') {
            req.response.headers.contentLength = debBytes.length;
            req.response.add(debBytes);
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final tempDir = Directory.systemTemp.createTempSync('orbit-linux-upd-');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final service = AppUpdateService(
          currentVersion: '2.0.0',
          operatingSystem: 'linux',
          latestReleaseEndpoint: Uri.parse('$base/releases/latest'),
          updatesDirResolver: () async => tempDir,
        );
        final release = await service.fetchLatestRelease();
        expect(release, isNotNull);
        final expectedName = (Platform.version.toLowerCase().contains('arm64') ||
                Platform.version.toLowerCase().contains('aarch64'))
            ? 'Graphite-Orbit-2.1.0-arm64.deb'
            : 'Graphite-Orbit-2.1.0-amd64.deb';
        expect(release!.installerAsset?.name, expectedName);
        if (expectedName.endsWith('amd64.deb')) {
          final file = await service.downloadInstaller(release);
          expect(File(file).existsSync(), isTrue);
          expect(await computeFileSha256(File(file)), validSha);
        }
      }, _DirectHttpOverrides());
    },
  );

  test(
    'posixQuickJumpRoots returns root directory on Linux/macOS and is empty on Windows',
    () {
      final roots = posixQuickJumpRoots();
      if (Platform.isWindows) {
        expect(roots, isEmpty);
      } else if (Platform.isLinux || Platform.isMacOS) {
        expect(roots.any((r) => r.path == '/'), isTrue);
      }
    },
  );

  testWidgets(
    'Linux desktop wraps shell in DragToResizeArea and disables edges when maximized',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('orbit-linux-frame-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      const windowChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      messenger.setMockMethodCallHandler(pathProvider, (_) async => temp.path);
      messenger.setMockMethodCallHandler(windowChannel, (_) async => true);
      messenger.setMockMethodCallHandler(trayChannel, (_) async => true);
      addTearDown(() {
        messenger.setMockMethodCallHandler(pathProvider, null);
        messenger.setMockMethodCallHandler(windowChannel, null);
        messenger.setMockMethodCallHandler(trayChannel, null);
      });

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final ctrl = WorkbenchController(_StubLinuxBridge());
      await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
      await tester.pumpAndSettle();

      final finder = find.byKey(const ValueKey('linux-window-resize-frame'));
      expect(finder, findsOneWidget);
      expect(tester.widget<DragToResizeArea>(finder).enableResizeEdges, isNull);

      const codec = StandardMethodCodec();
      await messenger.handlePlatformMessage(
        windowChannel.name,
        codec.encodeMethodCall(
          const MethodCall('onEvent', {'eventName': 'maximize'}),
        ),
        (_) {},
      );
      await tester.pump();
      expect(tester.widget<DragToResizeArea>(finder).enableResizeEdges, isEmpty);

      await messenger.handlePlatformMessage(
        windowChannel.name,
        codec.encodeMethodCall(
          const MethodCall('onEvent', {'eventName': 'unmaximize'}),
        ),
        (_) {},
      );
      await tester.pump();
      expect(tester.widget<DragToResizeArea>(finder).enableResizeEdges, isNull);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(body: IdentitiesPage(controller: ctrl)),
        ),
      );
      await tester.pump();
      expect(find.textContaining('GNOME Keyring / KWallet'), findsOneWidget);
      expect(find.textContaining('ssh-agent -s'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isLinux,
  );
}

class _DirectHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

class _StubLinuxBridge implements OrbitBridge {
  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  Future<BootstrapModel> initialize(String appDataDir) async =>
      BootstrapModel.fromJson({
        'platform': 'linux',
        'hosts': const <dynamic>[],
        'groups': const <dynamic>[],
        'knownHosts': const <dynamic>[],
        'encryption': {'available': false, 'backend': 'unavailable'},
        'agentAvailable': false,
      });

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async =>
      const <String, dynamic>{};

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
  void dispose() {}
}
