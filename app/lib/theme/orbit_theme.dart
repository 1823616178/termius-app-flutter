import 'flutter_material.dart';
import '../models/typography_preferences.dart';
import 'orbit_fonts.dart';

@immutable
class OrbitColorTokens extends ThemeExtension<OrbitColorTokens> {
  const OrbitColorTokens({
    required this.appBg,
    required this.surface1,
    required this.surface2,
    required this.surfaceChrome,
    required this.surfaceTab,
    required this.surfaceRail,
    required this.terminalBg,
    required this.border,
    required this.borderSubtle,
    required this.borderControl,
    required this.scrollbar,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.textDisabled,
    required this.textOnAccent,
    required this.accentPrimary,
    required this.accentPrimaryHover,
    required this.accentPrimarySoft,
    required this.accentPrimaryRing,
    required this.accentSecondary,
    required this.accentSecondarySoft,
    required this.seal,
    required this.sealSoft,
    required this.success,
    required this.warning,
    required this.error,
    required this.closeHover,
  });

  final Color appBg;
  final Color surface1;
  final Color surface2;
  final Color surfaceChrome;
  final Color surfaceTab;
  final Color surfaceRail;
  final Color terminalBg;
  final Color border;
  final Color borderSubtle;
  final Color borderControl;
  final Color scrollbar;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color textDisabled;
  final Color textOnAccent;
  final Color accentPrimary;
  final Color accentPrimaryHover;
  final Color accentPrimarySoft;
  final Color accentPrimaryRing;
  final Color accentSecondary;
  final Color accentSecondarySoft;
  final Color seal;
  final Color sealSoft;
  final Color success;
  final Color warning;
  final Color error;
  final Color closeHover;

  static const obsidianGold = OrbitColorTokens(
    appBg: Color(0xFF080B0A),
    surface1: Color(0xFF101514),
    surface2: Color(0xFF171E1C),
    surfaceChrome: Color(0xFF0D1211),
    surfaceTab: Color(0xFF0E1413),
    surfaceRail: Color(0xFF0D1210),
    terminalBg: Color(0xFF080B0A),
    border: Color(0xFF272D27),
    borderSubtle: Color(0xFF1D231E),
    borderControl: Color(0xFF353B31),
    scrollbar: Color(0xFF3B4138),
    textPrimary: Color(0xFFEFE9DA),
    textSecondary: Color(0xFFBFB7A4),
    textMuted: Color(0xFF827B6D),
    textDisabled: Color(0xFF555046),
    textOnAccent: Color(0xFF171209),
    accentPrimary: Color(0xFFD4AF63),
    accentPrimaryHover: Color(0xFFE5C683),
    accentPrimarySoft: Color(0x1FD4AF63),
    accentPrimaryRing: Color(0x5CD4AF63),
    accentSecondary: Color(0xFF5EC4A6),
    accentSecondarySoft: Color(0x1F5EC4A6),
    seal: Color(0xFFC94C38),
    sealSoft: Color(0x29C94C38),
    success: Color(0xFF5EC4A6),
    warning: Color(0xFFE0AD58),
    error: Color(0xFFE06A64),
    closeHover: Color(0xFFB83B32),
  );

