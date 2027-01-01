# Fugue Client-Server Architecture (`fugue-server`)

## 1. Design Goals

Fugue separates persistent backend runtime responsibilities from UI presentation:

- **`fugue-server` (Rust daemon)**: owns PTYs, child processes, authoritative `Session -> Window (Tab) -> Block (Pane)` state, headless `libghostty-vt` parsers (for lossless `GHOSTSNP` snapshots, plain/VT capture, and authoritative DSR/DA replies), control RPCs, event bus, Feishu bot/bridge integration, Coding Agent transcript extractors, and Web Terminal + Relay serving.
- **Terminal Frontend (macOS Swift/AppKit app, and future iOS/Android/Web clients)**: pure presentation, input encoding, native rendering (`libghostty-vt` + CoreText), themes, shortcuts, and settings UI talking to `fugue-server`. Closing the frontend detaches from the server without terminating running shells, agents, or Feishu sessions.

## 2. Unified Wire Protocol v1 (UDS + WebSocket)

Both local Unix Domain Socket (`$STATE_DIR/server.sock` or `/tmp/fugue-$UID/server.sock`) and remote/mobile WebSocket (`/v1/ws`) carry the **exact same 12-byte framed envelope**:

```text
byte  0       1       2         4            8             12            12 + N
      +-------+-------+---------+------------+-------------+-------------+
      | ver=1 | kind  | flags   | stream_id  | payload_len | payload ... |
      |  u8   |  u8   | u16 LE  |   u32 LE   |   u32 LE    |  N bytes    |
      +-------+-------+---------+------------+-------------+-------------+
```

### Frame Kinds

| Kind | Value | Direction | Payload |
| :--- | :--- | :--- | :--- |
| `RpcRequest` | `0x01` | C -> S | UTF-8 JSON `{ id, method, params }` |
| `PtyInput` | `0x02` | C -> S | Raw binary bytes written to the block bound to `stream_id` |
| `PtyResize` | `0x03` | C -> S | UTF-8 JSON `{ block_id, cols, rows, cell_width, cell_height }` |
| `SubscribeBlock` | `0x04` | C -> S | UTF-8 JSON `{ block_id, stream_id, format: "ghostsnp" \| "vt" }` |
| `UnsubscribeBlock` | `0x05` | C -> S | UTF-8 JSON `{ block_id, stream_id }` |
| `Ping` | `0x06` | C -> S | Opaque timestamp bytes |
| `TunnelUp` | `0x07` | C -> S | HTTP/2 bytes of a `net.tunnel` link (§4b) |
| `RpcResponse` | `0x81` | S -> C | UTF-8 JSON `{ id, ok, result?, error? }` |
| `Event` | `0x82` | S -> C | UTF-8 JSON `{ seq, event, payload }` |
| `SnapshotBegin` | `0x83` | S -> C | UTF-8 JSON `{ block_id, stream_id, seq, format, cols, rows, total_bytes }` |
| `SnapshotChunk` | `0x84` | S -> C | Raw binary snapshot slice for `stream_id` |
| `SnapshotReady` | `0x85` | S -> C | UTF-8 JSON `{ block_id, stream_id, seq }` |
| `PtyOutput` | `0x86` | S -> C | Binary: `[seq: u64 LE][raw PTY bytes...]` |
| `BlockMeta` | `0x87` | S -> C | UTF-8 JSON block metadata update (title, cwd, program, exited, statuses) |
| `Pong` | `0x88` | S -> C | Echoed ping payload |
| `TunnelDown` | `0x89` | S -> C | HTTP/2 bytes of a `net.tunnel` link (§4b) |

### Sequence Boundary & Lossless Handoff

1. Every block maintains a monotonically increasing `output_seq: u64` incremented by the byte length of every PTY read chunk.
2. When a client sends `SubscribeBlock`, the server acquires the block's VT lock briefly, captures `snapshot_seq = block.output_seq`, encodes a complete `GHOSTSNP` (or `VT` for thin/web clients) snapshot, registers the subscriber at `snapshot_seq`, and releases the lock.
3. The server sends `SnapshotBegin`, one or more `SnapshotChunk` frames, and `SnapshotReady(seq = snapshot_seq)`.
4. Any live `PtyOutput` frames with `seq > snapshot_seq` are queued behind `SnapshotReady` (or buffered client-side until `SnapshotReady`), guaranteeing zero lost bytes and zero duplicate execution.
5. Each client maintains a bounded send queue (default 8 MiB); a slow client is disconnected cleanly rather than stalling PTY reads or other clients.

