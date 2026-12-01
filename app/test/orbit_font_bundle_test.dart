import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/models/typography_preferences.dart';
import 'package:graphite_orbit/theme/orbit_font_bundle.dart';
import 'package:graphite_orbit/theme/orbit_fonts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'compressed fonts render Latin, Chinese and monospace text offline',
    () async {
      const panel = PanelTypography(
        heading: (id: 'embedded-instrument-serif', custom: ''),
        headingCjk: (id: 'embedded-noto-serif-sc', custom: ''),
      );
      const terminal = TerminalTypography(
        font: (id: 'embedded-source-code-pro', custom: ''),
        cjkFont: (id: 'system-sarasa-term-sc', custom: ''),
      );
      final heading = resolveFontStack(
        panel.heading,
        FontRole.display,
        cjkChoice: panel.headingCjk,
      );
      final chineseBefore = await _glyphPixels('中文标题', heading);
      final bundle = OrbitFontBundle();
      await bundle.loadTypography(panel, terminal);

      expect(_width('i', heading), lessThan(_width('W', heading)));
      expect(await _glyphPixels('中文标题', heading), isNot(equals(chineseBefore)));
      expect(
        await _glyphPixels('中文标题', heading),
        equals(
          await _glyphPixels('中文标题', const [
            'Instrument Serif',
            'Noto Serif SC',
          ]),
        ),
      );
      final mono = resolveFontStack(
        terminal.font,
        FontRole.terminal,
        cjkChoice: terminal.cjkFont,
      );
      expect(_width('i', mono), closeTo(_width('W', mono), 0.01));
      const sarasa = ['Sarasa Term SC'];
      expect(_width('中', sarasa), closeTo(2 * _width('A', sarasa), 0.01));
    },
  );
}

TextPainter _measure(String text, List<String> families) => TextPainter(
  text: TextSpan(
    text: text,
    style: TextStyle(
      color: const Color(0xffffffff),
      fontFamily: families.first,
      fontFamilyFallback: families.skip(1).toList(),
      fontSize: 24,
    ),
  ),
  textDirection: TextDirection.ltr,
)..layout();

double _width(String text, List<String> families) {
  final painter = _measure(text, families);
  final width = painter.width;
  painter.dispose();
  return width;
}

Future<List<int>> _glyphPixels(String text, List<String> families) async {
  final painter = _measure(text, families);
  final recorder = ui.PictureRecorder();
  painter.paint(ui.Canvas(recorder), Offset.zero);
  painter.dispose();
  final picture = recorder.endRecording();
  final image = picture.toImageSync(120, 60);
  picture.dispose();
  try {
    final pixels = (await image.toByteData())!;
    return pixels.buffer.asUint8List(
      pixels.offsetInBytes,
      pixels.lengthInBytes,
    );
  } finally {
    image.dispose();
  }
}
