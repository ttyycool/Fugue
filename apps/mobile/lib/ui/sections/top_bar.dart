import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';
import '../components/segmented_pill.dart';
import '../components/status_dot.dart';

class FugueTopBar extends StatelessWidget {
  const FugueTopBar({
    super.key,
    required this.controller,
    required this.onOpenSessions,
    required this.onOpenSettings,
  });

  final FugueController controller;
  final VoidCallback onOpenSessions;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final sessionTitle = controller.activeSession?.displayName ?? '未选择会话';

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(bottom: BorderSide(color: t.border)),
      ),
      child: Row(
        children: [
          // Session Switcher Pill
          Expanded(
            child: GestureDetector(
              key: const Key('btn_open_sessions'),
              onTap: onOpenSessions,
              behavior: HitTestBehavior.opaque,
              child: Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: t.surfacePill,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: t.border),
                ),
                child: Row(
                  children: [
                    StatusDot(mode: controller.mode),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            sessionTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: t.fg,
                              height: 1.15,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            controller.hostSubtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: t.fgSecondary,
                              height: 1.1,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 16,
                      color: t.fgSecondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Terminal / Reader Segmented Switch
          SegmentedPill<ViewportMode>(
            value: controller.viewportMode,
            options: const [
              SegmentedOption(value: ViewportMode.terminal, label: '终端'),
              SegmentedOption(value: ViewportMode.reader, label: '精读'),
            ],
            onChanged: controller.setViewportMode,
            height: 36,
          ),
          const SizedBox(width: 8),
          // Settings button
          GestureDetector(
            key: const Key('btn_open_settings'),
            onTap: onOpenSettings,
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: t.surfacePill,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: t.border),
              ),
              child: Icon(Icons.more_horiz, size: 18, color: t.fg),
            ),
          ),
        ],
      ),
    );
  }
}