## 3. Cargo Workspace Layout

```text
server/
  Cargo.toml
  crates/
    fugue-protocol/   # Wire frame codec, RPC requests/responses, state snapshots, Feishu config/status DTOs
    fugue-vt/         # Safe Rust wrapper around libghostty-vt (C shim + GHOSTSNP + Formatter + Callbacks)
    fugue-pty/        # Cross-platform PTY & process/agent metadata boundary (macOS impl first; Linux/Win ready)
    fugue-conversations/ # Coding agents' conversations: read from their logs and screens, prompts typed, queues, side questions
    fugue-web/        # The Web Shell pages (terminals and coding agents in a browser) + the relay tunnel to them
    fugue-schedules/  # Scheduled tasks: triggers, work calendars, the engine that runs them
    fugue-feishu/     # Server-hosted Feishu Bot (Long-Conn WS + IM REST + Cards), `/schedule` and its cards
    fugue-server/     # Main daemon binary (UDS + HTTP/WS + Authoritative State + Legacy Control Compat + Feishu Host)
```

## 4. Compatibility & Migration Plan

- **Shared `libghostty-vt.dylib`**: Both `Fugue.app/Contents/MacOS/Fugue` and `Fugue.app/Contents/Helpers/fugue-server` dynamically link `@rpath/libghostty-vt.dylib` stored once in `Fugue.app/Contents/Frameworks/`, avoiding duplicate static copies.
- **Control CLI**: `fugue` CLI connects directly to `fugue-server` (auto-starting it only when appropriate or targeting the running server) and continues supporting `ls`, `new`, `run`, `split`, `capture`, `send`, `send-key`, `wait`, `events`, `api call`, etc., even when no GUI window is open.
- **Feishu & Web Terminal**: Hosted inside `fugue-server` so closing the macOS frontend never drops Feishu long-connection, active Coding Agent cards, or mobile Web Terminal sessions.
- **One relay tunnel per machine**: `fugue-server` opens the only tunnel to `relay/fugue_relay.py` (configured once, in `server-config.json`; on the Mac in Settings › Remote Hosts). Everything reachable from outside goes through it: `/v1/ws`, `/mobile`, Feishu's one-time web terminal links and the permanent Web Shell. The Mac app runs no web terminal, no tunnel and no Feishu connection of its own.

## 4a. Web Terminal and the Permanent Web Shell

`server/crates/fugue-web/src/web_terminal.rs` serves the page (`shared/resources/WebTerminalAssets`, embedded in the binary; nothing from a CDN) for both kinds of link, at `/` and under `/t/<tunnel>` behind the relay:

