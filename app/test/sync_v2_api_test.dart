import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/sync_page.dart';

class _MockSyncBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final calls = <(String, Map<String, dynamic>)>[];
  Future<dynamic> Function(String method, Map<String, dynamic> payload)? handler;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async {
    return BootstrapModel.fromJson({
      'platform': 'windows',
      'hosts': [
        {
          'id': 'h-1',
          'name': 'Prod API',
          'address': '10.0.0.10',
          'port': 22,
          'username': 'root',
          'auth': 'password',
          'keepalive': 30,
          'groupId': 'g-prod',
          'group': '生产环境',
          'notes': '',
          'favorite': false,
          'hasPassword': true,
          'updatedAt': '2026-12-16T00:00:00.000Z',
        },
      ],
      'groups': [
        {
          'id': 'g-prod',
          'name': '生产环境',
          'color': '#4F8CFF',
          'updatedAt': '2026-12-16T00:00:00.000Z',
        },
      ],
      'knownHosts': const [],
      'preferences': const AppPreferencesModel().toJson(),
      'encryption': {'available': true, 'backend': 'dpapi'},
      'agentAvailable': true,
      'legacyDbDetected': false,
      'localShells': const [],
      'tunnels': const [],
      'tunnelStatuses': const [],
    });
  }

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    final fn = handler;
    if (fn != null) {
      return fn(method, payload);
    }
    return <String, dynamic>{};
  }

  @override
  ViewportSnapshot? getViewportSnapshot(
    String sessionId,
    int lastGeneration, {
    void Function()? onBusy,
  }) =>
      null;

  @override
  Future<void> shutdown() async {
    await _events.close();
  }

  @override
  void dispose() {
    unawaited(_events.close());
  }
}

