import 'ansi_parser.dart';

enum ReaderBlockKind {
  userPrompt,
  command,
  toolGroup,
  assistantReply,
}

class ReaderBlock {
  const ReaderBlock({
    required this.kind,
    this.text = '',
    this.items = const [],
  });

  final ReaderBlockKind kind;
  final String text;
  final List<String> items;
}

/// Converts raw coding-agent / shell terminal output into mobile-friendly
/// structured cards for the "精读" (Agent Reader) view.
class ReaderParser {
  static final RegExp _ruleLineRe = RegExp(r'^[─━═]{8,}$');
  static final RegExp _autoStatusRe = RegExp(r'^auto\s*·\s*', caseSensitive: false);
  static final RegExp _autoModePromptRe =
      RegExp(r'^>\s+Auto mode:', caseSensitive: false);
  static final RegExp _toolLineRe = RegExp(
    r'^[●○▸•]\s*(Ran|Explored|Thought|Read|Edited|Created|Searched)',
    caseSensitive: false,
  );
  static final RegExp _shellPromptRe =
      RegExp(r'^[a-zA-Z0-9._-]+@[a-zA-Z0-9._-]+:.*[$#]\s*');
  static final RegExp _approvalRe = RegExp(
    r'Do you trust|Allow once|Approve\?|\[y/N\]|\[Y/n\]|Press Enter to confirm|enter Confirm',
    caseSensitive: false,
  );

  static List<ReaderBlock> parse(String rawText) {
    final plain = AnsiParser.stripAllAnsi(rawText);
    final lines = plain.split('\n');
    final blocks = <ReaderBlock>[];
    final toolBuf = <String>[];
    final textBuf = <String>[];

    void flushTools() {
      if (toolBuf.isNotEmpty) {
        blocks.add(
          ReaderBlock(
            kind: ReaderBlockKind.toolGroup,
            items: List<String>.unmodifiable(toolBuf),
          ),
        );
        toolBuf.clear();
      }
    }

    void flushText() {
      final joined = textBuf.join('\n').trim();
      if (joined.isNotEmpty) {
        blocks.add(
          ReaderBlock(
            kind: ReaderBlockKind.assistantReply,
            text: joined,
          ),
        );
      }
      textBuf.clear();
    }

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) {
        if (textBuf.isNotEmpty) textBuf.add('');
        continue;
      }
      if (_ruleLineRe.hasMatch(trimmed)) continue;
      if (trimmed.startsWith('? for shortcuts') || _autoStatusRe.hasMatch(trimmed)) {
        continue;
      }
      if (_autoModePromptRe.hasMatch(trimmed)) continue;

      if (trimmed.startsWith('> ') && trimmed.length > 3) {
        flushTools();
        flushText();
        blocks.add(
          ReaderBlock(
            kind: ReaderBlockKind.userPrompt,
            text: trimmed.substring(2).trim(),
          ),
        );
      } else if (_toolLineRe.hasMatch(trimmed)) {
        flushText();
        toolBuf.add(trimmed.replaceFirst(RegExp(r'^[●○▸•]\s*'), ''));
      } else if (_shellPromptRe.hasMatch(trimmed)) {
        flushTools();
        flushText();
        blocks.add(
          ReaderBlock(
            kind: ReaderBlockKind.command,
            text: trimmed,
          ),
        );
      } else {
        flushTools();
        textBuf.add(trimmed);
      }
    }

    flushTools();
    flushText();
    return blocks;
  }

  /// Returns a short user-facing prompt when the terminal tail appears to wait
  /// for interactive confirmation, or `null` otherwise.
  static String? detectApprovalPrompt(String rawText) {
    final plain = AnsiParser.stripAllAnsi(rawText);
    final tail = plain.length > 500 ? plain.substring(plain.length - 500) : plain;
    if (_approvalRe.hasMatch(tail)) {
      return '终端正在等待你的确认';
    }
    return null;
  }
}
