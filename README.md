# Fugue

A native macOS terminal built for coding agents. Run Claude Code, Codex, Cursor and more side by
side, in sessions that survive app restarts and can be picked up from any browser or your phone.

- **Terminals that outlive the app.** Shells and agents run in `fugue-server`, a background process
  on your own machine. Quit Fugue and open it again, and they are where you left them. Closing a
  pane or tab ends its program.
- **Made for agents.** Claude Code, Codex, TRAE, Antigravity and Cursor: which ones are working,
  waiting or done shows on tabs, in Activity and in notifications. One agent's work can be handed to
  another.
- **Fugue Agents.** The same sessions as conversations instead of screens, in a window of their own.
  Its interface is in Chinese for now.
- **From anywhere.** Web Shell shows the same terminals and conversations in a browser or on a
  phone, on the local network or through a relay you deploy. Remote hosts that run `fugue-server`
  open in the same window.
- **Native.** AppKit draws the cells and [Ghostty](https://github.com/ghostty-org/ghostty)'s
  `libghostty-vt` does the terminal emulation. Splits, floating panes, 41 built-in themes,
  configurable shortcuts and a Lua configuration.

## What is in this repository

| Path | What it is |
| --- | --- |
| `server/` | `fugue-server`, which runs the terminals and reads the agents' conversations, its Host process, and the `fugue` command-line tool (Rust; the same on macOS, Linux and Windows) |
| `shared` | What every client reads: translations, tables, themes, icons, sounds, help ([shared/README.md](shared/README.md)) |
| `apps/macos` | The macOS apps, one Swift package: the terminal (`Sources/Terminal`, AppKit), Fugue Agents, the conversation window bundled inside Fugue.app (`Sources/Agents`), the menu bar helper, and what they share |
| `apps/windows` | The Windows apps, one Rust crate (GPUI), in development: Fugue Agents' own code is in `src/agents`, the terminal's drawing and input in `src/terminal` |
| `apps/web` | The Web Shell page that `fugue-server` serves, for phones and desktop browsers |
| `apps/mobile` | A mobile client for iOS and Android (Flutter), in development |
| `relay/` | A small relay server that lets Web Shell be reached from outside the local network ([deployment guide](relay/README.md), in Chinese) |

How the parts work together is described in
[docs/rust-server-architecture.md](docs/rust-server-architecture.md) (the server, its protocol and
the files it keeps) and [docs/fugue-deck-install.md](docs/fugue-deck-install.md) (what one install
contains, updates and restarts). Coding agents that work on this repository read
[AGENTS.md](AGENTS.md).

## Network access and privacy

By default nothing listens beyond your own machine, and Fugue makes no remote connection apart from
update checks. `fugue-server` listens on a Unix socket only your user can open and on a loopback port
guarded by a token. Three features change that, and all are off until you configure them:

- **Feishu bridge.** Mirrors coding-agent sessions to Feishu topics over an
  outbound connection to Feishu and types replies from the bot's owner and
  granted collaborators into the bound terminal. Agent output leaves the machine
  when it is on.
- **Web Shell on the network.** Serves your terminals in a browser from an HTTP listener on the
  local network, and optionally through a relay server you deploy (`relay/`). Anyone
  holding a valid link can read them, and a writable link can type into them.
- **Remote hosts.** Connects to the hosts you add, over SSH or through a relay. A link to
  `localhost` or a local network address in a remote host's terminal or conversation opens through
  that host; its server makes such a connection only for clients that hold its token, and only to
  private addresses. Public addresses open directly.

Coding agents themselves talk to their own providers, as they do in any terminal.

## Build and run

### macOS

Requires Apple Silicon macOS 14+, Xcode/Swift 6, [Rust](https://rustup.rs) and network access for the
first dependency build. Ghostty is pinned to
`93967b7f9478e94dcbb42125c8a90f34feb40d75`, built with Zig 0.17.0.
JSON Schema validation is implemented in Swift
(`apps/macos/Sources/FugueFoundation/JSONSchemaValidator.swift`); no Go toolchain is needed.
Before invoking `swift test` or `cargo test` directly in a fresh checkout, run
`sh scripts/build-ghostty.sh` so the Ghostty library exists.

```sh
sh scripts/build.sh
sh scripts/run.sh
(cd apps/macos && swift test)
(cd server && cargo test)
```

The app's build number is 1100 plus the number of commits (`scripts/build-number.sh`), so a
build needs the full history: a shallow clone gets a number that is too low. Set
`FUGUE_BUILD_NUMBER` to choose another.

Directory and resize tests run real login shells with their startup files, but isolate zsh
history per test pane so rapid PTY teardown neither locks nor writes the user's
history. This test-only environment does not change production shell startup.
PTY lifecycle/backpressure fixtures use a clean interactive Bash with history
disabled, keeping their three-second protocol checks independent of login files.
Input-routing regressions use `/usr/bin/python3` as a raw PTY byte receiver and
deliver native key events only to their owned test windows. Temporary scripts,
preferences and PTYs are removed in teardown; Python is not an app runtime dependency.

After rebuilding with a Fugue already running, use
`sh scripts/run.sh --new-instance` to launch the newly packaged executable
without closing existing windows. Ordinary launches
may reopen the existing process; rebuilding does not hot-reload its code.
After interaction testing, close all test instances and verify their processes
have exited. Do not keep launching extra instances or change the default launch
to create a fresh process on every run.

On a Mac that also runs an installed Fugue, iterate with the dev flavour instead.
`dist/Fugue.app` has the installed app's identifier (`local.fugue.terminal`), so a
second copy shares its preferences, its `/tmp/fugue-<uid>` instance registry, its
LaunchServices records and the agent hooks it installs under the home directory.
`sh scripts/build.sh --dev` packages `.cache/dev/FugueDev.app` (Debug configuration)
as Fugue Dev, identifier `local.fugue.dev`, with an orange DEV band on its icon. It pins its state directory in Info.plist
(`FugueStateDirectory`, default `~/Library/Application Support/Fugue Dev`; set
`FUGUE_DEV_STATE_DIR` at build time to choose another), so every launch, including
Finder and a direct exec, keeps its control socket, preferences, Lua configuration
and agent integrations there and never registers in the shared directory. Its bundled
`fugue` CLI only addresses Fugue Dev, even when typed into another Fugue's terminal.
It has no update feed and leaves `fugue://` links and Open With documents to the
installed app; it answers its own `fugue-dev://` links instead, for example
`open fugue-dev://settings/terminal`.
`sh scripts/run.sh --dev` builds it if needed and launches it through LaunchServices;
it runs as one instance, so quit it to pick up a rebuild. While another Fugue with the
production identity is running from elsewhere, typically `/Applications`, plain
`sh scripts/run.sh` refuses to launch `dist/Fugue.app` and points to `--dev`; add `--force`
to launch it anyway.

`sh scripts/run.sh --demo` starts the three-pane reference layout and runs the
bundled showcase shell script in real PTYs. It is an optional appearance demo;
ordinary launches open a fresh interactive shell.

The app is built at `dist/Fugue.app`. The library is statically linked, so the
app bundle runs without the checkout's `.cache` directory. Downloaded source,
headers and build products stay in `.cache`, outside source control.
The bundle includes a signed `Contents/Helpers/FuguePTYLauncher`: a small C child
that establishes the controlling terminal and becomes the shell under the same
PID. UI pane creation schedules PTY launch off the main thread, preserving early
input and the latest grid size. Closing a starting pane cancels its launch or
reaps the late child; application exit waits for that ownership handoff too.
Theme data is checked in (`apps/macos/Sources/CTerminal/theme_data.h` and `shared/resources/Themes`), so ordinary
builds generate nothing.

The theme catalog and the persisted
selection are described by `scripts/data/theme-catalog.schema.json` and
`docs/workspace-themes.schema.json`. Theme changes retain live terminal identities
and program OSC color overrides. Ghostty and iTerm theme files can be imported from Settings, the View menu or
the command palette. Imports persist their colors, preserve live terminals and
select the corresponding light/dark choice. Reimporting the same named source
updates its existing record; imported themes can also be removed in Settings.
New Light/Dark themes and card-menu customization open a draft editor for the
six terminal colors, 16 ANSI entries and extended palette. Drafts support native
OKLCH color-plane popovers, hex input, swatch swaps, frozen/automatic palette generation,
Revert and Save & Apply. Cancel leaves the workspace unchanged. Glass uses native macOS materials. Explicit RGB and palette
cell backgrounds stay solid in Glass even when their value matches the theme's
default background; ordinary default cells continue to use material.

Extended colors use the pinned Ghostty's generation. Theme switching retains
program color overrides. View > Customize View > Color Scheme switches Auto,
Light and Dark directly for the active workspace, with the current choice checked.
Program cell backgrounds extend into adjacent terminal
padding, and the pane header follows the visible majority background with
contrasting text. Returning to the default restores the theme's header surface.

`python3 scripts/probe-terminal-colors.py --output <new-file.json>` collects read-only OSC
color queries in an owned interactive test terminal. It temporarily uses raw input
with an eight-second response deadline, restores the TTY and refuses to overwrite an existing
capture.
The dependency bootstrap downloads with curl and validates Zig's pinned package hashes.
The build checks the pinned revision and resize-patch fingerprint before reusing
the native library. Rebuilding it invalidates SwiftPM's products so an old static
archive cannot remain linked into a supposedly updated application.

Bundled shell integration marks redrawable input separately from completed output.
Resize retains reflowed input until the shell actually requests a prompt redraw;
an accepted Return followed immediately by a split does not erase its command
while the command-start marker is still in transit.
zsh keeps native startup lookup and installs its hooks after startup; `/bin/sh`
loads through `ENV`, retaining any original `ENV` script and prompt hooks.
Visible prompts are unchanged. zsh's invisible PS1 marker participates in ZLE
redraws; Bash's PS1/PS2 are not modified. Set `FUGUE_SHELL_INTEGRATION=0` in the
application's launch environment to disable injection. Integration never edits
user startup files.

For isolated interaction checks, `sh scripts/build.sh --qa` packages
`.cache/qa/FugueQA.app` with a separate app identifier and appearance preferences.
It uses the same terminal implementation without replacing or restarting a
running Fugue app. Existing product windows should not be used for test commands.

Apple's `/bin/bash` disables the `ENV` injection mechanism and keeps its native login behavior, so a
prompt that wraps can be redrawn wrongly when the window is resized. To enable the same hooks there
without changing that shell's startup files, run this from the checkout:

```sh
source "dist/Fugue.app/Contents/Resources/Fugue_Fugue.bundle/ShellIntegration/startup.bash"
```

### Windows

The Windows client is in development. With Python 3, the MSVC Rust toolchain and Zig 0.17.0, in
PowerShell:

```powershell
.\scripts\build-server.ps1
python scripts/build-windows-dev.py
```

The second command puts the client, its tray, the `fugue` command and `fugue-server` in
`dist/windows-dev`. It does not start anything, register a service or restart a running server.

### The server on its own

`sh scripts/build-server-cross.sh linux-x86_64` builds `fugue-server` and `fugue` for another platform
into `dist/server/` (see the script for all targets). `scripts/install-linux-service.sh` and
`scripts/install-windows-service.ps1` install the server as a service, so that a remote machine's
terminals can be opened from Fugue.

## Lua configuration draft checks

The candidate executable can evaluate a draft without opening a window or starting
PTYs:

```sh
.cache/qa/FugueQA.app/Contents/MacOS/FugueQA --check-config docs/examples/keymap-module.lua
```

It emits the evaluated `fugue-file-keymap-v1` document. Exit 0 means no declaration
errors, 1 means declaration errors or a failed Lua load, and 64 means invalid usage.
Bad declarations are skipped while valid ones remain in the output; a syntax or
runtime load error produces a diagnostic on stderr. Lua is bundled with the app.

The normal app reads `FUGUE_CONFIG`, or `$XDG_CONFIG_HOME/fugue/init.lua`, or
`~/.config/fugue/init.lua`. Use View → Reload Config after editing; files are not
watched automatically. The Shortcuts Configuration menu copies the path, exports
GUI edits as Lua, and resets GUI edits without removing file rules. The one-shot
checker itself still evaluates only the explicit draft; it does not activate it.

Native defaults, file bindings and per-key GUI additions/removals merge in that
order. Old GUI snapshots migrate to version 2 deltas. Mode stacks support once,
exclusive, blocked keys and Escape. File callbacks can queue supported native
menu actions. Shortcuts shows modes, blocked keys and source locations, and searches
physical keys, function keys and full sequences. Lua actions without an argument
schema appear in the command palette with their description, keywords and current
shortcut. See [keymap-presentation.lua](docs/examples/keymap-presentation.lua).
Shortcut search accepts a mode prefix such as navigation/j, or root/ctrl+b>c.
Anonymous Lua functions are listed under the Source action Send Key to Server;
Fugue forwards these keys through its local Lua configuration and terminal input.
See [keymap-functions.lua](docs/examples/keymap-functions.lua).
Pending sequences and modes have a bottom hint with a Show Keys preview; Terminal
→ Keyboard controls its visibility. Custom action args accept full schemas with a
type field, or shorthand such as `{index="integer", label="string?"}`. Invalid
bindings show argument warnings and still run.
See [action-arguments.lua](docs/examples/action-arguments.lua).

## Dedicated debug verification

`python3 scripts/fugue-debug.py smoke` builds and controls one isolated debug app
through a private Unix socket, verifies real native input/layout/PTY behavior,
exports frame samples and light/dark PNGs, then closes its windows and checks
process/socket cleanup. `python3 scripts/fugue-debug.py ui-smoke` separately clicks
visible pane/Find controls and uses native tab/search shortcuts. For interactive
checks across tool calls, `launch --hold` keeps the explicitly owned app live
until `stop`. The channel
is compiled only in Debug, requires an explicit launch flag and never starts in
ordinary launches or Release builds. `python3 scripts/fugue-debug.py os-drag-smoke`
also verifies OS pane drag/drop and Escape cancellation with the separately built,
checkout-scoped native helper. It requires an unlocked desktop, an idle left mouse
button and existing event/accessibility access, and closes its owned app and PTYs.
The protocol is described by `docs/debug-channel.schema.json`.
Use `ui-smoke --optimized` or `launch --optimized --hold` for a diagnostic build
with Release optimization. Its build cache is isolated from the shipping app,
and the runtime reports which profile was actually launched.

`python3 scripts/fugue-debug.py passive-motion-smoke --optimized` records one
owned test window behind other applications while exercising pane and sidebar
motion. It never activates the app and rejects automatic native input. This
requires macOS 15+, an unlocked desktop and existing screen-recording access.
It checks inactive-window rendering; foreground clicks and real IME input remain
separate checks. For manual use, `launch --passive --optimized --hold` selects
the same mode. Every smoke run closes its owned windows, PTYs and recorder.

### Web Shell against the desktop

The Web Shell page's source is `apps/web/index.html`; fugue-server
serves `shared/resources/WebTerminalAssets/index.html.gz`, regenerated from it with
`sh scripts/build-web-shell.sh` (`--check` compares them; the fugue-web test
`page_gz_matches_its_source` fails when they disagree).

`python3 scripts/web-parity.py` puts the desktop app and its web client side by side: for each
scenario (`--list`) it starts a FugueDebug on its own scratch fugue-server (passive window,
behind other apps), turns on that server's Web Shell, opens the page in a headless browser at
1280x800 and 2x, does the same thing on both sides and captures both in light and dark. Desktop,
web and desktop | web | difference images go to `reports/web-parity/<timestamp>/`, and every
scratch process stops afterwards. `--page apps/web/index.html` makes the Debug
fugue-server read the page from that file on every request (`FUGUE_DEBUG_WEB_SHELL_PAGE`, Debug
builds only), so page edits need no rebuild; `--hosts` saves two scratch remote hosts first;
`up` / `down` keep one pair running for manual work; `perf` measures load to first frame,
keystroke echo, an output burst, sidebar hide/show and a tab switch; `mobile` captures the phone
layout alone (390x844). Some scenarios act in the page as well (`split-animation`,
`zoom-from-web`, `zoom-from-desktop`, `divider-drag`, `tab-switch`, `theme-follow`): they pause the
page's motions at fixed times, save those frames under `motion/` and compare each pane's progress
with the app's Snappy spring, check that the app follows (or the page follows the app) without a
page load, and put the numbers in `report.json` (`checks`, `themeFollows`). Phase 2b scenarios
open the ⌘K switcher (`switcher`, `switcher-create`), the find bar (`find-bar`), context menus
(`menu-tab`, `menu-sidebar`, `menu-pane`: item lists checked against the app's), Activity
(`activity`, `activity-popover`: two tabs report through the scratch server), the hover card and a
tooltip (`hover-card`), and drag tabs, panes and sessions with a real pointer (`drag-tab`,
`drag-pane`, `drag-session`, mid-drag frames under `motion/`), rename a tab (`rename`) and hide the
sidebar (`sidebar-motion`); a native menu, the hover card and a popover are windows of their own,
so those captures show them on the page side only. `perf` also times opening the switcher, find
bar, a tab menu and Activity. Phase 4a scenarios float panes on either side and check the other
follows (`float-from-desktop`, `float-from-web` with motion frames, `float-drag`, `float-minimized`
with the taskbar capsule, `float-dock`), the palette's new rows and pages (`palette-floating`,
`palette-move-pane`, `palette-relay`, `palette-shortcuts`, `palette-sound`, which also fetches and
decodes the sounds), Jump to Prompt after a reload (`jump-prompt`) and Move Pane to New Tab with
Close Other Tabs from the page (`move-pane-close-tabs`). Build the debug app
first (`sh scripts/build.sh --debug`); the run needs `agent-browser` and Screen Recording access.

## Interaction

View → Customize View → Tab Style offers Above, Left Side and Right Side;
Settings exposes the same choice. Sidebars show the current local workspace's
tabs in 32-point rows within a column that defaults to 240 points. Drag its inner
edge to resize it from 167 to 480 points, within the space available to existing
panes. Narrow left sidebars collect toolbar actions in an overflow menu. ⌘/ hides or shows the sidebar
without changing its side, and the group chevron folds its rows. Selection and
terminal input remain attached to the same tabs and panes. Scrolling lets you
browse other rows; selecting a tab reveals it when needed. Toggle Tab Style
returns between Above and the last selected side. Appearance preferences apply
to the current window and become defaults for future windows.

Above tabs share a rounded track with dividers between inactive neighbours;
the selected capsule has a fine bevel. A single tab hides the shared track.

Drag a tab within its strip to reorder it. Pressing selects the tab; Esc cancels
the reorder and keeps that tab selected. Hover near a scrolling strip's edge to
browse farther while dragging. Close remains a separate button.
Drag a tab farther away from its strip to expand the lifted capsule into a terminal
thumbnail, then release to open the same live tab in a new window. The thumbnail
uses a quarter-size canvas snapshot and keeps the original press grip. Side tabs
have a wider drag-away band than Above tabs. Drag back into the strip to resume reordering,
or press Esc to cancel. The tab leaves its session and gets a window and a session
of its own, named after the one it left; closing that window closes its terminals.
A window's only tab stays where it is.

Release a dragged tab on another session to move it there instead. In the sidebar
the session under the pointer is outlined and a line marks the slot; a collapsed
session takes the tab at its end, and opens after the pointer rests on it. The
space under the last session starts a new session. Another Fugue window's sidebar
or tab strip takes the tab the same way, so a pulled-out tab can go back. The tab
menu's Move Tab to and the palette's Move Tab to… list the same destinations.

Right-click a tab to rename, move left/right or close that tab. These actions
target the clicked tab without switching the active terminal; rename restores
focus to the terminal you were using. Moving beyond the strip's ends is a no-op.
Right-click a pane header for Reset Terminal, Split Right/Down, Float/Dock,
Zoom/Restore and Close. The menu targets that pane without selecting it first.
While zoomed, the header shows Restore and Close; header splits are disabled
until restored. Keyboard splits retain their existing behavior.
Drag a docked pane's header onto another docked pane in the same tab: the center
swaps their positions, while an edge places the source on that side. A drop
preview highlights the target region. Shells, terminal views and active input stay
with their panes. Escape/outside drops cancel without changing the layout.
Rearranging panes preserves an active Find query's caret and partial selection.

With multiple panes, open the command palette and choose “Move pane to new tab”.
The focused pane moves into a new tab with its existing terminal session. The
source tab stays selected and input moves to a remaining pane.
“Move pane to tab…” opens a searchable destination list for other available tabs
in the same window. Committing switches to the destination, inserts right of its
previous focus and focuses the moved pane. An empty source tab closes; its shell
continues in the destination. Escape clears a filter, then returns to commands.
Tabs displayed in a separate window are excluded from this destination list;
closing that presentation returns the tab and makes it eligible again.
⌘W closes a pane, ⌥⌘W closes its tab, and ⇧⌘W closes the window. Closing a
separate presentation with ⇧⌘W returns its live tab to the source window.

Pane split, close, zoom/restore, float/dock and balance changes use a short spring
layout transition. Surviving panes retain their terminal views across split-tree
changes. Zoom fades sibling panes while retaining their native views for Restore;
hidden panes leave native focus, pointer and accessibility navigation. Settings → Animation offers Snappy, Natural (the default) and Off, remembered
for future windows. Snappy settles without bouncing; Natural has a gentle spring.
Sidebars slide out and back as the terminal canvas expands and contracts.
Divider and floating-pane dragging update immediately; system
Reduce Motion disables these transitions in either animated mode. Closing a
pane immediately stops input and detaches its PTY. Hangup, descriptor closure and
child reaping and pending startup run in tracked workers, independently of visual removal; normal
application exit waits for those cleanup jobs to finish.
Pane titles, path truncation, action buttons and status indicators draw through
AppKit inside the animated card, preserving the header geometry during zoom.
Settings and View → Customize View → Pane Style offer Comfortable and Compact.
Settings also offers Show pane headers. Hiding them releases their layout space
without restarting shells or replacing native input documents. Keyboard and
terminal-context actions remain available; hidden header buttons and drag regions
reject input. Floating panes retain their headers and a rounded outer boundary;
their internal splits have no gutter in either density.
Floating placement scales with its available canvas and preserves
unrounded proportions through resizing and density changes.
Compact removes inter-pane whitespace and corners while preserving usable drag
targets, pane identities and shell processes.

Debug launch/smoke fixtures use a private clean Bash to avoid user-profile hooks;
`launch --shell-mode login` checks the inherited login shell explicitly.
`model-smoke --optimized` and `launch --background` support hidden model/layout
checks while locked; background mode refuses native input and screenshots.
Improve text contrast defaults on and adjusts drawing to 4.5:1 without changing
VT colors or replies.

| Shortcut | Action |
| --- | --- |
| Cmd+N | New local window |
| Cmd+T | New tab in the focused pane's folder |
| Cmd+D | Split right |
| Cmd+Shift+D | Split down |
| Cmd+Shift+arrows | Split left / right / up / down and focus the new pane |
| Cmd+Return | Split best fit using the focused pane's original layout bounds |
| View > Pane > Balance Splits | Rebalance the current tab without changing pane focus |
| Cmd+Option+arrows | Focus in that direction, wrapping at the layout edge |
| Cmd+Option+Shift+arrows | Move the current pane by swapping terminal slots; unavailable while zoomed |
| Ctrl+Cmd+I | Browse local paths and insert the selected path without executing it |
| Ctrl+Shift+Page Up / Page Down | Move the current tab one position left / right |
| Cmd+Shift+Return | Zoom or restore pane |
| Cmd+Option+Return | Float / dock the focused pane inside its window |
| Cmd+W | Close pane; the last pane closes its tab/window |
| Cmd+Option+W | Close the current tab and all of its panes |
| Cmd+Shift+W | Close the current window and all of its tabs |
| Cmd+1 through Cmd+8 | Select tab 1 through 8 |
| Cmd+9 | Select the last tab |
| Cmd+Shift+[ / ] | Previous / next tab |
| Ctrl+Tab / Ctrl+Shift+Tab | Next / previous tab |
| Cmd+[ / ] | Focus previous / next pane |
| Cmd+Option+] | Focus next pane (legacy alias) |
| Cmd+Shift+P | Command palette |
| Cmd+O | Open folder in a new tab |
| Shift+Cmd+G (Find closed), File > Go to Directory | Search local directories and open a new tab there |
| File > Move Tab to New Window | Present the current live tab in a separate local window |
| Cmd+C / Cmd+V | Copy selection / paste |
| Cmd+Left / Cmd+Right | Send Control-A / Control-E to edit the shell line |
| Option+Left / Option+Right | Send logical Alt-B / Alt-F for shell word movement |
| Cmd+Delete (Backspace) | Send Control-U to delete back toward the shell line beginning |
| Cmd+F | Find in the focused terminal |
| Cmd+. | Show / hide local program activity |
| Cmd+G / Cmd+Shift+G | Older / newer match while Find is active |
| Cmd+Up / Cmd+Down | Oldest / newest terminal output |
| Shift+Page Up / Shift+Page Down | Browse history by one viewport |
| Cmd+= or Cmd++ / Cmd+- / Cmd+0 | Increase / decrease / reset terminal font |
| Cmd+, | Appearance: Menlo size, Auto / Light / Dark, inactive pane fading |

Drag between panes to resize. Divider grip anchors retain overshoot at minimum/maximum pane sizes,
so returning from an edge keeps the divider aligned with the pointer.
The titlebar shows the local workspace name beside its folder menu; long names
truncate without changing the stored name or crowding out the tab strip.
Zoom is unavailable for a sole pane. If another pane closes while zoomed,
Restore remains available. Stale zoom controls cannot select an inactive tab or
hide the current terminal, and an unavailable Zoom shortcut stays local.
The pane header's Close button is disabled for a tab's sole pane. Its action rechecks current ownership and pane count.
Cmd+W and the explicit menu/palette Close action retain their local close behavior.
Pane minima include the header, terminal padding and three text rows at the current
font size. Nested splits redistribute ancestor space when needed; split controls
are unavailable when the window cannot fit another usable pane, without starting
another shell. The window's resize floor protects layouts in every tab. The command
palette scrolls within small windows without changing their size. Its opening
fade/scale keeps the result list at its target width during window resizing.
Autobalance splits is on by default. Adding
or closing a docked pane balances the docked tree, including manually adjusted
splits on another axis. Mutations within a floating group balance only that group.
Contiguous same-axis groups divide space by region count;
a perpendicular subtree is one region in that axis and balances its own splits.
Dragging a divider does not trigger balancing. Disable autobalance in Settings or
the command palette to keep manual ratios across split/close operations. Balance
Splits remains available explicitly in the pane menu and palette when autobalance
is off. These operations retain pane identities and do not restart shells.
Double-click selects a word and supports word
dragging; triple-click selects a logical line even when it wraps. Copied text
does not gain extra newlines from visual wrapping, and selection stays attached
to its content through output scrolling and resizing. Drag above or below the
text viewport to autoscroll through history, even with the pointer stationary.
Selection uses opaque theme colors and small rounded exposed corners. Adjacent
selected cells and connected rows retain continuous edges.
Reentry, release, focus loss, and removal of the view stop autoscrolling.
Losing focus, hiding, or removing a terminal also cancels its mouse gesture, so
late drag/release events cannot restart scrolling or extend the old selection.
Mouse-enabled programs receive one mode-aware release for each reported held
button when the gesture is interrupted; unpaired events are ignored.
Scrollback, ANSI colors, alternate-screen programs, terminal queries,
mode-aware keyboard encoding, and Chinese IME are implemented using native
views and libghostty. Inline images use libghostty's Kitty graphics storage:
programs show still and animated images with the Kitty graphics protocol or with
iTerm2's inline image sequence (OSC 1337 `File=`, including the multipart form
`imgcat` sends). iTerm2 images may be PNG, JPEG, GIF, WebP, HEIC or BMP; animated
GIF and PNG play. The Metal and Core Graphics paths both draw them.
`sh examples/inline-images.sh` checks this without extra tools. Checked with
iTerm2's `imgcat`; Kitty clients such as `kitten icat`, `timg` and
`mpv --vo=kitty` are untested. OSC 7501 reports drive tab/pane status indicators and the
Activity popover. Program state is announced separately from which tab is selected.
Activity groups existing local panes with non-idle reports by tab;
the eye icon shows a status dot while such reports exist. Keyboard selection in
a long activity list scrolls the selected row into view.
Click or Return opens the selected terminal, Up/Down selects a row, and Escape
or Cmd+. dismisses it. Reports update live and disappear with their owning pane;
the list does not create sessions or retain an activity history.
Programs using synchronized output (mode 2026) keep their last complete frame
visible until the next frame is ready, rather than showing clear/draw steps.
A one-second limit releases a forgotten hold, including during native mouse
tracking. Local history/selection/search navigation, resizing and appearance
changes override a hold; input and PTY processing never pause. Held frames expose
their matching accessible text and do not admit links from hidden new content.
`sh examples/showcase.sh sync` runs a finite optional redraw fixture.
The command palette focuses its search field, uses Up/Down to select results,
and runs the selected command with Return. Escape first clears a nonempty query
while keeping focus in the search field. Shift+Cmd+P toggles the panel through
the native window/menu route, including shifted uppercase key events. Escape on
an empty query closes the
palette and returns focus to the active terminal. Its native search field stays mounted while hidden, so focus and query
reset happen in the opening event, including rapid open/type/Escape sequences.
The closed search stays outside keyboard focus navigation and ignores late
editor input; dismissal releases its editor before restoring the terminal.
Filtering always exposes a usable current selection; stale hover indices fall
back to the first result, and Return does nothing when there are no matches.
Rename Tab opens a nested palette level: type a name to preview it, then Return
to commit, or submit an empty draft to restore the generated title. Escape clears
the draft first, then returns to the preceding command query. Direct workspace-menu
entry closes on empty Escape. Switching tabs cancels the pending rename, and a
separated tab is renamed through its owning window. Tab names remain ephemeral.
The View > Pane menu and command palette expose all four split/focus directions.
They also expose four directional pane moves. Moving swaps the selected terminals
without changing divider IDs, ratios, focus identity or local PTYs; autobalance
does not run. It uses directional focus's spatial candidates and wrapping, while
zoomed layouts ignore movement. Tab reordering keeps selection, focus and zoom,
reveals the moved tab even after manual strip browsing, and does not wrap at an
edge. Unavailable movement commands are disabled/hidden in menus/the palette.
Their reserved shortcuts are consumed without reaching a shell. Native menu and
window dispatch distinguish Shift-directional movement from directional focus,
even though AppKit's function-key matching can conflate them.
On laptop keyboards, Fn+Up/Down supplies the Page Up/Down part of tab reordering.
Float removes a pane from the docked tree without restarting its shell. The
remaining docked panes fill the background; the floating region stays inside the
same window. Drag its header to move and its bottom-right corner to resize.
Dock restores the original divider, ratio and surviving sibling relationship
when available. Floating panes can split within their own region and dock
individually; Zoom fills the window and Restore returns to the floating geometry.
Closing the last docked pane promotes a floating group, so no local PTY is orphaned.
Pane movement stays within its own tree.
Insert Path opens a compact native browser beside the terminal caret, not an
Open Folder dialog. Type a path or prefix, use Up/Down to select, Tab to complete
or enter a directory, Return or a row click to insert, and Escape to cancel.
Spaces and shell metacharacters are backslash-escaped; no Return or trailing
space is sent. Empty queries show recent paths before the current folder's
visible entries. Hidden files appear when their prefix starts with a dot.
Cmd+Delete removes the selected recent entry. Only bounded local recent-path
preferences persist, never a terminal session. Switching panes/tabs, moving or
resizing the window, or leaving the application closes the browser; late results
cannot redirect input into another terminal.

