import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';
import '../components/sheet_scaffold.dart';
import '../sections/input_dock.dart';
import '../sections/reader_view.dart';
import '../sections/tab_strip.dart';
import '../sections/terminal_view.dart';
import '../sections/top_bar.dart';
import '../sheets/connect_server_sheet.dart';
import '../sheets/sessions_sheet.dart';
import '../sheets/settings_sheet.dart';
import '../sheets/snippets_sheet.dart';

/// Top-level composition screen.
/// Keeps layout assembly super thin so individual sections or sheets can be
/// restyled or replaced independently in future UI iterations.
class MobileHomeScreen extends StatelessWidget {
  const MobileHomeScreen({super.key, required this.controller});

  final FugueController controller;

  void _openSessions(BuildContext context) {
    FugueSheetScaffold.show<void>(
      context: context,
      builder: (_) => SessionsSheet(
        controller: controller,
        onOpenConnectServer: () => _openConnectServer(context),
      ),
    );
  }

  void _openConnectServer(BuildContext context) {
    FugueSheetScaffold.show<void>(
      context: context,
      builder: (_) => ConnectServerSheet(controller: controller),
    );
  }

  void _openSnippets(BuildContext context) {
    FugueSheetScaffold.show<void>(
      context: context,
      builder: (_) => SnippetsSheet(controller: controller),
    );
  }

  void _openSettings(BuildContext context) {
    FugueSheetScaffold.show<void>(
      context: context,
      builder: (_) => SettingsSheet(controller: controller),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final t = context.fugueTokens;
        return Scaffold(
          backgroundColor: t.bg,
          body: SafeArea(
            bottom: false,
            child: Stack(
              children: [
                Column(
                  children: [
                    FugueTopBar(
                      controller: controller,
                      onOpenSessions: () => _openSessions(context),
                      onOpenSettings: () => _openSettings(context),
                    ),
                    FugueTabStrip(controller: controller),
                    Expanded(
                      child: GestureDetector(
                        onHorizontalDragEnd: (details) {
                          final velocity = details.primaryVelocity ?? 0;
                          if (velocity < -320) {
                            controller.stepTab(1);
                          } else if (velocity > 320) {
                            controller.stepTab(-1);
                          }
                        },
                        child: controller.viewportMode == ViewportMode.terminal
                            ? FugueTerminalView(controller: controller)
                            : FugueReaderView(controller: controller),
                      ),
                    ),
                    FugueInputDock(
                      controller: controller,
                      onOpenSnippets: () => _openSnippets(context),
                    ),
                  ],
                ),

                // Non-intrusive floating toast banner
                if (controller.toastMessage != null)
                  Positioned(
                    top: 58,
                    left: 24,
                    right: 24,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: t.surfaceRaised.withValues(alpha: 0.96),
                            borderRadius: BorderRadius.circular(99),
                            border: Border.all(color: t.borderStrong),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.28),
                                blurRadius: 14,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: Text(
                            controller.toastMessage!,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: t.fg,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
