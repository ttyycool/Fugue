import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:fugue_mobile/core/terminal/ansi_parser.dart';
import 'package:fugue_mobile/core/terminal/reader_parser.dart';

void main() {
  group('AnsiParser', () {
    test('strips non-SGR escapes including 2-byte HTS and xterm modifyOtherKeys', () {
      const raw = '\x1bH\x1bH\x1b[1;32muser@host\x1b[0m\$ ls\x1b[>4;2m\n\n\n\n';
      final plain = AnsiParser.stripAllAnsi(raw);
      expect(plain, 'user@host\$ ls');
    });

    test('parses 16-color, 256-color, and truecolor SGR runs', () {
      const raw = '\x1b[1;32mok\x1b[0m \x1b[38;2;10;20;30mrgb\x1b[0m';
      final runs = AnsiParser.parse(raw, dark: true);
      expect(runs.length, 3);
      expect(runs[0].text, 'ok');
      expect(runs[0].bold, isTrue);
      expect(runs[0].fg, const Color(0xFF34C759));
      expect(runs[2].text, 'rgb');
      expect(runs[2].fg, const Color.fromARGB(255, 10, 20, 30));
    });

    test('adapts dark 256-color background badges to soft lavender in light mode', () {
      const raw = '\x1b[48;5;238m sample-host \x1b[0m';
      final lightRuns = AnsiParser.parse(raw, dark: false);
      expect(lightRuns.single.bg, const Color(0x217C5CBF));

      final darkRuns = AnsiParser.parse(raw, dark: true);
      expect(darkRuns.single.bg, isNot(const Color(0x217C5CBF)));
    });
  });

  group('ReaderParser', () {
    test('extracts shell command, user prompt, tool group, and assistant reply cards', () {
      const raw =
          'devbox@host:~/app\$ agy\n'
          '────────────────────────\n'
          '> 帮我检查构建状态\n'
          '● Ran (cargo test)\n'
          '● Explored 2 files\n'
          '▸ Thought for 5s\n'
          '构建全部通过，共 42 项测试。\n'
          '? for shortcuts\n';

      final blocks = ReaderParser.parse(raw);
      expect(blocks.map((b) => b.kind).toList(), [
        ReaderBlockKind.command,
        ReaderBlockKind.userPrompt,
        ReaderBlockKind.toolGroup,
        ReaderBlockKind.assistantReply,
      ]);
      expect(blocks[1].text, '帮我检查构建状态');
      expect(blocks[2].items.length, 3);
      expect(blocks[3].text, '构建全部通过，共 42 项测试。');
    });

    test('detects interactive approval prompts in terminal tail', () {
      expect(
        ReaderParser.detectApprovalPrompt('Do you trust this workspace? [Y/n]'),
        isNotNull,
      );
      expect(
        ReaderParser.detectApprovalPrompt('normal output without prompt'),
        isNull,
      );
    });
  });
}
