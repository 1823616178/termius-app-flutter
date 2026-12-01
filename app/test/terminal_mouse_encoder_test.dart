import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/utils/terminal_mouse.dart';

void main() {
  test('encodes SGR press, release, wheel, modifiers and coordinates', () {
    String encoded(int button, {bool release = false}) => ascii.decode(
          encodeTerminalMouse(
            button: button,
            column: 300,
            row: 120,
            encoding: TerminalMouseEncoding.sgr,
            release: release,
          )!,
        );

    expect(encoded(0), '\x1b[<0;300;120M');
    expect(encoded(2, release: true), '\x1b[<2;300;120m');
    expect(encoded(64), '\x1b[<64;300;120M');
    expect(encoded(65 + 16 + 8), '\x1b[<89;300;120M');
  });

  test('encodes legacy raw bytes and UTF8 extended coordinates', () {
    expect(
      encodeTerminalMouse(
        button: 2,
        column: 100,
        row: 90,
        encoding: TerminalMouseEncoding.normal,
        release: true,
      ),
      [27, 91, 77, 35, 132, 122],
    );
    expect(
      encodeTerminalMouse(
        button: 0,
        column: 300,
        row: 120,
        encoding: TerminalMouseEncoding.utf8,
      ),
      [
        27,
        91,
        77,
        32,
        ...utf8.encode(String.fromCharCode(332)),
        ...utf8.encode(String.fromCharCode(152)),
      ],
    );
    expect(
      encodeTerminalMouse(
        button: 0,
        column: 300,
        row: 120,
        encoding: TerminalMouseEncoding.normal,
      ),
      isNull,
    );
  });

  test('rejects invalid coordinates and unsupported legacy values', () {
    expect(
      encodeTerminalMouse(
        button: -1,
        column: 1,
        row: 1,
        encoding: TerminalMouseEncoding.sgr,
      ),
      isNull,
    );
    expect(
      encodeTerminalMouse(
        button: 0,
        column: 0,
        row: 1,
        encoding: TerminalMouseEncoding.sgr,
      ),
      isNull,
    );
    expect(
      encodeTerminalMouse(
        button: 0,
        column: 2016,
        row: 1,
        encoding: TerminalMouseEncoding.utf8,
      ),
      isNull,
    );
  });
}
