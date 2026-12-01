import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import '../models/orbit_models.dart';
import '../models/typography_preferences.dart';
import '../theme/orbit_fonts.dart';

typedef TerminalAtlasFontSpec = ({
  FontChoice font,
  FontChoice cjkFont,
  double size,
  double height,
  double spacing,
  int weight,
  int boldWeight,
  bool ligatures,
  double devicePixelRatio,
});

/// Shared font styles and grid metrics for both terminal drawing paths.
final class TerminalGlyphLayout {
  TerminalGlyphLayout(this.spec) {
    final families = resolveFontStack(
      spec.font,
      FontRole.terminal,
      cjkChoice: spec.cjkFont,
    );
    fontFamily = families.first;
    fontFallback = families.skip(1).toList(growable: false);

    final measure = layoutParagraph('0000000000', 0);
    cellWidth = (measure.maxIntrinsicWidth / 10.0 + spec.spacing).clamp(4.0, 40.0);
    cellHeight = measure.height.clamp(8.0, 80.0);
    measure.dispose();
  }

  final TerminalAtlasFontSpec spec;
  late final String fontFamily;
  late final List<String> fontFallback;
  late final double cellWidth;
  late final double cellHeight;

  ui.Paragraph layoutParagraph(
    String text,
    int flags, {
    double scale = 1.0,
    Color color = const Color(0xFFFFFFFF),
  }) {
    final bold = (flags & ViewportSnapshot.flagBold) != 0;
    final italic = (flags & ViewportSnapshot.flagItalic) != 0;
    final scaledSize = spec.size * scale;
    final pb = ui.ParagraphBuilder(
      ui.ParagraphStyle(
        fontFamily: fontFamily,
        fontSize: scaledSize,
        height: spec.height,
        maxLines: 1,
      ),
    )
      ..pushStyle(
        ui.TextStyle(
          color: color,
          fontFamily: fontFamily,
          fontFamilyFallback: fontFallback,
          fontSize: scaledSize,
          height: spec.height,
          fontWeight: typographyWeight(bold ? spec.boldWeight : spec.weight),
          fontStyle: italic ? FontStyle.italic : FontStyle.normal,
          fontFeatures: [
            ui.FontFeature('liga', spec.ligatures ? 1 : 0),
            ui.FontFeature('calt', spec.ligatures ? 1 : 0),
          ],
        ),
      )
      ..addText(text);
    return pb.build()..layout(const ui.ParagraphConstraints(width: double.infinity));
  }

  static void drawParagraph(
    Canvas canvas,
    ui.Paragraph paragraph,
    double x,
    double y,
    double width,
    double spanWidth,
  ) {
    if (width > spanWidth) {
      canvas.save();
      canvas.translate(x, y);
      canvas.scale(spanWidth / width, 1.0);
      canvas.drawParagraph(paragraph, Offset.zero);
      canvas.restore();
    } else {
      final dx = width > 0 ? (spanWidth - width) * 0.5 : 0.0;
      canvas.drawParagraph(paragraph, Offset(x + dx, y));
    }
  }
}

/// Pre-packed glyph coordinates inside a GPU [ui.Image] atlas page.
final class GlyphSprite {
  GlyphSprite({
    required this.pageIndex,
    required this.srcLeft,
    required this.srcTop,
    required this.srcRight,
    required this.srcBottom,
    required this.isColor,
  });

  final int pageIndex;
  final double srcLeft;
  final double srcTop;
  final double srcRight;
  final double srcBottom;
  final bool isColor;
}

final class _PendingBake {
  const _PendingBake({
    required this.paragraph,
    required this.physLeft,
    required this.physTop,
    required this.targetPhysWidth,
    required this.intrinsicPhysWidth,
  });

  final ui.Paragraph paragraph;
  final double physLeft;
  final double physTop;
  final double targetPhysWidth;
  final double intrinsicPhysWidth;
}

final class _AtlasPage {
  _AtlasPage(this.size);

  final int size;
  ui.Image? image;
  int cursorX = 1;
  int cursorY = 1;
  int rowHeight = 0;
  final List<_PendingBake> pending = [];

  (int left, int top)? allocate(int width, int height) {
    const pad = 1;
    final neededW = width + pad;
    final neededH = height + pad;
    if (neededW > size - 1 || neededH > size - 1) return null;
    if (cursorX + neededW > size) {
      cursorX = 1;
      cursorY += rowHeight + pad;
      rowHeight = 0;
    }
    if (cursorY + neededH > size) {
      return null;
    }
    final left = cursorX;
    final top = cursorY;
    cursorX += neededW;
    if (height > rowHeight) rowHeight = height;
    return (left, top);
  }

  void flush() {
    if (pending.isEmpty) return;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final prev = image;
    if (prev != null) {
      canvas.drawImage(
        prev,
        Offset.zero,
        Paint()
          ..blendMode = BlendMode.src
          ..filterQuality = FilterQuality.none,
      );
    }
    for (final item in pending) {
      TerminalGlyphLayout.drawParagraph(
        canvas,
        item.paragraph,
        item.physLeft,
        item.physTop,
        item.intrinsicPhysWidth,
        item.targetPhysWidth,
      );
      item.paragraph.dispose();
    }
    pending.clear();
    final pic = recorder.endRecording();
    final nextImage = pic.toImageSync(size, size);
    pic.dispose();
    prev?.dispose();
    image = nextImage;
  }

