import 'dart:io';

import 'package:flutter/painting.dart';

import '../models/typography_preferences.dart';

typedef FontPreset = ({String family, Set<FontRole> roles, bool isCjk});

const _terminal = {FontRole.terminal};
const _panel = {FontRole.panel, FontRole.display};
const _display = {FontRole.display};
const _all = {FontRole.terminal, FontRole.panel, FontRole.display};

const fontPresets = <String, FontPreset>{
  'embedded-jetbrains-mono': (
    family: 'JetBrains Mono',
    roles: _all,
    isCjk: false,
  ),
  'embedded-maple-mono': (family: 'Maple Mono', roles: _all, isCjk: false),
  'embedded-cascadia-code': (
    family: 'Cascadia Code',
    roles: _terminal,
    isCjk: false,
  ),
  'embedded-fira-code': (family: 'Fira Code', roles: _terminal, isCjk: false),
  'embedded-victor-mono': (
    family: 'Victor Mono',
    roles: _terminal,
    isCjk: false,
  ),
  'embedded-ibm-plex-mono': (
    family: 'IBM Plex Mono',
    roles: _all,
    isCjk: false,
  ),
  'embedded-geist-mono': (family: 'Geist Mono', roles: _all, isCjk: false),
  'embedded-martian-mono': (family: 'Martian Mono', roles: _all, isCjk: false),
  'embedded-source-code-pro': (
    family: 'Source Code Pro',
    roles: _all,
    isCjk: false,
  ),
  'embedded-inter': (family: 'Inter', roles: _panel, isCjk: false),
  'embedded-plus-jakarta': (
    family: 'Plus Jakarta Sans',
    roles: _panel,
    isCjk: false,
  ),
  'embedded-outfit': (family: 'Outfit', roles: _panel, isCjk: false),
  'embedded-cinzel': (family: 'Cinzel', roles: _display, isCjk: false),
  'embedded-atkinson-hyperlegible-next': (
    family: 'Atkinson Hyperlegible Next',
    roles: _panel,
    isCjk: false,
  ),
  'embedded-bricolage-grotesque': (
    family: 'Bricolage Grotesque',
    roles: _panel,
    isCjk: false,
  ),
  'embedded-crimson-text': (family: 'Crimson Text', roles: _panel, isCjk: false),
  'embedded-instrument-serif': (
    family: 'Instrument Serif',
    roles: _display,
    isCjk: false,
  ),
  'system-default-ui': (
    family: 'Segoe UI Variable',
    roles: _panel,
    isCjk: false,
  ),
  'system-default-display': (
    family: 'Georgia',
    roles: _display,
    isCjk: false,
  ),
  'system-consolas': (family: 'Consolas', roles: _terminal, isCjk: false),
  'system-cascadia-mono': (
    family: 'Cascadia Mono',
    roles: _terminal,
    isCjk: false,
  ),
  'embedded-lxgw-wenkai-mono': (
    family: 'Orbit CJK Mono',
    roles: _all,
    isCjk: true,
  ),
  'embedded-lxgw-wenkai': (family: 'Orbit CJK Kai', roles: _all, isCjk: true),
  'embedded-smiley-sans': (family: 'Smiley Sans', roles: _all, isCjk: true),
  'embedded-noto-sans-sc': (family: 'Noto Sans SC', roles: _panel, isCjk: true),
  'embedded-noto-serif-sc': (family: 'Noto Serif SC', roles: _panel, isCjk: true),
  'embedded-zcool-xiaowei': (
    family: 'ZCOOL XiaoWei',
    roles: _panel,
    isCjk: true,
  ),
  'embedded-ma-shan-zheng': (
    family: 'Ma Shan Zheng',
    roles: _display,
    isCjk: true,
  ),
  // Preserve the saved ID now that the terminal face is bundled.
  'system-sarasa-term-sc': (
    family: 'Sarasa Term SC',
    roles: _terminal,
    isCjk: true,
  ),
  'system-microsoft-yahei': (
    family: 'Microsoft YaHei UI',
    roles: _all,
    isCjk: true,
  ),
  'system-stzhongsong': (family: 'STZhongsong', roles: _panel, isCjk: true),
  'system-kaiti': (family: 'KaiTi', roles: _all, isCjk: true),
  'system-fangsong': (family: 'FangSong', roles: _all, isCjk: true),
};