Go to Directory uses a centered directory-only browser initialized to the current
folder. Return opens a new local tab without typing into the original shell.
Escape clears its query first, then closes it. Shift+Cmd+G opens it when Find is
not active; repeating the directory command restarts at the current folder.
An active directory browser takes priority over Find retained behind it.

Move Tab to New Window moves the tab, with its split and floating layout and its
live terminals, into a new window with a session of its own; no shell is restarted
and nothing is left behind in the window it came from. Pulling a tab out of the
tab strip or sidebar instead opens a mirror window: the same sessions, tabs and
terminals, live and typed into in both, each window with its own selected tab.
Changes made in either show in the other; closing one ends nothing. The window
used last sets a shared terminal's size. A mirror needs fugue-server; without it
the pulled tab moves into a window of its own.
Native window titles follow the selected custom tab name, or its current program
and directory when the generated title is in use. Window > Minimize, Zoom and
Bring All to Front use standard macOS actions; the native window list uses those
same live titles, including separated presentations.

Directional focus uses the same minimum-clamped pane geometry as rendering,
prefers the nearest perpendicular-overlapping pane, and wraps across an edge.
Equal geometry keeps tree order. Moving to another pane restores a zoomed layout,
including ordinary pane traversal, rather than directing input into a hidden pane.
Best fit prefers right for wider panes and down for taller panes, with a feasible-axis
fallback. It uses the unzoomed tree and checks available space before starting a shell.
Closing another pane or an inactive tab preserves the current focus
and zoom; closing a window releases its views as well as its PTYs.
A closed workspace cannot be revived by a deferred command. Palette commands
queued before a tab/pane switch are discarded rather than targeting the new
selection. Selecting an already removed tab is ignored without blanking the workspace.
Above tabs share the available strip width, from a 242-point maximum down to
66 points, with one point of overlap. They scroll only after reaching that
minimum. New, switched and newly selected surviving tabs reveal automatically
with the three-point strip margin retained.
Window or label-size changes keep an already visible current tab visible, without
resetting manual browsing elsewhere in the strip. Long names are truncated only
in the pill; the model and accessibility label retain the complete name.
Trackpad scrolling and ordinary mouse wheels browse the tab strip without moving
terminal focus. Hover reveals a close button without shifting neighboring tabs.
New tabs, splits and the Open Folder dialog refresh the source pane's actual
local process directory immediately instead of waiting for the metadata poll.
This works without OSC directory reports and follows surviving foreground
pipeline members. Explicit folders override inheritance; failed queries or exited
shells retain the last known folder. Stale split controls from inactive tabs are
ignored without creating an invisible pane or PTY.
Workspace menu commands target the owned key workspace, or its main workspace
when a modeless utility panel is key. They never fall back to window creation
order. Native sheets and application-modal dialogs disable those commands and
keep their input focus; New Window remains an application-level action.
Attached panes focus immediately, and newly mounted panes focus when their native
view joins the window, without a fixed-delay input gap. Native splitter drags use
stable window coordinates and accumulate against the latest layout state.
Each applied drag completes its pending native layout before returning, so fast
pointer events do not leave the divider behind and then jump on a later refresh.
Release applies the final pointer position as well.
Switching away from the application or window, hiding a divider or its ancestor,
and reparenting/removing a divider cancel its drag at the last committed size.
Late drag/release events cannot resume it; the next press starts a fresh anchor.

