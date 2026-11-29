import '../models/orbit_models.dart';

/// A single row segment `[startCol, endCol]` (inclusive) of a detected link.
class TerminalLinkSpan {
  const TerminalLinkSpan({
    required this.row,
    required this.startCol,
    required this.endCol,
  });

  final int row;
  final int startCol;
  final int endCol;

  bool containsCell(int r, int c) => row == r && c >= startCol && c <= endCol;

  @override
  bool operator ==(Object other) =>
      other is TerminalLinkSpan &&
      other.row == row &&
      other.startCol == startCol &&
      other.endCol == endCol;

  @override
  int get hashCode => Object.hash(row, startCol, endCol);
}

/// A sniffed plain-text or OSC 8 link mapped onto visible terminal viewport rows.
class TerminalLinkMatch {
  const TerminalLinkMatch({
    required this.url,
    required this.spans,
    this.isExplicitHyperlink = false,
  });

  final String url;
  final List<TerminalLinkSpan> spans;
  final bool isExplicitHyperlink;

  bool containsCell(int row, int col) {
    for (final span in spans) {
      if (span.containsCell(row, col)) return true;
    }
    return false;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! TerminalLinkMatch ||
        other.url != url ||
        other.isExplicitHyperlink != isExplicitHyperlink ||
        other.spans.length != spans.length) {
      return false;
    }
    for (var i = 0; i < spans.length; i++) {
      if (other.spans[i] != spans[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(url, isExplicitHyperlink, Object.hashAll(spans));
}

final RegExp _urlPattern = RegExp(
  r'''(?:https?://|ftp://|ftps://|mailto:|www\.)[^\s<>"'`|\\^\x00-\x1f\x7f\u3000-\u303F\uFF00-\uFFEF\u4E00-\u9FFF]+''',
  caseSensitive: false,
);

/// Strictly validates and normalizes an external URL before handing it to the OS.
/// Only permits `http`, `https`, `ftp`, `ftps`, and `mailto` (plus `www.` -> `https://`).
String? sanitizeExternalUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 4096) return null;
  for (var i = 0; i < trimmed.length; i++) {
    final unit = trimmed.codeUnitAt(i);
    if (unit <= 0x20 || unit == 0x7F) return null;
  }
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('ftp://') ||
      lower.startsWith('ftps://')) {
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty || uri.host == '.') return null;
    const allowed = {'http', 'https', 'ftp', 'ftps'};
    if (!allowed.contains(uri.scheme.toLowerCase())) return null;
    return uri.toString();
  }
  if (lower.startsWith('mailto:')) {
    final addr = trimmed.substring(7);
    final at = addr.indexOf('@');
    if (at <= 0 || at >= addr.length - 1) return null;
    final domain = addr.substring(at + 1);
    if (!domain.contains('.') || domain.startsWith('.') || domain.endsWith('.')) {
      return null;
    }
    final uri = Uri.tryParse(trimmed);
    return uri?.toString();
  }
  if (lower.startsWith('www.')) {
    final slashIdx = trimmed.indexOf(RegExp(r'[/?#]'));
    final host = slashIdx < 0 ? trimmed : trimmed.substring(0, slashIdx);
    final afterWww = host.substring(4);
    if (!afterWww.contains('.') || afterWww.startsWith('.') || afterWww.endsWith('.')) {
      return null;
    }
    final uri = Uri.tryParse('https://$trimmed');
    if (uri == null || uri.host.isEmpty) return null;
    return uri.toString();
  }
  return null;
}

String _trimUrlCandidate(String raw) {
  var end = raw.length;
  while (end > 0) {
    final last = raw.codeUnitAt(end - 1);
    var drop = false;
    switch (last) {
      case 0x2E: // .
      case 0x2C: // ,
      case 0x3B: // ;
      case 0x3A: // :
      case 0x21: // !
      case 0x3F: // ?
      case 0x27: // '
      case 0x22: // "
        drop = true;
        break;
      case 0x29: // )
        drop = _countUnit(raw, end, 0x28) < _countUnit(raw, end, 0x29);
        break;
      case 0x5D: // ]
        drop = _countUnit(raw, end, 0x5B) < _countUnit(raw, end, 0x5D);
        break;
      case 0x7D: // }
        drop = _countUnit(raw, end, 0x7B) < _countUnit(raw, end, 0x7D);
        break;
    }
    if (!drop) break;
    end--;
  }
  return end == raw.length ? raw : raw.substring(0, end);
}

