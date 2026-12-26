import 'dart:async';
import 'dart:convert';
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
  final List<List<int>> sentByteInputs = [];
  final List<Map<String, dynamic>> sentInputPayloads = [];
  final List<Map<String, dynamic>> scrollPayloads = [];
  final List<String> methods = [];
  ViewportSnapshot? snapshot;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    methods.add(method);
    if (method == 'sendTerminalInput') {
      final bytes = payload['dataBytes'];
      if (bytes is List) {
        sentByteInputs.add(List<int>.from(bytes));
      } else {
        sentInputs.add(payload['data'] as String? ?? '');
      }
      sentInputPayloads.add(Map<String, dynamic>.from(payload));
    } else if (method == 'scrollTerminal') {
      scrollPayloads.add(Map<String, dynamic>.from(payload));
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

ViewportSnapshot _emptySnapshot({
  int cols = 48,
  int rows = 10,
  int generation = 1,
  int displayOffset = 0,
  int modeFlags = 0,
}) {
  final bytes = Uint8List(ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes);
  final bd = ByteData.sublistView(bytes);
  bd.setUint64(0, generation, Endian.little);
  bd.setUint16(8, cols, Endian.little);
  bd.setUint16(10, rows, Endian.little);
  bd.setUint32(12, displayOffset, Endian.little);
  bd.setUint32(16, rows, Endian.little);
  bd.setInt16(20, 0, Endian.little);
  bd.setInt16(22, 0, Endian.little);
  bd.setUint8(24, 0);
  bd.setUint8(25, 1);
  bd.setUint16(26, modeFlags, Endian.little);
  bd.setUint32(28, cols * rows, Endian.little);
  return ViewportSnapshot(bytes);
}

Future<({WorkbenchController ctrl, TerminalPaneState pane, _InputTestBridge bridge})>
    _createSession({int modeFlags = 0}) async {
  final bridge = _InputTestBridge()..snapshot = _emptySnapshot(modeFlags: modeFlags);
  final ctrl = WorkbenchController(bridge);
  await ctrl.openQuickConnect(username: 'dev', address: 'example.test');
  final pane = ctrl.activeTab!.panes.single;
  pane.state = 'running';
  return (ctrl: ctrl, pane: pane, bridge: bridge);
}

Future<void> _pumpMouseViewport(
  WidgetTester tester,
  ({WorkbenchController ctrl, TerminalPaneState pane, _InputTestBridge bridge}) env, {
  GestureTapDownCallback? onSecondaryTapDown,
  bool forwardTmuxClicks = false,
}) async {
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
            onSecondaryTapDown: onSecondaryTapDown,
            forwardTmuxClicks: forwardTmuxClicks,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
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

  testWidgets('Spacebar works after Windows IME leaves a collapsed composing range', (
    tester,
  ) async {
    final env = await _createSession();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final viewport = tester.state<TerminalViewportState>(find.byType(TerminalViewport));

    void collapseAtEnd(String text) {
      viewport.updateEditingValue(TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
        composing: TextRange.collapsed(text.length),
      ));
    }

    collapseAtEnd('');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, [' ']);

    collapseAtEnd('abc');
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    collapseAtEnd('abc');
    await tester.pump();
    expect(env.bridge.sentInputs, [' ', 'abc', ' ']);
    expect(viewport.currentTextEditingValue!.composing, TextRange.empty);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyC, character: 'c');
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD, character: 'd');
    await tester.pump();
    expect(env.bridge.sentInputs.join(), ' abc c     d');
    env.bridge.sentInputs.clear();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    viewport.performAction(TextInputAction.newline);
    await tester.pump();
    expect(env.bridge.sentInputs, ['\x00', '\r', '\r']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Pinyin Spacebar still selects candidate when preedit is visible', (
    tester,
  ) async {
    final env = await _createSession();
    final ime = _FakeWindowsTextInputPlugin();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.textInput,
      ime.handleMethodCall,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.testTextInput.register();
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final viewport = tester.state<TerminalViewportState>(find.byType(TerminalViewport));
    final initialCalls = ime.setEditingStateCalls;
    ime.composeBegin(viewport);
    // sendKeyEvent defaults to a printable 'n'. An IME-consumed key has
    // no character until the platform sends a preedit update.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN, character: '');
    ime.composeChange(viewport, 'n', 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    ime.composeChange(viewport, '', 0);
    await tester.pump();

    // The IME still reports an empty composing range but sends no WM_CHAR.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, [' ', ' ']);
    expect(ime.composing, isTrue);
    expect(ime.setEditingStateCalls, initialCalls);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    ime.composeChange(viewport, 'ni', 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.space, character: ' ');
    viewport.performAction(TextInputAction.newline);
    await tester.pump();
    expect(env.bridge.sentInputs, [' ', ' ']);
    ime.composeChange(viewport, '你', 1);
    ime.composeEnd(viewport);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, [' ', ' ', '你', ' ']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('AltGr+Space preserves the layout character on press and repeat', (tester) async {
    final env = await _createSession();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space, character: '\u00a0');
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space, character: '\u00a0');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

    // Some platforms report AltGraph directly instead of synthesizing Ctrl+Right Alt.
    HardwareKeyboard.instance.handleKeyEvent(const KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.altRight,
      logicalKey: LogicalKeyboardKey.altGraph,
      timeStamp: Duration.zero,
    ));
    await tester.sendKeyEvent(LogicalKeyboardKey.space, character: '\u202f');
    HardwareKeyboard.instance.handleKeyEvent(const KeyUpEvent(
      physicalKey: PhysicalKeyboardKey.altRight,
      logicalKey: LogicalKeyboardKey.altGraph,
      timeStamp: Duration.zero,
    ));
    await tester.pump();
    expect(env.bridge.sentInputs, ['\u00a0', '\u00a0', '\x1b\x00', '\u202f']);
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
    expect(await tester.sendKeyDownEvent(LogicalKeyboardKey.space), isFalse);
    // Widget tests simulate the platform's text commit separately from the key event.
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '你好 世界',
      selection: TextSelection.collapsed(offset: 3),
    ));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(fieldFocus.hasFocus, isTrue);
    expect(textCtrl.text, '你好 世界');
    expect(env.bridge.sentInputs, isEmpty);

    // Mouse-click TerminalViewport under SelectionArea and press Space.
    await tester.tap(find.byType(TerminalViewport), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, [' ']);
  });

  testWidgets('Windows Pinyin IME composition does not leak or duplicate uncommitted English letters', (
    tester,
  ) async {
    final env = await _createSession();
    final vpKey = GlobalKey<TerminalViewportState>();

    // Faithful mirror of Flutter Windows engine's TextInputModel + TextInputPlugin
    // (shell/platform/common/text_input_model.cc & shell/platform/windows/text_input_plugin.cc).
    final winIme = _FakeWindowsTextInputPlugin();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.textInput,
      winIme.handleMethodCall,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.textInput,
        null,
      );
      tester.testTextInput.register();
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
    await tester.tap(find.byType(TerminalViewport), kind: PointerDeviceKind.mouse);
    await tester.pump();

    final setEditingCountBeforeCompose = winIme.setEditingStateCalls;

    // 1. WM_IME_STARTCOMPOSITION -> ComposeBeginHook sends collapsed composing (0..0).
    // Previously, TerminalViewport called setEditingState(_desktopIdleImeValue) here,
    // flipping TextInputModel.composing_ back to false so every subsequent keystroke
    // sent doubled raw Pinyin ("nn", "nini", "ni'hni'h", ...) before confirmation.
    winIme.composeBegin(vpKey.currentState!);
    await tester.pump();
    expect(winIme.composing, isTrue);
    expect(winIme.setEditingStateCalls, setEditingCountBeforeCompose);
    expect(env.bridge.sentInputs, isEmpty);

    // 2. Typing "nihao" before pressing Space/Enter to confirm.
    for (final preedit in ['n', 'ni', "ni'h", "ni'ha", "ni'hao"]) {
      winIme.composeChange(vpKey.currentState!, preedit, preedit.length);
      await tester.pump();
      expect(winIme.composing, isTrue);
      expect(env.bridge.sentInputs, isEmpty, reason: 'Preedit "$preedit" must not be sent');
    }
    expect(find.text("ni'hao"), findsOneWidget);

    // Clicking the terminal or receiving Enter action mid-composition must not break or leak input.
    await tester.tap(find.byType(TerminalViewport), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(winIme.composing, isTrue);
    vpKey.currentState!.performAction(TextInputAction.newline);
    await tester.pump();
    expect(env.bridge.sentInputs, isEmpty);

    // 3. User confirms candidate "你好" -> GCS_RESULTSTR + WM_IME_ENDCOMPOSITION.
    winIme.composeChange(vpKey.currentState!, '你好', 2);
    winIme.composeCommit();
    winIme.composeEnd(vpKey.currentState!);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好']);
    expect(find.text("ni'hao"), findsNothing);

    // 4. Immediately start typing a second word "世界" without waiting for idle reset.
    winIme.composeBegin(vpKey.currentState!);
    await tester.pump();
    for (final preedit in ['s', 'sh', 'shi', "shi'j", "shi'ji", "shi'jie"]) {
      winIme.composeChange(vpKey.currentState!, preedit, preedit.length);
      await tester.pump();
      expect(env.bridge.sentInputs, ['你好'], reason: 'Second preedit "$preedit" must not leak');
    }
    // Inline preview must show only the active composing segment, not previously committed text.
    expect(find.text("shi'jie"), findsOneWidget);
    expect(find.text("你好shi'jie"), findsNothing);

    winIme.composeChange(vpKey.currentState!, '世界', 2);
    winIme.composeCommit();
    winIme.composeEnd(vpKey.currentState!);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界']);

    // 5. Partial selection (GCS_RESULTSTR + GCS_COMPSTR), then Esc cancels remaining preedit.
    winIme.composeBegin(vpKey.currentState!);
    winIme.composeChange(vpKey.currentState!, "ni'hao'shi'jie", 14);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界']);

    // Select first segment "你好" while "shi'jie" remains composing.
    winIme.composeChange(vpKey.currentState!, '你好', 2);
    winIme.composeCommit();
    winIme.composeChange(vpKey.currentState!, "shi'jie", 7);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界', '你好']);
    expect(find.text("shi'jie"), findsOneWidget);

    // Press Esc to cancel "shi'jie".
    winIme.composeChange(vpKey.currentState!, '', 0);
    winIme.composeCommit();
    winIme.composeEnd(vpKey.currentState!);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界', '你好']);
    expect(find.text("shi'jie"), findsNothing);

    // 6. Direct non-composing IME text (e.g. Chinese punctuation via WM_CHAR) & Space still work.
    winIme.textHook(vpKey.currentState!, '，');
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界', '你好', '，']);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界', '你好', '，', ' ']);

    // 7. Canceling on the very first Pinyin letter via Backspace -> empty compose -> end.
    winIme.composeBegin(vpKey.currentState!);
    winIme.composeChange(vpKey.currentState!, 'n', 1);
    await tester.pump();
    winIme.composeChange(vpKey.currentState!, '', 0);
    await tester.pump();
    expect(winIme.composing, isTrue);
    winIme.composeEnd(vpKey.currentState!);
    await tester.pump();
    expect(env.bridge.sentInputs, ['你好', '世界', '你好', '，', ' ']);

    // 8. Long sessions (>= 256 chars) compact the platform buffer only after idle,
    // and subsequent Pinyin composition still works cleanly.
    final longChunk = '测试' * 130; // 260 chars
    winIme.composeBegin(vpKey.currentState!);
    winIme.composeChange(vpKey.currentState!, longChunk, longChunk.length);
    winIme.composeCommit();
    winIme.composeEnd(vpKey.currentState!);
    await tester.pump();
    expect(env.bridge.sentInputs.last, longChunk);
    final resetCallsBeforeIdle = winIme.setEditingStateCalls;

    await tester.pump(const Duration(seconds: 2, milliseconds: 100));
    expect(winIme.setEditingStateCalls, resetCallsBeforeIdle + 1);
    expect(winIme.composing, isFalse);

    winIme.composeBegin(vpKey.currentState!);
    winIme.composeChange(vpKey.currentState!, 'ke', 2);
    winIme.composeChange(vpKey.currentState!, 'ke\'yi', 5);
    await tester.pump();
    expect(env.bridge.sentInputs.last, longChunk);

    winIme.composeChange(vpKey.currentState!, '可以', 2);
    winIme.composeCommit();
    winIme.composeEnd(vpKey.currentState!);
    await tester.pump();
    expect(env.bridge.sentInputs.last, '可以');
  });

  testWidgets('TerminalViewport encodes modified special keys, Ctrl/Alt/AltGr, and lets global shortcuts bubble', (
    tester,
  ) async {
    final env = await _createSession();
    var sftpToggleCount = 0;
    var tabCycleCount = 0;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyE, control: true, shift: true): () {
              sftpToggleCount++;
            },
            const SingleActivator(LogicalKeyboardKey.tab, control: true): () {
              tabCycleCount++;
            },
          },
          child: Scaffold(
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
      ),
    );
    await tester.pump();
    await tester.tap(find.byType(TerminalViewport));
    await tester.pump();

    // 1. Modified arrows, Backspace, Delete, Home, End, F-keys (xterm CSI modifier format).
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.delete);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.delete);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.home);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.home);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.f5);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.f5);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.f1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.f1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    expect(env.bridge.sentInputs, [
      '\x1b[1;5D',
      '\x1b[1;5C',
      '\x08',
      '\x1b[3;5~',
      '\x1b[1;5H',
      '\x1b[15;5~',
      '\x1b[1;3D',
      '\x1b\x7f',
      '\x1b[1;2A',
      '\x1b[1;2P',
    ]);
    env.bridge.sentInputs.clear();

    // 2. Extended Ctrl bytes (Ctrl+2/6/-//), Ctrl+Alt+A, AltGr printable char, Alt+B fallback.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.digit2);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.digit2);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.digit6);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.digit6);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.minus);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.minus);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.slash);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.slash);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    // Simulate Windows AltGr+Q (CtrlLeft + AltRight) producing '@'.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyQ, character: '@');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyQ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

    // Alt+B when platform omits event.character (e.g. Linux GTK / Windows WM_SYSKEYDOWN).
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();

    expect(env.bridge.sentInputs, [
      '\x00',
      '\x1e',
      '\x1f',
      '\x1f',
      '\x1b\x01',
      '@',
      '\x1bb',
    ]);
    env.bridge.sentInputs.clear();

    // 3. Global shortcuts Ctrl+Shift+E and Ctrl+Tab must bubble instead of being sent to PTY.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyE);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyE);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(sftpToggleCount, 1);
    expect(tabCycleCount, 1);
    expect(env.bridge.sentInputs, isEmpty);
  });

  testWidgets('TerminalViewport normalizes CRLF and sanitizes bracketed paste markers on paste', (
    tester,
  ) async {
    final env = await _createSession();
    // Enable bracketed paste mode in snapshot header (offset 26, bit 1).
    final bytes = Uint8List(ViewportSnapshot.headerBytes + 48 * 10 * ViewportSnapshot.cellBytes);
    final bd = ByteData.sublistView(bytes);
    bd.setUint64(0, 2, Endian.little);
    bd.setUint16(8, 48, Endian.little);
    bd.setUint16(10, 10, Endian.little);
    bd.setUint32(12, 0, Endian.little);
    bd.setUint32(16, 10, Endian.little);
    bd.setUint8(25, 1);
    bd.setUint16(26, ViewportSnapshot.modeBracketedPaste, Endian.little);
    bd.setUint32(28, 48 * 10, Endian.little);
    env.bridge.snapshot = ViewportSnapshot(bytes);

    final vpKey = GlobalKey<TerminalViewportState>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{
            'text': 'echo hello\r\n\x1b[201~evil\nworld',
          };
        }
        return null;
      },
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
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

    // By default confirmMultilinePaste is false: multiline text pastes directly without a dialog.
    expect(env.ctrl.preferences.confirmMultilinePaste, isFalse);
    await vpKey.currentState!.pasteFromClipboard();
    await tester.pumpAndSettle();
    expect(find.text('确认粘贴'), findsNothing);
    expect(env.bridge.sentInputs, ['\x1b[200~echo hello\revil\rworld\x1b[201~']);

    // When confirmMultilinePaste is enabled in settings, multiline paste prompts first.
    env.bridge.sentInputs.clear();
    env.ctrl.preferences = env.ctrl.preferences.copyWith(confirmMultilinePaste: true);

    final cancelPaste = vpKey.currentState!.pasteFromClipboard();
    await tester.pumpAndSettle();
    expect(find.text('确认多行粘贴'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await cancelPaste;
    expect(env.bridge.sentInputs, isEmpty);

    final confirmPaste = vpKey.currentState!.pasteFromClipboard();
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认粘贴'));
    await tester.pumpAndSettle();
    await confirmPaste;
    expect(env.bridge.sentInputs, ['\x1b[200~echo hello\revil\rworld\x1b[201~']);
  });

  testWidgets('TerminalViewport requests scroll-to-bottom on text, space, enter, and IME preedit', (
    tester,
  ) async {
    final env = await _createSession();
    env.bridge.snapshot = _emptySnapshot(generation: 2, displayOffset: 12);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });

    final vpKey = GlobalKey<TerminalViewportState>();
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

    // 1. Printable text, Space, and Enter all pass scrollToBottom: true.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(env.bridge.sentInputs, ['a', ' ', '\r']);
    expect(
      env.bridge.sentInputPayloads.every((p) => p['scrollToBottom'] == true),
      isTrue,
    );

    // 2. Starting IME composition while scrolled up immediately requests scrollTerminal(toBottom: true).
    vpKey.currentState!.updateEditingValue(
      const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pump();
    expect(
      env.bridge.scrollPayloads.any((p) => p['toBottom'] == true),
      isTrue,
    );
  });

  testWidgets('TerminalViewport shows jump-to-bottom pill when scrolled up and paints wide CJK cursor cleanly', (
    tester,
  ) async {
    final env = await _createSession();
    final snap = _emptySnapshot(cols: 48, rows: 10, generation: 2, displayOffset: 18);
    // Place a wide CJK glyph ('中' = 0x4E2D) right at cursor (0, 0).
    final bd = ByteData.sublistView(snap.bytes);
    bd.setUint32(ViewportSnapshot.headerBytes, 0x4E2D, Endian.little);
    bd.setUint32(ViewportSnapshot.headerBytes + 4, 0xFFEFE9DA, Endian.little);
    bd.setUint32(ViewportSnapshot.headerBytes + 8, 0xFF080B0A, Endian.little);
    bd.setUint16(ViewportSnapshot.headerBytes + 12, ViewportSnapshot.flagWide, Endian.little);
    snap.rebind(snap.bytes.length);
    env.bridge.snapshot = snap;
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
    await tester.pumpAndSettle();

    expect(find.text(env.ctrl.strings.t('terminal.scrollToBottom')), findsOneWidget);
    expect(find.text('↑18'), findsOneWidget);

    await tester.tap(find.text(env.ctrl.strings.t('terminal.scrollToBottom')));
    await tester.pump();
    expect(env.bridge.scrollPayloads.any((p) => p['toBottom'] == true), isTrue);

    // Once snapshot reports displayOffset == 0, the floating pill hides.
    env.bridge.snapshot = _emptySnapshot(cols: 48, rows: 10, generation: 3, displayOffset: 0);
    env.pane.frameTick.value = 3;
    await tester.pumpAndSettle();
    expect(find.text(env.ctrl.strings.t('terminal.scrollToBottom')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tmux text clicks and drags stay local, status and wheel reach the remote', (tester) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeAltScreen | ViewportSnapshot.modeMouseReport |
          ViewportSnapshot.modeMouseSgr | ViewportSnapshot.modeMouseDrag,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    final snap = env.bridge.snapshot!;
    final data = ByteData.sublistView(snap.bytes);
    const status = '[demo] 0:bash*';
    for (var i = 0; i < status.length; i++) {
      final cell = (snap.rows - 1) * snap.cols + i;
      data.setUint32(ViewportSnapshot.headerBytes + cell * ViewportSnapshot.cellBytes,
          status.codeUnitAt(i), Endian.little);
    }
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    await tester.tapAt(origin, kind: PointerDeviceKind.mouse);
    await tester.pump();
    final drag = await tester.startGesture(origin + const Offset(0, 36), kind: PointerDeviceKind.mouse);
    await drag.moveBy(const Offset(80, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(env.bridge.sentByteInputs, isEmpty);
    expect(env.bridge.methods, contains('setTerminalSelection'));

    await tester.sendEventToBinding(PointerScrollEvent(
      position: origin, scrollDelta: const Offset(0, -20),
    ));
    await tester.pump();
    await tester.tapAt(origin + const Offset(0, 240), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(env.bridge.sentByteInputs.map(ascii.decode),
        ['\x1b[<64;1;1M', '\x1b[<0;1;10M', '\x1b[<0;1;10m']);
  });

  testWidgets('tmux mouse override forwards full drags and Shift still selects locally', (tester) async {
    final env = await _createSession(modeFlags: ViewportSnapshot.modeAltScreen |
        ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr | ViewportSnapshot.modeMouseDrag);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    env.pane.tmuxDestination = const TmuxDestination('demo', null);
    await _pumpMouseViewport(tester, env, forwardTmuxClicks: true);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));
    Future<void> drag() async {
      await tester.sendEventToBinding(mouse.down(origin));
      await tester.sendEventToBinding(mouse.move(origin + const Offset(80, 0)));
      await tester.sendEventToBinding(mouse.up());
      await tester.pumpAndSettle();
    }
    await drag();
    expect(env.bridge.sentByteInputs.map(ascii.decode), [
      '\x1b[<0;1;1M', startsWith('\x1b[<32;'), endsWith('m'),
    ]);
    env.bridge.sentByteInputs.clear();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await drag();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(env.bridge.sentByteInputs, isEmpty);
    expect(env.bridge.methods, contains('setTerminalSelection'));
  });

  testWidgets('explicit tmux attachment with no status line releases mouse routing on detach', (tester) async {
    const reporting = ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr;
    final env = await _createSession(modeFlags: reporting | ViewportSnapshot.modeAltScreen);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    env.pane.tmuxDestination = const TmuxDestination('demo', null);
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    await tester.tapAt(origin, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(env.bridge.sentByteInputs, isEmpty);
    env.bridge.snapshot = _emptySnapshot(generation: 2);
    env.pane.frameTick.value++;
    await tester.pumpAndSettle();
    expect(env.pane.tmuxAttached, isFalse);
    env.bridge.snapshot = _emptySnapshot(generation: 3, modeFlags: reporting | ViewportSnapshot.modeAltScreen);
    env.pane.frameTick.value++;
    await tester.pumpAndSettle();
    await tester.tapAt(origin, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<0;1;1M', '\x1b[<0;1;1m']);
  });

  testWidgets('tmux SGR wheel and modifiers are sent to SSH instead of local scrollback', (tester) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 20)));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 20)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendEventToBinding(mouse.scroll(const Offset(-20, 0)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(20, 0)));
    await tester.pump();

    expect(env.bridge.sentByteInputs.map(ascii.decode), [
      '\x1b[<64;1;1M',
      '\x1b[<65;1;1M',
      '\x1b[<80;1;1M',
      '\x1b[<73;1;1M',
      '\x1b[<66;1;1M',
      '\x1b[<67;1;1M',
    ]);
    expect(env.bridge.scrollPayloads, isEmpty);
    expect(env.bridge.sentInputPayloads.every((p) => p['scrollToBottom'] == false), isTrue);
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets('ordinary wheel preserves local directions and ignores horizontal or zero deltas', (tester) async {
    final env = await _createSession();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 20)));
    await tester.sendEventToBinding(mouse.scroll(Offset.zero));
    await tester.sendEventToBinding(mouse.scroll(const Offset(20, 0)));
    await tester.pump();

    expect(env.bridge.scrollPayloads.map((p) => p['deltaLines']), [3, -3]);
    expect(env.bridge.sentInputs, isEmpty);
    expect(env.bridge.sentByteInputs, isEmpty);
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets('alternate screen wheel uses application cursor arrow keys', (tester) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeAltScreen |
          ViewportSnapshot.modeAlternateScroll |
          ViewportSnapshot.modeAppCursor,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 20)));
    await tester.pump();

    expect(env.bridge.sentInputs, ['\x1bOA' * 3, '\x1bOB' * 3]);
    expect(env.bridge.scrollPayloads, isEmpty);
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets('mouse press drag and release bypass local selection', (tester) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeMouseReport |
          ViewportSnapshot.modeMouseSgr |
          ViewportSnapshot.modeMouseDrag,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));
    env.bridge.methods.clear();

    await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
    await tester.sendEventToBinding(mouse.move(origin));
    await tester.pump();
    expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<0;1;1M']);

    await tester.sendEventToBinding(mouse.move(origin + const Offset(120, 0)));
    await tester.sendEventToBinding(mouse.up());
    await tester.pumpAndSettle();

    final sequences = env.bridge.sentByteInputs.map(ascii.decode).toList();
    expect(sequences, hasLength(3));
    expect(sequences[1], matches(RegExp(r'^\x1b\[<32;\d+;1M$')));
    expect(sequences[2], matches(RegExp(r'^\x1b\[<0;\d+;1m$')));
    expect(env.bridge.methods, isNot(contains('setTerminalSelection')));
    expect(env.bridge.methods, isNot(contains('clearTerminalSelection')));
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets('1003 reports deduplicated hover motion while 1000 ignores it', (tester) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeMouseReport |
          ViewportSnapshot.modeMouseSgr |
          ViewportSnapshot.modeMouseMotion,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    await tester.sendEventToBinding(mouse.hover(origin));
    await tester.sendEventToBinding(mouse.hover(origin));
    await tester.sendEventToBinding(mouse.hover(origin + const Offset(120, 0)));
    await tester.pump();
    expect(env.bridge.sentByteInputs, hasLength(2));
    expect(ascii.decode(env.bridge.sentByteInputs.first), '\x1b[<35;1;1M');
    await tester.sendEventToBinding(mouse.removePointer());

    env.bridge.snapshot = _emptySnapshot(
      generation: 2,
      modeFlags: ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
    );
    env.pane.frameTick.value = 2;
    await tester.pump();
    env.bridge.sentByteInputs.clear();
    final clickOnlyMouse = TestPointer(2, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(clickOnlyMouse.addPointer(location: origin));
    await tester.sendEventToBinding(clickOnlyMouse.hover(origin + const Offset(80, 0)));
    await tester.pump();
    expect(env.bridge.sentByteInputs, isEmpty);
    await tester.sendEventToBinding(clickOnlyMouse.removePointer());
  });

  testWidgets('mouse reporting preserves right click and Shift local bypass', (tester) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
    );
    var contextMenuRequests = 0;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env, onSecondaryTapDown: (_) => contextMenuRequests++);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    await tester.sendEventToBinding(mouse.down(origin, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(mouse.up());
    await tester.pumpAndSettle();
    expect(contextMenuRequests, 0);
    expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<2;1;1M', '\x1b[<2;1;1m']);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
    await tester.sendEventToBinding(mouse.down(origin, buttons: kSecondaryMouseButton));
    await tester.sendEventToBinding(mouse.up());
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();

    expect(contextMenuRequests, 1);
    expect(env.bridge.sentByteInputs, hasLength(2));
    expect(env.bridge.scrollPayloads.map((p) => p['deltaLines']), [3]);
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets(
    'tmux long-press left click, mid-drag Shift, and side buttons do not leak local gestures',
    (tester) async {
      final env = await _createSession(
        modeFlags: ViewportSnapshot.modeMouseReport |
            ViewportSnapshot.modeMouseSgr |
            ViewportSnapshot.modeMouseDrag,
      );
      var contextMenuRequests = 0;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        env.ctrl.dispose();
      });
      await _pumpMouseViewport(tester, env, onSecondaryTapDown: (_) => contextMenuRequests++);
      final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.addPointer(location: origin));
      env.bridge.methods.clear();

      // 1. Holding primary button > 500ms must NOT fire onLongPressStart context menu.
      await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
      await tester.pump(const Duration(milliseconds: 650));
      await tester.sendEventToBinding(mouse.up());
      await tester.pumpAndSettle();
      expect(contextMenuRequests, 0);
      expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<0;1;1M', '\x1b[<0;1;1m']);

      // 2. Pressing Shift mid-drag must NOT start local selection while remote drag is active.
      env.bridge.sentByteInputs.clear();
      env.bridge.methods.clear();
      await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
      await tester.sendEventToBinding(mouse.move(origin + const Offset(40, 0)));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendEventToBinding(mouse.move(origin + const Offset(120, 0)));
      await tester.sendEventToBinding(mouse.up());
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(env.bridge.methods, isNot(contains('setTerminalSelection')));
      expect(ascii.decode(env.bridge.sentByteInputs.last), matches(RegExp(r'^\x1b\[<0;\d+;1m$')));

      // 3. Mouse side button click must not leave _reportedMouseGesture wedged.
      await tester.sendEventToBinding(mouse.down(origin, buttons: kBackMouseButton));
      await tester.sendEventToBinding(mouse.up());
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendEventToBinding(mouse.down(origin, buttons: kSecondaryMouseButton));
      await tester.sendEventToBinding(mouse.up());
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(contextMenuRequests, 1);

      await tester.sendEventToBinding(mouse.removePointer());
    },
  );

  testWidgets('MouseRegion cursor updates automatically when mouseReport toggles on and off', (
    tester,
  ) async {
    final env = await _createSession(modeFlags: 0);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);

    MouseRegion viewportRegion() => tester.widget<MouseRegion>(
          find.descendant(
            of: find.byType(TerminalViewport),
            matching: find.byType(MouseRegion),
          ).first,
        );

    expect(viewportRegion().cursor, SystemMouseCursors.text);

    env.bridge.snapshot = _emptySnapshot(
      generation: 2,
      modeFlags: ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
    );
    env.pane.frameTick.value = 2;
    await tester.pump();
    await tester.pump();
    expect(viewportRegion().cursor, SystemMouseCursors.basic);

    env.bridge.snapshot = _emptySnapshot(generation: 3, modeFlags: 0);
    env.pane.frameTick.value = 3;
    await tester.pump();
    await tester.pump();
    expect(viewportRegion().cursor, SystemMouseCursors.text);
  });

  testWidgets('Shift+scroll bypasses alternateScroll arrow injection on altScreen (tmux)', (
    tester,
  ) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeAltScreen |
          ViewportSnapshot.modeAlternateScroll |
          ViewportSnapshot.modeAppCursor |
          ViewportSnapshot.modeMouseReport |
          ViewportSnapshot.modeMouseSgr,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();

    expect(env.bridge.sentInputs, isEmpty);
    expect(env.bridge.sentByteInputs, isEmpty);
    expect(env.bridge.scrollPayloads.map((p) => p['deltaLines']), [3]);
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets('smooth wheel sub-pixel deltas accumulate and trackpad panZoom scrolls tmux', (
    tester,
  ) async {
    final env = await _createSession(
      modeFlags: ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      env.ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);
    final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: origin));

    // Five tiny smooth wheel ticks (-4px each = -20px) emit exactly one wheel event, not five.
    for (var i = 0; i < 4; i++) {
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -4)));
    }
    await tester.pump();
    expect(env.bridge.sentByteInputs, isEmpty);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -4)));
    await tester.pump();
    expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<64;1;1M']);
    await tester.sendEventToBinding(mouse.removePointer());

    // Trackpad two-finger panZoom scrolling sends wheel events to tmux as well.
    env.bridge.sentByteInputs.clear();
    final trackpad = TestPointer(2, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(trackpad.panZoomStart(origin));
    await tester.sendEventToBinding(trackpad.panZoomUpdate(origin, pan: const Offset(0, 28)));
    await tester.sendEventToBinding(trackpad.panZoomEnd());
    await tester.pump();
    expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<64;1;1M']);
  });

  testWidgets('link hover preview is suppressed under mouseReport until Shift is held', (
    tester,
  ) async {
    ViewportSnapshot urlSnapshot(int modeFlags, int gen) {
      const cols = 48;
      const rows = 10;
      final bytes = Uint8List(ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes);
      final bd = ByteData.sublistView(bytes);
      bd.setUint64(0, gen, Endian.little);
      bd.setUint16(8, cols, Endian.little);
      bd.setUint16(10, rows, Endian.little);
      bd.setUint16(26, modeFlags, Endian.little);
      bd.setUint32(28, cols * rows, Endian.little);
      const url = 'https://example.com';
      for (var c = 0; c < url.length; c++) {
        final off = ViewportSnapshot.headerBytes + c * ViewportSnapshot.cellBytes;
        bd.setUint32(off, url.codeUnitAt(c), Endian.little);
      }
      return ViewportSnapshot(bytes);
    }

    final bridge = _InputTestBridge()
      ..snapshot = urlSnapshot(
        ViewportSnapshot.modeMouseReport | ViewportSnapshot.modeMouseSgr,
        1,
      );
    final ctrl = WorkbenchController(bridge);
    await ctrl.openQuickConnect(username: 'dev', address: 'example.test');
    final pane = ctrl.activeTab!.panes.single;
    bridge.sentInputs.clear();
    bridge.sentByteInputs.clear();
    final env = (ctrl: ctrl, pane: pane, bridge: bridge);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ctrl.dispose();
    });
    await _pumpMouseViewport(tester, env);

    final urlPos = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(28, 12);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.addPointer(location: urlPos));
    await tester.sendEventToBinding(mouse.hover(urlPos));
    await tester.pump();

    expect(find.text('https://example.com'), findsNothing);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(find.text('https://example.com'), findsOneWidget);
    expect(find.textContaining('Shift + '), findsOneWidget);

    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(find.text('https://example.com'), findsNothing);
    await tester.sendEventToBinding(mouse.removePointer());
  });

  testWidgets(
    'tmux Shift-selection dismiss click clears highlight without forwarding click to tmux',
    (tester) async {
      final modeFlags = ViewportSnapshot.modeMouseReport |
          ViewportSnapshot.modeMouseSgr |
          ViewportSnapshot.modeMouseDrag |
          ViewportSnapshot.modeMouseMotion;
      final env = await _createSession(modeFlags: modeFlags);
      var contextMenuRequests = 0;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        env.ctrl.dispose();
      });
      await _pumpMouseViewport(tester, env, onSecondaryTapDown: (_) => contextMenuRequests++);

      final origin = tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(8, 6);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.addPointer(location: origin));
      env.bridge.methods.clear();
      env.bridge.sentByteInputs.clear();

      // 1. Shift + drag creates a local selection without sending mouse events to tmux.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
      await tester.sendEventToBinding(mouse.move(origin + const Offset(60, 0)));
      await tester.sendEventToBinding(mouse.up());
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();

      expect(env.bridge.methods, contains('setTerminalSelection'));
      expect(env.bridge.sentByteInputs, isEmpty);

      // Simulate Rust snapshot reflecting active selection.
      env.bridge.snapshot = _emptySnapshot(
        generation: 2,
        modeFlags: modeFlags | ViewportSnapshot.modeHasSelection,
      );
      env.pane.frameTick.value = 2;
      await tester.pump();
      await tester.pump();

      // 2. Right-click while local selection is active (without Shift) opens local context menu
      //    and does NOT forward right-click to tmux.
      await tester.sendEventToBinding(mouse.down(origin, buttons: kSecondaryMouseButton));
      await tester.sendEventToBinding(mouse.up());
      await tester.pumpAndSettle();
      expect(contextMenuRequests, 1);
      expect(env.bridge.sentByteInputs, isEmpty);

      // 3. First left-click (even with slight jitter before release) clears the local selection
      //    and is absorbed without sending press/move/release to tmux (stays in copy-mode).
      env.bridge.methods.clear();
      await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
      await tester.sendEventToBinding(mouse.move(origin + const Offset(18, 0)));
      await tester.sendEventToBinding(mouse.up());
      await tester.pumpAndSettle();
      expect(env.bridge.methods, contains('clearTerminalSelection'));
      expect(env.bridge.sentByteInputs, isEmpty);

      // Snapshot reflects selection cleared.
      env.bridge.snapshot = _emptySnapshot(generation: 3, modeFlags: modeFlags);
      env.pane.frameTick.value = 3;
      await tester.pump();
      await tester.pump();

      // 4. Subsequent left-click forwards normally to tmux.
      env.bridge.methods.clear();
      await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
      await tester.sendEventToBinding(mouse.up());
      await tester.pumpAndSettle();
      expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<0;1;1M', '\x1b[<0;1;1m']);
      expect(env.bridge.methods, isNot(contains('clearTerminalSelection')));

      // 5. Wheel scroll while local selection is active (e.g. from selectAllTerminal) clears
      //    the stale local selection AND forwards wheel event to tmux.
      env.bridge.snapshot = _emptySnapshot(
        generation: 4,
        modeFlags: modeFlags | ViewportSnapshot.modeHasSelection,
      );
      env.pane.frameTick.value = 4;
      await tester.pump();
      await tester.pump();

      env.bridge.methods.clear();
      env.bridge.sentByteInputs.clear();
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -20)));
      await tester.pumpAndSettle();
      expect(env.bridge.methods, contains('clearTerminalSelection'));
      expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<64;1;1M']);

      // 6. External selection clear in snapshot (e.g. reset/resize) clears local tracking so
      //    the next click forwards directly to tmux.
      env.bridge.snapshot = _emptySnapshot(
        generation: 5,
        modeFlags: modeFlags | ViewportSnapshot.modeHasSelection,
      );
      env.pane.frameTick.value = 5;
      await tester.pump();
      await tester.pump();
      env.bridge.snapshot = _emptySnapshot(generation: 6, modeFlags: modeFlags);
      env.pane.frameTick.value = 6;
      await tester.pump();
      await tester.pump();

      env.bridge.sentByteInputs.clear();
      await tester.sendEventToBinding(mouse.down(origin, buttons: kPrimaryMouseButton));
      await tester.sendEventToBinding(mouse.up());
      await tester.pumpAndSettle();
      expect(env.bridge.sentByteInputs.map(ascii.decode), ['\x1b[<0;1;1M', '\x1b[<0;1;1m']);

      await tester.sendEventToBinding(mouse.removePointer());
    },
  );
}