Iterable<String> systemFontIds(
  FontRole role, {
  FontScript script = FontScript.latin,
}) {
  final terminal = role == FontRole.terminal;
  final families = switch (script) {
    FontScript.latin =>
      Platform.isMacOS
          ? (terminal
                ? ['Menlo', 'Monaco', 'SF Mono']
                : ['Helvetica Neue', 'SF Pro Text', 'Georgia'])
          : Platform.isAndroid
          ? (terminal
                ? ['Droid Sans Mono', 'Roboto Mono', 'Noto Sans Mono']
                : ['Roboto', 'Noto Serif'])
          : Platform.isLinux
          ? (terminal
                ? ['Ubuntu Sans Mono', 'Ubuntu Mono', 'DejaVu Sans Mono', 'Liberation Mono']
                : ['Ubuntu Sans', 'Cantarell', 'Ubuntu', 'DejaVu Serif'])
          : (terminal
                ? ['Courier New', 'Cascadia Code']
                : ['Segoe UI', 'Georgia']),
    FontScript.cjk =>
      Platform.isMacOS
          ? (terminal
                ? ['PingFang SC', 'Hiragino Sans GB', 'STHeiti']
                : ['PingFang SC', 'Hiragino Sans GB', 'STSong', 'Kaiti SC'])
          : Platform.isAndroid
          ? (terminal
                ? ['Noto Sans Mono CJK SC', 'Noto Sans CJK SC']
                : ['Noto Sans CJK SC', 'Noto Serif CJK SC'])
          : Platform.isLinux
          ? (terminal
                ? ['Noto Sans Mono CJK SC', 'Noto Sans CJK SC', 'Source Han Sans SC']
                : ['Noto Sans CJK SC', 'Source Han Sans SC', 'Noto Serif CJK SC'])
          : (terminal
                ? ['DengXian', 'SimSun']
                : ['DengXian', 'SimHei', 'SimSun']),
  };
  return families.map((family) => 'os:$family');
}

const _uiLatinFallback = ['Segoe UI Variable', 'Segoe UI', 'Roboto'];
const _uiCjkFallback = [
  'Microsoft YaHei UI',
  'PingFang SC',
  'Noto Sans CJK SC',
  'Orbit CJK Kai',
  'sans-serif',
];
const _headingLatinFallback = ['Georgia', 'Times New Roman', 'Noto Serif'];
const _headingCjkFallback = [
  'STZhongsong',
  'Noto Serif SC',
  'Source Han Serif SC',
  'FangSong',
  'KaiTi',
  'Orbit CJK Kai',
  'serif',
];
const _terminalLatinFallback = ['JetBrains Mono', 'Cascadia Mono', 'Consolas'];
const _terminalCjkFallback = [
  'Orbit CJK Mono',
  'Sarasa Term SC',
  'Microsoft YaHei UI',
  'PingFang SC',
  'Noto Sans Mono CJK SC',
  'monospace',
];

List<String> _systemDefaultLatin(FontRole role) {
  if (role == FontRole.display) {
    if (Platform.isAndroid) return const ['Noto Serif', 'DejaVu Serif'];
    if (Platform.isLinux) {
      return const ['Noto Serif', 'DejaVu Serif', 'Liberation Serif'];
    }
    return const ['Georgia', 'Times New Roman'];
  }
  if (Platform.isMacOS) return const ['.SF NS', 'Helvetica Neue'];
  if (Platform.isAndroid) return const ['Roboto'];
  if (Platform.isLinux) {
    return const ['Ubuntu Sans', 'Cantarell', 'Ubuntu', 'DejaVu Sans'];
  }
  return const ['Segoe UI Variable', 'Segoe UI'];
}