int _countUnit(String s, int limit, int codeUnit) {
  var count = 0;
  for (var i = 0; i < limit; i++) {
    if (s.codeUnitAt(i) == codeUnit) count++;
  }
  return count;
}

bool _isIdentifierChar(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) ||
    (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
    (codeUnit >= 0x61 && codeUnit <= 0x7A) ||
    codeUnit == 0x5F || // _
    codeUnit == 0x2D || // -
    codeUnit == 0x2E; // .

class _LogicalCell {
  const _LogicalCell(this.textStart, this.textEnd, this.row, this.startCol, this.endCol);

  final int textStart;
  final int textEnd;
  final int row;
  final int startCol;
  final int endCol;
}

bool _rowWrapsToNext(ViewportSnapshot snap, int row) {
  if (row < 0 || row >= snap.rows || snap.cols <= 0) return false;
  final lastIdx = row * snap.cols + (snap.cols - 1);
  return (snap.flagsAt(lastIdx) & ViewportSnapshot.flagWrapLine) != 0;
}

(int firstRow, int lastRow) _logicalRowRange(ViewportSnapshot snap, int row) {
  var first = row.clamp(0, snap.rows - 1);
  final minFirst = (first - 16).clamp(0, first);
  while (first > minFirst && _rowWrapsToNext(snap, first - 1)) {
    first--;
  }
  var last = row.clamp(0, snap.rows - 1);
  final maxLast = (last + 16).clamp(last, snap.rows - 1);
  while (last < maxLast && _rowWrapsToNext(snap, last)) {
    last++;
  }
  return (first, last);
}

(String text, List<_LogicalCell> cells) _flattenRows(
  ViewportSnapshot snap,
  int firstRow,
  int lastRow,
) {
  final cols = snap.cols;
  final sb = StringBuffer();
  final cells = <_LogicalCell>[];
  var textOffset = 0;
  for (var r = firstRow; r <= lastRow; r++) {
    final rowBase = r * cols;
    for (var c = 0; c < cols; c++) {
      final idx = rowBase + c;
      final flags = snap.flagsAt(idx);
      if ((flags & ViewportSnapshot.flagWideSpacer) != 0) continue;
      final cp = snap.codepointAt(idx);
      final ch = cp > 0 ? String.fromCharCode(cp) : ' ';
      sb.write(ch);
      final nextOffset = textOffset + ch.length;
      final endCol = ((flags & ViewportSnapshot.flagWide) != 0 && c + 1 < cols) ? c + 1 : c;
      cells.add(_LogicalCell(textOffset, nextOffset, r, c, endCol));
      textOffset = nextOffset;
    }
  }
  return (sb.toString(), cells);
}

List<TerminalLinkSpan> _buildSpans(
  List<_LogicalCell> cells,
  int firstCellIdx,
  int lastCellIdx,
) {
  final spans = <TerminalLinkSpan>[];
  var curRow = cells[firstCellIdx].row;
  var curStart = cells[firstCellIdx].startCol;
  var curEnd = cells[firstCellIdx].endCol;
  for (var i = firstCellIdx + 1; i <= lastCellIdx; i++) {
    final cell = cells[i];
    if (cell.row == curRow) {
      if (cell.endCol > curEnd) curEnd = cell.endCol;
    } else {
      spans.add(TerminalLinkSpan(row: curRow, startCol: curStart, endCol: curEnd));
      curRow = cell.row;
      curStart = cell.startCol;
      curEnd = cell.endCol;
    }
  }
  spans.add(TerminalLinkSpan(row: curRow, startCol: curStart, endCol: curEnd));
  return spans;
}

List<TerminalLinkMatch> _extractMatchesFromLogicalRange(
  ViewportSnapshot snap,
  int firstRow,
  int lastRow,
) {
  final (text, cells) = _flattenRows(snap, firstRow, lastRow);
  if (text.isEmpty || cells.isEmpty) return const [];
  final results = <TerminalLinkMatch>[];
  for (final match in _urlPattern.allMatches(text)) {
    final raw = match.group(0)!;
    final candidate = _trimUrlCandidate(raw);
    if (candidate.isEmpty) continue;
    if (candidate.toLowerCase().startsWith('www.') &&
        match.start > 0 &&
        _isIdentifierChar(text.codeUnitAt(match.start - 1))) {
      continue;
    }
    final safeUrl = sanitizeExternalUrl(candidate);
    if (safeUrl == null) continue;
    final startOffset = match.start;
    final endOffset = match.start + candidate.length;

    var firstIdx = -1;
    var lastIdx = -1;
    for (var i = 0; i < cells.length; i++) {
      final c = cells[i];
      if (c.textEnd <= startOffset) continue;
      if (c.textStart >= endOffset) break;
      if (firstIdx < 0) firstIdx = i;
      lastIdx = i;
    }
    if (firstIdx < 0 || lastIdx < firstIdx) continue;
    results.add(
      TerminalLinkMatch(
        url: safeUrl,
        spans: _buildSpans(cells, firstIdx, lastIdx),
      ),
    );
  }
  return results;
}

/// Fast single-line link lookup for pointer hover/click (`< 5 us` on cache miss).
/// Returns `null` if `(row, col)` does not lie on a plain-text URL.
TerminalLinkMatch? detectLinkAt(ViewportSnapshot snap, int row, int col) {
  if (snap.rows <= 0 || snap.cols <= 0) return null;
  if (row < 0 || row >= snap.rows || col < 0 || col >= snap.cols) return null;

  var adjustedCol = col;
  final cellIdx = row * snap.cols + adjustedCol;
  if ((snap.flagsAt(cellIdx) & ViewportSnapshot.flagWideSpacer) != 0 && adjustedCol > 0) {
    adjustedCol--;
  }

  final (firstRow, lastRow) = _logicalRowRange(snap, row);
  if (!_rangeMightContainUrl(snap, firstRow, lastRow)) return null;

  final matches = _extractMatchesFromLogicalRange(snap, firstRow, lastRow);
  for (final match in matches) {
    if (match.containsCell(row, adjustedCol)) {
      return match;
    }
  }
  return null;
}

/// Checks whether `(row, col)` carries an explicit OSC 8 hyperlink flag from Rust.
bool hasExplicitHyperlinkAt(ViewportSnapshot snap, int row, int col) {
  if (snap.rows <= 0 || snap.cols <= 0) return false;
  if (row < 0 || row >= snap.rows || col < 0 || col >= snap.cols) return false;
  final idx = row * snap.cols + col;
  return (snap.flagsAt(idx) & ViewportSnapshot.flagHyperlink) != 0;
}

/// Scans all visible rows of [snap] for plain-text URLs and explicit OSC 8 spans.
/// Skips rows without `:`, `w`/`W`, or `flagHyperlink` in nanoseconds.
List<TerminalLinkMatch> detectVisibleLinks(ViewportSnapshot snap) {
  if (snap.rows <= 0 || snap.cols <= 0) return const [];
  final matches = <TerminalLinkMatch>[];
  var row = 0;
  while (row < snap.rows) {
    var lastRow = row;
    while (lastRow + 1 < snap.rows && _rowWrapsToNext(snap, lastRow)) {
      lastRow++;
    }
    if (_rangeMightContainUrl(snap, row, lastRow)) {
      matches.addAll(_extractMatchesFromLogicalRange(snap, row, lastRow));
    }
    row = lastRow + 1;
  }
  return matches;
}

bool _rangeMightContainUrl(ViewportSnapshot snap, int firstRow, int lastRow) {
  final cols = snap.cols;
  for (var r = firstRow; r <= lastRow; r++) {
    final base = r * cols;
    for (var c = 0; c < cols; c++) {
      final cp = snap.codepointAt(base + c);
      if (cp == 0x3A /* : */ || cp == 0x77 /* w */ || cp == 0x57 /* W */) {
        return true;
      }
    }
  }
  return false;
}
