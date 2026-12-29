import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../core/terminal/reader_parser.dart';
import '../../theme/fugue_tokens.dart';

/// Structured "精读" (Agent Reader) viewport converting CLI output into
/// scannable mobile cards with collapsible tool/thought steps.
class FugueReaderView extends StatelessWidget {
  const FugueReaderView({super.key, required this.controller});

  final FugueController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final blk = controller.activeBlock;
    final blocks = ReaderParser.parse(controller.activeBuffer);

    return Container(
      color: t.bg,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        children: [
          // Compact metadata header pill
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: t.surface,
              borderRadius: BorderRadius.circular(t.radiusMd),
              border: Border.all(color: t.border),
            ),
            child: Row(
              children: [
                Expanded(
                  child: RichText(
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    text: TextSpan(
                      style: TextStyle(fontSize: 12.5, color: t.fgSecondary),
                      children: [
                        TextSpan(
                          text: blk?.programName.isNotEmpty == true
                              ? blk!.programName
                              : 'shell',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: t.fg,
                          ),
                        ),
                        if (blk?.cwd.isNotEmpty == true)
                          TextSpan(text: ' · ${blk!.cwd}'),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  controller.mode == ConnectionMode.live ? '实时同步中' : '演示视图',
                  style: TextStyle(fontSize: 11.5, color: t.fgSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (blocks.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: Text(
                  '暂无可精读的输出内容',
                  style: TextStyle(fontSize: 13, color: t.fgSecondary),
                ),
              ),
            )
          else
            ...blocks.map((block) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _ReaderBlockCard(block: block),
                )),
        ],
      ),
    );
  }
}

class _ReaderBlockCard extends StatefulWidget {
  const _ReaderBlockCard({required this.block});
  final ReaderBlock block;

  @override
  State<_ReaderBlockCard> createState() => _ReaderBlockCardState();
}

class _ReaderBlockCardState extends State<_ReaderBlockCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final b = widget.block;

    switch (b.kind) {
      case ReaderBlockKind.userPrompt:
        return Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            color: t.accentSoft,
            borderRadius: BorderRadius.circular(t.radiusMd),
            border: Border.all(color: t.accent.withValues(alpha: 0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '你发送的 Prompt',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: t.accent,
                ),
              ),
              const SizedBox(height: 6),
              SelectableText(
                b.text,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.5,
                  fontWeight: FontWeight.w500,
                  color: t.fg,
                ),
              ),
            ],
          ),
        );

      case ReaderBlockKind.command:
        return Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(t.radiusMd),
            border: Border.all(color: t.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '终端命令',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: t.fgSecondary,
                ),
              ),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: t.codeBg,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  b.text,
                  style: TextStyle(
                    fontFamily: 'Menlo',
                    fontFamilyFallback: const ['SF Mono', 'monospace'],
                    fontSize: 12.5,
                    height: 1.45,
                    color: t.fg,
                  ),
                ),
              ),
            ],
          ),
        );

      case ReaderBlockKind.toolGroup:
        return Container(
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(t.radiusMd),
            border: Border.all(color: t.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GestureDetector(
                onTap: () => setState(() => _expanded = !_expanded),
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '执行了 ${b.items.length} 步工具 / 思考',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: t.fgSecondary,
                          ),
                        ),
                      ),
                      Text(
                        _expanded ? '收起' : '展开',
                        style: TextStyle(
                          fontSize: 12,
                          color: t.fgSecondary,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        _expanded
                            ? Icons.keyboard_arrow_up_rounded
                            : Icons.keyboard_arrow_down_rounded,
                        size: 16,
                        color: t.fgSecondary,
                      ),
                    ],
                  ),
                ),
              ),
              if (_expanded)
                Container(
                  padding: const EdgeInsets.fromLTRB(13, 8, 13, 12),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: t.border)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: b.items
                        .map((item) => Padding(
                              padding: const EdgeInsets.only(bottom: 5),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Container(
                                      width: 5,
                                      height: 5,
                                      decoration: BoxDecoration(
                                        color: t.green,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      item,
                                      style: TextStyle(
                                        fontFamily: 'Menlo',
                                        fontFamilyFallback: const [
                                          'SF Mono',
                                          'monospace',
                                        ],
                                        fontSize: 12,
                                        height: 1.45,
                                        color: t.fgSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ))
                        .toList(),
                  ),
                ),
            ],
          ),
        );

      case ReaderBlockKind.assistantReply:
        return Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(t.radiusMd),
            border: Border.all(color: t.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '输出 / 回复',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: t.fgSecondary,
                ),
              ),
              const SizedBox(height: 6),
              SelectableText(
                b.text,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.55,
                  color: t.fg,
                ),
              ),
            ],
          ),
        );
    }
  }
}
