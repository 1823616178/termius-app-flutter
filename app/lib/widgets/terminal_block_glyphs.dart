import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

typedef BlockRectEmitter = void Function(
  double left,
  double top,
  double right,
  double bottom,
  int argb,
);

/// Procedural, font-independent renderer for Unicode Block Elements (`U+2580..U+259F`)
/// and Box Drawing (`U+2500..U+257F`).
///
/// Rendering these geometric glyphs directly on the snapped physical-pixel cell grid
/// guarantees seamless half-block pixel art (`▀`/`▄`), continuous callout/split borders
/// (`│`/`┃`/`─`/`═`/`╭╮╯╰`), and zero font-fallback gaps at any `lineHeight` or DPI.
abstract final class TerminalBlockGlyphs {
  static const int _none = 0;
  static const int _light = 1;
  static const int _heavy = 2;
  static const int _dbl = 3;

  // Quadrant bitmasks for U+2596..U+259F: TL=1, TR=2, BL=4, BR=8.
  static const List<int> _quadrants = <int>[
    4, // U+2596 ▖
    8, // U+2597 ▗
    1, // U+2598 ▘
    13, // U+2599 ▙
    9, // U+259A ▚
    7, // U+259B ▛
    11, // U+259C ▜
    2, // U+259D ▝
    6, // U+259E ▞
    14, // U+259F ▟
  ];

  static int _pack(int l, int r, int u, int d) => (l << 6) | (r << 4) | (u << 2) | d;

