#!/bin/sh
# Optional shell output for the explicit demo and interaction checks.
set -eu
printf '\033[2J\033[H'
case "${1:-workspace}" in
    workspace)
        printf '\033[1mLocal development\033[0m\n\n'
        printf '\033[38;2;57;141;100m❯\033[0m  pwd\n'
        pwd
        printf '\n\033[38;2;57;141;100m❯\033[0m  ls apps/macos/Sources/Terminal\n'
        ls apps/macos/Sources/Terminal
        printf '\n\033[38;2;57;141;100m❯\033[0m  swift --version\n'
        swift --version
        ;;
    colors)
        printf '\033[1mTerminal palette\033[0m\n\n'
        i=0
        while [ "$i" -lt 16 ]; do
            printf '\033[48;5;%sm   \033[0m ' "$i"
            i=$((i + 1))
            if [ "$i" -eq 8 ]; then printf '\n\n'; fi
        done
        printf '\n\n\033[1mBold\033[0m  ·  \033[3mItalic\033[0m  ·  \033[4mUnderline\033[0m\n'
        printf '\n\033[38;2;206;76;104mTrue color\033[0m  \033[38;2;52;118;189m#3476bd\033[0m  \033[38;2;57;141;100m#398d64\033[0m\n'
        printf '\nUnicode\n\n  中文输入  ·  日本語  ·  café  ·  🙂\n'
        printf '\n\033[1mLive PTY output\033[0m\n\n'
        i=0
        while [ "$i" -le 20 ]; do
            printf '\r  \033[38;2;64;154;171mProgress: %3s%%\033[0m' "$((i * 5))"
            sleep 0.1
            i=$((i + 1))
        done
        printf '\n\n\033[38;2;57;141;100m✓\033[0m  Finished\n'
        ;;
    layout)
        printf '\033[1mWindow layout\033[0m\n\n'
        printf '\033[38;2;64;154;171m┌──────────────────┬──────────────────┐\n'
        printf '│  Local workspace │                  │\n'
        printf '│                  │  Terminal       │\n'
        printf '├──────────────────┤  palette        │\n'
        printf '│  Window layout   │                  │\n'
        printf '└──────────────────┴──────────────────┘\033[0m\n\n'
        printf '\033[38;2;144;145;142mCmd+D\033[0m         Split right\n'
        printf '\033[38;2;144;145;142mCmd+Shift+D\033[0m   Split down\n'
        printf '\033[38;2;144;145;142mCmd+Shift+P\033[0m   Command palette\n'
        printf '\033[38;2;144;145;142mCmd+Left/Right\033[0m  Shell line start/end\n'
        printf '\033[38;2;144;145;142mCmd+Delete\033[0m    Shell Control-U\n'
        ;;
    links)
        printf '\033[1mTerminal links\033[0m\n\n'
        printf 'Command-hover: inspect the real destination\n'
        printf 'Command-click: open a link; drag: select without opening\n'
        printf 'Right-click: Copy Link; local files also offer Show in Finder\n\n'
        printf '\033]8;;https://example.com/osc8\033\\Friendly OSC 8 label\033]8;;\033\\\n\n'
        printf 'Plain address: https://example.com/plain.\n'
        printf 'Unicode path: https://example.com/中文\n'
        printf '\033]8;;file:///private/tmp\033\\Local temporary folder\033]8;;\033\\\n'
        printf '\033]8;;mailto:fugue-probe@example.invalid?subject=Fugue\033\\Mail link (opens a draft only when clicked)\033]8;;\033\\\n'
        printf '\033]8;;vscode://file/private/tmp\033\\Editor app link (asks before opening)\033]8;;\033\\\n'
        printf 'Wrapped address: https://example.com/long/path/that/can/wrap/when/a/pane/is/narrow/without/changing/the/destination?source=local-terminal\n'
        ;;
    sync)
        trap 'printf "\033[?2026l\033[?25h"' 0
        trap 'exit 1' HUP INT TERM
        printf '\033[?25l'
        i=1
        while [ "$i" -le 40 ]; do
            printf '\033[?2026h\033[2J\033[HFrame %02d: updating...\n' "$i"
            sleep 0.08
            printf '\033[HFrame %02d: complete   \n\nOnly complete frames should appear.\n' "$i"
            printf '\033[?2026l'
            sleep 0.04
            i=$((i + 1))
        done
        ;;
    history)
        i=1
        while [ "$i" -le 140 ]; do
            printf '[%03d] Local PTY history: inspect this row with the native scrollbar.\n' "$i"
            i=$((i + 1))
        done
        printf '\nCmd+Up / Cmd+Down: oldest / newest output\n'
        printf 'Shift+Page Up / Shift+Page Down: browse one viewport\n'
        printf 'Cmd+F: find "[025]" without replacing the copy selection\n'
        ;;
esac
