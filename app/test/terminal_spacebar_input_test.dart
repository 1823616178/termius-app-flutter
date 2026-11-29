import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';

class _InputTestBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<String> sentInputs = [];
  ViewportSnapshot? snapshot;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    if (method == 'sendTerminalInput') {
      sentInputs.add(payload['data'] as String? ?? '');
    }
    if (method == 'listHosts' || method == 'listGroups') {
      return <dynamic>[];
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

ViewportSnapshot _emptySnapshot({int cols = 48, int rows = 10, int generation = 1}) {
  final bytes = Uint8List(ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes);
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
  bd.setUint16(26, 0, Endian.little);
  bd.setUint32(28, cols * rows, Endian.little);
  return ViewportSnapshot(bytes);
}

Future<({WorkbenchController ctrl, TerminalPaneState pane, _InputTestBridge bridge})>
    _createSession() async {
  final bridge = _InputTestBridge()..snapshot = _emptySnapshot();
  final ctrl = WorkbenchController(bridge);
  await ctrl.openQuickConnect(username: 'dev', address: 'example.test');
  final pane = ctrl.activeTab!.panes.single;
  pane.state = 'running';
  return (ctrl: ctrl, pane: pane, bridge: bridge);
}

void main() {
  testWidgets('TerminalViewport sends space on Spacebar even when event.character is null', (
    tester,
  ) async {
    final env = await _createSession();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: SizedBox(
            width: 500,
            height: 260,
            child: TerminalViewport(
              controller: env.ctrl,
              pane: env.pane,
              focused: true,
              onRequestFocus: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byType(TerminalViewport));
    await tester.pump();

    // 1. Plain Space with null character (e.g. IME / remote desktop / KEYCODE_SPACE).
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();

    // 2. Shift+Space -> ' '
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    // 3. Alt+Space -> '\x1b '
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();

    // 4. Ctrl+Space -> '\x00'
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    // 5. Meta+Space must NOT be swallowed by terminal (Win+Space / Cmd+Space).
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();

    expect(env.bridge.sentInputs, [' ', ' ', ' ', '\x1b ', '\x00']);
  });

  testWidgets('TerminalViewport keeps valid selection offset 0 on desktop IME and forwards space', (
    tester,
  ) async {
    final env = await _createSession();
    final vpKey = GlobalKey<TerminalViewportState>();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: SizedBox(
            width: 500,
            height: 260,
            child: TerminalViewport(
              key: vpKey,
              controller: env.ctrl,
              pane: env.pane,
              focused: true,
              onRequestFocus: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byType(TerminalViewport));
    await tester.pump();

    // Initial desktop IME editing state must have valid selection >= 0 (never -1).
    final initial = tester.testTextInput.editingState;
    expect(initial, isNotNull);
    expect(initial!['selectionBase'], 0);
    expect(initial['selectionExtent'], 0);

    // While composing Chinese pinyin, Space key event is left for the IME.
    vpKey.currentState!.updateEditingValue(
      const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      ),
    );
    await tester.pump();
    expect(
      vpKey.currentState!.currentTextEditingValue?.selection,
      const TextSelection.collapsed(offset: 5),
    );

    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, isEmpty);

    // IME commits "你好", then user inserts a space via IME (WM_CHAR ' ') and commits "世界".
    vpKey.currentState!.updateEditingValue(
      const TextEditingValue(
        text: '你好',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pump();
    expect(tester.testTextInput.editingState?['selectionBase'], 0);
    expect(tester.testTextInput.editingState?['selectionExtent'], 0);

    vpKey.currentState!.updateEditingValue(
      const TextEditingValue(
        text: ' ',
        selection: TextSelection.collapsed(offset: 1),
      ),
    );
    await tester.pump();
    expect(tester.testTextInput.editingState?['selectionBase'], 0);

    vpKey.currentState!.updateEditingValue(
      const TextEditingValue(
        text: '世界',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pump();

    expect(env.bridge.sentInputs, ['你好', ' ', '世界']);

    // If platform closes IME mid-composition, composing state resets so Space still works.
    vpKey.currentState!.updateEditingValue(
      const TextEditingValue(
        text: 'abc',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      ),
    );
    await tester.pump();
    vpKey.currentState!.connectionClosed();
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs.last, ' ');
  });

  testWidgets('Spacebar works in mid-text inside TextField and TerminalViewport under SelectionArea', (
    tester,
  ) async {
    final env = await _createSession();
    final textCtrl = TextEditingController(text: '你好世界');
    final fieldFocus = FocusNode();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      fieldFocus.dispose();
      textCtrl.dispose();
      env.ctrl.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: SelectionArea(
            child: Column(
              children: [
                TextField(controller: textCtrl, focusNode: fieldFocus),
                Expanded(
                  child: TerminalViewport(
                    controller: env.ctrl,
                    pane: env.pane,
                    focused: false,
                    onRequestFocus: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Mouse-click TextField, place caret in the middle of "你好世界", press Space.
    await tester.tap(find.byType(TextField), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(fieldFocus.hasFocus, isTrue);
    textCtrl.selection = const TextSelection.collapsed(offset: 2);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(fieldFocus.hasFocus, isTrue);

    // Mouse-click TerminalViewport under SelectionArea and press Space.
    await tester.tap(find.byType(TerminalViewport), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, [' ']);
  });
}