  // Lookup table for straight/double/mixed Box Drawing (U+2500..U+257F).
  // Non-zero entry encodes (left<<6 | right<<4 | up<<2 | down), each 2-bit style in 0..3.
  static final Uint8List _boxArms = () {
    final t = Uint8List(128);
    void set(int cp, int l, int r, int u, int d) => t[cp - 0x2500] = _pack(l, r, u, d);

    // Basic straight lines
    set(0x2500, _light, _light, _none, _none); // ─
    set(0x2501, _heavy, _heavy, _none, _none); // ━
    set(0x2502, _none, _none, _light, _light); // │
    set(0x2503, _none, _none, _heavy, _heavy); // ┃

    // Corners (light/heavy)
    set(0x250C, _none, _light, _none, _light); // ┌
    set(0x250D, _none, _heavy, _none, _light); // ┍
    set(0x250E, _none, _light, _none, _heavy); // ┎
    set(0x250F, _none, _heavy, _none, _heavy); // ┏
    set(0x2510, _light, _none, _none, _light); // ┐
    set(0x2511, _heavy, _none, _none, _light); // ┑
    set(0x2512, _light, _none, _none, _heavy); // ┒
    set(0x2513, _heavy, _none, _none, _heavy); // ┓
    set(0x2514, _none, _light, _light, _none); // └
    set(0x2515, _none, _heavy, _light, _none); // ┕
    set(0x2516, _none, _light, _heavy, _none); // ┖
    set(0x2517, _none, _heavy, _heavy, _none); // ┗
    set(0x2518, _light, _none, _light, _none); // ┘
    set(0x2519, _heavy, _none, _light, _none); // ┙
    set(0x251A, _light, _none, _heavy, _none); // ┚
    set(0x251B, _heavy, _none, _heavy, _none); // ┛

    // Vertical + right T-junctions
    set(0x251C, _none, _light, _light, _light); // ├
    set(0x251D, _none, _heavy, _light, _light); // ┝
    set(0x251E, _none, _light, _heavy, _light); // ┞
    set(0x251F, _none, _light, _light, _heavy); // ┟
    set(0x2520, _none, _light, _heavy, _heavy); // ┠
    set(0x2521, _none, _heavy, _heavy, _light); // ┡
    set(0x2522, _none, _heavy, _light, _heavy); // ┢
    set(0x2523, _none, _heavy, _heavy, _heavy); // ┣

    // Vertical + left T-junctions
    set(0x2524, _light, _none, _light, _light); // ┤
    set(0x2525, _heavy, _none, _light, _light); // ┥
    set(0x2526, _light, _none, _heavy, _light); // ┦
    set(0x2527, _light, _none, _light, _heavy); // ┧
    set(0x2528, _light, _none, _heavy, _heavy); // ┨
    set(0x2529, _heavy, _none, _heavy, _light); // ┩
    set(0x252A, _heavy, _none, _light, _heavy); // ┪
    set(0x252B, _heavy, _none, _heavy, _heavy); // ┫

    // Horizontal + down T-junctions
    set(0x252C, _light, _light, _none, _light); // ┬
    set(0x252D, _heavy, _light, _none, _light); // ┭
    set(0x252E, _light, _heavy, _none, _light); // ┮
    set(0x252F, _heavy, _heavy, _none, _light); // ┯
    set(0x2530, _light, _light, _none, _heavy); // ┰
    set(0x2531, _heavy, _light, _none, _heavy); // ┱
    set(0x2532, _light, _heavy, _none, _heavy); // ┲
    set(0x2533, _heavy, _heavy, _none, _heavy); // ┳

    // Horizontal + up T-junctions
    set(0x2534, _light, _light, _light, _none); // ┴
    set(0x2535, _heavy, _light, _light, _none); // ┵
    set(0x2536, _light, _heavy, _light, _none); // ┶
    set(0x2537, _heavy, _heavy, _light, _none); // ┷
    set(0x2538, _light, _light, _heavy, _none); // ┸
    set(0x2539, _heavy, _light, _heavy, _none); // ┹
    set(0x253A, _light, _heavy, _heavy, _none); // ┺
    set(0x253B, _heavy, _heavy, _heavy, _none); // ┻

    // Crosses (light/heavy)
    set(0x253C, _light, _light, _light, _light); // ┼
    set(0x253D, _heavy, _light, _light, _light); // ┽
    set(0x253E, _light, _heavy, _light, _light); // ┾
    set(0x253F, _heavy, _heavy, _light, _light); // ┿
    set(0x2540, _light, _light, _heavy, _light); // ╀
    set(0x2541, _light, _light, _light, _heavy); // ╁
    set(0x2542, _light, _light, _heavy, _heavy); // ╂
    set(0x2543, _heavy, _light, _heavy, _light); // ╃
    set(0x2544, _light, _heavy, _heavy, _light); // ╄
    set(0x2545, _heavy, _light, _light, _heavy); // ╅
    set(0x2546, _light, _heavy, _light, _heavy); // ╆
    set(0x2547, _heavy, _heavy, _heavy, _light); // ╇
    set(0x2548, _heavy, _heavy, _light, _heavy); // ╈
    set(0x2549, _heavy, _light, _heavy, _heavy); // ╉
    set(0x254A, _light, _heavy, _heavy, _heavy); // ╊
    set(0x254B, _heavy, _heavy, _heavy, _heavy); // ╋

    // Double and single/double lines
    set(0x2550, _dbl, _dbl, _none, _none); // ═
    set(0x2551, _none, _none, _dbl, _dbl); // ║
    set(0x2552, _none, _dbl, _none, _light); // ╒
    set(0x2553, _none, _light, _none, _dbl); // ╓
    set(0x2554, _none, _dbl, _none, _dbl); // ╔
    set(0x2555, _dbl, _none, _none, _light); // ╕
    set(0x2556, _light, _none, _none, _dbl); // ╖
    set(0x2557, _dbl, _none, _none, _dbl); // ╗
    set(0x2558, _none, _dbl, _light, _none); // ╘
    set(0x2559, _none, _light, _dbl, _none); // ╙
    set(0x255A, _none, _dbl, _dbl, _none); // ╚
    set(0x255B, _dbl, _none, _light, _none); // ╛
    set(0x255C, _light, _none, _dbl, _none); // ╜
    set(0x255D, _dbl, _none, _dbl, _none); // ╝
    set(0x255E, _none, _dbl, _light, _light); // ╞
    set(0x255F, _none, _light, _dbl, _dbl); // ╟
    set(0x2560, _none, _dbl, _dbl, _dbl); // ╠
    set(0x2561, _dbl, _none, _light, _light); // ╡
    set(0x2562, _light, _none, _dbl, _dbl); // ╢
    set(0x2563, _dbl, _none, _dbl, _dbl); // ╣
    set(0x2564, _dbl, _dbl, _none, _light); // ╤
    set(0x2565, _light, _light, _none, _dbl); // ╥
    set(0x2566, _dbl, _dbl, _none, _dbl); // ╦
    set(0x2567, _dbl, _dbl, _light, _none); // ╧
    set(0x2568, _light, _light, _dbl, _none); // ╨
    set(0x2569, _dbl, _dbl, _dbl, _none); // ╩
    set(0x256A, _dbl, _dbl, _light, _light); // ╪
    set(0x256B, _light, _light, _dbl, _dbl); // ╫
    set(0x256C, _dbl, _dbl, _dbl, _dbl); // ╬

    // Half-lines and light/heavy transitions
    set(0x2574, _light, _none, _none, _none); // ╴
    set(0x2575, _none, _none, _light, _none); // ╵
    set(0x2576, _none, _light, _none, _none); // ╶
    set(0x2577, _none, _none, _none, _light); // ╷
    set(0x2578, _heavy, _none, _none, _none); // ╸
    set(0x2579, _none, _none, _heavy, _none); // ╹
    set(0x257A, _none, _heavy, _none, _none); // ╺
    set(0x257B, _none, _none, _none, _heavy); // ╻
    set(0x257C, _light, _heavy, _none, _none); // ╼
    set(0x257D, _none, _none, _light, _heavy); // ╽
    set(0x257E, _heavy, _light, _none, _none); // ╾
    set(0x257F, _none, _none, _heavy, _light); // ╿
    return t;
  }();

