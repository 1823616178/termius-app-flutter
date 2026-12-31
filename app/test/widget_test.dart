import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/l10n/strings.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/models/typography_preferences.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/utils/display_corner_insets.dart';
import 'package:graphite_orbit/utils/platform_file_io.dart';
import 'package:graphite_orbit/utils/sftp_paths.dart';
import 'package:graphite_orbit/widgets/command_handbook_page.dart';
import 'package:graphite_orbit/widgets/dialogs.dart';
import 'package:graphite_orbit/widgets/host_sidebar.dart';
import 'package:graphite_orbit/widgets/hosts_page.dart';
import 'package:graphite_orbit/widgets/orbit_ui.dart';
import 'package:graphite_orbit/widgets/settings_page.dart';
import 'package:graphite_orbit/widgets/sftp_drawer.dart';
import 'package:graphite_orbit/widgets/sftp_editor_dialog.dart';
import 'package:graphite_orbit/widgets/sftp_local_pane.dart';
import 'package:graphite_orbit/widgets/sftp_page.dart';
import 'package:graphite_orbit/widgets/split_workspace.dart';
import 'package:graphite_orbit/widgets/ssh_connecting_3d.dart';
import 'package:graphite_orbit/widgets/sword_cat.dart';
import 'package:graphite_orbit/widgets/sync_page.dart';
import 'package:graphite_orbit/widgets/terminal_pane.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';
import 'package:graphite_orbit/widgets/title_bar.dart';
import 'package:graphite_orbit/widgets/welcome_view.dart';
import 'package:graphite_orbit/widgets/workspace_drag.dart';
import 'package:graphite_orbit/widgets/workspace_tabs.dart';
import 'package:path/path.dart' as p;

class _FakeOrbitBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];
  Future<dynamic> Function(String method, Map<String, dynamic> payload)? handler;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) {
    calls.add((method, Map<String, dynamic>.from(payload)));
    final fn = handler;
    if (fn != null) {
      return fn(method, payload);
    }
    if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
      return Future<dynamic>.value(const <dynamic>[]);
    }
    return Future<dynamic>.value(const <String, dynamic>{});
  }

  ViewportSnapshot? Function(String, int, void Function()?)? snapshotHandler;

  @override
  ViewportSnapshot? getViewportSnapshot(String sessionId, int lastGeneration, {void Function()? onBusy}) =>
      snapshotHandler?.call(sessionId, lastGeneration, onBusy);

  @override
  Future<void> shutdown() async {}

  @override
  void dispose() {
    _events.close();
  }
}

class _TestListingDirectory extends Fake implements Directory {
  _TestListingDirectory(this.path, this.entries);

  @override
  final String path;
  final Stream<FileSystemEntity> entries;

  @override
  Directory get absolute => this;

  @override
  Future<bool> exists() async => true;

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) => entries;
}

class _TestListingFile extends Fake implements File {
  _TestListingFile(this.path, this.readStat);

  @override
  final String path;
  final Future<FileStat> Function() readStat;

  @override
  Future<FileStat> stat() => readStat();
}

void _mockSupportDirectory() {
  final temp = Directory.systemTemp.createTempSync('orbit-workbench-test-');
  addTearDown(() => temp.deleteSync(recursive: true));
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathProvider, (call) async => temp.path);
  addTearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));
}

Future<WorkspaceTabState> _openTerminal(WorkbenchController controller, String user) async {
  await controller.openQuickConnect(username: user, address: 'example.test');
  return controller.activeTab!;
}

Finder _terminalDragSource(WorkspaceTabState tab, [TerminalPaneState? pane]) {
  return find.byWidgetPredicate(
    (widget) => widget is WorkspaceDragSource &&
        widget.data == (tabId: tab.tabId, paneId: pane?.paneId),
  );
}

Future<TestGesture> _startTerminalDrag(WidgetTester tester, Finder source) async {
  final gesture = await tester.startGesture(tester.getCenter(source), kind: PointerDeviceKind.mouse);
  await gesture.moveBy(const Offset(0, 24));
  await tester.pump();
  return gesture;
}

Future<(_FakeOrbitBridge, ScrollableState, Finder)> _pumpDesktopExtraKeys(
  WidgetTester tester,
) async {
  _mockSupportDirectory();
  await tester.binding.setSurfaceSize(const Size(700, 500));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final bridge = _FakeOrbitBridge();
  final controller = WorkbenchController(bridge);
  addTearDown(controller.dispose);
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
  await tester.pumpAndSettle();
  await _openTerminal(controller, 'deploy');
  await tester.pumpAndSettle();
  final list = find.descendant(
    of: find.byType(TerminalPaneWidget),
    matching: find.byWidgetPredicate(
      (widget) => widget is ListView && widget.scrollDirection == Axis.horizontal,
    ),
  );
  expect(list, findsOneWidget);
  final scrollable = find.descendant(of: list, matching: find.byType(Scrollable));
  return (bridge, tester.state<ScrollableState>(scrollable), list);
}

