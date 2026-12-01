import 'dart:convert';

enum TerminalMouseEncoding { normal, utf8, sgr }

List<int>? encodeTerminalMouse({
  required int button,
  required int column,
  required int row,
  required TerminalMouseEncoding encoding,
  bool release = false,
}) {
  if (button < 0 || column < 1 || row < 1) return null;
  if (encoding == TerminalMouseEncoding.sgr) {
    return ascii.encode(
      '\x1b[<$button;$column;$row${release ? 'm' : 'M'}',
    );
  }

  final wireButton = release ? (button & ~3) | 3 : button;
  final values = [wireButton + 32, column + 32, row + 32];
  final limit = encoding == TerminalMouseEncoding.utf8 ? 2047 : 255;
  if (values.any((value) => value > limit)) return null;

  final bytes = <int>[27, 91, 77];
  for (final value in values) {
    if (encoding == TerminalMouseEncoding.utf8 && value > 127) {
      bytes.addAll(utf8.encode(String.fromCharCode(value)));
    } else {
      bytes.add(value);
    }
  }
  return bytes;
}