  @pragma('vm:prefer-inline')
  static bool canPaint(int cp) => cp >= 0x2500 && cp <= 0x259F;

  @pragma('vm:prefer-inline')
  static bool needsCanvasPath(int cp) => cp >= 0x256D && cp <= 0x2573;

  @pragma('vm:prefer-inline')
  static int _lightStrokePx(int cellPhysW, double dpr) {
    final scaled = (cellPhysW / 8.0).round();
    final minPx = dpr >= 1.5 ? 2 : 1;
    return math.max(minPx, scaled).clamp(1, 4);
  }

  /// Blends opaque [fg] over opaque [bg] with [alpha] in `0..255`.
  @pragma('vm:prefer-inline')
  static int _blendArgb(int bg, int fg, int alpha) {
    final inv = 255 - alpha;
    final r = (((fg >> 16) & 0xFF) * alpha + ((bg >> 16) & 0xFF) * inv + 127) ~/ 255;
    final g = (((fg >> 8) & 0xFF) * alpha + ((bg >> 8) & 0xFF) * inv + 127) ~/ 255;
    final b = ((fg & 0xFF) * alpha + (bg & 0xFF) * inv + 127) ~/ 255;
    return 0xFF000000 | (r << 16) | (g << 8) | b;
  }

  /// Emits exact physical-pixel-aligned rectangles for [cp] inside the cell `[x0, y0, x1, y1]`.
  ///
  /// Returns `true` if [cp] was fully handled by rectangles, or `false` if [paintPath]
  /// should be called (rounded corners `╭╮╯╰` and diagonals `╱╲╳`).
  static bool emitRects(
    int cp,
    double x0,
    double y0,
    double x1,
    double y1,
    int fgArgb,
    int bgArgb,
    double dpr,
    BlockRectEmitter emit,
  ) {
    final px0 = (x0 * dpr).round();
    final py0 = (y0 * dpr).round();
    final px1 = (x1 * dpr).round();
    final py1 = (y1 * dpr).round();
    final w = px1 - px0;
    final h = py1 - py0;
    if (w <= 0 || h <= 0) return true;

    void rect(int l, int t, int r, int b, int color) {
      if (r > l && b > t) {
        emit(l / dpr, t / dpr, r / dpr, b / dpr, color);
      }
    }

    if (cp >= 0x2580 && cp <= 0x259F) {
      _emitBlockElement(cp, px0, py0, px1, py1, w, h, fgArgb, bgArgb, rect);
      return true;
    }

    if (cp >= 0x2500 && cp <= 0x257F) {
      if (needsCanvasPath(cp)) return false;
      final packed = _boxArms[cp - 0x2500];
      if (packed != 0) {
        _emitBoxArms(packed, px0, py0, px1, py1, w, h, dpr, fgArgb, rect);
        return true;
      }
      _emitDashedBox(cp, px0, py0, px1, py1, w, h, dpr, fgArgb, rect);
      return true;
    }

    return false;
  }

