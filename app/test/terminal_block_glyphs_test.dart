import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/widgets/terminal_block_glyphs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('half-blocks ▀ and ▄ partition every cell seamlessly without gaps or bleed across DPIs', () async {
    const cellW = 8.4;
    const cellH = 18.0; // lineHeight = 1.28 at 14px
    const padX = 8.0;
    const padY = 6.0;
    const topColor = 0xFFF2922E;
    const botColor = 0xFFF6912E;
    const bgBlack = 0xFF080B0A;

    for (final dpr in [1.0, 1.25, 1.5, 1.75, 2.0]) {
      const cols = 6;
      const rows = 3;
      final logicalW = padX * 2 + cols * cellW;
      final logicalH = padY * 2 + rows * cellH;
      final imgW = (logicalW * dpr).ceil();
      final imgH = (logicalH * dpr).ceil();

      final rec = ui.PictureRecorder();
      final canvas = ui.Canvas(rec);
      canvas.scale(dpr, dpr);
      canvas.drawRect(
        ui.Rect.fromLTWH(0, 0, logicalW, logicalH),
        ui.Paint()..color = const ui.Color(bgBlack),
      );

      final paint = ui.Paint();
      for (var r = 0; r < rows; r++) {
        final y0 = ((padY + r * cellH) * dpr).roundToDouble() / dpr;
        final y1 = ((padY + (r + 1) * cellH) * dpr).roundToDouble() / dpr;
        for (var c = 0; c < cols; c++) {
          final x0 = ((padX + c * cellW) * dpr).roundToDouble() / dpr;
          final x1 = ((padX + (c + 1) * cellW) * dpr).roundToDouble() / dpr;
          // Draw cell bg (bottom pixel color)
          paint.color = const ui.Color(botColor);
          canvas.drawRect(ui.Rect.fromLTRB(x0, y0, x1, y1), paint);
          // Draw U+2580 (▀) over top half
          final handled = TerminalBlockGlyphs.emitRects(
            0x2580,
            x0,
            y0,
            x1,
            y1,
            topColor,
            botColor,
            dpr,
            (l, t, r, b, color) {
              paint.color = ui.Color(color);
              canvas.drawRect(ui.Rect.fromLTRB(l, t, r, b), paint);
            },
          );
          expect(handled, isTrue);
        }
      }

      final pic = rec.endRecording();
      final img = await pic.toImage(imgW, imgH);
      final bytes = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      img.dispose();
      pic.dispose();

      final startPxX = (padX * dpr).round();
      final endPxX = ((padX + cols * cellW) * dpr).round();
      final startPxY = (padY * dpr).round();
      final endPxY = ((padY + rows * cellH) * dpr).round();

      // Every single pixel inside the 6x3 half-block grid must be EXACTLY topColor or botColor:
      // zero black background cracks, zero white artifacts, and row 0 top pixel MUST be topColor!
      for (var py = startPxY; py < endPxY; py++) {
        for (var px = startPxX; px < endPxX; px++) {
          final off = (py * imgW + px) * 4;
          final argb =
              (bytes[off + 3] << 24) | (bytes[off] << 16) | (bytes[off + 1] << 8) | bytes[off + 2];
          expect(
            argb == topColor || argb == botColor,
            isTrue,
            reason: 'Unexpected color 0x${argb.toRadixString(16)} at ($px,$py) dpr=$dpr',
          );
        }
      }
      // Topmost scanline of row 0 must be topColor across all columns (no bg bleed above ▀!)
      for (var px = startPxX; px < endPxX; px++) {
        final off = (startPxY * imgW + px) * 4;
        final argb =
            (bytes[off + 3] << 24) | (bytes[off] << 16) | (bytes[off + 1] << 8) | bytes[off + 2];
        expect(argb, topColor, reason: 'Background leaked above ▀ at px=$px dpr=$dpr');
      }
    }
  });

  test('covers all 160 Unicode Box Drawing (U+2500..U+257F) and Block Elements (U+2580..U+259F)', () {
    const fg = 0xFFEFE9DA;
    const bg = 0xFF080B0A;

    for (var cp = 0x2500; cp <= 0x259F; cp++) {
      expect(TerminalBlockGlyphs.canPaint(cp), isTrue);
      final rects = <(double, double, double, double, int)>[];
      final handled = TerminalBlockGlyphs.emitRects(
        cp,
        8.0,
        6.0,
        16.0,
        24.0,
        fg,
        bg,
        1.5,
        (l, t, r, b, color) => rects.add((l, t, r, b, color)),
      );
      if (TerminalBlockGlyphs.needsCanvasPath(cp)) {
        expect(handled, isFalse, reason: 'U+${cp.toRadixString(16)} should use canvas path');
        final rec = ui.PictureRecorder();
        final canvas = ui.Canvas(rec);
        TerminalBlockGlyphs.paintPath(canvas, cp, 8.0, 6.0, 16.0, 24.0, fg, 1.5);
        rec.endRecording().dispose();
      } else {
        expect(handled, isTrue, reason: 'U+${cp.toRadixString(16)} should emit rects');
        expect(rects, isNotEmpty, reason: 'U+${cp.toRadixString(16)} emitted no rects');
        for (final (l, t, r, b, color) in rects) {
          expect(l, greaterThanOrEqualTo(8.0 - 1e-6));
          expect(t, greaterThanOrEqualTo(6.0 - 1e-6));
          expect(r, lessThanOrEqualTo(16.0 + 1e-6));
          expect(b, lessThanOrEqualTo(24.0 + 1e-6));
          expect(r, greaterThan(l));
          expect(b, greaterThan(t));
          expect(color & 0xFF000000, 0xFF000000);
        }
      }
    }

    // Outside the geometric range must return false.
    expect(TerminalBlockGlyphs.canPaint(0x24FF), isFalse);
    expect(TerminalBlockGlyphs.canPaint(0x25A0), isFalse);
    expect(TerminalBlockGlyphs.canPaint('A'.codeUnitAt(0)), isFalse);
  });

  test('shades ░▒▓ blend monotonically between bg and fg', () {
    const bg = 0xFF000000;
    const fg = 0xFFFFFFFF;
    int shadeColor(int cp) {
      late int out;
      TerminalBlockGlyphs.emitRects(cp, 0, 0, 10, 20, fg, bg, 1.0, (l, t, r, b, c) => out = c);
      return out & 0xFF;
    }

    final light = shadeColor(0x2591); // ░
    final medium = shadeColor(0x2592); // ▒
    final dark = shadeColor(0x2593); // ▓
    expect(light, inInclusiveRange(60, 68));
    expect(medium, inInclusiveRange(124, 132));
    expect(dark, inInclusiveRange(188, 196));
    expect(light, lessThan(medium));
    expect(medium, lessThan(dark));
  });

  test('vertical box lines │ and ┃ connect continuously across rows without vertical gaps', () {
    const dpr = 1.5;
    const cellH = 18.0;
    for (final cp in [0x2502, 0x2503, 0x2551]) {
      final row0 = <(double, double)>[];
      final row1 = <(double, double)>[];
      final y0 = (6.0 * dpr).roundToDouble() / dpr;
      final y1 = ((6.0 + cellH) * dpr).roundToDouble() / dpr;
      final y2 = ((6.0 + 2 * cellH) * dpr).roundToDouble() / dpr;
      TerminalBlockGlyphs.emitRects(cp, 8.0, y0, 16.0, y1, 0xFFEFE9DA, 0xFF080B0A, dpr, (l, t, r, b, _) {
        row0.add((t, b));
      });
      TerminalBlockGlyphs.emitRects(cp, 8.0, y1, 16.0, y2, 0xFFEFE9DA, 0xFF080B0A, dpr, (l, t, r, b, _) {
        row1.add((t, b));
      });
      expect(row0.length, row1.length);
      for (var i = 0; i < row0.length; i++) {
        expect(row0[i].$2, closeTo(row1[i].$1, 1e-6));
      }
    }
  });
}