Each pane has an independent native find bar. Cmd+F focuses it immediately;
Cmd+G/Return (Find Next) and Cmd+Shift+G/Shift+Return (Find Previous) move through
older/newer matches and wrap at the ends. Up/Down keep native query-field editing.
Escape closes the bar, clears its query and returns input to that terminal. Queries
cover the active screen and scrollback without replacing the copy selection.
Matching is literal UTF-8, with ASCII case ignored; there is no regex mode.
Results follow live output and screen switches. Reflow can invalidate the
current result, which is reselected after the bounded scan catches up.
Reopening starts with an empty query. Cmd+G does nothing while Find is closed;
Shift+Cmd+G opens Go to Directory in that context.
The Previous arrow starts disabled until the first navigation in that
find session; Shift+Cmd+G can still wrap immediately. Query edits retain this
navigation state, and closing Done/Escape resets it.
Clicking a find bar's arrows activates that pane and returns input to its query.
Match navigation keeps an already focused query's caret and partial selection;
Cmd+F explicitly selects the whole query for replacement.
Tab selection transfers native keyboard focus before the next key, including
when the destination has Find open. Retired terminal views reject later input.

History navigation is local: it does not send keys to the running program or
clear the copy selection. A native overlay scrollbar appears while browsing
history, or when hovering the right edge at the live prompt. Its knob tracks
the actual retained rows and can jump directly through long output. The View
menu and command palette also expose top/bottom navigation without moving focus
out of a find field. The shortcuts above apply only when the terminal owns input;
ordinary Page Up/Down remain program input, and alternate screens without history
do not expose a scrollbar. `sh examples/showcase.sh history` prints an optional
140-row history fixture in a real PTY; ordinary/demo launches are unchanged.

