import '../protocol/fugue_models.dart';

class DemoDataset {
  const DemoDataset({
    required this.sessions,
    required this.buffers,
  });

  final List<SessionSnapshot> sessions;
  final Map<String, String> buffers;
}

class QuickSnippet {
  const QuickSnippet({
    required this.command,
    required this.description,
  });

  final String command;
  final String description;
}

const List<QuickSnippet> kDefaultQuickSnippets = [
  QuickSnippet(command: 'git status', description: '查看仓库改动'),
  QuickSnippet(command: 'ls -la', description: '列出当前目录'),
  QuickSnippet(command: 'agy', description: '启动 Antigravity'),
  QuickSnippet(command: 'claude', description: '启动 Claude Code'),
  QuickSnippet(command: 'clear', description: '清屏'),
  QuickSnippet(command: 'uname -a', description: '查看机器信息'),
];

// Preset servers must never embed real host credentials or auth tokens in source control.

DemoDataset buildDemoDataset() {
  const agyBuffer =
      '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m/data00/home/devbox.qa\x1b[0m\$ agy -i "你好！介绍一下这台机器"\n\n'
      '    \x1b[1;34mAntigravity CLI 1.5.20\x1b[0m\n'
      '    \x1b[2mGemini 4 Neon (High) · /data00/home/devbox.qa\x1b[0m\n'
      '────────────────────────────────────────\n'
      '\x1b[1;34m> 你好！请用一句简短的中文回复我，并告诉我你当前运行在哪台机器的什么操作系统和目录上。\x1b[0m\n\n'
      '\x1b[32m●\x1b[0m Ran (hostname && pwd && uname -srm && cat /etc/os-release)\n'
      '\x1b[33m●\x1b[0m Explored 2 files (hostname, os-release)\n'
      '\x1b[2m▸ Thought for 12s, 1.7k tokens\x1b[0m\n\n'
      '  你好，我当前运行在机器 \x1b[48;5;238m sample-host \x1b[0m 的 \x1b[48;5;238m Debian GNU/Linux 10 (buster) \x1b[0m 系统上，默认项目目录为 \x1b[48;5;238m /home/devbox.qa/.gemini/antigravity-cli/scratch \x1b[0m。\n\n'
      '────────────────────────────────────────\n'
      '> Auto mode: edits & safe commands auto-approved';

  const shellBuffer =
      '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~/Fugue\x1b[0m\$ git status -sb\n'
      '\x1b[36m## feat/rust-server-separation...origin/feat/rust-server-separation\x1b[0m\n'
      ' \x1b[32mM\x1b[0m clients/fugue-gpui/src/terminal.rs\n'
      ' \x1b[33m??\x1b[0m clients/fugue-flutter/\n'
      '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~/Fugue\x1b[0m\$ ';

  const buildBuffer =
      '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~/Fugue/server\x1b[0m\$ cargo test --workspace\n'
      '   \x1b[1;32mCompiling\x1b[0m fugue-protocol v0.1.0\n'
      '   \x1b[1;32mCompiling\x1b[0m fugue-server v0.1.0\n'
      'test result: \x1b[1;32mok\x1b[0m. 42 passed; 0 failed; finished in 1.18s\n'
      '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~/Fugue/server\x1b[0m\$ ';

  const sessions = [
    SessionSnapshot(
      sessionId: 'demo-sess-1',
      label: 'devbox-agy',
      cwd: '/data00/home/devbox.qa',
      activeWindowId: 'demo-win-1',
      windows: [
        WindowSnapshot(
          windowId: 'demo-win-1',
          sessionId: 'demo-sess-1',
          label: 'agy · Gemini 4 Neon',
          focusedBlockId: 'demo-blk-1',
          blocks: [
            BlockSnapshot(
              blockId: 'demo-blk-1',
              windowId: 'demo-win-1',
              sessionId: 'demo-sess-1',
              title: 'agy · Gemini 4 Neon',
              programName: 'agy',
              cwd: '/data00/home/devbox.qa',
            ),
          ],
        ),
        WindowSnapshot(
          windowId: 'demo-win-2',
          sessionId: 'demo-sess-1',
          label: 'devbox-shell',
          focusedBlockId: 'demo-blk-2',
          blocks: [
            BlockSnapshot(
              blockId: 'demo-blk-2',
              windowId: 'demo-win-2',
              sessionId: 'demo-sess-1',
              title: 'devbox-shell',
              programName: 'bash',
              cwd: '/data00/home/devbox.qa/Fugue',
            ),
          ],
        ),
      ],
    ),
    SessionSnapshot(
      sessionId: 'demo-sess-2',
      label: 'devbox.qa',
      cwd: '/data00/home/devbox.qa/Fugue/server',
      activeWindowId: 'demo-win-3',
      windows: [
        WindowSnapshot(
          windowId: 'demo-win-3',
          sessionId: 'demo-sess-2',
          label: 'git-build',
          focusedBlockId: 'demo-blk-3',
          blocks: [
            BlockSnapshot(
              blockId: 'demo-blk-3',
              windowId: 'demo-win-3',
              sessionId: 'demo-sess-2',
              title: 'git-build',
              programName: 'bash',
              cwd: '/data00/home/devbox.qa/Fugue/server',
            ),
          ],
        ),
      ],
    ),
  ];

  return DemoDataset(
    sessions: sessions,
    buffers: {
      'demo-blk-1': agyBuffer,
      'demo-blk-2': shellBuffer,
      'demo-blk-3': buildBuffer,
    },
  );
}