  /// Paints rounded box corners (`╭╮╯╰`) and diagonals (`╱╲╳`) onto [canvas] aligned
  /// identically to [emitRects]'s center coordinates and stroke width.
  static void paintPath(
    ui.Canvas canvas,
    int cp,
    double x0,
    double y0,
    double x1,
    double y1,
    int fgArgb,
    double dpr,
  ) {
    final px0 = (x0 * dpr).round();
    final py0 = (y0 * dpr).round();
    final px1 = (x1 * dpr).round();
    final py1 = (y1 * dpr).round();
    final w = px1 - px0;
    final h = py1 - py0;
    if (w <= 0 || h <= 0) return;

    final light = _lightStrokePx(w, dpr);
    final vl0 = px0 + ((w - light) >> 1);
    final hl0 = py0 + ((h - light) >> 1);
    final cx = (vl0 + light * 0.5) / dpr;
    final cy = (hl0 + light * 0.5) / dpr;
    final lx0 = px0 / dpr;
    final ly0 = py0 / dpr;
    final lx1 = px1 / dpr;
    final ly1 = py1 / dpr;
    final strokeW = light / dpr;

    final paint = ui.Paint()
      ..color = ui.Color(fgArgb)
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = strokeW
      ..strokeCap = ui.StrokeCap.butt
      ..isAntiAlias = true;

    if (cp >= 0x256D && cp <= 0x2570) {
      final path = ui.Path();
      switch (cp) {
        case 0x256D: // ╭ down and right
          final r = math.min(lx1 - cx, ly1 - cy);
          path
            ..moveTo(lx1, cy)
            ..lineTo(cx + r, cy)
            ..arcToPoint(
              ui.Offset(cx, cy + r),
              radius: ui.Radius.circular(r),
              clockwise: false,
            )
            ..lineTo(cx, ly1);
        case 0x256E: // ╮ down and left
          final r = math.min(cx - lx0, ly1 - cy);
          path
            ..moveTo(lx0, cy)
            ..lineTo(cx - r, cy)
            ..arcToPoint(
              ui.Offset(cx, cy + r),
              radius: ui.Radius.circular(r),
              clockwise: true,
            )
            ..lineTo(cx, ly1);
        case 0x256F: // ╯ up and left
          final r = math.min(cx - lx0, cy - ly0);
          path
            ..moveTo(lx0, cy)
            ..lineTo(cx - r, cy)
            ..arcToPoint(
              ui.Offset(cx, cy - r),
              radius: ui.Radius.circular(r),
              clockwise: false,
            )
            ..lineTo(cx, ly0);
        case 0x2570: // ╰ up and right
          final r = math.min(lx1 - cx, cy - ly0);
          path
            ..moveTo(lx1, cy)
            ..lineTo(cx + r, cy)
            ..arcToPoint(
              ui.Offset(cx, cy - r),
              radius: ui.Radius.circular(r),
              clockwise: true,
            )
            ..lineTo(cx, ly0);
      }
      canvas.drawPath(path, paint);
      return;
    }

    canvas.save();
    canvas.clipRect(ui.Rect.fromLTRB(lx0, ly0, lx1, ly1));
    if (cp == 0x2571 || cp == 0x2573) {
      // ╱ upper-right to lower-left
      canvas.drawLine(ui.Offset(lx1, ly0), ui.Offset(lx0, ly1), paint);
    }
    if (cp == 0x2572 || cp == 0x2573) {
      // ╲ upper-left to lower-right
      canvas.drawLine(ui.Offset(lx0, ly0), ui.Offset(lx1, ly1), paint);
    }
    canvas.restore();
  }