/// Mirrors Flutter Windows engine's `TextInputModel` + `TextInputPlugin` state machine
/// so tests catch any `setEditingState` call that resets `composing_ = false` mid-IME.
class _FakeWindowsTextInputPlugin {
  String _text = '';
  int _selStart = 0;
  int _selEnd = 0;
  int _compStart = 0;
  int _compEnd = 0;
  bool composing = false;
  int setEditingStateCalls = 0;

  Future<dynamic> handleMethodCall(MethodCall call) async {
    if (call.method == 'TextInput.setEditingState') {
      setEditingStateCalls++;
      final args = Map<String, dynamic>.from(call.arguments as Map);
      final text = args['text'] as String;
      var selBase = args['selectionBase'] as int;
      var selExtent = args['selectionExtent'] as int;
      if (selBase == -1 && selExtent == -1) {
        selBase = selExtent = 0;
      }
      var compBase = args['composingBase'] as int;
      var compExtent = args['composingExtent'] as int;
      if (compBase == -1 && compExtent == -1) {
        compBase = compExtent = 0;
      }
      // Mirrors TextInputModel::SetText (text_input_model.cc:33-48).
      _text = text;
      _selStart = selBase <= selExtent ? selBase : selExtent;
      _selEnd = selBase <= selExtent ? selExtent : selBase;
      _compStart = compBase <= compExtent ? compBase : compExtent;
      _compEnd = compBase <= compExtent ? compExtent : compBase;
      composing = _compStart != _compEnd;
    } else if (call.method == 'TextInput.setClient' || call.method == 'TextInput.clearClient') {
      _text = '';
      _selStart = _selEnd = 0;
      _compStart = _compEnd = 0;
      composing = false;
    }
    return null;
  }