  static const highContrast = OrbitColorTokens(
    appBg: Color(0xFF050706),
    surface1: Color(0xFF0C100F),
    surface2: Color(0xFF151C1A),
    surfaceChrome: Color(0xFF0A0D0C),
    surfaceTab: Color(0xFF0C1110),
    surfaceRail: Color(0xFF0A0D0C),
    terminalBg: Color(0xFF050706),
    border: Color(0xFF605845),
    borderSubtle: Color(0xFF433E32),
    borderControl: Color(0xFF8B7B59),
    scrollbar: Color(0xFF605845),
    textPrimary: Color(0xFFFBF7ED),
    textSecondary: Color(0xFFE7DEC8),
    textMuted: Color(0xFFC2B69C),
    textDisabled: Color(0xFF7B7465),
    textOnAccent: Color(0xFF171209),
    accentPrimary: Color(0xFFEAC87A),
    accentPrimaryHover: Color(0xFFF5DBB0),
    accentPrimarySoft: Color(0x2EEAC87A),
    accentPrimaryRing: Color(0x7AEAC87A),
    accentSecondary: Color(0xFF7FE0C3),
    accentSecondarySoft: Color(0x297FE0C3),
    seal: Color(0xFFE26450),
    sealSoft: Color(0x33E26450),
    success: Color(0xFF7FE0C3),
    warning: Color(0xFFF2C265),
    error: Color(0xFFFF7A73),
    closeHover: Color(0xFFD6453A),
  );

  @override
  OrbitColorTokens copyWith({
    Color? appBg,
    Color? surface1,
    Color? surface2,
    Color? surfaceChrome,
    Color? surfaceTab,
    Color? surfaceRail,
    Color? terminalBg,
    Color? border,
    Color? borderSubtle,
    Color? borderControl,
    Color? scrollbar,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? textDisabled,
    Color? textOnAccent,
    Color? accentPrimary,
    Color? accentPrimaryHover,
    Color? accentPrimarySoft,
    Color? accentPrimaryRing,
    Color? accentSecondary,
    Color? accentSecondarySoft,
    Color? seal,
    Color? sealSoft,
    Color? success,
    Color? warning,
    Color? error,
    Color? closeHover,
  }) {
    return OrbitColorTokens(
      appBg: appBg ?? this.appBg,
      surface1: surface1 ?? this.surface1,
      surface2: surface2 ?? this.surface2,
      surfaceChrome: surfaceChrome ?? this.surfaceChrome,
      surfaceTab: surfaceTab ?? this.surfaceTab,
      surfaceRail: surfaceRail ?? this.surfaceRail,
      terminalBg: terminalBg ?? this.terminalBg,
      border: border ?? this.border,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      borderControl: borderControl ?? this.borderControl,
      scrollbar: scrollbar ?? this.scrollbar,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      textDisabled: textDisabled ?? this.textDisabled,
      textOnAccent: textOnAccent ?? this.textOnAccent,
      accentPrimary: accentPrimary ?? this.accentPrimary,
      accentPrimaryHover: accentPrimaryHover ?? this.accentPrimaryHover,
      accentPrimarySoft: accentPrimarySoft ?? this.accentPrimarySoft,
      accentPrimaryRing: accentPrimaryRing ?? this.accentPrimaryRing,
      accentSecondary: accentSecondary ?? this.accentSecondary,
      accentSecondarySoft: accentSecondarySoft ?? this.accentSecondarySoft,
      seal: seal ?? this.seal,
      sealSoft: sealSoft ?? this.sealSoft,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      error: error ?? this.error,
      closeHover: closeHover ?? this.closeHover,
    );
  }

