//! Help texts, copied verbatim from the Swift CLI (`Sources/FugueControlProtocol`).

pub const HELP: &str = r#"Usage: fugue COMMAND [OPTIONS] [-- EXECUTABLE ARGUMENT...]

version                Show CLI and running app version info
ls                     List live workspaces, tabs and terminals
whoami                 Show the live terminal context
session ls             List workspaces
session inspect ID     Inspect a workspace and its tabs
session rename [ID] LABEL  Rename a workspace without changing terminals
session move [ID] (--before S | --after S | --index N)
                       Move a workspace in the session order
session kill ID...     Close workspaces and their terminals
window ls              List tabs
window new [LABEL] [--feishu-chat CHAT_ID | --no-feishu-route] [-- COMMAND...]
                       Open a tab (optionally named or running COMMAND); --feishu-chat
                       opens its agent's Feishu topic in that group, --no-feishu-route
                       skips the session's default Feishu group
window rename [ID] LABEL
                       Rename a tab; empty restores the dynamic title
window close [ID]      Close a tab
window inspect [ID]    Show a tab's layout and terminals
window focus [ID|next|prev] [--wrap]
                       Make a tab active without raising the app
window move [ID] (--before W | --after W | --index N)
                       Move a tab in the tab order
block ls               List terminals
block inspect [ID]     Inspect terminal state, screen and mouse mode
block close [ID]       Close a terminal
block focus [ID]       Focus a terminal without raising the app
block rename [ID] LABEL
                       Label a terminal; empty restores its title
block call METHOD [ARGS]
                       Call format|process|pwd|title|size|write|reset|program_status
block types            List block types
block send|send-key|capture|zoom|move|swap
                       The same as the top-level commands
new                    Open a tab with the configured shell
run -- COMMAND...      Open a tab running exactly these arguments
split [DIRECTION]      Split a terminal (left|right|up|down, default: right)
move [SRC] DIR DST     Move terminal SRC beside DST (left|right|up|down|above|below)
swap BLOCK_A BLOCK_B   Swap two terminals in place
resize [BLOCK] DIR [AMOUNT]
                       Resize split boundary in DIR by AMOUNT% (default: 5)
capture                Read terminal output
send [TEXT]            Send text (paste-encoded; stdin when omitted); --enter presses Return
send-key KEY...        Send keys: enter, tab, escape, arrows, ctrl+c, shift+left, ...
focus [TARGET]         Reveal a terminal, window:ID, or tab index (1..N, -1)
zoom [--on|--off]      Toggle, maximize or restore a terminal
kill [SESSION...]      Close a terminal, or close the given workspaces
actions                List built-in and Lua actions
do ACTION [KEY=VALUE...] [--args JSON|@FILE|-]
                       Invoke a built-in or Lua action
do (SCRIPT.lua | -e CODE | -) [KEY=VALUE...] [--all] [--for DURATION] [--fail-fast] [--json]
                       Run a Lua script with the fugue API
events [-s SESSION | --all] [--json]
                       Stream events as they happen
wait TARGET [--for DURATION] [--json]
                       Wait for a terminal's program to exit, or a tab or workspace to close
api call METHOD [ARGS] | api list [-q] | api describe METHOD
                       Call or browse the local control API
config check [PATH]    Load a configuration file and report what it found
config reload          Make the app read init.lua again
keymap                 Show what each key does
skill show [--session-naming[=true|false]]
                       Print the current agent guide
skill setup|status|remove [--project] [--agent AGENT] [--session-naming[=true|false]] [--json]
                       Install, inspect or remove agent skills/hooks
      open URL [--id KEY] [--no-fallback]
      browser <navigate|snapshot|click|hover|fill|select|press|scroll|back|forward|reload|wait|screenshot|eval|console|network|ls|close> [--id KEY] [--json]
                       Show a web page in the Fugue Agents side panel; the default browser
                       when Fugue Agents is not open
remote add NAME URL [--token TOKEN] | remote ls | remote rm NAME
                       Save another machine's fugue-server (a devbox) for --host
web [url|qr|status|rotate|on|off] [-b BLOCK] [--json]
                       Print, show QR for, inspect, rotate, turn on or off the permanent Web Shell URL
feishu status|chats|send [TEXT | --content-file PATH] [--title TITLE] [--card|--text] [--chat CHAT_ID|--open-id OPEN_ID] [--reply-to MSG_ID] [--top-level] [--no-quote] [--mention OPEN_ID]... [--image PATH]... [--file PATH]... [-b BLOCK] [--json]
                       Inspect Feishu bridge, list group chats, or proactively send messages and attachments
feishu trigger-reply [--trigger-id ID] [--post] [--title TITLE] [--progress|--final] [TEXT | --content-file PATH | -]
    Reply only to the original message from its trigger terminal. Defaults to --final.
