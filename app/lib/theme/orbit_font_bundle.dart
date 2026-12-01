import 'dart:io' show gzip;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/typography_preferences.dart';
import 'orbit_fonts.dart';

/// Registers fonts bundled as gzip archives, once per family used by the app.
final class OrbitFontBundle {
  final _registrations = <String, Future<void>>{};

  Future<void> loadTypography(
    PanelTypography panel,
    TerminalTypography terminal,
  ) async {
    final families = {
      'JetBrains Mono',
      'Orbit CJK Kai',
      'Orbit CJK Mono',
      ...resolvePrimaryFamilies(panel.body, FontRole.panel),
      ...resolvePrimaryFamilies(panel.bodyCjk, FontRole.panel),
      ...resolvePrimaryFamilies(panel.heading, FontRole.display),
      ...resolvePrimaryFamilies(panel.headingCjk, FontRole.display),
      ...resolvePrimaryFamilies(terminal.font, FontRole.terminal),
      ...resolvePrimaryFamilies(terminal.cjkFont, FontRole.terminal),
    };

    await Future.wait([
      for (final family in families)
        if (_fontFaces[family] case final faces?)
          _registrations.putIfAbsent(family, () => _register(family, faces)),
    ]);
  }

  Future<void> _register(String family, List<String> faces) async {
    for (final face in faces) {
      try {
        final asset = await rootBundle.load('assets/fonts/$face.ttf.gz');
        final font = await compute(
          _decompressFont,
          Uint8List.sublistView(asset),
        );
        await ui.loadFontFromList(font, fontFamily: family);
      } catch (error) {
        debugPrint('Could not load bundled font $face: $error');
      }
    }
  }
}

Uint8List _decompressFont(Uint8List data) {
  final decoded = gzip.decode(data);
  return decoded is Uint8List ? decoded : Uint8List.fromList(decoded);
}

const _fontFaces = <String, List<String>>{
  'JetBrains Mono': [
    'JetBrainsMono-400',
    'JetBrainsMono-600',
    'JetBrainsMono-700',
    'JetBrainsMono-400-italic',
  ],
  'Maple Mono': [
    'MapleMono-400',
    'MapleMono-600',
    'MapleMono-700',
    'MapleMono-400-italic',
  ],
  'Cascadia Code': [
    'CascadiaCode-400',
    'CascadiaCode-600',
    'CascadiaCode-700',
    'CascadiaCode-400-italic',
  ],
  'Cascadia Code Symbols': ['CascadiaCode-symbols2-400'],
  'Fira Code': ['FiraCode-400', 'FiraCode-600', 'FiraCode-700'],
  'Victor Mono': [
    'VictorMono-400',
    'VictorMono-600',
    'VictorMono-700',
    'VictorMono-400-italic',
  ],
  'IBM Plex Mono': [
    'IBMPlexMono-400',
    'IBMPlexMono-600',
    'IBMPlexMono-700',
    'IBMPlexMono-400-italic',
  ],
  'Geist Mono': ['GeistMono-400', 'GeistMono-600', 'GeistMono-700'],
  'Inter': ['Inter-400', 'Inter-600', 'Inter-700'],
  'Plus Jakarta Sans': [
    'PlusJakartaSans-400',
    'PlusJakartaSans-600',
    'PlusJakartaSans-700',
  ],
  'Outfit': ['Outfit-400', 'Outfit-600', 'Outfit-700'],
  'Cinzel': ['Cinzel-600', 'Cinzel-700'],
  'Orbit CJK Kai': ['LXGWWenKaiLite-Regular'],
  'Orbit CJK Mono': ['LXGWWenKaiMonoLite-Regular'],
  'Smiley Sans': ['SmileySans-Oblique'],
  'Atkinson Hyperlegible Next': [
    'AtkinsonHyperlegibleNext-400',
    'AtkinsonHyperlegibleNext-600',
    'AtkinsonHyperlegibleNext-700',
    'AtkinsonHyperlegibleNext-400-italic',
  ],
  'Bricolage Grotesque': [
    'BricolageGrotesque-400',
    'BricolageGrotesque-600',
    'BricolageGrotesque-700',
  ],
  'Crimson Text': [
    'CrimsonText-Regular',
    'CrimsonText-SemiBold',
    'CrimsonText-Bold',
    'CrimsonText-Italic',
  ],
  'Instrument Serif': ['InstrumentSerif-Regular', 'InstrumentSerif-Italic'],
  'Martian Mono': ['MartianMono-400', 'MartianMono-600', 'MartianMono-700'],
  'Source Code Pro': [
    'SourceCodePro-Regular',
    'SourceCodePro-Semibold',
    'SourceCodePro-Bold',
    'SourceCodePro-It',
  ],
  'Noto Sans SC': ['NotoSansSC-400', 'NotoSansSC-700'],
  'Noto Serif SC': ['NotoSerifSC-400', 'NotoSerifSC-700'],
  'ZCOOL XiaoWei': ['ZCOOLXiaoWei-Regular'],
  'Ma Shan Zheng': ['MaShanZheng-Regular'],
  'Sarasa Term SC': ['SarasaTermSC-Regular'],
};