| Route | What |
| --- | --- |
| `GET /w?token=<permanent>[&pane=<id>]` | The permanent Web Shell link: issues (or keeps) a session in the `fugue_wt_ws` cookie, scoped to the mount prefix, and redirects to `/s/<id>`. With nothing open it starts a terminal. |
| `GET /mobile?token=<server token>` | The pairing link, in the QR codes of the menus and Settings: opens the same pages as `/w`, whether or not Web Shell is on. Pasted as a remote host's address, it adds this server. |
| `GET /s/<id>` | The page (`?ticket=` for Feishu's one-time links, or a session by `?token=`/`?viewToken=` or cookie), or its WebSocket when it asks to upgrade. `<id>` is the block's UUID in lower case (`block:<UUID>` also works). |
| `GET/POST /s/<id>/nav` | The owner's pane picker (`X-Fugue-Token`): sessions, tabs, panes and layout; open, new tab, new session, split, close. |
| `GET /manifest.json`, `GET /_assets/<name>` | PWA manifest (`start_url` `<prefix>/w`) and the bundled xterm.js assets. |

- **Settings**: `web-shell.json` in the persistent directory (on/off, the permanent token, the Mac app's theme catalog for the page). RPCs: `webshell.status`, `webshell.set_enabled`, `webshell.rotate`, `webshell.adopt_token` (the Mac app hands over its pre-server token, once), `webshell.set_appearance`; `fugue web url|status|rotate|on|off` on the control socket.
- **Sessions** are `<nonce>.<issuedAt>.<hmac>` (HMAC-SHA256 keyed by the token of the link that opened them: Web Shell's, or the server's for the pairing link), so they survive server restarts; they live 30 days and a `/w` visit renews one older than a day. Replacing that token, or turning Web Shell off for its own, rejects them everywhere and closes open pages with 1008.
- **Terminal size**: the server owns the PTY size. A writable page sizes it only while it holds the grid: on connect when no other client streams the block (the Mac app is closed or does not show it), when its user types, or when they pick Auto-fit. A resize from another client (the Mac app's user) takes the grid back; the page then draws that size scaled ("Follow").

## 4b. A Remote Host's Local Web Pages

`http://127.0.0.1:5173` in a remote host's conversation or terminal is that host's page. Loopback and
local network addresses open through the host; public ones open directly. `site::is_private_host`
(`fugue-web`) says which is which, by name: a public name stays direct whatever it resolves to.

- **Apps on this machine** ask their own server, `net.open_url {host_id, url}` (`net.open_url.v1`, local
  socket only). For a private address it opens a listener on this machine's loopback, at the page's own
  port when that is free, and answers `{url, proxied}` (`via_host.rs`, `web_terminal_site_loopback.rs`). A
  listener closes after two hours without use.
- **The Web Shell** goes through its preview origin (`web_terminal_preview.rs`), as this machine's pages do.
- **Between the servers** (`tunnel.rs`), `net.tunnel` (`net.tunnel.v1`) turns a connection of its own into
  HTTP/2, one `CONNECT host:port` per TCP connection, whatever the transport to the host is (HTTP,
  relay, SSH, mesh). The far end resolves the name, connects to private addresses only and never to
  its own HTTP port. Both servers need the feature; an older one gives a page that says so.
- Redirects to another private address of the same host are followed the same way. A page that names
  another of its host's ports in its own scripts reaches it only once that port was opened too.

## 5. Where the Server Keeps Its Files

Two directories (`server/crates/fugue-server/src/state_dirs.rs`):

| | macOS | Linux | Windows |
| --- | --- | --- | --- |
| Runtime: `server.sock`, `control.sock`, `server.pid`, `server.lock`, `server.http`, `server-info.json`, `server.log`, `feishu-media/`, the GUI apps' `<pid>.sock`/`<pid>.json` | `/tmp/fugue-<uid>` | `$XDG_RUNTIME_DIR/fugue`, else `/tmp/fugue-<uid>` | `%LOCALAPPDATA%\Fugue` (sockets are named pipes) |
| Persistent: `server-config.json` (token, LAN, relay), `server.token`, `relay-tunnel.json` (relay address identity), `feishu-config.json`, `feishu-bindings.json`, `web-shell.json` (permanent Web Shell link), the Feishu scheduler's `feishu-schedules.json`, `feishu-schedule-runs.json`, `feishu-schedule-active-runs.json`, `feishu-schedule-settled-tabs.json`, `feishu-work-calendar-state.json`, `feishu-work-calendars.json` (custom), `feishu-work-calendars.auto.json`, `feishu-schedule-workspace.json` | `~/Library/Application Support/Fugue/server` | `$XDG_STATE_HOME/fugue`, else `~/.local/state/fugue` | `%LOCALAPPDATA%\Fugue\server` |

- Sockets stay in the short runtime directory because of the Unix socket path limit (`sun_path`, 104 bytes on macOS).
- Persistent files are written with mode 0600 (atomically) in a 0700 directory.
- `--state-dir DIR` puts both in `DIR`, as before: Fugue Dev's pinned folder, tests, the Linux service and remote hosts (`--state-dir ~/.local/state/fugue`). Naming the default runtime directory there (as Fugue and Fugue Agents did before this layout, and Windows' tray UI still does) means the default layout.
- Only one server may use a persistent directory: a server with split directories also locks `server.lock` in the persistent one.
- Migration: older versions kept everything in what is now the runtime directory, which on macOS is cleared at reboot. On start, each persistent file the persistent directory lacks is moved there from the runtime directory, once; a file already in the persistent directory wins. The log names what moved ("moved the server's settings to its persistent directory").
- `server.info` reports `state_dir` (persistent) and `runtime_dir`; Fugue's Diagnostics shows the former as "Settings Folder".
- QA and Debug builds use the release's runtime directory and therefore connect to the same server and its settings. Fugue Dev pins its own folder (`~/Library/Application Support/Fugue Dev`) and shares nothing.

## 6. Agent Launch and Agent Integrations (`agent_launch.v1`)

The server decides how coding agents start on its own machine (`server/crates/fugue-server/src/agent_launch/`), so the Terminal, Fugue Agents and the Feishu launcher share one set of rules, and a Linux or Windows server serves its own agents.

- `agent.catalog {agents?, models? = true, refresh?, block_id?}`: per agent (`claude`, `codex`, `traex`, `agy`, `cursor`) whether its CLI is installed (`installed`, `executable`), its `permission_modes` (`default`, `bypass`, and for Claude Code `auto`, `acceptEdits`, `plan`, `manual`, each with the flags it adds), `supports_resume`/`supports_prompt`/`supports_fast_mode`, and its `models` (`id`, `label`, `efforts`, `default_effort`, `is_default`, `supports_fast_mode`, …) read from the CLI (`models_live`) or the built-in list, with `capabilities.default`/`.custom`. Codex's are the models of the provider its config names (`model_provider`, also in the entry), or with `block_id` of the one that tab's Codex conversation was started on; a provider other than OpenAI that does not answer has an empty list. CLIs are found on `PATH` plus the folders agent installers use (`~/.local/bin`, nvm, Homebrew; on Windows `%APPDATA%\npm` and `PATHEXT` extensions).
- `agent.launch {agent, target, cwd?, label?, session_label?, model?, effort?, fast_mode?, permission_mode?, resume_id?, resume_args?, prompt?, prompt_delivery?, skip_update_check?, agy_settings?, agent_command?, focus?, dry_run?, trust_folder?}`: `target` is `"new_session"`, `{"kind": "new_window", "session_id"}` or `{"kind": "split", "block_id", "direction"?, "ratio"?}`. The block starts the user's shell and the agent's command is typed at its first prompt (OSC 133;A, else after 5 s with the shell in the foreground), quoted for that shell (POSIX, PowerShell or cmd.exe). A prompt goes in a private file under `<state dir>/launch-prompts` unless `prompt_delivery` is `inline`. Returns `session_id`, `window_id`, `block_id`, `command_line`, `ignored` (options dropped as invalid); `dry_run` returns only the line. With `trust_folder: true` (every launch from Fugue Agents) the server answers the agent's "trust this folder?" screen itself, and leaves it to the user when it does not take the answer (`agent_launch.trust_folder.v1`). `agent_command` is a command of the user's own for the agent (`claude-work --profile team`), typed unquoted in place of the agent's name so that aliases, functions and `~` work, with the same options after it; one command with its own arguments, else the launch is refused. It never attaches to the hosted app-server, and until it is over it names the agent of a program that does not say what it is (`Signal::LaunchedAs`). Only scheduled tasks pass it. A Codex `model` that only a list read from another provider has is replaced with one the present provider has, and the answer says so (`model_replaced {asked, used}`). A Codex conversation (`resume_id`) that Codex's own background process still has open, as after a crash of the terminal, is reopened without any `-c` override and off the hosted app-server: only then does Codex attach to that process instead of finding the conversation locked. `effort`, `speed` and `fast_mode` are then in `ignored`.
- `agent.status {block_id}` (`agent_status.v1`): what the agent in a terminal runs now: the model, its name for people (`model_label`), level and context of agy, Claude Code, Codex and TRAE, from the agent's status line report or its log (`fugue_conversations::agent_status`), and the `service_tier` of a Codex, from its footer and its thread's log (`fugue_conversations::codex_speed`; "priority" is Fast). `deckScreen` gives the Web Shell page the same.
- `attachment.save {name, data}` (`attachments.v1`, `fugue_conversations::attachments`): keeps a file for an agent on the server's machine and answers `{path, size}`; `{path, offset, data}` adds the next piece of one being sent, 12 MiB in all. The apps send a picture or file this way when the conversation or terminal is on a remote host, and the prompt (or the paste) names the path there; the Web Shell's `deckUpload` does the same for its browser. Kept a week in the temporary folder, readable by the user alone.
- `agent.commands.list|add|update|remove` (`agent_commands.v1`, `agent_launch/own_commands`): the commands users registered for their agents, one list per server in `<state dir>/agent-commands.json`. An entry is `{id, command, name, display_name, agent, agent_name, config_dir, config_dir_read, config_dir_checked}`; nothing is found, checked or confirmed by itself. Changes are announced as `settings.changed {area: "agent_commands"}`. An error is `<code>: <text>` (`fugue_conversations::own_command::OwnCommandError`), with `error_data {code, word?, registered?, found?}` beside it in the response for a client that words it itself.
- `agent.commands.check {id}` or `{command, agent?, config_dir?}` runs the command when the user asks: `{code, message, details, agent, agent_name, version, config_dir, models}`, `code` null when it can be used. `agent.commands.models {id, refresh?}` is an `agent.catalog` entry for it with `models_state` `ok` or `failed` (`models_error`, `message`); no other list stands in for one it did not give.
- `agent.launch {command_id}` starts a registered command. It is checked just before (`own_command_probe::verify`): the login shell runs it with arguments that have the agent wait for requests on a silent input, the folder is read off the agent's process (the variables it was started with, Antigravity's `--gemini_dir`; Cursor's is not known and not compared), and it is ended. When the command is gone or the agent or folder is not the registered one, the request fails, no terminal is made, and the prompt goes nowhere. Without a `config_dir` only the command's presence is checked. `target: {"kind": "block", "block_id"}` starts it in a terminal that is there, e.g. to reopen `resume_id`; with `wait: false` the answer comes first, and a failure is shown in the terminal and in the block.
- A block's `agent_command {id, name, state, agent?, code?, details?, message?, resume_id?, permission_mode?}` (`state`: `starting`, `running`, `failed`; `agent`: the kind it starts, while and after it is launched) is the registered command its agent runs on: remembered from the launch, or for an agent started by hand the only command registered with its kind and folder, other than the usual folder (`state/own_command_run`). `own_account: true`: `agent.quota` is not this agent's. Block respawns, the apps' restore and a group's message start the agent with that command again, and with nothing else.
- `agent.integrations.status|install|uninstall {root?, project?, cli?, agents?, dry_run?, force?, session_naming?, component?}`: the Fugue skill, the SessionStart hooks and the wrapper around the status line of Claude Code and Antigravity (`agent_launch/status_line`, not on Windows; the report's `status_line` items), only the first two (`component: "session"`) or only the Stop hooks (`"turn_hooks"`). In a Fugue terminal the wrapper gives the status JSON to `fugue __internal statusline`, which is where `agent.quota` has their quota from, and then runs the user's own command in the same shell; uninstalling gives that command back. A skill the user linked to the one of another agent is that one: written once, and kept while another agent uses it. One linked elsewhere is the user's (`linked`). Each file is written whole or not at all, and a step that could not be (`unreadable`, `failed`) says why in `problem` and stops no other. With `cli` (the Fugue app's `fugue`) the files are the ones the Terminal writes; without it the hooks run `fugue-server ctl __internal session-start|agent-hook`, which also works on Windows.
- `agent.quota {agents?}` (`agent_quota.v1`, `agent_quota`): the usual login's quota of Codex, Claude Code and Antigravity, read from what they leave on this machine, never asked for online. One without a quota has no windows and says why in `unavailable`: `not_connected` (its status line is not read: the integration is off, or older and to be updated), `no_plan` (this login has none, an API key; it takes the place of the numbers an earlier login left) or `no_reading` (nothing told yet). `agent.quota_changed` announces changes.

### Which pane runs an agent

Antigravity’s six-way tool permission prompt uses the existing `session_dialog`
screen fact with detail `choice`. The tool name identifies this dialog. A live cursor
and all six options are required. Both Agents clients recheck the tool and selected
scope before confirming the user's choice. No permission is granted automatically.

Agents stops a hosted Codex or TRAE turn with `app_server.interrupt` on the
original block. A rejected or timed-out request is not retried as a key. For
a standalone Codex or TRAE terminal, Stop writes Esc to that block because
Ctrl+C can clear a draft without interrupting. Other CLIs retain Ctrl+C.
A successful request acknowledges delivery. Completion comes from the agent.

After a manual interrupt the Mac client submits the next plain-text prompt
through the original Codex or TRAE terminal. A queued prompt from before the
interrupt is eligible for one Return only when the live input box and queue
match. If the input box is redrawing, the client can check again for up to
eight seconds. A different draft or a dialog prevents submission.

For a pending Codex or TRAE asynchronous question, Agents submits the
`send_user_message_question_reply` message to the asking terminal using a bracketed
paste and one Return (`block.submit_prompt` with `bracketed: true`). The terminal
client chooses how to deliver it to the current turn. Ordinary prompts can still use
`app_server.prompt`. A successful write alone does not confirm that a question was answered.

A block's `agent` (and with it the conversation list of Fugue Agents, the Web Shell page's Agents mode and the Feishu topic a new agent gets) names a coding agent only once its program has opened its terminal UI: the block's foreground process group reads the terminal raw (`ICANON` and `ECHO` both off; `fugue_pty::foreground_reads_raw_input`, kept per block as `entered_tui`). An agent's program that only prints and exits is no agent: `codex update`, `claude --version`, `claude mcp list`, and headless runs such as `claude -p` or `codex exec`. The mode is asked for on output and on each process poll while it is awaited, never for a shell (its line editor reads raw input too), and it is asked again when another program comes to the front. Where it cannot be read (Windows, a block without a pty) the program's name decides, as before. A stand-in agent in a test therefore has to read its input raw (`stty -icanon -echo` before `exec`, or `RAW_INPUT_PY` in the check scripts). The `/nav` tree says `names_agents: true` (per remote host too, when its server has `agent_meta.v1`), and the page then goes by `agent` alone.

## 7. Feishu Scheduled Tasks (`feishu_schedules.v1`)

The scheduler runs in the server (`server/crates/fugue-schedules`; its Feishu side, `service`, `commands` and `card_text`, is `server/crates/fugue-feishu/src/schedule/`), so scheduled tasks fire with the Terminal app closed and on Linux and Windows servers. The Mac app runs no scheduler of its own: it hands the tasks an earlier version kept to the server once, and reads the server's for the title previews and the count of active tasks it shows on quitting:

- `types`, `model`, `store`: the tasks, runs, runs in flight and finished tabs, in the files the app used (same JSON), in the persistent directory. Pane ids are server block ids.
- `cron`, `timezone`, `calendar`, `calendar_update`, `title`: triggers (cron with IANA zones via chrono-tz, once, interval), the China statutory work calendar with custom and auto-updated (holiday-cn) calendars, topic title templates.
- `engine`: due runs, catch-up grace, missed/overlap/calendar/precondition skips, run settling, blocked reminders, failure, missed and calendar alerts, idle tab cleanup. `host` is what it needs from the server; `service` implements it: a run starts its agent with `agent.launch` (the task's time zone as `TZ`, in a new tab of the first session or of the dedicated "Scheduled Tasks" session), posts the topic root card to the task's target and the streaming card inside it, and binds the topic so the card pump streams it and replies reach the agent. Silent runs post nothing; the block is still the server's.
- `agent_command` (in `fugue-conversations`: the settings' own command per agent is checked with it too): a task's own command for its agent (`agentCommand`; `--agent-command`), checked when it is set and passed to `agent.launch`. A change of the task's agent clears it.
- `precondition`: the task's bash script before a run (Unix `/bin/bash`; Windows `bash.exe` on PATH, else the run fails with a reason).
- `commands`: `/schedule` in Feishu, answered by the server whether or not the app runs.
- RPCs: `feishu.schedule.state` (tasks and runs in the app's `Codable` JSON, `revision`), `.add`, `.update {id, patch}`, `.pause`, `.resume`, `.delete`, `.run`, `.calendars.refresh`, `.cli {subcommand, args}` (what `fugue feishu schedule.*` answers), `.import` (the app's own files, once, into a server with none). `feishu.status` carries `schedule_revision` and `server_owned_blocks` (blocks the app must not open a topic for). The settings (`ScheduleSettings`) come with `feishu.set_config`'s `schedule`; the bridge language with its `language`.
- The Terminal app shows and edits the server's tasks when the server lists `feishu_schedules.v1`, and has no engine of its own.
