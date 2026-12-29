import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';
import '../components/segmented_pill.dart';
import '../components/sheet_scaffold.dart';

class SettingsSheet extends StatelessWidget {
  const SettingsSheet({super.key, required this.controller});

  final FugueController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;

    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        return FugueSheetScaffold(
          title: '设置与显示',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _SettingRow(
                label: '外观主题',
                trailing: SegmentedPill<bool>(
                  value: controller.isDarkMode,
                  options: const [
                    SegmentedOption(value: true, label: '深色'),
                    SegmentedOption(value: false, label: '浅色'),
                  ],
                  onChanged: controller.setDarkMode,
                  height: 32,
                ),
              ),
              const SizedBox(height: 10),
              _SettingRow(
                label: '终端字号 (${controller.fontSize.toInt()}pt)',
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _MiniButton(
                      label: 'A-',
                      onTap: () => controller.setFontSize(controller.fontSize - 1),
                    ),
                    const SizedBox(width: 6),
                    _MiniButton(
                      label: '默认',
                      onTap: () => controller.setFontSize(13.0),
                    ),
                    const SizedBox(width: 6),
                    _MiniButton(
                      label: 'A+',
                      onTap: () => controller.setFontSize(controller.fontSize + 1),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              _SettingRow(
                label: '自动换行',
                trailing: SegmentedPill<bool>(
                  value: controller.wrapLines,
                  options: const [
                    SegmentedOption(value: true, label: '开启'),
                    SegmentedOption(value: false, label: '关闭'),
                  ],
                  onChanged: controller.setWrapLines,
                  height: 32,
                ),
              ),
              const SizedBox(height: 14),
              Container(
                decoration: BoxDecoration(
                  color: t.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: t.border),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    _ActionRow(
                      icon: Icons.copy_all_rounded,
                      label: '复制当前屏幕',
                      onTap: () async {
                        await Clipboard.setData(
                          ClipboardData(text: controller.activePlainText),
                        );
                        if (!context.mounted) return;
                        Navigator.of(context).pop();
                        controller.showToast('已复制当前终端屏幕内容');
                      },
                    ),
                    _ActionRow(
                      icon: Icons.refresh_rounded,
                      label: '刷新会话',
                      onTap: () async {
                        Navigator.of(context).pop();
                        if (controller.mode == ConnectionMode.live) {
                          await controller.refreshLiveState();
                          controller.showToast('已刷新远端会话');
                        } else {
                          controller.showToast('当前为演示模式');
                        }
                      },
                    ),
                    _ActionRow(
                      icon: Icons.close_rounded,
                      label: '关闭当前标签页',
                      danger: true,
                      isLast: true,
                      onTap: () async {
                        Navigator.of(context).pop();
                        await controller.closeActiveTab();
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({required this.label, required this.trailing});

  final String label;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: t.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: t.fg,
              ),
            ),
          ),
          trailing,
        ],
      ),
    );
  }
}

class _MiniButton extends StatelessWidget {
  const _MiniButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: t.surfacePill,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: t.border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: t.fg,
          ),
        ),
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.icon,
    required this.label,
    required this.onTap,
    this.danger = false,
    this.isLast = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool danger;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final color = danger ? t.red : t.fg;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        decoration: BoxDecoration(
          border: isLast ? null : Border(bottom: BorderSide(color: t.border)),
        ),
        child: Row(
          children: [
            Icon(icon, size: 17, color: color),
            const SizedBox(width: 10),
            Text(
              label,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
