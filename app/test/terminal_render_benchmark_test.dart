import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/bridge/orbit_bridge.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/state/workbench_controller.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/terminal_viewport.dart';

class _BenchBridge implements OrbitBridge {
  ViewportSnapshot? Function(String sessionId, int lastGeneration, void Function()? onBusy)? onSnapshot;

  @override
  void Function(String sessionId, int generation)? onFrameDirty;

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  Future<BootstrapModel> initialize(String appDataDir) async => BootstrapModel.fromJson({});

  @override
  Future<dynamic> invoke(String method, Map<String, dynamic> payload) async => const <String, dynamic>{};

  @override
  ViewportSnapshot? getViewportSnapshot(String sessionId, int lastGeneration, {void Function()? onBusy}) {
    return onSnapshot?.call(sessionId, lastGeneration, onBusy);
  }

  @override
  Future<void> shutdown() async {}

  @override
  void dispose() {}
}

/// Builds a synthetic `cols x rows` binary [ViewportSnapshot] matching Rust `orbit-vt`.
Uint8List buildBenchSnapshotBytes({
  required int generation,
  required int cols,
  required int rows,
  required bool trueColorChurn,
}) {
  final bytes = Uint8List(ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes);
  final bd = ByteData.sublistView(bytes);
  bd.setUint64(0, generation, Endian.little);
  bd.setUint16(8, cols, Endian.little);
  bd.setUint16(10, rows, Endian.little);
  bd.setUint32(12, 0, Endian.little);
  bd.setUint32(16, rows + 5000, Endian.little);
  bd.setInt16(20, rows - 1, Endian.little);
  bd.setInt16(22, (generation * 3) % cols, Endian.little);
  bd.setUint8(24, 0);
  bd.setUint8(25, 1);
  bd.setUint16(26, ViewportSnapshot.modeBracketedPaste, Endian.little);
  bd.setUint32(28, cols * rows, Endian.little);

  const sampleLine =
      '[2026-11-27T10:25:00Z] INFO  orbit::vt => frame != 0 -> compile::ok() 终端高速渲染基准测试 0123456789abcdef != :: -> => ';
  final runes = sampleLine.runes.toList(growable: false);

  const ansiPalette = <int>[
    0xFFEFE9DA,
    0xFFD4AF63,
    0xFF5EC4A6,
    0xFFE06A64,
    0xFF7AA2F7,
    0xFFBB9AF7,
    0xFF9ECE6A,
    0xFFE0AF68,
  ];

  for (var r = 0; r < rows; r++) {
    final rowSeed = r + generation;
    var c = 0;
    var runeIdx = (rowSeed * 7) % runes.length;
    while (c < cols) {
      final cp = runes[runeIdx % runes.length];
      runeIdx++;
      final isWide = cp >= 0x4E00 && cp <= 0x9FFF;
      if (isWide && c + 1 >= cols) {
        final off = ViewportSnapshot.headerBytes + (r * cols + c) * ViewportSnapshot.cellBytes;
        bd.setUint32(off, 0x20, Endian.little);
        bd.setUint32(off + 4, 0xFFEFE9DA, Endian.little);
        bd.setUint32(off + 8, 0xFF080B0A, Endian.little);
        c++;
        continue;
      }

      final int fg;
      final int bg;
      if (trueColorChurn) {
        final red = ((c * 13 + generation * 17 + r * 5) & 0xFF) | 0x40;
        final green = ((c * 7 + generation * 29 + r * 11) & 0xFF) | 0x40;
        final blue = ((c * 23 + generation * 19 + r * 3) & 0xFF) | 0x40;
        fg = 0xFF000000 | (red << 16) | (green << 8) | blue;
        bg = (r % 6 == 0 && c >= 4 && c < 28) ? 0xFF172320 : 0xFF080B0A;
      } else {
        fg = ansiPalette[(c ~/ 12 + r) & 7];
        bg = (r % 8 == 0 && c < 20) ? 0xFF172320 : 0xFF080B0A;
      }

      var flags = 0;
      if ((c + r) % 19 == 0) flags |= ViewportSnapshot.flagBold;
      if ((c + r) % 37 == 0) flags |= ViewportSnapshot.flagUnderline;
      if (isWide) flags |= ViewportSnapshot.flagWide;

      final off = ViewportSnapshot.headerBytes + (r * cols + c) * ViewportSnapshot.cellBytes;
      bd.setUint32(off, cp, Endian.little);
      bd.setUint32(off + 4, fg, Endian.little);
      bd.setUint32(off + 8, bg, Endian.little);
      bd.setUint16(off + 12, flags, Endian.little);

      if (isWide) {
        final spacerOff = ViewportSnapshot.headerBytes + (r * cols + c + 1) * ViewportSnapshot.cellBytes;
        bd.setUint32(spacerOff, 0x20, Endian.little);
        bd.setUint32(spacerOff + 4, fg, Endian.little);
        bd.setUint32(spacerOff + 8, bg, Endian.little);
        bd.setUint16(spacerOff + 12, ViewportSnapshot.flagWideSpacer, Endian.little);
        c += 2;
      } else {
        c += 1;
      }
    }
  }
  return bytes;
}

