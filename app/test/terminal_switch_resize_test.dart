import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';

class _SwitchResizeBridge implements OrbitBridge {
  static const _seedHosts = <Map<String, dynamic>>[
    {
      'id': 'h1',
      'name': 'Node 1',
      'address': '10.0.0.11',
      'port': 22,
      'username': 'root',
      'auth': 'agent',
      'group': 'Prod',
    },
    {
      'id': 'h2',
      'name': 'Node 2',
      'address': '10.0.0.12',
      'port': 22,
      'username': 'root',
      'auth': 'agent',
      'group': 'Prod',
    },
  ];

  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({
        'platform': 'windows',
        'hosts': _seedHosts,
        'localShells': [
          {
            'id': 'pwsh',
            'name': 'PowerShell 7',
            'kind': 'powershell',
            'executable': 'pwsh.exe',
            'badge': 'PS7',
            'isDefault': true,
          },
        ],
      });

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    return switch (method) {
      'openSftp' => {'sftpSessionId': 'sftp-${calls.length}', 'home': '/'},
      'sftpList' => {'path': '/', 'parentPath': '/', 'entries': const <dynamic>[]},
      'listHosts' => _seedHosts,
      'listGroups' || 'listKnownHosts' => const <dynamic>[],
      _ => const <String, dynamic>{},
    };
  }

  List<Map<String, dynamic>> resizeCalls([String? sessionId]) => calls
      .where(
        (c) =>
            c.$1 == 'resizeTerminal' &&
            (sessionId == null || c.$2['sessionId'] == sessionId),
      )
      .map((c) => c.$2)
      .toList();

  List<Map<String, dynamic>> inputCalls([String? sessionId]) => calls
      .where(
        (c) =>
            c.$1 == 'sendTerminalInput' &&
            (sessionId == null || c.$2['sessionId'] == sessionId),
      )
      .map((c) => c.$2)
      .toList();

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
  final temp = Directory.systemTemp.createTempSync('orbit-switch-resize-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

Future<void> _settleWithResizeDebounce(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pump(const Duration(milliseconds: 80));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Switching workspace <-> SFTP and other top-level pages keeps TerminalViewport mounted with zero spurious resizes',
    (tester) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _SwitchResizeBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      await controller.openDefaultLocalTerminal();
      await _settleWithResizeDebounce(tester);

      final pane = controller.activeTab!.panes.single;
      final viewportFinder = find.byType(TerminalViewport, skipOffstage: false);
      expect(viewportFinder, findsOneWidget);
      final initialState = tester.state<TerminalViewportState>(viewportFinder);

      bridge.calls.clear();

      // Switch to SFTP (which collapses HostSidebar with animation), then cycle other pages, then return.
      controller.setPage(OrbitPage.sftp);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 80));
      await _settleWithResizeDebounce(tester);

      // Workspace stays mounted offstage, and SFTP sidebar animation emits zero resizeTerminal calls.
      expect(find.byType(TerminalViewport), findsNothing);
      expect(tester.state<TerminalViewportState>(viewportFinder), same(initialState));
      expect(bridge.resizeCalls(pane.sessionId), isEmpty);

      for (final p in [
        OrbitPage.hosts,
        OrbitPage.handbook,
        OrbitPage.clipboard,
        OrbitPage.settings,
      ]) {
        controller.setPage(p);
        await _settleWithResizeDebounce(tester);
      }

      // Return to workspace: HostSidebar animates back from 0 -> 244px; terminal must emit 0 resizes.
      controller.setPage(OrbitPage.workspace);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 60));
      await _settleWithResizeDebounce(tester);

      expect(find.byType(TerminalViewport), findsOneWidget);
      expect(tester.state<TerminalViewportState>(viewportFinder), same(initialState));
      expect(
        bridge.resizeCalls(pane.sessionId),
        isEmpty,
        reason: 'Switching away to SFTP/other pages and returning at the same window size must not send resizeTerminal',
      );

      // If the OS window actually resizes while away on SFTP, returning must sync the new size once.
      controller.setPage(OrbitPage.sftp);
      await _settleWithResizeDebounce(tester);
      tester.view.physicalSize = const Size(1560, 900);
      await _settleWithResizeDebounce(tester);
      expect(bridge.resizeCalls(pane.sessionId), isEmpty);

      controller.setPage(OrbitPage.workspace);
      await _settleWithResizeDebounce(tester);
      expect(bridge.resizeCalls(pane.sessionId), hasLength(1));
    },
  );

  testWidgets(
    'Desktop split panes (<760px each) and tab switches emit zero spurious resizes and hide mobile extra keys bar',
    (tester) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _SwitchResizeBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      await controller.openDefaultLocalTerminal();
      await controller.splitCurrentPane(Axis.horizontal);
      await _settleWithResizeDebounce(tester);

      final tab1 = controller.activeTab!;
      expect(tab1.panes, hasLength(2));
      // Each pane is ~480px (<760px), yet on desktop shell the mobile extra-keys bar must not appear.
      expect(find.text('ESC'), findsNothing);
      expect(find.text('CTRL'), findsNothing);

      await controller.openDefaultLocalTerminal();
      await _settleWithResizeDebounce(tester);
      final tab2 = controller.activeTab!;

      bridge.calls.clear();

      // Switch tabs back and forth and click between both split panes.
      controller.activateTab(tab1.tabId);
      await _settleWithResizeDebounce(tester);

      controller.focusPane(tab1, tab1.panes[0].paneId);
      await _settleWithResizeDebounce(tester);

      controller.focusPane(tab1, tab1.panes[1].paneId);
      await _settleWithResizeDebounce(tester);

      controller.activateTab(tab2.tabId);
      await _settleWithResizeDebounce(tester);

      controller.activateTab(tab1.tabId);
      await _settleWithResizeDebounce(tester);

      expect(
        bridge.resizeCalls(),
        isEmpty,
        reason: 'Switching desktop tabs or split panes must never trigger resizeTerminal',
      );
    },
  );

  testWidgets(
    'Toggling SFTP drawer waits for drawer animation to settle before issuing a single resizeTerminal',
    (tester) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(1340, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _SwitchResizeBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      await controller.openHostTab(controller.hosts.first);
      await _settleWithResizeDebounce(tester);
      final pane = controller.activeTab!.panes.single;

      bridge.calls.clear();

      await controller.toggleSftpDrawer();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        bridge.resizeCalls(pane.sessionId),
        isEmpty,
        reason: 'Intermediate SFTP drawer animation frames must not emit resizeTerminal',
      );

      await _settleWithResizeDebounce(tester);
      expect(bridge.resizeCalls(pane.sessionId), hasLength(1));

      bridge.calls.clear();
      await controller.toggleSftpDrawer();
      await tester.pump(const Duration(milliseconds: 50));
      expect(bridge.resizeCalls(pane.sessionId), isEmpty);

      await _settleWithResizeDebounce(tester);
      expect(bridge.resizeCalls(pane.sessionId), hasLength(1));
    },
  );

  testWidgets(
    'Compact mobile layout keeps extra keys bar steady without triggering resizeTerminal on tab or page switch',
    (tester) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _SwitchResizeBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      await controller.openHostTab(controller.hosts[0]);
      await _settleWithResizeDebounce(tester);
      final tab1 = controller.activeTab!;

      await controller.openHostTab(controller.hosts[1]);
      await _settleWithResizeDebounce(tester);
      final tab2 = controller.activeTab!;

      expect(find.text('ESC'), findsOneWidget);
      bridge.calls.clear();

      controller.activateTab(tab1.tabId);
      await _settleWithResizeDebounce(tester);

      controller.setPage(OrbitPage.sftp);
      await _settleWithResizeDebounce(tester);

      controller.setPage(OrbitPage.settings);
      await _settleWithResizeDebounce(tester);

      controller.setPage(OrbitPage.workspace);
      await _settleWithResizeDebounce(tester);

      controller.activateTab(tab2.tabId);
      await _settleWithResizeDebounce(tester);

      expect(bridge.resizeCalls(), isEmpty);
    },
  );

  testWidgets(
    'Ctrl+Tab and Ctrl+Shift+Tab cycle tabs without leaking input into the terminal',
    (tester) async {
      _mockSupportDirectory();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _SwitchResizeBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      await controller.openHostTab(controller.hosts[0]);
      final tab1 = controller.activeTab!;
      await controller.openHostTab(controller.hosts[1]);
      final tab2 = controller.activeTab!;
      await controller.openDefaultLocalTerminal();
      final tab3 = controller.activeTab!;
      await _settleWithResizeDebounce(tester);

      expect(controller.activeTabId, tab3.tabId);
      bridge.calls.clear();

      // Ctrl+Shift+Tab cycles backward: tab3 -> tab2.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settleWithResizeDebounce(tester);

      expect(controller.activeTabId, tab2.tabId);
      expect(bridge.inputCalls(), isEmpty);

      // Ctrl+Shift+Tab again: tab2 -> tab1.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settleWithResizeDebounce(tester);

      expect(controller.activeTabId, tab1.tabId);
      expect(bridge.inputCalls(), isEmpty);

      // Ctrl+Tab cycles forward: tab1 -> tab2.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settleWithResizeDebounce(tester);

      expect(controller.activeTabId, tab2.tabId);
      expect(bridge.inputCalls(), isEmpty);
    },
  );
}
