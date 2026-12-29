import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'core/state/fugue_controller.dart';
import 'theme/fugue_theme.dart';
import 'ui/screens/mobile_home_screen.dart';

class FugueMobileApp extends StatelessWidget {
  const FugueMobileApp({super.key, required this.controller});

  final FugueController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final isDark = controller.isDarkMode;
        SystemChrome.setSystemUIOverlayStyle(
          isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
        );
        return MaterialApp(
          title: 'Fugue Mobile',
          debugShowCheckedModeBanner: false,
          theme: FugueTheme.build(dark: false),
          darkTheme: FugueTheme.build(dark: true),
          themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
          home: MobileHomeScreen(controller: controller),
        );
      },
    );
  }
}