  static void _emitBlockElement(
    int cp,
    int px0,
    int py0,
    int px1,
    int py1,
    int w,
    int h,
    int fgArgb,
    int bgArgb,
    void Function(int l, int t, int r, int b, int color) rect,
  ) {
    final midX = px0 + (w >> 1);
    final midY = py0 + (h >> 1);

    if (cp == 0x2580) {
      // ▀ Upper half block
      rect(px0, py0, px1, midY, fgArgb);
      return;
    }
    if (cp == 0x2584) {
      // ▄ Lower half block (shares exact midY with ▀)
      rect(px0, midY, px1, py1, fgArgb);
      return;
    }
    if (cp == 0x2588) {
      // █ Full block
      rect(px0, py0, px1, py1, fgArgb);
      return;
    }
    if (cp >= 0x2581 && cp <= 0x2587) {
      // ▁▂▃▅▆▇ Lower k/8 blocks
      final k = cp - 0x2580;
      final bh = ((h * k) / 8).round().clamp(1, h);
      rect(px0, py1 - bh, px1, py1, fgArgb);
      return;
    }
    if (cp == 0x258C) {
      // ▌ Left half block
      rect(px0, py0, midX, py1, fgArgb);
      return;
    }
    if (cp == 0x2590) {
      // ▐ Right half block (shares exact midX with ▌)
      rect(midX, py0, px1, py1, fgArgb);
      return;
    }
    if (cp >= 0x2589 && cp <= 0x258F) {
      // ▉▊▋▍▎▏ Left (8 - k)/8 blocks
      final eighths = 8 - (cp - 0x2588);
      final bw = ((w * eighths) / 8).round().clamp(1, w);
      rect(px0, py0, px0 + bw, py1, fgArgb);
      return;
    }
    if (cp >= 0x2591 && cp <= 0x2593) {
      // ░▒▓ Light / Medium / Dark shade blended seamlessly over bg
      final alpha = cp == 0x2591 ? 64 : (cp == 0x2592 ? 128 : 192);
      rect(px0, py0, px1, py1, _blendArgb(bgArgb, fgArgb, alpha));
      return;
    }
    if (cp == 0x2594) {
      // ▔ Upper 1/8 block
      final bh = (h / 8).round().clamp(1, h);
      rect(px0, py0, px1, py0 + bh, fgArgb);
      return;
    }
    if (cp == 0x2595) {
      // ▕ Right 1/8 block
      final bw = (w / 8).round().clamp(1, w);
      rect(px1 - bw, py0, px1, py1, fgArgb);
      return;
    }

    // U+2596..U+259F Quadrants
    final mask = _quadrants[cp - 0x2596];
    final tl = (mask & 1) != 0;
    final tr = (mask & 2) != 0;
    final bl = (mask & 4) != 0;
    final br = (mask & 8) != 0;
    if (tl && tr) {
      rect(px0, py0, px1, midY, fgArgb);
    } else {
      if (tl) rect(px0, py0, midX, midY, fgArgb);
      if (tr) rect(midX, py0, px1, midY, fgArgb);
    }
    if (bl && br) {
      rect(px0, midY, px1, py1, fgArgb);
    } else {
      if (bl) rect(px0, midY, midX, py1, fgArgb);
      if (br) rect(midX, midY, px1, py1, fgArgb);
    }
  }