List<String> _roleLatinFallback(FontRole role) => switch (role) {
  FontRole.terminal => _terminalLatinFallback,
  FontRole.panel => _uiLatinFallback,
  FontRole.display => _headingLatinFallback,
};

List<String> _roleCjkFallback(FontRole role) => switch (role) {
  FontRole.terminal => _terminalCjkFallback,
  FontRole.panel => _uiCjkFallback,
  FontRole.display => _headingCjkFallback,
};

Iterable<String> resolvePrimaryFamilies(FontChoice choice, FontRole role) {
  if (choice.id == autoCjkFontId) return const <String>[];
  if (choice.id == 'system-default-ui' && role != FontRole.terminal) {
    return _systemDefaultLatin(FontRole.panel);
  }
  if (choice.id == 'system-default-display' && role == FontRole.display) {
    return _systemDefaultLatin(FontRole.display);
  }
  final preset = fontPresets[choice.id];
  return switch (choice.id) {
    'custom' =>
      choice.custom
          .split(',')
          .map(_customFamily)
          .where((family) => family.isNotEmpty),
    final id when id.startsWith('os:') && id.length > 3 => [id.substring(3)],
    _ when preset != null && preset.roles.contains(role) => [
      preset.family,
      if (choice.id == 'embedded-cascadia-code') 'Cascadia Code Symbols',
    ],
    _ => const <String>[],
  };
}

List<String> resolveCjkFamilies(FontChoice choice, FontRole role) {
  final primary = resolvePrimaryFamilies(choice, role);
  return {...primary, ..._roleCjkFallback(role)}.toList(growable: false);
}

bool isCjkFontChoice(FontChoice choice) {
  final preset = fontPresets[choice.id];
  if (preset != null) return preset.isCjk;
  final raw = choice.id.startsWith('os:')
      ? choice.id.substring(3)
      : choice.id == 'custom'
      ? choice.custom
      : '';
  if (raw.isEmpty) return false;
  final lower = raw.toLowerCase();
  const cjkHints = [
    'cjk',
    'yahei',
    'pingfang',
    'hiragino',
    'dengxian',
    'simhei',
    'simsun',
    'kaiti',
    'fangsong',
    'stsong',
    'stheiti',
    'stzhongsong',
    'sarasa',
    'source han',
    'wenkai',
    'smiley sans',
    'zcool xiaowei',
    'ma shan zheng',
    'noto sans sc',
    'noto serif sc',
  ];
  return cjkHints.any(lower.contains);
}

List<String> resolveFontStack(
  FontChoice choice,
  FontRole role, {
  FontChoice? cjkChoice,
  List<String>? panelStack,
  List<String>? panelLatinStack,
  List<String>? panelCjkStack,
}) {
  if (choice.id == 'follow-panel' && cjkChoice == null && panelStack != null) {
    return panelStack;
  }
  final followLatin =
      choice.id == 'follow-panel' &&
      (panelLatinStack != null || panelStack != null);
  final latin = followLatin
      ? (panelLatinStack ?? panelStack!)
      : resolvePrimaryFamilies(choice, role);
  final latinFallback = followLatin
      ? _uiLatinFallback
      : _roleLatinFallback(role);
  final cjk = switch (cjkChoice?.id) {
    'follow-panel' when panelCjkStack != null => panelCjkStack,
    null => const <String>[],
    _ => resolvePrimaryFamilies(cjkChoice!, role),
  };
  // Honor the chosen CJK face before generic fallbacks can supply its glyphs.
  return {
    ...latin,
    ...cjk,
    ...latinFallback,
    ..._roleCjkFallback(role),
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
