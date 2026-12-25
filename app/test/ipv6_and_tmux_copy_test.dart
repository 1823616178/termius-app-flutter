import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/monitor_models.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/terminal_pane.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';
import 'package:graphite_orbit/widgets/welcome_view.dart';
import 'package:graphite_orbit/widgets/workspace_drag.dart';

class _TestBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];
  final List<String> sentInputs = [];
  final List<List<int>> sentByteInputs = [];
  String extractedText = '';
  ViewportSnapshot? snapshot;

  void emit(Map<String, dynamic> event) => _events.add(event);

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async =>
      BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    if (method == 'extractSelection') {
      return {'text': extractedText};
    }
    if (method == 'sendTerminalInput') {
      final bytes = payload['dataBytes'];
      if (bytes is List) {
        sentByteInputs.add(List<int>.from(bytes));
      } else {
        sentInputs.add(payload['data'] as String? ?? '');
      }
    }
    if (method == 'startTunnel') {
      return {
        'tunnelId': 'eph-1',
        'name': 'eph',
        'type': 'L',
        'listenHost': '127.0.0.1',
        'listenPort': 8080,
        'destHost': '127.0.0.1',
        'destPort': 8080,
        'state': 'running',
      };
    }
    return const <String, dynamic>{};
  }

  @override
  ViewportSnapshot? getViewportSnapshot(
    String sessionId,
    int lastGeneration, {
    void Function()? onBusy,
  }) {
    final s = snapshot;
    if (s == null || s.generation == lastGeneration) return null;
    return s;
  }

  @override
  Future<void> shutdown() async {}

  @override
  void dispose() {
    _events.close();
  }
}

ViewportSnapshot _makeSnapshot({
  int cols = 48,
  int rows = 10,
  int generation = 1,
  int modeFlags = 0,
}) {
  final bytes = Uint8List(
    ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes,
  );
  final bd = ByteData.sublistView(bytes);
  bd.setUint64(0, generation, Endian.little);
  bd.setUint16(8, cols, Endian.little);
  bd.setUint16(10, rows, Endian.little);
  bd.setUint32(12, 0, Endian.little);
  bd.setUint32(16, rows, Endian.little);
  bd.setInt16(20, 0, Endian.little);
  bd.setInt16(22, 0, Endian.little);
  bd.setUint8(24, 0);
  bd.setUint8(25, 1);
  bd.setUint16(26, modeFlags, Endian.little);
  bd.setUint32(28, cols * rows, Endian.little);
  return ViewportSnapshot(bytes);
}

