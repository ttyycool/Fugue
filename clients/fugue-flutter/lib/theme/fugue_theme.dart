import 'package:material_ui/material_ui.dart';

import 'fugue_tokens.dart';

class FugueTheme {
  static ThemeData build({required bool dark}) {
    final tokens = dark ? FugueTokens.dark : FugueTokens.light;
    final brightness = dark ? Brightness.dark : Brightness.light;

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      scaffoldBackgroundColor: tokens.bg,
      colorScheme: ColorScheme(
        brightness: brightness,
        primary: tokens.accent,
        onPrimary: tokens.accentOn,
        secondary: tokens.accent,
        onSecondary: tokens.accentOn,
        error: tokens.red,
        onError: Colors.white,
        surface: tokens.surface,
        onSurface: tokens.fg,
      ),
      dividerColor: tokens.border,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      extensions: [tokens],
    );
  }
}
