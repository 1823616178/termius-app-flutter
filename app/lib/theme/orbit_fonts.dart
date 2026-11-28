import 'dart:io';

import 'package:flutter/painting.dart';

import '../models/typography_preferences.dart';

typedef FontPreset = ({String family, Set<FontRole> roles});

const _terminal = {FontRole.terminal};
const _panel = {FontRole.panel, FontRole.display};
const _display = {FontRole.display};
const _all = {FontRole.terminal, FontRole.panel, FontRole.display};

const fontPresets = <String, FontPreset>{
  'embedded-jetbrains-mono': (family: 'JetBrains Mono', roles: _all),
  'embedded-maple-mono': (family: 'Maple Mono', roles: _all),
  'embedded-cascadia-code': (family: 'Cascadia Code', roles: _terminal),
  'embedded-fira-code': (family: 'Fira Code', roles: _terminal),
  'embedded-victor-mono': (family: 'Victor Mono', roles: _terminal),
  'embedded-ibm-plex-mono': (family: 'IBM Plex Mono', roles: _all),
  'embedded-geist-mono': (family: 'Geist Mono', roles: _all),
  'embedded-lxgw-wenkai-mono': (family: 'Orbit CJK Mono', roles: _all),
  'embedded-lxgw-wenkai': (family: 'Orbit CJK Kai', roles: _all),
  'embedded-smiley-sans': (family: 'Smiley Sans', roles: _all),
  'embedded-inter': (family: 'Inter', roles: _panel),
  'embedded-plus-jakarta': (family: 'Plus Jakarta Sans', roles: _panel),
  'embedded-outfit': (family: 'Outfit', roles: _panel),
  'embedded-cinzel': (family: 'Cinzel', roles: _display),
  'system-default-ui': (family: 'Segoe UI Variable', roles: _panel),
  'system-default-display': (family: 'STZhongsong', roles: _display),
  'system-consolas': (family: 'Consolas', roles: _terminal),
  'system-cascadia-mono': (family: 'Cascadia Mono', roles: _terminal),
  'system-microsoft-yahei': (family: 'Microsoft YaHei UI', roles: _panel),
  'system-kaiti': (family: 'KaiTi', roles: _all),
  'system-fangsong': (family: 'FangSong', roles: _all),
};

Iterable<String> systemFontIds(FontRole role) {
  final terminal = role == FontRole.terminal;
  final families = Platform.isMacOS
      ? (terminal
            ? ['Menlo', 'Monaco', 'SF Mono']
            : ['PingFang SC', 'Helvetica Neue', 'STSong'])
      : Platform.isAndroid
      ? (terminal
            ? ['Droid Sans Mono', 'Roboto Mono', 'Noto Sans Mono']
            : ['Roboto', 'Noto Sans CJK SC', 'Noto Serif'])
      : Platform.isLinux
      ? (terminal
            ? ['DejaVu Sans Mono', 'Liberation Mono', 'Ubuntu Mono']
            : ['Noto Sans CJK SC', 'Cantarell', 'Ubuntu'])
      : (terminal
            ? ['Courier New', 'Cascadia Code']
            : ['Segoe UI', 'DengXian']);
  return families.map((family) => 'os:$family');
}

const _uiFallback = [
  'Segoe UI Variable',
  'Segoe UI',
  'Roboto',
  'Microsoft YaHei UI',
  'PingFang SC',
  'Noto Sans CJK SC',
  'Orbit CJK Kai',
  'sans-serif',
];
const _headingFallback = [
  'STZhongsong',
  'Noto Serif SC',
  'Source Han Serif SC',
  'FangSong',
  'KaiTi',
  'Orbit CJK Kai',
  'serif',
];
const _terminalFallback = [
  'JetBrains Mono',
  'Orbit CJK Mono',
  'Sarasa Term SC',
  'Cascadia Mono',
  'Consolas',
  'Microsoft YaHei UI',
  'PingFang SC',
  'Noto Sans Mono CJK SC',
  'monospace',
];

List<String> resolveFontStack(
  FontChoice choice,
  FontRole role, {
  List<String>? panelStack,
}) {
  if (choice.id == 'follow-panel' && panelStack != null) return panelStack;
  final fallback = switch (role) {
    FontRole.terminal => _terminalFallback,
    FontRole.panel => _uiFallback,
    FontRole.display => _headingFallback,
  };
  final preset = fontPresets[choice.id];
  final primary = switch (choice.id) {
    'custom' =>
      choice.custom
          .split(',')
          .map(_customFamily)
          .where((family) => family.isNotEmpty),
    final id when id.startsWith('os:') && id.length > 3 => [id.substring(3)],
    _ when preset != null && preset.roles.contains(role) => [preset.family],
    _ => const <String>[],
  };
  return {
    ...primary,
    if (choice.id == 'embedded-cascadia-code') 'Cascadia Code Symbols',
    ...fallback,
  }.toList(growable: false);
}

String _customFamily(String value) {
  final family = value.trim().replaceAll(RegExp(r'''^['"]|['"]$'''), '');
  if (family == 'Orbit LXGW WenKai') return 'Orbit CJK Kai';
  if (family == 'Orbit LXGW WenKai Mono') return 'Orbit CJK Mono';
  if (family.startsWith('Orbit ')) {
    final name = family.substring(6);
    if (fontPresets.values.any((preset) => preset.family == name)) return name;
  }
  return family;
}

FontWeight typographyWeight(int weight) =>
    FontWeight.values[(weight ~/ 100 - 1).clamp(0, 8)];

Color typographyColor(String hex) =>
    Color(0xFF000000 | int.parse(hex.substring(1), radix: 16));