  @override
  OrbitColorTokens lerp(ThemeExtension<OrbitColorTokens>? other, double t) {
    if (other is! OrbitColorTokens) return this;
    return OrbitColorTokens(
      appBg: Color.lerp(appBg, other.appBg, t)!,
      surface1: Color.lerp(surface1, other.surface1, t)!,
      surface2: Color.lerp(surface2, other.surface2, t)!,
      surfaceChrome: Color.lerp(surfaceChrome, other.surfaceChrome, t)!,
      surfaceTab: Color.lerp(surfaceTab, other.surfaceTab, t)!,
      surfaceRail: Color.lerp(surfaceRail, other.surfaceRail, t)!,
      terminalBg: Color.lerp(terminalBg, other.terminalBg, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderSubtle: Color.lerp(borderSubtle, other.borderSubtle, t)!,
      borderControl: Color.lerp(borderControl, other.borderControl, t)!,
      scrollbar: Color.lerp(scrollbar, other.scrollbar, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      textDisabled: Color.lerp(textDisabled, other.textDisabled, t)!,
      textOnAccent: Color.lerp(textOnAccent, other.textOnAccent, t)!,
      accentPrimary: Color.lerp(accentPrimary, other.accentPrimary, t)!,
      accentPrimaryHover: Color.lerp(accentPrimaryHover, other.accentPrimaryHover, t)!,
      accentPrimarySoft: Color.lerp(accentPrimarySoft, other.accentPrimarySoft, t)!,
      accentPrimaryRing: Color.lerp(accentPrimaryRing, other.accentPrimaryRing, t)!,
      accentSecondary: Color.lerp(accentSecondary, other.accentSecondary, t)!,
      accentSecondarySoft: Color.lerp(accentSecondarySoft, other.accentSecondarySoft, t)!,
      seal: Color.lerp(seal, other.seal, t)!,
      sealSoft: Color.lerp(sealSoft, other.sealSoft, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      error: Color.lerp(error, other.error, t)!,
      closeHover: Color.lerp(closeHover, other.closeHover, t)!,
    );
  }
}

extension OrbitThemeContext on BuildContext {
  OrbitColorTokens get orbit =>
      Theme.of(this).extension<OrbitColorTokens>() ?? OrbitColorTokens.obsidianGold;
}

ThemeData buildOrbitTheme({
  required bool highContrast,
  PanelTypography typography = const PanelTypography(),
}) {
  var tokens = highContrast ? OrbitColorTokens.highContrast : OrbitColorTokens.obsidianGold;
  Color? color(String key) {
    final hex = typography.colors[key];
    return typography.colorsEnabled && hex != null ? typographyColor(hex) : null;
  }
  if (typography.colorsEnabled) {
    tokens = tokens.copyWith(
      textPrimary: color('primary'),
      textSecondary: color('secondary'),
      textMuted: color('muted'),
    );
  }
  final body = resolveFontStack(
    typography.body,
    FontRole.panel,
    cjkChoice: typography.bodyCjk,
  );
  final bodyLatin = resolvePrimaryFamilies(
    typography.body,
    FontRole.panel,
  ).toList(growable: false);
  final bodyCjk = resolveCjkFamilies(typography.bodyCjk, FontRole.panel);
  final heading = resolveFontStack(
    typography.heading,
    FontRole.display,
    cjkChoice: typography.headingCjk,
    panelStack: body,
    panelLatinStack: bodyLatin,
    panelCjkStack: bodyCjk,
  );
  final bodyStyle = TextStyle(
    color: tokens.textPrimary,
    height: typography.lineHeight,
    fontWeight: typographyWeight(typography.weight),
    letterSpacing: typography.letterSpacing,
  );
  final headingStyle = bodyStyle.copyWith(
    color: color('heading') ?? tokens.textPrimary,
    fontFamily: heading.first,
    fontFamilyFallback: heading.skip(1).toList(),
    fontWeight: typographyWeight((typography.weight + 200).clamp(500, 800)),
  );
  final scheme = ColorScheme.dark(
    primary: tokens.accentPrimary,
    onPrimary: tokens.textOnAccent,
    secondary: tokens.accentSecondary,
    onSecondary: tokens.textOnAccent,
    surface: tokens.surface1,
    onSurface: tokens.textPrimary,
    error: tokens.error,
    onError: tokens.textPrimary,
    outline: tokens.borderControl,
  );

  final buttonTextStyle = bodyStyle.copyWith(
    fontSize: 12.5,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.2,
  );
  final controlRadius = BorderRadius.circular(5);

  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: tokens.appBg,
    canvasColor: tokens.surface1,
    dividerColor: tokens.border,
    splashFactory: InkSparkle.splashFactory,
    hoverColor: tokens.accentPrimary.withValues(alpha: 0.06),
    highlightColor: tokens.accentPrimary.withValues(alpha: 0.10),
    splashColor: tokens.accentPrimary.withValues(alpha: 0.12),
    fontFamily: body.first,
    fontFamilyFallback: body.skip(1).toList(),
    textTheme: TextTheme(
      bodyLarge: bodyStyle.copyWith(fontSize: 15),
      bodyMedium: bodyStyle.copyWith(fontSize: 13),
      bodySmall: bodyStyle.copyWith(fontSize: 12, color: tokens.textSecondary),
      titleSmall: headingStyle.copyWith(fontSize: 13),
      titleMedium: headingStyle.copyWith(fontSize: 15),
      titleLarge: headingStyle.copyWith(fontSize: 20),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: tokens.accentPrimary,
      selectionColor: tokens.accentPrimary.withValues(alpha: 0.26),
      selectionHandleColor: tokens.accentPrimary,
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ButtonStyle(
        animationDuration: const Duration(milliseconds: 140),
        elevation: const WidgetStatePropertyAll(0),
        shadowColor: const WidgetStatePropertyAll(Colors.transparent),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        textStyle: WidgetStatePropertyAll(buttonTextStyle),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        ),
        minimumSize: const WidgetStatePropertyAll(Size(0, 34)),
        shape: WidgetStateProperty.resolveWith((states) {
          final hovered = states.contains(WidgetState.hovered);
          final disabled = states.contains(WidgetState.disabled);
          return RoundedRectangleBorder(
            borderRadius: controlRadius,
            side: BorderSide(
              color: disabled
                  ? tokens.borderSubtle
                  : hovered
                      ? tokens.accentPrimaryHover
                      : Colors.transparent,
              width: 1,
            ),
          );
        }),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return tokens.surface2;
          if (states.contains(WidgetState.pressed)) return tokens.accentPrimary;
          if (states.contains(WidgetState.hovered)) return tokens.accentPrimaryHover;
          return tokens.accentPrimary;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return tokens.textDisabled;
          return tokens.textOnAccent;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) {
            return Colors.black.withValues(alpha: 0.14);
          }
          return Colors.transparent;
        }),
        mouseCursor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return SystemMouseCursors.basic;
          return SystemMouseCursors.click;
        }),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        animationDuration: const Duration(milliseconds: 140),
        elevation: const WidgetStatePropertyAll(0),
        textStyle: WidgetStatePropertyAll(buttonTextStyle),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        ),
        minimumSize: const WidgetStatePropertyAll(Size(0, 34)),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: controlRadius)),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return tokens.surface2;
          if (states.contains(WidgetState.hovered)) return tokens.accentPrimaryHover;
          return tokens.accentPrimary;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return tokens.textDisabled;
          return tokens.textOnAccent;
        }),
        mouseCursor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return SystemMouseCursors.basic;
          return SystemMouseCursors.click;
        }),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        animationDuration: const Duration(milliseconds: 140),
        elevation: const WidgetStatePropertyAll(0),
        textStyle: WidgetStatePropertyAll(
          buttonTextStyle.copyWith(fontWeight: FontWeight.w500),
        ),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 13, vertical: 9),
        ),
        minimumSize: const WidgetStatePropertyAll(Size(0, 34)),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return tokens.appBg.withValues(alpha: 0.5);
          }
          if (states.contains(WidgetState.pressed)) {
            return tokens.accentPrimarySoft;
          }
          if (states.contains(WidgetState.hovered)) {
            return tokens.surface2;
          }
          return tokens.surface1.withValues(alpha: 0.65);
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return tokens.textDisabled;
          if (states.contains(WidgetState.hovered)) return tokens.textPrimary;
          return tokens.textSecondary;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide(color: tokens.borderSubtle);
          }
          if (states.contains(WidgetState.hovered) || states.contains(WidgetState.focused)) {
            return BorderSide(color: tokens.accentPrimaryRing);
          }
          return BorderSide(color: tokens.borderControl);
        }),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: controlRadius)),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) {
            return tokens.accentPrimary.withValues(alpha: 0.14);
          }
          if (states.contains(WidgetState.hovered)) {
            return tokens.accentPrimary.withValues(alpha: 0.04);
          }
          return Colors.transparent;
        }),
        mouseCursor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return SystemMouseCursors.basic;
          return SystemMouseCursors.click;
        }),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        animationDuration: const Duration(milliseconds: 140),
        textStyle: WidgetStatePropertyAll(
          buttonTextStyle.copyWith(fontWeight: FontWeight.w500),
        ),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        ),
        minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: controlRadius)),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return tokens.textDisabled;
          if (states.contains(WidgetState.hovered)) return tokens.accentPrimaryHover;
          return tokens.textSecondary;
        }),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return tokens.accentPrimarySoft;
          if (states.contains(WidgetState.hovered)) return tokens.surface2;
          return Colors.transparent;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) {
            return tokens.accentPrimary.withValues(alpha: 0.12);
          }
          return Colors.transparent;
        }),
        mouseCursor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return SystemMouseCursors.basic;
          return SystemMouseCursors.click;
        }),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        animationDuration: const Duration(milliseconds: 130),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
        ),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return tokens.accentPrimarySoft;
          if (states.contains(WidgetState.hovered)) return tokens.surface2;
          return Colors.transparent;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) {
            return tokens.accentPrimary.withValues(alpha: 0.14);
          }
          return Colors.transparent;
        }),
        mouseCursor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) return SystemMouseCursors.basic;
          return SystemMouseCursors.click;
        }),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: WidgetStateColor.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return tokens.surface1.withValues(alpha: 0.65);
        }
        if (states.contains(WidgetState.focused)) {
          return Color.lerp(tokens.appBg, tokens.surfaceChrome, 0.55)!;
        }
        if (states.contains(WidgetState.hovered)) {
          return Color.lerp(tokens.appBg, tokens.surface1, 0.55)!;
        }
        return tokens.appBg;
      }),
      hoverColor: Colors.transparent,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      hintStyle: TextStyle(
        color: tokens.textMuted.withValues(alpha: 0.85),
        fontSize: 12.5,
        fontWeight: FontWeight.w400,
      ),
      labelStyle: TextStyle(
        color: tokens.textSecondary,
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
      ),
      floatingLabelStyle: TextStyle(
        color: tokens.accentPrimary,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
      errorStyle: TextStyle(color: tokens.error, fontSize: 11.5),
      prefixIconColor: WidgetStateColor.resolveWith((states) {
        if (states.contains(WidgetState.focused)) return tokens.accentPrimary;
        if (states.contains(WidgetState.hovered)) return tokens.textSecondary;
        return tokens.textMuted;
      }),
      suffixIconColor: WidgetStateColor.resolveWith((states) {
        if (states.contains(WidgetState.focused)) return tokens.accentPrimary;
        return tokens.textSecondary;
      }),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: BorderSide(color: tokens.borderControl),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: BorderSide(color: tokens.borderControl),
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: BorderSide(color: tokens.borderSubtle),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: BorderSide(color: tokens.accentPrimary, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: BorderSide(color: tokens.seal, width: 1.2),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: BorderSide(color: tokens.error, width: 1.5),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: tokens.appBg,
      selectedColor: tokens.accentPrimarySoft,
      disabledColor: tokens.surface1,
      deleteIconColor: tokens.textMuted,
      checkmarkColor: tokens.accentPrimary,
      surfaceTintColor: Colors.transparent,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      labelStyle: TextStyle(color: tokens.textSecondary, fontSize: 12),
      secondaryLabelStyle: TextStyle(
        color: tokens.accentPrimaryHover,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
      shape: RoundedRectangleBorder(borderRadius: controlRadius),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return BorderSide(color: tokens.accentPrimaryRing);
        }
        if (states.contains(WidgetState.hovered)) {
          return BorderSide(color: tokens.accentPrimary.withValues(alpha: 0.4));
        }
        return BorderSide(color: tokens.borderControl);
      }),
    ),
    switchTheme: SwitchThemeData(
      trackOutlineWidth: const WidgetStatePropertyAll(1),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return tokens.borderSubtle;
        if (states.contains(WidgetState.selected)) return tokens.accentPrimaryRing;
        return tokens.borderControl;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return tokens.surface1;
        if (states.contains(WidgetState.selected)) {
          return tokens.accentPrimary.withValues(alpha: 0.28);
        }
        return tokens.appBg;
      }),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return tokens.textDisabled;
        if (states.contains(WidgetState.selected)) {
          return states.contains(WidgetState.hovered)
              ? tokens.accentPrimaryHover
              : tokens.accentPrimary;
        }
        return states.contains(WidgetState.hovered) ? tokens.textPrimary : tokens.textMuted;
      }),
      overlayColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.hovered)) {
          return tokens.accentPrimary.withValues(alpha: 0.08);
        }
        return Colors.transparent;
      }),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return BorderSide(color: tokens.borderSubtle, width: 1.2);
        }
        if (states.contains(WidgetState.selected)) {
          return BorderSide(color: tokens.accentPrimary, width: 1.4);
        }
        if (states.contains(WidgetState.hovered)) {
          return BorderSide(color: tokens.accentPrimaryRing, width: 1.4);
        }
        return BorderSide(color: tokens.borderControl, width: 1.3);
      }),
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return Colors.transparent;
        if (states.contains(WidgetState.selected)) return tokens.accentPrimary;
        return tokens.appBg;
      }),
      checkColor: WidgetStatePropertyAll(tokens.textOnAccent),
      visualDensity: VisualDensity.compact,
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 3.5,
      activeTrackColor: tokens.accentPrimary,
      inactiveTrackColor: tokens.surface2,
      thumbColor: tokens.accentPrimaryHover,
      overlayColor: tokens.accentPrimarySoft,
      activeTickMarkColor: tokens.textOnAccent.withValues(alpha: 0.4),
      inactiveTickMarkColor: tokens.borderControl,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: Color.lerp(tokens.surface1, tokens.surface2, 0.68),
      surfaceTintColor: Colors.transparent,
      elevation: 18,
      shadowColor: Colors.black.withValues(alpha: 0.78),
      enableFeedback: false,
      menuPadding: const EdgeInsets.symmetric(vertical: 6, horizontal: 5),
      textStyle: bodyStyle.copyWith(fontSize: 12.5, color: tokens.textPrimary),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(9),
        side: BorderSide(
          color: Color.lerp(tokens.borderControl, tokens.accentPrimaryRing, 0.35)!,
        ),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: tokens.surface1,
      surfaceTintColor: Colors.transparent,
      elevation: 22,
      shadowColor: Colors.black87,
      titleTextStyle: headingStyle.copyWith(fontSize: 16),
      contentTextStyle: bodyStyle.copyWith(fontSize: 13, color: tokens.textSecondary),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.accentPrimaryRing),
      ),
    ),
    dividerTheme: DividerThemeData(
      color: tokens.borderSubtle,
      thickness: 1,
      space: 1,
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: tokens.accentPrimary,
      linearTrackColor: tokens.surface2,
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.hovered) || states.contains(WidgetState.dragged)) {
          return tokens.accentPrimary.withValues(alpha: 0.55);
        }
        return tokens.scrollbar;
      }),
      thickness: const WidgetStatePropertyAll(6),
      radius: const Radius.circular(4),
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 320),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: tokens.surface2,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: tokens.borderControl),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 10, offset: Offset(0, 4)),
        ],
      ),
      textStyle: TextStyle(color: tokens.textPrimary, fontSize: 11.5),
    ),
    extensions: [tokens],
  );
}
