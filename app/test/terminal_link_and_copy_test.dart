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
import 'package:graphite_orbit/utils/terminal_link_detector.dart';
import 'package:graphite_orbit/widgets/settings_page.dart';
import 'package:graphite_orbit/widgets/terminal_pane.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';
import 'package:graphite_orbit/widgets/workspace_drag.dart';

class _TestBridge implements OrbitBridge {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<(String method, Map<String, dynamic> payload)> calls = [];
  String extractedText = '';
  ViewportSnapshot? snapshot;
  Map<String, dynamic>? linkResponse;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async {
    calls.add((method, Map<String, dynamic>.from(payload)));
    if (method == 'extractSelection') {
      return {'text': extractedText};
    }
    if (method == 'getTerminalLinkAt') {
      return {'link': linkResponse};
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

ViewportSnapshot _buildSnapshot({
  required List<String> lines,
  int cols = 48,
  int rows = 10,
  int generation = 1,
  Set<int> wrappedRows = const {},
  Map<(int, int), int> extraFlags = const {},
}) {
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

  for (var r = 0; r < rows; r++) {
    final text = r < lines.length ? lines[r] : '';
    final runes = text.runes.toList(growable: false);
    var col = 0;
    for (var i = 0; i < runes.length && col < cols; i++) {
      final cp = runes[i];
      final wide = cp >= 0x4E00 && cp <= 0x9FFF;
      if (wide && col + 1 >= cols) break;
      final off = ViewportSnapshot.headerBytes + (r * cols + col) * ViewportSnapshot.cellBytes;
      var flags = extraFlags[(r, col)] ?? 0;
      if (wide) flags |= ViewportSnapshot.flagWide;
      bd.setUint32(off, cp, Endian.little);
      bd.setUint32(off + 4, 0xFFEFE9DA, Endian.little);
      bd.setUint32(off + 8, 0xFF080B0A, Endian.little);
      bd.setUint16(off + 12, flags, Endian.little);
      if (wide) {
        final sOff =
            ViewportSnapshot.headerBytes + (r * cols + col + 1) * ViewportSnapshot.cellBytes;
        bd.setUint32(sOff, 0x20, Endian.little);
        bd.setUint32(sOff + 4, 0xFFEFE9DA, Endian.little);
        bd.setUint32(sOff + 8, 0xFF080B0A, Endian.little);
        bd.setUint16(sOff + 12, ViewportSnapshot.flagWideSpacer, Endian.little);
        col += 2;
      } else {
        col += 1;
      }
    }
    while (col < cols) {
      final off = ViewportSnapshot.headerBytes + (r * cols + col) * ViewportSnapshot.cellBytes;
      bd.setUint32(off, 0x20, Endian.little);
      bd.setUint32(off + 4, 0xFFEFE9DA, Endian.little);
      bd.setUint32(off + 8, 0xFF080B0A, Endian.little);
      bd.setUint16(off + 12, extraFlags[(r, col)] ?? 0, Endian.little);
      col++;
    }
    if (wrappedRows.contains(r)) {
      final lastOff =
          ViewportSnapshot.headerBytes + (r * cols + cols - 1) * ViewportSnapshot.cellBytes;
      final cur = bd.getUint16(lastOff + 12, Endian.little);
      bd.setUint16(lastOff + 12, cur | ViewportSnapshot.flagWrapLine, Endian.little);
    }
  }
  return ViewportSnapshot(bytes);
}

void main() {
  group('terminal_link_detector', () {
    test('detects balanced parens, strips trailing punctuation, normalizes www, blocks unsafe schemes', () {
      final snap = _buildSnapshot(
        cols: 70,
        rows: 5,
        lines: [
          'See (https://en.wikipedia.org/wiki/Rust_(lang)), ok.',
          'Visit www.example.com/docs?a=1&b=2! 中文说明',
          'Contact mailto:ops@orbit.dev; or http://[::1]:8080/health.',
          'Ignore javascript:alert(1) and file:///etc/passwd and mywww.test.com',
        ],
      );

      final wiki = detectLinkAt(snap, 0, 12);
      expect(wiki, isNotNull);
      expect(wiki!.url, 'https://en.wikipedia.org/wiki/Rust_(lang)');
      expect(wiki.spans, [const TerminalLinkSpan(row: 0, startCol: 5, endCol: 45)]);

      final www = detectLinkAt(snap, 1, 10);
      expect(www, isNotNull);
      expect(www!.url, 'https://www.example.com/docs?a=1&b=2');

      final mail = detectLinkAt(snap, 2, 12);
      expect(mail?.url, 'mailto:ops@orbit.dev');

      final ipv6 = detectLinkAt(snap, 2, 40);
      expect(ipv6?.url, 'http://[::1]:8080/health');

      expect(detectLinkAt(snap, 3, 12), isNull);
      expect(detectLinkAt(snap, 3, 35), isNull);
      expect(detectLinkAt(snap, 3, 56), isNull);
      expect(sanitizeExternalUrl('javascript:alert(1)'), isNull);
      expect(sanitizeExternalUrl('file:///C:/Windows/win.ini'), isNull);
    });

    test('detects wrapped multi-line URLs using flagWrapLine', () {
      final snap = _buildSnapshot(
        cols: 20,
        rows: 4,
        wrappedRows: {0},
        lines: [
          'go https://orbit.dev',
          '/v2/release?ok=1.',
          'plain line',
        ],
      );

      final hit = detectLinkAt(snap, 1, 5);
      expect(hit, isNotNull);
      expect(hit!.url, 'https://orbit.dev/v2/release?ok=1');
      expect(hit.spans, const [
        TerminalLinkSpan(row: 0, startCol: 3, endCol: 19),
        TerminalLinkSpan(row: 1, startCol: 0, endCol: 15),
      ]);
    });
  });

  group('Settings copy mode & link sniffing switches', () {
    testWidgets('switches between manual copy mode and select-to-copy mode and toggles link sniffing', (
      tester,
    ) async {
      final bridge = _TestBridge();
      final controller = WorkbenchController(bridge);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(body: SettingsPage(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      expect(controller.preferences.terminalCopyMode, TerminalCopyMode.manual);
      expect(controller.preferences.copyOnSelect, isFalse);
      expect(controller.preferences.confirmMultilinePaste, isFalse);
      expect(controller.preferences.terminalLinkSniffing, isTrue);

      await tester.ensureVisible(find.text('手动复制模式（默认）'));
      await tester.tap(find.text('手动复制模式（默认）'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('划词复制模式（松手自动复制）').last);
      await tester.pumpAndSettle();

      expect(controller.preferences.terminalCopyMode, TerminalCopyMode.selectToCopy);
      expect(controller.preferences.copyOnSelect, isTrue);
      expect(
        bridge.calls.where((c) => c.$1 == 'savePreferences').last.$2['copyOnSelect'],
        isTrue,
      );

      // Toggle multiline paste confirmation on.
      final pasteRow = find.ancestor(
        of: find.text('多行粘贴前弹窗确认'),
        matching: find.byType(Container),
      );
      final pasteSwitch = find.descendant(of: pasteRow.first, matching: find.byType(Switch));
      await tester.ensureVisible(pasteSwitch);
      await tester.tap(pasteSwitch);
      await tester.pumpAndSettle();

      expect(controller.preferences.confirmMultilinePaste, isTrue);
      expect(
        bridge.calls.where((c) => c.$1 == 'savePreferences').last.$2['confirmMultilinePaste'],
        isTrue,
      );

      // Toggle terminal link sniffing off.
      final linkRow = find.ancestor(
        of: find.text('终端链接嗅探与点击打开'),
        matching: find.byType(Container),
      );
      final linkSwitch = find.descendant(of: linkRow.first, matching: find.byType(Switch));
      await tester.ensureVisible(linkSwitch);
      await tester.tap(linkSwitch);
      await tester.pumpAndSettle();

      expect(controller.preferences.terminalLinkSniffing, isFalse);
      expect(
        bridge.calls.where((c) => c.$1 == 'savePreferences').last.$2['terminalLinkSniffing'],
        isFalse,
      );
    });
  });

  group('TerminalViewport copy modes & link interactions', () {
    late List<String> clipboardWrites;

    setUp(() {
      clipboardWrites = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            clipboardWrites.add(args['text'] as String? ?? '');
          }
          return null;
        },
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });

    testWidgets('select-to-copy auto copies on drag, double-click word, and triple-click line while manual mode does not', (
      tester,
    ) async {
      final bridge = _TestBridge()
        ..extractedText = 'hello_orbit'
        ..snapshot = _buildSnapshot(lines: ['echo hello_orbit world']);
      final controller = WorkbenchController(bridge)
        ..preferences = const AppPreferencesModel(copyOnSelect: false);
      final pane = TerminalPaneState(
        paneId: 'p1',
        sessionId: 's1',
        title: 'srv',
        address: '127.0.0.1',
        port: 22,
        username: 'root',
      )..state = 'running';
      addTearDown(controller.dispose);
      addTearDown(pane.frameTick.dispose);

      Future<void> pumpViewport() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildOrbitTheme(highContrast: false),
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 320,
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
      }

      await pumpViewport();
      final origin = tester.getTopLeft(find.byType(TerminalViewport));
      final pStart = origin + const Offset(20, 14);
      final pEnd = origin + const Offset(110, 14);

      // 1. Manual mode: mouse drag selects text, does NOT auto-copy.
      final drag1 = await tester.startGesture(pStart, kind: PointerDeviceKind.mouse);
      await drag1.moveTo(pEnd);
      await drag1.up();
      await tester.pumpAndSettle();

      expect(bridge.calls.any((c) => c.$1 == 'setTerminalSelection'), isTrue);
      expect(clipboardWrites, isEmpty);

      // 2. Switch to select-to-copy mode: drag auto-copies on release.
      controller.preferences = controller.preferences.copyWith(
        terminalCopyMode: TerminalCopyMode.selectToCopy,
      );
      await pumpViewport();
      bridge.calls.clear();

      final drag2 = await tester.startGesture(pStart, kind: PointerDeviceKind.mouse);
      await drag2.moveTo(pEnd);
      await drag2.up();
      await tester.pumpAndSettle();

      expect(bridge.calls.any((c) => c.$1 == 'setTerminalSelection'), isTrue);
      expect(clipboardWrites, ['hello_orbit']);

      // 3. Double-click selects word and auto-copies; triple-click selects line and auto-copies.
      bridge.calls.clear();
      clipboardWrites.clear();
      final clickPos = origin + const Offset(60, 14);
      await tester.tapAt(clickPos, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(clickPos, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();

      expect(bridge.calls.any((c) => c.$1 == 'selectTerminalWord'), isTrue);
      expect(clipboardWrites, ['hello_orbit']);

      bridge.calls.clear();
      clipboardWrites.clear();
      await tester.tapAt(clickPos, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();

      expect(bridge.calls.any((c) => c.$1 == 'selectTerminalLine'), isTrue);
      expect(clipboardWrites, ['hello_orbit']);
    });

    testWidgets('mobile touch-select toggle enables finger drag selection and auto-copy in selectToCopy mode', (
      tester,
    ) async {
      final bridge = _TestBridge()
        ..extractedText = 'copied_on_touch'
        ..snapshot = _buildSnapshot(lines: ['touch copied_on_touch line']);
      final controller = WorkbenchController(bridge)
        ..preferences = const AppPreferencesModel(copyOnSelect: true);
      final pane = TerminalPaneState(
        paneId: 'pm',
        sessionId: 'sm',
        title: 'mobile-srv',
        address: '127.0.0.1',
        port: 22,
        username: 'root',
      )..state = 'running';
      final tab = WorkspaceTabState(tabId: 't1', panes: [pane], focusedPaneId: 'pm');
      final drag = WorkspaceDrag(controller);
      addTearDown(drag.dispose);
      addTearDown(controller.dispose);
      addTearDown(pane.frameTick.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 520,
              child: TerminalPaneWidget(
                controller: controller,
                drag: drag,
                tab: tab,
                pane: pane,
                focused: true,
                canClosePane: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final viewportOrigin = tester.getTopLeft(find.byType(TerminalViewport));

      // Before toggling "划词", touch drag scrolls instead of selecting.
      final scrollDrag = await tester.startGesture(
        viewportOrigin + const Offset(40, 120),
        kind: PointerDeviceKind.touch,
      );
      await scrollDrag.moveBy(const Offset(0, -25));
      await scrollDrag.moveBy(const Offset(0, -45));
      await scrollDrag.up();
      await tester.pumpAndSettle();
      expect(bridge.calls.any((c) => c.$1 == 'scrollTerminal'), isTrue);
      expect(bridge.calls.any((c) => c.$1 == 'setTerminalSelection'), isFalse);

      // Tap "划词" toggle in extra-keys bar.
      await tester.tap(find.text('划词'));
      await tester.pumpAndSettle();
      expect(find.textContaining('划词模式'), findsOneWidget);

      bridge.calls.clear();
      final selectDrag = await tester.startGesture(
        viewportOrigin + const Offset(20, 14),
        kind: PointerDeviceKind.touch,
      );
      await selectDrag.moveTo(viewportOrigin + const Offset(60, 14));
      await selectDrag.moveTo(viewportOrigin + const Offset(130, 14));
      await selectDrag.up();
      await tester.pumpAndSettle();

      expect(bridge.calls.any((c) => c.$1 == 'setTerminalSelection'), isTrue);
      expect(clipboardWrites, ['copied_on_touch']);
    });

    testWidgets('link sniffing previews on hover, opens on Ctrl+Click and touch tap, and adds context menu items', (
      tester,
    ) async {
      final openedUrls = <String>[];
      final bridge = _TestBridge()
        ..snapshot = _buildSnapshot(
          lines: [
            'Check https://orbit.example.com/status now',
            'Second line plain text',
          ],
        );
      final controller = WorkbenchController(bridge)
        ..externalUrlOpener = (url) async {
          openedUrls.add(url);
          return true;
        };
      final pane = TerminalPaneState(
        paneId: 'pl',
        sessionId: 'sl',
        title: 'link-srv',
        address: '127.0.0.1',
        port: 22,
        username: 'root',
      )..state = 'running';
      final tab = WorkspaceTabState(tabId: 'tl', panes: [pane], focusedPaneId: 'pl');
      final drag = WorkspaceDrag(controller);
      addTearDown(drag.dispose);
      addTearDown(controller.dispose);
      addTearDown(pane.frameTick.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildOrbitTheme(highContrast: false),
          home: Scaffold(
            body: SizedBox(
              width: 820,
              height: 400,
              child: TerminalPaneWidget(
                controller: controller,
                drag: drag,
                tab: tab,
                pane: pane,
                focused: true,
                canClosePane: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final viewportOrigin = tester.getTopLeft(find.byType(TerminalViewport));
      final urlPos = viewportOrigin + const Offset(110, 14);

      // Hover shows URL preview pill.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(urlPos);
      await tester.pumpAndSettle();
      expect(find.text('https://orbit.example.com/status'), findsOneWidget);

      // Plain click on desktop does NOT open URL.
      await tester.tapAt(urlPos, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(openedUrls, isEmpty);

      // Ctrl + Click opens URL on desktop.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.tapAt(urlPos, kind: PointerDeviceKind.mouse);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(openedUrls, ['https://orbit.example.com/status']);

      // Touch tap on link opens URL directly.
      openedUrls.clear();
      await tester.tapAt(urlPos, kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(openedUrls, ['https://orbit.example.com/status']);

      // Right-click on link includes "打开链接" and "复制链接" in context menu.
      await tester.tapAt(urlPos, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('打开链接'), findsOneWidget);
      expect(find.text('复制链接'), findsOneWidget);
      await tester.tap(find.text('复制链接'));
      await tester.pumpAndSettle();
      expect(clipboardWrites, ['https://orbit.example.com/status']);
    });
  });
}