feishu send --as-user [TEXT | --content-file PATH] (--chat ID | --open-id ID | --reply-to ID [--reply-in-thread])
                       [--text | --post] [--title TITLE] [--dry-run | --wait [--timeout SEC]] [-b BLOCK] [--json]
                       Request personal delivery after confirmation in the paired owner’s bot DM
feishu user-send status ID [--wait [--timeout SEC]] | ls | cancel ID [--json]
feishu user-send auth status | login [--force] [--dm | --import-stdin] | refresh | revoke [--json]
feishu user-send targets [--query TEXT] [--limit N] [--json]
feishu title TEXT [-b BLOCK] [--json]
                       Update the Feishu topic root card title for the current or specified terminal
feishu route [--chat CHAT_ID | --clear] [-b BLOCK] [--json]
                       Open the terminal's Feishu topics in a group (the live topic moves there),
                       stop routing it, or show its route
feishu auth status|login|request|refresh|revoke|token|callback [--scope SCOPES] [--open-id OPEN_ID] [--force] [--json]
                       Manage hosted Feishu user OAuth tokens for agents (reuse-first with keepalive)
feishu schedule ls|add|update|show|defaults|run|pause|resume|delete|runs|calendars [OPTIONS]
                       Manage Feishu scheduled tasks, defaults and work calendars (including built-in cn)

Options: --host NAME (run the command on a saved remote host; see `fugue remote --help`),
         --socket PATH, --state-dir PATH, -s/--session ID, -w/--window ID, -b/--block ID,
         -c/--cwd PATH, --label LABEL, --feishu-chat CHAT_ID | --no-feishu-route (new, run), --split left|right|up|down,
         --ratio 1..99, --focus[=true|false], --args JSON,
         --json, --trim (capture), --enter (send)

Targets default to FUGUE_PANE inside Fugue. Outside Fugue, specify a target when
several terminals match. Commands require a running app and never start a
daemon or keep terminals alive after the app closes."#;

pub const SKILL_HELP: &str = r#"Usage: fugue skill setup|status|remove|show [OPTIONS]

setup     Install/update the current skill and supported SessionStart hooks
status    Read installed state without changing agent configuration
remove    Remove Fugue-owned entries; preserve other settings and hooks
show      Print the current installed-version terminal command guide

Setup/removal options:
  --project       Use the current project instead of the account
  --agent AGENT   Select claude, codex, traex, agy or cursor (repeatable)
  --dry-run       Report planned changes without writing files
  --force         Replace a foreign skill named fugue (setup only)
  --session-naming[=true|false]  Let agents name tabs (setup only)
  --json          Print the report as JSON
Status accepts --project and --json. Show needs no running app.
Project Codex hooks are skipped."#;

pub const TURN_HOOKS_HELP: &str = r#"Usage: fugue hooks setup|status|remove [--agent AGENT]... [--only stop|statusline|ask]...

Installs Stop hooks into Claude Code, Codex, Antigravity and Cursor for instant Feishu completion notices,
installs a local statusLine snapshot side-tap for Claude Code and Antigravity (preserving any existing
statusLine command) so Feishu card footers show accurate local context % and 5h/7d quota without network calls,
and installs PreToolUse interactive-question hooks for Claude Code (AskUserQuestion) and Antigravity
(ask_question) so Feishu-bound sessions present clickable question cards in Feishu.
--only limits the command to those kinds (each repeatable): stop, statusline, ask.
Only Fugue-owned entries are changed. Codex asks you to trust a newly added hook the next time it starts."#;

pub const FEISHU_SCHEDULE_HELP: &str = r#"Usage: fugue feishu schedule <subcommand> [OPTIONS]

  ls [--json]
  add (--cron EXPR | --at ISO | --every MINUTES) (--prompt TEXT | --prompt-file PATH)
      [--tz IANA] [--name NAME] [--cal ID] [--day workday|restday]
      [--agent claude|codex|traex|agy|cursor] [--agent-command CMD]
      [--model ID] [--effort LEVEL] [--cwd PATH] [--mode launch|notify | --notify]
      [--target dm|inherit|oc_xxx] [--title TEMPLATE]
      [--precondition SCRIPT | --precondition-file PATH] [--precondition-enabled true|false]
      [--silent | --no-silent] [--missed-alert true|false] [--tab-idle-close-hours N|default] [--json]
  update ID_OR_NAME [OPTIONS]
      [--name NAME] [--cron EXPR | --at ISO | --every MINUTES] [--tz IANA]
      [--cal ID|none] [--day workday|restday]
      [--agent AGENT] [--agent-command CMD|''] [--model ID|''] [--effort LEVEL|''] [--cwd PATH]
      [--prompt TEXT | --prompt-file PATH] [--mode launch|notify | --notify]
      [--target dm|inherit|oc_xxx] [--title TEMPLATE|'']
      [--precondition SCRIPT | --precondition-file PATH | --no-precondition]
      [--precondition-enabled true|false]
      [--silent | --no-silent] [--missed-alert true|false] [--tab-idle-close-hours N|default] [--json]
  show ID_OR_NAME [--json]
  defaults [--target dm|oc_xxx] [--title TEMPLATE] [--time-zone IANA|system]
           [--tab-idle-close-hours N] [--max-run-hours N] [--failure-alert-threshold N]
           [--dedicated-workspace on|off] [--workspace-name NAME] [--json]
  run ID_OR_NAME [--skip-precondition] [--json]
  pause ID_OR_NAME [--json]
  resume ID_OR_NAME [--json]
  delete ID_OR_NAME [--json]
  runs [ID] [--limit N] [--json]
  calendars [--date YYYY-MM-DD] [--refresh] [--json]