  static void _emitBoxArms(
    int packed,
    int px0,
    int py0,
    int px1,
    int py1,
    int w,
    int h,
    double dpr,
    int fgArgb,
    void Function(int l, int t, int r, int b, int color) rect,
  ) {
    final l = (packed >> 6) & 3;
    final r = (packed >> 4) & 3;
    final u = (packed >> 2) & 3;
    final d = packed & 3;

    final light = _lightStrokePx(w, dpr);
    final heavy = math.min(light * 2, math.max(2, w >> 1));
    final maxGap = math.max(1, math.min(w, h) - 2 * light - 2);
    final gap = math.min(math.max(1, light), maxGap);

    final vl0 = px0 + ((w - light) >> 1);
    final vl1 = vl0 + light;
    final vh0 = px0 + ((w - heavy) >> 1);
    final vh1 = vh0 + heavy;
    final vdSpan = 2 * light + gap;
    final vdL0 = px0 + ((w - vdSpan) >> 1);
    final vdL1 = vdL0 + light;
    final vdR0 = vdL1 + gap;
    final vdR1 = vdR0 + light;

    final hl0 = py0 + ((h - light) >> 1);
    final hl1 = hl0 + light;
    final hh0 = py0 + ((h - heavy) >> 1);
    final hh1 = hh0 + heavy;
    final hdSpan = 2 * light + gap;
    final hdT0 = py0 + ((h - hdSpan) >> 1);
    final hdT1 = hdT0 + light;
    final hdB0 = hdT1 + gap;
    final hdB1 = hdB0 + light;

    final vMax = math.max(u, d);
    final hMax = math.max(l, r);

    // Outer junction bounds along X (from vertical arms) and Y (from horizontal arms).
    final jx0 = vMax == _dbl ? vdL0 : (vMax == _heavy ? vh0 : vl0);
    final jx1 = vMax == _dbl ? vdR1 : (vMax == _heavy ? vh1 : vl1);
    final jy0 = hMax == _dbl ? hdT0 : (hMax == _heavy ? hh0 : hl0);
    final jy1 = hMax == _dbl ? hdB1 : (hMax == _heavy ? hh1 : hl1);

    // Fast path for unbroken straight lines (most common: ─ ━ │ ┃ ═ ║)
    if (l == r && l != _none && u == _none && d == _none) {
      if (l == _dbl) {
        rect(px0, hdT0, px1, hdT1, fgArgb);
        rect(px0, hdB0, px1, hdB1, fgArgb);
      } else {
        final t = l == _heavy ? hh0 : hl0;
        final b = l == _heavy ? hh1 : hl1;
        rect(px0, t, px1, b, fgArgb);
      }
      return;
    }
    if (u == d && u != _none && l == _none && r == _none) {
      if (u == _dbl) {
        rect(vdL0, py0, vdL1, py1, fgArgb);
        rect(vdR0, py0, vdR1, py1, fgArgb);
      } else {
        final left = u == _heavy ? vh0 : vl0;
        final right = u == _heavy ? vh1 : vl1;
        rect(left, py0, right, py1, fgArgb);
      }
      return;
    }

    // Left arm
    if (l == _light || l == _heavy) {
      final t = l == _heavy ? hh0 : hl0;
      final b = l == _heavy ? hh1 : hl1;
      // Single left arm meeting a continuous double vertical (╢) stops at the left vertical bar.
      final endX = (r == _none && u == _dbl && d == _dbl) ? vdL1 : jx1;
      rect(px0, t, endX, b, fgArgb);
    } else if (l == _dbl) {
      final topEnd = u == _dbl ? vdL1 : (u != _none ? (u == _heavy ? vh1 : vl1) : jx1);
      final botEnd = d == _dbl ? vdL1 : (d != _none ? (d == _heavy ? vh1 : vl1) : jx1);
      rect(px0, hdT0, topEnd, hdT1, fgArgb);
      rect(px0, hdB0, botEnd, hdB1, fgArgb);
    }

    // Right arm
    if (r == _light || r == _heavy) {
      final t = r == _heavy ? hh0 : hl0;
      final b = r == _heavy ? hh1 : hl1;
      // Single right arm meeting a continuous double vertical (╟) starts at the right vertical bar.
      final startX = (l == _none && u == _dbl && d == _dbl) ? vdR0 : jx0;
      rect(startX, t, px1, b, fgArgb);
    } else if (r == _dbl) {
      final topStart = u == _dbl ? vdR0 : (u != _none ? (u == _heavy ? vh0 : vl0) : jx0);
      final botStart = d == _dbl ? vdR0 : (d != _none ? (d == _heavy ? vh0 : vl0) : jx0);
      rect(topStart, hdT0, px1, hdT1, fgArgb);
      rect(botStart, hdB0, px1, hdB1, fgArgb);
    }

    // Up arm
    if (u == _light || u == _heavy) {
      final left = u == _heavy ? vh0 : vl0;
      final right = u == _heavy ? vh1 : vl1;
      // Single up arm meeting a continuous double horizontal (╧) stops at the top horizontal bar.
      final endY = (d == _none && l == _dbl && r == _dbl) ? hdT1 : jy1;
      rect(left, py0, right, endY, fgArgb);
    } else if (u == _dbl) {
      final leftEnd = l == _dbl ? hdT1 : (l != _none ? (l == _heavy ? hh1 : hl1) : jy1);
      final rightEnd = r == _dbl ? hdT1 : (r != _none ? (r == _heavy ? hh1 : hl1) : jy1);
      rect(vdL0, py0, vdL1, leftEnd, fgArgb);
      rect(vdR0, py0, vdR1, rightEnd, fgArgb);
    }

    // Down arm
    if (d == _light || d == _heavy) {
      final left = d == _heavy ? vh0 : vl0;
      final right = d == _heavy ? vh1 : vl1;
      // Single down arm meeting a continuous double horizontal (╤) starts at the bottom horizontal bar.
      final startY = (u == _none && l == _dbl && r == _dbl) ? hdB0 : jy0;
      rect(left, startY, right, py1, fgArgb);
    } else if (d == _dbl) {
      final leftStart = l == _dbl ? hdB0 : (l != _none ? (l == _heavy ? hh0 : hl0) : jy0);
      final rightStart = r == _dbl ? hdB0 : (r != _none ? (r == _heavy ? hh0 : hl0) : jy0);
      rect(vdL0, leftStart, vdL1, py1, fgArgb);
      rect(vdR0, rightStart, vdR1, py1, fgArgb);
    }
  }

