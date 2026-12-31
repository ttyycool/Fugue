import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../core/terminal/ansi_parser.dart';
import '../../theme/fugue_tokens.dart';

class FugueTerminalView extends StatefulWidget {
  const FugueTerminalView({super.key, required this.controller});

  final FugueController controller;

  @override
  State<FugueTerminalView> createState() => _FugueTerminalViewState();
}

class _FugueTerminalViewState extends State<FugueTerminalView> {
  final ScrollController _vScroll = ScrollController();
  bool _pinnedBottom = true;
  bool _cursorVisible = true;
  Timer? _cursorTimer;
  String _lastRenderedBuffer = '';
  int _lastCols = 0;
  int _lastRows = 0;

  @override
  void initState() {
    super.initState();
    _vScroll.addListener(_onScroll);
    _cursorTimer = Timer.periodic(const Duration(milliseconds: 560), (_) {
      if (!mounted) return;
      setState(() => _cursorVisible = !_cursorVisible);
    });
  }

  @override
  void dispose() {
    _cursorTimer?.cancel();
    _vScroll.removeListener(_onScroll);
    _vScroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_vScroll.hasClients) return;
    final pos = _vScroll.position;
    final pinned = (pos.maxScrollExtent - pos.pixels) < 36;
    if (pinned != _pinnedBottom) {
      setState(() => _pinnedBottom = pinned);
    }
  }

  void _scrollToBottom({bool animate = false}) {
    if (!_vScroll.hasClients) return;
    final target = _vScroll.position.maxScrollExtent;
    if (animate) {
      _vScroll.animateTo(
        target,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    } else {
      _vScroll.jumpTo(target);
    }
  }

  void _syncPtyDimensions(BoxConstraints constraints, double fontSize) {
    final charWidth = fontSize * 0.62;
    final lineHeight = fontSize * 1.48;
    final cols = ((constraints.maxWidth - 24) / charWidth).floor().clamp(36, 200);
    final rows = ((constraints.maxHeight - 24) / lineHeight).floor().clamp(14, 70);
    if (cols != _lastCols || rows != _lastRows) {
      _lastCols = cols;
      _lastRows = rows;
      widget.controller.notifyTerminalViewportSize(cols, rows);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final ctrl = widget.controller;
    final raw = ctrl.activeBuffer;

    if (raw != _lastRenderedBuffer) {
      _lastRenderedBuffer = raw;
      if (_pinnedBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pinnedBottom) _scrollToBottom();
        });
      }
    }

    final runs = AnsiParser.parse(raw, dark: t.isDark);
    final baseStyle = TextStyle(
      fontFamily: 'Menlo',
      fontFamilyFallback: const ['SF Mono', 'JetBrains Mono', 'monospace'],
      fontSize: ctrl.fontSize,
      height: 1.48,
      color: t.termFg,
    );

    final spans = <InlineSpan>[
      for (final run in runs)
        TextSpan(
          text: run.text,
          style: run.hasStyle
              ? TextStyle(
                  color: run.dim
                      ? (run.fg ?? t.termFg).withValues(alpha: 0.62)
                      : run.fg,
                  backgroundColor: run.bg,
                  fontWeight: run.bold ? FontWeight.w700 : null,
                  fontStyle: run.italic ? FontStyle.italic : null,
                  decoration: run.underline ? TextDecoration.underline : null,
                )
              : null,
        ),
      WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 140),
          opacity: _cursorVisible ? 0.92 : 0.15,
          child: Container(
            width: ctrl.fontSize * 0.56,
            height: ctrl.fontSize * 1.24,
            margin: const EdgeInsets.only(left: 1),
            decoration: BoxDecoration(
              color: t.accent,
              borderRadius: BorderRadius.circular(1.5),
            ),
          ),
        ),
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        _syncPtyDimensions(constraints, ctrl.fontSize);

        Widget content = SelectableText.rich(
          TextSpan(style: baseStyle, children: spans),
          textWidthBasis: TextWidthBasis.parent,
        );

        if (!ctrl.wrapLines) {
          content = SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth - 24),
              child: content,
            ),
          );
        }

        return Container(
          color: t.termBg,
          child: Stack(
            children: [
              Positioned.fill(
                child: SingleChildScrollView(
                  controller: _vScroll,
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                  child: content,
                ),
              ),
              if (!_pinnedBottom)
                Positioned(
                  right: 14,
                  bottom: 14,
                  child: GestureDetector(
                    onTap: () {
                      setState(() => _pinnedBottom = true);
                      _scrollToBottom(animate: true);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: t.surfaceRaised,
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(color: t.borderStrong),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.24),
                            blurRadius: 10,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.arrow_downward_rounded,
                            size: 14,
                            color: t.accent,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '回到底部',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: t.fg,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
