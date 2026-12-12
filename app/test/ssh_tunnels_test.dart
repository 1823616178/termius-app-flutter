import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/widgets/nav_rail.dart';
import 'package:graphite_orbit/widgets/sftp_drawer.dart';
import 'package:graphite_orbit/widgets/terminal_pane.dart';
import 'package:graphite_orbit/widgets/tunnel_drawer.dart';
import 'package:graphite_orbit/widgets/tunnel_editor_dialog.dart';
import 'package:graphite_orbit/widgets/tunnels_page.dart';

class _TunnelFakeBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];
  final List<Map<String, dynamic>> savedHosts = [];
  final List<Map<String, dynamic>> savedTunnels = [];
  final Map<String, Map<String, dynamic>> activeStatuses = {};
  int _seq = 1;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  void emitEvent(Map<String, dynamic> event) {
    _events.add(event);
  }

  @override
  Future<BootstrapModel> initialize(String appDataDir) async {
    return BootstrapModel.fromJson({
      'platform': 'windows',
      'hosts': savedHosts,
      'tunnels': savedTunnels,
      'tunnelStatuses': activeStatuses.values.toList(),
      'encryption': {'available': true, 'backend': 'dpapi'},
    });
  }

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    switch (method) {
      case 'listHosts':
        return List<Map<String, dynamic>>.from(savedHosts);
      case 'listGroups':
      case 'listKnownHosts':
        return const <dynamic>[];
      case 'listTunnels':
        return List<Map<String, dynamic>>.from(savedTunnels);
      case 'listTunnelStatuses':
        return activeStatuses.values.toList();
      case 'saveTunnel':
        final id = (payload['id'] as String?)?.isNotEmpty == true
            ? payload['id'] as String
            : 'tunnel-${_seq++}';
        final next = {
          'id': id,
          'name': payload['name'] ?? 'Untitled',
          'hostId': payload['hostId'] ?? '',
          'type': payload['type'] ?? 'L',
          'listenHost': payload['listenHost'] ?? '127.0.0.1',
          'listenPort': payload['listenPort'] ?? 8080,
          'destHost': payload['destHost'] ?? '',
          'destPort': payload['destPort'] ?? 0,
          'destServerId': '',
          'autoReconnect': payload['autoReconnect'] ?? true,
          'enabled': payload['enabled'] ?? false,
          'notes': payload['notes'] ?? '',
          'updatedAt': '2026-12-11T00:00:00Z',
        };
        savedTunnels.removeWhere((t) => t['id'] == id);
        savedTunnels.add(next);
        return next;
      case 'deleteTunnel':
        final id = payload['id'] as String;
        savedTunnels.removeWhere((t) => t['id'] == id);
        activeStatuses.remove(id);
        return {'deleted': true};
      case 'startTunnel':
        final sshSid = payload['sshSessionId'] as String?;
        final inline = payload['rule'] as Map<String, dynamic>?;
        if (inline != null) {
          final id = 'ephemeral-${_seq++}';
          final listenPort = (inline['listenPort'] as num?)?.toInt() ?? 1080;
          final st = {
            'tunnelId': id,
            'hostId': null,
            'sshSessionId': sshSid,
            'name': inline['name'] ?? 'Quick Tunnel',
            'type': inline['type'] ?? 'L',
            'listenHost': inline['listenHost'] ?? '127.0.0.1',
            'listenPort': listenPort,
            'boundPort': listenPort == 0 ? 43210 : listenPort,
            'destHost': inline['destHost'] ?? '',
            'destPort': inline['destPort'] ?? 0,
            'ephemeral': true,
            'state': 'running',
            'activeConnections': 1,
            'totalConnections': 1,
            'bytesUp': 1024,
            'bytesDown': 4096,
          };
          activeStatuses[id] = st;
          return st;
        }
        final id = payload['tunnelId'] as String;
        final rule = savedTunnels.firstWhere((t) => t['id'] == id);
        final listenPort = (rule['listenPort'] as num).toInt();
        final st = {
          'tunnelId': id,
          'hostId': rule['hostId'],
          'sshSessionId': sshSid,
          'name': rule['name'],
          'type': rule['type'],
          'listenHost': rule['listenHost'],
          'listenPort': listenPort,
          'boundPort': listenPort == 0 ? 39100 : listenPort,
          'destHost': rule['destHost'],
          'destPort': rule['destPort'],
          'ephemeral': false,
          'shared': payload['shareConnection'] == true,
          'state': 'running',
          'activeConnections': 2,
          'totalConnections': 5,
          'bytesUp': 2048,
          'bytesDown': 8192,
        };
        activeStatuses[id] = st;
        return st;
      case 'stopTunnel':
        final id = payload['tunnelId'] as String;
        final prev = activeStatuses.remove(id);
        return {
          'tunnelId': id,
          'hostId': prev?['hostId'],
          'sshSessionId': null,
          'name': prev?['name'] ?? '',
          'type': prev?['type'] ?? 'L',
          'listenHost': prev?['listenHost'] ?? '127.0.0.1',
          'listenPort': prev?['listenPort'] ?? 0,
          'boundPort': 0,
          'destHost': prev?['destHost'] ?? '',
          'destPort': prev?['destPort'] ?? 0,
          'ephemeral': prev?['ephemeral'] ?? false,
          'state': 'stopped',
          'activeConnections': 0,
          'totalConnections': 0,
          'bytesUp': 0,
          'bytesDown': 0,
        };
      case 'stopAllTunnels':
        final sshSid = payload['sshSessionId'] as String?;
        var stopped = 0;
        if (sshSid != null) {
          activeStatuses.removeWhere((_, st) {
            if (st['sshSessionId'] == sshSid) {
              stopped++;
              return true;
            }
            return false;
          });
        } else {
          stopped = activeStatuses.length;
          activeStatuses.clear();
        }
        return {'stopped': stopped};
      case 'openSshSession':
        final sid = payload['sessionId'] as String;
        return {
          'id': sid,
          'hostId': payload['hostId'],
          'title': 'Prod Box',
          'address': payload['address'] ?? '10.0.0.10',
          'port': payload['port'] ?? 22,
          'username': payload['username'] ?? 'root',
          'mode': payload['mode'] ?? 'shell',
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

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-tunnel-widget-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

void main() {
  testWidgets('Tunnel event ordering and statistics notifications stay local', (tester) async {
    _mockSupportDirectory();
    final bridge = _TunnelFakeBridge();
    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    void emit(int run, int revision, String state, int bytes) {
      bridge.emitEvent({
        'type': 'tunnelStatus',
        'status': {
          'type': 'D',
          'tunnelId': 'dynamic',
          'runId': run,
          'revision': revision,
          'state': state,
          'bytesUp': bytes,
          'shared': true,
        },
      });
    }

    emit(2, 1, 'running', 1);
    await tester.pumpAndSettle();
    var globalUpdates = 0;
    var statsUpdates = 0;
    controller.addListener(() => globalUpdates++);
    controller.tunnelStats('dynamic').addListener(() => statsUpdates++);
    emit(2, 3, 'running', 512);
    emit(1, 9, 'stopped', 999);
    emit(2, 2, 'running', 100);
    await tester.pump();
    expect(statsUpdates, 1);
    expect(globalUpdates, 0);
    expect(controller.tunnelStatusFor('dynamic')!.bytesUp, 512);
    expect(controller.tunnelStatusFor('dynamic')!.shared, isTrue);
    expect(controller.activeTunnelCount, 1);
    emit(2, 4, 'stopping', 512);
    await tester.pump();
    expect(controller.activeTunnelCount, 1);
    emit(2, 5, 'stopped', 512);
    await tester.pumpAndSettle();
    expect(controller.activeTunnelCount, 0);
    expect(globalUpdates, greaterThanOrEqualTo(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Terminal top header has Tunnel icon, toggles TunnelDrawer, and swaps cleanly with SftpDrawer', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _TunnelFakeBridge();
    bridge.savedHosts.add({
      'id': 'host-1',
      'name': 'Prod DB',
      'address': '10.0.0.10',
      'port': 22,
      'username': 'deploy',
      'auth': 'password',
      'keepalive': 30,
      'group': 'Prod',
      'notes': '',
      'favorite': true,
      'hasPassword': true,
      'updatedAt': '2026-12-11T00:00:00Z',
    });
    bridge.savedTunnels.add({
      'id': 't-db',
      'name': 'PostgreSQL Forward',
      'hostId': 'host-1',
      'type': 'L',
      'listenHost': '127.0.0.1',
      'listenPort': 15432,
      'destHost': '127.0.0.1',
      'destPort': 5432,
      'destServerId': '',
      'autoReconnect': true,
      'enabled': false,
      'notes': 'Primary DB',
      'updatedAt': '2026-12-11T00:00:00Z',
    });

    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    // Open SSH terminal for saved host
    await controller.openHostTab(controller.hosts.single);
    await tester.pumpAndSettle();

    // Verify both sidebar NavRail and terminal top bar display SSH Tunnel icons
    final navTunnelBtn = find.descendant(
      of: find.byType(OrbitNavRail),
      matching: find.byTooltip(controller.strings.t('nav.tunnels')),
    );
    expect(navTunnelBtn, findsOneWidget);

    final tunnelHeaderBtn = find.descendant(
      of: find.byType(TerminalPaneWidget),
      matching: find.byTooltip(controller.strings.t('terminal.tunnels')),
    );
    expect(tunnelHeaderBtn, findsOneWidget);

    // Click terminal top bar tunnel icon -> opens TunnelDrawer
    await tester.tap(tunnelHeaderBtn);
    await tester.pumpAndSettle();
    expect(controller.tunnelDrawerOpen, isTrue);
    expect(find.byType(TunnelDrawer), findsOneWidget);
    expect(find.text('PostgreSQL Forward'), findsOneWidget);
    expect(find.text('127.0.0.1:15432 → 127.0.0.1:5432'), findsOneWidget);

    // Start the tunnel directly from the drawer (multiplexed over the active SSH pane!)
    await tester.tap(
      find.descendant(of: find.byType(TunnelDrawer), matching: find.text('启动')).first,
    );
    await tester.pumpAndSettle();
    expect(controller.activeTunnelCount, 1);
    final startCall = bridge.calls.lastWhere((c) => c.$1 == 'startTunnel');
    expect(startCall.$2['tunnelId'], 't-db');
    expect(startCall.$2['sshSessionId'], controller.focusedPane!.sessionId);

    // Clicking SFTP icon closes TunnelDrawer and opens SftpDrawer cleanly
    await tester.tap(find.byTooltip(controller.strings.t('terminal.sftp')));
    await tester.pumpAndSettle();
    expect(controller.sftpDrawerOpen, isTrue);
    expect(controller.tunnelDrawerOpen, isFalse);
    expect(find.byType(SftpDrawer), findsOneWidget);

    // Click Tunnel icon again (now showing running count in tooltip) -> swaps back to TunnelDrawer
    await tester.tap(find.byTooltip('${controller.strings.t('terminal.tunnels')}（1 条运行中）'));
    await tester.pumpAndSettle();
    expect(controller.tunnelDrawerOpen, isTrue);
    expect(controller.sftpDrawerOpen, isFalse);
    expect(find.byType(TunnelDrawer), findsOneWidget);

    // Stop the tunnel from the drawer
    await tester.tap(
      find.descendant(of: find.byType(TunnelDrawer), matching: find.text('停止')).first,
    );
    await tester.pumpAndSettle();
    expect(controller.activeTunnelCount, 0);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Sidebar NavRail Tunnels module opens TunnelsPage and supports creating, filtering, starting, and deleting tunnels', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _TunnelFakeBridge();
    bridge.savedHosts.add({
      'id': 'host-1',
      'name': 'Gateway Node',
      'address': '10.0.1.20',
      'port': 2222,
      'username': 'ops',
      'auth': 'password',
      'keepalive': 30,
      'group': 'Edge',
      'notes': '',
      'favorite': false,
      'hasPassword': true,
      'updatedAt': '2026-12-11T00:00:00Z',
    });

    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    // Navigate via sidebar NavRail icon
    await tester.tap(
      find.descendant(
        of: find.byType(OrbitNavRail),
        matching: find.byTooltip(controller.strings.t('nav.tunnels')),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.page, OrbitPage.tunnels);
    expect(find.byType(TunnelsPage), findsOneWidget);
    expect(find.text(controller.strings.t('tunnels.emptyTitle')), findsOneWidget);

    // Open New Tunnel editor dialog and create a SOCKS5 (-D) tunnel
    await tester.tap(find.text(controller.strings.t('tunnels.new')).first);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(TunnelEditorDialog),
        matching: find.text('-D'),
      ),
    );
    await tester.pumpAndSettle();
    final warning = find.text(controller.strings.t('tunnels.socksWarning'));
    expect(warning, findsNothing);
    await tester.tap(find.text('0.0.0.0 (全部网卡)'));
    await tester.pumpAndSettle();
    expect(warning, findsOneWidget);
    await tester.tap(find.text('127.0.0.1 (仅本机)'));
    await tester.pumpAndSettle();
    expect(warning, findsNothing);
    await tester.enterText(
      find.descendant(
        of: find.byType(TunnelEditorDialog),
        matching: find.byType(TextField),
      ).first,
      'Office SOCKS5',
    );
    await tester.tap(find.text(controller.strings.t('common.save')));
    await tester.pumpAndSettle();

    expect(controller.tunnels, hasLength(1));
    expect(controller.tunnels.single.name, 'Office SOCKS5');
    expect(controller.tunnels.single.type, 'D');
    expect(find.text('Office SOCKS5'), findsOneWidget);

    // Filter by -L hides the -D rule; filter by -D shows it again
    await tester.tap(find.text('-L 本地转发'));
    await tester.pumpAndSettle();
    expect(find.text('Office SOCKS5'), findsNothing);
    expect(find.text(controller.strings.t('tunnels.noMatch')), findsOneWidget);

    await tester.tap(find.text('-D 动态 SOCKS5'));
    await tester.pumpAndSettle();
    expect(find.text('Office SOCKS5'), findsOneWidget);

    await tester.tap(find.byTooltip(
      "${controller.strings.t('tunnels.sharedStart')} · ${controller.strings.t('tunnels.sharedHint')}",
    ));
    await tester.pumpAndSettle();
    expect(find.text(controller.strings.t('tunnels.sharedTag')), findsOneWidget);
    await tester.tap(find.text(controller.strings.t('tunnels.stop')));
    await tester.pumpAndSettle();
    expect(controller.activeTunnelCount, 0);

    // Start standalone tunnel from TunnelsPage -> updates badge in NavRail and StatusBar
    await tester.tap(find.text(controller.strings.t('tunnels.start')));
    await tester.pumpAndSettle();
    expect(controller.activeTunnelCount, 1);
    expect(find.text('隧道 1 运行中'), findsOneWidget);

    // Delete tunnel
    await tester.tap(find.byTooltip(controller.strings.t('common.delete')));
    await tester.pumpAndSettle();
    expect(controller.tunnels, isEmpty);
    expect(controller.activeTunnelCount, 0);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('TunnelsPage stays overflow-free on compact mobile viewport and drawer lists Tunnels', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _TunnelFakeBridge();
    bridge.savedHosts.add({
      'id': 'host-1',
      'name': 'Mobile Target',
      'address': '192.168.1.50',
      'port': 22,
      'username': 'root',
      'auth': 'password',
      'keepalive': 30,
      'group': '',
      'notes': '',
      'favorite': false,
      'hasPassword': true,
      'updatedAt': '2026-12-11T00:00:00Z',
    });
    bridge.savedTunnels.add({
      'id': 't-r1',
      'name': 'Dev Webhook Reverse',
      'hostId': 'host-1',
      'type': 'R',
      'listenHost': '0.0.0.0',
      'listenPort': 8080,
      'destHost': '127.0.0.1',
      'destPort': 3000,
      'destServerId': '',
      'autoReconnect': true,
      'enabled': false,
      'notes': '',
      'updatedAt': '2026-12-11T00:00:00Z',
    });

    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('主机列表'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(controller.strings.t('nav.tunnels')));
    await tester.pumpAndSettle();

    expect(controller.page, OrbitPage.tunnels);
    expect(find.text('Dev Webhook Reverse'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
