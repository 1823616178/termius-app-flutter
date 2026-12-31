import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/main.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/models/typography_preferences.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/terminal_pane.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';
import 'package:graphite_orbit/widgets/workspace_drag.dart';

class _AuditBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];
  final List<String> sentInputs = [];
  String extractedText = '';
  ViewportSnapshot? snapshot;
  bool wordSelectSucceeds = true;
  Future<dynamic> Function(String method, Map<String, dynamic> payload)? onInvoke;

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
    final copy = Map<String, dynamic>.from(payload);
    calls.add((method, copy));
    if (onInvoke != null) {
      return onInvoke!(method, copy);
    }
    if (method == 'extractSelection') {
      return {'text': extractedText};
    }
    if (method == 'selectTerminalWord') {
      return {'selected': wordSelectSucceeds};
    }
    if (method == 'extendTerminalSelection') {
      return {'selected': true};
    }
    if (method == 'sendTerminalInput') {
      sentInputs.add(payload['data'] as String? ?? '');
    }
    if (method == 'openSshSession') {
      return {'id': payload['sessionId']};
    }
    if (method == 'listHosts' ||
        method == 'listGroups' ||
        method == 'listKnownHosts') {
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

ViewportSnapshot _makeSnapshot({
  List<String> lines = const ['hello orbit world', 'second line here'],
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
  for (var r = 0; r < rows; r++) {
    final line = r < lines.length ? lines[r] : '';
    for (var c = 0; c < cols; c++) {
      final cp = c < line.length ? line.codeUnitAt(c) : 0x20;
      final off = ViewportSnapshot.headerBytes +
          (r * cols + c) * ViewportSnapshot.cellBytes;
      bd.setUint32(off, cp, Endian.little);
      bd.setUint32(off + 4, 0xFFEFE9DA, Endian.little);
      bd.setUint32(off + 8, 0xFF080B0A, Endian.little);
      bd.setUint16(off + 12, 0, Endian.little);
    }
  }
  return ViewportSnapshot(bytes);
}

void main() {
  group('Keyboard copy & selection reliability audit', () {
    late List<String> clipboardWrites;
    int clipboardReadCalls = 0;

    setUp(() {
      clipboardWrites = [];
      clipboardReadCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              clipboardWrites.add(args['text'] as String? ?? '');
            } else if (call.method == 'Clipboard.getData') {
              clipboardReadCalls++;
              return <String, dynamic>{
                'text': clipboardWrites.isEmpty ? '' : clipboardWrites.last,
              };
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    testWidgets(
      'Holding Ctrl+C (KeyRepeatEvent) after copying selection never sends accidental SIGINT',
      (tester) async {
        final bridge = _AuditBridge()
          ..extractedText = 'copied_once'
          ..snapshot = _makeSnapshot();
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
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

        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(20, 14);
        final drag = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
        await drag.moveTo(origin + const Offset(80, 0));
        await drag.up();
        await tester.pumpAndSettle();

        // Hold Ctrl+C down and emit repeat events while still held.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.pumpAndSettle();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
        await tester.pumpAndSettle();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['copied_once']);
        expect(bridge.sentInputs, isEmpty);

        // Next fresh Ctrl+C sends SIGINT normally.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(bridge.sentInputs, ['\x03']);
      },
    );

    testWidgets(
      'selectToCopy auto-copied selection lets subsequent Ctrl+C send SIGINT immediately',
      (tester) async {
        final bridge = _AuditBridge()
          ..extractedText = 'auto_copied_text'
          ..snapshot = _makeSnapshot();
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: true);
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

        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(20, 14);
        final drag = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
        await drag.moveTo(origin + const Offset(90, 0));
        await drag.up();
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['auto_copied_text']);

        // Pressing Ctrl+C after auto-copy must send SIGINT, not copy a second time.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['auto_copied_text']);
        expect(bridge.sentInputs, ['\x03']);
      },
    );

    testWidgets(
      'Tiny 3px click jitter within one cell does not create selection or overwrite clipboard',
      (tester) async {
        final bridge = _AuditBridge()
          ..extractedText = 'h'
          ..snapshot = _makeSnapshot();
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: true);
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

        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(20, 14);
        final jitter = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
        await jitter.moveTo(origin + const Offset(3, 0));
        await jitter.up();
        await tester.pumpAndSettle();

        expect(bridge.calls.any((c) => c.$1 == 'setTerminalSelection'), isFalse);
        expect(clipboardWrites, isEmpty);
      },
    );

    test(
      'Selection queue preserves order across setSelection -> clearSelection -> setSelection and serializes extractSelection before sendInput(clearSelection: true)',
      () async {
        final order = <String>[];
        final firstSetGate = Completer<void>();
        final extractGate = Completer<void>();
        var setCalls = 0;

        final bridge = _AuditBridge()
          ..onInvoke = (method, payload) async {
            if (method == 'setTerminalSelection') {
              setCalls++;
              final tag = 'set#$setCalls(${payload['endCol']})';
              order.add('$tag:start');
              if (setCalls == 1) {
                await firstSetGate.future;
              }
              order.add('$tag:end');
              return const <String, dynamic>{};
            }
            if (method == 'clearTerminalSelection') {
              order.add('clear');
              return const <String, dynamic>{};
            }
            if (method == 'extractSelection') {
              order.add('extract:start');
              await extractGate.future;
              order.add('extract:end');
              return {'text': 'serialized_text'};
            }
            if (method == 'sendTerminalInput') {
              order.add('input(${payload['data']})');
              return const <String, dynamic>{};
            }
            return const <String, dynamic>{};
          };

        final controller = WorkbenchController(bridge);
        addTearDown(controller.dispose);
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        final pane = controller.activeTab!.panes.single..state = 'running';
        final sid = pane.sessionId;

        // Enqueue set#1 and let it enter flight (blocked on firstSetGate), then enqueue clear + set#2.
        final f1 = controller.setSelection(sid, 0, 0, 0, 5);
        await Future<void>.delayed(Duration.zero);
        final fClear = controller.clearSelection(sid);
        final f2 = controller.setSelection(sid, 1, 0, 1, 8);
        firstSetGate.complete();
        await Future.wait([f1, fClear, f2]);

        expect(order, [
          'set#1(5):start',
          'set#1(5):end',
          'clear',
          'set#2(8):start',
          'set#2(8):end',
        ]);

        // Enqueue extractSelection (blocked) followed immediately by sendInput(clearSelection: true).
        order.clear();
        final fExtract = controller.extractSelection(sid);
        final fInput = controller.sendInput(sid, 'x', clearSelection: true);
        await Future<void>.delayed(Duration.zero);
        expect(order, ['extract:start']);
        extractGate.complete();
        expect(await fExtract, 'serialized_text');
        await fInput;
        expect(order, ['extract:start', 'extract:end', 'input(x)']);
      },
    );

    test(
      'Errored pane can still extract selection, and copyText retries transient failures and uses i18n notices',
      () async {
        final bridge = _AuditBridge()..extractedText = 'disconnect_error_log';
        var attempts = 0;
        final writes = <String>[];
        final controller = WorkbenchController(bridge)
          ..clipboardWriter = (text) async {
            attempts++;
            if (attempts == 1) {
              throw PlatformException(code: 'CLIPBOARD_LOCKED');
            }
            writes.add(text);
          };
        addTearDown(controller.dispose);
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        final pane = controller.activeTab!.panes.single..state = 'error';

        expect(await controller.extractSelection(pane.sessionId), 'disconnect_error_log');

        // Transient failure on attempt 1 succeeds on retry.
        controller.preferences = controller.preferences.copyWith(locale: 'en-US');
        final ok = await controller.copyText(
          'hello',
          notice: controller.strings.copiedCharsNotice(5),
        );
        expect(ok, isTrue);
        expect(attempts, 2);
        expect(writes, ['hello']);
        expect(controller.noticeMessage, 'Copied 5 characters');

        // Permanent failure reports failure notice instead of throwing.
        controller.clipboardWriter = (_) async {
          throw PlatformException(code: 'ACCESS_DENIED');
        };
        final failed = await controller.copyText('fail');
        expect(failed, isFalse);
        expect(controller.noticeMessage, 'Failed to write to clipboard');
      },
    );

    testWidgets(
      'Empty local selection does not fall back to copying stale pending OSC 52, while Ctrl+Shift+A selects all and Shift+Click / edge auto-scroll extend selection',
      (tester) async {
        final bridge = _AuditBridge()
          ..extractedText = ''
          ..snapshot = _makeSnapshot();
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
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
                height: 220,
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

        // Buffer an OSC 52 payload in manual mode.
        pane.pendingOsc52Text.value = 'stale_tmux_osc52';
        await tester.pump();

        // Drag over empty region (extractSelection returns '') and press Ctrl+Shift+C.
        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(20, 14);
        final drag = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
        await drag.moveTo(origin + const Offset(60, 0));
        await drag.up();
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, isEmpty);
        expect(pane.pendingOsc52Text.value, 'stale_tmux_osc52');

        // Shift+Click extends existing local selection.
        bridge.calls.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.tapAt(origin + const Offset(140, 18), kind: PointerDeviceKind.mouse);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(bridge.calls.any((c) => c.$1 == 'extendTerminalSelection'), isTrue);

        // Ctrl+Shift+A selects all and marks local selection active so Ctrl+C copies immediately.
        bridge.calls.clear();
        bridge.extractedText = 'all_terminal_text';
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(bridge.calls.any((c) => c.$1 == 'selectAllTerminal'), isTrue);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(clipboardWrites, ['all_terminal_text']);

        // Dragging above viewport top triggers edge auto-scroll + extendTerminalSelection.
        bridge.calls.clear();
        final edgeDrag = await tester.startGesture(
          origin + const Offset(0, 40),
          kind: PointerDeviceKind.mouse,
        );
        await edgeDrag.moveTo(origin + const Offset(40, -30));
        await tester.pump(const Duration(milliseconds: 120));
        await edgeDrag.up();
        await tester.pumpAndSettle();
        expect(bridge.calls.any((c) => c.$1 == 'scrollTerminal'), isTrue);
        expect(bridge.calls.any((c) => c.$1 == 'extendTerminalSelection'), isTrue);
      },
    );

    testWidgets(
      'Split pane right-click focuses target pane so Select All + Ctrl+C copies from that pane',
      (tester) async {
        final bridge = _AuditBridge()
          ..snapshot = _makeSnapshot()
          ..onInvoke = (method, payload) async {
            if (method == 'extractSelection') {
              return {'text': 'text_of_${payload['sessionId']}'};
            }
            if (method == 'openSshSession') {
              return {'id': payload['sessionId']};
            }
            return const <String, dynamic>{};
          };
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: false);
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        final tab = controller.activeTab!;
        final paneA = tab.panes.single..state = 'running';
        final paneB = TerminalPaneState(
          paneId: 'pane-b',
          sessionId: 'sess-b',
          title: 'srv-b',
          address: '127.0.0.2',
          port: 22,
          username: 'dev',
        )..state = 'running';
        tab.panes.add(paneB);
        tab.focusedPaneId = paneA.paneId;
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
                width: 960,
                height: 460,
                child: ListenableBuilder(
                  listenable: controller,
                  builder: (_, _) => Row(
                    children: [
                      Expanded(
                        child: TerminalPaneWidget(
                          controller: controller,
                          drag: drag,
                          tab: tab,
                          pane: paneA,
                          focused: tab.focusedPaneId == paneA.paneId,
                          canClosePane: true,
                          showExtraKeysBar: false,
                        ),
                      ),
                      Expanded(
                        child: TerminalPaneWidget(
                          controller: controller,
                          drag: drag,
                          tab: tab,
                          pane: paneB,
                          focused: tab.focusedPaneId == paneB.paneId,
                          canClosePane: true,
                          showExtraKeysBar: false,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Right-click unfocused pane B -> Select All -> Ctrl+C must copy from pane B.
        final paneBCenter = tester.getCenter(find.byType(TerminalViewport).last);
        await tester.tapAt(paneBCenter, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(tab.focusedPaneId, paneB.paneId);

        await tester.tap(find.text('全选'));
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(clipboardWrites, ['text_of_sess-b']);
      },
    );

    testWidgets(
      'Triple-click in selectToCopy replaces transient word history entry, and touchSelectMode accepts short 12px drags',
      (tester) async {
        final bridge = _AuditBridge()..snapshot = _makeSnapshot();
        var extractStep = 0;
        bridge.onInvoke = (method, payload) async {
          if (method == 'extractSelection') {
            extractStep++;
            return {
              'text': extractStep == 1 ? 'orbit' : 'hello orbit world',
            };
          }
          if (method == 'selectTerminalWord') return {'selected': true};
          return const <String, dynamic>{};
        };

        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(copyOnSelect: true);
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
                width: 500,
                height: 300,
                child: TerminalViewport(
                  controller: controller,
                  pane: pane,
                  focused: true,
                  touchSelectMode: true,
                  onRequestFocus: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final origin =
            tester.getTopLeft(find.byType(TerminalViewport)) + const Offset(60, 14);
        await tester.tapAt(origin, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(origin, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(origin, kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();

        expect(controller.clipboardHistory.map((e) => e.text).toList(), [
          'hello orbit world',
        ]);

        // Short 12px finger drag in touchSelectMode selects (previously swallowed by 36px touch slop).
        bridge.calls.clear();
        final shortTouch = await tester.startGesture(
          origin + const Offset(0, 20),
          kind: PointerDeviceKind.touch,
        );
        await shortTouch.moveBy(const Offset(12, 0));
        await shortTouch.up();
        await tester.pumpAndSettle();
        expect(bridge.calls.any((c) => c.$1 == 'setTerminalSelection'), isTrue);
      },
    );

    testWidgets(
      'Panel copyOnSelect does not overwrite clipboard on subsequent clicks, and terminal Ctrl+C SIGINT does not trigger OS clipboard sync',
      (tester) async {
        final tempDir = Directory.systemTemp.createTempSync('orbit-copy-audit-');
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });
        const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProvider, (call) async => tempDir.path);
        addTearDown(
          () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathProvider, null),
        );

        await tester.binding.setSurfaceSize(const Size(1280, 760));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final bridge = _AuditBridge()..snapshot = _makeSnapshot();
        final controller = WorkbenchController(bridge)
          ..preferences = const AppPreferencesModel(
            panelTypography: PanelTypography(copyOnSelect: true),
          );

        await tester.pumpWidget(GraphiteOrbitApp(controller: controller));
        await tester.pumpAndSettle();

        // Open a terminal and verify Ctrl+C SIGINT doesn't trigger OS Clipboard.getData sync.
        await controller.openQuickConnect(username: 'dev', address: '127.0.0.1');
        controller.focusedPane!.state = 'running';
        await tester.pumpAndSettle();

        clipboardReadCalls = 0;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump(const Duration(milliseconds: 250));
        expect(bridge.sentInputs, ['\x03']);
        expect(clipboardReadCalls, 0);

        // Copy something explicitly after selecting real panel text; clicking elsewhere must NOT overwrite clipboard.
        final statusLabel = find.text('运行中');
        if (statusLabel.evaluate().isNotEmpty) {
          final pos = tester.getTopLeft(statusLabel.first);
          final panelDrag = await tester.startGesture(pos, kind: PointerDeviceKind.mouse);
          await panelDrag.moveTo(pos + const Offset(40, 0));
          await panelDrag.up();
          await tester.pumpAndSettle();
        }
        clipboardWrites.clear();
        await controller.copyText('explicit_payload');
        expect(clipboardWrites, ['explicit_payload']);

        final vpCenter = tester.getCenter(find.byType(TerminalViewport));
        await tester.tapAt(vpCenter, kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
        expect(clipboardWrites, ['explicit_payload']);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'tmux local selectable surface displays I-beam text cursor instead of arrow cursor',
      (tester) async {
        final modeFlags = ViewportSnapshot.modeAltScreen |
            ViewportSnapshot.modeMouseReport |
            ViewportSnapshot.modeMouseSgr |
            ViewportSnapshot.modeMouseDrag;
        final bridge = _AuditBridge()
          ..snapshot = _makeSnapshot(
            modeFlags: modeFlags,
            lines: [
              'shell output line',
              '',
              '',
              '',
              '',
              '',
              '',
              '',
              '',
              '[work] 0:bash*',
            ],
          );
        final controller = WorkbenchController(bridge);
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

        final region = tester.widget<MouseRegion>(
          find
              .descendant(
                of: find.byType(TerminalViewport),
                matching: find.byType(MouseRegion),
              )
              .first,
        );
        expect(region.cursor, SystemMouseCursors.text);
      },
    );
  });
}
