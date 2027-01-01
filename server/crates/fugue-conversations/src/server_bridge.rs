use crate::agent_input::Submitted;
use crate::agent_relay::AgentRelayRecord;
use crate::interrupt::LastPrompt;
use crate::side_question;
use anyhow::{anyhow, bail, Result};
use fugue_protocol::{BlockSnapshot, Frame, SessionSnapshot};
use serde_json::{json, Value};
use std::sync::Arc;
use tokio::sync::{broadcast, mpsc};

/// What the code that serves conversations, the Web Shell pages, the schedules and the Feishu bot
/// needs of the server that runs the terminals: to inspect, create, capture, write to and stream
/// them. `fugue-server` implements it, so none of those crates depends on the server.
pub trait ServerBridge: Send + Sync + 'static {
    fn list_sessions(&self) -> Vec<SessionSnapshot>;
    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot>;
    fn create_block(
        &self,
        session_id: Option<&str>,
        cwd: Option<&str>,
        command: Option<Vec<String>>,
        label: Option<String>,
    ) -> Result<BlockSnapshot>;
    fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()>;
    fn resize_block(&self, block_id: &str, cols: u16, rows: u16) -> Result<()>;
    fn capture_plain(&self, block_id: &str, trim: bool) -> Result<String>;
    fn capture_viewport(&self, block_id: &str, trim: bool) -> Result<String>;
    fn capture_vt(&self, block_id: &str) -> Result<Vec<u8>>;
    fn subscribe_raw_output(&self, block_id: &str) -> Result<broadcast::Receiver<Vec<u8>>>;
    /// The terminal is on screen in a web page: its reports are seen, for every client.
    fn mark_block_seen(&self, _block_id: &str) {}
    /// Unix timestamp (ms) of the last genuine user input written to `block_id`
    /// (keyboard/paste/CLI/Feishu follow-up; excludes terminal query replies, focus/mouse events,
    /// and automated launch/restore writes).
    fn block_last_user_input_ms(&self, _block_id: &str) -> Option<i64> {
        None
    }
    /// Unix timestamp (ms) when `block_id` was created by session restore (`restored: true`).
    fn block_restored_at_ms(&self, _block_id: &str) -> Option<i64> {
        None
    }
    /// Live check whether `block_id`'s foreground process is an idle interactive shell sitting at
    /// its prompt (not a `-c` command, script, or child process). `None` falls back to snapshot
    /// fields (`program_name`, `pid`, `foreground_group`).
    fn block_is_interactive_shell(&self, _block_id: &str) -> Option<bool> {
        None
    }

    // What the web terminal's pages need besides the above (`web_terminal.rs`). The defaults
    // refuse, for bridges that serve no pages.

    /// A new subscriber id, unique among the server's connections.
    fn next_subscriber_id(&self) -> u64 {
        0
    }
    /// Streams the block as a client of the server sees it: a VT snapshot
    /// (`SnapshotBegin`..`SnapshotReady`), then `PtyOutput` and `BlockMeta` (resize notices) in
    /// order. The channel closes when the block does.
    fn subscribe_frames(&self, _block_id: &str, _sub_id: u64, _tx: mpsc::Sender<Frame>) -> Result<()> {
        Err(anyhow!("streaming is not supported"))
    }
    fn unsubscribe_frames(&self, _block_id: &str, _sub_id: u64) {}
    /// Every connection that streams the block now (the Mac app, Fugue Agents, pages).
    fn block_subscriber_ids(&self, _block_id: &str) -> Vec<u64> {
        Vec::new()
    }
    /// Whether the program shows its alternate screen (the wheel scrolls it, not the history).
    fn is_alt_screen(&self, _block_id: &str) -> bool {
        false
    }
    /// A new tab in `session_id`, not selected on the Mac.
    fn new_tab(&self, _session_id: &str, _cwd: Option<&str>) -> Result<BlockSnapshot> {
        Err(anyhow!("not supported"))
    }
    /// A new session with one shell; its block.
    fn create_session(&self, _cwd: Option<&str>) -> Result<BlockSnapshot> {
        Err(anyhow!("not supported"))
    }
    /// `direction`: `right`, `down`, `left` or `up` (the new pane goes on that side).
    fn split_block(&self, _block_id: &str, _direction: &str) -> Result<BlockSnapshot> {
        Err(anyhow!("not supported"))
    }
    /// Zooms the block in its window (`enabled`: on, off, or `None` to toggle), as the Mac app's
    /// Zoom Pane; returns whether it is zoomed after.
    fn zoom_block(&self, _block_id: &str, _enabled: Option<bool>) -> Result<bool> {
        Err(anyhow!("not supported"))
    }
    /// Sets a split's ratio (its first part's share, 0…1); false when no window has the split.
    fn set_split_ratio(&self, _split_id: &str, _ratio: f64) -> Result<bool> {
        Err(anyhow!("not supported"))
    }
    /// Balance Splits for a window (tab); true when anything moved.
    fn balance_window(&self, _window_id: &str) -> Result<bool> {
        Err(anyhow!("not supported"))
    }
    fn close_block(&self, _block_id: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    fn close_window(&self, _window_id: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    fn destroy_session(&self, _session_id: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// A page focused `block_id` (the server's `window.note_focus`): its window's focus order,
    /// which orders the tab's stacked icons. Nothing for a server without it.
    fn note_focus(&self, _block_id: &str) -> Result<()> {
        Ok(())
    }
    /// Starts a coding agent with the server's `agent.launch` (contract C3): `params` as that
    /// request takes them; the answer has `session_id`, `window_id`, `block_id`, `command_line`.
    fn launch_agent(&self, _params: &Value) -> Result<Value> {
        Err(anyhow!("agent launch is not supported"))
    }
    /// The coding agents installed on the server's machine with their models (`agent.catalog`,
    /// contract C3; `params` as that request takes them). May take seconds: call it off the
    /// async runtime.
    fn agent_catalog(&self, _params: &Value) -> Result<Value> {
        Err(anyhow!("agent catalog is not supported"))
    }
    /// The coding agent's conversation in a terminal, as `block.transcript` answers it
    /// (`dual_track::StructuredTranscriptSnapshot`, Fugue Agents' view of a tab); a remote host's
    /// terminal is asked of its host. Read-only. Blocking (it reads the agent's log or waits on the
    /// host): call it off the async runtime.
    fn block_transcript(&self, _block_id: &str) -> Result<Value> {
        Err(anyhow!("transcripts are not supported"))
    }
    /// Fugue Agents' own reading of the conversation (`block.deck_transcript`,
    /// `deck_log::deck_view`): each tool call's output, diffs and to-dos, earlier pages
    /// (`before`), a subagent's steps (`subagent`). A remote host's terminal is asked of its host,
    /// whose server may predate it: then its summary. Blocking, as `block_transcript`.
    fn deck_transcript(&self, block_id: &str, params: &Value) -> Result<Value> {
        crate::deck_log::deck_view(self.block_transcript(block_id)?, params)
    }
    /// An image a transcript of the block's server reported, by hash (`block.turn_image`):
    /// `{hash, media_type, data}` (base64).
    fn turn_image(&self, _block_id: &str, hash: &str) -> Result<Value> {
        let (media_type, data) = crate::turn_images::fetch_base64(hash).ok_or_else(|| anyhow!("image not found: {hash}"))?;
        Ok(json!({ "hash": hash, "media_type": media_type, "data": data }))
    }
    /// What the agent in a terminal runs, as `agent.status` answers it (`agent_status`); a remote
    /// host's terminal is asked of its host. Blocking, as `block_transcript`.
    fn agent_status(&self, _block_id: &str) -> Result<Value> {
        Err(anyhow!("agent status is not supported"))
    }
    /// Gives a file to the agents of a machine, and returns its path there (`attachments`): of this
    /// one, or of the remote `host` (its id). Blocking.
    fn save_attachment(&self, host: Option<&str>, name: &str, bytes: &[u8]) -> Result<String> {
        match host {
            None => Ok(crate::attachments::save(name, bytes)?.to_string_lossy().into_owned()),
            Some(host) => Err(anyhow!("not_found: no saved remote host {host}")),
        }
    }
    /// The remote hosts this server keeps (`remote_hosts.v1`), in their saved order, as
    /// `{id, name, kind}` (never a token or an address).
    fn remote_hosts(&self) -> Vec<Value> {
        Vec::new()
    }
    /// The remote hosts' management and links for owner Web Shell pages
    /// (fugue-web's `web_terminal::remote`): `action` is `list`, `add`, `update`, `remove`, `reconnect`,
    /// `disconnect` or `new_session`. Answers never carry a token.
    fn remote_host_action(&self, _action: &str, _params: &Value) -> Result<Value> {
        Err(anyhow!("remote hosts are not supported"))
    }
    /// Renames a tab (window).
    fn set_window_label(&self, _window_id: &str, _label: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// Renames a session.
    fn set_session_label(&self, _session_id: &str, _label: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// Renames a pane (block); an empty label gives it back its program's title.
    fn set_block_label(&self, _block_id: &str, _label: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// Mutes or unmutes a tab (`window.set_muted`); its state after.
    fn set_window_muted(&self, _window_id: &str, _muted: bool) -> Result<bool> {
        Err(anyhow!("not supported"))
    }
    /// A session's tabs in a new order (`session.reorder_windows`).
    fn reorder_windows(&self, _session_id: &str, _window_ids: &[String]) -> Result<Vec<String>> {
        Err(anyhow!("not supported"))
    }
    /// The sessions in a new order (`session.reorder`).
    fn reorder_sessions(&self, _session_ids: &[String]) -> Result<Vec<String>> {
        Err(anyhow!("not supported"))
    }
    /// Moves a tab to another session (`window.move`), at `index` among its tabs (last when
    /// absent), or to a new session when `to_session_id` is `None`; the destination's id.
    fn move_window(&self, _window_id: &str, _to_session_id: Option<&str>, _index: Option<usize>) -> Result<String> {
        Err(anyhow!("not supported"))
    }
    /// Swaps two panes of a window (`block.swap`).
    fn swap_blocks(&self, _block_id: &str, _other_block_id: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// Moves a pane to an edge (left, right, up, down) of another pane of its window.
    fn move_block(&self, _block_id: &str, _target_block_id: &str, _direction: &str) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// The folders in `path` on the server's machine whose names start with `prefix`, for the page's
    /// Go to Directory: `{path, home, exists, is_dir, dirs}`, `path` absolute with `~` expanded
    /// (an empty path is home). A folder that is not there is `exists: false`, not an error.
    fn list_dirs(&self, _path: &str, _prefix: &str) -> Result<Value> {
        Err(anyhow!("not supported"))
    }
    /// Float Pane: a tiled pane into a new floating layer at `frame` (x, y, width, height as
    /// fractions of the window's floating canvas) or where it was tiled; the layer's id.
    fn float_block(&self, _block_id: &str, _frame: Option<(f64, f64, f64, f64)>) -> Result<String> {
        Err(anyhow!("not supported"))
    }
    /// Dock Pane: a floating pane back into its window's tiled layout (beside the panes it left,
    /// else beside the first pane on `direction`'s side).
    fn dock_block(&self, _block_id: &str, _direction: Option<&str>) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// Moves, resizes, minimizes or restores floating layers: (layer id, frame, minimized).
    fn set_layers(&self, _changes: &[(String, Option<(f64, f64, f64, f64)>, Option<bool>)]) -> Result<()> {
        Err(anyhow!("not supported"))
    }
    /// New Floating Pane: a shell in a new layer of the anchor's window, in its folder.
    fn new_floating_block(&self, _anchor_block_id: &str, _frame: Option<(f64, f64, f64, f64)>) -> Result<BlockSnapshot> {
        Err(anyhow!("not supported"))
    }
    /// Move Pane to Tab (`to_window_id`) or to a new tab (`None`); the destination window.
    fn move_block_to_window(&self, _block_id: &str, _to_window_id: Option<&str>) -> Result<String> {
        Err(anyhow!("not supported"))
    }

    // The block's Codex/TRAE on the server's app-server (`codex_app_server.v1`): prompts and
    // answers go to the app-server, not into the terminal (fugue-feishu's `bridge::app_server_reply`).

    /// `app_server.block`'s thread while the block's CLI runs on the server's app-server.
    fn app_server_thread(&self, _block_id: &str) -> Option<Value> {
        None
    }
    /// `app_server.prompt {block_id, text}`. Waits for the app-server: call it off the async
    /// runtime.
    fn app_server_prompt(&self, _block_id: &str, _text: &str) -> Result<Value> {
        Err(anyhow!("not supported"))
    }
    /// `app_server.respond` with `params` (plus the block). Off the async runtime too.
    fn app_server_respond(&self, _block_id: &str, _params: &Value) -> Result<Value> {
        Err(anyhow!("not supported"))
    }
    /// `app_server.prompt` with `params` (`text`, `mode`, `plan`: Plan mode for the turn, as Fugue
    /// Deck's Plan toggle asks for it, `speed`: the turn's service tier). Off the async runtime too.
    fn app_server_prompt_with(&self, block_id: &str, params: &Value) -> Result<Value> {
        self.app_server_prompt(block_id, params.get("text").and_then(Value::as_str).unwrap_or(""))
    }
    /// `app_server.interrupt {block_id}`. Off the async runtime too.
    fn app_server_interrupt(&self, _block_id: &str) -> Result<Value> {
        bail!("app_server.interrupt is not available")
    }
    /// Hands `text` to the queue of the Codex/TRAE CLI in the block (`<cli> queue --thread <id>
    /// --message=<text>`, `agent_input`): Ok(true) queued; Ok(false) when the block's TUI cannot be
    /// reached that way (another agent, a TUI on a remote app-server, no thread written yet, a
    /// remote host's terminal); Err when the queue refused or timed out. Blocking: call it off the
    /// async runtime.
    fn queue_agent_prompt(&self, _block_id: &str, _text: &str) -> Result<bool> {
        Ok(false)
    }
    /// Takes the first message that is one of `prompts` out of the queue of the Codex CLI in the
    /// block and returns it: it will not run unless it is sent again. None: none of them waits
    /// there, or the CLI has no way to take one out. Blocking.
    fn take_queued_prompt(&self, _block_id: &str, _prompts: &[String]) -> Result<Option<String>> {
        Ok(None)
    }
    /// `agent_queue` by the server that runs the terminal, when that is not this one and it can:
    /// its answer, `{refused: code}` included. Blocking.
    fn agent_queue_elsewhere(&self, _block_id: &str, _op: &str, _text: &str) -> Option<Result<Value>> {
        None
    }
    /// Whether the agent in the block was started with an account or config folder that one
    /// Fugue starts there would not have (a launcher or a `CODEX_HOME` of its own). None while
    /// that cannot be told, and with no agent running.
    fn agent_own_setup(&self, _block_id: &str) -> Option<bool> {
        None
    }
    /// The agent (its `agent.launch` id) of the registered command `id`; none when it is not
    /// registered (any more).
    fn registered_agent_command(&self, _id: &str) -> Option<String> {
        None
    }
    /// Whether `agent`'s conversation is in the folder one Fugue starts would use.
    fn usual_agent_folder_has(&self, _agent: &str, _session_id: &str) -> bool {
        false
    }
    /// True when the terminal currently has DEC mode 2004 (bracketed paste) enabled.
    fn bracketed_paste(&self, _block_id: &str) -> bool {
        false
    }
    /// Encodes `data` using Ghostty's paste encoder (`ghostty_paste_encode`) for the terminal's
    /// current DEC mode 2004 state, when this server owns the terminal's VT parser.
    fn encode_paste(&self, _block_id: &str, _data: &[u8]) -> Option<Vec<u8>> {
        None
    }
    /// The server is answering the "trust this folder?" of the agent it has just started there
    /// (`agent.launch {trust_folder}`): not the user's to answer.
    fn is_trusting_folder(&self, _block_id: &str) -> bool {
        false
    }
    /// The last prompt Fugue submitted in the terminal, kept with it, for a terminal of this
    /// server's own (`interrupt`).
    fn last_prompt(&self, _block_id: &str) -> Option<Arc<LastPrompt>> {
        None
    }
    /// `text` typed (pasted between `ESC[200~` and `ESC[201~` when `bracketed` is `Some(true)`, or
    /// auto-detected from the remote terminal's DEC mode 2004 when `None`) and submitted by the
    /// server that runs the terminal, when that is not this one (a remote host's terminal) and it
    /// does that (`block.submit_prompt`): Some(Ok(what became of it)). None
    /// for this server's own terminals and a server without it (`agent_input::type_and_submit`
    /// types the text then). Blocking.
    fn submit_prompt_elsewhere(&self, _block_id: &str, _text: &str, _bracketed: Option<bool>) -> Option<Result<Submitted>> {
        None
    }
    /// `block.side_question` answered by the server that runs the terminal, when that is not this one
    /// (a remote host's; an error when it does not have that). Blocking.
    fn side_question_elsewhere(&self, _block_id: &str, _request: side_question::Request<'_>) -> Option<Result<Value>> {
        None
    }
    /// The block's to-do list and its changes this session (`block.todos`).
    fn block_todos(&self, _block_id: &str) -> Result<Value> {
        bail!("block.todos is not available")
    }
    /// A relay was kept (a page's, or one a client told of with `relay.note`): the server tells
    /// its clients (`relay.noted`), so the Mac app can return findings for it too.
    fn relay_noted(&self, _record: &AgentRelayRecord) {}
}
