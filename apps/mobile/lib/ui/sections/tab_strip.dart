import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';

class FugueTabStrip extends StatelessWidget {
  const FugueTabStrip({super.key, required this.controller});

  final FugueController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final session = controller.activeSession;
    final windows = session?.windows ?? const [];
    final activeWinId = controller.activeWindow?.windowId;

    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(bottom: BorderSide(color: t.border)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        itemCount: windows.length + 1,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, index) {
          if (index == windows.length) {
            return GestureDetector(
              key: const Key('btn_new_tab'),
              onTap: controller.createNewTab,
              child: Container(
                width: 32,
                height: 30,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: t.borderStrong),
                ),
                child: Icon(Icons.add, size: 16, color: t.fgSecondary),
              ),
            );
          }

          final win = windows[index];
          final active = win.windowId == activeWinId;
          final unread = controller.unreadWindowIds.contains(win.windowId);

          return GestureDetector(
            onTap: () => controller.selectWindow(session!.sessionId, win.windowId),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              padding: const EdgeInsets.symmetric(horizontal: 11),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: active ? t.accentSoft : t.surfacePill,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: active ? t.accent.withValues(alpha: 0.65) : t.border,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    win.displayLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      color: active ? t.fg : t.fgSecondary,
                    ),
                  ),
                  if (unread && !active) ...[
                    const SizedBox(width: 6),
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: t.accent,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