Programs that enable terminal mouse tracking receive clicks, releases, drag,
motion, and wheel events through libghostty's mode-aware encoder. Hold Shift to
select text or scroll history instead. Without mouse tracking, alternate-screen
programs receive arrow keys from the wheel when mode 1007 is enabled. Accessibility
exposes the current viewport text and selected text; complete VoiceOver support
is not claimed.
Right-click opens a native menu with Copy, Paste, four-direction splits,
Float Pane, Zoom Pane, Close Pane and Reset Terminal in ordinary shells;
Shift-right-click opens it in mouse-enabled programs without stealing their
normal right-clicks. Opening it focuses the clicked pane and keeps its selection.
Copy is disabled without selected text. Paste is disabled without clipboard text
or when the shell has exited/closed; a rejected paste does not clear the selection.
Selections reaching the first or last terminal column extend through that side's
padding. Partial-line selections retain their exact endpoint and copied text.
Reset Terminal clears the screen, history, selection, Find and terminal modes
while keeping the same shell, pane and configured theme. It sends no reset command
to the shell. Select All remains available through Edit and Cmd+A.
Drag local files or plain text into a terminal to paste into that pane. File paths
are individually shell-quoted in source order, with a trailing space and no added
Return; hovering does not change focus or selection. Multiple text items are
separated by newlines. Drops only copy input, never move or read files, and do not
download file promises. Remote or ambiguous file URLs and paths containing control
characters are rejected. Find fields are excluded from terminal drops. Accepted
paste/drop input cancels uncommitted IME preedit; rejected input retains it.
The menu retains standard Command-key shortcuts and excludes system context-menu
plug-ins and writing tools that could insert unrelated content into a terminal.
Physical number, punctuation, keypad and F13-F20 keys are mapped. Ordinary shells
retain Ctrl+[ / Ctrl+I / Ctrl+M as Escape / Tab / Return; negotiated keyboard
protocols preserve their distinct encodings. The native adapter supplies the
layout's unshifted character separately and reports repeat/release events when
the running program requests them.
Command-Left/Right and Command-Delete are terminal-local mappings to logical
Control-A/E/U keys. Exact Option-Left/Right similarly map to logical Alt-B/F,
rather than modified-arrow sequences. They share the mode-aware encoder, and
negotiated releases retain the mapped key even if its modifier is released first.
Explicit Alt bindings do not change Option-produced Unicode input, and programs
still control their Alt escape-prefix mode. Other modifier combinations stay unchanged.
Native find/palette/dialog field editors keep their normal macOS editing behavior.
Edit includes Undo (Cmd+Z), Redo (Shift+Cmd+Z), Cut (Cmd+X) and Delete. Native
undo/redo in Find, command search and directory/path queries updates their live
results as well as the text. AppKit owns the editing history. Closed directory/path
panels ignore late editing and navigation callbacks instead of restarting scans.
Uncommitted IME composition stays on the existing input-method path. Idle
terminals in a window reuse one native input document. A pane with pending
composition or an in-flight text callback keeps its existing document across
focus changes, including a private fallback, until input is idle. The running
shell or program defines what Control-A/E/U and Alt-B/F do; Fugue does not edit the command text
itself or add a Return.
Programs that enable focus reporting (DEC mode 1004) receive CSI I/O when the
terminal gains or loses effective keyboard focus. Application/window switching
and opening the palette count; duplicate notifications do not inject extra
reports. An inactive terminal shows a non-blinking outlined cursor and discards
pending physical key-release tracking.
Cursor shape, blink/steady policy, visibility and OSC 12 color follow terminal
state. Wide-character cursors cover the whole glyph even when the logical cursor
is on its second cell. Inactive panes retain a non-blinking hollow cursor, while
IME preedit draws only its composition caret. OSC 112 restores the theme's default
cursor color. Typing, accepted paste, returning focus, and ending IME preedit start
a fresh visible cursor interval, so an old timer tick cannot immediately hide it.
Idle blinking then resumes normally. Steady/hidden cursors do not request periodic
blink redraws.

Command-hover a web, email or local file URL to inspect its destination;
Command-click opens it with the system's associated application.
Explicit OSC 8 labels use their actual target,
not the visible label, and ordinary addresses remain usable across soft wrapping,
scrollback and resizing. Right-click offers Copy Link, and local file targets also
offer Show in Finder. Bare email addresses are detected as mailto links.
Other registered application protocols show a bottom-right notice with Open,
Always Open and dismiss (Shift-Cmd-period). The terminal keeps input focus.
Always Open remembers the scheme and receiving application; Settings can reset
these approvals. Unregistered protocols do not launch anything, and changing
output, tab ownership or the receiving app invalidates a pending request.
Opening requires a matching release, so dragging selects text instead; Shift
keeps selection behavior. Mouse-enabled programs retain normal clicks, while
Command-clicking a valid link is an explicit host override. Script/data schemes,
excluded remote-terminal schemes, remote file authorities, credentials, hidden
controls and ambiguous addresses are not opened. These rules
do not erase VT link metadata. `sh examples/showcase.sh links` prints an optional
local link fixture without opening anything or changing ordinary launches.

## Program icons

Tabs, pane headers and drag captions share the bundled program catalog in
`scripts/data/reference-program-glyphs.json`. Shells use the terminal glyph; program
names use exact aliases with an unknown fallback. Titles do not select icons.
Ordinary builds and runtime use only the bundled resources, whose origin is recorded in
`shared/resources/ProgramGlyphs/NOTICE.md`. By default, multi-pane tabs show
the current pane and up to two recently focused panes as real program tiles;
Settings can hide them or raise the limit to five.
The same stack is used by Above/Sidebar tabs and drag previews, with Compact and
Comfortable spacing and animated focus changes that respect Off/Reduce Motion.

## Terminal typography

Settings opens as an independent window. Choose an installed font family and
face, adjust character spacing in physical backing pixels or percent, and adjust
line height in percent. Font smoothing is passed to Core Graphics. The preview,
renderer, cell geometry, PTY pixel-size replies and pane/window minimums share the
same configuration. Family, spacing, height and smoothing changes reach existing
windows sharing preferences; the existing per-window text-size controls remain.

`terminalTypography` stores versioned JSON validated by the typed loader, with
the contract in `docs/terminal-typography.schema.json`. Unknown versions, missing
fonts and nonfinite values recover safely. Candidate input limits are −5…20 px,
−50…200% character spacing and −50…200% line height. The old saved `fontSize` key and 10…28 pt controls
are preserved. Ordered custom fallback fonts take part in Core Text rendering. Variable-font axes and full RTL shaping remain incomplete. Programming ligatures
use Core Text glyph clusters mapped back to terminal cells; the Ligatures
switch also disables contextual alternates.

Fallback faces are stored as optional `fallbackPostScriptNames` in typography v1.
Older v1 payloads without the list retain an empty custom cascade. The primary
font wins for glyphs it covers, followed by configured faces in order, then
existing symbol/system fallback. Family metrics continue to define the grid.
The configured cascade also reaches marked-text drawing. Up to 16 canonical
installed faces are accepted; duplicates, the primary face and unavailable names
are removed on preference recovery and rejected by strict debug requests.

Ligatures default to on for earlier typography v1 payloads. Shaping runs stop at row/style/color/background/selection/search/cursor
boundaries; PUA symbols stay isolated for their own font selection. Combining and
wide-cell offsets map through UTF-16 clusters. RTL runs retain the previous cell
renderer until their visual/logical mapping is verified. Shaping caches are bounded,
and paint-only feature changes do not resize the PTY or break synchronized output.

## Local command channel

The packaged command is Contents/Resources/bin/fugue inside the app. New terminals
inherit FUGUE_CLI (its absolute path), FUGUE_SOCKET and FUGUE_PANE. The app prepends
its command directory to the inherited PATH. This channel belongs to the app and
closes with it; the terminals themselves stay in `fugue-server`.

Who can use it, and what they can do:
- The channel is a Unix socket in a directory only your user can open
  (`/tmp/fugue-<uid>`, or the state directory of a Fugue Dev build), and the app
  checks that each connecting process runs as your user. Other users on the Mac
  cannot connect.
- Every program you run can connect. That includes every program in every
  terminal, and the coding agents working in them.
- A connected program can read any terminal's screen and scrollback, type into
  any terminal, and open terminals that run programs. Requests are not limited to
  the pane they come from: an agent in one pane can read and drive every other
  pane. An agent that has been steered by text it read (prompt injection) can use
  the channel to act outside its own approval rules.
- The channel is always on while the app runs; there is no setting to turn it
  off. The `fugue` command, agent hooks and tab naming by agents rely on it.

A socket file left behind by an instance that crashed is replaced at the next
start. A socket that a running instance still listens on is never taken over.

Use `fugue --help`, `fugue version --json`, `fugue whoami --json` or `fugue skill show`.
The local command channel supports:
- `version`, `ls`, `whoami`, `session inspect`, `session rename`
- `window ls`, `window new` (with `--focus=false`, `--label`, `-c`, `--`), `window rename`, `window close`
- `block ls`, `block inspect` (reporting primary/alternate screen and mouse tracking), `block close`
- `new`, `run -- ...`, `split` (with `--ratio 1..99` and `--focus=false`), `move`, `swap`, `resize`
- `capture`, `send`, `send-key`, `focus` (pane ID, `window:ID`, or tab index `1..N` / `-1`), `zoom` (toggle or `--on`/`--off`), `kill`
- `actions` and `do ACTION [KEY=VALUE...] [--args JSON]` for built-in and `init.lua` actions validated with `CSchema`

Use `--` before a workspace/tab label or literal text that starts with `-`. New
workspaces get an adjective-noun default name from a 36×48 vocabulary, avoiding
live collisions; empty workspace labels generate a fresh unused default slug.
Workspaces can also be renamed from `File → Rename Workspace…`, the top-bar
workspace popover, sidebar workspace header context menu, or the command palette.

`Settings → Interface → Panes → Customize pane behavior` provides a navigable
`Pane Behavior` subpage (`Back`/`Forward` and Settings search) for `Autobalance splits`,
`Focus follows mouse`, `Highlight active pane` (accent or custom color, opacity,
`Move` / `Fade` / `Off` transition), and inactive-pane dimming. `Settings → Terminal → Selection`
includes a live selection preview card and `Play animation on copy` (diagonal shine
sweep across selected cells on copy). `Settings → Developer → Experimental` exposes
real Metal `Cursor shaders` (`Warp`, `Sweep`, `Comet`, `Blaze`, `Blaze Tapered`,
`Blaze No Trail`, `Rainbow`, `Gradient`, `Frozen`) rendered on a hit-test-transparent
AppKit `CAMetalLayer` overlay that idles cleanly when animations finish. The menu
bar includes `About Fugue`, `File → Rename Workspace…` / `Rename Tab…`,
`View → Customize View → Interface Style` / `Change Theme…`, and
`Window → Copy Version Info` / `Copy Debug Info`.

Socket discovery rejects an ambiguous set of running apps instead of choosing one
silently. Explicit target IDs override the inherited pane. Commands run before
NSApplication initialization, so a CLI invocation does not open another app.
Agent integration installs the current-version skill and supported SessionStart
hooks through `skill setup/status/remove` or the Integrations page, including an
off-by-default "Let agents name sessions" option (`--session-naming[=true|false]`)
backed by the installed skill/hook flags rather than a separate UI-only Boolean.
Existing agent settings/hooks survive removal; foreign skills require explicit
`--force` to replace. Project Codex hooks are skipped.

Developer Mode defaults off and synchronizes across windows. Its local API URL can
be passed directly to `fugue --socket`; absolute socket paths also remain supported.
The mode exposes real packaged tool readiness, copyable installation details, and
optional Metal cursor shaders. Settings can refresh integration state and update
outdated/missing owned entries. Use `fugue skill --help` for setup/status/remove
options.

## License

Fugue is licensed under the [Apache License 2.0](LICENSE). Bundled third-party code, fonts and artwork
keep their own terms, which the license does not change: see the `NOTICE.md` and license files next to
them, for example in `shared/lua`, `shared/resources/SymbolFonts`, `shared/resources/ProgramGlyphs`,
`shared/resources/ActivitySounds` and `shared/resources/SettingsArt`.
