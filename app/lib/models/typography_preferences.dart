enum FontRole { terminal, panel, display }

enum FontScript { latin, cjk }

const String autoCjkFontId = 'auto-cjk';

typedef FontChoice = ({String id, String custom});

FontChoice _fontChoice(Object? value, String defaultId) {
  final json = value as Map<String, dynamic>?;
  return (
    id: json?['id'] as String? ?? defaultId,
    custom: json?['custom'] as String? ?? '',
  );
}

Map<String, String> _fontJson(FontChoice choice) => {
  'id': choice.id,
  'custom': choice.custom,
};

Map<String, String> _colors(Object? value, Map<String, String> defaults) {
  final json = value as Map<String, dynamic>?;
  String read(String key, String fallback) {
    final color = json?[key] as String?;
    return color != null && RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(color)
        ? color
        : fallback;
  }

  return {
    for (final entry in defaults.entries)
      entry.key: read(entry.key, entry.value),
  };
}

double _range(Object? value, double fallback, double min, double max) =>
    ((value as num?)?.toDouble() ?? fallback).clamp(min, max);

int _weight(Object? value, int fallback, List<int> options) =>
    options.contains(value) ? value as int : fallback;

class PanelTypography {
  const PanelTypography({
    this.body = (id: 'system-default-ui', custom: ''),
    this.bodyCjk = (id: autoCjkFontId, custom: ''),
    this.heading = (id: 'system-default-display', custom: ''),
    this.headingCjk = (id: autoCjkFontId, custom: ''),
    this.size = 13,
    this.weight = 400,
    this.lineHeight = 1.5,
    this.letterSpacing = 0,
    this.colorsEnabled = false,
    this.colors = defaultColors,
    this.copyOnSelect = false,
  });

  static const defaultColors = {
    'primary': '#efe9da',
    'secondary': '#bfb7a4',
    'muted': '#827b6d',
    'heading': '#f2dab0',
  };
  static const weights = [300, 400, 500, 600, 700];
  final FontChoice body;
  final FontChoice bodyCjk;
  final FontChoice heading;
  final FontChoice headingCjk;
  final double size;
  final int weight;
  final double lineHeight;
  final double letterSpacing;
  final bool colorsEnabled;
  final Map<String, String> colors;
  final bool copyOnSelect;

  factory PanelTypography.fromJson(Map<String, dynamic>? json) =>
      PanelTypography(
        body: _fontChoice(json?['body'], 'system-default-ui'),
        bodyCjk: _fontChoice(json?['bodyCjk'], autoCjkFontId),
        heading: _fontChoice(json?['heading'], 'system-default-display'),
        headingCjk: _fontChoice(json?['headingCjk'], autoCjkFontId),
        size: _range(json?['size'], 13, 11, 20),
        weight: _weight(json?['weight'], 400, weights),
        lineHeight: _range(json?['lineHeight'], 1.5, 1.15, 1.9),
        letterSpacing: _range(json?['letterSpacing'], 0, -0.5, 3),
        colorsEnabled: json?['colorsEnabled'] as bool? ?? false,
        colors: _colors(json?['colors'], defaultColors),
        copyOnSelect: json?['copyOnSelect'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
    'body': _fontJson(body),
    'bodyCjk': _fontJson(bodyCjk),
    'heading': _fontJson(heading),
    'headingCjk': _fontJson(headingCjk),
    'size': size,
    'weight': weight,
    'lineHeight': lineHeight,
    'letterSpacing': letterSpacing,
    'colorsEnabled': colorsEnabled,
    'colors': colors,
    'copyOnSelect': copyOnSelect,
  };

  PanelTypography copyWith({
    FontChoice? body,
    FontChoice? bodyCjk,
    FontChoice? heading,
    FontChoice? headingCjk,
    double? size,
    int? weight,
    double? lineHeight,
    double? letterSpacing,
    bool? colorsEnabled,
    Map<String, String>? colors,
    bool? copyOnSelect,
  }) => PanelTypography(
    body: body ?? this.body,
    bodyCjk: bodyCjk ?? this.bodyCjk,
    heading: heading ?? this.heading,
    headingCjk: headingCjk ?? this.headingCjk,
    size: size ?? this.size,
    weight: weight ?? this.weight,
    lineHeight: lineHeight ?? this.lineHeight,
    letterSpacing: letterSpacing ?? this.letterSpacing,
    colorsEnabled: colorsEnabled ?? this.colorsEnabled,
    colors: colors ?? this.colors,
    copyOnSelect: copyOnSelect ?? this.copyOnSelect,
  );
}

class TerminalTypography {
  const TerminalTypography({
    this.font = (id: 'embedded-jetbrains-mono', custom: ''),
    this.cjkFont = (id: autoCjkFontId, custom: ''),
    this.weight = 400,
    this.boldWeight = 600,
    this.letterSpacing = 0,
    this.minimumContrast = 4.5,
    this.colorsEnabled = false,
    this.colors = defaultColors,
  });

  static const defaultColors = {
    'foreground': '#ede7d9',
    'background': '#080b0a',
    'cursor': '#d4af63',
    'selection': '#5ec4a6',
  };
  static const boldWeights = [500, 600, 700, 800];
  final FontChoice font;
  final FontChoice cjkFont;
  final int weight;
  final int boldWeight;
  final double letterSpacing;
  final double minimumContrast;
  final bool colorsEnabled;
  final Map<String, String> colors;

  factory TerminalTypography.fromJson(Map<String, dynamic>? json) =>
      TerminalTypography(
        font: _fontChoice(json?['font'], 'embedded-jetbrains-mono'),
        cjkFont: _fontChoice(json?['cjkFont'], autoCjkFontId),
        weight: _weight(json?['weight'], 400, PanelTypography.weights),
        boldWeight: _weight(json?['boldWeight'], 600, boldWeights),
        letterSpacing: _range(json?['letterSpacing'], 0, -1, 4),
        minimumContrast: _range(json?['minimumContrast'], 4.5, 1, 21),
        colorsEnabled: json?['colorsEnabled'] as bool? ?? false,
        colors: _colors(json?['colors'], defaultColors),
      );

  Map<String, dynamic> toJson() => {
    'font': _fontJson(font),
    'cjkFont': _fontJson(cjkFont),
    'weight': weight,
    'boldWeight': boldWeight,
    'letterSpacing': letterSpacing,
    'minimumContrast': minimumContrast,
    'colorsEnabled': colorsEnabled,
    'colors': colors,
  };

  TerminalTypography copyWith({
    FontChoice? font,
    FontChoice? cjkFont,
    int? weight,
    int? boldWeight,
    double? letterSpacing,
    double? minimumContrast,
    bool? colorsEnabled,
    Map<String, String>? colors,
  }) => TerminalTypography(
    font: font ?? this.font,
    cjkFont: cjkFont ?? this.cjkFont,
    weight: weight ?? this.weight,
    boldWeight: boldWeight ?? this.boldWeight,
    letterSpacing: letterSpacing ?? this.letterSpacing,
    minimumContrast: minimumContrast ?? this.minimumContrast,
    colorsEnabled: colorsEnabled ?? this.colorsEnabled,
    colors: colors ?? this.colors,
  );
}
