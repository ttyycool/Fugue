import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';

class _QuickKeySpec {
  const _QuickKeySpec(this.label, this.seq, {this.danger = false});
  final String label;
  final String seq;
  final bool danger;
}

const List<_QuickKeySpec> _kQuickKeys = [
  _QuickKeySpec('Esc', '\x1b'),
  _QuickKeySpec('Tab', '\t'),
  _QuickKeySpec('Ctrl+C', '\x03', danger: true),
  _QuickKeySpec('Ctrl+D', '\x04'),
  _QuickKeySpec('↑', '\x1b[A'),
  _QuickKeySpec('↓', '\x1b[B'),
  _QuickKeySpec('←', '\x1b[D'),
  _QuickKeySpec('→', '\x1b[C'),
  _QuickKeySpec('Enter', '\r'),
];

/// Ergonomic bottom input dock:
/// 1. Context-aware Approval Bar (when terminal asks for y/N / Enter confirmation)
/// 2. Horizontally scrollable Quick Keys + Raw Direct-Key toggle
/// 3. IME-safe multi-line Composer + Snippets drawer trigger + Send button
class FugueInputDock extends StatefulWidget {
  const FugueInputDock({
    super.key,
    required this.controller,
    required this.onOpenSnippets,
  });

  final FugueController controller;
  final VoidCallback onOpenSnippets;

  @override
  State<FugueInputDock> createState() => _FugueInputDockState();
}

class _FugueInputDockState extends State<FugueInputDock> {
  final TextEditingController _textCtrl = TextEditingController();

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final val = _textCtrl.text;
    if (val.isEmpty) {
      widget.controller.sendInput('\r');
      return;
    }
    widget.controller.sendInput('$val\r');
    _textCtrl.clear();
  }

  void _onChanged(String val) {
    // Only forward immediately in raw mode when IME composing has settled.
    if (!widget.controller.rawKeyMode) return;
    if (_textCtrl.value.composing.isValid) return;
    if (val.isNotEmpty) {
      widget.controller.sendInput(val);
      _textCtrl.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final ctrl = widget.controller;
    final approvalPrompt = ctrl.activeApprovalPrompt;

    return Container(
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(top: BorderSide(color: t.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 1. Context-aware Approval Bar
              if (approvalPrompt != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: t.amber.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: t.amber.withValues(alpha: 0.45)),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.notifications_active_outlined,
                          size: 15,
                          color: t.amber,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            approvalPrompt,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: t.fg,
                            ),
                          ),
                        ),
                        _ActionChip(
                          label: '取消',
                          onTap: () => ctrl.sendInput('\x1b'),
                          bg: t.surfacePill,
                          fg: t.fgSecondary,
                        ),
                        const SizedBox(width: 6),
                        _ActionChip(
                          label: '✓ 确认',
                          onTap: () => ctrl.sendInput('\r'),
                          bg: t.green,
                          fg: Colors.white,
                        ),
                      ],
                    ),
                  ),
                ),

              // 2. Quick Keys Bar
              SizedBox(
                height: 34,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    for (final key in _kQuickKeys) ...[
                      _QuickKeyButton(
                        label: key.label,
                        danger: key.danger,
                        onTap: () => ctrl.sendInput(key.seq),
                      ),
                      const SizedBox(width: 6),
                    ],
                    _QuickKeyButton(
                      label: ctrl.rawKeyMode ? '直通: 开' : '直通: 关',
                      active: ctrl.rawKeyMode,
                      onTap: ctrl.toggleRawKeyMode,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),

              // 3. Composer Row
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    GestureDetector(
                      key: const Key('btn_open_snippets'),
                      onTap: widget.onOpenSnippets,
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: t.surfacePill,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: t.border),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          '⌘',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: t.fg,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Container(
                        constraints: const BoxConstraints(
                          minHeight: 40,
                          maxHeight: 110,
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: t.bg,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: t.borderStrong),
                        ),
                        child: TextField(
                          key: const Key('composer_input'),
                          controller: _textCtrl,
                          onChanged: _onChanged,
                          onSubmitted: (_) => _submit(),
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          style: TextStyle(fontSize: 14, color: t.fg),
                          decoration: InputDecoration(
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 10,
                            ),
                            border: InputBorder.none,
                            hintText: '输入命令或发给 Agent 的消息…',
                            hintStyle: TextStyle(
                              fontSize: 13.5,
                              color: t.fgTertiary,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GestureDetector(
                      key: const Key('btn_send'),
                      onTap: _submit,
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: t.accent,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.arrow_upward_rounded,
                          size: 20,
                          color: t.accentOn,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickKeyButton extends StatelessWidget {
  const _QuickKeyButton({
    required this.label,
    required this.onTap,
    this.danger = false,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool danger;
  final bool active;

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
          color: active ? t.accentSoft : t.surfacePill,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: active ? t.accent : t.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'Menlo',
            fontFamilyFallback: const ['SF Mono', 'monospace'],
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: active
                ? t.accent
                : danger
                    ? t.red
                    : t.fg,
          ),
        ),
      ),
    );
  }
}

class _ActionChip extends StatelessWidget {
  const _ActionChip({
    required this.label,
    required this.onTap,
    required this.bg,
    required this.fg,
  });

  final String label;
  final VoidCallback onTap;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(7),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: fg,
          ),
        ),
      ),
    );
  }
}