  void dispose() {
    for (final item in pending) {
      item.paragraph.dispose();
    }
    pending.clear();
    image?.dispose();
    image = null;
  }
}

/// GPU texture glyph atlas decoupled from foreground color (`fgArgb`).
///
/// Monochrome glyphs are rasterized once in opaque white (`0xFFFFFFFF`) at exact
/// physical-pixel resolution (`fontSize * devicePixelRatio`) and tinted per-cell
/// on the GPU via `Canvas.drawRawAtlas(..., BlendMode.modulate)`.
final class TerminalGlyphAtlas {
  TerminalGlyphAtlas(TerminalAtlasFontSpec spec) : this.withLayout(TerminalGlyphLayout(spec));

  TerminalGlyphAtlas.withLayout(this._layout) {
    _dpr = spec.devicePixelRatio.clamp(1.0, 4.0);
    _physCellW = (cellWidth * _dpr).ceil().clamp(4, 256);
    _physCellW2 = (cellWidth * 2.0 * _dpr).ceil().clamp(8, 512);
    _physCellH = (cellHeight * _dpr).ceil().clamp(8, 256);

    final minDim = math.max(_physCellW2 * 8, _physCellH * 16);
    _pageSize = minDim <= 1024 ? 1024 : 2048;

    // Create pinned Page 0 and pre-warm printable ASCII (normal + bold) in a single GPU pass.
    _pages.add(_AtlasPage(_pageSize));
    _prewarmAscii();
  }

  static const int maxPages = 6;
  static const int _styleMask = ViewportSnapshot.flagBold | ViewportSnapshot.flagItalic;

  final TerminalGlyphLayout _layout;
  TerminalAtlasFontSpec get spec => _layout.spec;
  double get cellWidth => _layout.cellWidth;
  double get cellHeight => _layout.cellHeight;
  late final double _dpr;
  late final int _physCellW;
  late final int _physCellW2;
  late final int _physCellH;
  late final int _pageSize;

  final List<_AtlasPage> _pages = [];

  // O(1) zero-allocation table for printable ASCII (4 style combinations x 128 codepoints).
  final List<GlyphSprite?> _asciiTable = List<GlyphSprite?>.filled(4 * 128, null, growable: false);

  // Unboxed SMI int-keyed map `(codepoint << 2) | styleIndex` for CJK, symbols, Nerd Fonts, Emoji.
  final Map<int, GlyphSprite> _codepointMap = <int, GlyphSprite>{};

  // Unboxed 58-bit int-keyed map for up to 8-char ASCII operator ligature runs (`=>`, `!==`, `->`).
  final Map<int, GlyphSprite> _ligatureIntMap = <int, GlyphSprite>{};
  final Map<(String, int), GlyphSprite> _ligatureStrMap = <(String, int), GlyphSprite>{};

  double get scaleToLogical => 1.0 / _dpr;
  int get pageCount => _pages.length;

  ui.Image? pageImage(int index) => index < _pages.length ? _pages[index].image : null;

  @pragma('vm:prefer-inline')
  static int _styleIndex(int flags) {
    final bits = flags & _styleMask;
    // ViewportSnapshot.flagBold == 1, flagItalic == 2 => bits is already in 0..3.
    return bits;
  }

  @pragma('vm:prefer-inline')
  static bool _isColorEmoji(int cp) {
    return (cp >= 0x1F000 && cp <= 0x1FAFF) || (cp >= 0x2600 && cp <= 0x27BF);
  }

  void _prewarmAscii() {
    for (final flags in const [0, ViewportSnapshot.flagBold]) {
      final sIdx = _styleIndex(flags);
      for (var cp = 0x21; cp <= 0x7E; cp++) {
        final sprite = _bakeGlyph(
          String.fromCharCode(cp),
          flags: flags,
          spanCells: 1,
          isColor: false,
        );
        _asciiTable[(sIdx << 7) | cp] = sprite;
      }
    }
    flushPending();
  }

  /// Resolves a single-codepoint glyph sprite without allocating Strings on cache hits.
  @pragma('vm:prefer-inline')
  GlyphSprite resolveCodepoint(int cp, int flags, {VoidCallback? beforeRecycle}) {
    final sIdx = _styleIndex(flags);
    final wide = (flags & ViewportSnapshot.flagWide) != 0;
    if (!wide && cp < 128) {
      final asciiIdx = (sIdx << 7) | cp;
      final hit = _asciiTable[asciiIdx];
      if (hit != null) return hit;
      final baked = _bakeGlyph(
        String.fromCharCode(cp),
        flags: flags,
        beforeRecycle: beforeRecycle,
        spanCells: 1,
        isColor: false,
      );
      _asciiTable[asciiIdx] = baked;
      return baked;
    }

    final key = (cp << 3) | (wide ? 4 : 0) | sIdx;
    final hit = _codepointMap[key];
    if (hit != null) return hit;

    final baked = _bakeGlyph(
      String.fromCharCode(cp),
      flags: flags,
      beforeRecycle: beforeRecycle,
      spanCells: wide ? 2 : 1,
      isColor: _isColorEmoji(cp),
    );
    _codepointMap[key] = baked;
    return baked;
  }