  static void _emitDashedBox(
    int cp,
    int px0,
    int py0,
    int px1,
    int py1,
    int w,
    int h,
    double dpr,
    int fgArgb,
    void Function(int l, int t, int r, int b, int color) rect,
  ) {
    final light = _lightStrokePx(w, dpr);
    final heavy = math.min(light * 2, math.max(2, w >> 1));
    final bool horizontal;
    final bool isHeavy;
    final int dashes;
    switch (cp) {
      case 0x2504: horizontal = true;  isHeavy = false; dashes = 3; // ┄
      case 0x2505: horizontal = true;  isHeavy = true;  dashes = 3; // ┅
      case 0x2506: horizontal = false; isHeavy = false; dashes = 3; // ┆
      case 0x2507: horizontal = false; isHeavy = true;  dashes = 3; // ┇
      case 0x2508: horizontal = true;  isHeavy = false; dashes = 4; // ┈
      case 0x2509: horizontal = true;  isHeavy = true;  dashes = 4; // ┉
      case 0x250A: horizontal = false; isHeavy = false; dashes = 4; // ┊
      case 0x250B: horizontal = false; isHeavy = true;  dashes = 4; // ┋
      case 0x254C: horizontal = true;  isHeavy = false; dashes = 2; // ╌
      case 0x254D: horizontal = true;  isHeavy = true;  dashes = 2; // ╍
      case 0x254E: horizontal = false; isHeavy = false; dashes = 2; // ╎
      case 0x254F: horizontal = false; isHeavy = true;  dashes = 2; // ╏
      default: return;
    }

    final thickness = isHeavy ? heavy : light;
    if (horizontal) {
      final t = py0 + ((h - thickness) >> 1);
      final b = t + thickness;
      final seg = w / dashes;
      final gapPx = math.max(1, (seg * 0.35).round());
      for (var i = 0; i < dashes; i++) {
        final s0 = px0 + (i * seg).round();
        final s1 = math.min(px1, px0 + ((i + 1) * seg).round() - gapPx);
        rect(s0, t, math.max(s0 + 1, s1), b, fgArgb);
      }
    } else {
      final l = px0 + ((w - thickness) >> 1);
      final r = l + thickness;
      final seg = h / dashes;
      final gapPx = math.max(1, (seg * 0.35).round());
      for (var i = 0; i < dashes; i++) {
        final s0 = py0 + (i * seg).round();
        final s1 = math.min(py1, py0 + ((i + 1) * seg).round() - gapPx);
        rect(l, s0, r, math.max(s0 + 1, s1), fgArgb);
      }
    }
  }
}