  TextEditingValue _snapshotValue() {
    return TextEditingValue(
      text: _text,
      selection: TextSelection(baseOffset: _selStart, extentOffset: _selEnd),
      composing: composing ? TextRange(start: _compStart, end: _compEnd) : TextRange.empty,
    );
  }

  void _addText(String text) {
    if (_selStart != _selEnd) {
      _text = _text.replaceRange(_selStart, _selEnd, '');
      _selEnd = _selStart;
      if (composing) {
        _compStart = _selStart;
        _compEnd = _selStart;
      }
    }
    if (composing) {
      _text = _text.replaceRange(_compStart, _compEnd, '');
      _selStart = _selEnd = _compStart;
      _compEnd = _compStart + text.length;
    }
    final pos = _selStart;
    _text = _text.replaceRange(pos, pos, text);
    _selStart = _selEnd = pos + text.length;
  }

  void _updateComposingText(String text, int cursorPos) {
    _selStart = _selStart.clamp(0, _text.length);
    _selEnd = _selEnd.clamp(0, _text.length);
    _compStart = _compStart.clamp(0, _text.length);
    _compEnd = _compEnd.clamp(0, _text.length);
    if (text.isEmpty && _compStart == _compEnd) return;
    final delStart = _compStart == _compEnd ? _selStart : _compStart;
    final delEnd = _compStart == _compEnd ? _selEnd : _compEnd;
    _text = _text.replaceRange(delStart, delEnd, text);
    _compEnd = _compStart + text.length;
    final clampedCursor = cursorPos.clamp(0, text.length);
    _selStart = _selEnd = _compStart + clampedCursor;
  }

  void composeBegin(TerminalViewportState client) {
    composing = true;
    _compStart = _compEnd = _selStart;
    client.updateEditingValue(_snapshotValue());
  }

  void composeChange(TerminalViewportState client, String text, int cursorPos) {
    _addText(text);
    _updateComposingText(text, cursorPos);
    client.updateEditingValue(_snapshotValue());
  }

  void composeCommit() {
    if (_compStart == _compEnd) return;
    _compStart = _compEnd;
    _selStart = _selEnd = _compEnd;
  }

  void composeEnd(TerminalViewportState client) {
    composeCommit();
    composing = false;
    _compStart = _compEnd = 0;
    client.updateEditingValue(_snapshotValue());
  }

  void textHook(TerminalViewportState client, String text) {
    _addText(text);
    client.updateEditingValue(_snapshotValue());
  }
}