  /// Resolves a multi-cell ASCII operator ligature run directly from [snap] with 0 String
  /// allocations on cache hits for runs up to 8 characters (`=>`, `!==`, `->`, `::`, `<=>`).
  GlyphSprite resolveOperatorRun(ViewportSnapshot snap, int startIdx, int len, int flags, {VoidCallback? beforeRecycle}) {
    final sIdx = _styleIndex(flags);
    if (len <= 8) {
      var packed = sIdx;
      for (var i = 0; i < len; i++) {
        final cp = snap.codepointAt(startIdx + i) - 0x20;
        packed = (packed << 7) | (cp & 0x7F);
      }
      // Mix run length into top bits so different lengths cannot collide when sIdx == 0.
      packed = (len << 58) | packed;
      final hit = _ligatureIntMap[packed];
      if (hit != null) return hit;

      final text = String.fromCharCodes([
        for (var i = 0; i < len; i++) snap.codepointAt(startIdx + i),
      ]);
      final baked = _bakeGlyph(text, flags: flags, beforeRecycle: beforeRecycle, spanCells: len, isColor: false);
      _ligatureIntMap[packed] = baked;
      return baked;
    }

    final text = String.fromCharCodes([
      for (var i = 0; i < len; i++) snap.codepointAt(startIdx + i),
    ]);
    final key = (text, sIdx);
    final hit = _ligatureStrMap[key];
    if (hit != null) return hit;
    final baked = _bakeGlyph(text, flags: flags, beforeRecycle: beforeRecycle, spanCells: len, isColor: false);
    _ligatureStrMap[key] = baked;
    return baked;
  }

  GlyphSprite _bakeGlyph(
    String text, {
    required int flags,
    required int spanCells,
    required bool isColor,
    VoidCallback? beforeRecycle,
  }) {
    final physW = spanCells == 1
        ? _physCellW
        : (spanCells == 2 ? _physCellW2 : (cellWidth * spanCells * _dpr).ceil());
    final physH = _physCellH;

    var pageIdx = _pages.length - 1;
    var slot = _pages[pageIdx].allocate(physW, physH);

    if (slot == null) {
      if (_pages.length >= maxPages) {
        beforeRecycle?.call();
        _evictDynamicPages();
      }
      final nextPage = _AtlasPage(_pageSize);
      _pages.add(nextPage);
      pageIdx = _pages.length - 1;
      slot = nextPage.allocate(physW, physH)!;
    }

    final (left, top) = slot;
    final para = _layout.layoutParagraph(text, flags, scale: _dpr);
    _pages[pageIdx].pending.add(
      _PendingBake(
        paragraph: para,
        physLeft: left.toDouble(),
        physTop: top.toDouble(),
        targetPhysWidth: physW.toDouble(),
        intrinsicPhysWidth: para.maxIntrinsicWidth,
      ),
    );

    return GlyphSprite(
      pageIndex: pageIdx,
      srcLeft: left.toDouble(),
      srcTop: top.toDouble(),
      srcRight: (left + physW).toDouble(),
      srcBottom: (top + physH).toDouble(),
      isColor: isColor,
    );
  }

  void _evictDynamicPages() {
    // Keep Page 0 (pinned ASCII) intact; recycle dynamic CJK/symbol pages cleanly.
    for (var i = 1; i < _pages.length; i++) {
      _pages[i].dispose();
    }
    _pages.removeRange(1, _pages.length);
    for (var i = 0; i < _asciiTable.length; i++) {
      final sp = _asciiTable[i];
      if (sp != null && sp.pageIndex != 0) {
        _asciiTable[i] = null;
      }
    }
    _codepointMap.removeWhere((_, sprite) => sprite.pageIndex != 0);
    _ligatureIntMap.removeWhere((_, sprite) => sprite.pageIndex != 0);
    _ligatureStrMap.removeWhere((_, sprite) => sprite.pageIndex != 0);
  }

  /// Commits all newly missed glyphs of the current frame to GPU textures in at most
  /// 1 `toImageSync` call per dirty page (0 calls during steady-state scrolling).
  void flushPending() {
    for (var i = 0; i < _pages.length; i++) {
      if (_pages[i].pending.isNotEmpty) {
        _pages[i].flush();
      }
    }
  }

  void dispose() {
    for (final page in _pages) {
      page.dispose();
    }
    _pages.clear();
    _codepointMap.clear();
    _ligatureIntMap.clear();
    _ligatureStrMap.clear();
    _asciiTable.fillRange(0, _asciiTable.length, null);
  }
}
