import 'package:material_ui/material_ui.dart';

/// Centralized design tokens for Fugue Mobile (Merino Dark & Lavender Postcard Light).
///
/// Every UI component reads colors/radii from `context.fugueTokens` rather than
/// hardcoding hex values, making future theme or visual overhauls a 1-file edit.
@immutable
class FugueTokens extends ThemeExtension<FugueTokens> {
  const FugueTokens({
    required this.isDark,
    required this.bg,
    required this.surface,
    required this.surfaceRaised,
    required this.surfacePill,
    required this.surfacePillActive,
    required this.border,
    required this.borderStrong,
    required this.fg,
    required this.fgSecondary,
    required this.fgTertiary,
    required this.accent,
    required this.accentSoft,
    required this.accentOn,
    required this.green,
    required this.amber,
    required this.red,
    required this.termBg,
    required this.termFg,
    required this.codeBg,
    required this.radiusSm,
    required this.radiusMd,
    required this.radiusLg,
    required this.radiusSheet,
  });

  final bool isDark;
  final Color bg;
  final Color surface;
  final Color surfaceRaised;
  final Color surfacePill;
  final Color surfacePillActive;
  final Color border;
  final Color borderStrong;
  final Color fg;
  final Color fgSecondary;
  final Color fgTertiary;
  final Color accent;
  final Color accentSoft;
  final Color accentOn;
  final Color green;
  final Color amber;
  final Color red;
  final Color termBg;
  final Color termFg;
  final Color codeBg;

  final double radiusSm;
  final double radiusMd;
  final double radiusLg;
  final double radiusSheet;

  /// Merino Dark — aligned with macOS & Windows Fugue.
  static const FugueTokens dark = FugueTokens(
    isDark: true,
    bg: Color(0xFF101216),
    surface: Color(0xFF161920),
    surfaceRaised: Color(0xFF1D212B),
    surfacePill: Color(0x11FFFFFF),
    surfacePillActive: Color(0x1FFFFFFF),
    border: Color(0x17FFFFFF),
    borderStrong: Color(0x29FFFFFF),
    fg: Color(0xFFE9ECF2),
    fgSecondary: Color(0xFF98A1B3),
    fgTertiary: Color(0xFF687182),
    accent: Color(0xFF3B82F6),
    accentSoft: Color(0x293B82F6),
    accentOn: Color(0xFFFFFFFF),
    green: Color(0xFF34C759),
    amber: Color(0xFFFF9F0A),
    red: Color(0xFFFF5F57),
    termBg: Color(0xFF0D0F13),
    termFg: Color(0xFFE5E9F0),
    codeBg: Color(0x14FFFFFF),
    radiusSm: 8,
    radiusMd: 12,
    radiusLg: 16,
    radiusSheet: 22,
  );

  /// Lavender Postcard — aligned with macOS & Windows Fugue light theme.
  static const FugueTokens light = FugueTokens(
    isDark: false,
    bg: Color(0xFFF7F4FB),
    surface: Color(0xFFFFFFFF),
    surfaceRaised: Color(0xFFFFFFFF),
    surfacePill: Color(0x0F3F374D),
    surfacePillActive: Color(0x247C5CBF),
    border: Color(0x1A3F374D),
    borderStrong: Color(0x2E3F374D),
    fg: Color(0xFF2B2438),
    fgSecondary: Color(0xFF6C627D),
    fgTertiary: Color(0xFF968DA6),
    accent: Color(0xFF7C5CBF),
    accentSoft: Color(0x247C5CBF),
    accentOn: Color(0xFFFFFFFF),
    green: Color(0xFF24A148),
    amber: Color(0xFFD97706),
    red: Color(0xFFE5484D),
    termBg: Color(0xFFFCFBFD),
    termFg: Color(0xFF2B2438),
    codeBg: Color(0x143F374D),
    radiusSm: 8,
    radiusMd: 12,
    radiusLg: 16,
    radiusSheet: 22,
  );

  @override
  FugueTokens copyWith({
    bool? isDark,
    Color? bg,
    Color? surface,
    Color? surfaceRaised,
    Color? surfacePill,
    Color? surfacePillActive,
    Color? border,
    Color? borderStrong,
    Color? fg,
    Color? fgSecondary,
    Color? fgTertiary,
    Color? accent,
    Color? accentSoft,
    Color? accentOn,
    Color? green,
    Color? amber,
    Color? red,
    Color? termBg,
    Color? termFg,
    Color? codeBg,
    double? radiusSm,
    double? radiusMd,
    double? radiusLg,
    double? radiusSheet,
  }) {
    return FugueTokens(
      isDark: isDark ?? this.isDark,
      bg: bg ?? this.bg,
      surface: surface ?? this.surface,
      surfaceRaised: surfaceRaised ?? this.surfaceRaised,
      surfacePill: surfacePill ?? this.surfacePill,
      surfacePillActive: surfacePillActive ?? this.surfacePillActive,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      fg: fg ?? this.fg,
      fgSecondary: fgSecondary ?? this.fgSecondary,
      fgTertiary: fgTertiary ?? this.fgTertiary,
      accent: accent ?? this.accent,
      accentSoft: accentSoft ?? this.accentSoft,
      accentOn: accentOn ?? this.accentOn,
      green: green ?? this.green,
      amber: amber ?? this.amber,
      red: red ?? this.red,
      termBg: termBg ?? this.termBg,
      termFg: termFg ?? this.termFg,
      codeBg: codeBg ?? this.codeBg,
      radiusSm: radiusSm ?? this.radiusSm,
      radiusMd: radiusMd ?? this.radiusMd,
      radiusLg: radiusLg ?? this.radiusLg,
      radiusSheet: radiusSheet ?? this.radiusSheet,
    );
  }

  @override
  FugueTokens lerp(ThemeExtension<FugueTokens>? other, double t) {
    if (other is! FugueTokens) return this;
    return FugueTokens(
      isDark: t < 0.5 ? isDark : other.isDark,
      bg: Color.lerp(bg, other.bg, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceRaised: Color.lerp(surfaceRaised, other.surfaceRaised, t)!,
      surfacePill: Color.lerp(surfacePill, other.surfacePill, t)!,
      surfacePillActive: Color.lerp(surfacePillActive, other.surfacePillActive, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      fg: Color.lerp(fg, other.fg, t)!,
      fgSecondary: Color.lerp(fgSecondary, other.fgSecondary, t)!,
      fgTertiary: Color.lerp(fgTertiary, other.fgTertiary, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t)!,
      accentOn: Color.lerp(accentOn, other.accentOn, t)!,
      green: Color.lerp(green, other.green, t)!,
      amber: Color.lerp(amber, other.amber, t)!,
      red: Color.lerp(red, other.red, t)!,
      termBg: Color.lerp(termBg, other.termBg, t)!,
      termFg: Color.lerp(termFg, other.termFg, t)!,
      codeBg: Color.lerp(codeBg, other.codeBg, t)!,
      radiusSm: radiusSm,
      radiusMd: radiusMd,
      radiusLg: radiusLg,
      radiusSheet: radiusSheet,
    );
  }
}

extension FugueTokensContext on BuildContext {
  FugueTokens get fugueTokens =>
      Theme.of(this).extension<FugueTokens>() ?? FugueTokens.dark;
}
