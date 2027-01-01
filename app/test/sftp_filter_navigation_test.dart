import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/sftp_drawer.dart';
import 'package:graphite_orbit/widgets/sftp_local_pane.dart';
import 'package:path/path.dart' as p;

class _SftpFilterBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  int _sftpSeq = 0;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  void emit(Map<String, dynamic> event) => _events.add(event);

  @override
  Future<BootstrapModel> initialize(String appDataDir) async =>
      BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    switch (method) {
      case 'listHosts':
      case 'listGroups':
      case 'listTunnels':
      case 'listKnownHosts':
        return const <dynamic>[];
      case 'openSshSession':
        return {'id': payload['sessionId']};
      case 'openSftp':
        return {'sftpSessionId': 'sftp-${++_sftpSeq}', 'home': '/srv'};
      case 'sftpStatFs':
        return {'supported': false};
      case 'sftpList':
        final path = payload['path'] as String? ?? '/srv';
        if (path == '/srv/logs') {
          return {
            'path': '/srv/logs',
            'parentPath': '/srv',
            'entries': [
              {
                'name': 'app.log',
                'path': '/srv/logs/app.log',
                'kind': 'file',
                'size': 256,
                'mode': 420,
                'permissions': 'rw-r--r--',
                'mtime': 1700000000,
                'uid': 0,
                'gid': 0,
              },
              {
                'name': 'archive',
                'path': '/srv/logs/archive',
                'kind': 'directory',
                'size': 4096,
                'mode': 493,
                'permissions': 'rwxr-xr-x',
                'mtime': 1700000000,
                'uid': 0,
                'gid': 0,
              },
            ],
          };
        }
        return {
          'path': '/srv',
          'parentPath': '/',
          'entries': [
            {
              'name': 'logs',
              'path': '/srv/logs',
              'kind': 'directory',
              'size': 4096,
              'mode': 493,
              'permissions': 'rwxr-xr-x',
              'mtime': 1700000000,
              'uid': 0,
              'gid': 0,
            },
            {
              'name': 'config.yaml',
              'path': '/srv/config.yaml',
              'kind': 'file',
              'size': 128,
              'mode': 420,
              'permissions': 'rw-r--r--',
              'mtime': 1700000000,
              'uid': 0,
              'gid': 0,
            },
          ],
        };
      default:
        return const <String, dynamic>{};
    }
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

void main() {
  testWidgets(
    'SftpDrawer clears filter when entering a subdirectory and preserves it on same-dir refresh',
    (tester) async {
      final bridge = _SftpFilterBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await controller.openQuickConnect(username: 'root', address: '127.0.0.1');
      final pane = controller.focusedPane!..state = 'running';
      await controller.toggleSftpDrawer(pane: pane);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 640,
              child: ListenableBuilder(
                listenable: controller,
                builder: (_, _) => SftpDrawer(controller: controller),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('logs'), findsOneWidget);
      expect(find.text('config.yaml'), findsOneWidget);

      // Type a filter matching only the 'logs' directory.
      final filterField = find.byType(TextField);
      await tester.enterText(filterField, 'logs');
      await tester.pumpAndSettle();

      expect(find.text('logs'), findsAtLeastNWidgets(1));
      expect(find.text('config.yaml'), findsNothing);

      // Refreshing the same directory preserves the filter.
      await controller.refreshSftp();
      await tester.pumpAndSettle();
      expect(controller.sftpFilter, 'logs');
      expect(find.text('config.yaml'), findsNothing);

      // Double-tap into the filtered 'logs' directory -> filter must clear and show contents.
      final logsRow = find.byKey(const ValueKey('drw-sftp-/srv/logs'));
      await tester.tap(logsRow);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(logsRow);
      await tester.pumpAndSettle();

      expect(controller.sftpPath, '/srv/logs');
      expect(controller.sftpFilter, isEmpty);
      expect(tester.widget<TextField>(filterField).controller?.text, isEmpty);
      expect(find.text('app.log'), findsOneWidget);
      expect(find.text('archive'), findsOneWidget);

      // Filtering with zero matches shows empty-filter message and reset button.
      await tester.enterText(filterField, 'no-such-file');
      await tester.pumpAndSettle();
      expect(find.text('没有符合筛选条件的条目'), findsOneWidget);
      await tester.tap(find.text('清除筛选'));
      await tester.pumpAndSettle();
      expect(controller.sftpFilter, isEmpty);
      expect(find.text('app.log'), findsOneWidget);
    },
  );

  testWidgets(
    'SftpLocalPane clears filter when entering a subdirectory',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('orbit-sftp-local-filter-');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final sub = Directory(p.join(root.path, 'logs'))..createSync();
      File(p.join(root.path, 'readme.txt')).writeAsStringSync('hi');
      File(p.join(sub.path, 'inner.txt')).writeAsStringSync('inside');

      final controller = WorkbenchController(_SftpFilterBridge());
      addTearDown(controller.dispose);
      final paneKey = GlobalKey<SftpLocalExplorerPaneState>();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: SizedBox(
              width: 480,
              height: 600,
              child: SftpLocalExplorerPane(
                key: paneKey,
                controller: controller,
                remoteReady: false,
                initialPath: '',
                onUploadToRemote: (_) async {},
                onDownloadFromRemoteDrop: (_, _) async {},
                onDirectoryChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() => paneKey.currentState!.refresh(path: root.path));
      await tester.pumpAndSettle();

      expect(find.text('logs'), findsOneWidget);
      expect(find.text('readme.txt'), findsOneWidget);

      final filterField = find.byType(TextField);
      await tester.enterText(filterField, 'logs');
      await tester.pumpAndSettle();
      expect(find.text('readme.txt'), findsNothing);

      await tester.runAsync(() => paneKey.currentState!.refresh(path: sub.path));
      await tester.pumpAndSettle();

      expect(tester.widget<TextField>(filterField).controller?.text, isEmpty);
      expect(find.text('inner.txt'), findsOneWidget);
    },
  );

  test(
    'SFTP reconnect and SSH disconnect events release external-edit watchers',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tempDir = Directory.systemTemp.createTempSync('orbit-sftp-watch-');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        pathProvider,
        (call) async => tempDir.path,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

      final bridge = _SftpFilterBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openQuickConnect(username: 'root', address: '127.0.0.1');
      final pane = controller.focusedPane!..state = 'running';
      await controller.toggleSftpDrawer(pane: pane);

      final tab = controller.activeSftpTab!;
      final firstSftpId = tab.sftpSessionId!;
      final dummyFile = File(p.join(Directory.systemTemp.path, 'orbit_watch_dummy.txt'));

      controller.attachExternalEditWatchForTest(
        firstSftpId,
        '/srv/config.yaml',
        dummyFile,
      );
      expect(controller.activeExternalEditWatchCount, 1);

      // Reconnecting the SFTP tab replaces the SFTP session and must release old watches.
      await controller.reconnectSftpTab(tab.tabId);
      expect(controller.activeExternalEditWatchCount, 0);
      final secondSftpId = tab.sftpSessionId!;
      expect(secondSftpId, isNot(firstSftpId));

      // Re-attach a watch to the new session and simulate an unexpected SSH exit event.
      controller.attachExternalEditWatchForTest(
        secondSftpId,
        '/srv/config.yaml',
        dummyFile,
      );
      expect(controller.activeExternalEditWatchCount, 1);

      bridge.emit({
        'type': 'sessionState',
        'sessionId': pane.sessionId,
        'state': 'exited',
        'message': 'connection lost',
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.activeExternalEditWatchCount, 0);
    },
  );
}