void _mockPathProvider() {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final tmp = Directory.systemTemp.createTempSync('orbit_sync_ui_test_');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async => tmp.path);
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (tmp.existsSync()) {
      tmp.deleteSync(recursive: true);
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('SyncPage displays server meta, v2 capabilities, paginated revisions, and full api-v1 actions', (
    tester,
  ) async {
    _mockPathProvider();
    await tester.binding.setSurfaceSize(const Size(1280, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _MockSyncBridge();
    bridge.handler = (method, payload) async {
      switch (method) {
        case 'syncGetStatus':
          return <String, dynamic>{
            'phase': 'synced',
            'signedIn': true,
            'vaultConfigured': true,
            'vaultUnlocked': true,
            'vaultId': 'vault-v2-id',
            'keyVersion': 1,
            'email': 'ops@example.com',
            'serverUrl': 'https://sync.example.com',
            'deviceId': 'dev-1',
            'deviceName': 'Workstation',
            'lastRevision': '5',
            'lastSyncAt': '2026-12-16T00:00:00.000Z',
            'capabilities': <String, dynamic>{
              'passwordSyncSupported': true,
              'privateKeySyncSupported': false,
              'hostGroupSyncSupported': true,
              'supportedSchemaVersion': 2,
              'keySyncReason': 'Agent mode',
            },
          };
        case 'syncGetDefaults':
          return <String, dynamic>{
            'serverUrl': 'https://sync.example.com',
            'email': 'ops@example.com',
            'rememberEmail': true,
            'keepSignedIn': true,
            'encryptionAvailable': true,
          };
        case 'syncGetServerMeta':
          return <String, dynamic>{
            'maintenanceMode': true,
            'clientAnnouncement': 'Planned maintenance tonight 02:00 UTC',
            'registrationEnabled': false,
            'invitationRequired': true,
          };
        case 'syncListDevices':
          return <dynamic>[
            <String, dynamic>{
              'id': 'dev-1',
              'name': 'Workstation',
              'platform': 'win32',
              'appVersion': '1.4.0',
              'createdAt': '2026-12-01T00:00:00.000Z',
              'lastSeenAt': '2026-12-16T00:00:00.000Z',
              'current': true,
            },
          ];
        case 'syncListRevisions':
          if (payload['beforeRevision'] == '4') {
            return <String, dynamic>{
              'items': <dynamic>[
                <String, dynamic>{
                  'revision': '3',
                  'schemaVersion': 1,
                  'keyVersion': 1,
                  'algorithm': 'AES-256-GCM',
                  'ciphertextHash': 'abc3',
                  'createdAt': '2026-12-15T00:00:00.000Z',
                  'createdByDeviceName': 'Workstation',
                },
              ],
              'pagination': <String, dynamic>{
                'limit': 20,
                'hasMore': false,
                'nextBeforeRevision': null,
              },
            };
          }
          return <String, dynamic>{
            'items': <dynamic>[
              <String, dynamic>{
                'revision': '4',
                'schemaVersion': 2,
                'keyVersion': 1,
                'algorithm': 'AES-256-GCM',
                'ciphertextHash': 'abc4',
                'createdAt': '2026-12-16T00:00:00.000Z',
                'createdByDeviceName': 'Workstation',
              },
            ],
            'pagination': <String, dynamic>{
              'limit': 20,
              'hasMore': true,
              'nextBeforeRevision': '4',
            },
          };
        case 'syncClearRevisions':
          return <String, dynamic>{'currentRevision': '5', 'deletedRevisions': 2};
        case 'syncRenameDevice':
          return <dynamic>[
            <String, dynamic>{
              'id': 'dev-1',
              'name': payload['name'],
              'platform': 'win32',
              'appVersion': '1.4.0',
              'createdAt': '2026-12-01T00:00:00.000Z',
              'lastSeenAt': '2026-12-16T00:00:00.000Z',
              'current': true,
            },
          ];
        case 'listHosts':
          return <dynamic>[
            <String, dynamic>{
              'id': 'h-1',
              'name': 'Prod API',
              'address': '10.0.0.10',
              'port': 22,
              'username': 'root',
              'auth': 'password',
              'keepalive': 30,
              'groupId': null,
              'group': '',
              'notes': '',
              'favorite': false,
              'hasPassword': true,
              'updatedAt': '2026-12-16T00:00:00.000Z',
            },
          ];
        case 'listGroups':
        case 'listTunnels':
        case 'listKnownHosts':
          return const <dynamic>[];
        default:
          return <String, dynamic>{};
      }
    };

    final ctrl = WorkbenchController(bridge);
    await ctrl.initialize();
    expect(ctrl.syncStatus.signedIn, isTrue);
    expect(ctrl.hosts.single.groupId, 'g-prod');
    expect(ctrl.syncStatus.supportedSchemaVersion, 2);
    expect(ctrl.syncStatus.hostGroupSyncSupported, isTrue);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: ctrl,
            builder: (_, _) => SyncPage(controller: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Server meta banners rendered from GET /api/v1/meta
    expect(find.text('同步服务器维护中'), findsOneWidget);
    expect(find.text('Planned maintenance tonight 02:00 UTC'), findsOneWidget);
    expect(find.textContaining('SyncDocument v2'), findsOneWidget);
    expect(find.text('退出全部设备'), findsOneWidget);
    expect(find.text('修改登录密码'), findsOneWidget);
    expect(find.text('注销账号'), findsOneWidget);
    expect(find.text('修改主密码'), findsOneWidget);
    expect(find.text('轮换密钥'), findsOneWidget);
    expect(find.text('删除云端保管库'), findsOneWidget);

    // Switch to revisions tab and test cursor pagination + schema version badges
    await tester.ensureVisible(find.text('历史快照 (1)'));
    await tester.tap(find.text('历史快照 (1)'));
    await tester.pumpAndSettle();

    expect(find.textContaining('rev-4 · 协议 v2'), findsOneWidget);
    expect(find.text('加载更多历史快照'), findsOneWidget);

    await tester.ensureVisible(find.text('加载更多历史快照'));
    await tester.tap(find.text('加载更多历史快照'));
    await tester.pumpAndSettle();

    expect(find.textContaining('rev-3 · 协议 v1'), findsOneWidget);
    expect(find.text('加载更多历史快照'), findsNothing);
    expect(
      bridge.calls.any((c) => c.$1 == 'syncListRevisions' && c.$2['beforeRevision'] == '4'),
      isTrue,
    );

    // Verify clear revisions & rename device controller methods work
    expect(await ctrl.syncClearRevisions(), isTrue);
    expect(ctrl.syncRevisions, isEmpty);
    expect(await ctrl.syncRenameDevice('dev-1', 'Renamed PC'), isTrue);
    expect(ctrl.syncDevices.single.name, 'Renamed PC');

    // Deleting currently selected group resets selectedGroup and refreshes tunnels
    ctrl.setSelectedGroup('生产环境');
    await ctrl.deleteGroup('g-prod');
    expect(ctrl.selectedGroup, '');
    expect(bridge.calls.any((c) => c.$1 == 'listTunnels'), isTrue);

    ctrl.dispose();
  });

  testWidgets('SyncPage renders English copy when locale is en-US', (
    tester,
  ) async {
    _mockPathProvider();
    await tester.binding.setSurfaceSize(const Size(1280, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _MockSyncBridge();
    bridge.handler = (method, payload) async {
      switch (method) {
        case 'syncGetStatus':
          return <String, dynamic>{
            'phase': 'synced',
            'signedIn': true,
            'vaultConfigured': true,
            'vaultUnlocked': true,
            'vaultId': 'vault-v2-id',
            'keyVersion': 1,
            'email': 'ops@example.com',
            'serverUrl': 'https://sync.example.com',
            'deviceId': 'dev-1',
            'deviceName': 'Workstation',
            'capabilities': <String, dynamic>{
              'passwordSyncSupported': true,
              'privateKeySyncSupported': false,
              'hostGroupSyncSupported': true,
              'supportedSchemaVersion': 2,
            },
          };
        case 'syncGetDefaults':
          return <String, dynamic>{
            'serverUrl': 'https://sync.example.com',
            'email': 'ops@example.com',
            'rememberEmail': true,
            'keepSignedIn': true,
            'encryptionAvailable': true,
          };
        case 'syncGetServerMeta':
          return <String, dynamic>{
            'maintenanceMode': true,
            'clientAnnouncement': 'Planned maintenance tonight 02:00 UTC',
            'registrationEnabled': false,
            'invitationRequired': true,
          };
        case 'syncListDevices':
          return <dynamic>[];
        case 'syncListRevisions':
          return <String, dynamic>{
            'items': <dynamic>[],
            'pagination': <String, dynamic>{
              'limit': 20,
              'hasMore': false,
              'nextBeforeRevision': null,
            },
          };
        case 'listHosts':
        case 'listGroups':
        case 'listTunnels':
        case 'listKnownHosts':
          return const <dynamic>[];
        default:
          return <String, dynamic>{};
      }
    };

    final ctrl = WorkbenchController(bridge);
    await ctrl.initialize();
    await ctrl.updatePreferences(ctrl.preferences.copyWith(locale: 'en-US'));

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: ctrl,
            builder: (_, _) => SyncPage(controller: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync server under maintenance'), findsOneWidget);
    expect(find.text('同步服务器维护中'), findsNothing);
    expect(find.text('Sign out all devices'), findsOneWidget);
    expect(find.text('退出全部设备'), findsNothing);

    ctrl.dispose();
  });

  testWidgets(
    'SyncPage renders full high-schema read-only banner with version in zh-CN and en-US',
    (tester) async {
      _mockPathProvider();
      await tester.binding.setSurfaceSize(const Size(1280, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = _MockSyncBridge();
      bridge.handler = (method, payload) async {
        switch (method) {
          case 'syncGetStatus':
            return <String, dynamic>{
              'phase': 'read_only',
              'signedIn': true,
              'vaultConfigured': true,
              'vaultUnlocked': true,
              'vaultId': 'vault-v3-id',
              'keyVersion': 1,
              'email': 'ops@example.com',
              'serverUrl': 'https://sync.example.com',
              'deviceId': 'dev-1',
              'deviceName': 'Workstation',
              'readOnlyRemoteSchema': true,
              'remoteSchemaVersion': 3,
              'capabilities': <String, dynamic>{
                'passwordSyncSupported': true,
                'privateKeySyncSupported': false,
                'hostGroupSyncSupported': true,
                'supportedSchemaVersion': 2,
              },
            };
          case 'syncGetDefaults':
            return <String, dynamic>{
              'serverUrl': 'https://sync.example.com',
              'email': 'ops@example.com',
              'rememberEmail': true,
              'keepSignedIn': true,
              'encryptionAvailable': true,
            };
          case 'syncGetServerMeta':
            return <String, dynamic>{};
          case 'syncListDevices':
            return <dynamic>[];
          case 'syncListRevisions':
            return <String, dynamic>{
              'items': <dynamic>[],
              'pagination': <String, dynamic>{
                'limit': 20,
                'hasMore': false,
                'nextBeforeRevision': null,
              },
            };
          case 'listHosts':
          case 'listGroups':
          case 'listTunnels':
          case 'listKnownHosts':
            return const <dynamic>[];
          default:
            return <String, dynamic>{};
        }
      };

      final ctrl = WorkbenchController(bridge);
      await ctrl.initialize();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ctrl,
              builder: (_, _) => SyncPage(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          '云端同步文档版本 v3 高于当前客户端支持版本，已暂停写入以防止覆盖高版本数据。',
        ),
        findsOneWidget,
      );

      await ctrl.updatePreferences(ctrl.preferences.copyWith(locale: 'en-US'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'The cloud sync document version v3 is newer than this client supports, so writes are paused to protect the newer data.',
        ),
        findsOneWidget,
      );

      ctrl.dispose();
    },
  );
}
