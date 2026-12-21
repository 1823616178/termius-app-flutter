import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/command_palette.dart';

class _ProductivityFakeBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  void emit(Map<String, dynamic> ev) => _events.add(ev);

  static const _hostsData = [
    {
      'id': 'h-a',
      'name': 'Web-01',
      'address': '10.0.0.1',
      'port': 22,
      'username': 'root',
      'auth': 'password',
      'keepalive': 30,
      'group': 'Prod',
      'notes': '',
      'favorite': true,
      'hasPassword': true,
      'updatedAt': '2026-12-01T00:00:00Z',
    },
    {
      'id': 'h-b',
      'name': 'Web-02',
      'address': '10.0.0.2',
      'port': 22,
      'username': 'root',
      'auth': 'password',
      'keepalive': 30,
      'group': 'Prod',
      'notes': '',
      'favorite': false,
      'hasPassword': true,
      'updatedAt': '2026-12-01T00:00:00Z',
    },
  ];

  @override
  Future<BootstrapModel> initialize(String appDataDir) async {
    return BootstrapModel.fromJson({
      'platform': 'windows',
      'hosts': _hostsData,
      'snippets': [
        {
          'id': 'sn-1',
          'name': 'Nginx Tail',
          'group': 'Ops',
          'command': 'tail -n {{lines:50}} /var/log/{{service:nginx}}/error.log',
          'description': 'View service logs',
          'autoExecute': true,
          'favorite': true,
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
        return _hostsData;
      case 'listGroups':
      case 'listKnownHosts':
      case 'listTunnels':
      case 'listTunnelStatuses':
      case 'listLocalShells':
      case 'listTerminalAdapters':
      case 'listSshKeys':
      case 'listSnippets':
        return const <dynamic>[];
      case 'openSshSession':
        return {
          'id': payload['sessionId'],
          'title': payload['hostId'] == 'h-a' ? 'Web-01' : 'Web-02',
          'address': '10.0.0.1',
          'port': 22,
          'username': 'root',
          'mode': 'shell',
        };
      case 'openSftp':
        return {'sftpSessionId': 'sftp-1', 'home': '/root'};
      case 'sftpList':
        return {
          'path': payload['path'] ?? '/root',
          'entries': const <dynamic>[],
        };
      case 'startSessionRecording':
        return {
          'active': true,
          'path': payload['path'],
          'format': payload['format'] ?? 'cast',
          'bytesWritten': 64,
          'startedAtMs': 1700000000000,
        };
      case 'stopSessionRecording':
        return {
          'active': false,
          'path': '/tmp/demo.cast',
          'format': 'cast',
          'bytesWritten': 512,
          'startedAtMs': 1700000000000,
        };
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
  Future<void> shutdown() async => _events.close();

  @override
  void dispose() => unawaited(_events.close());
}

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-prod-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  test('Snippet variable extraction and rendering support defaults and overrides', () {
    const cmd = 'journalctl -u {{service:nginx}} -n {{lines:100}} --since {{when}}';
    final vars = extractSnippetVariables(cmd);
    expect(vars.map((v) => v.name).toList(), ['service', 'lines', 'when']);
    expect(vars[0].defaultValue, 'nginx');
    expect(vars[1].defaultValue, '100');
    expect(vars[2].defaultValue, '');

    final rendered = renderSnippetCommand(cmd, {
      'service': 'postgresql',
      'when': '1h',
    });
    expect(rendered, 'journalctl -u postgresql -n 100 --since 1h');
  });

  testWidgets('Broadcast input fans out across running panes, recording tracks status, and SFTP follows OSC 7 CWD', (tester) async {
    _mockSupportDirectory();
    final bridge = _ProductivityFakeBridge();
    final ctrl = WorkbenchController(bridge);
    await ctrl.initialize();

    await ctrl.openHostTab(ctrl.hosts[0]);
    final paneA = ctrl.focusedPane!;
    await ctrl.openHostTab(ctrl.hosts[1], splitInActiveTab: true);
    final paneB = ctrl.focusedPane!;

    // 1. Broadcast input sends to BOTH panes
    ctrl.toggleBroadcastMode(triggerPane: paneA);
    expect(ctrl.broadcastEnabled, isTrue);
    expect(ctrl.broadcastSessionIds, containsAll([paneA.sessionId, paneB.sessionId]));

    bridge.calls.clear();
    await ctrl.sendInput(paneA.sessionId, 'uptime\r');
    final inputCalls = bridge.calls.where((c) => c.$1 == 'sendTerminalInput').toList();
    expect(inputCalls.map((c) => c.$2['sessionId']).toSet(), {paneA.sessionId, paneB.sessionId});

    ctrl.disableBroadcastMode();
    expect(ctrl.broadcastEnabled, isFalse);

    // 2. Session recording lifecycle
    final rec = await ctrl.startSessionRecording(
      paneA.sessionId,
      path: '/tmp/demo.cast',
      format: 'cast',
    );
    expect(rec?.active, isTrue);
    expect(ctrl.recordingFor(paneA.sessionId)?.active, isTrue);
    await ctrl.stopSessionRecording(paneA.sessionId);
    expect(ctrl.recordingFor(paneA.sessionId), isNull);

    // 3. SFTP auto-follow terminal CWD via OSC 7 event
    await ctrl.toggleSftpDrawer(pane: paneA);
    ctrl.toggleSftpAutoFollowCwd();
    expect(ctrl.sftpAutoFollowCwd, isTrue);
    bridge.calls.clear();
    bridge.emit({
      'type': 'terminalCwd',
      'sessionId': paneA.sessionId,
      'cwd': '/var/log/nginx',
    });
    await tester.pumpAndSettle();
    expect(
      bridge.calls.any((c) => c.$1 == 'sftpList' && c.$2['path'] == '/var/log/nginx'),
      isTrue,
    );

    // 4. Command palette opens, filters snippets & hosts cleanly
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => openCommandPaletteDialog(ctx, controller: ctrl),
                child: const Text('OpenPalette'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('OpenPalette'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Nginx');
    await tester.pumpAndSettle();
    expect(find.text('Nginx Tail'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Web-01');
    await tester.pumpAndSettle();
    expect(find.text('Web-01'), findsWidgets);

    ctrl.dispose();
  });
}