void main() {
  // Asset futures must belong to the current widget test's fake async zone.
  setUp(() => rootBundle.clear());

  test('Host SSH command omits sshpass without a password and quotes secrets', () {
    final host = HostModel.fromJson({
      'id': 'cmd-host',
      'name': 'Cmd host',
      'address': 'example.test',
      'port': 2222,
      'username': 'deploy',
    });
    expect(buildHostSshCommand(host), 'ssh -p 2222 deploy@example.test');
    expect(buildHostSshCommand(host, password: ''), 'ssh -p 2222 deploy@example.test');
    expect(
      buildHostSshCommand(host, password: "p@ss word'\$"),
      r"sshpass -p 'p@ss word'\''$' ssh -p 2222 deploy@example.test",
    );
    final oddHost = HostModel.fromJson({
      'id': 'odd-host',
      'name': 'Odd host',
      'address': 'example.test',
      'port': 22,
      'username': 'dep loy',
    });
    expect(buildHostSshCommand(oddHost), "ssh -p 22 'dep loy@example.test'");
  });

  test('copyHostSshCommand reads stored password for password auth hosts', () async {
    final bridge = _FakeOrbitBridge()
      ..handler = (method, payload) async {
        if (method == 'getHostPassword') return 'secret-pass';
        return const <String, dynamic>{};
      };
    final controller = WorkbenchController(bridge);
    addTearDown(controller.dispose);
    String? copied;
    controller.clipboardWriter = (text) async {
      copied = text;
    };
    final host = HostModel.fromJson({
      'id': 'pw-host',
      'name': 'Password host',
      'address': '10.0.0.2',
      'port': 2222,
      'username': 'deploy',
      'hasPassword': true,
    });
    await controller.copyHostSshCommand(host);
    expect(bridge.calls.where((call) => call.$1 == 'getHostPassword').single.$2, {'id': 'pw-host'});
    expect(copied, "sshpass -p 'secret-pass' ssh -p 2222 deploy@10.0.0.2");
    expect(controller.clipboardHistory, isEmpty);

    copied = null;
    final agentHost = HostModel.fromJson({
      'id': 'agent-host',
      'name': 'Agent host',
      'address': '10.0.0.3',
      'port': 22,
      'username': 'deploy',
      'auth': 'agent',
      'hasPassword': true,
    });
    await controller.copyHostSshCommand(agentHost);
    expect(copied, 'ssh -p 22 deploy@10.0.0.3');
    expect(controller.clipboardHistory.map((e) => e.text), ['ssh -p 22 deploy@10.0.0.3']);
    expect(bridge.calls.where((call) => call.$1 == 'getHostPassword'), hasLength(1));
  });

  testWidgets('Command handbook opens bundled manuals and returns to the active terminal', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    final tab = await _openTerminal(controller, 'operator');
    final sessionId = tab.panes.single.sessionId;
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip(controller.strings.t('nav.handbook')));
    await tester.pumpAndSettle();
    final list = find.byKey(const PageStorageKey('command-handbook-list'));
    final scroll = find.descendant(of: list, matching: find.byType(Scrollable));
    expect(list, findsOneWidget);
    final entries = Directory('assets/command_manuals')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.json'))
        .map((file) => jsonDecode(file.readAsStringSync()) as Map<String, dynamic>)
        .toList()
      ..sort((a, b) {
        final category = (a['category'] as String).compareTo(b['category'] as String);
        return category == 0 ? (a['command'] as String).compareTo(b['command'] as String) : category;
      });
    expect(entries.map((entry) => entry['command']), containsAll(['ss', 'netstat', 'ps', 'netplan']));
    var scrolled = false;
    for (final entry in entries) {
      final command = entry['command'] as String;
      await tester.scrollUntilVisible(find.text(command), 110, scrollable: scroll);
      final offset = tester.state<ScrollableState>(scroll).position.pixels;
      scrolled |= offset > 0;
      await tester.tap(find.text(command));
      await tester.pumpAndSettle();
      expect(controller.selectedManual?.command, command);
      expect(find.text(controller.selectedManual!.syntax), findsOneWidget);
      final example = find.text(entry['examples'][0]['code'] as String);
      final detailScroll = find.descendant(
        of: find.byType(CommandHandbookPage), matching: find.byType(Scrollable),
      ).first;
      await tester.scrollUntilVisible(example, 100, scrollable: detailScroll);
      expect(example, findsOneWidget);
      await tester.tap(find.text(controller.strings.t('handbook.back')));
      await tester.pumpAndSettle();
      expect(tester.state<ScrollableState>(scroll).position.pixels, closeTo(offset, 1));
    }
    expect(scrolled, isTrue);

    await tester.tap(find.byTooltip(controller.strings.t('nav.workspace')));
    await tester.pumpAndSettle();
    expect(controller.activeTab, same(tab));
    expect(controller.activeTab!.panes.single.sessionId, sessionId);
    expect(bridge.calls.where((call) => call.$1 == 'openSshSession'), hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Compact handbook goes back to the list before the workspace', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('主机列表'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(controller.strings.t('nav.handbook')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ssh-copy-id'));
    await tester.pumpAndSettle();
    expect(controller.selectedManual?.command, 'ssh-copy-id');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const PageStorageKey('command-handbook-list')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(controller.page, OrbitPage.workspace);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Host card actions fit and stay usable at a narrow width', (tester) async {
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    addTearDown(controller.dispose);
    final host = HostModel.fromJson({
      'id': 'narrow-host',
      'name': 'Test host',
      'address': 'example.test',
      'port': 22,
      'username': 'deploy',
      'group': 'Production',
    });
    controller.hosts = [host];
    HostModel? edited;
    await tester.pumpWidget(MaterialApp(
      theme: buildOrbitTheme(highContrast: false),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 308.6,
            child: HostsPage(
              controller: controller,
              onNewHost: () {},
              onEditHost: (host) => edited = host,
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip(controller.strings.t('hosts.openSsh')));
    expect(controller.pendingPassword?.hostId, host.id);
    expect(controller.pendingPassword?.sftpPageTab, isFalse);
    controller.dismissPasswordPrompt();

    await tester.tap(find.byTooltip(controller.strings.t('hosts.openSftp')));
    expect(controller.pendingPassword?.hostId, host.id);
    expect(controller.pendingPassword?.sftpPageTab, isTrue);

    await tester.tap(find.byTooltip('编辑主机'));
    expect(edited, same(host));
    await tester.tap(find.byTooltip('删除主机'));
    await tester.pump();
    final deletes = bridge.calls.where((call) => call.$1 == 'deleteHost');
    expect(deletes.single.$2, {'id': host.id});
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('Tab indicator can reverse in flight without shifting tab widths', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    final first = await _openTerminal(controller, 'deploy');
    final second = await _openTerminal(controller, 'admin');
    await tester.pumpAndSettle();
    final firstTab = _terminalDragSource(first);
    final bounds = tester.getRect(firstTab);
    final segments = find.descendant(
      of: find.byType(WorkspaceTabStrip),
      matching: find.byWidgetPredicate((w) => w is FractionalTranslation && w.child is ColoredBox),
    );
    double position() => tester.widget<FractionalTranslation>(segments.first).translation.dx;

    expect(position(), 1);
    await tester.tap(firstTab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    final mid = position();
    expect(mid, allOf(greaterThan(0), lessThan(1)));
    expect(tester.getRect(firstTab), bounds);
    await tester.tap(_terminalDragSource(second));
    await tester.pump();
    expect(position(), closeTo(mid, 0.001));
    await tester.pump(const Duration(milliseconds: 60));
    expect(position(), greaterThan(mid));

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    await tester.pump();
    expect(position(), 1);
    await tester.tap(firstTab);
    await tester.pump();
    expect(position(), 0);
    expect(tester.getRect(firstTab), bounds);
  });

  testWidgets('Dragging terminal tabs previews other tabs and restores selection on cancel or reorder', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    final alpha = await _openTerminal(controller, 'alpha');
    final beta = await _openTerminal(controller, 'beta');
    final gamma = await _openTerminal(controller, 'gamma');
    await tester.pumpAndSettle();

    final alphaLeft = tester.getRect(_terminalDragSource(alpha)).centerLeft + const Offset(4, 0);
    final canceled = await _startTerminalDrag(tester, _terminalDragSource(gamma));
    expect(controller.activeTab, same(beta));
    await canceled.moveTo(alphaLeft);
    await tester.pump(const Duration(milliseconds: 421));
    expect(controller.activeTab, same(alpha));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(controller.activeTab, same(gamma));
    await canceled.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [alpha, beta, gamma]);

    final reorder = await _startTerminalDrag(tester, _terminalDragSource(gamma));
    await reorder.moveTo(alphaLeft);
    await reorder.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [gamma, alpha, beta]);
    expect(controller.activeTab, same(gamma));

    controller.setPage(OrbitPage.settings);
    await tester.pumpAndSettle();
    final append = await _startTerminalDrag(tester, _terminalDragSource(gamma));
    expect(controller.activeTab, same(alpha));
    expect(controller.page, OrbitPage.workspace);
    await append.moveTo(tester.getRect(find.byType(WorkspaceTabStrip)).centerRight - const Offset(24, 0));
    await append.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [alpha, beta, gamma]);
    expect(controller.activeTab, same(gamma));
    expect(controller.page, OrbitPage.settings);
  });

  testWidgets('Docking, repositioning and detaching panes reuse the same SSH sessions', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    final alpha = await _openTerminal(controller, 'alpha');
    final alphaPane = alpha.panes.single;
    final beta = await _openTerminal(controller, 'beta');
    final betaPane = beta.panes.single;
    final originalSessionIds = [alphaPane.sessionId, betaPane.sessionId];
    await tester.pumpAndSettle();
    bridge.calls.clear();

    final dock = await _startTerminalDrag(tester, _terminalDragSource(beta));
    final workspace = tester.getRect(find.byType(SplitWorkspaceView));
    await dock.moveTo(workspace.centerRight - const Offset(60, 0));
    await tester.pump();
    expect(find.text('并入右侧分屏'), findsOneWidget);
    await dock.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [alpha]);
    expect(alpha.panes, [alphaPane, betaPane]);
    expect(alpha.focusedPane, same(betaPane));
    expect(find.byType(TerminalPaneWidget), findsNWidgets(2));

    controller.updateSplitRatio(alpha, 0.35);
    await tester.pumpAndSettle();
    final swap = await _startTerminalDrag(tester, _terminalDragSource(alpha, betaPane));
    await swap.moveTo(workspace.centerLeft + const Offset(42, 0));
    await tester.pump();
    expect(find.text('移至左侧分屏'), findsOneWidget);
    await swap.up();
    await tester.pumpAndSettle();
    expect(alpha.panes, [betaPane, alphaPane]);
    expect(alpha.splitRatio, closeTo(0.65, 0.00001));

    final left = tester.getRect(find.byWidgetPredicate((w) => w is TerminalPaneWidget && w.pane == betaPane));
    final rotate = await _startTerminalDrag(tester, _terminalDragSource(alpha, alphaPane));
    await rotate.moveTo(left.topCenter + const Offset(0, 50));
    await tester.pump();
    expect(find.text('移至上方分屏'), findsOneWidget);
    await rotate.up();
    await tester.pumpAndSettle();
    expect(alpha.splitAxis, Axis.vertical);
    expect(alpha.panes, [alphaPane, betaPane]);
    expect(alpha.splitRatio, 0.5);

    final detach = await _startTerminalDrag(tester, _terminalDragSource(alpha, betaPane));
    await detach.moveTo(tester.getRect(find.byType(WorkspaceTabStrip)).centerRight - const Offset(24, 0));
    await tester.pump();
    expect(find.text('松开以拆分为标签'), findsOneWidget);
    await detach.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, hasLength(2));
    expect(alpha.panes, [alphaPane]);
    expect(controller.activeTab, same(controller.tabs.last));
    expect(controller.focusedPane, same(betaPane));

    final detached = controller.activeTab!;
    final redock = await _startTerminalDrag(tester, _terminalDragSource(detached, betaPane));
    await redock.moveTo(tester.getCenter(_terminalDragSource(alpha)));
    await tester.pump(const Duration(milliseconds: 421));
    expect(controller.activeTab, same(alpha));
    expect(_terminalDragSource(detached, betaPane), findsNothing);
    await redock.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [alpha]);
    expect(alpha.splitAxis, Axis.horizontal);
    expect(alpha.panes, [alphaPane, betaPane]);
    expect([alphaPane.sessionId, betaPane.sessionId], originalSessionIds);
    expect(bridge.calls.where((call) => ['openSshSession', 'closeSession'].contains(call.$1)), isEmpty);
  });

  testWidgets('Compact terminal dragging supports vertical splits and leaves invalid drops alone', (tester) async {
    _mockSupportDirectory();
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = WorkbenchController(_FakeOrbitBridge());
    final alpha = await _openTerminal(controller, 'alpha');
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    final workspace = tester.getRect(find.byType(SplitWorkspaceView));
    final bottom = workspace.bottomCenter - const Offset(0, 50);
    final self = await _startTerminalDrag(tester, _terminalDragSource(alpha));
    await self.moveTo(bottom);
    await tester.pump();
    expect(find.text('并入下方分屏'), findsNothing);
    await self.up();
    await tester.pumpAndSettle();
    expect(alpha.panes, hasLength(1));

    final beta = await _openTerminal(controller, 'beta');
    final betaPane = beta.panes.single;
    await tester.pumpAndSettle();
    final dock = await _startTerminalDrag(tester, _terminalDragSource(beta));
    await dock.moveTo(workspace.centerRight - const Offset(16, 0));
    await tester.pump();
    expect(find.text('并入右侧分屏'), findsNothing);
    await dock.moveTo(bottom);
    await tester.pump();
    expect(find.text('并入下方分屏'), findsOneWidget);
    await dock.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [alpha]);
    expect(alpha.panes.last, same(betaPane));
    expect(alpha.splitAxis, Axis.vertical);

    final gamma = await _openTerminal(controller, 'gamma');
    await tester.pumpAndSettle();
    final blocked = await _startTerminalDrag(tester, _terminalDragSource(gamma));
    await blocked.moveTo(bottom);
    await tester.pump();
    expect(find.text('并入下方分屏'), findsNothing);
    await blocked.up();
    await tester.pumpAndSettle();
    expect(controller.tabs, [alpha, gamma]);
    expect(alpha.panes, hasLength(2));
    expect(controller.activeTab, same(gamma));
  });

  testWidgets('Dragging at the edge of the tab strip scrolls through overflow', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    final tabs = <WorkspaceTabState>[
      for (var i = 0; i < 16; i++) await _openTerminal(controller, 'user$i'),
    ];
    await tester.pumpAndSettle();
    final list = find.descendant(of: find.byType(WorkspaceTabStrip), matching: find.byType(ListView));
    final scroll = tester.widget<ListView>(list).controller!;
    final drag = await _startTerminalDrag(tester, _terminalDragSource(tabs.first));
    await drag.moveTo(tester.getRect(list).centerRight - const Offset(8, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    expect(scroll.offset, greaterThan(0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(controller.tabs.indexOf(tabs.first), greaterThan(1));
    expect(controller.activeTab, same(tabs.last));
  });

  testWidgets('Tab strip shows right-edge fade when overflowing and tracks scroll bounds', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1200, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    double fadeOpacity(String key) {
      final finder = find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(AnimatedOpacity),
      );
      return tester.widget<AnimatedOpacity>(finder).opacity;
    }

    await _openTerminal(controller, 'alpha');
    await _openTerminal(controller, 'beta');
    await tester.pumpAndSettle();

    expect(fadeOpacity('workspace-tab-fade-left'), 0.0);
    expect(fadeOpacity('workspace-tab-fade-right'), 0.0);

    for (var i = 0; i < 14; i++) {
      await _openTerminal(controller, 'server-$i');
    }
    await tester.pumpAndSettle();

    expect(fadeOpacity('workspace-tab-fade-left'), 0.0);
    expect(fadeOpacity('workspace-tab-fade-right'), 1.0);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workspace-tab-fade-right')),
        matching: find.byType(IgnorePointer),
      ),
      findsOneWidget,
    );

    final list = find.descendant(
      of: find.byType(WorkspaceTabStrip),
      matching: find.byType(ListView),
    );
    final scroll = tester.widget<ListView>(list).controller!;
    expect(scroll.position.maxScrollExtent, greaterThan(0));

    scroll.jumpTo(scroll.position.maxScrollExtent / 2);
    await tester.pumpAndSettle();
    expect(fadeOpacity('workspace-tab-fade-left'), 1.0);
    expect(fadeOpacity('workspace-tab-fade-right'), 1.0);

    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(fadeOpacity('workspace-tab-fade-left'), 1.0);
    expect(fadeOpacity('workspace-tab-fade-right'), 0.0);
  });

  testWidgets('A busy terminal viewport retries on vsync and stops when hidden or unchanged', (tester) async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    final pane = TerminalPaneState(
      paneId: 'pane', sessionId: 'ssh', title: 'test', address: 'localhost', port: 22, username: 'dev',
    );
    addTearDown(ctrl.dispose);
    addTearDown(pane.frameTick.dispose);
    var busy = true;
    var reads = 0;
    bridge.snapshotHandler = (sid, generation, onBusy) {
      reads++;
      if (busy) onBusy!();
      return null;
    };
    await tester.pumpWidget(MaterialApp(home: TerminalViewport(
      pane: pane, controller: ctrl, focused: false, onRequestFocus: () {},
    )));
    final initial = reads;
    pane.frameTick.value++;
    pane.frameTick.value++;
    await tester.pump();
    expect(reads, initial + 1);
    ctrl.setWindowVisible(false);
    await tester.pump();
    expect(reads, initial + 1);
    ctrl.setWindowVisible(true);
    pane.frameTick.value++;
    busy = false;
    await tester.pump();
    expect(reads, initial + 2);
    await tester.pump();
    expect(reads, initial + 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Mouse uses the text cursor only inside the terminal viewport', (tester) async {
    final controller = WorkbenchController(_FakeOrbitBridge());
    final pane = TerminalPaneState(
      paneId: 'pane',
      sessionId: 'ssh',
      title: 'Local',
      address: 'localhost',
      port: 22,
      username: 'deploy',
    );
    addTearDown(controller.dispose);
    addTearDown(pane.frameTick.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            height: 200,
            child: TerminalViewport(
              controller: controller,
              pane: pane,
              focused: false,
              onRequestFocus: () {},
            ),
          ),
        ),
      ),
    ));

    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: const Offset(5, 5)));
    await tester.sendEventToBinding(mouse.hover(tester.getCenter(find.byType(TerminalViewport))));
    await tester.pump();
    final tracker = RendererBinding.instance.mouseTracker;
    expect(tracker.debugDeviceActiveCursor(mouse.device), SystemMouseCursors.text);

    await tester.sendEventToBinding(mouse.hover(const Offset(5, 5)));
    await tester.pump();
    expect(tracker.debugDeviceActiveCursor(mouse.device), SystemMouseCursors.basic);
    await tester.sendEventToBinding(mouse.removePointer());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Workbench distinguishes clickable, draggable, editable, and disabled controls', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    controller.setPage(OrbitPage.settings);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    controller.hosts = [
      HostModel.fromJson({
        'id': 'test-host',
        'name': 'Test host',
        'address': 'localhost',
        'port': 22,
        'username': 'deploy',
        'group': 'Test group',
      }),
    ];
    controller.setHostSearch('');
    await tester.pump();

    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: const Offset(10, 5)));
    final tracker = RendererBinding.instance.mouseTracker;
    Future<void> expectCursor(Finder target, MouseCursor cursor) async {
      await tester.sendEventToBinding(mouse.hover(tester.getCenter(target)));
      await tester.pump();
      expect(tracker.debugDeviceActiveCursor(mouse.device), cursor, reason: '$target');
    }

    await expectCursor(find.byTooltip(controller.strings.t('nav.settings')), SystemMouseCursors.click);
    await expectCursor(find.byTooltip('最小化'), SystemMouseCursors.click);
    await expectCursor(find.text('Test host'), SystemMouseCursors.click);
    await expectCursor(find.text('Test group'), SystemMouseCursors.click);
    await expectCursor(find.text('剑来'), SystemMouseCursors.move);
    await expectCursor(
      find.descendant(of: find.byType(HostSidebar), matching: find.byType(TextField)),
      SystemMouseCursors.text,
    );

    final disabledImport = find.text(controller.strings.t('settings.importNow'));
    await tester.ensureVisible(disabledImport);
    await tester.pump();
    await expectCursor(disabledImport, SystemMouseCursors.basic);
    await tester.sendEventToBinding(mouse.removePointer());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('ViewportSnapshot decodes Rust binary header and cells accurately', () {
    const cols = 4;
    const rows = 2;
    final bytes = Uint8List(ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes);
    final bd = ByteData.sublistView(bytes);
    bd.setUint64(0, 42, Endian.little);
    bd.setUint16(8, cols, Endian.little);
    bd.setUint16(10, rows, Endian.little);
    bd.setUint32(12, 3, Endian.little);
    bd.setUint32(16, 120, Endian.little);
    bd.setInt16(20, 1, Endian.little);
    bd.setInt16(22, 2, Endian.little);
    bd.setUint8(24, 0);
    bd.setUint8(25, 1);
    bd.setUint16(26, ViewportSnapshot.modeBracketedPaste | ViewportSnapshot.modeAppCursor, Endian.little);
    bd.setUint32(28, cols * rows, Endian.little);

    // Cell 0 = '中' (0x4E2D), bold + wide, gold fg, obsidian bg
    const off0 = ViewportSnapshot.headerBytes;
    bd.setUint32(off0, 0x4E2D, Endian.little);
    bd.setUint32(off0 + 4, 0xFFD4AF63, Endian.little);
    bd.setUint32(off0 + 8, 0xFF080B0A, Endian.little);
    bd.setUint16(off0 + 12, ViewportSnapshot.flagBold | ViewportSnapshot.flagWide, Endian.little);

    final snap = ViewportSnapshot(bytes);
    expect(snap.generation, 42);
    expect(snap.cols, 4);
    expect(snap.rows, 2);
    expect(snap.displayOffset, 3);
    expect(snap.totalLines, 120);
    expect(snap.cursorRow, 1);
    expect(snap.cursorCol, 2);
    expect(snap.cursorVisible, isTrue);
    expect(snap.bracketedPaste, isTrue);
    expect(snap.appCursor, isTrue);
    expect(snap.altScreen, isFalse);
    expect(snap.codepointAt(0), 0x4E2D);
    expect(snap.fgArgbAt(0), 0xFFD4AF63);
    expect(snap.bgArgbAt(0), 0xFF080B0A);
    expect(snap.flagsAt(0), ViewportSnapshot.flagBold | ViewportSnapshot.flagWide);
  });

  test('Orbit theme, localization, and byte formatters match spec', () {
    final theme = buildOrbitTheme(highContrast: false);
    final tokens = theme.extension<OrbitColorTokens>()!;
    expect(tokens.appBg.toARGB32(), 0xFF080B0A);
    expect(tokens.accentPrimary.toARGB32(), 0xFFD4AF63);
    expect(tokens.accentSecondary.toARGB32(), 0xFF5EC4A6);

    expect(OrbitStrings('zh-CN').t('app.name'), '剑来');
    expect(OrbitStrings('en-US').t('app.name'), '剑来');
    expect(OrbitStrings('zh-CN').t('typography.headingSample'), '剑来 · 标题预览');
    expect(OrbitStrings('en-US').t('typography.headingSample'), '剑来 · Heading 标题预览');
    expect(OrbitStrings('zh-CN').t('nav.workspace'), '工作台');
    expect(OrbitStrings('en-US').t('nav.workspace'), 'Workspace');
    expect(formatBytes(1536), '1.50 KB');
    expect(formatSpeed(2 * 1024 * 1024), '2.00 MB/s');
  });

  testWidgets('The GPU setting immediately switches the open terminal drawing path', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    final pane = TerminalPaneState(
      paneId: 'rendering',
      sessionId: 'rendering',
      title: 'Rendering test',
      address: 'example.test',
      port: 22,
      username: 'tester',
    );
    addTearDown(controller.dispose);
    addTearDown(pane.frameTick.dispose);

    const glyphs = [0x41, 0x4E2D, 0x20, 0x3D, 0x3E]; // A中 =>
    final bytes = Uint8List(ViewportSnapshot.headerBytes + glyphs.length * ViewportSnapshot.cellBytes);
    final data = ByteData.sublistView(bytes);
    data.setUint64(0, 1, Endian.little);
    data.setUint16(8, glyphs.length, Endian.little);
    data.setUint16(10, 1, Endian.little);
    data.setUint32(28, glyphs.length, Endian.little);
    for (var i = 0; i < glyphs.length; i++) {
      final offset = ViewportSnapshot.headerBytes + i * ViewportSnapshot.cellBytes;
      data.setUint32(offset, glyphs[i], Endian.little);
      data.setUint32(offset + 4, 0xFFD4AF63, Endian.little);
      data.setUint32(offset + 8, i == 0 ? 0xFF303030 : 0xFF202020, Endian.little);
      data.setUint16(offset + 12, switch (i) {
        1 => ViewportSnapshot.flagWide | ViewportSnapshot.flagUnderline,
        2 => ViewportSnapshot.flagWideSpacer,
        _ => 0,
      }, Endian.little);
    }
    bridge.snapshotHandler = (_, generation, _) => generation == 0 ? ViewportSnapshot(bytes) : null;

    await tester.pumpWidget(MaterialApp(
      theme: buildOrbitTheme(highContrast: false),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => Row(
            children: [
              SizedBox(width: 700, child: SettingsPage(controller: controller)),
              Expanded(child: TerminalViewport(
                controller: controller,
                pane: pane,
                focused: false,
                onRequestFocus: () {},
              )),
            ],
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final viewport = find.byType(TerminalViewport);
    final originalState = tester.state(viewport);
    final row = find.ancestor(of: find.text('GPU 批量渲染'), matching: find.byType(Row)).first;
    final toggle = find.descendant(of: row, matching: find.byType(Switch));
    final painter = find.descendant(of: viewport, matching: find.byType(CustomPaint)).first;
    List<Symbol> paintMethods() {
      final render = tester.renderObject<RenderCustomPaint>(painter);
      final canvas = TestRecordingCanvas();
      render.painter!.paint(canvas, render.size);
      return canvas.invocations.map((call) => call.invocation.memberName).toList();
    }

    expect(tester.widget<Switch>(toggle).value, isTrue);
    expect(paintMethods(), containsAll([#drawRawAtlas, #drawVertices]));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(tester.state(viewport), same(originalState));
    expect(tester.widget<Switch>(toggle).value, isFalse);
    final direct = paintMethods();
    expect(direct, isNot(contains(#drawRawAtlas)));
    expect(direct, isNot(contains(#drawVertices)));
    expect(direct.where((method) => method == #drawParagraph), hasLength(3));

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(paintMethods(), containsAll([#drawRawAtlas, #drawVertices]));
    final writes = bridge.calls.where((call) => call.$1 == 'savePreferences');
    expect(writes.map((call) => call.$2['terminalGpuRendering']), [false, true]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Picking a bundled body font updates the theme and saves the choice', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(960, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    controller.setPage(OrbitPage.settings);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    final selector = find.widgetWithText(DropdownButton<String>, '系统默认界面字体');
    await tester.tap(selector);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Inter').last);
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(SettingsPage));
    expect(Theme.of(context).textTheme.bodyMedium?.fontFamily, 'Inter');
    expect(controller.preferences.panelTypography.body.id, 'embedded-inter');
    final save = bridge.calls.singleWhere((call) => call.$1 == 'savePreferences');
    expect(save.$2['panelTypography']['body']['id'], 'embedded-inter');

    final prefs = controller.preferences;
    await controller.updatePreferences(prefs.copyWith(
      panelTypography: prefs.panelTypography.copyWith(size: 20, lineHeight: 1.9, copyOnSelect: true),
    ));
    await tester.pumpAndSettle();
    expect(MediaQuery.textScalerOf(tester.element(find.byType(SettingsPage))).scale(13), 20);
    expect(find.byType(SelectionArea), findsOneWidget);
  });

  testWidgets('Separate Latin and CJK font selectors update theme, terminal stack, and persist preferences', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(960, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    controller.setPage(OrbitPage.settings);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    Future<void> pickFont(String rowLabel, String optionText) async {
      final row = find.ancestor(of: find.text(rowLabel), matching: find.byType(Row)).first;
      final dropdown = find.descendant(of: row, matching: find.byType(DropdownButton<String>));
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text(optionText).last);
      await tester.pumpAndSettle();
    }

    final tab = await _openTerminal(controller, 'deploy');
    controller.setPage(OrbitPage.settings);
    await tester.pumpAndSettle();
    await pickFont('正文英文字体', 'Inter');
    await pickFont('正文中文字体', 'Orbit 楷体（源自霞鹜文楷）');
    await pickFont('标题英文字体', 'Cinzel');
    await pickFont('标题中文字体', '得意黑');
    await pickFont('终端英文字体', 'Maple Mono');
    await pickFont('终端中文字体', '微软雅黑 (Microsoft YaHei UI)');

    final context = tester.element(find.byType(SettingsPage));
    final theme = Theme.of(context);
    expect(theme.textTheme.bodyMedium?.fontFamily, 'Inter');
    final tabLabel = find.descendant(of: _terminalDragSource(tab), matching: find.byType(RichText));
    final tabStyle = tester.widget<RichText>(tabLabel).text.style!;
    expect(tabStyle.fontFamily, 'Inter');
    expect(tabStyle.fontFamilyFallback, theme.textTheme.bodySmall!.fontFamilyFallback);
    expect(
      theme.textTheme.bodyMedium?.fontFamilyFallback?.indexOf('Orbit CJK Kai'),
      lessThan(theme.textTheme.bodyMedium!.fontFamilyFallback!.indexOf('Microsoft YaHei UI')),
    );
    expect(theme.textTheme.titleMedium?.fontFamily, 'Cinzel');
    expect(
      theme.textTheme.titleMedium?.fontFamilyFallback?.indexOf('Smiley Sans'),
      lessThan(theme.textTheme.titleMedium!.fontFamilyFallback!.indexOf('STZhongsong')),
    );

    final prefs = controller.preferences;
    expect(prefs.panelTypography.body.id, 'embedded-inter');
    expect(prefs.panelTypography.bodyCjk.id, 'embedded-lxgw-wenkai');
    expect(prefs.panelTypography.heading.id, 'embedded-cinzel');
    expect(prefs.panelTypography.headingCjk.id, 'embedded-smiley-sans');
    expect(prefs.terminalTypography.font.id, 'embedded-maple-mono');
    expect(prefs.terminalTypography.cjkFont.id, 'system-microsoft-yahei');

    final lastSave = bridge.calls.where((call) => call.$1 == 'savePreferences').last.$2;
    expect(lastSave['panelTypography']['bodyCjk']['id'], 'embedded-lxgw-wenkai');
    expect(lastSave['panelTypography']['headingCjk']['id'], 'embedded-smiley-sans');
    expect(lastSave['terminalTypography']['cjkFont']['id'], 'system-microsoft-yahei');

    // Legacy JSON without CJK fields deserializes cleanly to auto-cjk.
    final legacyPanel = PanelTypography.fromJson({
      'body': {'id': 'embedded-inter', 'custom': ''},
      'heading': {'id': 'follow-panel', 'custom': ''},
    });
    final legacyTerm = TerminalTypography.fromJson({
      'font': {'id': 'embedded-fira-code', 'custom': ''},
    });
    expect(legacyPanel.bodyCjk.id, autoCjkFontId);
    expect(legacyPanel.headingCjk.id, autoCjkFontId);
    expect(legacyTerm.cjkFont.id, autoCjkFontId);

    // Heading CJK can independently follow panel body CJK.
    final bodyCjkTheme = buildOrbitTheme(
      highContrast: false,
      typography: const PanelTypography(
        body: (id: 'embedded-inter', custom: ''),
        bodyCjk: (id: 'embedded-lxgw-wenkai', custom: ''),
        heading: (id: 'embedded-cinzel', custom: ''),
        headingCjk: (id: 'follow-panel', custom: ''),
      ),
    );
    expect(bodyCjkTheme.textTheme.titleMedium?.fontFamily, 'Cinzel');
    expect(
      bodyCjkTheme.textTheme.titleMedium?.fontFamilyFallback?.indexOf('Orbit CJK Kai'),
      lessThan(bodyCjkTheme.textTheme.titleMedium!.fontFamilyFallback!.indexOf('Microsoft YaHei UI')),
    );

    // Shadowed hint appears if a legacy CJK font is present in the Latin slot.
    await controller.updatePreferences(
      prefs.copyWith(
        panelTypography: prefs.panelTypography.copyWith(
          body: (id: 'embedded-lxgw-wenkai', custom: ''),
          bodyCjk: (id: 'system-microsoft-yahei', custom: ''),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前英文字体已包含中文，可能会覆盖此处的中文字体设置。'), findsOneWidget);
  });

  testWidgets('A stale fingerprint dialog cannot confirm the next queued host', (tester) async {
    _mockSupportDirectory();
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    for (final id in ['first', 'second']) {
      bridge._events.add({
        'type': 'hostTrust', 'sessionId': id, 'address': id, 'port': 22,
        'algorithm': 'ssh-ed25519', 'fingerprint': 'test-$id',
      });
    }
    await tester.pump();
    final first = ctrl.pendingTrust!;
    expect(first.sessionId, 'first');
    await ctrl.resolveHostTrust(first, false);
    await ctrl.resolveHostTrust(first, true);
    expect(ctrl.pendingTrust!.sessionId, 'second');
    final decisions = bridge.calls.where((call) => call.$1 == 'resolveHostTrust');
    expect(decisions.single.$2, {'sessionId': 'first', 'accept': false});
    await ctrl.resolveHostTrust(ctrl.pendingTrust!, false);
    expect(ctrl.pendingTrust, isNull);
  });

  testWidgets('Escape from desktop search clears highlights and returns input to the terminal', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
    await tester.pumpAndSettle();
    final pane = (await _openTerminal(ctrl, 'dev')).panes.single;
    ctrl.setPaneSearchOpen(pane, true);
    await tester.pumpAndSettle();
    final field = find.descendant(of: find.byType(TerminalPaneWidget), matching: find.byType(TextField));
    await tester.enterText(field, 'needle');
    await tester.pump(const Duration(milliseconds: 100));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(pane.searchOpen, false);
    expect(bridge.calls.where((c) => c.$1 == 'searchTerminal').last.$2['pattern'], '');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(bridge.calls.where((c) => c.$1 == 'sendTerminalInput').last.$2['data'], '\r');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('Search coalesces typing and ignores old responses after a new query or close', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    final pane = (await _openTerminal(ctrl, 'me')).panes.single;
    ctrl.setPaneSearchOpen(pane, true);
    final slow = Completer<Map<String, dynamic>>();
    bridge.handler = (method, payload) async {
      if (payload['pattern'] == 'slow') return slow.future;
      return payload['pattern'] == '' ? {'total': 0, 'activeIndex': -1} : {'total': 3, 'activeIndex': 0};
    };
    final old = ctrl.searchPane(pane, pattern: 'slow');
    final a = ctrl.searchPane(pane, pattern: 'n', debounce: true);
    final b = ctrl.searchPane(pane, pattern: 'ne', debounce: true);
    final c = ctrl.searchPane(pane, pattern: 'new', debounce: true);
    await Future.wait([a, b, c]);
    final calls = bridge.calls.where((call) => call.$1 == 'searchTerminal');
    expect(calls.map((call) => call.$2['pattern']), ['slow', 'new']);
    expect(pane.searchTotal, 3);
    ctrl.setPaneSearchOpen(pane, false);
    slow.complete({'total': 99, 'activeIndex': 98});
    await old;
    await Future<void>.delayed(Duration.zero);
    expect(calls.last.$2['pattern'], '');
    expect(pane.searchTotal, 0);
    expect(pane.searchOpen, false);
  });

  test('A delayed SSH handshake flushes the latest layout and serializes terminal input', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    final handshake = Completer<void>();
    final writing = Completer<void>();
    final resizing = Completer<void>();
    bridge.handler = (method, payload) async {
      if (method == 'openSshSession') await handshake.future;
      if (method == 'resizeTerminal' && payload['cols'] == 160) await resizing.future;
      if (method == 'sendTerminalInput' && payload['data'] == 'a') await writing.future;
      if (method == 'listHosts' || method == 'listGroups') return [];
      return {};
    };
    final opening = ctrl.openQuickConnect(username: 'test', address: 'localhost');
    final pane = ctrl.activeTab!.panes.single;
    await ctrl.resizePane(pane, 160, 45);
    await ctrl.sendInput(pane.sessionId, 'too early');
    final sizes = bridge.calls.where((call) => call.$1 == 'resizeTerminal');
    final inputs = bridge.calls.where((call) => call.$1 == 'sendTerminalInput');
    expect(sizes, isEmpty);
    expect(inputs, isEmpty);
    handshake.complete();
    await opening;
    expect(sizes.single.$2['cols'], 160);
    await ctrl.resizePane(pane, 180, 50);
    await ctrl.resizePane(pane, 200, 60);
    resizing.complete();
    final a = ctrl.sendInput(pane.sessionId, 'a', clearSelection: true);
    final b = ctrl.sendInput(pane.sessionId, '中');
    final c = ctrl.sendInput(pane.sessionId, '\\r');
    await Future<void>.delayed(Duration.zero);
    expect(inputs.single.$2['clearSelection'], true);
    expect(inputs.single.$2['data'], 'a');
    expect(sizes.map((call) => (call.$2['cols'], call.$2['rows'])), [(160, 45), (200, 60)]);
    final raw = [27, 91, 77, 128, 255];
    final mouse = ctrl.sendInputBytes(pane.sessionId, raw);
    raw.last = 0;
    await ctrl.sendInputBytes(pane.sessionId, [256]);
    writing.complete();
    await Future.wait([a, b, c, mouse]);
    expect(inputs.last.$2['dataBytes'], [27, 91, 77, 128, 255]);
    expect(inputs.last.$2['scrollToBottom'], false);
    expect(inputs.length, 4);
    expect(inputs.take(3).map((call) => call.$2['data']), ['a', '中', '\\r']);
  });

  test('Slow SSH connections and rapid window changes apply the latest visibility', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    final handshake = Completer<Map<String, dynamic>>();
    final hiddenUpdate = Completer<Map<String, dynamic>>();
    final cloudUpdate = Completer<Map<String, dynamic>>();
    bridge.handler = (method, payload) async {
      if (method == 'openSshSession') return handshake.future;
      if (method == 'syncSetBackgrounded' && payload['backgrounded'] == true) {
        return cloudUpdate.future;
      }
      if (method == 'setTerminalVisibility' && payload['visible'] == false) {
        return hiddenUpdate.future;
      }
      if (method == 'listHosts' || method == 'listGroups') return <dynamic>[];
      return <String, dynamic>{};
    };

    final connection = ctrl.openQuickConnect(username: 'deploy', address: 'localhost');
    ctrl.setWindowVisible(false);
    await Future<void>.delayed(Duration.zero);
    expect(bridge.calls.where((call) => call.$1 == 'setTerminalVisibility'), isEmpty);

    handshake.complete({});
    await connection;
    final visibilityCalls = bridge.calls.where((call) => call.$1 == 'setTerminalVisibility');
    expect(visibilityCalls.single.$2['visible'], isFalse);

    ctrl.setWindowVisible(true);
    ctrl.setPage(OrbitPage.hosts);
    ctrl.setPage(OrbitPage.workspace);
    expect(visibilityCalls, hasLength(1));
    hiddenUpdate.complete({});
    await Future<void>.delayed(Duration.zero);
    expect(visibilityCalls.map((call) => call.$2['visible']), [false, true]);
    final cloudCalls = bridge.calls
        .where((call) => call.$1 == 'syncSetBackgrounded')
        .map((call) => call.$2['backgrounded']);
    expect(cloudCalls, [true]);
    cloudUpdate.complete({});
    await Future<void>.delayed(Duration.zero);
    expect(cloudCalls, [true, false]);
  });

  testWidgets('SFTP progress updates transfer listeners without rebuilding the workbench', (tester) async {
    _mockSupportDirectory();
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    expect(ctrl.initialized, isTrue, reason: ctrl.initError);
    ctrl.setWindowVisible(false);

    var workbenchUpdates = 0;
    var progressUpdates = 0;
    final transferCounts = <int>[];
    ctrl.addListener(() => workbenchUpdates++);
    ctrl.transferUpdates.addListener(() => progressUpdates++);
    ctrl.activeTransferCountListenable.addListener(() {
      transferCounts.add(ctrl.activeTransferCount);
    });
    void progress(String status, int bytes) {
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'transfer-1',
        'sessionId': 'sftp-1',
        'direction': 'download',
        'status': status,
        'totalBytes': 100,
        'transferredBytes': bytes,
      });
    }

    progress('running', 1);
    await tester.pump();
    expect(ctrl.transferQueueOpen, isTrue);
    ctrl.toggleTransferQueue();
    for (var bytes = 2; bytes <= 50; bytes++) {
      progress('running', bytes);
    }
    await tester.pump();
    expect(ctrl.transferQueueOpen, isFalse);
    expect(ctrl.transfers.values.single.transferredBytes, 50);
    progress('completed', 100);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(ctrl.completedDownloadRevision, 1);
    ctrl.clearFinishedTransfers();

    expect(ctrl.transfers, isEmpty);
    expect(workbenchUpdates, 0);
    expect(progressUpdates, 3); // Toggle, one batched update, and clear.
    expect(transferCounts, [1, 0]);
  });

  testWidgets('Windows tray initialization failure keeps the window on the taskbar', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const trayChannel = MethodChannel('tray_manager');
    const windowChannel = MethodChannel('window_manager');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final trayCalls = <String>[];
    final windowCalls = <String>[];
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      trayCalls.add(call.method);
      if (call.method == 'setContextMenu') throw PlatformException(code: 'tray-unavailable');
      return true;
    });
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      windowCalls.add(call.method);
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(trayChannel, null);
      messenger.setMockMethodCallHandler(windowChannel, null);
    });

    final ctrl = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
    await tester.pumpAndSettle();
    expect(
      trayCalls,
      Platform.isLinux
          ? ['setIcon', 'setContextMenu', 'destroy']
          : ['setIcon', 'setToolTip', 'setContextMenu', 'destroy'],
    );
    windowCalls.clear();

    final titleBar = tester.widget<OrbitTitleBar>(find.byType(OrbitTitleBar));
    titleBar.onMinimize();
    await tester.pumpAndSettle();
    expect(windowCalls, ['minimize']);

    ctrl.preferences = ctrl.preferences.copyWith(
      tray: ctrl.preferences.tray.copyWith(closeAction: 'tray'),
    );
    titleBar.onClose();
    await tester.pumpAndSettle();
    expect(windowCalls, ['minimize', 'minimize']);
  }, skip: !Platform.isWindows && !Platform.isLinux);

  testWidgets(
    'Background mode minimizes without skipping taskbar while keeping tray and throttling active',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const trayChannel = MethodChannel('tray_manager');
      const windowChannel = MethodChannel('window_manager');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final trayCalls = <String>[];
      final windowCalls = <(String, Object?)>[];
      var minimized = false;
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        trayCalls.add(call.method);
        return true;
      });
      messenger.setMockMethodCallHandler(windowChannel, (call) async {
        windowCalls.add((call.method, call.arguments));
        if (call.method == 'minimize') minimized = true;
        if (call.method == 'restore') minimized = false;
        if (call.method == 'isMinimized') return minimized;
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(trayChannel, null);
        messenger.setMockMethodCallHandler(windowChannel, null);
      });

      final bridge = _FakeOrbitBridge();
      final ctrl = WorkbenchController(bridge);
      await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
      await tester.pumpAndSettle();
      expect(
        trayCalls,
        Platform.isLinux
            ? ['setIcon', 'setContextMenu']
            : ['setIcon', 'setToolTip', 'setContextMenu'],
      );
      windowCalls.clear();
      bridge.calls.clear();

      // Minimize button keeps taskbar icon (minimize only, never setSkipTaskbar/hide)
      // even if legacy preferences still have minimizeToTray: true.
      ctrl.preferences = ctrl.preferences.copyWith(
        tray: ctrl.preferences.tray.copyWith(minimizeToTray: true, closeAction: 'tray'),
      );
      final titleBar = tester.widget<OrbitTitleBar>(find.byType(OrbitTitleBar));
      titleBar.onMinimize();
      await tester.pumpAndSettle();
      expect(windowCalls.map((c) => c.$1).toList(), ['minimize']);
      expect(ctrl.windowVisible, isFalse);
      expect(
        bridge.calls.where((c) => c.$1 == 'syncSetBackgrounded').last.$2['backgrounded'],
        isTrue,
      );

      // Clicking the tray icon restores the minimized window.
      windowCalls.clear();
      const codec = StandardMethodCodec();
      await messenger.handlePlatformMessage(
        trayChannel.name,
        codec.encodeMethodCall(const MethodCall('onTrayIconMouseDown')),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        windowCalls.map((c) => c.$1).toList(),
        containsAllInOrder(['setSkipTaskbar', 'isMinimized', 'restore', 'show', 'focus']),
      );
      expect(ctrl.windowVisible, isTrue);

      // Legacy closeAction: 'tray' also minimizes while keeping taskbar status.
      windowCalls.clear();
      titleBar.onClose();
      await tester.pumpAndSettle();
      expect(windowCalls.map((c) => c.$1).toList(), ['minimize']);
      expect(ctrl.windowVisible, isFalse);

      // Explicit closeAction: 'minimize' behaves identically.
      windowCalls.clear();
      ctrl.setWindowVisible(true);
      ctrl.preferences = ctrl.preferences.copyWith(
        tray: ctrl.preferences.tray.copyWith(closeAction: 'minimize'),
      );
      titleBar.onClose();
      await tester.pumpAndSettle();
      expect(windowCalls.map((c) => c.$1).toList(), ['minimize']);
      expect(ctrl.windowVisible, isFalse);

      // Active-transfer close confirmation dialog minimizes to background without hiding taskbar.
      windowCalls.clear();
      ctrl.setWindowVisible(true);
      ctrl.preferences = ctrl.preferences.copyWith(
        tray: ctrl.preferences.tray.copyWith(closeAction: 'quit'),
      );
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'tx-bg-1',
        'sessionId': 'sftp-bg-1',
        'direction': 'upload',
        'status': 'running',
        'totalBytes': 100,
        'transferredBytes': 10,
      });
      await tester.pumpAndSettle();
      titleBar.onClose();
      await tester.pumpAndSettle();
      expect(find.text('最小化到后台'), findsOneWidget);
      await tester.tap(find.text('最小化到后台'));
      await tester.pumpAndSettle();
      expect(windowCalls.map((c) => c.$1).toList(), ['minimize']);
      expect(ctrl.windowVisible, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !Platform.isWindows && !Platform.isLinux,
  );

  testWidgets(
    'SettingsPage normalizes legacy tray closeAction to background minimize option',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final ctrl = WorkbenchController(_FakeOrbitBridge());
      addTearDown(ctrl.dispose);
      ctrl.preferences = ctrl.preferences.copyWith(
        tray: const TrayPreferencesModel(minimizeToTray: true, closeAction: 'tray'),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(body: SettingsPage(controller: ctrl)),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('最小化到后台（保留任务栏状态）'), findsOneWidget);
      expect(find.textContaining('最小化时隐藏到系统托盘'), findsNothing);

      await tester.scrollUntilVisible(
        find.text('最小化到后台（保留任务栏状态）'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('最小化到后台（保留任务栏状态）'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('直接退出应用').last);
      await tester.pumpAndSettle();
      expect(ctrl.preferences.tray.closeAction, 'quit');
    },
    skip: !Platform.isWindows && !Platform.isLinux && !Platform.isMacOS,
  );

  test('WorkbenchController prevents SFTP host switch and directory refresh races', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);

    final openHostASsh = Completer<Map<String, dynamic>>();
    final openHostBSftp = Completer<Map<String, dynamic>>();
    final listHostBHome = Completer<Map<String, dynamic>>();
    final listSlowDir = Completer<Map<String, dynamic>>();
    final listFastDir = Completer<Map<String, dynamic>>();

    bridge.handler = (method, payload) {
      if (method == 'openSshSession' && payload['hostId'] == 'host-a') {
        return openHostASsh.future;
      }
      if (method == 'openSftp' && payload['sshSessionId'] == 'ssh-b') {
        return openHostBSftp.future;
      }
      if (method == 'openSftp') {
        return Future.value({'sftpSessionId': 'lease-${payload['sshSessionId']}', 'home': '/'});
      }
      if (method == 'sftpList') {
        final sftpId = payload['sftpSessionId'];
        final path = payload['path'];
        if (sftpId == 'sftp-b' && path == '/home/b') {
          return listHostBHome.future;
        }
        if (sftpId == 'sftp-b' && path == '/var/log/huge') {
          return listSlowDir.future;
        }
        if (sftpId == 'sftp-b' && path == '/etc') {
          return listFastDir.future;
        }
      }
      if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
      return Future<dynamic>.value(const <dynamic>[]);
    }
    return Future<dynamic>.value(const <String, dynamic>{});
    };

    const hostA = HostModel(
      id: 'host-a',
      name: 'Alpha',
      address: '10.0.0.1',
      port: 22,
      username: 'root',
      auth: 'agent',
      keepalive: 30,
      group: '',
      notes: '',
      favorite: false,
      hasPassword: false,
      updatedAt: '',
    );

    await ctrl.attachSftpToSshSession('old-ssh', 'Old');
    expect(ctrl.activeSftpSessionId, 'lease-old-ssh');

    // 1. User selects Host A first (slow), then immediately switches to SSH Session B (fast).
    final futA = ctrl.openStandaloneSftp(hostA);
    expect(ctrl.activeSftpSessionId, isNull);
    expect(ctrl.sftpEntries, isEmpty);
    expect(ctrl.sftpLoading, isTrue);

    final futB = ctrl.attachSftpToSshSession('ssh-b', 'Bravo');
    expect(ctrl.sftpTargetTitle, 'Bravo');
    expect(ctrl.activeSftpSessionId, isNull);

    openHostBSftp.complete({'sftpSessionId': 'sftp-b', 'home': '/home/b'});
    await Future<void>.delayed(Duration.zero);
    listHostBHome.complete({
      'path': '/home/b',
      'parentPath': '/home',
      'entries': [
        {
          'name': 'bravo.conf',
          'path': '/home/b/bravo.conf',
          'kind': 'file',
          'size': 42,
          'mode': 420,
          'permissions': '-rw-r--r--',
          'mtime': 1,
          'uid': 0,
          'gid': 0,
        },
      ],
    });
    await futB;

    expect(ctrl.sftpTargetTitle, 'Bravo');
    expect(ctrl.activeSftpSessionId, 'sftp-b');
    expect(ctrl.sftpPath, '/home/b');
    expect(ctrl.sftpEntries.single.name, 'bravo.conf');
    expect(ctrl.sftpLoading, isFalse);

    // Now stale Host A finishes connecting AFTER B is already active -> must NOT hijack B,
    // and its connection stays available in the file center.
    openHostASsh.complete({'id': 'late-a'});
    await futA;

    expect(ctrl.sftpTargetTitle, 'Bravo');
    expect(ctrl.activeSftpSessionId, 'sftp-b');
    expect(ctrl.sftpPath, '/home/b');
    expect(ctrl.sftpEntries.single.name, 'bravo.conf');
    expect(bridge.calls.any((c) => c.$1 == 'closeSession'), isFalse);
    expect(ctrl.sftpTabs.singleWhere((tab) => tab.host?.id == hostA.id).state, 'running');

    // 2. Directory refresh race within Session B: slow request followed by fast request.
    final slowRefresh = ctrl.refreshSftp(path: '/var/log/huge');
    final fastRefresh = ctrl.refreshSftp(path: '/etc');

    // Even if slow request fails first, loading stays true while fast request is still in flight.
    listSlowDir.completeError(Exception('timeout reading /var/log/huge'));
    await slowRefresh;
    expect(ctrl.sftpError, isNull);
    expect(ctrl.sftpLoading, isTrue);

    listFastDir.complete({
      'path': '/etc',
      'parentPath': '/',
      'entries': [
        {
          'name': 'hosts',
          'path': '/etc/hosts',
          'kind': 'file',
          'size': 128,
          'mode': 420,
          'permissions': '-rw-r--r--',
          'mtime': 2,
          'uid': 0,
          'gid': 0,
        },
      ],
    });
    await fastRefresh;

    expect(ctrl.sftpPath, '/etc');
    expect(ctrl.sftpEntries.single.name, 'hosts');
    expect(ctrl.sftpError, isNull);
    expect(ctrl.sftpLoading, isFalse);
  });

  test('SFTP follows terminal tabs and split focus while background transfers keep their lease', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    final a = await _openTerminal(ctrl, 'alpha');
    final b = await _openTerminal(ctrl, 'bravo');
    final paneA = a.focusedPane;
    final paneB = b.focusedPane;
    final openingB = Completer<Map<String, dynamic>>();
    final upload = Completer<Map<String, dynamic>>();
    final download = Completer<Map<String, dynamic>>();
    bridge.handler = (method, payload) async {
      if (method == 'openSftp') {
        if (payload['sshSessionId'] == paneB.sessionId) return openingB.future;
        return {'sftpSessionId': 'lease-a', 'home': '/home/a'};
      }
      if (method == 'sftpUpload') return upload.future;
      if (method == 'sftpDownload') return download.future;
      if (method == 'sftpList') return {'path': payload['path'], 'parentPath': '/', 'entries': []};
      return {};
    };

    ctrl.activateTab(a.tabId);
    await ctrl.toggleSftpDrawer();
    await ctrl.refreshSftp(path: '/srv/a');
    final pendingUpload = ctrl.sftpUploadLocalPaths(['local-file']);
    ctrl.activateTab(b.tabId);
    expect(ctrl.activeSftpSshSessionId, paneB.sessionId);
    expect(ctrl.activeSftpSessionId, isNull);
    ctrl.activateTab(a.tabId);
    expect(ctrl.activeSftpSessionId, 'lease-a');
    expect(ctrl.sftpPath, '/srv/a');
    expect(ctrl.canSftpGoBack, isTrue);
    openingB.complete({'sftpSessionId': 'lease-b', 'home': '/home/b'});
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.sftpPath, '/srv/a');

    ctrl.moveTerminalToSplit((tabId: b.tabId, paneId: null), a.tabId, WorkspaceSplitSide.right);
    expect(ctrl.activeSftpSessionId, 'lease-b');
    final failedDownload = expectLater(
      ctrl.sftpDownloadRemotePaths(['/b'], 'downloads'), throwsStateError,
    );
    await ctrl.refreshSftp(path: '/other');
    expect(ctrl.sftpPath, '/other');
    ctrl.focusPane(a, paneA.paneId);
    expect(ctrl.activeSftpSessionId, 'lease-a');
    await ctrl.toggleSftpDrawer();
    ctrl.focusPane(a, paneB.paneId);
    await ctrl.toggleSftpDrawer();
    expect(ctrl.activeSftpSessionId, 'lease-b');
    expect(ctrl.sftpPath, '/other');
    download.completeError(StateError('download connection lost'));
    await failedDownload;
    expect(ctrl.activeSftpSessionId, 'lease-b');
    upload.complete({});
    await pendingUpload;
    expect(bridge.calls.singleWhere((c) => c.$1 == 'sftpUpload').$2['sftpSessionId'], 'lease-a');
    expect(bridge.calls.singleWhere((c) => c.$1 == 'sftpDownload').$2['sftpSessionId'], 'lease-b');
    expect(bridge.calls.where((c) => c.$1 == 'openSftp'), hasLength(2));
    expect(bridge.calls.where((c) => ['closeSession', 'closeSftp', 'sftpCancelTransfer'].contains(c.$1)), isEmpty);
    await ctrl.closePane(a, paneB);
    expect(ctrl.activeSftpSessionId, 'lease-a');
  });

  test('Tapping the same pane folder button twice closes the SFTP drawer, another pane switches it', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    final a = await _openTerminal(ctrl, 'alpha');
    final b = await _openTerminal(ctrl, 'bravo');
    final paneA = a.focusedPane;
    final paneB = b.focusedPane;
    bridge.handler = (method, payload) async {
      if (method == 'openSftp') {
        final sid = payload['sshSessionId'] as String;
        return {'sftpSessionId': 'lease-$sid', 'home': '/home/$sid'};
      }
      if (method == 'sftpList') return {'path': payload['path'], 'parentPath': '/', 'entries': []};
      return {};
    };

    // First click opens the drawer for paneA.
    await ctrl.toggleSftpDrawer(pane: paneA);
    expect(ctrl.sftpDrawerOpen, isTrue);
    expect(ctrl.activeSftpSshSessionId, paneA.sessionId);

    // Second click on the same pane closes it without tearing down the session.
    await ctrl.toggleSftpDrawer(pane: paneA);
    expect(ctrl.sftpDrawerOpen, isFalse);
    expect(bridge.calls.where((c) => c.$1 == 'closeSftp'), isEmpty);

    // Reopening still works, and clicking another pane switches instead of closing.
    await ctrl.toggleSftpDrawer(pane: paneA);
    expect(ctrl.sftpDrawerOpen, isTrue);
    await ctrl.toggleSftpDrawer(pane: paneB);
    expect(ctrl.sftpDrawerOpen, isTrue);
    expect(ctrl.activeSftpSshSessionId, paneB.sessionId);

    // Clicking paneB again now closes the drawer.
    await ctrl.toggleSftpDrawer(pane: paneB);
    expect(ctrl.sftpDrawerOpen, isFalse);
  });

  test('SFTP drawer recovers after pane button focus, closed background drawer target, and SFTP page tab close', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    final a = await _openTerminal(ctrl, 'alpha');
    final b = await _openTerminal(ctrl, 'bravo');
    final c = await _openTerminal(ctrl, 'charlie');
    final paneA = a.focusedPane;
    final paneB = b.focusedPane;
    final paneC = c.focusedPane;

    var sftpSeq = 0;
    bridge.handler = (method, payload) async {
      if (method == 'openSftp') {
        final sid = payload['sshSessionId'] as String;
        return {'sftpSessionId': 'lease-${++sftpSeq}-$sid', 'home': '/home/$sid'};
      }
      if (method == 'sftpList') {
        return {'path': payload['path'], 'parentPath': '/', 'entries': []};
      }
      return {};
    };

    // 1. Clicking unfocused split pane's SFTP button focuses it so returning focus to paneA follows back.
    ctrl.moveTerminalToSplit((tabId: b.tabId, paneId: null), a.tabId, WorkspaceSplitSide.right);
    ctrl.focusPane(a, paneA.paneId);
    await ctrl.toggleSftpDrawer(pane: paneB);
    expect(ctrl.focusedPane, same(paneB));
    expect(ctrl.activeSftpSshSessionId, paneB.sessionId);
    expect(ctrl.activeSftpSessionId, contains(paneB.sessionId));
    ctrl.focusPane(a, paneA.paneId);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.activeSftpSshSessionId, paneA.sessionId);
    expect(ctrl.activeSftpSessionId, contains(paneA.sessionId));

    // 2. Closing a background tab currently pinned in the drawer falls back to the focused terminal.
    await ctrl.attachSftpToSshSession(paneC.sessionId, paneC.title);
    expect(ctrl.activeSftpSshSessionId, paneC.sessionId);
    expect(ctrl.activeSftpSessionId, contains(paneC.sessionId));
    await ctrl.closeTab(c.tabId);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.activeSftpSshSessionId, paneA.sessionId);
    expect(ctrl.activeSftpSessionId, contains(paneA.sessionId));

    // 3. Closing the drawer's active SFTP tab from SftpPage re-attaches to focusedPane upon return.
    ctrl.setPage(OrbitPage.sftp);
    final activeTabId = ctrl.activeSftpTabId!;
    await ctrl.closeSftpTab(activeTabId);
    expect(ctrl.activeSftpSessionId, isNull);
    ctrl.setPage(OrbitPage.workspace);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.activeSftpSshSessionId, paneA.sessionId);
    expect(ctrl.activeSftpSessionId, contains(paneA.sessionId));
  });

  test('Standalone SftpPage supports multi-tab SFTP sessions and tab cleanup', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);

    bridge.handler = (method, payload) async {
      if (method == 'openSshSession') {
        return {'id': payload['sessionId']};
      }
      if (method == 'openSftp') {
        final sid = payload['sshSessionId'] as String;
        return {'sftpSessionId': 'sftp-for-$sid', 'home': '/srv/$sid'};
      }
      if (method == 'sftpList') {
        final path = payload['path'] as String;
        return {
          'path': path,
          'parentPath': '/',
          'entries': [
            {
              'name': 'deploy.sh',
              'path': '$path/deploy.sh',
              'kind': 'file',
              'size': 512,
              'mode': 493,
              'permissions': '-rwxr-xr-x',
              'mtime': 1700000000,
              'uid': 0,
              'gid': 0,
            },
          ],
        };
      }
      return const <String, dynamic>{};
    };

    const host1 = HostModel(
      id: 'h1',
      name: 'Prod-Web',
      address: '10.1.0.10',
      port: 22,
      username: 'ubuntu',
      auth: 'agent',
      keepalive: 30,
      group: 'Prod',
      notes: '',
      favorite: true,
      hasPassword: false,
      updatedAt: '',
    );

    ctrl.setPage(OrbitPage.sftp);
    expect(ctrl.page, OrbitPage.sftp);
    expect(ctrl.activeSftpTab, isNull);

    await ctrl.openSftpHostTab(host1);
    expect(ctrl.page, OrbitPage.sftp);
    expect(ctrl.sftpTabs, hasLength(1));
    final firstTab = ctrl.activeSftpTab!;
    expect(firstTab.title, 'Prod-Web');
    expect(firstTab.state, 'running');
    expect(firstTab.entries.single.name, 'deploy.sh');

    await ctrl.openQuickSftpTab(
      name: 'Backup-NAS',
      username: 'admin',
      address: '10.1.0.99',
      port: 2222,
      password: 'pw',
      initialPath: '/mnt/backup',
    );
    expect(ctrl.sftpTabs, hasLength(2));
    expect(ctrl.activeSftpTab!.title, 'Backup-NAS');
    expect(ctrl.activeSftpTab!.currentPath, '/mnt/backup');

    await ctrl.closeSftpTab(firstTab.tabId);
    expect(ctrl.sftpTabs, hasLength(1));
    expect(
      bridge.calls.any((c) => c.$1 == 'closeSession' && c.$2['sessionId'] == firstTab.sshSessionId),
      isTrue,
    );
  });

  testWidgets('Opening SyncPage when signed in loads manage data without build-phase setState', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _FakeOrbitBridge();
    bridge.handler = (method, payload) async {
      if (method == 'listHosts' ||
          method == 'listGroups' ||
          method == 'listKnownHosts' ||
          method == 'syncListDevices' ||
          method == 'syncListRevisions') {
        return <dynamic>[];
      }
      if (method == 'syncGetStatus') {
        return {
          'phase': 'synced',
          'signedIn': true,
          'vaultConfigured': true,
          'vaultUnlocked': true,
          'email': 'user@example.com',
          'serverUrl': 'https://sync.example.com',
        };
      }
      return <String, dynamic>{};
    };

    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    expect(controller.syncStatus.signedIn, isTrue);

    controller.setPage(OrbitPage.sync);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(SyncPage), findsOneWidget);
    expect(bridge.calls.any((c) => c.$1 == 'syncListDevices'), isTrue);
    expect(bridge.calls.any((c) => c.$1 == 'syncListRevisions'), isTrue);
  });

  testWidgets('Desktop terminal extra keys scroll horizontally with the mouse wheel', (tester) async {
    final (bridge, scrollable, list) = await _pumpDesktopExtraKeys(tester);
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: tester.getCenter(list)));

    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 120)));
    await tester.pump();
    expect(scrollable.position.pixels, closeTo(120, 0.001));

    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -240)));
    await tester.pump();
    expect(scrollable.position.pixels, 0);
    expect(
      bridge.calls.where((call) => call.$1 == 'scrollTerminal'),
      isEmpty,
    );
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets('Desktop terminal extra keys can be dragged with the mouse', (tester) async {
    final (_, scrollable, list) = await _pumpDesktopExtraKeys(tester);
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    expect(
      ScrollConfiguration.of(tester.element(list)).dragDevices,
      contains(PointerDeviceKind.mouse),
    );
    await tester.drag(
      list,
      const Offset(-140, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();

    expect(scrollable.position.pixels, greaterThan(0));
  });

  testWidgets('Desktop sword cat reacts to hover, tap and reduced motion', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    addTearDown(controller.dispose);
    Future<void> showCat({bool reduced = false}) => tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: Scaffold(
            body: WorkspaceWelcomeView(controller: controller, onNewHost: () {}),
          ),
        ),
      ),
    );
    await showCat();
    final cat = find.byType(SwordCat);
    expect(tester.getTopLeft(cat).dx, 0);
    expect(tester.getSize(cat), const Size(48, 90));
    // Track the dark pixels of the upper eye while the cat is sideways.
    Future<double> eyeCenter() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.descendant(of: cat, matching: find.byType(RepaintBoundary)),
      );
      final center = await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final rgba = (await image.toByteData())!;
          final ink = <int>[];
          for (var y = 27; y < 37; y++) {
            for (var x = 2; x < 20; x++) {
              final index = 4 * (y * image.width + x);
              if (rgba.getUint8(index + 3) > 200 && rgba.getUint8(index) < 100) {
                ink.add(x);
              }
            }
          }
          return ink.reduce((a, b) => a + b) / ink.length;
        } finally {
          image.dispose();
        }
      });
      return center!;
    }
    final restingEye = await eyeCenter();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(cat) + const Offset(20, 0));
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pumpAndSettle();
    expect(tester.getSize(cat).width, 48);
    expect(await eyeCenter(), greaterThan(restingEye + 1));
    await tester.tap(cat);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump(const Duration(milliseconds: 190));
    expect(tester.getSize(cat).width, inExclusiveRange(48, 128));
    await tester.pumpAndSettle();
    expect(tester.getSize(cat).width, 128);
    await tester.pump(const Duration(milliseconds: 1500));
    expect(tester.binding.hasScheduledFrame, isTrue);
    await showCat(reduced: true);
    await tester.pumpAndSettle();
    await tester.tap(cat);
    await tester.pump();
    expect(tester.getSize(cat).width, 48);
    await tester.pump(const Duration(seconds: 4));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets(
    'Desktop welcome title aligns with quick connect bar while sword cat peeks and yields only on expand',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = WorkbenchController(_FakeOrbitBridge());
      addTearDown(controller.dispose);

      Future<void> pumpAt(Size size) async {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: WorkspaceWelcomeView(
                key: ValueKey('welcome-${size.width}'),
                controller: controller,
                onNewHost: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final cat = find.byType(SwordCat);
      final brandIcon = find.byKey(const ValueKey('welcome-brand-icon'));
      final quickConnect = find.byKey(const ValueKey('welcome-quick-connect'));

      for (final size in const [
        Size(664, 620), // 960px min window with rail + sidebar
        Size(1044, 762), // 1340px default window with rail + sidebar
        Size(1200, 762), // wide desktop window
      ]) {
        await pumpAt(size);

        final peekingCatRect = tester.getRect(cat);
        final peekingBrandRect = tester.getRect(brandIcon);
        final quickRect = tester.getRect(quickConnect);

        expect(peekingCatRect.left, 0);
        expect(peekingCatRect.width, SwordCat.collapsedWidth);
        expect(peekingBrandRect.left, quickRect.left);
        expect(peekingBrandRect.left, greaterThanOrEqualTo(peekingCatRect.right + 8));
        expect(peekingCatRect.bottom, lessThanOrEqualTo(quickRect.top));

        // Expand cat: title shifts only when the expanded cat needs the space,
        // and never overlaps the cat or moves the quick connect bar.
        await tester.tap(cat);
        await tester.pumpAndSettle();
        final expandedCatRect = tester.getRect(cat);
        final expandedBrandRect = tester.getRect(brandIcon);
        expect(expandedCatRect.width, SwordCat.expandedWidth);
        expect(tester.getRect(quickConnect).left, quickRect.left);
        expect(expandedBrandRect.left, greaterThanOrEqualTo(expandedCatRect.right + 8));
        expect(expandedCatRect.bottom, lessThanOrEqualTo(quickRect.top));
        if (size.width >= 1200) {
          expect(expandedBrandRect.left, quickRect.left);
        } else {
          expect(expandedBrandRect.left, greaterThan(quickRect.left));
        }

        // Collapse cat: title returns to exact alignment with the quick connect bar.
        await tester.tap(cat);
        await tester.pumpAndSettle();
        expect(tester.getRect(cat).width, SwordCat.collapsedWidth);
        expect(tester.getRect(brandIcon).left, quickRect.left);
      }
    },
  );

  testWidgets('Sword cat looks right toward the quick connect field while typing', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: WorkspaceWelcomeView(controller: controller, onNewHost: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final cat = find.byType(SwordCat);
    Future<double> eyeCenter() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.descendant(of: cat, matching: find.byType(RepaintBoundary)),
      );
      final center = await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final rgba = (await image.toByteData())!;
          final ink = <int>[];
          for (var y = 27; y < 37; y++) {
            for (var x = 2; x < 24; x++) {
              final index = 4 * (y * image.width + x);
              if (rgba.getUint8(index + 3) > 200 && rgba.getUint8(index) < 100) {
                ink.add(x);
              }
            }
          }
          return ink.reduce((a, b) => a + b) / ink.length;
        } finally {
          image.dispose();
        }
      });
      return center!;
    }

    final restingEye = await eyeCenter();
    await tester.enterText(find.byType(TextField), 'root@example.com');
    await tester.pumpAndSettle();
    expect(await eyeCenter(), greaterThan(restingEye + 1));
  });

  testWidgets('Phone quick connect supports large text, validation and the keyboard', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    await controller.updatePreferences(controller.preferences.copyWith(locale: 'en-US'));
    await tester.pumpAndSettle();
    final quickTitle = find.text('Quick connect');
    expect(quickTitle, findsOneWidget);
    final peekingCat = tester.getRect(find.byType(SwordCat));
    expect(peekingCat.width, 48);
    expect(tester.getRect(quickTitle).left, greaterThanOrEqualTo(peekingCat.right + 8));
    expect(tester.getRect(quickTitle).left, lessThan(80));
    await tester.tap(find.byType(SwordCat));
    await tester.pumpAndSettle();
    final expandedCat = tester.getRect(find.byType(SwordCat));
    expect(expandedCat.width, 128);
    expect(tester.getRect(quickTitle).left, greaterThanOrEqualTo(expandedCat.right + 8));
    final field = find.byType(TextField);
    await tester.enterText(field, 'invalid');
    tester.view.viewInsets = FakeViewPadding(bottom: 240 * tester.view.devicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    expect(find.byType(MobileBottomNav), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();
    expect(find.text(controller.strings.t('mobile.invalid')), findsOneWidget);
    await tester.tap(find.byTooltip('Clear input'));
    await tester.pumpAndSettle();
    expect(find.text(controller.strings.t('mobile.invalid')), findsNothing);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.byType(MobileBottomNav), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Wide compact hosts keep SSH config import accessible by touch', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(700, 430));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('主机'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导入 SSH Config'));
    await tester.pumpAndSettle();
    expect(find.text('导入 ~/.ssh/config'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Phone host filters share drawer state and deletion requires confirmation', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    controller.hosts = [
      for (final group in ['Dev', 'Production' * 10])
        HostModel.fromJson({
          'id': group,
          'name': 'Server $group',
          'address': '2001:db8::1',
          'port': 22,
          'username': 'deploy',
          'group': group,
        }),
    ];
    await tester.tap(find.text('主机'));
    await tester.pumpAndSettle();
    expect(find.text('SSH'), findsNWidgets(2));
    await tester.tap(find.text('Dev'));
    await tester.pumpAndSettle();
    expect(controller.selectedGroup, 'Dev');
    expect(find.text('SSH'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    expect(controller.hostSearch, 'missing');
    await tester.tap(find.text('清除筛选'));
    await tester.pumpAndSettle();
    expect(controller.selectedGroup, isEmpty);
    expect(controller.hostSearch, isEmpty);
    controller.setHostSearch('Dev');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'Dev');
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除主机？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(bridge.calls.where((call) => call.$1 == 'deleteHost'), isEmpty);
    await tester.tap(find.text('SFTP').first);
    await tester.pumpAndSettle();
    expect(controller.pendingPassword?.sftpPageTab, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Compact mobile layout renders all pages and terminal extra keys without overflow', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _FakeOrbitBridge();
    bridge.handler = (method, payload) async {
      if (method == 'openSshSession') {
        return {'id': payload['sessionId']};
      }
      if (method == 'openSftp') {
        return {'sftpSessionId': 'sftp-mobile-1', 'home': '/root'};
      }
      if (method == 'sftpList') {
        return {
          'path': '/root',
          'parentPath': '/',
          'entries': [
            {
              'name': 'README.md',
              'path': '/root/README.md',
              'kind': 'file',
              'size': 2048,
              'mode': 420,
              'permissions': '-rw-r--r--',
              'mtime': 1700000000,
              'uid': 0,
              'gid': 0,
            },
          ],
        };
      }
      if (method == 'listHosts' ||
          method == 'listGroups' ||
          method == 'listKnownHosts' ||
          method == 'syncListDevices' ||
          method == 'syncListRevisions') {
        return <dynamic>[];
      }
      return <String, dynamic>{};
    };

    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Seed a host and open an SSH terminal tab to verify mobile extra keys bar
    final host = HostModel.fromJson({
      'id': 'mobile-h1',
      'name': 'Edge Node',
      'address': '10.0.0.8',
      'port': 22,
      'username': 'root',
      'auth': 'agent',
      'group': 'Prod',
    });
    controller.hosts = [host];
    await controller.openHostTab(host);
    await tester.pumpAndSettle();
    expect(find.text('ESC'), findsOneWidget);
    expect(find.text('CTRL'), findsOneWidget);
    final escChip = find.ancestor(
      of: find.text('ESC'),
      matching: find.byType(AnimatedContainer),
    ).first;
    expect(tester.getSize(escChip).height, greaterThanOrEqualTo(40));
    expect(tester.takeException(), isNull);

    // Cycle through every page on 390x844 phone dimensions to catch any overflow
    for (final page in OrbitPage.values) {
      controller.setPage(page);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Overflow or error on $page');
    }

    // Open an SFTP tab in compact mode and verify mobile file row renders cleanly
    await controller.openSftpHostTab(host);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Obsidian Gold component themes and micro-interactions settle cleanly', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final theme = buildOrbitTheme(highContrast: false);
    final elevatedShape =
        theme.elevatedButtonTheme.style?.shape?.resolve(const <WidgetState>{});
    final outlinedShape =
        theme.outlinedButtonTheme.style?.shape?.resolve(const <WidgetState>{});
    expect(
      elevatedShape,
      isA<RoundedRectangleBorder>().having(
        (s) => s.borderRadius,
        'borderRadius',
        BorderRadius.circular(5),
      ),
    );
    expect(
      outlinedShape,
      isA<RoundedRectangleBorder>().having(
        (s) => s.borderRadius,
        'borderRadius',
        BorderRadius.circular(5),
      ),
    );

    final controller = WorkbenchController(_FakeOrbitBridge());
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    // Toggle sidebar collapse/expand animation
    controller.toggleSidebar();
    await tester.pumpAndSettle();
    expect(find.byType(HostSidebar), findsNothing);
    controller.toggleSidebar();
    await tester.pumpAndSettle();
    expect(find.byType(HostSidebar), findsOneWidget);

    // Trigger animated toast notice and modal password prompt
    controller.showNotice('已同步配置');
    await tester.pumpAndSettle();
    expect(find.text('已同步配置'), findsOneWidget);

    for (final page in OrbitPage.values) {
      controller.setPage(page);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Failed settling on $page');
    }
  });

  test('DisplayCornerInsets computes safe bottom and horizontal clearance for rounded screens', () {
    const corners = DisplayCornerInsets(
      topLeft: 40,
      topRight: 40,
      bottomLeft: 40,
      bottomRight: 40,
    );

    // Hidden gesture indicator (padding.bottom == 0) still reserves bottom + corner clearance.
    final hiddenBar = corners.resolveBottomNavPadding(
      mediaPadding: EdgeInsets.zero,
      isMobileOverride: true,
      isAndroidOverride: true,
    );
    expect(hiddenBar.bottom, greaterThanOrEqualTo(14.0));
    expect(hiddenBar.left, greaterThanOrEqualTo(14.0));
    expect(hiddenBar.right, greaterThanOrEqualTo(14.0));

    // Visible gesture bar (padding.bottom == 20) keeps 20dp bottom + horizontal corner clearance.
    final gestureBar = corners.resolveBottomNavPadding(
      mediaPadding: const EdgeInsets.only(bottom: 20),
      isMobileOverride: true,
      isAndroidOverride: true,
    );
    expect(gestureBar.bottom, 20.0);
    expect(gestureBar.left, greaterThanOrEqualTo(10.0));
    expect(gestureBar.right, greaterThanOrEqualTo(10.0));

    // 3-button nav bar tall enough to clear the 40dp corner radius needs no horizontal inset.
    final threeButtonBar = corners.resolveBottomNavPadding(
      mediaPadding: const EdgeInsets.only(bottom: 48),
      isMobileOverride: true,
      isAndroidOverride: true,
    );
    expect(threeButtonBar.bottom, 48.0);
    expect(threeButtonBar.left, 0.0);
    expect(threeButtonBar.right, 0.0);
  });

  testWidgets('MobileBottomNav keeps all items inside rounded screen corners without overflow', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = WorkbenchController(_FakeOrbitBridge());
    addTearDown(controller.dispose);
    const corners = DisplayCornerInsets(bottomLeft: 40, bottomRight: 40);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: MediaQuery(
          data: const MediaQueryData(size: Size(360, 800), padding: EdgeInsets.zero),
          child: Scaffold(
            body: const SizedBox.expand(),
            bottomNavigationBar: MobileBottomNav(
              controller: controller,
              cornerInsets: corners,
              isMobileOverride: true,
              isAndroidOverride: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final navRect = tester.getRect(find.byType(MobileBottomNav));
    final firstItemRect = tester.getRect(find.text('终端'));
    final lastItemRect = tester.getRect(find.text('设置'));

    expect(firstItemRect.left, greaterThan(15.0));
    expect(360.0 - lastItemRect.right, greaterThan(15.0));
    expect(navRect.bottom - firstItemRect.bottom, greaterThan(18.0));
    expect(navRect.bottom - lastItemRect.bottom, greaterThan(18.0));
  });

  testWidgets('Mobile terminal keyboard toggle hides and re-shows IME inside Scaffold without refocus bounce', (tester) async {
    _mockSupportDirectory();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final bridge = _FakeOrbitBridge();
    bridge.handler = (method, payload) async {
      if (method == 'openSshSession') {
        return {'id': payload['sessionId']};
      }
      if (method == 'listHosts' ||
          method == 'listGroups' ||
          method == 'listKnownHosts' ||
          method == 'syncListDevices' ||
          method == 'syncListRevisions') {
        return <dynamic>[];
      }
      return <String, dynamic>{};
    };

    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    final tab = await _openTerminal(controller, 'deploy');
    tab.panes.single.state = 'running';
    await tester.pumpAndSettle();

    // Simulate soft keyboard currently open (Scaffold consumes MediaQuery.viewInsets.bottom to 0).
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();

    final hideBtn = find.byTooltip('收起虚拟键盘');
    expect(hideBtn, findsOneWidget);

    final textInputLog = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.textInput,
      (call) async {
        textInputLog.add(call.method);
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput, null));

    // Tapping the virtual keyboard button while keyboard is open must hide IME and keep it dismissed across rebuilds.
    await tester.tap(hideBtn);
    await tester.pumpAndSettle();

    expect(textInputLog, contains('TextInput.hide'));

    // Simulate keyboard closing + parent rebuild; didUpdateWidget must NOT bounce the keyboard back open.
    textInputLog.clear();
    tester.view.viewInsets = FakeViewPadding.zero;
    controller.setHostSearch('');
    await tester.pumpAndSettle();

    expect(textInputLog.where((m) => m == 'TextInput.show'), isEmpty);

    // Now tapping the virtual keyboard button again must attach & show IME in proper order.
    final showBtn = find.byTooltip('打开虚拟键盘');
    expect(showBtn, findsOneWidget);

    await tester.tap(showBtn);
    await tester.pumpAndSettle();

    final setClientIdx = textInputLog.indexOf('TextInput.setClient');
    final setStateIdx = textInputLog.indexOf('TextInput.setEditingState');
    final showIdx = textInputLog.indexOf('TextInput.show');
    expect(setClientIdx, greaterThanOrEqualTo(0));
    expect(setStateIdx, greaterThan(setClientIdx));
    expect(showIdx, greaterThan(setStateIdx));
  });

  test('SFTP shell quoting, ETA formatting, and smart double-click preview routing', () {
    expect(quotePosixShellArg(''), "''");
    expect(quotePosixShellArg('/var/log/my app'), "'/var/log/my app'");
    expect(quotePosixShellArg("/tmp/a'b"), r"'/tmp/a'\''b'");
    expect(quotePosixShellArg(r'/tmp/$(whoami);rm -rf /'), r"'/tmp/$(whoami);rm -rf /'");

    expect(formatEta(null), '');
    expect(formatEta(0), '');
    expect(formatEta(9), '9s');
    expect(formatEta(125), '2m 05s');
    expect(formatEta(3720), '1h 02m');

    SftpEntryModel makeEntry(String name, int size, {String kind = 'file'}) => SftpEntryModel(
          name: name,
          path: '/srv/$name',
          kind: kind,
          size: size,
          mode: 420,
          permissions: '-rw-r--r--',
          mtime: 1700000000,
          uid: 0,
          gid: 0,
        );

    expect(shouldOpenInPreviewOnDoubleTap(makeEntry('docker-compose.yml', 4096)), isTrue);
    expect(shouldOpenInPreviewOnDoubleTap(makeEntry('access.log', 50 * 1024 * 1024)), isTrue);
    expect(shouldOpenInPreviewOnDoubleTap(makeEntry('backup.tar.gz', 1024)), isFalse);
    expect(shouldOpenInPreviewOnDoubleTap(makeEntry('diagram.png', 2 * 1024 * 1024)), isTrue);
    expect(shouldOpenInPreviewOnDoubleTap(makeEntry('raw.png', 20 * 1024 * 1024)), isFalse);
    expect(shouldOpenInPreviewOnDoubleTap(makeEntry('subdir', 0, kind: 'directory')), isFalse);
  });

  testWidgets(
    'WorkbenchController queues SFTP conflicts FIFO, cascades batch applyAll, retains background drawer sessions, and coalesces upload refreshes',
    (tester) async {
      _mockSupportDirectory();
      final bridge = _FakeOrbitBridge();
      final ctrl = WorkbenchController(bridge);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      bridge.handler = (method, payload) async {
        if (method == 'openSshSession') {
          return {'id': payload['sessionId']};
        }
        if (method == 'openSftp') {
          final sid = payload['sshSessionId'] as String;
          return {'sftpSessionId': 'lease-$sid', 'home': '/root'};
        }
        if (method == 'sftpList') {
          return {
            'path': payload['path'] ?? '/root',
            'parentPath': '/',
            'entries': const <dynamic>[],
          };
        }
        return const <String, dynamic>{};
      };

      const standaloneHost = HostModel(
        id: 'sa-1',
        name: 'Standalone-DB',
        address: '10.0.2.15',
        port: 22,
        username: 'postgres',
        auth: 'agent',
        keepalive: 30,
        group: '',
        notes: '',
        favorite: false,
        hasPassword: false,
        updatedAt: '',
      );

      // Changing the visible session retains both independent and terminal-backed channels.
      await ctrl.openStandaloneSftp(standaloneHost);
      final standaloneSshId = ctrl.activeSftpSshSessionId!;
      expect(ctrl.sftpTabs.single.sshSessionId, standaloneSshId);

      await ctrl.attachSftpToSshSession('term-ssh-0', 'Terminal-0');
      await tester.pump();
      expect(
        bridge.calls.any((c) => c.$1 == 'closeSession' && c.$2['sessionId'] == standaloneSshId),
        isFalse,
      );

      await ctrl.attachSftpToSshSession('term-ssh-1', 'Terminal-1');
      await tester.pump();
      expect(
        bridge.calls.any((c) => c.$1 == 'closeSftp' && c.$2['sftpSessionId'] == 'lease-term-ssh-0'),
        isFalse,
      );
      expect(
        bridge.calls.any((c) => c.$1 == 'closeSession' && c.$2['sessionId'] == 'term-ssh-0'),
        isFalse,
      );
      expect(ctrl.activeSftpSessionId, 'lease-term-ssh-1');

      // 2. Concurrent SFTP conflict prompts queue FIFO and cascade batch applyAll.
      bridge._events.add({
        'type': 'sftpConflict',
        'promptId': 'p1',
        'transferId': 't1',
        'batchId': 'batch-alpha',
        'direction': 'download',
        'targetPath': '/tmp/a.bin',
        'sourceSize': 1024,
        'targetSize': 512,
        'canResume': true,
      });
      bridge._events.add({
        'type': 'sftpConflict',
        'promptId': 'p2',
        'transferId': 't2',
        'batchId': 'batch-alpha',
        'direction': 'download',
        'targetPath': '/tmp/b.bin',
        'sourceSize': 1024,
        'targetSize': 2048,
        'canResume': false,
      });
      bridge._events.add({
        'type': 'sftpConflict',
        'promptId': 'p3',
        'transferId': 't3',
        'batchId': 'batch-beta',
        'direction': 'upload',
        'targetPath': '/root/c.txt',
        'canResume': true,
      });
      await tester.pump();

      expect(ctrl.pendingConflict?.promptId, 'p1');
      expect(ctrl.pendingConflictCount, 3);

      await ctrl.resolveSftpConflict(ctrl.pendingConflict!, 'resume', true);
      await tester.pump();

      final resolveCalls = bridge.calls.where((c) => c.$1 == 'sftpResolveConflict').toList();
      expect(resolveCalls, hasLength(1));
      expect(resolveCalls.single.$2['promptId'], 'p1');
      expect(resolveCalls.single.$2['decision'], 'resume');
      expect(ctrl.pendingConflict?.promptId, 'p2');
      expect(ctrl.pendingConflictCount, 2);
      await ctrl.resolveSftpConflict(ctrl.pendingConflict!, 'skip', false);
      expect(ctrl.pendingConflict?.promptId, 'p3');
      expect(ctrl.pendingConflictCount, 1);

      // Cancelling t3 clears stale conflict prompt p3 automatically
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 't3',
        'sessionId': 'lease-term-ssh-1',
        'direction': 'upload',
        'status': 'cancelled',
        'totalBytes': 100,
        'transferredBytes': 0,
      });
      await tester.pump();
      expect(ctrl.pendingConflict, isNull);

      // 3. 8 rapid completed uploads coalesce into a single debounced sftpList refresh
      bridge.calls.removeWhere((c) => c.$1 == 'sftpList');
      for (var i = 0; i < 8; i++) {
        bridge._events.add({
          'type': 'sftpProgress',
          'transferId': 'up-$i',
          'sessionId': 'lease-term-ssh-1',
          'direction': 'upload',
          'remotePath': '/root/file_$i.txt',
          'status': 'completed',
          'totalBytes': 64,
          'transferredBytes': 64,
        });
      }
      await tester.pump(const Duration(milliseconds: 80));
      expect(bridge.calls.where((c) => c.$1 == 'sftpList'), isEmpty);

      await tester.pump(const Duration(milliseconds: 260));
      expect(bridge.calls.where((c) => c.$1 == 'sftpList'), hasLength(1));
    },
  );

  test('SFTP navigation history, per-host bookmarks, and bidirectional Terminal CWD sync work end-to-end', () async {
    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);

    bridge.handler = (method, payload) async {
      if (method == 'openSshSession') {
        return {'id': payload['sessionId']};
      }
      if (method == 'openSftp') {
        return {'sftpSessionId': 'sftp-nav-1', 'home': '/home/ubuntu'};
      }
      if (method == 'sftpList') {
        final p = payload['path'] as String;
        return {
          'path': p,
          'parentPath': '/',
          'entries': const <dynamic>[],
        };
      }
      if (method == 'getTerminalWorkingDir') {
        return {'cwd': '/srv/releases/current'};
      }
      if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
        return const <dynamic>[];
      }
      return const <String, dynamic>{};
    };

    final tab = await _openTerminal(ctrl, 'ubuntu');
    final pane = tab.panes.single;
    pane.state = 'running';

    await ctrl.attachSftpToSshSession(pane.sessionId, 'App-Server');
    expect(ctrl.sftpPath, '/home/ubuntu');

    await ctrl.refreshSftp(path: '/var');
    await ctrl.refreshSftp(path: '/var/log');
    expect(ctrl.sftpPath, '/var/log');
    expect(ctrl.sftpBackStack, ['/home/ubuntu', '/var']);

    await ctrl.sftpGoBack();
    expect(ctrl.sftpPath, '/var');
    expect(ctrl.sftpForwardStack, ['/var/log']);

    await ctrl.sftpGoForward();
    expect(ctrl.sftpPath, '/var/log');

    // Per-host bookmarks persist via savePreferences
    await ctrl.toggleSftpBookmark('host-1', '/var/log');
    expect(ctrl.isPathBookmarked('host-1', '/var/log'), isTrue);
    expect(ctrl.bookmarksForKey('host-1'), ['/var/log']);
    await ctrl.toggleSftpBookmark('host-1', '/var/log');
    expect(ctrl.isPathBookmarked('host-1', '/var/log'), isFalse);

    // SFTP -> Terminal cd quotes special characters safely
    await ctrl.cdFocusedTerminalTo("/var/log/app's dir");
    final termInputs = bridge.calls.where((c) => c.$1 == 'sendTerminalInput').toList();
    expect(termInputs.last.$2['data'], "cd -- '/var/log/app'\\''s dir'\r");

    // Terminal OSC 7 -> SFTP drawer syncs CWD
    await ctrl.syncSftpDrawerWithTerminalCwd();
    expect(ctrl.sftpPath, '/srv/releases/current');
  });

  test('Windows drive selector enumerates assigned letters without probing volumes', () {
    final attempts = <String>[];
    final roots = IOOverrides.runZoned(windowsDriveRoots, createDirectory: (path) {
      attempts.add(path);
      throw StateError('Unexpected volume probe');
    });
    expect(attempts, isEmpty);
    expect(roots, contains('${Platform.environment['SystemDrive']}\\'));
  }, skip: !Platform.isWindows);

  testWidgets('Local explorer shows a first page while later metadata is pending', (tester) async {
    final controller = WorkbenchController(_FakeOrbitBridge());
    addTearDown(controller.dispose);
    final pane = GlobalKey<SftpLocalExplorerPaneState>();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SftpLocalExplorerPane(
        key: pane,
        controller: controller,
        initialPath: '',
        remoteReady: true,
        onUploadToRemote: (_) async {},
        onDownloadFromRemoteDrop: (_, _) async {},
        onDirectoryChanged: (_) {},
      )),
    ));
    final metadata = File('pubspec.yaml').statSync();
    final first = Completer<FileStat>();
    final rest = Completer<FileStat>();
    var started = 0;
    final files = List.generate(24, (i) => _TestListingFile('folder/file-$i', () {
      started++;
      return i < 16 ? first.future : rest.future;
    }));
    final listing = IOOverrides.runZoned(
      () => pane.currentState!.refresh(path: 'folder'),
      createDirectory: (path) => _TestListingDirectory(path, Stream.fromIterable(files)),
    );
    await tester.pump();
    expect(started, 16);
    first.complete(metadata);
    await tester.pump();
    expect(started, 24);
    expect(find.text('file-0'), findsOneWidget);
    expect(find.text('file-16'), findsNothing);
    rest.complete(metadata);
    await listing;
    await tester.pumpAndSettle();
    expect(find.text('file-16'), findsOneWidget);
  });

  testWidgets('Local explorer coalesces refreshes received during directory loading', (tester) async {
    final dir = Directory.systemTemp.createTempSync('orbit-local-refresh-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final controller = WorkbenchController(_FakeOrbitBridge());
    final key = GlobalKey<SftpLocalExplorerPaneState>();
    var loads = 0;
    var observing = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SftpLocalExplorerPane(
        key: key,
        controller: controller,
        remoteReady: true,
        initialPath: dir.path,
        onUploadToRemote: (_) async {},
        onDownloadFromRemoteDrop: (_, _) async {},
        onDirectoryChanged: (_) {
          if (observing && ++loads == 1) {
            File(p.join(dir.path, 'download.txt')).writeAsStringSync('done');
          }
        },
      )),
    ));
    await tester.runAsync(() async {
      observing = true;
      final pane = key.currentState!;
      final listing = pane.refresh(path: dir.path);
      final refresh = pane.refresh();
      final repeated = pane.refresh();
      await Future.wait([listing, refresh, repeated]);
    });
    await tester.pumpAndSettle();
    expect(loads, 2);
    expect(find.text('download.txt'), findsOneWidget);
  });

  testWidgets(
    'SftpPage Dual-Pane explorer, statvfs disk bar, and SftpPreviewEditorDialog atomic Ctrl+S save work cleanly',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final localTempDir = Directory.systemTemp.createTempSync('orbit-dual-pane-local-');
      File('${localTempDir.path}${Platform.pathSeparator}local_note.txt').writeAsStringSync('hello');
      final localSubdir = Directory(p.join(localTempDir.path, 'empty'))..createSync();
      addTearDown(() => localTempDir.deleteSync(recursive: true));

      final saveResponse = Completer<void>();
      final bridge = _FakeOrbitBridge();
      bridge.handler = (method, payload) async {
        if (method == 'openSshSession') {
          return {'id': payload['sessionId']};
        }
        if (method == 'openSftp') {
          return {'sftpSessionId': 'sftp-dual-1', 'home': '/etc/nginx'};
        }
        if (method == 'sftpList') {
          return {
            'path': '/etc/nginx',
            'parentPath': '/etc',
            'fsInfo': {
              'totalBytes': 100 * 1024 * 1024 * 1024,
              'freeBytes': 45 * 1024 * 1024 * 1024,
              'availBytes': 40 * 1024 * 1024 * 1024,
            },
            'entries': [
              {
                'name': 'nginx.conf',
                'path': '/etc/nginx/nginx.conf',
                'kind': 'file',
                'size': 24,
                'mode': 420,
                'permissions': '-rw-r--r--',
                'mtime': 1700000000,
                'uid': 0,
                'gid': 0,
              },
            ],
          };
        }
        if (method == 'sftpReadPreview') {
          return {
            'path': '/etc/nginx/nginx.conf',
            'name': 'nginx.conf',
            'kind': 'text',
            'size': 22,
            'mtime': 1700000000,
            'mode': 420,
            'permissions': '-rw-r--r--',
            'truncated': false,
            'tailMode': false,
            'editable': true,
            'content': 'worker_processes auto;',
          };
        }
        if (method == 'sftpWriteFile') {
          await saveResponse.future;
          return {
            'name': 'nginx.conf',
            'path': '/etc/nginx/nginx.conf',
            'kind': 'file',
            'size': (payload['content'] as String).length,
            'mode': 420,
            'permissions': '-rw-r--r--',
            'mtime': 1700000050,
            'uid': 0,
            'gid': 0,
          };
        }
        if (method == 'listHosts' ||
            method == 'listGroups' ||
            method == 'listKnownHosts' ||
            method == 'syncListDevices' ||
            method == 'syncListRevisions') {
          return <dynamic>[];
        }
        return <String, dynamic>{};
      };

      final controller = WorkbenchController(bridge);
      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      const host = HostModel(
        id: 'nginx-1',
        name: 'Edge-Gateway',
        address: '10.2.0.5',
        port: 22,
        username: 'root',
        auth: 'agent',
        keepalive: 30,
        group: 'Prod',
        notes: '',
        favorite: true,
        hasPassword: false,
        updatedAt: '',
      );
      await controller.openSftpHostTab(host);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(SftpDiskSpaceBar), findsOneWidget);

      // Toggle Dual-Pane Local <-> Remote workbench
      await controller.updatePreferences(
        controller.preferences.copyWith(sftpDualPane: true),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(SftpLocalExplorerPane), findsOneWidget);

      final localPaneState = tester.state<SftpLocalExplorerPaneState>(
        find.byType(SftpLocalExplorerPane),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        await localPaneState.refresh(path: localTempDir.path, recordHistory: false);
      });
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('local_note.txt'), findsOneWidget);

      final localEntrance = find.descendant(
        of: find.byType(SftpLocalExplorerPane),
        matching: find.byType(OrbitDirectionalEntrance),
      );
      final localEntranceState = tester.state(localEntrance);
      await tester.runAsync(() => localPaneState.refresh(path: localSubdir.path));
      await tester.pumpAndSettle();
      expect(tester.state(localEntrance), same(localEntranceState));
      expect(tester.widget<OrbitDirectionalEntrance>(localEntrance).direction, 1);
      await tester.runAsync(() => localPaneState.refresh(path: localTempDir.path));
      await tester.pump();
      expect(tester.state(localEntrance), same(localEntranceState));
      final localSlide = tester.widget<Transform>(
        find.descendant(of: localEntrance, matching: find.byType(Transform)).first,
      );
      expect(localSlide.transform.getTranslation().y, lessThan(0));
      await tester.pumpAndSettle();

      await tester.binding.setSurfaceSize(const Size(850, 860));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(controller.preferences.sftpDualPane, isTrue);
      expect(find.byType(SftpLocalExplorerPane), findsNothing);
      expect(find.text('nginx.conf'), findsOneWidget);

      await tester.binding.setSurfaceSize(const Size(1340, 860));
      await tester.pump();
      expect(find.byType(SftpLocalExplorerPane), findsOneWidget);
      // Allow the remounted pane's real filesystem listing to finish.
      for (var i = 0; i < 100 && find.text('local_note.txt').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('local_note.txt'), findsOneWidget);

      // Open built-in atomic editor dialog for nginx.conf
      final entry = controller.activeSftpTab!.entries.single;
      final navContext = tester.element(find.byType(SftpDiskSpaceBar));
      unawaited(
        openSftpPreviewEditorDialog(
          navContext,
          controller: controller,
          sftpSessionId: 'sftp-dual-1',
          entry: entry,
          onDownload: () {},
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('worker_processes auto;'), findsOneWidget);

      // Edit content and save via button
      final editorField = find.widgetWithText(TextField, 'worker_processes auto;');
      await tester.enterText(editorField, 'worker_processes 4;');
      await tester.pump();

      final saveBtn = find.text(controller.strings.t('sftp.editor.save'));
      await tester.tap(saveBtn);
      await tester.pump();
      await tester.enterText(find.widgetWithText(TextField, 'worker_processes 4;'), 'worker_processes 8;');
      saveResponse.complete();
      await tester.pump(const Duration(milliseconds: 350));

      final writeCalls = bridge.calls.where((c) => c.$1 == 'sftpWriteFile').toList();
      expect(writeCalls, hasLength(1));
      expect(writeCalls.single.$2['path'], '/etc/nginx/nginx.conf');
      expect(writeCalls.single.$2['content'], 'worker_processes 4;');
      expect(writeCalls.single.$2['expectedMtime'], 1700000000);
      await tester.tap(saveBtn);
      await tester.pump();
      final lastWrite = bridge.calls.lastWhere((c) => c.$1 == 'sftpWriteFile');
      expect(lastWrite.$2['content'], 'worker_processes 8;');
      expect(lastWrite.$2['expectedMtime'], 1700000050);
    },
  );

  testWidgets(
    'HostSidebar connects in 0ms without double-tap lag, switches live servers offstage, and SFTP rows select in 0ms',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = _FakeOrbitBridge();
      bridge.handler = (method, payload) async {
        if (method == 'openSshSession') {
          return {'id': payload['sessionId']};
        }
        if (method == 'openSftp') {
          return {'sftpSessionId': 'sftp-instant', 'home': '/etc'};
        }
        if (method == 'sftpList') {
          return {
            'path': '/etc',
            'parentPath': '/',
            'entries': [
              {
                'name': 'hosts',
                'path': '/etc/hosts',
                'kind': 'file',
                'size': 64,
                'mode': 420,
                'permissions': '-rw-r--r--',
                'mtime': 1700000000,
                'uid': 0,
                'gid': 0,
              },
            ],
          };
        }
        if (method == 'sftpReadPreview') {
          return {
            'path': '/etc/hosts',
            'name': 'hosts',
            'kind': 'text',
            'size': 19,
            'mtime': 1700000000,
            'mode': 420,
            'permissions': '-rw-r--r--',
            'truncated': false,
            'tailMode': false,
            'editable': true,
            'content': '127.0.0.1 localhost',
          };
        }
        if (method == 'listHosts') {
          return [
            {
              'id': 'h-alpha',
              'name': 'Node-Alpha',
              'address': '10.0.0.1',
              'port': 22,
              'username': 'root',
              'auth': 'agent',
              'group': 'Prod',
            },
            {
              'id': 'h-beta',
              'name': 'Node-Beta',
              'address': '10.0.0.2',
              'port': 22,
              'username': 'root',
              'auth': 'agent',
              'group': 'Prod',
            },
          ];
        }
        if (method == 'listGroups' ||
            method == 'listKnownHosts' ||
            method == 'syncListDevices' ||
            method == 'syncListRevisions') {
          return <dynamic>[];
        }
        return <String, dynamic>{};
      };

      final controller = WorkbenchController(bridge);
      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();
      await controller.refreshInventory();
      await tester.pumpAndSettle();

      // 1. Single tap on Node-Alpha MUST trigger openSshSession on the VERY NEXT microtask/frame (0ms, no 300ms wait!)
      await tester.tap(find.text('Node-Alpha'));
      await tester.pump();
      expect(
        bridge.calls.where((c) => c.$1 == 'openSshSession' && c.$2['hostId'] == 'h-alpha'),
        hasLength(1),
      );
      await tester.pumpAndSettle();
      final alphaViewportState = tester.state(find.byType(TerminalViewport));

      // 2. Connect Node-Beta, then click Node-Alpha in sidebar -> switches back to existing tab while preserving Viewport state!
      await tester.tap(find.text('Node-Beta'));
      await tester.pumpAndSettle();
      expect(controller.tabs, hasLength(2));
      expect(controller.activeTab!.panes.single.hostId, 'h-beta');

      final alphaInSidebar = find.descendant(
        of: find.byType(HostSidebar),
        matching: find.text('Node-Alpha'),
      );
      await tester.tap(alphaInSidebar);
      await tester.pumpAndSettle();
      expect(controller.tabs, hasLength(2));
      expect(controller.activeTab!.panes.single.hostId, 'h-alpha');
      expect(tester.state(find.byType(TerminalViewport)), same(alphaViewportState));

      final splitTab = controller.activeTab!;
      await controller.openHostTab(controller.hosts.last, splitInActiveTab: true);
      await tester.pumpAndSettle();
      expect(splitTab.focusedPane.hostId, 'h-beta');

      // Single tap switches focus to the already-running Alpha pane in 0ms without opening a duplicate.
      await tester.tap(alphaInSidebar);
      await tester.pump();
      expect(controller.activeTab, same(splitTab));
      expect(splitTab.focusedPane.hostId, 'h-alpha');
      expect(controller.tabs, hasLength(2));
      expect(
        bridge.calls.where((c) => c.$1 == 'openSshSession' && c.$2['hostId'] == 'h-alpha'),
        hasLength(1),
      );

      // Rapid second tap (double-click) on already-connected Node-Alpha opens a new terminal tab!
      await tester.tap(alphaInSidebar);
      await tester.pumpAndSettle();
      expect(controller.tabs, hasLength(3));
      expect(controller.activeTab, isNot(same(splitTab)));
      expect(controller.activeTab!.panes.single.hostId, 'h-alpha');
      expect(
        bridge.calls.where((c) => c.$1 == 'openSshSession' && c.$2['hostId'] == 'h-alpha'),
        hasLength(2),
      );

      final onlineBadge = find.descendant(
        of: find.byKey(const ValueKey('sidebar-host-h-alpha')),
        matching: find.byWidgetPredicate((widget) =>
            widget is Semantics &&
            widget.properties.label == controller.strings.t('terminal.status.running')),
      );
      expect(onlineBadge, findsOneWidget);
      final newAlphaSessionId = controller.activeTab!.panes.single.sessionId;
      bridge._events.add({
        'type': 'sessionState',
        'sessionId': newAlphaSessionId,
        'state': 'exited',
      });
      await tester.pumpAndSettle();
      // First Alpha pane in splitTab is still running, so badge remains visible.
      expect(onlineBadge, findsOneWidget);
      bridge._events.add({
        'type': 'sessionState',
        'sessionId': splitTab.focusedPane.sessionId,
        'state': 'exited',
      });
      await tester.pumpAndSettle();
      expect(onlineBadge, findsNothing);

      // Habitually double-clicking a disconnected host must NOT open two duplicate sessions.
      await tester.tap(alphaInSidebar);
      await tester.pump();
      await tester.tap(alphaInSidebar);
      await tester.pumpAndSettle();
      expect(
        bridge.calls.where((c) => c.$1 == 'openSshSession' && c.$2['hostId'] == 'h-alpha'),
        hasLength(3),
      );

      // 3. SFTP row selects in 0ms on first tap, and opens preview on rapid second tap!
      await controller.openSftpHostTab(controller.hosts.first);
      await tester.pumpAndSettle();

      final fileCell = find.text('hosts');
      await tester.tap(fileCell);
      await tester.pump();
      expect(find.text('已选 1 项'), findsOneWidget);

      await tester.tap(fileCell);
      await tester.pumpAndSettle();
      expect(find.text('127.0.0.1 localhost'), findsOneWidget);
    },
  );

  testWidgets('Compact SFTP selects immediately and preserves direction through empty and loading states',
      (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(430, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const rootList = {
      'path': '/',
      'parentPath': '/',
      'entries': [
        {'name': 'config-dir', 'path': '/config-dir', 'kind': 'directory', 'permissions': 'drwxr-xr-x'},
      ],
    };
    Completer<Map<String, dynamic>>? pendingRoot;
    final bridge = _FakeOrbitBridge()
      ..handler = (method, payload) async {
        switch (method) {
          case 'openSftp':
            return {'sftpSessionId': 'sftp-compact', 'home': '/'};
          case 'sftpList':
            if (payload['path'] == '/config-dir') {
              return {'path': '/config-dir', 'parentPath': '/', 'entries': []};
            }
            return pendingRoot == null ? rootList : await pendingRoot.future;
          case 'listHosts':
          case 'listGroups':
          case 'listKnownHosts':
            return [];
          default:
            return <String, dynamic>{};
        }
      };
    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    await controller.openSftpHostTab(const HostModel(
      id: 'sftp-narrow',
      name: 'Compact host',
      address: 'example.test',
      port: 22,
      username: 'root',
      auth: 'agent',
      keepalive: 30,
      group: '',
      notes: '',
      favorite: false,
      hasPassword: false,
      updatedAt: '',
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('收起服务器栏'));
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('m-sftp-/config-dir'));
    final name = find.descendant(of: row, matching: find.text('config-dir'));
    final checkbox = find.descendant(of: row, matching: find.byType(Checkbox));
    final entrance = find.byType(OrbitDirectionalEntrance);
    final entranceState = tester.state(entrance);
    await tester.tap(name);
    await tester.pump();
    expect(tester.widget<Checkbox>(checkbox).value, isTrue);
    expect(controller.activeSftpTab!.currentPath, '/');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.tap(name);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(tester.widget<Checkbox>(checkbox).value, isFalse);
    expect(controller.activeSftpTab!.currentPath, '/');

    await tester.tap(name);
    await tester.tap(name);
    await tester.pumpAndSettle();
    expect(controller.activeSftpTab!.currentPath, '/config-dir');
    expect(tester.state(entrance), same(entranceState));

    pendingRoot = Completer<Map<String, dynamic>>();
    await tester.tap(find.byTooltip(controller.strings.t('sftp.up')));
    await tester.pump();
    expect(find.byType(Orbit3dLoadingIndicator), findsOneWidget);
    expect(tester.state(entrance), same(entranceState));

    pendingRoot.complete(rootList);
    await tester.pump();
    final slide = tester.widget<Transform>(
      find.descendant(of: entrance, matching: find.byType(Transform)).first,
    );
    expect(slide.transform.getTranslation().y, lessThan(0));
    expect(tester.state(entrance), same(entranceState));
    await tester.pumpAndSettle();
    expect(controller.activeSftpTab!.currentPath, '/');

    await tester.tap(find.byTooltip(controller.strings.t('filesPage.colActions')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(controller.strings.t('sftp.openDirectory')));
    await tester.pumpAndSettle();
    expect(controller.activeSftpTab!.currentPath, '/config-dir');
  });

  test('SFTP motion counts directory segments below POSIX, drive, and UNC roots', () {
    expect(sftpDirectoryDirection('/etc/', '/'), -1);
    expect(sftpDirectoryDirection('/', '/etc'), 1);
    expect(sftpDirectoryDirection('/etc/../var', '/opt'), 1);
    expect(sftpDirectoryDirection(r'C:\work', 'C:\\', pathContext: p.windows), -1);
    expect(sftpDirectoryDirection(r'\\server\share\work', r'\\server\share', pathContext: p.windows), -1);
  });

  testWidgets('Staggered rows reuse their ticker across the animation cap', (tester) async {
    Widget row(int index, bool filtered, {bool reduced = false}) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: OrbitStaggeredItem(
        index: index,
        staggerKey: filtered,
        child: const SizedBox(key: ValueKey('staggered-child'), width: 24, height: 24),
      ),
    );

    await tester.pumpWidget(row(2, true));
    await tester.pumpAndSettle();
    final child = tester.element(find.byKey(const ValueKey('staggered-child')));

    await tester.pumpWidget(row(12, false));
    expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, 1.0);
    await tester.pumpWidget(row(2, true));
    expect(tester.takeException(), isNull);
    expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, lessThan(1.0));

    await tester.pumpWidget(row(2, true, reduced: true));
    expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, 1.0);
    expect(tester.element(find.byKey(const ValueKey('staggered-child'))), same(child));
  });

  testWidgets('Reduced motion finishes the SFTP drawer and keeps the terminal mounted', (tester) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

    final bridge = _FakeOrbitBridge()
      ..handler = (method, payload) async => switch (method) {
        'openSftp' => {'sftpSessionId': 'reduced-drawer', 'home': '/'},
        'sftpList' => {'path': '/', 'parentPath': '/', 'entries': []},
        'listHosts' || 'listGroups' || 'listKnownHosts' => [],
        _ => <String, dynamic>{},
      };
    final controller = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();
    await _openTerminal(controller, 'reduced-motion');
    await tester.pumpAndSettle();
    final viewport = find.byType(TerminalViewport);
    final viewportState = tester.state(viewport);
    final fullWidth = tester.getSize(viewport).width;

    await controller.toggleSftpDrawer();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 35));
    final midWidth = tester.getSize(viewport).width;
    expect(midWidth, lessThan(fullWidth));

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    await tester.pump();
    expect(tester.getSize(viewport).width, lessThan(midWidth));
    expect(tester.getSize(find.byType(SftpDrawer)).width, controller.sftpDrawerWidth);
    expect(tester.state(viewport), same(viewportState));

    await controller.toggleSftpDrawer();
    await tester.pump();
    expect(find.byType(SftpDrawer), findsNothing);
    expect(tester.getSize(viewport).width, fullWidth);
    expect(tester.state(viewport), same(viewportState));

    controller.setPage(OrbitPage.hosts);
    await tester.pump();
    expect(find.byType(HostsPage), findsOneWidget);
    expect(find.byType(SplitWorkspaceView), findsNothing);
  });

  testWidgets(
    'OrbitPressable delivers min-hold tactile scale without timer leaks and respects disableAnimations',
    (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: OrbitPressable(
                pressScale: 0.90,
                onTap: () => taps++,
                builder: (context, hovered, press) => const SizedBox(
                  width: 100,
                  height: 40,
                  child: Text('PressMe'),
                ),
              ),
            ),
          ),
        ),
      );

      // Instantaneous tap (<1ms) still exhibits visible min-hold compression at t=35ms, then rebounds cleanly
      await tester.tap(find.text('PressMe'));
      expect(taps, 1);
      await tester.pump(); // Latch Ticker start frame
      await tester.pump(const Duration(milliseconds: 35));
      final midTransform = tester.widget<Transform>(
        find.descendant(of: find.byType(OrbitPressable), matching: find.byType(Transform)),
      );
      expect(midTransform.transform.storage[0], lessThan(0.98));

      await tester.pumpAndSettle();
      final endTransform = tester.widget<Transform>(
        find.descendant(of: find.byType(OrbitPressable), matching: find.byType(Transform)),
      );
      expect(endTransform.transform.storage[0], closeTo(1.0, 0.001));

      // Verify accessibility disableAnimations mode settles immediately
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: Column(
                children: [
                  OrbitStaggeredItem(
                    index: 2,
                    child: OrbitPressable(
                      onTap: () => taps++,
                      builder: (_, _, _) => const Text('ReducedMotion'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('ReducedMotion'));
      await tester.pump();
      expect(taps, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SFTP drawer conflict dialog stays scoped inside the SFTP file list without blocking the terminal',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final bridge = _FakeOrbitBridge()
        ..handler = (method, payload) async => switch (method) {
          'openSftp' => {'sftpSessionId': 'drawer-sftp-1', 'home': '/srv'},
          'sftpList' => {
            'path': '/srv',
            'parentPath': '/',
            'entries': [
              {
                'name': 'app.tar.gz',
                'path': '/srv/app.tar.gz',
                'kind': 'file',
                'size': 2048,
                'mode': 420,
                'permissions': '-rw-r--r--',
                'mtime': 1700000000,
                'uid': 0,
                'gid': 0,
              },
            ],
          },
          'listHosts' || 'listGroups' || 'listKnownHosts' => [],
          _ => <String, dynamic>{},
        };
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();
      await _openTerminal(controller, 'drawer-conflict');
      await tester.pumpAndSettle();
      await controller.toggleSftpDrawer();
      await tester.pumpAndSettle();

      // Emit an upload transfer + conflict for the active drawer session, plus one for another session.
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'tx-drawer-1',
        'sessionId': 'drawer-sftp-1',
        'direction': 'upload',
        'name': 'app.tar.gz',
        'localPath': 'C:\\tmp\\app.tar.gz',
        'remotePath': '/srv/app.tar.gz',
        'totalBytes': 4096,
        'transferredBytes': 0,
        'speedBps': 0,
        'status': 'running',
      });
      bridge._events.add({
        'type': 'sftpConflict',
        'promptId': 'p-drawer-1',
        'transferId': 'tx-drawer-1',
        'batchId': 'batch-drawer',
        'direction': 'upload',
        'name': 'app.tar.gz',
        'targetPath': '/srv/app.tar.gz',
        'sourceSize': 4096,
        'sourceMtime': 1700001000,
        'targetSize': 2048,
        'targetMtime': 1700000000,
        'canResume': true,
      });
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'tx-other-1',
        'sessionId': 'other-sftp-99',
        'direction': 'upload',
        'name': 'secret.env',
        'localPath': 'C:\\tmp\\secret.env',
        'remotePath': '/etc/secret.env',
        'totalBytes': 128,
        'transferredBytes': 0,
        'speedBps': 0,
        'status': 'running',
      });
      bridge._events.add({
        'type': 'sftpConflict',
        'promptId': 'p-other-1',
        'transferId': 'tx-other-1',
        'batchId': 'batch-drawer',
        'direction': 'upload',
        'name': 'secret.env',
        'targetPath': '/etc/secret.env',
        'sourceSize': 128,
        'targetSize': 64,
        'canResume': false,
      });
      await tester.pumpAndSettle();

      // Conflict dialog is rendered ONLY inside the SftpDrawer's SftpConflictOverlay.
      final overlayFinder = find.descendant(
        of: find.byType(SftpDrawer),
        matching: find.byType(SftpConflictOverlay),
      );
      final dialogFinder = find.byType(SftpConflictDialog);
      final scrimFinder = find.byKey(const ValueKey('sftp-conflict-scrim'));
      expect(overlayFinder, findsOneWidget);
      expect(dialogFinder, findsOneWidget);
      expect(
        find.descendant(of: overlayFinder, matching: dialogFinder),
        findsOneWidget,
      );
      expect(find.text('/srv/app.tar.gz'), findsOneWidget);
      expect(find.text('/etc/secret.env'), findsNothing);
      expect(find.textContaining('待处理'), findsNothing); // Only 1 conflict belongs to drawer-sftp-1

      final overlayRect = tester.getRect(overlayFinder);
      final scrimRect = tester.getRect(scrimFinder);
      final dialogRect = tester.getRect(dialogFinder);
      final terminalRect = tester.getRect(find.byType(TerminalViewport));
      final headerRect = tester.getRect(find.textContaining('SFTP ·'));

      expect(scrimRect, overlayRect);
      expect(dialogRect.left, greaterThanOrEqualTo(overlayRect.left));
      expect(dialogRect.right, lessThanOrEqualTo(overlayRect.right));
      expect(dialogRect.top, greaterThanOrEqualTo(overlayRect.top));
      expect(dialogRect.bottom, lessThanOrEqualTo(overlayRect.bottom));
      expect(scrimRect.overlaps(terminalRect), isFalse);
      expect(scrimRect.overlaps(headerRect), isFalse);
      expect(tester.takeException(), isNull);

      // Terminal pane remains directly interactive (not obscured by any global scrim).
      await tester.tap(find.byType(TerminalViewport));
      await tester.pump();
      expect(tester.takeException(), isNull);

      // Narrowing the SFTP drawer to minimum width (320px) stays inside bounds with zero overflow.
      controller.setSftpDrawerWidth(320);
      await tester.pumpAndSettle();
      final narrowOverlayRect = tester.getRect(overlayFinder);
      final narrowDialogRect = tester.getRect(dialogFinder);
      expect(narrowDialogRect.left, greaterThanOrEqualTo(narrowOverlayRect.left));
      expect(narrowDialogRect.right, lessThanOrEqualTo(narrowOverlayRect.right));
      expect(tester.takeException(), isNull);

      // Closing SFTP drawer does not show a global conflict popup; reopening via pane preserves session.
      await controller.toggleSftpDrawer();
      await tester.pumpAndSettle();
      expect(find.byType(SftpConflictDialog), findsNothing);
      expect(
        find.byTooltip('${controller.strings.t('terminal.sftp')}（有文件冲突待确认）'),
        findsOneWidget,
      );

      bridge.calls.clear();
      await controller.toggleSftpDrawer(pane: controller.focusedPane);
      await tester.pumpAndSettle();
      expect(bridge.calls.where((c) => c.$1 == 'closeSftp'), isEmpty);
      expect(find.byType(SftpConflictDialog), findsOneWidget);

      // Resolving the conflict with applyAll only resolves drawer-sftp-1, leaving other-sftp-99 intact.
      await tester.tap(find.text('对本次批量传输的后续冲突全部应用'));
      await tester.pump();
      await tester.tap(find.text('覆盖'));
      await tester.pumpAndSettle();

      final resolves = bridge.calls.where((c) => c.$1 == 'sftpResolveConflict').toList();
      expect(resolves, hasLength(1));
      expect(resolves.single.$2['promptId'], 'p-drawer-1');
      expect(resolves.single.$2['decision'], 'overwrite');
      expect(resolves.single.$2['applyAll'], isTrue);
      expect(find.byType(SftpConflictDialog), findsNothing);
      expect(controller.conflictsForSession('drawer-sftp-1'), isEmpty);
      expect(controller.conflictsForSession('other-sftp-99'), hasLength(1));
    },
  );

  testWidgets(
    'SFTP page conflict dialog stays scoped to the active tab file list and badges background tabs',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var sftpSeq = 0;
      final bridge = _FakeOrbitBridge()
        ..handler = (method, payload) async {
          if (method == 'openSshSession') {
            return {'sessionId': payload['sessionId']};
          }
          if (method == 'openSftp') {
            sftpSeq++;
            return {'sftpSessionId': 'page-sftp-$sftpSeq', 'home': '/data'};
          }
          if (method == 'sftpList') {
            return {
              'path': '/data',
              'parentPath': '/',
              'entries': [
                {
                  'name': 'release.zip',
                  'path': '/data/release.zip',
                  'kind': 'file',
                  'size': 512,
                  'mode': 420,
                  'permissions': '-rw-r--r--',
                  'mtime': 1700000000,
                  'uid': 0,
                  'gid': 0,
                },
              ],
            };
          }
          if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
            return <dynamic>[];
          }
          return <String, dynamic>{};
        };
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      await controller.openQuickSftpTab(
        name: 'Node-A',
        username: 'root',
        address: '10.0.0.1',
        password: 'pw',
      );
      await controller.openQuickSftpTab(
        name: 'Node-B',
        username: 'root',
        address: '10.0.0.2',
        password: 'pw',
      );
      await tester.pumpAndSettle();

      final tabA = controller.sftpTabs[0];
      final tabB = controller.sftpTabs[1];
      expect(tabA.sftpSessionId, 'page-sftp-1');
      expect(tabB.sftpSessionId, 'page-sftp-2');
      expect(controller.activeSftpTab?.tabId, tabB.tabId);

      // Emit a conflict on background tabA while tabB is active.
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'tx-tab-a',
        'sessionId': 'page-sftp-1',
        'direction': 'upload',
        'name': 'release.zip',
        'localPath': 'C:\\tmp\\release.zip',
        'remotePath': '/data/release.zip',
        'totalBytes': 1024,
        'transferredBytes': 0,
        'speedBps': 0,
        'status': 'running',
      });
      bridge._events.add({
        'type': 'sftpConflict',
        'promptId': 'p-tab-a',
        'transferId': 'tx-tab-a',
        'direction': 'upload',
        'name': 'release.zip',
        'targetPath': '/data/release.zip',
        'sourceSize': 1024,
        'targetSize': 512,
        'canResume': false,
      });
      await tester.pumpAndSettle();

      // Background tabA conflict does NOT cover tabB, and tabA shows a warning badge.
      expect(find.byType(SftpConflictDialog), findsNothing);
      expect(find.byTooltip('有文件冲突待确认'), findsOneWidget);

      // Switching to tabA displays the conflict dialog strictly inside SftpPage's file list overlay.
      controller.activateSftpTab(tabA.tabId);
      await tester.pumpAndSettle();

      final pageOverlay = find.descendant(
        of: find.byType(SftpPage),
        matching: find.byType(SftpConflictOverlay),
      );
      final dialogFinder = find.byType(SftpConflictDialog);
      expect(pageOverlay, findsOneWidget);
      expect(dialogFinder, findsOneWidget);
      final overlayRect = tester.getRect(pageOverlay);
      final dialogRect = tester.getRect(dialogFinder);
      final tabBarItemRect = tester.getRect(find.text('Node-A'));
      expect(dialogRect.left, greaterThanOrEqualTo(overlayRect.left));
      expect(dialogRect.right, lessThanOrEqualTo(overlayRect.right));
      expect(dialogRect.top, greaterThanOrEqualTo(overlayRect.top));
      expect(dialogRect.bottom, lessThanOrEqualTo(overlayRect.bottom));
      expect(overlayRect.overlaps(tabBarItemRect), isFalse);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('跳过'));
      await tester.pumpAndSettle();
      expect(find.byType(SftpConflictDialog), findsNothing);
      expect(
        bridge.calls.any(
          (c) =>
              c.$1 == 'sftpResolveConflict' &&
              c.$2['promptId'] == 'p-tab-a' &&
              c.$2['decision'] == 'skip',
        ),
        isTrue,
      );
    },
  );

  testWidgets('Redesigned SFTP dialogs and Obsidian Gold context menus validate and submit cleanly', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    late BuildContext rootCtx;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              rootCtx = ctx;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    );

    // 1. promptSftpTextDialog blocks path separators and submits trimmed filename.
    final textFuture = promptSftpTextDialog(
      rootCtx,
      title: '新建文件',
      hint: '例如 config.yaml',
      confirmLabel: '确认',
      subtitle: '/srv/app',
      fieldLabel: '文件名称',
    );
    await tester.pumpAndSettle();
    expect(find.text('/srv/app'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'bad/name');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不能包含'), findsOneWidget);
    await tester.tap(find.byTooltip('清空'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'deploy.sh');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(await textFuture, 'deploy.sh');

    // 2. promptSftpSymlinkDialog previews target and returns link pair.
    final symlinkFuture = promptSftpSymlinkDialog(
      rootCtx,
      initialTarget: '/srv/releases/v2',
      currentDir: '/srv',
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'current');
    await tester.pumpAndSettle();
    expect(find.textContaining('current  →  /srv/releases/v2'), findsOneWidget);
    await tester.tap(find.text('创建链接'));
    await tester.pumpAndSettle();
    final link = await symlinkFuture;
    expect(link?.linkName, 'current');
    expect(link?.targetPath, '/srv/releases/v2');

    // 3. ChmodDialog presets sync matrix + octal input and return selected mode.
    const entry = SftpEntryModel(
      name: 'run.sh',
      path: '/srv/run.sh',
      kind: 'file',
      size: 128,
      mode: 0x1A4, // 0644
      permissions: '-rw-r--r--',
      mtime: 1700000000,
      uid: 0,
      gid: 0,
    );
    final chmodFuture = showDialog<int>(
      context: rootCtx,
      builder: (_) => const ChmodDialog(entry: entry),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('0755 可执行/目录'));
    await tester.pumpAndSettle();
    expect(find.text('rwxr-xr-x · 0755'), findsOneWidget);
    await tester.tap(find.text('应用权限'));
    await tester.pumpAndSettle();
    expect(await chmodFuture, 0x1ED);

    // 4. showOrbitContextMenu renders icons, shortcuts, and returns chosen action.
    final menuFuture = showOrbitContextMenu<String>(
      context: rootCtx,
      position: const Offset(200, 200),
      items: const [
        OrbitPopupMenuHeader('操作'),
        OrbitPopupMenuItem(value: 'rename', label: '重命名', shortcut: 'F2'),
        OrbitPopupMenuDivider(),
        OrbitPopupMenuItem(value: 'delete', label: '删除', shortcut: 'Del', danger: true),
      ],
    );
    await tester.pumpAndSettle();
    expect(find.text('F2'), findsOneWidget);
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(await menuFuture, 'rename');
    expect(tester.takeException(), isNull);
  });

  testWidgets('WorkbenchController reuses last terminal size and terminal reset menu restores focus', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);

    final firstTab = await _openTerminal(ctrl, 'alpha');
    await ctrl.resizePane(firstTab.focusedPane, 94, 26);

    final secondTab = await _openTerminal(ctrl, 'bravo');
    expect(secondTab.focusedPane.cols, 94);
    expect(secondTab.focusedPane.rows, 26);
    final lastOpen = bridge.calls.where((c) => c.$1 == 'openSshSession').last.$2;
    expect(lastOpen['cols'], 94);
    expect(lastOpen['rows'], 26);

    final drag = WorkspaceDrag(ctrl);
    addTearDown(drag.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: TerminalPaneWidget(
            controller: ctrl,
            drag: drag,
            tab: secondTab,
            pane: secondTab.focusedPane,
            focused: true,
            canClosePane: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Open terminal context menu via right-click and choose "Reset terminal".
    final center = tester.getCenter(find.byType(TerminalViewport));
    await tester.tapAt(center, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text(ctrl.strings.t('terminal.reset')), findsOneWidget);
    double topOf(String key) => tester.getTopLeft(find.text(ctrl.strings.t(key))).dy;
    expect(topOf('terminal.copy'), lessThan(topOf('terminal.paste')));
    expect(topOf('terminal.paste'), lessThan(topOf('terminal.selectAll')));
    expect(topOf('terminal.selectAll'), lessThan(topOf('terminal.sftp')));
    expect(topOf('terminal.sftp'), lessThan(topOf('terminal.clear')));
    expect(topOf('terminal.clear'), lessThan(topOf('terminal.reset')));
    expect(topOf('terminal.reset'), lessThan(topOf('terminal.reconnect')));
    final menu = find.byWidgetPredicate(
      (widget) => widget is ConstrainedBox && widget.constraints.maxWidth == 168,
    );
    expect(menu, findsOneWidget);
    expect(tester.getSize(menu).width, 168);
    await tester.tap(find.text(ctrl.strings.t('terminal.reset')));
    await tester.pumpAndSettle();

    expect(
      bridge.calls.any(
        (c) => c.$1 == 'resetTerminal' && c.$2['sessionId'] == secondTab.focusedPane.sessionId,
      ),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('SSH connecting and authenticating render native 3D overlay and mini 3D indicators', (
    tester,
  ) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _FakeOrbitBridge();
    final openCompleter = Completer<Map<String, dynamic>>();
    bridge.handler = (method, payload) {
      if (method == 'openSshSession') {
        return openCompleter.future;
      }
      if (method == 'listHosts' || method == 'listGroups' || method == 'listKnownHosts') {
        return Future<dynamic>.value(const <dynamic>[]);
      }
      return Future<dynamic>.value(const <String, dynamic>{});
    };

    final ctrl = WorkbenchController(bridge);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    final drag = WorkspaceDrag(ctrl);
    addTearDown(drag.dispose);

    final connectFuture = ctrl.openQuickConnect(
      username: 'deploy',
      address: 'prod.orbit.test',
      port: 2222,
    );
    final tab = ctrl.tabs.single;
    final pane = tab.focusedPane;
    expect(pane.state, 'connecting');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: AnimatedBuilder(
            animation: ctrl,
            builder: (context, _) => Column(
              children: [
                SizedBox(
                  height: 36,
                  child: WorkspaceTabStrip(controller: ctrl, drag: drag),
                ),
                Expanded(
                  child: TerminalPaneWidget(
                    controller: ctrl,
                    drag: drag,
                    tab: tab,
                    pane: pane,
                    focused: true,
                    canClosePane: false,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));

    expect(find.byType(SshConnecting3dOverlay), findsOneWidget);
    expect(find.byType(OrbitMini3dIndicator), findsNWidgets(2));
    expect(find.text('握手'), findsOneWidget);
    expect(find.text('认证'), findsOneWidget);
    expect(find.text('终端'), findsOneWidget);
    expect(find.textContaining('prod.orbit.test:2222'), findsWidgets);

    // Exercise mouse hover 3D camera parallax across multiple animation frames.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    final overlayRect = tester.getRect(find.byType(SshConnecting3dOverlay));
    await mouse.moveTo(overlayRect.topLeft + const Offset(40, 40));
    await tester.pump(const Duration(milliseconds: 60));
    await mouse.moveTo(overlayRect.bottomRight - const Offset(40, 40));
    await tester.pump(const Duration(milliseconds: 60));

    // Transition into authenticating stage and verify 3D indicators follow state.
    bridge._events.add({
      'type': 'sessionState',
      'sessionId': pane.sessionId,
      'state': 'authenticating',
      'message': '正在校验公钥凭据...',
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('正在校验公钥凭据...'), findsOneWidget);
    final miniIndicators = tester
        .widgetList<OrbitMini3dIndicator>(find.byType(OrbitMini3dIndicator))
        .toList();
    expect(miniIndicators.length, 2);
    expect(miniIndicators.every((w) => w.authenticating), isTrue);

    // Complete SSH handshake -> 3D overlay and mini indicators unmount cleanly.
    openCompleter.complete(const <String, dynamic>{});
    await connectFuture;
    await tester.pumpAndSettle();

    expect(pane.state, 'running');
    expect(find.byType(SshConnecting3dOverlay), findsNothing);
    expect(find.byType(OrbitMini3dIndicator), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SshConnecting3dOverlay respects reduced motion and compact split bounds', (
    tester,
  ) async {
    Widget buildStage(String state) => MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 280,
                  height: 170,
                  child: Column(
                    children: [
                      OrbitMini3dIndicator(
                        size: 13,
                        authenticating: state == 'authenticating',
                      ),
                      Expanded(
                        child: SshConnecting3dOverlay(
                          title: 'prod-db-01',
                          endpoint: 'root@10.0.0.12:22',
                          state: state,
                          statusMessage: '',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(buildStage('connecting'));
    await tester.pumpAndSettle();
    expect(find.text('prod-db-01'), findsOneWidget);
    expect(find.text('正在建立安全加密通道...'), findsOneWidget);

    await tester.pumpWidget(buildStage('authenticating'));
    await tester.pumpAndSettle();
    expect(find.text('正在校验 SSH 身份凭据...'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Command handbook supports search, category filters, copy, and terminal insert', (
    tester,
  ) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1280, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
    await tester.pumpAndSettle();

    final tab = await _openTerminal(ctrl, 'ops');
    final sessionId = tab.panes.single.sessionId;
    await tester.pumpAndSettle();

    // Open Command Handbook page
    await tester.tap(find.byTooltip(ctrl.strings.t('nav.handbook')));
    await tester.pumpAndSettle();
    expect(find.text('ssh-copy-id'), findsOneWidget);
    expect(find.text('ssh-keygen'), findsOneWidget);

    // Filter by category chip ("连接与端口")
    await tester.tap(find.text('连接与端口').first);
    await tester.pumpAndSettle();
    expect(find.text('nc'), findsOneWidget);
    expect(find.text('ss'), findsOneWidget);
    expect(find.text('netstat'), findsOneWidget);
    expect(find.text('netplan'), findsNothing);
    expect(find.text('ps'), findsNothing);

    final searchField = find.descendant(
      of: find.byType(CommandHandbookPage),
      matching: find.byType(TextField),
    );

    // Global search: parameter results jump straight to the highlighted option
    await tester.tap(find.text(ctrl.strings.t('handbook.allCategories')));
    await tester.pumpAndSettle();
    await tester.enterText(searchField, '-KILL');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('handbook-search-results')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('search-option-pkill-6')));
    await tester.pumpAndSettle();
    expect(ctrl.selectedManual?.command, 'pkill');
    expect(find.text('-TERM / -KILL'), findsOneWidget);
    await tester.tap(find.text(ctrl.strings.t('handbook.back')));
    await tester.pumpAndSettle();

    // Search inside example snippet content ("443") lists matching examples
    await tester.enterText(searchField, '443');
    await tester.pumpAndSettle();
    final results = find.byKey(const ValueKey('handbook-search-results'));
    expect(results, findsOneWidget);
    final resultsScroll = find.descendant(
      of: results,
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('search-example-ss-1')),
      120,
      scrollable: resultsScroll,
    );
    await tester.ensureVisible(find.byKey(const ValueKey('search-example-ss-1')));
    await tester.pumpAndSettle();
    expect(find.text('查看本机 HTTPS 服务已建立的连接'), findsOneWidget);
    expect(find.text('netstat'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('search-example-ss-1')));
    await tester.pumpAndSettle();
    expect(ctrl.selectedManual?.command, 'ss');
    await tester.tap(find.text(ctrl.strings.t('handbook.back')));
    await tester.pumpAndSettle();

    // Empty search result shows reset filter action
    await tester.enterText(searchField, 'nonexistent-cmd-xyz');
    await tester.pumpAndSettle();
    expect(find.text(ctrl.strings.t('handbook.noMatch')), findsOneWidget);
    await tester.tap(find.text(ctrl.strings.t('handbook.resetFilter')));
    await tester.pumpAndSettle();
    expect(find.text('ssh-copy-id'), findsOneWidget);

    // Scroll catalog list to `ss`, open detail view, copy syntax, and insert example
    final catalogScroll = find.descendant(
      of: find.byKey(const PageStorageKey('command-handbook-list')),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(find.text('ss'), 120, scrollable: catalogScroll);
    await tester.ensureVisible(find.text('ss'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ss'));
    await tester.pumpAndSettle();
    expect(ctrl.selectedManual?.command, 'ss');

    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    final copyBtn = find
        .descendant(
          of: find.byType(CommandHandbookPage),
          matching: find.text(ctrl.strings.t('handbook.copy')),
        )
        .first;
    await tester.tap(copyBtn);
    await tester.pumpAndSettle();
    expect(copiedText, ctrl.selectedManual!.syntax);
    expect(find.text(ctrl.strings.t('handbook.copied')), findsOneWidget);

    final insertBtn = find.text(ctrl.strings.t('handbook.sendToTerminal')).first;
    final detailScroll = find
        .descendant(
          of: find.byType(CommandHandbookPage),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(insertBtn, 120, scrollable: detailScroll);
    await tester.pumpAndSettle();
    await tester.tap(insertBtn);
    await tester.pumpAndSettle();

    expect(ctrl.page, OrbitPage.workspace);
    expect(
      bridge.calls.any(
        (c) =>
            c.$1 == 'sendTerminalInput' &&
            c.$2['sessionId'] == sessionId &&
            c.$2['data'] == 'ss -lnt',
      ),
      isTrue,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Single-instance activate channel restores hidden desktop window from tray', (
    tester,
  ) async {
    _mockSupportDirectory();
    const windowChannel = MethodChannel('window_manager');
    const singleInstanceChannel = MethodChannel('com.graphite.orbit/single_instance');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final windowCalls = <(String, Object?)>[];
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      windowCalls.add((call.method, call.arguments));
      if (call.method == 'isMinimized') return true;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(windowChannel, null));

    final bridge = _FakeOrbitBridge();
    final ctrl = WorkbenchController(bridge);
    await tester.pumpWidget(GraphiteOrbitApp(controller: ctrl));
    await tester.pumpAndSettle();

    // Simulate a secondary launch asking the primary desktop instance to wake.
    ctrl.setWindowVisible(false);
    windowCalls.clear();
    final codec = const StandardMethodCodec();
    final encoded = codec.encodeMethodCall(const MethodCall('activate'));
    await messenger.handlePlatformMessage(
      singleInstanceChannel.name,
      encoded,
      (_) {},
    );
    await tester.pumpAndSettle();

    expect(
      windowCalls.map((c) => c.$1).toList(),
      containsAllInOrder(['setSkipTaskbar', 'isMinimized', 'restore', 'show', 'focus']),
    );
    final skipArgs = windowCalls.firstWhere((c) => c.$1 == 'setSkipTaskbar').$2 as Map?;
    expect(skipArgs?['isSkipTaskbar'], isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'HostSidebar smoothly slides recently used hosts to the top without remounting or opacity flicker',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

      final hostRows = <Map<String, dynamic>>[
        for (var i = 0; i < 12; i++)
          {
            'id': 'h-$i',
            'name': 'Server-${i.toString().padLeft(2, '0')}',
            'address': '10.0.0.${i + 1}',
            'port': 22,
            'username': 'root',
            'auth': 'agent',
            'group': 'Prod',
            'lastUsedAt': '2026-01-01T00:00:${(30 - i).toString().padLeft(2, '0')}Z',
          },
      ];
      var touchTick = 40;

      final bridge = _FakeOrbitBridge();
      bridge.handler = (method, payload) async {
        if (method == 'openSshSession') {
          final hostId = payload['hostId'] as String?;
          if (hostId != null) {
            final idx = hostRows.indexWhere((h) => h['id'] == hostId);
            if (idx >= 0) {
              final moved = hostRows.removeAt(idx);
              moved['lastUsedAt'] = '2026-01-01T00:01:${(touchTick++).toString().padLeft(2, '0')}Z';
              hostRows.insert(0, moved);
            }
          }
          return {'id': payload['sessionId']};
        }
        if (method == 'listHosts') {
          return hostRows.map((h) => Map<String, dynamic>.from(h)).toList();
        }
        if (method == 'listGroups' ||
            method == 'listKnownHosts' ||
            method == 'syncListDevices' ||
            method == 'syncListRevisions') {
          return <dynamic>[];
        }
        return <String, dynamic>{};
      };

      final controller = WorkbenchController(bridge);
      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();
      await controller.refreshInventory();
      await tester.pumpAndSettle();

      Finder rowFor(String id) => find.byKey(ValueKey('sidebar-host-$id'));
      double opacityFor(String id) => tester
          .widget<Opacity>(
            find.descendant(of: rowFor(id), matching: find.byType(Opacity)).first,
          )
          .opacity;

      final elem0 = tester.element(rowFor('h-0'));
      final elem1 = tester.element(rowFor('h-1'));
      final elem3 = tester.element(rowFor('h-3'));
      final elem11 = tester.element(rowFor('h-11'));
      final y0 = tester.getTopLeft(rowFor('h-0')).dy;
      final y1 = tester.getTopLeft(rowFor('h-1')).dy;
      final y3 = tester.getTopLeft(rowFor('h-3')).dy;
      final y11 = tester.getTopLeft(rowFor('h-11')).dy;
      expect(y3, greaterThan(y1));
      expect(y1, greaterThan(y0));

      // 1. Connect h-3 -> promotes from index 3 to index 0 with smooth upward glide and ZERO flicker.
      await tester.tap(rowFor('h-3'));
      await tester.pump();
      // Frame 0 right after reorder: same Elements, full opacity, starts at previous visual Y (no 1-frame jump).
      expect(tester.element(rowFor('h-0')), same(elem0));
      expect(tester.element(rowFor('h-1')), same(elem1));
      expect(tester.element(rowFor('h-3')), same(elem3));
      expect(opacityFor('h-3'), 1.0);
      expect(opacityFor('h-0'), 1.0);
      expect(opacityFor('h-1'), 1.0);
      expect(tester.getTopLeft(rowFor('h-3')).dy, closeTo(y3, 0.5));
      expect(tester.getTopLeft(rowFor('h-0')).dy, closeTo(y0, 0.5));

      // Mid-flight: h-3 smoothly glides up toward y0 while h-0 smoothly glides down toward y1.
      await tester.pump(const Duration(milliseconds: 140));
      final midY3 = tester.getTopLeft(rowFor('h-3')).dy;
      final midY0 = tester.getTopLeft(rowFor('h-0')).dy;
      expect(midY3, allOf(lessThan(y3 - 10), greaterThan(y0 + 10)));
      expect(midY0, allOf(greaterThan(y0 + 4), lessThan(y1 - 4)));
      expect(opacityFor('h-3'), 1.0);
      expect(opacityFor('h-0'), 1.0);

      // Settled: h-3 lands at top (y0), h-0 shifts to row 1 (y1).
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(rowFor('h-3')).dy, closeTo(y0, 0.5));
      expect(tester.getTopLeft(rowFor('h-0')).dy, closeTo(y1, 0.5));

      // 2. Promote h-11 (index 11, beyond stagger cap 10) to index 0 -> NO cap-crossing opacity flash!
      await controller.openHostTab(controller.hosts.firstWhere((h) => h.id == 'h-11'));
      await tester.pump();
      expect(tester.element(rowFor('h-11')), same(elem11));
      expect(opacityFor('h-11'), 1.0);
      expect(tester.getTopLeft(rowFor('h-11')).dy, closeTo(y11, 0.5));

      await tester.pump(const Duration(milliseconds: 160));
      expect(tester.getTopLeft(rowFor('h-11')).dy, allOf(lessThan(y11 - 20), greaterThan(y0 + 20)));
      expect(opacityFor('h-11'), 1.0);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(rowFor('h-11')).dy, closeTo(y0, 0.5));

      // 3. Mid-flight interruption: retarget seamlessly from live visual position without snapping.
      await controller.openHostTab(controller.hosts.firstWhere((h) => h.id == 'h-2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      final interruptedY2 = tester.getTopLeft(rowFor('h-2')).dy;
      expect(interruptedY2, greaterThan(y0 + 5));

      await controller.openHostTab(controller.hosts.firstWhere((h) => h.id == 'h-1'));
      await tester.pump();
      expect(tester.getTopLeft(rowFor('h-2')).dy, closeTo(interruptedY2, 0.5));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(rowFor('h-1')).dy, closeTo(y0, 0.5));
      expect(tester.getTopLeft(rowFor('h-2')).dy, closeTo(y1, 0.5));

      // 4. Reduced motion settles immediately on frame 0 while preserving Elements and full opacity.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pump();
      final elem4 = tester.element(rowFor('h-4'));
      await controller.openHostTab(controller.hosts.firstWhere((h) => h.id == 'h-4'));
      await tester.pump();
      expect(tester.element(rowFor('h-4')), same(elem4));
      expect(opacityFor('h-4'), 1.0);
      expect(tester.getTopLeft(rowFor('h-4')).dy, closeTo(y0, 0.5));

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'WorkspaceWelcomeView and HostsPage smoothly glide reordered hosts without flicker',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var currentOrder = <int>[0, 1, 2, 3];
      final bridge = _FakeOrbitBridge()
        ..handler = (method, payload) async {
          if (method == 'listHosts') {
            return [
              for (var pos = 0; pos < currentOrder.length; pos++)
                {
                  'id': 'w-${currentOrder[pos]}',
                  'name': 'Node-${currentOrder[pos]}',
                  'address': '10.1.0.${currentOrder[pos]}',
                  'port': 22,
                  'username': 'ops',
                  'auth': 'agent',
                  'lastUsedAt': '2026-01-01T00:00:0${9 - pos}Z',
                },
            ];
          }
          return <dynamic>[];
        };
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);
      await controller.refreshInventory();

      // WelcomeView recent list smooth slide.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: controller,
              builder: (context, _) => WorkspaceWelcomeView(
                controller: controller,
                onNewHost: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final welcomeTop0 = tester.getTopLeft(find.byKey(const ValueKey('welcome-host-w-0'))).dy;
      final welcomeTop2 = tester.getTopLeft(find.byKey(const ValueKey('welcome-host-w-2'))).dy;
      final welcomeElem2 = tester.element(find.byKey(const ValueKey('welcome-host-w-2')));
      expect(welcomeTop2, greaterThan(welcomeTop0));

      currentOrder = [2, 0, 1, 3];
      await controller.refreshInventory();
      await tester.pump();
      expect(tester.element(find.byKey(const ValueKey('welcome-host-w-2'))), same(welcomeElem2));
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('welcome-host-w-2'))).dy,
        closeTo(welcomeTop2, 0.5),
      );

      await tester.pump(const Duration(milliseconds: 130));
      final welcomeMid2 = tester.getTopLeft(find.byKey(const ValueKey('welcome-host-w-2'))).dy;
      expect(welcomeMid2, allOf(lessThan(welcomeTop2 - 8), greaterThan(welcomeTop0 + 8)));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('welcome-host-w-2'))).dy,
        closeTo(welcomeTop0, 0.5),
      );

      // HostsPage 2D grid smooth slide.
      currentOrder = [0, 1, 2, 3];
      await controller.refreshInventory();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: controller,
              builder: (context, _) => HostsPage(
                controller: controller,
                onNewHost: () {},
                onEditHost: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final gridPos0 = tester.getTopLeft(find.byKey(const ValueKey('host-grid-w-0')));
      final gridPos3 = tester.getTopLeft(find.byKey(const ValueKey('host-grid-w-3')));
      final gridElem3 = tester.element(find.byKey(const ValueKey('host-grid-w-3')));
      expect((gridPos3 - gridPos0).distance, greaterThan(100));

      currentOrder = [3, 0, 1, 2];
      await controller.refreshInventory();
      await tester.pump();
      expect(tester.element(find.byKey(const ValueKey('host-grid-w-3'))), same(gridElem3));
      expect(
        (tester.getTopLeft(find.byKey(const ValueKey('host-grid-w-3'))) - gridPos3).distance,
        lessThan(0.5),
      );

      await tester.pump(const Duration(milliseconds: 150));
      final gridMid3 = tester.getTopLeft(find.byKey(const ValueKey('host-grid-w-3')));
      expect((gridMid3 - gridPos3).distance, greaterThan(20));
      expect((gridMid3 - gridPos0).distance, greaterThan(20));

      await tester.pumpAndSettle();
      expect(
        (tester.getTopLeft(find.byKey(const ValueKey('host-grid-w-3'))) - gridPos0).distance,
        lessThan(0.5),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Clicking a transfer queue file name copies it in both SftpDrawer and SftpPage',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final copiedTexts = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            final text = (call.arguments as Map)['text'] as String?;
            if (text != null) copiedTexts.add(text);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final bridge = _FakeOrbitBridge();
      bridge.handler = (method, payload) async => switch (method) {
        'openSftp' => {'sftpSessionId': 'drawer-sftp-copy', 'cwd': '/srv'},
        'sftpListDir' => {'cwd': '/srv', 'entries': <dynamic>[]},
        'sftpStatFs' => {'supported': false},
        'listHosts' || 'listGroups' || 'listKnownHosts' => [],
        _ => <String, dynamic>{},
      };
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      // Enable SelectionArea copyOnSelect to ensure click-to-copy works cleanly under it.
      await controller.updatePreferences(
        controller.preferences.copyWith(
          panelTypography: controller.preferences.panelTypography.copyWith(copyOnSelect: true),
        ),
      );
      await tester.pumpAndSettle();

      await _openTerminal(controller, 'copy-tx-term');
      await tester.pumpAndSettle();
      await controller.toggleSftpDrawer();
      await tester.pumpAndSettle();

      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'tx-copy-1',
        'sessionId': 'drawer-sftp-copy',
        'direction': 'upload',
        'name': 'release-bundle-2026-12-01.tar.gz',
        'localPath': 'C:\\tmp\\release-bundle-2026-12-01.tar.gz',
        'remotePath': '/srv/release-bundle-2026-12-01.tar.gz',
        'totalBytes': 4096,
        'transferredBytes': 2048,
        'speedBps': 1024,
        'status': 'running',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      final drawerName1 = find.byKey(const ValueKey('drawer-tx-name-tx-copy-1'));
      expect(drawerName1, findsOneWidget);
      final tooltipBefore = tester.widget<Tooltip>(
        find.descendant(of: drawerName1, matching: find.byType(Tooltip)),
      );
      expect(tooltipBefore.message, contains('release-bundle-2026-12-01.tar.gz'));
      expect(tooltipBefore.message, contains('点击复制文件名'));

      await tester.tap(find.descendant(of: drawerName1, matching: find.byType(Text)));
      await tester.pump();
      expect(copiedTexts, ['release-bundle-2026-12-01.tar.gz']);
      expect(controller.noticeMessage, '已复制文件名：release-bundle-2026-12-01.tar.gz');

      final tooltipCopied = tester.widget<Tooltip>(
        find.descendant(of: drawerName1, matching: find.byType(Tooltip)),
      );
      expect(tooltipCopied.message, '已复制文件名');

      // Add a newer transfer at index 0; verify copied state stays with tx-copy-1, not tx-copy-2.
      bridge._events.add({
        'type': 'sftpProgress',
        'transferId': 'tx-copy-2',
        'sessionId': 'drawer-sftp-copy',
        'direction': 'download',
        'name': 'nginx.conf',
        'localPath': 'C:\\tmp\\nginx.conf',
        'remotePath': '/etc/nginx/nginx.conf',
        'totalBytes': 512,
        'transferredBytes': 512,
        'speedBps': 0,
        'status': 'completed',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final drawerName2 = find.byKey(const ValueKey('drawer-tx-name-tx-copy-2'));
      expect(drawerName2, findsOneWidget);
      final tooltip2 = tester.widget<Tooltip>(
        find.descendant(of: drawerName2, matching: find.byType(Tooltip)),
      );
      expect(tooltip2.message, contains('点击复制文件名'));

      // After the copied feedback timer elapses, tx-copy-1 reverts cleanly.
      await tester.pump(const Duration(milliseconds: 1500));
      final tooltipReverted = tester.widget<Tooltip>(
        find.descendant(of: drawerName1, matching: find.byType(Tooltip)),
      );
      expect(tooltipReverted.message, contains('点击复制文件名'));

      // Switch to SftpPage and verify click-to-copy there as well.
      controller.setPage(OrbitPage.sftp);
      await tester.pumpAndSettle();

      final pageName2 = find.byKey(const ValueKey('page-tx-name-tx-copy-2'));
      expect(pageName2, findsOneWidget);
      await tester.tap(find.descendant(of: pageName2, matching: find.byType(Text)));
      await tester.pump();
      expect(copiedTexts.last, 'nginx.conf');
      expect(controller.noticeMessage, '已复制文件名：nginx.conf');

      // Verify English locale notice & copy.
      await controller.updatePreferences(controller.preferences.copyWith(locale: 'en-US'));
      await tester.pumpAndSettle();

      final pageName1 = find.byKey(const ValueKey('page-tx-name-tx-copy-1'));
      expect(pageName1, findsOneWidget);
      await tester.tap(find.descendant(of: pageName1, matching: find.byType(Text)));
      await tester.pump();
      expect(copiedTexts.last, 'release-bundle-2026-12-01.tar.gz');
      expect(controller.noticeMessage, 'File name copied: release-bundle-2026-12-01.tar.gz');

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'SFTP shows 3D connecting animation and displays failure reason with reconnect on error',
    (tester) async {
      _mockSupportDirectory();
      await tester.binding.setSurfaceSize(const Size(1340, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final host = const HostModel(
        id: 'h-sftp-err',
        name: 'No-SFTP-Node',
        address: '10.0.0.88',
        port: 22,
        username: 'ops',
        auth: 'agent',
        keepalive: 30,
        group: '',
        notes: '',
        favorite: false,
        hasPassword: false,
        updatedAt: '',
      );

      var drawerOpenAttempt = 0;
      var pageOpenAttempt = 0;
      var drawerOpenCompleter = Completer<Map<String, dynamic>>();
      var pageSshCompleter = Completer<Map<String, dynamic>>();
      var pageSftpCompleter = Completer<Map<String, dynamic>>();

      final bridge = _FakeOrbitBridge();
      bridge.handler = (method, payload) async {
        switch (method) {
          case 'listHosts':
            return [
              {
                'id': host.id,
                'name': host.name,
                'address': host.address,
                'port': host.port,
                'username': host.username,
                'auth': host.auth,
                'keepalive': host.keepalive,
                'group': host.group,
                'notes': host.notes,
                'favorite': host.favorite,
                'hasPassword': host.hasPassword,
                'updatedAt': host.updatedAt,
              },
            ];
          case 'listGroups':
          case 'listKnownHosts':
            return <dynamic>[];
          case 'openSshSession':
            if (payload['mode'] == 'sftp') {
              pageOpenAttempt++;
              return pageSshCompleter.future;
            }
            return {'id': payload['sessionId']};
          case 'openSftp':
            final sid = payload['sshSessionId'] as String;
            if (sid.startsWith('sftp-page-ssh')) {
              return pageSftpCompleter.future;
            }
            drawerOpenAttempt++;
            return drawerOpenCompleter.future;
          case 'sftpList':
            return {'path': '/home/ops', 'parentPath': '/home', 'entries': <dynamic>[]};
          case 'sftpStatFs':
            return {'supported': false};
          default:
            return <String, dynamic>{};
        }
      };

      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
      await tester.pumpAndSettle();

      // 1. SftpDrawer: shows 3D connecting overlay while openSftp is pending.
      await _openTerminal(controller, 'drawer-3d-term');
      await tester.pumpAndSettle();
      unawaited(controller.toggleSftpDrawer());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(controller.sftpLoading, isTrue);
      expect(find.byKey(const ValueKey('sftp-drawer-connecting-3d')), findsOneWidget);
      final drawerOverlay = tester.widget<SshConnecting3dOverlay>(
        find.byKey(const ValueKey('sftp-drawer-connecting-3d')),
      );
      expect(drawerOverlay.protocol, 'SFTP');
      expect(
        find.descendant(of: find.byType(SftpDrawer), matching: find.byType(OrbitMini3dIndicator)),
        findsOneWidget,
      );

      // Fail openSftp -> must stop loading and show clear error reason + reconnect button.
      const drawerReason = '服务器拒绝启动 SFTP 子系统（请确认远端 sshd_config 已启用 Subsystem sftp）';
      drawerOpenCompleter.completeError(Exception(drawerReason));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(controller.sftpLoading, isFalse);
      expect(find.byKey(const ValueKey('sftp-drawer-connecting-3d')), findsNothing);
      expect(find.text('无法连接到 SFTP'), findsOneWidget);
      expect(find.text(drawerReason), findsOneWidget);

      // Reconnecting from the drawer error state retries and succeeds.
      drawerOpenCompleter = Completer<Map<String, dynamic>>();
      await tester.tap(
        find.descendant(
          of: find.byType(SftpDrawer),
          matching: find.text(controller.strings.t('terminal.reconnect')),
        ),
      );
      await tester.pump();
      expect(drawerOpenAttempt, 2);
      expect(find.byKey(const ValueKey('sftp-drawer-connecting-3d')), findsOneWidget);

      drawerOpenCompleter.complete({'sftpSessionId': 'sftp-drawer-ok', 'home': '/home/ops'});
      await tester.pump();
      await tester.pumpAndSettle();
      expect(controller.activeSftpSessionId, 'sftp-drawer-ok');
      expect(controller.sftpLoading, isFalse);

      // 2. SftpPage: shows 3D connecting overlay + tab mini 3D indicator while connecting.
      unawaited(controller.openSftpHostTab(host));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final pageTabId = controller.activeSftpTabId!;
      expect(find.byKey(ValueKey('sftp-page-connecting-3d-$pageTabId')), findsOneWidget);
      expect(
        find.descendant(of: find.byType(SftpPage), matching: find.byType(OrbitMini3dIndicator)),
        findsOneWidget,
      );

      // SSH connects, then SFTP subsystem fails -> stops loading and displays failure reason.
      const pageReason = 'SFTP 协议握手超时（15 秒），请检查远端 sftp-server 是否正常';
      pageSshCompleter.complete({'id': controller.activeSftpTab!.sshSessionId});
      await tester.pump();
      pageSftpCompleter.completeError(Exception(pageReason));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(controller.activeSftpTab!.state, 'error');
      expect(controller.activeSftpTab!.loading, isFalse);
      expect(find.byKey(ValueKey('sftp-page-connecting-3d-$pageTabId')), findsNothing);
      expect(find.text('无法连接到 SFTP'), findsOneWidget);
      expect(find.text(pageReason), findsOneWidget);

      // Clicking reconnect retries SFTP and enters running state cleanly.
      pageSshCompleter = Completer<Map<String, dynamic>>();
      pageSftpCompleter = Completer<Map<String, dynamic>>();
      await tester.tap(
        find.descendant(
          of: find.byType(SftpPage),
          matching: find.text(controller.strings.t('terminal.reconnect')),
        ),
      );
      await tester.pump();
      expect(pageOpenAttempt, 2);
      expect(find.byKey(ValueKey('sftp-page-connecting-3d-$pageTabId')), findsOneWidget);

      pageSshCompleter.complete({'id': controller.activeSftpTab!.sshSessionId});
      await tester.pump();
      pageSftpCompleter.complete({'sftpSessionId': 'sftp-page-ok', 'home': '/home/ops'});
      await tester.pump();
      await tester.pumpAndSettle();

      expect(controller.activeSftpTab!.state, 'running');
      expect(controller.activeSftpTab!.loading, isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('manual mode ignores OSC 52 and select-to-copy accepts it', (
    tester,
  ) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1340, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final text = (call.arguments as Map)['text'] as String?;
          if (text != null) copied.add(text);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    addTearDown(controller.dispose);

    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    final tab = await _openTerminal(controller, 'osc52-tmux');
    await tester.pumpAndSettle();
    final activeSid = tab.focusedPane.sessionId;

    // Unknown/closed session must be ignored.
    bridge._events.add({
      'type': 'terminalClipboard',
      'sessionId': 'stale-session-id',
      'text': 'should-not-copy',
    });
    await tester.pump();
    expect(copied, isEmpty);

    bridge._events.add({
      'type': 'terminalClipboard',
      'sessionId': activeSid,
      'text': 'manual-mode-must-ignore',
    });
    await tester.pump();
    await tester.pump();
    expect(copied, isEmpty);
    expect(controller.clipboardHistory, isEmpty);

    await controller.updatePreferences(
      controller.preferences.copyWith(
        terminalCopyMode: TerminalCopyMode.selectToCopy,
      ),
    );

    // Select-to-copy mode writes to the system clipboard and shows notice.
    bridge._events.add({
      'type': 'terminalClipboard',
      'sessionId': activeSid,
      'text': 'tmux osc52 你好',
    });
    await tester.pump();
    await tester.pump();
    expect(copied, ['tmux osc52 你好']);
    expect(controller.noticeMessage, '已复制 ${'tmux osc52 你好'.length} 个字符');

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Application brand name displays 剑来 across desktop, mobile, and locales', (
    tester,
  ) async {
    _mockSupportDirectory();
    await tester.binding.setSurfaceSize(const Size(1280, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final bridge = _FakeOrbitBridge();
    final controller = WorkbenchController(bridge);
    addTearDown(controller.dispose);

    await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
    await tester.pumpAndSettle();

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.title, '剑来');
    expect(find.text('剑来'), findsNWidgets(2));

    // Switch locale to en-US: brand name remains unified as 剑来.
    await controller.updatePreferences(
      controller.preferences.copyWith(locale: 'en-US'),
    );
    await tester.pumpAndSettle();
    expect(find.text('剑来'), findsNWidgets(2));

    // Compact mobile width renders top bar workspace title as 剑来.
    await tester.binding.setSurfaceSize(const Size(420, 820));
    await tester.pumpAndSettle();
    expect(find.text('剑来'), findsAtLeastNWidgets(1));

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
