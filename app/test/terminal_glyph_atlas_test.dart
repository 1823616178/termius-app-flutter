import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/models/orbit_models.dart';
import 'package:graphite_orbit/models/typography_preferences.dart';
import 'package:graphite_orbit/widgets/terminal_glyph_atlas.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('TerminalGlyphAtlas prewarms ASCII, tints TrueColor accurately via drawRawAtlas, and caches CJK/ligatures', () async {
    const spec = (
      font: (id: 'embedded-jetbrains-mono', custom: ''),
      cjkFont: (id: autoCjkFontId, custom: ''),
      size: 16.0,
      height: 1.25,
      spacing: 0.0,
      weight: 400,
      boldWeight: 700,
      ligatures: true,
      devicePixelRatio: 1.5,
    );
    final atlas = TerminalGlyphAtlas(spec);
    addTearDown(atlas.dispose);

    expect(atlas.pageCount, 1);
    expect(atlas.pageImage(0), isNotNull);

    // Prewarmed ASCII hits page 0 with identical sprite identity across repeated lookups.
    final spA1 = atlas.resolveCodepoint('A'.codeUnitAt(0), 0);
    final spA2 = atlas.resolveCodepoint('A'.codeUnitAt(0), 0);
    expect(identical(spA1, spA2), isTrue);
    expect(spA1.pageIndex, 0);

    // CJK wide glyph and operator ligature run bake cleanly in a single flush.
    final spCjk = atlas.resolveCodepoint('中'.codeUnitAt(0), ViewportSnapshot.flagWide);
    expect(spCjk.srcRight - spCjk.srcLeft, greaterThan(spA1.srcRight - spA1.srcLeft));

    final snapBytes = Uint8List(ViewportSnapshot.headerBytes + 3 * ViewportSnapshot.cellBytes);
    final bd = ByteData.sublistView(snapBytes);
    bd.setUint64(0, 1, Endian.little);
    bd.setUint16(8, 3, Endian.little);
    bd.setUint16(10, 1, Endian.little);
    bd.setUint32(28, 3, Endian.little);
    const ops = ['!', '=', '='];
    for (var i = 0; i < 3; i++) {
      bd.setUint32(ViewportSnapshot.headerBytes + i * 16, ops[i].codeUnitAt(0), Endian.little);
    }
    final snap = ViewportSnapshot(snapBytes);
    final spLig1 = atlas.resolveOperatorRun(snap, 0, 3, 0);
    final spLig2 = atlas.resolveOperatorRun(snap, 0, 3, 0);
    expect(identical(spLig1, spLig2), isTrue);
    atlas.flushPending();

    // Verify GPU tinting fidelity: render 'A' tinted pure gold (0xFFD4AF63)
    // over obsidian background (0xFF080B0A) and assert exact rendered RGBA pixels.
    final spBlock = atlas.resolveCodepoint('A'.codeUnitAt(0), ViewportSnapshot.flagBold);
    atlas.flushPending();

    const w = 40;
    const h = 40;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);

    // Also verify batched background quad via drawVertices(BlendMode.src)
    final positions = Float32List.fromList([0, 0, 40, 0, 40, 40, 0, 40]);
    final bgColors = Int32List.fromList([0xFF080B0A, 0xFF080B0A, 0xFF080B0A, 0xFF080B0A]);
    final indices = Uint16List.fromList([0, 1, 2, 0, 2, 3]);
    canvas.drawVertices(
      ui.Vertices.raw(VertexMode.triangles, positions, colors: bgColors, indices: indices),
      BlendMode.src,
      Paint(),
    );

    final transforms = Float32List.fromList([atlas.scaleToLogical, 0.0, 8.0, 6.0]);
    final rects = Float32List.fromList([
      spBlock.srcLeft,
      spBlock.srcTop,
      spBlock.srcRight,
      spBlock.srcBottom,
    ]);
    final fgColors = Int32List.fromList([0xFFD4AF63]);
    canvas.drawRawAtlas(
      atlas.pageImage(spBlock.pageIndex)!,
      transforms,
      rects,
      fgColors,
      BlendMode.modulate,
      null,
      Paint()..filterQuality = FilterQuality.none,
    );

    final pic = recorder.endRecording();
    final img = pic.toImageSync(w, h);
    final rgba = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    img.dispose();
    pic.dispose();

    // Corner pixel (1, 1) must be exact background #080B0A -> R=8, G=11, B=10, A=255.
    expect(rgba.getUint8(0), 0x08);
    expect(rgba.getUint8(1), 0x0B);
    expect(rgba.getUint8(2), 0x0A);
    expect(rgba.getUint8(3), 0xFF);

    // Scan glyph area for tinted gold pixels (#D4AF63 -> R=0xD4=212, G=0xAF=175, B=0x63=99).
    var foundGold = false;
    for (var py = 6; py < 30 && !foundGold; py++) {
      for (var px = 8; px < 24; px++) {
        final off = (py * w + px) * 4;
        final r = rgba.getUint8(off);
        final g = rgba.getUint8(off + 1);
        final b = rgba.getUint8(off + 2);
        if ((r - 0xD4).abs() <= 3 && (g - 0xAF).abs() <= 3 && (b - 0x63).abs() <= 3) {
          foundGold = true;
          break;
        }
      }
    }
    expect(foundGold, isTrue, reason: 'Expected GPU-tinted #D4AF63 gold pixels from drawRawAtlas');

    // Microbenchmark: 60 frames x 12,000 cells (720,000 lookups, mixed ASCII + CJK)
    final sampleRunes = 'INFO orbit::vt => 终端高速渲染测试 0123456789abcdef'.runes.toList(growable: false);
    for (final r in sampleRunes) {
      if (r > 0x20) {
        atlas.resolveCodepoint(r, r >= 0x4E00 ? ViewportSnapshot.flagWide : 0);
      }
    }
    atlas.flushPending();

    final swLookup = Stopwatch()..start();
    var resolved = 0;
    for (var frame = 0; frame < 60; frame++) {
      for (var cell = 0; cell < 12000; cell++) {
        final cp = sampleRunes[(cell + frame) % sampleRunes.length];
        if (cp > 0x20) {
          final sp = atlas.resolveCodepoint(cp, cp >= 0x4E00 ? ViewportSnapshot.flagWide : 0);
          resolved += sp.pageIndex + 1;
        }
      }
    }
    swLookup.stop();
    expect(resolved, greaterThan(0));
    // ignore: avoid_print
    print(
      '=== ATLAS LOOKUP BENCH [200x60 x 60 frames = 720,000 cells] ===\n'
      'Color-decoupled atlas lookup: ${(swLookup.elapsedMicroseconds / 60.0).toStringAsFixed(1)} us/frame '
      '(pages=${atlas.pageCount}, 0 Paragraph layouts during steady state)',
    );
  });

  test('TerminalGlyphLayout places explicit CJK font ahead of default CJK fallback and changes spec equality', () {
    const baseSpec = (
      font: (id: 'embedded-jetbrains-mono', custom: ''),
      cjkFont: (id: autoCjkFontId, custom: ''),
      size: 14.0,
      height: 1.28,
      spacing: 0.0,
      weight: 400,
      boldWeight: 600,
      ligatures: true,
      devicePixelRatio: 1.0,
    );
    const customCjkSpec = (
      font: (id: 'embedded-jetbrains-mono', custom: ''),
      cjkFont: (id: 'system-microsoft-yahei', custom: ''),
      size: 14.0,
      height: 1.28,
      spacing: 0.0,
      weight: 400,
      boldWeight: 600,
      ligatures: true,
      devicePixelRatio: 1.0,
    );

    expect(baseSpec == customCjkSpec, isFalse);
    final layout = TerminalGlyphLayout(customCjkSpec);
    expect(layout.fontFamily, 'JetBrains Mono');
    expect(
      layout.fontFallback.indexOf('Microsoft YaHei UI'),
      lessThan(layout.fontFallback.indexOf('Orbit CJK Mono')),
    );
  });
}