--agent-command starts the agent with a command of your own instead of its usual name: an alias, a function or a
script, with its own arguments if it has any (--agent-command 'claude-work --profile team'). Your shell runs it,
with the model, the effort and the prompt added after it. --agent still says which agent it is; another --agent
clears it."#;

pub const REMOTE_HELP: &str = r#"Usage: fugue --host NAME COMMAND [OPTIONS]
       fugue remote add NAME URL [--token TOKEN]
       fugue remote ls [--json]
       fugue remote rm NAME

--host NAME runs a command on another machine's fugue-server, such as a devbox: ls, whoami,
capture, send, send-key, new, run, split, kill, rename, focus, window/block commands and
`api call`. Targets never default to the terminal the command runs in; pass -b BLOCK (ids
come from `fugue --host NAME ls`). Streaming commands (events, wait), Lua and app settings
stay local.

remote add   Save a host. URL is the server's address (http(s)://, ws(s)://, a relay
             /t/<id> address, or one with ?token=…); TOKEN is its access token.
remote ls    List saved hosts (tokens are not printed).
remote rm    Forget a host.

The hosts are the ones this Mac's fugue-server keeps: Fugue's Settings › Remote Hosts
and Fugue Agents show the same list."#;

pub const OPEN_HELP: &str = r#"Usage: fugue open URL [--id KEY] [--no-fallback] [--json]

Shows a web page (http, https or file) in the Fugue Agents side panel. When Fugue Agents is not
open, or cannot show it, the page opens in the default browser instead.

  --id KEY       Name the page. A later open with the same KEY while Fugue Agents still shows it
                 leaves the page as it is (no reload, no navigation).
  --no-fallback  Fail (exit 1) instead of opening the default browser.
  --json         Print {"ok":…,"opened_in":"deck"|"browser"}."#;

pub const BROWSER_HELP: &str = r#"Usage: fugue browser <subcommand> [options]

Inspect and interact with web pages in the live Fugue Agents side panel (one isolated WKWebView
per conversation and `--id`). Traverses open Shadow DOM and same-origin iframes.

Subcommands:
  navigate <URL> [--id KEY] [--wait-ms N]         Open or navigate a page (alias: open)
           [--ephemeral]                          Use an isolated non-persistent cookie jar
  snapshot [--id KEY] [--interactive-only]        Structured DOM/Shadow-DOM/iframe tree with
           [--max-elements N]                     [e1], [e2] refs and ARIA state
  click <ref|selector> [--js] [--id KEY]          Click an [eN] ref or CSS selector (uses native
                                                  mouse events when visible, --js forces JS click)
  hover <ref|selector> [--id KEY]                 Hover an element (triggers :hover / menus)
  fill <ref|selector> <value> [--id KEY]          Fill an input/textarea/contenteditable
  select <ref|selector> <value> [--id KEY]        Select an option in a <select> by value/label
  press <key> [--ref <ref|selector>] [--id KEY]   Send a key press (Enter, Tab, Escape, Cmd+A, …)
  scroll [up|down|left|right|top|bottom]          Scroll page or target container
         [--px N] [--ref <ref|selector>] [--id KEY]
  back | forward | reload [--id KEY]              Navigate page history or reload
  wait [--text STR] [--selector CSS]              Wait for text, selector, network idle, or time
       [--network-idle] [--ms N] [--timeout-ms N] [--id KEY]
  screenshot [--out PATH] [--full-page] [--id KEY] Capture viewport or full-page PNG
  eval <JS> [--id KEY]                            Evaluate JavaScript and print result
  console [--clear] [--id KEY]                    Read captured console logs & uncaught errors
  network [--clear] [--errors-only] [--id KEY]    Read captured fetch/XHR/resource network log
  ls                                              List open side-panel browser pages
  close [--id KEY]                                Close a side-panel browser page

Global flags:
  --id KEY      Target named page within this conversation (default: "default")
  --json        Print machine-readable JSON output"#;
