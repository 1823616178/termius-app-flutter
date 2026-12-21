import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/tmux_drawer.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

class _TmuxFakeBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  List<Map<String, dynamic>> sessions = [
    {
      'id': r'$0',
      'name': 'dev-api',
      'windowsCount': 2,
      'attached': 1,
      'createdEpoch': 1700000000,
      'activityEpoch': 1700000500,
      'windows': [
        {
          'id': '@0',
          'index': 0,
          'name': 'editor',
          'active': true,
          'panes': 1,
          'currentCommand': 'nvim',
          'currentPath': '/srv/api',
        },
        {
          'id': '@1',
          'index': 1,
          'name': 'server',
          'active': false,
          'panes': 2,
          'currentCommand': 'node',
          'currentPath': '/srv/api',
        },
      ],
    },
    {
      'id': r'$1',
      'name': 'train',
      'windowsCount': 1,
      'attached': 0,
      'createdEpoch': 1700000100,
      'activityEpoch': 1700000600,
      'windows': [
        {
          'id': '@2',
          'index': 0,
          'name': 'gpu',
          'active': true,
          'panes': 1,
          'currentCommand': 'python3',
          'currentPath': '/home/ml',
        },
      ],
    },
  ];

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
          'name': 'Prod Server',
          'address': '10.0.0.8',
          'port': 22,
          'username': 'root',
          'auth': 'password',
          'keepalive': 30,
          'group': '',
          'notes': '',
          'favorite': false,
          'hasPassword': true,
          'updatedAt': '2026-12-01T00:00:00Z',
        },
      ],
      'encryption': {'available': true, 'backend': 'dpapi'},
    });
  }

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    switch (method) {
      case 'listHosts':
      case 'listGroups':
      case 'listKnownHosts':
      case 'listTunnels':
      case 'listTunnelStatuses':
      case 'listLocalShells':
      case 'listTerminalAdapters':
        return const <dynamic>[];
      case 'openSshSession':
      case 'openMultiplexedSession':
        return {
          'id': payload['sessionId'],
          'title': payload['title'] ?? 'Prod Server',
          'address': '10.0.0.8',
          'port': 22,
          'username': 'root',
          'mode': 'shell',
        };
      case 'listTmuxSessions':
        return {
          'installed': true,
          'serverRunning': sessions.isNotEmpty,
          'version': 'tmux 3.4',
          'sessions': sessions,
        };
      case 'createTmuxSession':
        sessions = [
          ...sessions,
          {
            'id': r'$2',
            'name': payload['name'],
            'windowsCount': 1,
            'attached': 0,
            'createdEpoch': 1700001000,
            'activityEpoch': 1700001000,
            'windows': const [],
          },
        ];
        return {'ok': true};
      case 'killTmuxSession':
        sessions = sessions.where((s) => s['id'] != payload['target']).toList();
        return {'ok': true};
      case 'detachTmuxSession':
      case 'renameTmuxSession':
      case 'sendTerminalInput':
      case 'setTerminalVisibility':
      case 'resizeTerminal':
      case 'closeSession':
        return {'ok': true};
      default:
        return {'ok': true};
    }
  }

  @override
  ViewportSnapshot? getViewportSnapshot(
    String sessionId,
    int lastGeneration, {
    void Function()? onBusy,
  }) => null;

  @override
  Future<void> shutdown() async {
    await _events.close();
  }

  @override
  void dispose() {
    unawaited(_events.close());
  }
}

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-tmux-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  testWidgets('TmuxDrawer lists sessions and opens multiplexed tab on click', (tester) async {
    _mockSupportDirectory();
    final bridge = _TmuxFakeBridge();
    final ctrl = WorkbenchController(bridge);
    await ctrl.initialize();

    final host = ctrl.hosts.first;
    await ctrl.openHostTab(host);
    final sourcePane = ctrl.focusedPane!;
    expect(sourcePane.state, 'running');

    ctrl.toggleTmuxDrawer(pane: sourcePane);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 640,
            child: ListenableBuilder(
              listenable: ctrl,
              builder: (_, _) => TmuxDrawer(controller: ctrl),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('dev-api'), findsOneWidget);
    expect(find.text('train'), findsOneWidget);
    expect(find.text('tmux 3.4'), findsOneWidget);

    // Click session 'train' -> should open a multiplexed tab attaching to $1
    await tester.tap(find.text('train'));
    await tester.pumpAndSettle();

    final muxCall = bridge.calls.where((c) => c.$1 == 'openMultiplexedSession').toList();
    expect(muxCall, hasLength(1));
    expect(muxCall.first.$2['parentSessionId'], sourcePane.sessionId);
    expect(muxCall.first.$2['tmuxTarget'], r'$1');
    expect(ctrl.tabs.length, 2);

    // Also verify attaching inside current pane sends inline attach command.
    await ctrl.attachTmuxSession(
      sourcePane,
      ctrl.tmuxResultFor(sourcePane.sessionId)!.sessions.first,
      mode: TmuxAttachMode.currentPane,
    );
    final inputCalls = bridge.calls.where((c) => c.$1 == 'sendTerminalInput').toList();
    expect(inputCalls, isNotEmpty);
    expect(inputCalls.last.$2['data'], contains('tmux attach-session'));

    // Expand windows on first session card
    expect(find.byIcon(LucideIcons.chevronRight), findsWidgets);

    ctrl.dispose();
  });
}