void main() {
  test('distant pane and status changes reuse intervening bands with the new native snapshot', () {
    const rows = 60;
    const cellsEnd = ViewportSnapshot.headerBytes + rows * ViewportSnapshot.cellBytes;
    ViewportSnapshot read(List<int> mask) {
      final trailer = cellsEnd + mask.length;
      final bytes = Uint8List(trailer + ViewportSnapshot.damageTrailerBytes);
      final data = ByteData.sublistView(bytes);
      data.setUint16(8, 1, Endian.little);
      data.setUint16(10, rows, Endian.little);
      data.setUint32(28, rows, Endian.little);
      bytes.setAll(cellsEnd, mask);
      data.setUint64(trailer, 1, Endian.little);
      data.setUint16(trailer + 10, rows, Endian.little);
      return ViewportSnapshot(bytes)..bindNativeUpdate(bytes.length);
    }

    final sparse = read([1, 0, 0, 0, 0, 0, 0, 8]);
    expect(sparse.prefersFullPaint, isFalse);
    expect(List.generate(sparse.damageBandCount, sparse.bandChanged),
        [true, false, false, false, false, false, false, true]);
    expect(read(List.filled(8, 255)).prefersFullPaint, isTrue);
    expect(read([]).prefersFullPaint, isTrue); // Legacy range-only trailer.
  });

  testWidgets('incremental rows, cursor-only updates and atlas recycling preserve visible pixels', (tester) async {
    tester.view.devicePixelRatio = 3;
    tester.view.physicalSize = const Size(2400, 1500);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const cols = 200;
    const rows = 40;
    var generation = 0;
    ViewportSnapshot frame(int filledRows, {int base = 0, int start = 0, int end = rows, bool edit = false}) {
      final bytes = Uint8List(ViewportSnapshot.headerBytes + cols * rows * ViewportSnapshot.cellBytes);
      final data = ByteData.sublistView(bytes);
      data.setUint64(0, ++generation, Endian.little);
      data.setUint16(8, cols, Endian.little);
      data.setUint16(10, rows, Endian.little);
      data.setInt16(22, generation, Endian.little);
      data.setUint8(25, 1);
      data.setUint32(28, rows * cols, Endian.little);
      for (var i = 0; i < rows * cols; i++) {
        final offset = ViewportSnapshot.headerBytes + i * 16;
        final glyph = i.isEven && i < filledRows * cols;
        data.setUint32(offset, glyph ? 0x4e00 + i ~/ 2 : 32, Endian.little);
        data.setUint32(offset + 4, edit && i ~/ cols == 3 ? 0xffff0000 : 0xffeeeeee, Endian.little);
        data.setUint32(offset + 8, 0xff101010, Endian.little);
        data.setUint16(offset + 12, i.isOdd ? ViewportSnapshot.flagWideSpacer : ViewportSnapshot.flagWide, Endian.little);
      }
      return ViewportSnapshot(bytes)..damageBase = base..firstChangedRow = start..endChangedRow = end;
    }
    var current = frame(8);
    final ctrl = WorkbenchController(_BenchBridge()..onSnapshot = (_, last, _) =>
        last == current.generation ? null : current);
    final pane = TerminalPaneState(paneId: 'p', sessionId: 's', title: '', address: '', port: 22, username: '');
    addTearDown(ctrl.dispose);
    addTearDown(pane.frameTick.dispose);
    await tester.pumpWidget(MaterialApp(theme: buildOrbitTheme(highContrast: false), home: Scaffold(body:
        TerminalViewport(controller: ctrl, pane: pane, focused: false, onRequestFocus: () {}))));
    await tester.pumpAndSettle();
    final text = tester.renderObject<RenderRepaintBoundary>(find.descendant(
        of: find.byType(TerminalViewport), matching: find.byType(RepaintBoundary)).first);
    Future<Uint8List> capture() async => (await tester.runAsync(() async {
      final image = await (text.debugLayer! as OffsetLayer).toImage(const Rect.fromLTWH(0, 0, 700, 100));
      final data = await image.toByteData();
      image.dispose();
      return data!.buffer.asUint8List();
    }))!;
    Future<void> display(ViewportSnapshot next) async {
      current = next;
      pane.frameTick.value = next.generation;
      await tester.pump();
    }
    final reference = await capture();
    await display(frame(rows)); // 4,000 distinct wide glyphs at 3x DPR exceed six pages.
    expect(listEquals(await capture(), reference), isTrue, reason: 'earlier pages must survive submission');
    await display(frame(8));
    final originalLayer = (text.debugLayer! as OffsetLayer).firstChild;
    await display(frame(8, base: generation, start: 0, end: 0));
    expect((text.debugLayer! as OffsetLayer).firstChild, same(originalLayer));
    await display(frame(8, base: generation, start: 3, end: 4, edit: true));
    final edited = await capture();
    expect(listEquals(edited, reference), isFalse);
    await display(frame(8, base: generation, start: 3, end: 4));
    expect(listEquals(await capture(), reference), isTrue);
    await display(frame(8, edit: true));
    expect(listEquals(await capture(), edited), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Terminal 200x60 high-FPS benchmark (Scrolling Log + TrueColor TUI + Widget Pipeline)', (tester) async {
    const cols = 200;
    const rows = 60;
    const canvasSize = Size(1720, 1120);
    await tester.binding.setSurfaceSize(canvasSize);
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var imePlatformCalls = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.textInput,
      (call) async {
        imePlatformCalls++;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput, null),
    );

    // Pre-generate 60 frames of scrolling logs and 60 frames of TrueColor TUI churn
    // so snapshot generation cost is excluded from the Dart/GPU rendering benchmark.
    final logFrames = List<Uint8List>.generate(
      60,
      (i) => buildBenchSnapshotBytes(generation: i + 1, cols: cols, rows: rows, trueColorChurn: false),
    );
    final trueColorFrames = List<Uint8List>.generate(
      60,
      (i) => buildBenchSnapshotBytes(generation: i + 101, cols: cols, rows: rows, trueColorChurn: true),
    );

    var currentBytes = logFrames.first;
    final bridge = _BenchBridge()
      ..onSnapshot = (sid, lastGen, onBusy) {
        final snap = ViewportSnapshot(currentBytes);
        return snap.generation == lastGen ? null : snap;
      };
    final ctrl = WorkbenchController(bridge);
    final pane = TerminalPaneState(
      paneId: 'bench-pane',
      sessionId: 'bench-ssh',
      title: 'bench',
      address: '127.0.0.1',
      port: 22,
      username: 'root',
    )
      ..state = 'running'
      ..cols = cols
      ..rows = rows;
    addTearDown(ctrl.dispose);
    addTearDown(pane.frameTick.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Scaffold(
          body: SizedBox(
            width: canvasSize.width,
            height: canvasSize.height,
            child: TerminalViewport(
              controller: ctrl,
              pane: pane,
              focused: true,
              onRequestFocus: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Warmup 5 frames
    for (var i = 0; i < 5; i++) {
      currentBytes = logFrames[i];
      pane.frameTick.value = i + 1;
      await tester.pump(const Duration(milliseconds: 8));
    }

    // 1. Measure 60 frames of full Widget Frame Pipeline (frameTick -> snapshot -> IME -> build/paint)
    imePlatformCalls = 0;
    var viewportBuilds = 0;
    final origDebugOnRebuild = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      if (element.widget is TerminalViewport) {
        viewportBuilds++;
      }
    };
    final widgetSw = Stopwatch()..start();
    for (var i = 0; i < 60; i++) {
      currentBytes = logFrames[i];
      pane.frameTick.value = i + 10;
      await tester.pump(const Duration(milliseconds: 8));
    }
    widgetSw.stop();
    final widgetImeCalls = imePlatformCalls;
    debugOnRebuildDirtyWidget = origDebugOnRebuild;
    expect(viewportBuilds, 0);

    Finder customPaintFinder() => find.descendant(
          of: find.byType(TerminalViewport),
          matching: find.byType(CustomPaint),
        );

    // 2. Measure 60 frames of Pure Canvas Paint + Skia/GPU Rasterization (Scrolling Logs + CJK + Ligatures)
    var logPaintUs = 0;
    var logRasterUs = 0;
    for (var i = 0; i < 60; i++) {
      currentBytes = logFrames[i];
      pane.frameTick.value = 200 + i;
      await tester.pump(const Duration(milliseconds: 8));
      final renderPaint = tester.renderObject<RenderCustomPaint>(customPaintFinder().first);
      final painter = renderPaint.painter!;
      final overlay = tester.renderObject<RenderCustomPaint>(customPaintFinder().last).painter!;

      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec);
      final swPaint = Stopwatch()..start();
      painter.paint(canvas, canvasSize);
      overlay.paint(canvas, canvasSize);
      final pic = rec.endRecording();
      swPaint.stop();
      logPaintUs += swPaint.elapsedMicroseconds;

      final swRaster = Stopwatch()..start();
      final img = pic.toImageSync(canvasSize.width.toInt(), canvasSize.height.toInt());
      swRaster.stop();
      logRasterUs += swRaster.elapsedMicroseconds;

      img.dispose();
      pic.dispose();
    }

    // 3. Measure 60 frames of TrueColor 24-bit High-Churn TUI (btop / gradient stress)
    var tcPaintUs = 0;
    var tcRasterUs = 0;
    for (var i = 0; i < 60; i++) {
      currentBytes = trueColorFrames[i];
      pane.frameTick.value = 500 + i;
      await tester.pump(const Duration(milliseconds: 8));
      final renderPaint = tester.renderObject<RenderCustomPaint>(customPaintFinder().first);
      final painter = renderPaint.painter!;
      final overlay = tester.renderObject<RenderCustomPaint>(customPaintFinder().last).painter!;

      final rec = ui.PictureRecorder();
      final canvas = Canvas(rec);
      final swPaint = Stopwatch()..start();
      painter.paint(canvas, canvasSize);
      overlay.paint(canvas, canvasSize);
      final pic = rec.endRecording();
      swPaint.stop();
      tcPaintUs += swPaint.elapsedMicroseconds;

      final swRaster = Stopwatch()..start();
      final img = pic.toImageSync(canvasSize.width.toInt(), canvasSize.height.toInt());
      swRaster.stop();
      tcRasterUs += swRaster.elapsedMicroseconds;

      img.dispose();
      pic.dispose();
    }

    // ignore: avoid_print
    print(
      '=== BENCHMARK [200x60 = 12,000 cells] ===\n'
      '1) Widget Pipeline (60 frames): ${(widgetSw.elapsedMicroseconds / 60.0).toStringAsFixed(1)} us/frame '
      '| viewportRebuilds=$viewportBuilds | imeChannelCalls=$widgetImeCalls\n'
      '2) Scrolling Log+CJK+Ligatures: paint=${(logPaintUs / 60.0).toStringAsFixed(1)} us/frame, '
      'toImageSync=${(logRasterUs / 60.0).toStringAsFixed(1)} us/frame, '
      'total=${((logPaintUs + logRasterUs) / 60.0).toStringAsFixed(1)} us/frame\n'
      '3) TrueColor 24-bit TUI Churn : paint=${(tcPaintUs / 60.0).toStringAsFixed(1)} us/frame, '
      'toImageSync=${(tcRasterUs / 60.0).toStringAsFixed(1)} us/frame, '
      'total=${((tcPaintUs + tcRasterUs) / 60.0).toStringAsFixed(1)} us/frame',
    );

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