void main() {
  group('IPv6 host parsing, formatting, and quick connect', () {
    test('parseHostPort, normalizeSshHost, formatHostPort, and formatUserHostPort handle IPv6', () {
      expect(normalizeSshHost(' [2001:db8::1] '), '2001:db8::1');
      expect(normalizeSshHost('fe80::1%eth0'), 'fe80::1%eth0');

      // Bare IPv6 must NOT split the last hextet as a port.
      final bare = parseHostPort('2001:db8::1');
      expect(bare.address, '2001:db8::1');
      expect(bare.port, 22);
      expect(bare.hadExplicitPort, isFalse);

      final loopback = parseHostPort('::1');
      expect(loopback.address, '::1');
      expect(loopback.port, 22);
      expect(loopback.hadExplicitPort, isFalse);

      final scoped = parseHostPort('fe80::1%eth0');
      expect(scoped.address, 'fe80::1%eth0');
      expect(scoped.port, 22);
      expect(scoped.hadExplicitPort, isFalse);

      final bracketed = parseHostPort('[2001:db8::1]');
      expect(bracketed.address, '2001:db8::1');
      expect(bracketed.port, 22);
      expect(bracketed.hadExplicitPort, isFalse);

      final bracketedPort = parseHostPort('[2001:db8::1]:2222');
      expect(bracketedPort.address, '2001:db8::1');
      expect(bracketedPort.port, 2222);
      expect(bracketedPort.hadExplicitPort, isTrue);

      final v4Port = parseHostPort('10.0.1.5:2200');
      expect(v4Port.address, '10.0.1.5');
      expect(v4Port.port, 2200);
      expect(v4Port.hadExplicitPort, isTrue);

      expect(formatHostPort('2001:db8::1', 2222), '[2001:db8::1]:2222');
      expect(formatHostPort('[::1]', 22), '[::1]:22');
      expect(formatHostPort('10.0.1.5', 22), '10.0.1.5:22');
      expect(
        formatUserHostPort('root', '2001:db8::1', 2222),
        'root@[2001:db8::1]:2222',
      );
      expect(formatUserHostPort('root', '10.0.1.5', 22), 'root@10.0.1.5:22');
    });

    test('buildHostSshCommand and TunnelRuleModel.openSshCommand format IPv6 correctly', () {
      const jump = HostModel(
        id: 'jump-v6',
        name: 'Bastion v6',
        address: '2001:db8::10',
        port: 2222,
        username: 'bastion',
        auth: 'key',
        keepalive: 30,
        group: '',
        notes: '',
        favorite: false,
        hasPassword: false,
        updatedAt: '',
      );
      const target = HostModel(
        id: 'target-v6',
        name: 'Target v6',
        address: '[2001:db8::20]',
        port: 2200,
        username: 'ops',
        auth: 'key',
        jumpHostId: 'jump-v6',
        proxyType: 'socks5',
        proxyHost: '::1',
        proxyPort: 1080,
        keepalive: 30,
        group: '',
        notes: '',
        favorite: false,
        hasPassword: false,
        updatedAt: '',
      );

      final cmd = buildHostSshCommand(target);
      expect(cmd, 'ssh -p 2200 ops@2001:db8::20');
      expect(formatUserHostPort(jump.username, jump.address, jump.port), 'bastion@[2001:db8::10]:2222');

      const tunnel = TunnelRuleModel(
        id: 't1',
        hostId: 'target-v6',
        name: 'pg-v6',
        type: 'L',
        listenHost: '::1',
        listenPort: 15432,
        destHost: '2001:db8::50',
        destPort: 5432,
      );
      final tunnelCmd = tunnel.openSshCommand(host: target);
      expect(tunnelCmd, contains('-L [::1]:15432:[2001:db8::50]:5432'));
      expect(tunnelCmd, contains('ops@2001:db8::20 -p 2200'));
    });

    testWidgets('WelcomeView Quick Connect supports bare IPv6 and [ipv6]:port', (
      tester,
    ) async {
      final bridge = _TestBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.binding.setSurfaceSize(const Size(1200, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: WorkspaceWelcomeView(
              controller: controller,
              onNewHost: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Bare IPv6: root@2001:db8::1 -> address=2001:db8::1, port=22
      final field = find.byType(TextField).first;
      await tester.enterText(field, 'root@2001:db8::1');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      final firstOpen = bridge.calls
          .where((c) => c.$1 == 'openSshSession')
          .last
          .$2;
      expect(firstOpen['username'], 'root');
      expect(firstOpen['address'], '2001:db8::1');
      expect(firstOpen['port'], 22);

      // 2. Bracketed IPv6 with explicit port: ops@[2001:db8::9]:2222
      bridge.calls.clear();
      await tester.enterText(field, 'ops@[2001:db8::9]:2222');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      final secondOpen = bridge.calls
          .where((c) => c.$1 == 'openSshSession')
          .last
          .$2;
      expect(secondOpen['username'], 'ops');
      expect(secondOpen['address'], '2001:db8::9');
      expect(secondOpen['port'], 2222);
    });

    test('forwardListeningPort normalizes bracketed IPv6 and wildcard ::', () async {
      final bridge = _TestBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await controller.openQuickConnect(username: 'root', address: '[::1]');
      final pane = controller.activeTab!.panes.single..state = 'running';
      expect(pane.address, '::1');

      await controller.forwardListeningPort(
        pane,
        const ListeningPortModel(
          protocol: 'tcp6',
          address: '[::1]',
          port: 8080,
          process: 'nginx',
        ),
      );
      var rule = bridge.calls
          .where((c) => c.$1 == 'startTunnel')
          .last
          .$2['rule'] as Map<String, dynamic>;
      expect(rule['destHost'], '::1');

      await controller.forwardListeningPort(
        pane,
        const ListeningPortModel(
          protocol: 'tcp6',
          address: '::',
          port: 5432,
          process: 'postgres',
        ),
      );
      rule = bridge.calls
          .where((c) => c.$1 == 'startTunnel')
          .last
          .$2['rule'] as Map<String, dynamic>;
      expect(rule['destHost'], '127.0.0.1');
    });
  });

  group('Windows tmux manual copy & local selection mode', () {
    late List<String> clipboardWrites;
    String clipboardReadText = '';

    setUp(() {
      clipboardWrites = [];
      clipboardReadText = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              final text = args['text'] as String? ?? '';
              clipboardWrites.add(text);
              clipboardReadText = text;
            } else if (call.method == 'Clipboard.getData') {
              return <String, dynamic>{'text': clipboardReadText};
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    testWidgets(
      'Ctrl+C copies active local selection in tmux, clears selection, and next Ctrl+C sends SIGINT; Ctrl+Insert / Shift+Insert work',
      (tester) async {
        final modeFlags =
            ViewportSnapshot.modeMouseReport |
            ViewportSnapshot.modeMouseSgr |
            ViewportSnapshot.modeMouseDrag;
        final bridge = _TestBridge()
          ..extractedText = 'tmux_selected_text'
          ..snapshot = _makeSnapshot(modeFlags: modeFlags);
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
        await controller.openQuickConnect(username: 'dev', address: '::1');
        final pane = controller.activeTab!.panes.single..state = 'running';
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: SizedBox(
                width: 600,
                height: 300,
                child: TerminalViewport(
                  controller: controller,
                  pane: pane,
                  focused: true,
                  onRequestFocus: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) +
            const Offset(20, 14);
        final mouse = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(mouse.addPointer(location: origin));

        // 1. Shift + drag selects locally; release Shift mid-drag before mouse up!
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendEventToBinding(
          mouse.down(origin, buttons: kPrimaryMouseButton),
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendEventToBinding(
          mouse.move(origin + const Offset(90, 0)),
        );
        await tester.sendEventToBinding(mouse.up());
        await tester.pumpAndSettle();

        expect(
          bridge.calls.any((c) => c.$1 == 'setTerminalSelection'),
          isTrue,
        );
        expect(bridge.sentByteInputs, isEmpty);
        expect(clipboardWrites, isEmpty);

        // 2. Ctrl+C copies the active local selection and clears highlight (does NOT send \x03).
        bridge.calls.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['tmux_selected_text']);
        expect(bridge.sentInputs, isEmpty);
        expect(
          bridge.calls.any((c) => c.$1 == 'clearTerminalSelection'),
          isTrue,
        );

        // 3. Second Ctrl+C with no active selection sends \x03 SIGINT normally.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(bridge.sentInputs, ['\x03']);

        // 4. Ctrl+Insert copies selection and Shift+Insert pastes clipboard.
        clipboardWrites.clear();
        bridge.sentInputs.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.insert);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.insert);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(clipboardWrites, ['tmux_selected_text']);

        clipboardReadText = 'pasted_via_shift_insert';
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.insert);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.insert);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(bridge.sentInputs, ['pasted_via_shift_insert']);

        await tester.sendEventToBinding(mouse.removePointer());
      },
    );

    testWidgets(
      'collapsed Windows IME composing does not block Ctrl+Shift+C copy shortcut',
      (tester) async {
        final bridge = _TestBridge()
          ..extractedText = 'ime_safe_copy'
          ..snapshot = _makeSnapshot();
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        final pane = controller.activeTab!.panes.single..state = 'running';
        final vpKey = GlobalKey<TerminalViewportState>();
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: SizedBox(
                width: 600,
                height: 300,
                child: TerminalViewport(
                  key: vpKey,
                  controller: controller,
                  pane: pane,
                  focused: true,
                  onRequestFocus: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Simulate Windows WM_IME_STARTCOMPOSITION leaving collapsed composing range.
        vpKey.currentState!.updateEditingValue(
          const TextEditingValue(
            text: '',
            selection: TextSelection.collapsed(offset: 0),
            composing: TextRange(start: 0, end: 0),
          ),
        );
        await tester.pump();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['ime_safe_copy']);
      },
    );

    testWidgets(
      'manual copy mode buffers tmux OSC 52 without auto-writing clipboard and copies explicitly via Ctrl+Shift+C or floating pill',
      (tester) async {
        const pathProviderChannel = MethodChannel(
          'plugins.flutter.io/path_provider',
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, (call) async {
              return Directory.systemTemp.path;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(pathProviderChannel, null),
        );

        final modeFlags =
            ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr;
        final bridge = _TestBridge()
          ..extractedText = ''
          ..snapshot = _makeSnapshot(modeFlags: modeFlags);
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
        await controller.initialize();
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        final pane = controller.activeTab!.panes.single..state = 'running';
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: SizedBox(
                width: 600,
                height: 300,
                child: TerminalViewport(
                  controller: controller,
                  pane: pane,
                  focused: true,
                  onRequestFocus: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. tmux emits OSC 52 -> in manual mode, clipboard stays untouched, pill appears.
        bridge.emit({
          'type': 'terminalClipboard',
          'sessionId': pane.sessionId,
          'text': 'from_tmux_copy_mode',
        });
        await tester.pumpAndSettle();

        expect(clipboardWrites, isEmpty);
        expect(controller.clipboardHistory, isEmpty);
        expect(find.textContaining('复制 tmux 选区'), findsOneWidget);

        // Plain Ctrl+C must still send \x03 SIGINT, NOT consume pending OSC 52.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(bridge.sentInputs, ['\x03']);
        expect(clipboardWrites, isEmpty);
        expect(find.textContaining('复制 tmux 选区'), findsOneWidget);

        // 2. Pressing Ctrl+Shift+C copies buffered OSC 52 and hides the pill.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['from_tmux_copy_mode']);
        expect(find.textContaining('复制 tmux 选区'), findsNothing);

        // 3. Second OSC 52 copied by clicking the pill must NOT leak mouse click to tmux.
        clipboardWrites.clear();
        bridge.sentByteInputs.clear();
        bridge.emit({
          'type': 'terminalClipboard',
          'sessionId': pane.sessionId,
          'text': 'second_tmux_chunk',
        });
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining('复制 tmux 选区'));
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['second_tmux_chunk']);
        expect(bridge.sentByteInputs, isEmpty);
        expect(find.textContaining('复制 tmux 选区'), findsNothing);
      },
    );

    testWidgets(
      'TerminalPaneWidget shows local selection toggle under tmux mouseReport so plain drag selects and copies without Shift',
      (tester) async {
        final modeFlags =
            ViewportSnapshot.modeMouseReport |
            ViewportSnapshot.modeMouseSgr |
            ViewportSnapshot.modeMouseDrag;
        final bridge = _TestBridge()
          ..extractedText = 'plain_drag_in_tmux'
          ..snapshot = _makeSnapshot(modeFlags: modeFlags);
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        final tab = controller.activeTab!;
        final pane = tab.panes.single..state = 'running';
        final drag = WorkspaceDrag(controller);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          drag.dispose();
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: SizedBox(
                width: 900,
                height: 460,
                child: TerminalPaneWidget(
                  controller: controller,
                  drag: drag,
                  tab: tab,
                  pane: pane,
                  focused: true,
                  canClosePane: false,
                  showExtraKeysBar: false,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Header shows the "选区" toggle once mouseReport is active.
        final toggleFinder = find.text('选区');
        expect(toggleFinder, findsOneWidget);

        // Tap "选区" to enable local selection mode.
        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();

        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) +
            const Offset(20, 14);
        final mouse = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(mouse.addPointer(location: origin));

        // Plain drag (NO Shift) creates local selection without sending mouse events to tmux.
        bridge.calls.clear();
        bridge.sentByteInputs.clear();
        await tester.sendEventToBinding(
          mouse.down(origin, buttons: kPrimaryMouseButton),
        );
        await tester.sendEventToBinding(
          mouse.move(origin + const Offset(100, 0)),
        );
        await tester.sendEventToBinding(mouse.up());
        await tester.pumpAndSettle();

        expect(
          bridge.calls.any((c) => c.$1 == 'setTerminalSelection'),
          isTrue,
        );
        expect(bridge.sentByteInputs, isEmpty);

        // Press Ctrl+C to copy.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(clipboardWrites, ['plain_drag_in_tmux']);

        // Toggle "选区" OFF -> plain click resumes forwarding to tmux.
        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();

        bridge.sentByteInputs.clear();
        await tester.sendEventToBinding(
          mouse.down(origin, buttons: kPrimaryMouseButton),
        );
        await tester.sendEventToBinding(mouse.up());
        await tester.pumpAndSettle();
        expect(
          bridge.sentByteInputs.map(ascii.decode),
          ['\x1b[<0;1;1M', '\x1b[<0;1;1m'],
        );

        await tester.sendEventToBinding(mouse.removePointer());
      },
    );
  });
}
