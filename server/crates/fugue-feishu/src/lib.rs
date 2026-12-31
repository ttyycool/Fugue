pub mod agent_input;
pub mod agent_queue;
pub mod claude_side_chat;
#[cfg(test)]
mod claude_terminal_stand_in;
#[cfg(test)]
mod queue_terminal_stand_in;
pub mod side_chats;
pub mod side_question;
pub mod agent_status;
pub mod app_inbound;
pub mod auth;
pub mod bridge;
pub mod card20;
pub mod cards;
pub mod codex_lookup;
pub mod codex_speed;
pub mod deck_log;
pub mod dual_track;
pub mod frame;
pub mod i18n;
pub mod im;
pub mod im_groups;
pub mod inbound;
pub mod interrupt;
pub mod long_conn;
pub mod named_images;
pub mod own_command;
pub mod private_file;
pub mod queue_after_interrupt;
pub mod redact;
pub mod relay_client;
pub mod schedule;
pub mod turn_images;
pub mod typed_queue;
pub mod web_shell;
pub mod web_terminal;
mod web_terminal_i18n;

use crate::agent_input::SubmitTiming;
use crate::app_inbound::{AppInboundForwarder, Forwarded, InboundKind};
use crate::auth::FeishuAuthClient;
use crate::cards::{build_streaming_card_with_options, CardViewOptions};
use crate::dual_track::extract_dual_track;
use crate::im::{FeishuBotIdentity, FeishuDiscoveredChat, FeishuIMClient};
use crate::inbound::{
    parse_inbound_payload, parse_slash_command, FeishuInboundCardAction, FeishuInboundEvent,
    FeishuInboundMessage, FeishuSlashCommand,
};
use crate::long_conn::run_long_connection_loop;
use crate::relay_client::{
    default_node_name, load_or_create_tunnel_identity, run_relay_loop, RelayConfig, RelayNodeMeta,
};
pub use crate::relay_client::{
    detect_primary_lan_ip, parse_relay_endpoint, RelayNodeMeta as RelayNodeMetaDto,
};
use crate::web_terminal::{build_web_terminal_router, WebTerminalState};
pub use crate::web_terminal::WebShellState;
use anyhow::{anyhow, Result};
use axum::Router;
use fugue_protocol::{
    BlockSnapshot, FeishuConfigDto, FeishuStatusDto, FeishuTopicBindingDto,
    FeishuTopicRouteDto, FeishuWebTerminalLinkDto, Frame, SessionSnapshot,
};
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc};
use tokio::task::JoinHandle;
use tracing::warn;
#[cfg(test)]
use uuid::Uuid;

/// The longest a card callback's picker answer waits for its text to show before the Enter: the
/// callback answers within Feishu's 3 s.
const CARD_SUBMIT_DEADLINE: Duration = Duration::from_millis(1500);

/// Minimal runtime bridge from `fugue-server` into `fugue-feishu` so the Feishu
/// service can inspect, create, capture, write to, and stream terminal blocks
/// without circular crate dependencies.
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
    /// A client is viewing the tab. A window's focused pane alone does not mean it is visible.
    fn trigger_tab_viewed(&self, block: &BlockSnapshot) -> bool {
        self.list_sessions().iter().any(|s| s.session_id == block.session_id
            && s.active_window_id.as_ref() == Some(&block.window_id))
    }
    /// Trigger-owned tabs are born with exactly one pane, including floating layers.
    fn trigger_tab_is_single(&self, block: &BlockSnapshot) -> bool {
        self.list_sessions().iter().filter(|s| s.session_id == block.session_id)
            .flat_map(|s| &s.windows).any(|w| w.window_id == block.window_id
                && w.blocks.len() == 1 && w.blocks[0].block_id == block.block_id)
    }
    /// Recheck the observed activity, input and view while removing the block. Bridges
    /// without an atomic close must leave the terminal alone.
    fn close_idle_trigger_block(&self, _block: &BlockSnapshot, _last_input: Option<i64>) -> Result<bool> {
        Ok(false)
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
    /// A workspace page reads one Agents conversation independently of its PTY stream.
    fn note_deck_view(&self, _sub_id: u64, _block_id: Option<&str>) {}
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
        Ok(serde_json::json!({ "hash": hash, "media_type": media_type, "data": data }))
    }
    /// The remote hosts this server keeps (`remote_hosts.v1`), in their saved order, as
    /// `{id, name, kind}` (never a token or an address).
    fn remote_hosts(&self) -> Vec<Value> {
        Vec::new()
    }
    /// The remote hosts' management and links for owner Web Shell pages
    /// (`web_terminal::remote`): `action` is `list`, `add`, `update`, `remove`, `reconnect`,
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
    // answers go to the app-server, not into the terminal (`bridge::app_server_reply`).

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
        anyhow::bail!("app_server.interrupt is not available")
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
    fn last_prompt(&self, _block_id: &str) -> Option<Arc<interrupt::LastPrompt>> {
        None
    }
    /// `text` typed (pasted between `ESC[200~` and `ESC[201~` when `bracketed` is `Some(true)`, or
    /// auto-detected from the remote terminal's DEC mode 2004 when `None`) and submitted by the
    /// server that runs the terminal, when that is not this one (a remote host's terminal) and it
    /// does that (`block.submit_prompt`): Some(Ok(what became of it)). None
    /// for this server's own terminals and a server without it (`agent_input::type_and_submit`
    /// types the text then). Blocking.
    fn submit_prompt_elsewhere(&self, _block_id: &str, _text: &str, _bracketed: Option<bool>) -> Option<Result<agent_input::Submitted>> {
        None
    }
    /// `block.side_question` answered by the server that runs the terminal, when that is not this one
    /// (a remote host's; an error when it does not have that). Blocking.
    fn side_question_elsewhere(&self, _block_id: &str, _request: side_question::Request<'_>) -> Option<Result<Value>> {
        None
    }
    /// The block's to-do list and its changes this session (`block.todos`).
    fn block_todos(&self, _block_id: &str) -> Result<Value> {
        anyhow::bail!("block.todos is not available")
    }
    /// A relay was kept (a page's, or one a client told of with `relay.note`): the server tells
    /// its clients (`relay.noted`), so the Mac app can return findings for it too.
    fn relay_noted(&self, _record: &bridge::relay::AgentRelayRecord) {}
}

struct RuntimeStatus {
    connection_state: String,
    bot_identity: FeishuBotIdentity,
    relay_state: String,
    relay_public_url: Option<String>,
    relay_tunnel_id: Option<String>,
    /// Why the tunnel last failed to come up; cleared once it is registered.
    relay_error: Option<String>,
    local_http_base_url: Option<String>,
    local_http_port: u16,
    /// The preview listener's port (`web_terminal::preview`), 0 without one.
    local_preview_port: u16,
    last_error: Option<String>,
}

impl Default for RuntimeStatus {
    fn default() -> Self {
        Self {
            connection_state: "disabled".to_string(),
            bot_identity: FeishuBotIdentity::default(),
            relay_state: "disconnected".to_string(),
            relay_public_url: None,
            relay_tunnel_id: None,
            relay_error: None,
            local_http_base_url: None,
            local_http_port: 0,
            local_preview_port: 0,
            last_error: None,
        }
    }
}

/// Where the outbound relay tunnel goes. Set by `fugue-server` from its one configuration
/// (`server-config.json`); the Feishu settings no longer hold a relay of their own.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelayTarget {
    pub host: String,
    pub port: u16,
    pub tunnel_id: Option<String>,
    /// The relay's registration token (`--auth-token` of `fugue_relay.py`), if it requires one.
    pub auth_token: Option<String>,
}

/// Backoff after a failed on-demand `fetch_bot_identity` so inbound messages do not each stall
/// or spam `/bot/v3/info` when the endpoint is unreachable.
const BOT_IDENTITY_RETRY_BACKOFF: Duration = Duration::from_secs(45);

type BotIdentityFuture = futures_util::future::Shared<futures_util::future::BoxFuture<'static, Option<FeishuBotIdentity>>>;

#[derive(Default)]
struct BotIdentityFetchState {
    in_flight: Option<BotIdentityFuture>,
    last_failed_at: Option<std::time::Instant>,
    generation: u64,
}

pub struct FeishuService {
    /// Where the settings and bindings are kept (the server's persistent directory).
    state_dir: PathBuf,
    /// Where inbound images are saved (the server's runtime directory: they need not outlive it).
    media_dir: PathBuf,
    config: RwLock<FeishuConfigDto>,
    bridge: Arc<dyn ServerBridge>,
    http: reqwest::Client,
    im: Arc<FeishuIMClient>,
    web_terminal: Arc<WebTerminalState>,
    runtime: RwLock<RuntimeStatus>,
    relay_target: RwLock<Option<RelayTarget>>,
    relay_node_meta: RwLock<RelayNodeMeta>,
    /// Every topic the server streams and routes (`bridge::topics`): its own, the scheduled
    /// runs', the auto-bound ones and those imported from the app.
    pub(crate) topics: RwLock<bridge::topics::TopicStore>,
    /// The streaming sync's per-block state and its loop (`bridge::sync`).
    pub(crate) sync: bridge::sync::SyncRuntime,
    /// The Mac app's topics, by every message id they hold (root, cards): the terminal a reply
    /// in that topic is for. The app streams those topics itself, so they drive no card here.
    topic_routes: RwLock<HashMap<String, String>>,
    /// Event ids and message ids already handled: Feishu may deliver one message again.
    seen_events: Mutex<HashSet<String>>,
    /// The Mac app, while it takes the inbound events (see `app_inbound`).
    app_inbound: AppInboundForwarder,
    /// The app's topics told, since the app went away, that their output no longer reaches them.
    absent_app_notices: Mutex<HashSet<String>>,
    inbound_forwarded: AtomicU64,
    inbound_server_handled: AtomicU64,
    /// The text replies the inbound handlers sent (message id, text), for tests.
    #[cfg(test)]
    sent_replies: Mutex<Vec<(String, String)>>,
    long_conn_task: Mutex<Option<JoinHandle<()>>>,
    /// How the bridge posts to Feishu (the IM client; a recording fake in tests).
    messenger: RwLock<Arc<dyn bridge::messenger::FeishuMessenger>>,
    /// The session launcher's open cards and memory (`bridge::launcher`).
    launcher: bridge::launcher::LauncherState,
    /// Group chats the app binds to one tab (flat groups), sent with its topic routes: their
    /// messages are the app's.
    app_flat_groups: RwLock<HashSet<String>>,
    /// Extra `agent.launch` parameters for the launcher (tests: the tab's shell).
    launch_overrides: Mutex<Option<serde_json::Map<String, Value>>>,
    /// The group chats the bot is in (`discoveredChats`), read when the connection starts.
    discovered_chats: RwLock<Vec<FeishuDiscoveredChat>>,
    /// Flat groups and the mention rules (`bridge::groups`).
    pub(crate) groups: bridge::groups::GroupState,
    /// Topic routing's memory of the groups' modes (`bridge::routing`).
    pub(crate) routing: bridge::routing::RoutingState,
    /// Agent questions waiting for an answer from Feishu or the terminal (`bridge::ask`).
    pub(crate) ask: bridge::ask::AskRuntime,
    /// Moves when the server records the owner or pairs the bot itself (`bridge::pairing`).
    pairing_revision: AtomicU64,
    /// The collaborator grants (`bridge::grants`, `feishu-grants.json`) and their revision.
    grants: RwLock<bridge::grants::FeishuGrantStore>,
    grants_revision: AtomicU64,
    /// Dedupe and throttles of the authorization rules (`bridge::auth`).
    auth_policy: bridge::auth::FeishuAuthPolicy,
    /// The scheduled tasks (`schedule::service`), set right after construction.
    schedules: std::sync::OnceLock<schedule::service::ScheduleRuntime>,
    relay_task: Mutex<Option<JoinHandle<()>>>,
    card_pump_task: Mutex<Option<JoinHandle<()>>>,
    /// Flat groups following their session's name (`bridge::group_rename`).
    pub(crate) group_renames: bridge::group_rename::GroupRenameState,
    /// Inbound media cached per message, for replies that quote it (`bridge::media`).
    pub(crate) media: bridge::media::MediaState,
    /// The hosted user OAuth: tokens, pending authorizations, callback listener, keepalive
    /// (`bridge::user_oauth`).
    pub(crate) user_oauth: bridge::user_oauth::UserOAuthState,
    pub(crate) personal_trigger: bridge::personal_trigger::PersonalTriggerState,
    pub(crate) send_as_user: bridge::send_as_user::SendAsUserState,
    /// Each topic's last segment text, for its exit card after a restart (`bridge::exit_cache`).
    pub(crate) exit_cache: Arc<bridge::exit_cache::ExitCacheStore>,
    /// One-click bot registrations in progress (`bridge::registration`).
    pub(crate) registration: bridge::registration::RegistrationState,
    /// Held across a settings change's read, merge and save (`set_config`,
    /// `bridge::config_patch`), so two changes never interleave.
    config_update: Mutex<()>,
    /// Single-flight and failure backoff for on-demand `fetch_bot_identity`.
    bot_identity_fetch: Mutex<BotIdentityFetchState>,
    /// Weak self-handle so detached single-flight tasks can finish writing state even if their
    /// caller is aborted mid-flight.
    self_ref: std::sync::OnceLock<std::sync::Weak<Self>>,
    /// Where the bot permissions audit reads the app's scopes (`bridge::permissions`).
    pub(crate) permissions: bridge::permissions::PermissionsState,
}

impl FeishuService {
    pub fn new(state_dir: PathBuf, bridge: Arc<dyn ServerBridge>) -> Arc<Self> {
        let media_dir = state_dir.join("feishu-media");
        Self::with_media_dir(state_dir, media_dir, bridge)
    }

    /// Settings and bindings in `state_dir`, inbound images in `media_dir`.
    pub fn with_media_dir(
        state_dir: PathBuf,
        media_dir: PathBuf,
        bridge: Arc<dyn ServerBridge>,
    ) -> Arc<Self> {
        let web_bridge = Arc::clone(&bridge);
        let plugins_dir = state_dir.join("plugins");
        Self::with_bridges(state_dir, media_dir, plugins_dir, bridge, web_bridge)
    }

    /// As `with_media_dir`, with the web terminal on a bridge of its own: fugue-server gives the
    /// pages one that also reaches the saved remote hosts (for owner Web Shell pages only, see
    /// `web_terminal::remote`), while the Feishu bot keeps this machine's terminals.
    pub fn with_bridges(
        state_dir: PathBuf,
        media_dir: PathBuf,
        plugins_dir: PathBuf,
        bridge: Arc<dyn ServerBridge>,
        web_bridge: Arc<dyn ServerBridge>,
    ) -> Arc<Self> {
        let http = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(15))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        let auth = Arc::new(FeishuAuthClient::new(http.clone()));
        let im = Arc::new(FeishuIMClient::new(http.clone(), auth));
        let web_terminal = WebTerminalState::with_state_dir(web_bridge, state_dir.clone());
        let cfg = Self::load_config(&state_dir).unwrap_or_default();
        apply_language(&cfg);
        let mut topics = bridge::topics::TopicStore::open(&state_dir);
        // Every status RPC reads the store; none of them should wait for its file to be written.
        topics.save_in_background();
        let default_meta = RelayNodeMeta {
            name: default_node_name(),
            os: std::env::consts::OS.to_string(),
            arch: std::env::consts::ARCH.to_string(),
            server_version: env!("CARGO_PKG_VERSION").to_string(),
            direct_urls: Vec::new(),
            auth_required: false,
            capabilities: vec!["server".to_string(), "web_terminal".to_string(), "web_shell".to_string()],
        };

        let messenger: Arc<dyn bridge::messenger::FeishuMessenger> =
            Arc::new(bridge::messenger::ImMessenger(Arc::clone(&im)));
        let launcher = bridge::launcher::LauncherState::new(&state_dir);
        let grants = bridge::grants::FeishuGrantStore::open(state_dir.clone());
        let oauth_state_dir = state_dir.clone();
        let oauth_http = http.clone();
        let registration_http = http.clone();
        let service = Arc::new(Self {
            grants: RwLock::new(grants),
            grants_revision: AtomicU64::new(1),
            auth_policy: bridge::auth::FeishuAuthPolicy::default(),
            messenger: RwLock::new(messenger),
            launcher,
            app_flat_groups: RwLock::new(HashSet::new()),
            launch_overrides: Mutex::new(None),
            discovered_chats: RwLock::new(Vec::new()),
            groups: bridge::groups::GroupState::default(),
            routing: bridge::routing::RoutingState::default(),
            ask: bridge::ask::AskRuntime::default(),
            pairing_revision: AtomicU64::new(1),
            state_dir,
            media_dir,
            config: RwLock::new(cfg),
            bridge,
            http,
            im,
            web_terminal,
            runtime: RwLock::new(RuntimeStatus::default()),
            relay_target: RwLock::new(None),
            relay_node_meta: RwLock::new(default_meta),
            topics: RwLock::new(topics),
            sync: bridge::sync::SyncRuntime::default(),
            topic_routes: RwLock::new(HashMap::new()),
            seen_events: Mutex::new(HashSet::new()),
            app_inbound: AppInboundForwarder::default(),
            absent_app_notices: Mutex::new(HashSet::new()),
            inbound_forwarded: AtomicU64::new(0),
            inbound_server_handled: AtomicU64::new(0),
            #[cfg(test)]
            sent_replies: Mutex::new(Vec::new()),
            long_conn_task: Mutex::new(None),
            schedules: std::sync::OnceLock::new(),
            relay_task: Mutex::new(None),
            card_pump_task: Mutex::new(None),
            group_renames: bridge::group_rename::GroupRenameState::default(),
            media: bridge::media::MediaState::default(),
            personal_trigger: bridge::personal_trigger::PersonalTriggerState::new(&oauth_state_dir),
            send_as_user: bridge::send_as_user::SendAsUserState::new(&oauth_state_dir, plugins_dir),
            user_oauth: bridge::user_oauth::UserOAuthState::new(&oauth_state_dir, oauth_http),
            exit_cache: Arc::new(bridge::exit_cache::ExitCacheStore::new(Some(&oauth_state_dir))),
            registration: bridge::registration::RegistrationState::new(registration_http),
            config_update: Mutex::new(()),
            bot_identity_fetch: Mutex::new(BotIdentityFetchState::default()),
            self_ref: std::sync::OnceLock::new(),
            permissions: bridge::permissions::PermissionsState::default(),
        });
        let _ = service.self_ref.set(Arc::downgrade(&service));
        service.init_schedules();
        // The Web Shell's menus offer the Feishu items through this bridge.
        service.web_terminal.attach_feishu(&service);
        service
    }

    pub fn set_relay_node_meta(&self, meta: RelayNodeMeta) {
        *self.relay_node_meta.write() = meta;
    }

    /// What the next tunnel registration tells the relay about this server.
    pub fn relay_node_meta(&self) -> RelayNodeMeta {
        self.relay_node_meta.read().clone()
    }

    /// Sets (or, with `None`, stops) the relay tunnel; a running one reconnects, so a new node
    /// name or token reaches the relay.
    pub fn set_relay_target(self: &Arc<Self>, target: Option<RelayTarget>) {
        *self.relay_target.write() = target;
        self.reconcile_relay();
    }

    pub fn relay_target(&self) -> Option<RelayTarget> {
        self.relay_target.read().clone()
    }

    /// Stores a tunnel identity handed over by the program that ran the tunnel before this
    /// server (`relay_client::adopt_tunnel_identity`); the next `set_relay_target` uses it.
    /// Returns the tunnel ID as stored.
    pub fn adopt_tunnel_identity(&self, tunnel_id: &str, secret: &str) -> Result<String> {
        Ok(relay_client::adopt_tunnel_identity(&self.state_dir, tunnel_id, secret)?.tunnel_id)
    }

    pub fn relay_state(&self) -> String {
        self.runtime.read().relay_state.clone()
    }

    pub fn relay_public_url(&self) -> Option<String> {
        self.runtime.read().relay_public_url.clone()
    }

    /// Why the relay tunnel last failed (a refused token, an unreachable host), until it connects.
    pub fn relay_error(&self) -> Option<String> {
        self.runtime.read().relay_error.clone()
    }

    pub fn web_terminal_router(&self) -> Router {
        build_web_terminal_router(Arc::clone(&self.web_terminal))
    }

    /// The web terminal: Feishu's one-time links and the permanent Web Shell.
    pub fn web_terminal(&self) -> &Arc<WebTerminalState> {
        &self.web_terminal
    }

    /// The preview listener's port (0: none). Told before `set_http_listener`, which (re)starts
    /// the relay tunnel with it.
    pub fn set_preview_listener(&self, port: u16) {
        self.runtime.write().local_preview_port = port;
        self.web_terminal.preview().set_listener_port(port);
    }

    pub fn set_http_listener(self: &Arc<Self>, base_url: String, port: u16) {
        self.web_terminal.preview().set_http_port(port);
        let first = {
            let mut rt = self.runtime.write();
            let first = rt.local_http_port == 0;
            rt.local_http_base_url = Some(base_url);
            rt.local_http_port = port;
            first
        };
        if first {
            self.reconcile_runtime();
        } else {
            // A new listener (the port or LAN setting changed): the tunnel proxies to it.
            self.reconcile_relay();
        }
    }

    /// Whether these settings were ever saved (`feishu-config.json` exists): a client hands
    /// over its own settings only to a server that has none.
    pub fn has_saved_config(&self) -> bool {
        Self::config_path(&self.state_dir).exists()
    }

    fn config_path(state_dir: &PathBuf) -> PathBuf {
        state_dir.join("feishu-config.json")
    }

    fn load_config(state_dir: &PathBuf) -> Option<FeishuConfigDto> {
        let data = std::fs::read(Self::config_path(state_dir)).ok()?;
        serde_json::from_slice(&data).ok()
    }

    /// Saves the topics' pending changes (the sync marks them; binding changes save at once).
    pub(crate) fn save_topics(&self) {
        self.topics.write().flush();
    }

    /// The relay older versions kept in these settings, removed from them: the server's own
    /// configuration holds it now. `(enabled, host, port)`, when a host was set.
    pub fn take_legacy_relay(&self) -> Option<(bool, String, u16)> {
        let mut cfg = self.config.write();
        let host = cfg.web_terminal_relay_host.trim().to_string();
        if host.is_empty() && !cfg.web_terminal_relay_enabled {
            return None;
        }
        let taken = (cfg.web_terminal_relay_enabled, host, cfg.web_terminal_relay_port);
        let defaults = FeishuConfigDto::default();
        cfg.web_terminal_relay_enabled = defaults.web_terminal_relay_enabled;
        cfg.web_terminal_relay_host = defaults.web_terminal_relay_host;
        cfg.web_terminal_relay_port = defaults.web_terminal_relay_port;
        if let Ok(raw) = serde_json::to_vec_pretty(&*cfg) {
            let _ = private_file::write_private_file(&Self::config_path(&self.state_dir), &raw);
        }
        (!taken.1.is_empty()).then_some(taken)
    }

    /// Replaces how the bridge posts to Feishu: tests give a recording fake.
    #[doc(hidden)]
    pub fn set_messenger(&self, messenger: Arc<dyn bridge::messenger::FeishuMessenger>) {
        *self.messenger.write() = messenger;
    }

    pub(crate) fn messenger(&self) -> Arc<dyn bridge::messenger::FeishuMessenger> {
        Arc::clone(&self.messenger.read())
    }

    /// Extra `agent.launch` parameters for the launcher's launches (tests: the tab's shell).
    #[doc(hidden)]
    pub fn set_launch_overrides(&self, overrides: Option<serde_json::Map<String, Value>>) {
        *self.launch_overrides.lock() = overrides;
    }

    /// The group chats the app binds to one tab (it sends them with its topic routes).
    pub fn set_app_flat_groups(&self, chat_ids: Vec<String>) {
        *self.app_flat_groups.write() = chat_ids
            .into_iter()
            .map(|c| c.trim().to_string())
            .filter(|c| !c.is_empty())
            .collect();
    }

    pub fn get_config(&self) -> FeishuConfigDto {
        self.config.read().clone()
    }

    pub fn set_config(self: &Arc<Self>, next: FeishuConfigDto) -> Result<FeishuStatusDto> {
        {
            let _change = self.config_update.lock();
            self.store_config(next)?;
        }
        self.reconcile_runtime();
        Ok(self.status())
    }

    /// Saves `next` as the settings; the caller holds `config_update`.
    fn store_config(&self, mut next: FeishuConfigDto) -> Result<()> {
        // An app that does not send these (an older one) leaves the server's as they are.
        let app_changed = {
            let current = self.config.read();
            if next.language.is_none() {
                next.language = current.language.clone();
            }
            if next.schedule.is_none() {
                next.schedule = current.schedule.clone();
            }
            if next.bridge.is_none() {
                next.bridge = current.bridge.clone();
            }
            current.app_id.trim() != next.app_id.trim()
        };
        if let Some(raw) = next.bridge.as_mut() { bridge::settings::validate_personal_trigger(raw)?; }
        if let Some(value) = next.bridge.as_mut().and_then(|bridge| bridge.get_mut("send_as_user_footer")) {
            let raw = value.as_str().ok_or_else(|| anyhow!("send_as_user_footer must be a string"))?;
            *value = bridge::settings::normalize_send_as_user_footer(raw).map_err(|e| anyhow!(e))?.into();
        }
        apply_language(&next);
        let raw = serde_json::to_vec_pretty(&next)?;
        private_file::write_private_file(&Self::config_path(&self.state_dir), &raw)?;
        let switched_off = !next.enabled;
        self.replace_user_send_config(next);
        self.personal_trigger.reclaim.notify_one();
        if app_changed {
            self.runtime.write().bot_identity = FeishuBotIdentity::default();
            {
                let mut fetch = self.bot_identity_fetch.lock();
                fetch.generation = fetch.generation.wrapping_add(1);
                fetch.in_flight = None;
                fetch.last_failed_at = None;
            }
            self.set_discovered_chats(Vec::new());
            self.groups.reset();
        }
        if switched_off {
            // No bridge, no one to answer: the questions waiting on a card are over.
            self.ask_reset_all();
        }
        Ok(())
    }

    /// `feishu.update_config {patch}` (`feishu_config_patch.v1`): `patch` merged into the
    /// settings as they are now (`bridge::config_patch::merge_config_patch`), read, merged and
    /// saved under one lock, then applied as `set_config` applies a whole copy.
    pub fn update_config(self: &Arc<Self>, patch: &Value) -> Result<FeishuStatusDto> {
        {
            let _change = self.config_update.lock();
            let current = serde_json::to_value(&*self.config.read())?;
            let merged = bridge::config_patch::merge_config_patch(&current, patch)?;
            let next: FeishuConfigDto = serde_json::from_value(merged)?;
            self.store_config(next)?;
        }
        #[cfg(not(test))]
        self.reconcile_runtime();
        Ok(self.status())
    }

    /// Replaces the settings without starting or stopping the connection, the pump or the
    /// scheduler: for tests that must never reach Feishu.
    #[doc(hidden)]
    pub fn replace_config_quietly(&self, cfg: FeishuConfigDto) {
        let _change = self.config_update.lock();
        self.replace_user_send_config(cfg);
    }

    pub fn status(&self) -> FeishuStatusDto {
        let cfg = self.config.read();
        let rt = self.runtime.read();
        let bindings = self
            .topics
            .read()
            .bindings()
            .values()
            .map(bridge::topics::TopicBinding::to_dto)
            .collect();
        FeishuStatusDto {
            enabled: cfg.enabled,
            connection_state: rt.connection_state.clone(),
            bot_name: rt.bot_identity.bot_name.clone(),
            bot_open_id: rt.bot_identity.bot_open_id.clone(),
            web_terminal_url: rt
                .relay_public_url
                .clone()
                .or_else(|| rt.local_http_base_url.clone()),
            relay_state: rt.relay_state.clone(),
            relay_tunnel_id: rt.relay_tunnel_id.clone(),
            active_bindings: bindings,
            last_error: rt.last_error.clone(),
            topic_route_count: self.topic_routes.read().len(),
            app_inbound_connected: self.app_inbound.is_subscribed(),
            inbound_forwarded: self.inbound_forwarded.load(Ordering::Relaxed),
            inbound_server_handled: self.inbound_server_handled.load(Ordering::Relaxed),
            schedule_revision: self.schedule_revision(),
            server_owned_blocks: self.server_owned_blocks(),
            grants_revision: self.grants_revision(),
            group_bindings: self.group_binding_dtos(),
            owner_open_id: Some(cfg.owner_open_id.clone()),
            receive_id: Some(cfg.receive_id.clone()),
            receive_id_type: Some(cfg.receive_id_type.clone()),
            pairing_revision: self.pairing_revision(),
            user_oauth_revision: self.user_oauth.revision(),
            personal_trigger_revision: self.personal_trigger.revision(),
        }
    }

    /// The Mac app on connection `sub_id` takes the inbound events from now on.
    pub fn subscribe_app_inbound(&self, sub_id: u64, tx: mpsc::Sender<Frame>) {
        self.absent_app_notices.lock().clear();
        self.app_inbound.subscribe(sub_id, tx);
        self.note_app_connected_for_restore(chrono::Utc::now());
    }

    /// Where the app claims and answers the events it is offered.
    pub fn app_inbound(&self) -> &AppInboundForwarder {
        &self.app_inbound
    }

    /// Handles one inbound event given as Feishu sends it, as the long connection does.
    pub async fn handle_inbound_payload(self: &Arc<Self>, payload: &[u8]) -> Option<Value> {
        let event = parse_inbound_payload(payload)?;
        let raw = serde_json::from_slice(payload).unwrap_or(Value::Null);
        self.handle_inbound_event(event, raw).await
    }

    /// Replaces the Mac app's topic routes (it sends all of them each time). Returns how many
    /// message ids they cover.
    pub fn set_topic_routes(&self, routes: Vec<FeishuTopicRouteDto>) -> usize {
        let mut map = HashMap::new();
        for route in routes {
            let block_id = route.block_id.trim();
            if block_id.is_empty() {
                continue;
            }
            for id in route.message_ids {
                let id = id.trim();
                if !id.is_empty() {
                    map.insert(id.to_string(), block_id.to_string());
                }
            }
        }
        let count = map.len();
        *self.topic_routes.write() = map;
        count
    }

    /// The terminal a message is for: the topic it replies in, by its root or the message it
    /// replies to. `None` for a top-level message and for a topic no terminal is behind.
    fn route_for_message(&self, msg: &FeishuInboundMessage) -> Option<String> {
        self.route_for_message_ids(&[msg.root_id.as_deref(), msg.parent_id.as_deref()])
    }

    /// The terminal behind the first of `ids` that belongs to a topic: one of the server's own,
    /// else one of the app's.
    fn route_for_message_ids(&self, ids: &[Option<&str>]) -> Option<String> {
        self.own_topic_for_message_ids(ids)
            .or_else(|| self.app_route_for_message_ids(ids))
    }

    fn route_candidates<'a>(ids: &'a [Option<&'a str>]) -> Vec<&'a str> {
        ids.iter()
            .flatten()
            .map(|id| id.trim())
            .filter(|id| !id.is_empty())
            .collect()
    }

    /// The terminal of the server's own topic (`/new`, its launcher) one of `ids` belongs to.
    fn own_topic_for_message_ids(&self, ids: &[Option<&str>]) -> Option<String> {
        self.topics.read().block_for_message_ids(ids)
    }

    /// The terminal of the app's topic one of `ids` belongs to (`feishu.set_topic_routes`).
    fn app_route_for_message_ids(&self, ids: &[Option<&str>]) -> Option<String> {
        let candidates = Self::route_candidates(ids);
        let routes = self.topic_routes.read();
        candidates.iter().find_map(|id| routes.get(*id).cloned())
    }

    /// True the first time `key` is seen. Keeps the most recent few thousand.
    fn first_sighting(&self, key: &str) -> bool {
        if key.is_empty() {
            return true;
        }
        let mut seen = self.seen_events.lock();
        if seen.contains(key) {
            return false;
        }
        if seen.len() > 4096 {
            seen.clear();
        }
        seen.insert(key.to_string());
        true
    }

    /// A link to one terminal. `workspace` also lets it list the sessions, open their other
    /// terminals and start new tabs: only for the owner. Links in cards are seen by everyone in
    /// the chat, so they never get it.
    pub fn create_web_link(
        &self,
        block_id: &str,
        writable: bool,
        workspace: bool,
        fallback_base_url: &str,
    ) -> Result<FeishuWebTerminalLinkDto> {
        let base = {
            let rt = self.runtime.read();
            rt.relay_public_url
                .clone()
                .or_else(|| rt.local_http_base_url.clone())
                .unwrap_or_else(|| fallback_base_url.to_string())
        };
        self.web_terminal.issue_link(block_id, writable, workspace, &base)
    }

    pub async fn discover_chats(&self) -> Result<Vec<FeishuDiscoveredChat>> {
        let cfg = self.get_config();
        let chats = self.im.list_chats(&cfg, 50).await?;
        self.set_discovered_chats(chats.clone());
        Ok(chats)
    }

    /// Remembers the group chats the bot is in (from the connection, `discover_chats`, tests).
    pub fn set_discovered_chats(&self, chats: Vec<FeishuDiscoveredChat>) {
        *self.discovered_chats.write() = chats;
    }

    /// The known group chats as the scheduler's commands name them.
    pub(crate) fn discovered_schedule_chats(&self) -> Vec<schedule::commands::DiscoveredChat> {
        self.discovered_chats
            .read()
            .iter()
            .filter(|c| !c.chat_id.trim().is_empty())
            .map(|c| schedule::commands::DiscoveredChat { id: c.chat_id.clone(), name: c.name.clone() })
            .collect()
    }

    /// Binds `block_id` to the topic rooted at `root_message_id` (`feishu.bind_block`): the sync
    /// streams the block's agent into it from now on (into `card_message_id` first, when given).
    pub fn bind_block(
        &self,
        block_id: &str,
        chat_id: String,
        root_message_id: String,
        card_message_id: Option<String>,
    ) -> Result<FeishuTopicBindingDto> {
        let block = self
            .bridge
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        let title = block.label.clone().unwrap_or_else(|| block.title.clone());
        let binding = self.new_topic_binding(bridge::sync::NewTopic {
            block_id: block.block_id.clone(),
            session_id: block.session_id.clone(),
            chat_id,
            chat_type: None,
            root_message_id,
            first_card_message_id: card_message_id,
            tab_title: title,
            ..Default::default()
        });
        let dto = binding.to_dto();
        self.adopt_topic_binding(binding);
        Ok(dto)
    }

    /// A launched block's topic in a thread (tests open topics as the launcher did).
    #[cfg(test)]
    pub(crate) fn bind_launched_block(
        &self,
        block_id: &str,
        session_id: &str,
        chat_id: String,
        root_message_id: String,
        card_message_id: Option<String>,
        title: &str,
    ) {
        let binding = self.new_topic_binding(bridge::sync::NewTopic {
            block_id: block_id.to_string(),
            session_id: session_id.to_string(),
            chat_id,
            chat_type: None,
            root_message_id,
            first_card_message_id: card_message_id,
            tab_title: title.to_string(),
            launched: true,
            ..Default::default()
        });
        self.adopt_topic_binding(binding);
    }

    /// The topic the launcher opened for `block_id` (its root is the launcher card), from
    /// `chat_type` with its session `layout` (a flat group's root is a message in the group).
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn bind_launched_block_in(
        &self,
        block_id: &str,
        session_id: &str,
        chat_id: String,
        chat_type: &str,
        root_message_id: String,
        title: &str,
        layout: bridge::topics::SessionLayout,
    ) {
        let mut binding = self.new_topic_binding(bridge::sync::NewTopic {
            block_id: block_id.to_string(),
            session_id: session_id.to_string(),
            chat_id: chat_id.clone(),
            chat_type: Some(chat_type.to_string()).filter(|t| !t.trim().is_empty()),
            root_message_id: root_message_id.clone(),
            tab_title: title.to_string(),
            launched: true,
            ..Default::default()
        });
        if layout != bridge::topics::SessionLayout::Topic {
            let chat_type = binding.chat_type.clone();
            binding.record_root_thread(&root_message_id, binding.chat_id.clone().as_deref(), chat_type.as_deref(), layout);
        }
        self.adopt_topic_binding(binding);
    }

    /// Ends the block's topic without marking its cards (`feishu.unbind_block`).
    pub fn unbind_block(&self, block_id: &str) {
        self.sync.forget_block(block_id);
        self.ask_block_cleared_or_closed(block_id);
        self.exit_cache.take_and_delete(block_id, false);
        let mut topics = self.topics.write();
        topics.remove_binding(block_id);
        topics.flush();
    }

    /// Whether the server already knows this bot's open id or display name.
    pub(crate) fn has_bot_identity(&self) -> bool {
        let rt = self.runtime.read();
        rt.bot_identity.bot_open_id.as_deref().is_some_and(|s| !s.trim().is_empty())
            || rt.bot_identity.bot_name.as_deref().is_some_and(|s| !s.trim().is_empty())
    }

    /// Records the bot's identity and invalidates cached per-chat bot rosters whenever the
    /// identity changed (e.g. recovered after a boot-time network outage).
    pub(crate) fn set_bot_identity(&self, identity: FeishuBotIdentity) {
        let changed = {
            let mut rt = self.runtime.write();
            let changed = rt.bot_identity.bot_open_id != identity.bot_open_id
                || rt.bot_identity.bot_name != identity.bot_name;
            rt.bot_identity = identity;
            changed
        };
        if changed {
            self.groups.reset_roster();
        }
    }

    /// Applies a completed bot-identity lookup (writing identity BEFORE clearing `in_flight` so
    /// every awaiting follower sees `has_bot_identity() == true` immediately on return) and updates
    /// failure backoff while respecting `store_config`'s lock order (`config_update` -> `config` ->
    /// `runtime` -> `bot_identity_fetch`).
    fn complete_bot_identity_fetch(
        &self,
        started_gen: u64,
        app_id: &str,
        fetched: Option<FeishuBotIdentity>,
    ) -> Option<FeishuBotIdentity> {
        let valid_identity = fetched.filter(|id| {
            id.bot_open_id.as_deref().is_some_and(|s| !s.trim().is_empty())
                || id.bot_name.as_deref().is_some_and(|s| !s.trim().is_empty())
        });
        let _cfg_guard = self.config_update.lock();
        let same_app = self.config.read().app_id.trim() == app_id.trim();
        let generation_matches = self.bot_identity_fetch.lock().generation == started_gen;
        if generation_matches && same_app {
            if let Some(identity) = valid_identity.clone() {
                self.set_bot_identity(identity);
                let mut fetch = self.bot_identity_fetch.lock();
                if fetch.generation == started_gen {
                    fetch.in_flight = None;
                    fetch.last_failed_at = None;
                }
                return valid_identity;
            }
        }
        let mut fetch = self.bot_identity_fetch.lock();
        if fetch.generation == started_gen {
            fetch.in_flight = None;
            if same_app {
                fetch.last_failed_at = Some(std::time::Instant::now());
            }
        }
        None
    }

    /// Fetches `bot_identity` on demand if it is still unknown: single-flight across concurrent
    /// callers, bounded by a 3 s timeout, and backed off for 45 s after a failure so inbound
    /// messages never repeatedly stall on a hanging endpoint.
    ///
    /// The lookup runs inside a detached shared task (with a drop guard fallback) that writes the
    /// identity and clears `in_flight` before resolving, so aborting the leader task can neither
    /// wedge `in_flight` nor let followers observe an unwritten identity on return.
    pub(crate) async fn ensure_bot_identity_loaded(&self) {
        use futures_util::FutureExt;

        struct IdentityFlightGuard {
            svc: std::sync::Weak<FeishuService>,
            generation: u64,
            completed: bool,
        }
        impl Drop for IdentityFlightGuard {
            fn drop(&mut self) {
                if self.completed {
                    return;
                }
                if let Some(svc) = self.svc.upgrade() {
                    let mut fetch = svc.bot_identity_fetch.lock();
                    if fetch.generation == self.generation {
                        fetch.in_flight = None;
                    }
                }
            }
        }

        if self.has_bot_identity() {
            return;
        }
        let cfg = self.get_config();
        if !cfg.enabled || cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return;
        }
        let fut = {
            let mut fetch = self.bot_identity_fetch.lock();
            if let Some(existing) = fetch.in_flight.clone() {
                existing
            } else if fetch
                .last_failed_at
                .is_some_and(|at| at.elapsed() < BOT_IDENTITY_RETRY_BACKOFF)
            {
                return;
            } else {
                let gen = fetch.generation;
                let messenger = self.messenger();
                let cfg_clone = cfg.clone();
                let weak_svc = self.self_ref.get().cloned().unwrap_or_default();
                let run_fetch = async move {
                    let mut guard = IdentityFlightGuard {
                        svc: weak_svc.clone(),
                        generation: gen,
                        completed: false,
                    };
                    let fetched = tokio::time::timeout(
                        Duration::from_secs(3),
                        messenger.fetch_bot_identity(&cfg_clone),
                    )
                    .await
                    .ok()
                    .and_then(Result::ok);
                    let applied = if let Some(svc) = weak_svc.upgrade() {
                        svc.complete_bot_identity_fetch(gen, &cfg_clone.app_id, fetched)
                    } else {
                        None
                    };
                    guard.completed = true;
                    applied
                };
                let created: BotIdentityFuture = if let Ok(handle) = tokio::runtime::Handle::try_current() {
                    let join = handle.spawn(run_fetch);
                    async move { join.await.ok().flatten() }.boxed().shared()
                } else {
                    run_fetch.boxed().shared()
                };
                fetch.in_flight = Some(created.clone());
                created
            }
        };
        let _ = fut.await;
    }

    /// Updates the long-connection state and retries fetching `bot_identity` / discovered chats
    /// once the connection comes up (e.g. after boot before the network was reachable).
    pub(crate) fn on_long_connection_state(self: &Arc<Self>, state_str: String, err: Option<String>) {
        let connected = state_str == "connected";
        {
            let mut rt = self.runtime.write();
            rt.connection_state = state_str;
            rt.last_error = err;
        }
        if !connected || tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        // A fresh long-connection recovery clears any previous fetch_bot_identity backoff.
        self.bot_identity_fetch.lock().last_failed_at = None;
        let need_identity = !self.has_bot_identity();
        let need_chats = self.discovered_chats.read().is_empty();
        if !need_identity && !need_chats {
            return;
        }
        let svc = Arc::clone(self);
        let cfg = self.get_config();
        tokio::spawn(async move {
            if need_identity {
                svc.ensure_bot_identity_loaded().await;
            }
            if need_chats {
                let messenger = svc.messenger();
                if let Ok(chats) = messenger.list_chats(&cfg, 50).await {
                    if svc.get_config().app_id.trim() == cfg.app_id.trim() {
                        svc.set_discovered_chats(chats);
                    }
                }
            }
        });
    }

    /// Starts or stops background Feishu Long-Connection, Relay Client, and Dual-Track Card Pump
    /// inside `fugue-server` according to the current config.
    pub fn reconcile_runtime(self: &Arc<Self>) {
        // Only spawn tokio tasks when inside a Tokio runtime
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        let cfg = self.get_config();
        // Reset only cached per-chat bot rosters on reconnect/settings save; keep `group_scope`
        // unless `app_id` actually changes (`store_config`), so saving settings does not make
        // group root cards transiently claim `im:message.group_msg` is missing.
        self.groups.reset_roster();

        // Stop existing tasks first
        if let Some(h) = self.long_conn_task.lock().take() {
            h.abort();
        }
        if let Some(h) = self.card_pump_task.lock().take() {
            h.abort();
        }
        if self.relay_task.lock().is_none() {
            self.reconcile_relay();
        }

        // The user OAuth keepalive follows the settings (`bridge::user_oauth`).
        self.reconcile_oauth_keepalive();
        self.reconcile_personal_trigger();
        if !cfg.enabled || cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            self.stop_schedules();
            let mut rt = self.runtime.write();
            rt.connection_state = if cfg.enabled {
                "unconfigured".to_string()
            } else {
                "disabled".to_string()
            };
            return;
        }

        // Fetch bot identity in background
        let svc_id = Arc::clone(self);
        let cfg_id = cfg.clone();
        tokio::spawn(async move {
            svc_id.ensure_bot_identity_loaded().await;
            // The groups the bot is in, by name: `/schedule` shows targets by their names.
            let messenger = svc_id.messenger();
            if let Ok(chats) = messenger.list_chats(&cfg_id, 50).await {
                if svc_id.get_config().app_id.trim() == cfg_id.app_id.trim() {
                    svc_id.set_discovered_chats(chats);
                }
            }
        });

        // Start Feishu Long-Connection WebSocket loop
        let svc_lc = Arc::clone(self);
        let http = self.http.clone();
        let cfg_lc = cfg.clone();
        let on_state = Arc::new(move |state_str: String, err: Option<String>| {
            svc_lc.on_long_connection_state(state_str, err);
        });
        let svc_ev = Arc::clone(self);
        let on_event = Arc::new(move |ev: FeishuInboundEvent, raw: Value| {
            let svc = Arc::clone(&svc_ev);
            Box::pin(async move { svc.handle_inbound_event(ev, raw).await })
                as std::pin::Pin<Box<dyn std::future::Future<Output = Option<Value>> + Send>>
        });
        *self.long_conn_task.lock() = Some(tokio::spawn(async move {
            run_long_connection_loop(http, cfg_lc, on_state, on_event).await;
        }));

        // Scheduled tasks fire while the bridge is on (`schedule::service`).
        self.start_schedules();
        // The launcher's model catalogs, fetched ahead of the first card (`bridge::prewarm`).
        self.start_launcher_prewarm();

        // The streaming sync: Card 2.0 segments for every topic, and auto-binding (`bridge::sync`).
        let svc_sync = Arc::clone(self);
        *self.card_pump_task.lock() = Some(tokio::spawn(async move {
            svc_sync.run_sync_loop().await;
        }));
    }

    /// Starts, restarts or stops the outbound relay tunnel to match `relay_target`. Independent
    /// of the Feishu bot: a server can be reachable through a relay with Feishu turned off.
    fn reconcile_relay(self: &Arc<Self>) {
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        if let Some(h) = self.relay_task.lock().take() {
            h.abort();
        }
        let (local_port, preview_port) = {
            let rt = self.runtime.read();
            (rt.local_http_port, rt.local_preview_port)
        };
        let target = self.relay_target.read().clone();
        self.web_terminal.preview().set_relay(None);
        let Some(rel) = target.filter(|_| local_port > 0) else {
            let mut rt = self.runtime.write();
            rt.relay_state = "disconnected".to_string();
            rt.relay_public_url = None;
            rt.relay_tunnel_id = None;
            rt.relay_error = None;
            return;
        };
        let identity = load_or_create_tunnel_identity(&self.state_dir, rel.tunnel_id.as_deref());
        let meta = self.relay_node_meta.read().clone();
        let rcfg = RelayConfig {
            host: rel.host,
            port: rel.port,
            tunnel_id: identity.tunnel_id.clone(),
            tunnel_secret: identity.secret,
            auth_token: rel.auth_token,
            local_http_port: local_port,
            local_preview_port: preview_port,
            meta,
        };
        let predicted_url = rcfg.public_base_url();
        {
            let mut rt = self.runtime.write();
            rt.relay_tunnel_id = Some(identity.tunnel_id);
            rt.relay_public_url = Some(predicted_url);
            rt.relay_error = None;
        }
        let svc_rel = Arc::clone(self);
        let on_relay_state = Arc::new(move |st: String, pub_url: Option<String>| {
            let mut rt = svc_rel.runtime.write();
            if st == "connected" {
                rt.relay_error = None;
            }
            rt.relay_state = st;
            if pub_url.is_some() {
                rt.relay_public_url = pub_url;
            }
        });
        let svc_err = Arc::clone(self);
        let on_relay_error = Arc::new(move |err: Option<String>| {
            svc_err.runtime.write().relay_error = err;
        });
        let svc_pv = Arc::clone(self);
        let on_relay_preview = Arc::new(move |info: Option<relay_client::RelayPreviewInfo>| {
            svc_pv.web_terminal.preview().set_relay(info);
        });
        *self.relay_task.lock() = Some(tokio::spawn(async move {
            run_relay_loop(rcfg, on_relay_state, on_relay_error, on_relay_preview).await;
        }));
    }

    pub fn shutdown(&self) {
        self.stop_schedules();
        if let Some(h) = self.long_conn_task.lock().take() {
            h.abort();
        }
        if let Some(h) = self.relay_task.lock().take() {
            h.abort();
        }
        if let Some(h) = self.card_pump_task.lock().take() {
            h.abort();
        }
        self.user_oauth.stop_all();
        self.shutdown_personal_trigger();
        self.exit_cache.flush();
        self.wait_for_topic_saves();
    }

    /// Waits until the topic store's file holds every change saved so far (it is written on a
    /// thread of its own, `TopicStore::save_in_background`).
    pub fn wait_for_topic_saves(&self) {
        self.topics.read().wait_for_saves();
    }

    fn is_authorized(&self, open_id: &str) -> bool {
        let cfg = self.config.read();
        if cfg.owner_open_id.trim().is_empty() {
            return true;
        }
        if cfg.owner_open_id.trim() == open_id {
            return true;
        }
        cfg.collaborators
            .iter()
            .any(|c| c.enabled && c.open_id.trim() == open_id)
    }

    /// One inbound event: the app's to handle while it is connected, the server's otherwise
    /// (and for the server's own topics and cards). Exactly one of them handles it.
    async fn handle_inbound_event(self: &Arc<Self>, ev: FeishuInboundEvent, raw: Value) -> Option<Value> {
        match ev {
            FeishuInboundEvent::Message(msg) => {
                // Feishu delivers a message again when its acknowledgement is late, sometimes
                // under a new event id: one message is handled once.
                let event_id = msg.event_id.trim();
                let message_id = msg.message_id.trim();
                let event_seen =
                    !event_id.is_empty() && !self.first_sighting(&format!("event:{event_id}"));
                let message_seen = !message_id.is_empty()
                    && !self.first_sighting(&format!("message:{message_id}"));
                if event_seen || message_seen {
                    return None;
                }
                // Receiving an unmentioned group message proves Feishu delivers all group messages
                // to this bot (`im:message.group_msg`), even before an explicit scope probe ran.
                if msg.chat_type != "p2p"
                    && !msg.chat_type.trim().is_empty()
                    && msg.mention_details.is_empty()
                    && !bridge::auth::is_bot_mentioned(&msg, &self.bot_identity_for_auth())
                {
                    self.note_group_scope_observed();
                }
                // An unpaired bot pairs with its owner's conversation; a new owner is the app's
                // to confirm (`bridge::pairing`).
                match self.pair_if_needed(&FeishuInboundEvent::Message(msg.clone())).await {
                    bridge::pairing::PairOutcome::Paired => {
                        self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                        return None;
                    }
                    bridge::pairing::PairOutcome::NeedsConfirmation => {
                        return self.offer_unpaired_event_to_app(InboundKind::Message, &raw, MESSAGE_CLAIM_TIMEOUT).await;
                    }
                    bridge::pairing::PairOutcome::NotNeeded => {}
                }
                // `/schedule` is the server's own: its scheduler answers it, app or no app.
                if let Some(args) = self.schedule_command_args(&msg) {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    self.handle_schedule_message(msg, args).await;
                    return None;
                }
                // The owner's `/auth` (and a pasted OAuth callback link): the server hosts the
                // user OAuth (`bridge::user_oauth`), app or no app.
                if let Some(command) = self.auth_command(&msg) {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    self.handle_auth_command(&msg, command).await;
                    return None;
                }
                // A reply in a topic whose session exited: the server ended that topic.
                if let Some(root) = self.exited_topic_root(&msg) {
                    if self.own_topic_for_message(&msg).is_none() {
                        self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                        self.answer_exited_topic(&msg, &root).await;
                        return None;
                    }
                }
                // `/primary` and flat groups (bound terminals, `/bind`, `/unbind`): the server's.
                if self.take_group_message(&msg).await {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    return None;
                }
                // A new message from the owner opens the server's launcher, app or no app.
                if let Some(request) = self.launcher_request(&msg) {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    self.handle_launcher_request(msg, request).await;
                    return None;
                }
                let reason = if self.own_topic_for_message(&msg).is_some() {
                    ServerHandles::OwnTopic
                } else {
                    match self
                        .app_inbound
                        .forward(InboundKind::Message, &raw, MESSAGE_CLAIM_TIMEOUT)
                        .await
                    {
                        Forwarded::Claimed { .. } => {
                            self.inbound_forwarded.fetch_add(1, Ordering::Relaxed);
                            return None;
                        }
                        Forwarded::NoApp => ServerHandles::AppNotRunning,
                        Forwarded::Unclaimed => {
                            warn!(
                                message_id,
                                "the Mac app did not take a Feishu message in time; the server handles it"
                            );
                            ServerHandles::AppNotResponding
                        }
                    }
                };
                self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                // The server's own topic: its owner, collaborators and read-only guests.
                if reason == ServerHandles::OwnTopic {
                    if let Some(block_id) = self.own_topic_for_message(&msg) {
                        self.handle_topic_reply(msg, block_id).await;
                    }
                    return None;
                }
                if !self.is_authorized(&msg.sender_open_id) {
                    warn!(sender = %msg.sender_open_id, "ignoring unauthorized Feishu sender");
                    return None;
                }
                self.handle_inbound_message(msg, reason).await;
                None
            }
            FeishuInboundEvent::CardAction(action) => {
                let arrived = Instant::now();
                let event_id = action.event_id.trim();
                if !event_id.is_empty() && !self.first_sighting(&format!("event:{event_id}")) {
                    return None;
                }
                if action.value_map.get("op").is_some_and(|op| op.starts_with("send_as_user_")) {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    return Some(self.handle_user_send_action(&action));
                }
                if self.pair_if_needed(&FeishuInboundEvent::CardAction(action.clone())).await
                    == bridge::pairing::PairOutcome::NeedsConfirmation
                {
                    return self.offer_unpaired_event_to_app(InboundKind::CardAction, &raw, CARD_CLAIM_TIMEOUT).await;
                }
                if self.launcher_takes_action(&action) {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    if !self.is_owner_operator(&action.operator_open_id) {
                        return Some(toast("warning", &i18n::l("Only the paired Fugue owner can control this session.")));
                    }
                    return Some(self.handle_launcher_action(action).await);
                }
                // Sharing a topic, the relay button and the group bind picker (`bridge::share`,
                // `bridge::groups`): the owner's.
                let op = action.value_map.get("op").cloned().unwrap_or_default();
                if bridge::share::is_share_op(&op) || op == "group_bind_submit" || op == "group_bind_cancel" {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    if !self.is_owner_operator(&action.operator_open_id) {
                        return Some(toast("warning", &i18n::l("Only the paired Fugue owner can control this session.")));
                    }
                    if op.starts_with("group_bind_") {
                        return Some(self.handle_group_bind_action(&action).await);
                    }
                    return Some(self.handle_share_action(&action).await);
                }
                // The Ask card of a question an agent's hook reported (`bridge::ask`): the owner's.
                if FeishuService::is_ask_op(&op) {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    if !self.is_owner_operator(&action.operator_open_id) {
                        return Some(toast("warning", &i18n::l("Only the paired Fugue owner can control this session.")));
                    }
                    return self.handle_ask_card_action(&action);
                }
                // The question cards of the server's own topics (`bridge::sync`).
                if let Some(answer) = self.answer_question_card(&action).await {
                    self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                    return Some(answer);
                }
                if !is_server_card_action(&action) {
                    match self
                        .app_inbound
                        .forward(InboundKind::CardAction, &raw, CARD_CLAIM_TIMEOUT)
                        .await
                    {
                        Forwarded::Claimed { id, answer } => {
                            self.inbound_forwarded.fetch_add(1, Ordering::Relaxed);
                            let answer = answer?;
                            let left = CARD_ANSWER_BUDGET.saturating_sub(arrived.elapsed());
                            return match tokio::time::timeout(left, answer).await {
                                Ok(Ok(response)) => response,
                                _ => {
                                    self.app_inbound.forget(&id);
                                    None
                                }
                            };
                        }
                        Forwarded::NoApp => {
                            self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                            return Some(toast(
                                "warning",
                                "Fugue 未运行，这个按钮现在用不了。打开 Fugue 后再点一次。",
                            ));
                        }
                        Forwarded::Unclaimed => {
                            self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                            return Some(toast(
                                "warning",
                                "Fugue 没有响应，这个按钮没有生效。稍后再点一次。",
                            ));
                        }
                    }
                }
                self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                if !self.is_authorized(&action.operator_open_id) {
                    return Some(toast("warning", "无操作权限"));
                }
                self.handle_card_action(action).await
            }
        }
    }

    /// An event that would make its sender the owner of an unpaired bot: the app asks the
    /// Mac's user; with no app it is dropped, since nobody can allow it.
    async fn offer_unpaired_event_to_app(&self, kind: InboundKind, raw: &Value, timeout: Duration) -> Option<Value> {
        match self.app_inbound.forward(kind, raw, timeout).await {
            Forwarded::Claimed { id, answer } => {
                self.inbound_forwarded.fetch_add(1, Ordering::Relaxed);
                let answer = answer?;
                match tokio::time::timeout(CARD_ANSWER_BUDGET, answer).await {
                    Ok(Ok(response)) => response,
                    _ => {
                        self.app_inbound.forget(&id);
                        None
                    }
                }
            }
            Forwarded::NoApp | Forwarded::Unclaimed => {
                self.inbound_server_handled.fetch_add(1, Ordering::Relaxed);
                None
            }
        }
    }

    /// The arguments of a `/schedule` (or `/schedules`) command the owner sent this bot: a
    /// direct message, or a group message that mentions it. Anyone else's goes the usual way.
    fn schedule_command_args(&self, msg: &FeishuInboundMessage) -> Option<String> {
        self.schedules.get()?;
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return None;
        }
        let owner = self.config.read().owner_open_id.trim().to_string();
        if owner.is_empty() || owner != msg.sender_open_id.trim() {
            return None;
        }
        let args = schedule::service::parse_schedule_args(&msg.text)?;
        let direct = msg.chat_type.trim().is_empty() || msg.chat_type == "p2p";
        (direct || self.addressed_to_bot(msg)).then_some(args)
    }

    /// The server's own topic a message replies in, if any.
    fn own_topic_for_message(&self, msg: &FeishuInboundMessage) -> Option<String> {
        self.own_topic_for_message_ids(&[msg.root_id.as_deref(), msg.parent_id.as_deref()])
    }

    /// Whether a message is for this bot: every direct message, and in a group one that mentions
    /// it (any mention while the bot's own id is not known yet).
    fn addressed_to_bot(&self, msg: &FeishuInboundMessage) -> bool {
        if msg.chat_type.trim().is_empty() || msg.chat_type == "p2p" {
            return true;
        }
        let bot = self.runtime.read().bot_identity.bot_open_id.clone().unwrap_or_default();
        if bot.trim().is_empty() {
            return !msg.mentions.is_empty();
        }
        msg.mentions.iter().any(|m| m.trim() == bot.trim())
    }

    /// A text reply from an inbound handler.
    async fn reply_text(&self, cfg: &FeishuConfigDto, message_id: &str, text: &str, in_thread: bool) {
        #[cfg(test)]
        self.sent_replies
            .lock()
            .push((message_id.to_string(), text.to_string()));
        let _ = self.messenger().reply_text(cfg, message_id, text, in_thread).await;
    }

    /// The message's images, downloaded into the media directory: their paths (files and the
    /// media of quoted messages: `bridge::media`).
    #[allow(dead_code)]
    pub(crate) async fn download_message_images(&self, _cfg: &FeishuConfigDto, msg: &FeishuInboundMessage) -> Vec<String> {
        let images_only = FeishuInboundMessage { file_attachments: Vec::new(), ..msg.clone() };
        self.download_direct_media(&images_only).await.direct_paths
    }

    /// A prompt typed into the block's agent (`agent_input::deliver_prompt`). Codex and TRAE (not
    /// on the hosted app-server, which `reply_through_app_server` reaches) get it through their own
    /// queue; otherwise it is typed, and Enter follows once it shows. Text and Enter in one write
    /// is a paste to most agents' terminal UIs: Codex and TRAE (three characters or more in one
    /// read), Cursor CLI (any chunk longer than one character, `\r` turned into `\n`) and
    /// probably Claude Code keep the prompt in their input with a new line under it.
    pub(crate) async fn type_prompt(&self, block_id: &str, text: &str) -> Result<()> {
        let bridge = Arc::clone(&self.bridge);
        let (bid, text) = (block_id.to_string(), text.to_string());
        let res = tokio::task::spawn_blocking(move || match bridge.get_block(&bid) {
            Some(block) => crate::agent_input::deliver_prompt(bridge.as_ref(), &block, &text).map(|_| ()),
            None => anyhow::bail!("block not found: {bid}"),
        })
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?;
        if res.is_ok() {
            self.note_schedule_user_interaction(block_id);
        }
        res
    }

    /// Sends a topic reply to the block's thread on the server's app-server. False when the block's
    /// CLI does not run there (the caller types the reply), or the app-server refused the prompt.
    async fn reply_through_app_server(self: &Arc<Self>, cfg: &FeishuConfigDto, msg: &FeishuInboundMessage, block_id: &str, text: &str) -> bool {
        use crate::bridge::app_server_reply::{classify, AppServerReply};
        let Some(thread) = self.bridge.app_server_thread(block_id) else { return false };
        let pending = thread.get("pending_requests").and_then(|p| p.get(0)).cloned();
        let reply = classify(text, pending.as_ref());
        let bridge = Arc::clone(&self.bridge);
        let bid = block_id.to_string();
        let (answered, prompted) = match tokio::task::spawn_blocking(move || -> Result<(bool, Option<String>)> {
            match reply {
                AppServerReply::Respond(params) => {
                    bridge.app_server_respond(&bid, &params)?;
                    Ok((true, None))
                }
                AppServerReply::DeclineThenPrompt(text) => {
                    let id = pending.as_ref().and_then(|p| p.get("id")).cloned().unwrap_or(Value::Null);
                    bridge.app_server_respond(&bid, &serde_json::json!({ "request_id": id, "decision": "decline" }))?;
                    bridge.app_server_prompt(&bid, &text)?;
                    Ok((true, Some(text)))
                }
                AppServerReply::Prompt(text) => {
                    bridge.app_server_prompt(&bid, &text)?;
                    Ok((false, Some(text)))
                }
            }
        })
        .await
        {
            Ok(Ok(done)) => done,
            Ok(Err(err)) => {
                warn!(error = %err, block_id, "app-server reply failed; typing it");
                return false;
            }
            Err(_) => return false,
        };
        let _ = self.messenger().add_reaction(cfg, &msg.message_id, "Typing").await;
        if answered || prompted.is_some() {
            self.note_schedule_user_interaction(block_id);
        }
        if let Some(prompt) = prompted {
            self.note_prompt_delivered_to_topic(block_id, &prompt, Some(&msg.sender_open_id)).await;
        } else if answered {
            self.refresh_single_card(block_id).await;
        }
        true
    }

    /// A message the server handles itself (see `ServerHandles`). Without the app it can type a
    /// reply into a topic it knows, run its own slash commands and start a terminal of its own
    /// (`/launch`, `/new`); everything else is answered, never dropped in silence.
    async fn handle_inbound_message(self: &Arc<Self>, msg: FeishuInboundMessage, reason: ServerHandles) {
        // Another bot's message is not a prompt.
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return;
        }
        let routed = self.route_for_message(&msg);
        // A group message for someone else (the bot may see every message of a group).
        if routed.is_none() && !self.addressed_to_bot(&msg) {
            return;
        }
        let cfg = self.get_config();
        // Its images, files and voice messages, and those of a message it quotes
        // (`bridge::media`); when none could be downloaded the error card was posted.
        let Some(combined_text) = self.topic_prompt_with_media(&msg, &msg.text, routed.as_deref()).await else {
            return;
        };
        let text = combined_text.trim();
        if text.is_empty() {
            // A sticker, a forwarded card...: nothing the server can type.
            let note = match reason {
                ServerHandles::OwnTopic => "这条消息没有发送：这个终端只能收文字、图片、文件和语音。",
                ServerHandles::AppNotRunning => {
                    "这条消息没有发送：Fugue 未运行，fugue-server 自己只能收文字、图片、文件和语音（转发的消息要由 Fugue 处理）。打开 Fugue 后再发一次。"
                }
                ServerHandles::AppNotResponding => "这条消息没有发送：Fugue 没有响应。稍后再发一次。",
            };
            self.reply_text(&cfg, &msg.message_id, note, true).await;
            return;
        }

        if let Some(cmd) = parse_slash_command(text) {
            self.handle_slash_command(&cfg, &msg, cmd).await;
            return;
        }

        if let Some(block_id) = routed {
            // A Codex/TRAE on the server's app-server: the prompt or the answer goes to the
            // app-server for its thread (the CLI shows it live), not into the terminal.
            if self.reply_through_app_server(&cfg, &msg, &block_id, text).await {
                return;
            }
            // If Cursor CLI is showing its AskQuestion picker, translate the Feishu text reply
            // ("1", "1,3", "跳过", or freeform text) into exact picker keystrokes.
            let vp = self
                .bridge
                .capture_viewport(&block_id, false)
                .unwrap_or_default();
            if let Some(cursor_q) = dual_track::cursor_pending_question_on_screen(&vp) {
                let chunks = dual_track::cursor_text_reply_key_chunks(text, &cursor_q);
                if !chunks.is_empty() {
                    if let Err(err) = self.type_picker_answer(&block_id, chunks, SubmitTiming::for_text(text)).await {
                        self.reply_text(&cfg, &msg.message_id, &format!("发送失败: {err}"), true).await;
                        return;
                    }
                    let _ = self.messenger().add_reaction(&cfg, &msg.message_id, "Typing").await;
                    self.refresh_single_card(&block_id).await;
                    return;
                }
            }
            // Claude Code's AskUserQuestion picker: "2", "1,3" (multi-select) or text of the
            // user's own, as picker keys. Typed as a prompt it would not answer it.
            if let Some(block) = self.bridge.get_block(&block_id) {
                let pending = extract_dual_track(&block, &vp).pending_question;
                let claude_q = pending
                    .filter(|p| p.picker_kind.as_deref().map_or(true, |k| k == "claude"))
                    .and_then(|p| p.questions.into_iter().next());
                if let Some(q) = claude_q {
                    let cursor = dual_track::claude_picker_cursor_row(&vp, &dual_track::claude_question_key(&q.question));
                    if let Some(cursor) = cursor {
                        let chunks = dual_track::claude_text_reply_key_chunks(text, &q, cursor);
                        if !chunks.is_empty() {
                            self.type_claude_answer(&block_id, chunks).await;
                            let _ = self.messenger().add_reaction(&cfg, &msg.message_id, "Typing").await;
                            self.refresh_single_card(&block_id).await;
                            return;
                        }
                    }
                }
            }
            if let Err(err) = self.type_prompt(&block_id, text).await {
                self.reply_text(&cfg, &msg.message_id, &format!("发送失败: {err}"), true)
                    .await;
                return;
            }
            let _ = self.messenger().add_reaction(&cfg, &msg.message_id, "Typing").await;
            // The topic's stream: the last turn's card sealed, the prompt pending on a fresh card.
            self.note_prompt_delivered_to_topic(&block_id, text, Some(&msg.sender_open_id)).await;
            // The app streams its topics: without it the reply is typed but its output does not
            // come back here. Said once per topic until the app is back.
            let apps_topic = reason == ServerHandles::AppNotRunning
                && self.own_topic_for_message(&msg).is_none();
            if apps_topic && self.absent_app_notices.lock().insert(block_id) {
                self.reply_text(
                    &cfg,
                    &msg.message_id,
                    "已输入终端。Fugue 未运行，终端的输出不会同步到这个话题；打开 Fugue 后恢复同步。",
                    true,
                )
                .await;
            }
            return;
        }

        // Never type a message into a terminal it was not sent to.
        let note = if is_thread_reply(&msg) {
            match reason {
                ServerHandles::AppNotResponding => "这条消息没有发送：Fugue 没有响应。稍后再发一次。",
                _ => {
                    "这条消息没有发送：Fugue 未运行，这个话题的终端现在收不到消息（会话也可能已经关闭）。打开 Fugue 后再发一次。"
                }
            }
        } else {
            match reason {
                ServerHandles::AppNotResponding => "Fugue 没有响应，这条消息没有处理。稍后再发一次。",
                _ => {
                    "Fugue 未运行，这条消息没有处理：新开会话、图片和文件、群绑定、定时任务都要由 Fugue 处理。打开 Fugue 后再发一次；也可以发送 /launch，直接在 fugue-server 上启动一个终端。"
                }
            }
        };
        self.reply_text(&cfg, &msg.message_id, note, true).await;
    }

    async fn handle_slash_command(
        self: &Arc<Self>,
        cfg: &FeishuConfigDto,
        msg: &FeishuInboundMessage,
        cmd: FeishuSlashCommand,
    ) {
        match cmd {
            FeishuSlashCommand::Help => {
                let help = "Fugue Server 飞书命令：\n/sessions - 查看所有在线终端\n/launch - 打开 Agent 启动面板\n/new [目录或命令] - 新建后台终端并绑定\n/web [block_id] - 获取网页终端链接\n/stop [block_id] - 发送 Ctrl+C\n/status [block_id] - 查看终端当前输出";
                self.reply_text(cfg, &msg.message_id, help, false).await;
            }
            FeishuSlashCommand::Launch => {
                let _ = self.present_launcher(msg, String::new(), None).await;
            }
            FeishuSlashCommand::Sessions => {
                let sessions = self.bridge.list_sessions();
                if sessions.is_empty() {
                    self.reply_text(cfg, &msg.message_id, "当前没有运行中的终端会话。", false)
                        .await;
                    return;
                }
                let mut lines = Vec::new();
                for s in sessions {
                    lines.push(format!("• {} ({})", s.label, s.session_id));
                    for w in s.windows {
                        for b in w.blocks {
                            lines.push(format!("  - [{}] {} ({})", b.block_id, b.title, b.cwd));
                        }
                    }
                }
                self.reply_text(cfg, &msg.message_id, &lines.join("\n"), false)
                    .await;
            }
            FeishuSlashCommand::New { cwd, command } => {
                let argv = command.map(|c| shell_command_argv(&c));
                match self.bridge.create_block(None, cwd.as_deref(), argv, None) {
                    Ok(block) => {
                        // The topic's root card in the message's thread; the sync streams the rest.
                        self.open_topic_in_thread(&block, &msg.message_id, &msg.chat_id, Some(&msg.chat_type))
                            .await;
                    }
                    Err(err) => {
                        self.reply_text(cfg, &msg.message_id, &format!("创建失败: {err}"), false)
                            .await;
                    }
                }
            }
            FeishuSlashCommand::Stop { block_id } => {
                let Some(bid) = self.resolve_block_id(block_id.as_deref(), msg) else {
                    self.reply_no_target(cfg, msg).await;
                    return;
                };
                {
                    let _ = interrupt::interrupt(Arc::clone(&self.bridge), &bid, b"\x03");
                    self.reply_text(cfg, &msg.message_id, &format!("已向 {bid} 发送 Ctrl+C"), true)
                        .await;
                }
            }
            FeishuSlashCommand::Web { block_id } => {
                let Some(bid) = self.resolve_block_id(block_id.as_deref(), msg) else {
                    self.reply_no_target(cfg, msg).await;
                    return;
                };
                {
                    // The owner's own `/web` may open the rest of the workspace from the page.
                    let owner = {
                        let owner_id = cfg.owner_open_id.trim();
                        !owner_id.is_empty() && owner_id == msg.sender_open_id.trim()
                    };
                    match self.create_web_link(&bid, true, owner, "http://127.0.0.1") {
                        Ok(link) => {
                            self.reply_text(
                                    cfg,
                                    &msg.message_id,
                                    &format!("网页终端链接（15 分钟内打开有效）：\n{}", link.url),
                                    true,
                                )
                                .await;
                        }
                        Err(err) => {
                            self.reply_text(cfg, &msg.message_id, &format!("生成链接失败: {err}"), true)
                                .await;
                        }
                    }
                }
            }
            FeishuSlashCommand::Status { block_id } => {
                let Some(bid) = self.resolve_block_id(block_id.as_deref(), msg) else {
                    self.reply_no_target(cfg, msg).await;
                    return;
                };
                {
                    if let Some(block) = self.bridge.get_block(&bid) {
                        let vp = self
                            .bridge
                            .capture_viewport(&bid, true)
                            .unwrap_or_default();
                        let dt = extract_dual_track(&block, &vp);
                        let web_link = self.create_web_link(&bid, true, false, "http://127.0.0.1").ok();
                        let card = build_streaming_card_with_options(
                            &block,
                            &dt,
                            CardViewOptions::from_config(cfg),
                            web_link.as_ref().map(|l| l.url.as_str()),
                        );
                        let _ = self.messenger().reply_card_in_thread(cfg, &msg.message_id, &card).await;
                    }
                }
            }
        }
    }

    async fn handle_card_action(&self, action: FeishuInboundCardAction) -> Option<Value> {
        let cfg = self.get_config();
        if action.action == "launch_agent" {
            let agent = action
                .value
                .get("agent")
                .and_then(|v| v.as_str())
                .unwrap_or("shell");
            let cwd = action
                .value
                .get("cwd")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty());
            let command = match agent {
                "claude" => Some(shell_command_argv("claude")),
                "codex" => Some(shell_command_argv("codex")),
                "traex" => Some(shell_command_argv("traex")),
                "agy" => Some(shell_command_argv("agy")),
                "cursor" => Some(shell_command_argv("cursor-agent")),
                _ => None,
            };
            match self
                .bridge
                .create_block(None, cwd, command, Some(agent.to_string()))
            {
                Ok(block) => {
                    if !action.open_message_id.is_empty() {
                        let chat_id = action.open_chat_id.clone().unwrap_or_default();
                        self.open_topic_in_thread(&block, &action.open_message_id, &chat_id, None).await;
                    }
                    return Some(json!({
                        "toast": { "type": "success", "content": format!("已启动 {agent}") }
                    }));
                }
                Err(err) => {
                    return Some(json!({
                        "toast": { "type": "error", "content": format!("启动失败: {err}") }
                    }));
                }
            }
        }

        // The block the button names, else the one behind the card's topic; never another.
        let bid = match action.block_id.as_deref().map(str::trim).filter(|b| !b.is_empty()) {
            Some(explicit) => Some(explicit.to_string()),
            None => self.route_for_message_ids(&[Some(action.open_message_id.as_str())]),
        }
        .filter(|b| self.bridge.get_block(b).is_some())?;
        match action.action.as_str() {
            "stop" => {
                let _ = interrupt::interrupt(Arc::clone(&self.bridge), &bid, b"\x03");
                Some(json!({ "toast": { "type": "info", "content": "已发送 Ctrl+C" } }))
            }
            "refresh" => {
                self.refresh_single_card(&bid).await;
                Some(json!({ "toast": { "type": "success", "content": "已刷新" } }))
            }
            "toggle_thinking" => {
                self.topics.write().update_binding(&bid, |b| {
                    let mut opts = b.card_view_options.unwrap_or_else(|| CardViewOptions::from_config(&cfg));
                    opts.show_thinking = !opts.show_thinking;
                    b.card_view_options = Some(opts);
                });
                self.save_topics();
                self.refresh_single_card(&bid).await;
                Some(json!({ "toast": { "type": "info", "content": "已切换思考过程显示" } }))
            }
            "toggle_tools" => {
                self.topics.write().update_binding(&bid, |b| {
                    let mut opts = b.card_view_options.unwrap_or_else(|| CardViewOptions::from_config(&cfg));
                    opts.show_tools = !opts.show_tools;
                    b.card_view_options = Some(opts);
                });
                self.save_topics();
                self.refresh_single_card(&bid).await;
                Some(json!({ "toast": { "type": "info", "content": "已切换工具面板显示" } }))
            }
            "answer_question" => {
                let opt_str = action
                    .value
                    .get("option_index")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let vp = self
                    .bridge
                    .capture_viewport(&bid, false)
                    .unwrap_or_default();
                let live_cursor = dual_track::cursor_pending_question_on_screen(&vp);
                let picker_kind = action.value.get("picker_kind").and_then(|v| v.as_str()).unwrap_or("claude");
                if live_cursor.is_none() && picker_kind == "claude" && opt_str != "skip" {
                    return Some(self.answer_claude_question_from_card(&bid, &action.value, opt_str, &vp).await);
                }
                let (option_count, allow_multiple, highlighted) = if let Some(ref q) = live_cursor {
                    let first = q.questions.first();
                    (
                        first.map(|f| f.options.len()).unwrap_or(0),
                        first.map(|f| f.multi_select).unwrap_or(false),
                        q.highlighted_option.unwrap_or(0),
                    )
                } else {
                    (
                        action
                            .value
                            .get("option_count")
                            .and_then(|v| v.as_str())
                            .and_then(|s| s.parse::<usize>().ok())
                            .unwrap_or(0),
                        action
                            .value
                            .get("multi_select")
                            .and_then(|v| v.as_str())
                            .is_some_and(|s| s == "1" || s == "true"),
                        action
                            .value
                            .get("highlighted_option")
                            .and_then(|v| v.as_str())
                            .and_then(|s| s.parse::<usize>().ok())
                            .unwrap_or(0),
                    )
                };
                let chunks = if opt_str == "skip" {
                    dual_track::cursor_picker_key_chunks(&[], None, option_count, allow_multiple, highlighted, true)
                } else if let Ok(idx) = opt_str.parse::<usize>() {
                    dual_track::cursor_picker_key_chunks(&[idx], None, option_count, allow_multiple, highlighted, false)
                } else {
                    Vec::new()
                };
                if chunks.is_empty() {
                    return Some(json!({ "toast": { "type": "warning", "content": "选项无效或已过期" } }));
                }
                for chunk in chunks {
                    let _ = self.bridge.write_block(&bid, &chunk);
                    tokio::time::sleep(Duration::from_millis(75)).await;
                }
                self.refresh_single_card(&bid).await;
                let msg = if opt_str == "skip" { "已跳过提问" } else { "已提交回答" };
                Some(json!({ "toast": { "type": "success", "content": msg } }))
            }
            _ => None,
        }
    }

    /// A card button for an option of the question Claude Code asks (AskUserQuestion): the
    /// keys go in only while its picker shows that question, and a review that follows is
    /// confirmed. A multi-select question gets the option ticked and submitted (Enter on an
    /// option there would only tick it and leave the picker waiting).
    async fn answer_claude_question_from_card(&self, bid: &str, value: &Value, opt_str: &str, vp: &str) -> Value {
        let text = |key: &str| value.get(key).and_then(|v| v.as_str()).unwrap_or("");
        let option_count = text("option_count").parse::<usize>().unwrap_or(0);
        let multi_select = matches!(text("multi_select"), "1" | "true");
        let Some(cursor) = dual_track::claude_picker_cursor_row(vp, text("question_key")) else {
            return json!({ "toast": { "type": "warning", "content": "终端里没有停在这个问题上，请在终端里回答" } });
        };
        let chunks = match opt_str.parse::<usize>() {
            Ok(idx) => dual_track::claude_picker_key_chunks(&[idx], None, option_count, multi_select, cursor),
            Err(_) => Vec::new(),
        };
        if chunks.is_empty() {
            return json!({ "toast": { "type": "warning", "content": "选项无效或已过期" } });
        }
        self.type_claude_answer(bid, chunks).await;
        self.refresh_single_card(bid).await;
        json!({ "toast": { "type": "success", "content": "已提交回答" } })
    }

    /// The keys of a picker answer, 75 ms apart; text of the user's own goes in with its Enter once
    /// the picker's field shows it (`agent_input::type_picker_keys`), at the latest at `timing`'s
    /// deadline.
    pub(crate) async fn type_picker_answer(&self, bid: &str, chunks: Vec<Vec<u8>>, timing: SubmitTiming) -> Result<()> {
        let bridge = Arc::clone(&self.bridge);
        let bid = bid.to_string();
        tokio::task::spawn_blocking(move || {
            crate::agent_input::type_picker_keys(bridge.as_ref(), &bid, &chunks, &timing, |_| Duration::from_millis(75))
        })
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?
    }

    /// Types the keys of an answer into Claude Code's picker, then confirms its review if one shows.
    /// Called from card callbacks too, which answer within Feishu's 3 s: text of the user's own
    /// waits for the picker's field at most [`CARD_SUBMIT_DEADLINE`].
    async fn type_claude_answer(&self, bid: &str, chunks: Vec<Vec<u8>>) {
        let timing = SubmitTiming { deadline: CARD_SUBMIT_DEADLINE, ..SubmitTiming::for_text("") };
        let _ = self.type_picker_answer(bid, chunks, timing).await;
        // Short: a card callback answers within Feishu's 3 s.
        for _ in 0..4 {
            tokio::time::sleep(Duration::from_millis(150)).await;
            let screen = self.bridge.capture_viewport(bid, false).unwrap_or_default();
            if dual_track::claude_review_on_screen(&screen) {
                let _ = self.bridge.write_block(bid, b"\r");
                break;
            }
        }
    }

    /// `/stop`, `/web` and `/status` found no terminal to act on.
    async fn reply_no_target(&self, cfg: &FeishuConfigDto, msg: &FeishuInboundMessage) {
        self.reply_text(
            cfg,
            &msg.message_id,
            "没有找到要操作的终端：在会话的话题里发送这个命令，或在命令后写上 block id（/sessions 可以列出）。",
            true,
        )
        .await;
    }

    /// The terminal a command names, else the one behind the topic it was sent in. Never some
    /// other terminal: a command sent outside a topic must name its block.
    fn resolve_block_id(&self, explicit: Option<&str>, msg: &FeishuInboundMessage) -> Option<String> {
        if let Some(b) = explicit {
            if self.bridge.get_block(b).is_some() {
                return Some(b.to_string());
            }
            return None;
        }
        self.route_for_message(msg)
            .filter(|b| self.bridge.get_block(b).is_some())
    }

    /// Syncs the block's topic now (a button, an answer typed into its picker).
    async fn refresh_single_card(&self, block_id: &str) {
        self.sync_block_now(block_id).await;
    }
}

/// How long the server waits for the app to claim a message before it handles it itself.
const MESSAGE_CLAIM_TIMEOUT: Duration = Duration::from_secs(4);
/// Feishu wants a card action answered within 3 s: the app has this long to claim it...
const CARD_CLAIM_TIMEOUT: Duration = Duration::from_millis(1500);
/// ...and this long from its arrival to answer it (as the app's own connection allowed).
const CARD_ANSWER_BUDGET: Duration = Duration::from_millis(2600);

/// Why the server, and not the app, handles a message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ServerHandles {
    /// A reply in one of the server's own topics (`/new`, its launcher): the app does not know it.
    OwnTopic,
    /// No app takes the inbound events: Fugue is not running (or not on this server).
    AppNotRunning,
    /// The app was offered the message and did not take it in time.
    AppNotResponding,
}

/// A button on one of the server's own cards (its launcher, its streaming cards) names an
/// `action`; the app's cards name an `op`, and go to the app.
fn is_server_card_action(action: &FeishuInboundCardAction) -> bool {
    action.value.get("op").is_none() && !action.action.trim().is_empty()
}

/// The bridge writes in the language the app last sent with its settings.
fn apply_language(cfg: &FeishuConfigDto) {
    if let Some(language) = cfg.language.as_deref().and_then(i18n::Language::parse) {
        i18n::set_language(language);
    }
}

fn toast(kind: &str, content: &str) -> Value {
    json!({ "toast": { "type": kind, "content": content } })
}

/// A reply inside a topic (or to a message), as opposed to a new top-level message.
fn is_thread_reply(msg: &FeishuInboundMessage) -> bool {
    [msg.root_id.as_deref(), msg.parent_id.as_deref()]
        .into_iter()
        .flatten()
        .any(|id| !id.trim().is_empty())
}

fn shell_command_argv(cmd: &str) -> Vec<String> {
    if cfg!(windows) {
        let comspec = std::env::var("COMSPEC").unwrap_or_else(|_| "cmd.exe".to_string());
        vec![comspec, "/C".to_string(), cmd.to_string()]
    } else {
        vec!["/bin/sh".to_string(), "-lc".to_string(), cmd.to_string()]
    }
}

#[cfg(test)]
mod routing_tests {
    //! Which terminal a Feishu message is typed into. The 2026-12-07 incident: a reply in the
    //! 设计 topic (a topic the Mac app streams) reached fugue-server, which did not know the
    //! topic and typed it into the first terminal it had, the SHOP tab's Claude.
    use super::*;
    use fugue_protocol::{LayoutNode, WindowSnapshot};

    const SHOP: &str = "block:3817AAD7-A128-471C-8BA9-D36FAF1EC2E3";
    const DESIGN: &str = "block:18A73DD7-66C5-4FB3-8620-6715D1154955";
    const DESIGN_ROOT: &str = "om_design_root";
    const DESIGN_CARD: &str = "om_design_card";

    struct Bridge {
        blocks: Vec<BlockSnapshot>,
        writes: Mutex<Vec<(String, String)>>,
    }

    fn block(id: &str, session: &str) -> BlockSnapshot {
        BlockSnapshot {
            block_id: id.to_string(),
            window_id: format!("window:{session}"),
            session_id: format!("session:{session}"),
            title: session.to_string(),
            label: None,
            program_name: "claude".to_string(),
            cwd: "/tmp".to_string(),
            cols: 80,
            rows: 24,
            cell_width: 8,
            cell_height: 16,
            pid: 1,
            foreground_group: 1,
            starting: false,
            exited: None,
            output_seq: 0,
            statuses: Default::default(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        }
    }

    impl ServerBridge for Bridge {
        fn list_sessions(&self) -> Vec<SessionSnapshot> {
            // The order fugue-server restored the tabs in: SHOP first.
            self.blocks
                .iter()
                .map(|b| SessionSnapshot {
                    session_id: b.session_id.clone(),
                    label: b.title.clone(),
                    cwd: b.cwd.clone(),
                    active_window_id: Some(b.window_id.clone()),
                    revision: 0,
                    windows: vec![WindowSnapshot {
                        window_id: b.window_id.clone(),
                        session_id: b.session_id.clone(),
                        label: String::new(),
                        focused_block_id: b.block_id.clone(),
                        layout: LayoutNode::Terminal { block_id: b.block_id.clone() },
                        floating: Vec::new(),
                        zoomed_block_id: None,
                        blocks: vec![b.clone()],
                        activity: None,
                        muted: false,
                        recent_focus: Vec::new(),
                    }],
                })
                .collect()
        }
        fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
            self.blocks.iter().find(|b| b.block_id == block_id).cloned()
        }
        fn create_block(
            &self,
            _session_id: Option<&str>,
            _cwd: Option<&str>,
            _command: Option<Vec<String>>,
            _label: Option<String>,
        ) -> Result<BlockSnapshot> {
            Err(anyhow!("no new terminals in these tests"))
        }
        fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()> {
            self.writes
                .lock()
                .push((block_id.to_string(), String::from_utf8_lossy(data).into_owned()));
            Ok(())
        }
        fn resize_block(&self, _block_id: &str, _cols: u16, _rows: u16) -> Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _block_id: &str, _trim: bool) -> Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, block_id: &str, _trim: bool) -> Result<String> {
            // The terminal shows what was typed into it, at once (`agent_input` waits for it).
            Ok(self.writes.lock().iter().filter(|(b, _)| b == block_id).map(|(_, d)| d.as_str()).collect())
        }
        fn capture_vt(&self, _block_id: &str) -> Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _block_id: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
            Err(anyhow!("no output in these tests"))
        }
    }

    /// A service with no Feishu credentials (so it calls no Feishu API) over the two tabs.
    fn service() -> (Arc<FeishuService>, Arc<Bridge>, PathBuf) {
        let dir = std::env::temp_dir().join(format!("fugue-feishu-routing-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let bridge = Arc::new(Bridge {
            blocks: vec![block(SHOP, "SHOP"), block(DESIGN, "设计")],
            writes: Mutex::new(Vec::new()),
        });
        let svc = FeishuService::new(dir.clone(), bridge.clone() as Arc<dyn ServerBridge>);
        (svc, bridge, dir)
    }

    fn effects_routes() -> Vec<FeishuTopicRouteDto> {
        vec![FeishuTopicRouteDto {
            block_id: DESIGN.to_string(),
            message_ids: vec![DESIGN_ROOT.to_string(), DESIGN_CARD.to_string()],
        }]
    }

    fn message(event_id: &str, message_id: &str, root: Option<&str>, parent: Option<&str>) -> FeishuInboundEvent {
        FeishuInboundEvent::Message(FeishuInboundMessage {
            event_id: event_id.to_string(),
            message_id: message_id.to_string(),
            root_id: root.map(String::from),
            parent_id: parent.map(String::from),
            chat_id: "oc_p2p".to_string(),
            chat_type: "p2p".to_string(),
            sender_open_id: "ou_owner".to_string(),
            sender_type: "user".to_string(),
            message_type: "text".to_string(),
            text: "开始实现一版吧".to_string(),
            image_keys: Vec::new(),
            mentions: Vec::new(),
            ..Default::default()
        })
    }

    fn writes(bridge: &Bridge) -> Vec<(String, String)> {
        bridge.writes.lock().clone()
    }

    #[tokio::test]
    async fn a_reply_in_the_apps_topic_goes_to_that_topics_terminal() {
        let (svc, bridge, dir) = service();
        assert_eq!(svc.set_topic_routes(effects_routes()), 2);

        svc.handle_inbound_event(message("ev1", "om_reply", Some(DESIGN_ROOT), Some(DESIGN_ROOT)), Value::Null)
            .await;

        // The text, then Enter once the terminal shows it (`agent_input`).
        assert_eq!(writes(&bridge), vec![(DESIGN.to_string(), "开始实现一版吧".to_string()), (DESIGN.to_string(), "\r".to_string())]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_reply_to_one_of_the_topics_cards_goes_to_that_topics_terminal() {
        let (svc, bridge, dir) = service();
        svc.set_topic_routes(effects_routes());

        svc.handle_inbound_event(message("ev1", "om_reply", Some("om_other"), Some(DESIGN_CARD)), Value::Null)
            .await;

        assert_eq!(writes(&bridge).len(), 2, "the text and its Enter");
        assert_eq!(writes(&bridge)[0].0, DESIGN);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_reply_in_a_topic_the_server_does_not_know_is_typed_nowhere() {
        // Before the fix this reply went into the first terminal, the SHOP tab.
        let (svc, bridge, dir) = service();

        svc.handle_inbound_event(message("ev1", "om_reply", Some(DESIGN_ROOT), Some(DESIGN_ROOT)), Value::Null)
            .await;

        assert!(writes(&bridge).is_empty(), "typed into {:?}", writes(&bridge));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_top_level_message_is_typed_nowhere() {
        let (svc, bridge, dir) = service();
        svc.set_topic_routes(effects_routes());
        // A topic of the server's own whose card id is unknown once matched every top-level
        // message (`None == None`).
        {
            let mut b = crate::bridge::topics::TopicBinding::new(SHOP, "om_shop_root".to_string(), chrono::Utc::now());
            b.card_message_id = None;
            b.session_id = "session:SHOP".to_string();
            svc.topics.write().set_binding(b);
        }

        svc.handle_inbound_event(message("ev1", "om_top", None, None), Value::Null).await;

        assert!(writes(&bridge).is_empty(), "typed into {:?}", writes(&bridge));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_message_delivered_twice_is_typed_once() {
        let (svc, bridge, dir) = service();
        svc.set_topic_routes(effects_routes());

        let event = message("ev1", "om_reply", Some(DESIGN_ROOT), Some(DESIGN_ROOT));
        svc.handle_inbound_event(event.clone(), Value::Null).await;
        svc.handle_inbound_event(event, Value::Null).await;
        // Redelivered under another event id.
        svc.handle_inbound_event(message("ev2", "om_reply", Some(DESIGN_ROOT), Some(DESIGN_ROOT)), Value::Null)
            .await;

        assert_eq!(writes(&bridge).len(), 2, "the text and its Enter, once");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn new_routes_replace_the_old_ones() {
        let (svc, bridge, dir) = service();
        svc.set_topic_routes(effects_routes());
        // The tab closed: the app sends its topics without it.
        assert_eq!(svc.set_topic_routes(Vec::new()), 0);
        assert_eq!(svc.status().topic_route_count, 0);

        svc.handle_inbound_event(message("ev1", "om_reply", Some(DESIGN_ROOT), Some(DESIGN_ROOT)), Value::Null)
            .await;

        assert!(writes(&bridge).is_empty());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_card_button_without_a_block_acts_on_its_own_topic_only() {
        let (svc, bridge, dir) = service();
        let stop = |message_id: &str| {
            FeishuInboundEvent::CardAction(FeishuInboundCardAction {
                event_id: String::new(),
                operator_open_id: String::new(),
                open_message_id: message_id.to_string(),
                open_chat_id: None,
                action: "stop".to_string(),
                block_id: None,
                value: json!({}),
                ..Default::default()
            })
        };

        svc.handle_inbound_event(stop(DESIGN_CARD), Value::Null).await;
        assert!(writes(&bridge).is_empty(), "stopped {:?}", writes(&bridge));

        svc.set_topic_routes(effects_routes());
        svc.handle_inbound_event(stop(DESIGN_CARD), Value::Null).await;
        assert_eq!(writes(&bridge), vec![(DESIGN.to_string(), "\u{3}".to_string())]);
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[cfg(test)]
mod forwarding_tests {
    //! While the Mac app is connected it handles the inbound Feishu events (its launcher, slash
    //! commands, images and files, group bindings, collaborators); fugue-server handles only its
    //! own topics and cards, and the events no app took. Exactly one of them handles each.
    use super::*;
    use crate::app_inbound::INBOUND_EVENT;
    use fugue_protocol::{FrameKind, LayoutNode, WindowSnapshot};

    const SHOP: &str = "block:3817AAD7-A128-471C-8BA9-D36FAF1EC2E3";
    const DESIGN: &str = "block:18A73DD7-66C5-4FB3-8620-6715D1154955";
    const DESIGN_ROOT: &str = "om_x100b4a7b1c0a3c2c0e4b5f3a1d2e9c8a";
    const DESIGN_CARD: &str = "om_x100b4a7b1c0b8d4c0e2a6c5e9b1f4d7e";
    const SERVER_ROOT: &str = "om_x100b4a7b2d1e5f6a0c3b8e7d2a9f1c4b";
    const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
    const BOT: &str = "ou_bot_fugue";
    const APP_SUB: u64 = 41;

    struct Bridge {
        blocks: Vec<BlockSnapshot>,
        writes: Mutex<Vec<(String, String)>>,
    }

    fn block(id: &str, session: &str) -> BlockSnapshot {
        BlockSnapshot {
            block_id: id.to_string(),
            window_id: format!("window:{session}"),
            session_id: format!("session:{session}"),
            title: session.to_string(),
            label: None,
            program_name: "claude".to_string(),
            cwd: "/tmp".to_string(),
            cols: 80,
            rows: 24,
            cell_width: 8,
            cell_height: 16,
            pid: 1,
            foreground_group: 1,
            starting: false,
            exited: None,
            output_seq: 0,
            statuses: Default::default(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        }
    }

    impl ServerBridge for Bridge {
        fn list_sessions(&self) -> Vec<SessionSnapshot> {
            self.blocks
                .iter()
                .map(|b| SessionSnapshot {
                    session_id: b.session_id.clone(),
                    label: b.title.clone(),
                    cwd: b.cwd.clone(),
                    active_window_id: Some(b.window_id.clone()),
                    revision: 0,
                    windows: vec![WindowSnapshot {
                        window_id: b.window_id.clone(),
                        session_id: b.session_id.clone(),
                        label: String::new(),
                        focused_block_id: b.block_id.clone(),
                        layout: LayoutNode::Terminal { block_id: b.block_id.clone() },
                        floating: Vec::new(),
                        zoomed_block_id: None,
                        blocks: vec![b.clone()],
                        activity: None,
                        muted: false,
                        recent_focus: Vec::new(),
                    }],
                })
                .collect()
        }
        fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
            self.blocks.iter().find(|b| b.block_id == block_id).cloned()
        }
        fn create_block(
            &self,
            _session_id: Option<&str>,
            _cwd: Option<&str>,
            _command: Option<Vec<String>>,
            _label: Option<String>,
        ) -> Result<BlockSnapshot> {
            Err(anyhow!("no new terminals in these tests"))
        }
        fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()> {
            self.writes
                .lock()
                .push((block_id.to_string(), String::from_utf8_lossy(data).into_owned()));
            Ok(())
        }
        fn resize_block(&self, _block_id: &str, _cols: u16, _rows: u16) -> Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _block_id: &str, _trim: bool) -> Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, block_id: &str, _trim: bool) -> Result<String> {
            // The terminal shows what was typed into it, at once (`agent_input` waits for it).
            Ok(self.writes.lock().iter().filter(|(b, _)| b == block_id).map(|(_, d)| d.as_str()).collect())
        }
        fn capture_vt(&self, _block_id: &str) -> Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _block_id: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
            Err(anyhow!("no output in these tests"))
        }
    }

    struct Fixture {
        svc: Arc<FeishuService>,
        bridge: Arc<Bridge>,
        dir: PathBuf,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    impl Fixture {
        fn writes(&self) -> Vec<(String, String)> {
            self.bridge.writes.lock().clone()
        }
        fn replies(&self) -> Vec<String> {
            self.svc.sent_replies.lock().iter().map(|(_, t)| t.clone()).collect()
        }
        /// A Mac app that takes the inbound events; returns what it is offered.
        fn connect_app(&self) -> mpsc::Receiver<Frame> {
            let (tx, rx) = mpsc::channel(16);
            self.svc.subscribe_app_inbound(APP_SUB, tx);
            rx
        }
    }

    /// A service without Feishu credentials (it calls no Feishu API) over two tabs, the app's
    /// 设计 topic routed, and one topic of the server's own (SHOP, started with `/new`).
    fn fixture() -> Fixture {
        let dir = std::env::temp_dir().join(format!("fugue-feishu-forward-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let bridge = Arc::new(Bridge {
            blocks: vec![block(SHOP, "SHOP"), block(DESIGN, "设计")],
            writes: Mutex::new(Vec::new()),
        });
        let svc = FeishuService::new(dir.clone(), bridge.clone() as Arc<dyn ServerBridge>);
        {
            let mut cfg = svc.config.write();
            cfg.owner_open_id = OWNER.to_string();
        }
        svc.runtime.write().bot_identity.bot_open_id = Some(BOT.to_string());
        svc.set_topic_routes(vec![FeishuTopicRouteDto {
            block_id: DESIGN.to_string(),
            message_ids: vec![DESIGN_ROOT.to_string(), DESIGN_CARD.to_string()],
        }]);
        {
            let mut b = crate::bridge::topics::TopicBinding::new(SHOP, SERVER_ROOT.to_string(), chrono::Utc::now());
            b.card_message_id = Some("om_server_card".to_string());
            b.session_id = "session:SHOP".to_string();
            svc.topics.write().set_binding(b);
        }
        Fixture { svc, bridge, dir }
    }

    /// `im.message.receive_v1` as the long connection delivers it (schema 2.0).
    fn message_payload(
        event_id: &str,
        message_id: &str,
        reply_to: Option<&str>,
        chat_type: &str,
        message_type: &str,
        content: Value,
        mentions: Value,
    ) -> Value {
        json!({
            "schema": "2.0",
            "header": {
                "event_id": event_id,
                "token": "",
                "create_time": "1765162355000",
                "event_type": "im.message.receive_v1",
                "tenant_key": "2ed263bf32cf1651",
                "app_id": "cli_test_app"
            },
            "event": {
                "sender": {
                    "sender_id": {
                        "union_id": "on_8ed6aa67826108097d9ee143816345",
                        "user_id": "e33ggbyz",
                        "open_id": OWNER
                    },
                    "sender_type": "user",
                    "tenant_key": "2ed263bf32cf1651"
                },
                "message": {
                    "message_id": message_id,
                    "root_id": reply_to.unwrap_or(""),
                    "parent_id": reply_to.unwrap_or(""),
                    "create_time": "1765162355000",
                    "update_time": "1765162355000",
                    "chat_id": "oc_5ad11d72b830411d72b836c20",
                    "thread_id": "",
                    "chat_type": chat_type,
                    "message_type": message_type,
                    "content": content.to_string(),
                    "mentions": mentions,
                    "user_agent": "Mozilla/5.0 Lark/7.30.6"
                }
            }
        })
    }

    fn text(event_id: &str, message_id: &str, reply_to: Option<&str>, body: &str) -> Value {
        message_payload(event_id, message_id, reply_to, "p2p", "text", json!({ "text": body }), json!([]))
    }

    /// `card.action.trigger` as the long connection delivers it.
    fn card_action(event_id: &str, message_id: &str, value: Value) -> Value {
        json!({
            "schema": "2.0",
            "header": {
                "event_id": event_id,
                "token": "",
                "create_time": "1765162360000",
                "event_type": "card.action.trigger",
                "tenant_key": "2ed263bf32cf1651",
                "app_id": "cli_test_app"
            },
            "event": {
                "operator": {
                    "tenant_key": "2ed263bf32cf1651",
                    "user_id": "e33ggbyz",
                    "open_id": OWNER,
                    "union_id": "on_8ed6aa67826108097d9ee143816345"
                },
                "token": "c-0b6f3e7d2a1c4b5e",
                "action": { "value": value, "tag": "button" },
                "host": "im_message",
                "context": {
                    "open_message_id": message_id,
                    "open_chat_id": "oc_5ad11d72b830411d72b836c20"
                }
            }
        })
    }

    async fn deliver(fx: &Fixture, payload: &Value) -> Option<Value> {
        fx.svc
            .handle_inbound_payload(payload.to_string().as_bytes())
            .await
    }

    /// The app's side: takes the next event it is offered (and answers a card action with
    /// `answer`). Returns the event as offered.
    fn app_takes_next(
        svc: &Arc<FeishuService>,
        mut offered: mpsc::Receiver<Frame>,
        answer: Option<Value>,
    ) -> tokio::task::JoinHandle<(Value, mpsc::Receiver<Frame>)> {
        let svc = Arc::clone(svc);
        tokio::spawn(async move {
            let frame = offered.recv().await.expect("the app is offered the event");
            assert_eq!(frame.kind, FrameKind::Event);
            let event: Value = serde_json::from_slice(&frame.payload).unwrap();
            assert_eq!(event["event"], INBOUND_EVENT);
            let id = event["id"].as_str().unwrap().to_string();
            svc.app_inbound().claim(APP_SUB, &id).unwrap();
            if event["kind"] == "card_action" {
                svc.app_inbound().answer(APP_SUB, &id, answer).unwrap();
            }
            (event, offered)
        })
    }

    #[tokio::test]
    async fn with_the_app_connected_a_top_level_message_is_the_apps_alone() {
        // The app's launcher answers it; the server neither replies nor types anything.
        let fx = fixture();
        let offered = fx.connect_app();
        let app = app_takes_next(&fx.svc, offered, None);
        let payload = text("ev1", "om_top", None, "帮我看看这个仓库");

        deliver(&fx, &payload).await;

        let (event, _) = app.await.unwrap();
        assert_eq!(event["kind"], "message");
        assert_eq!(event["payload"], payload, "the app gets Feishu's event as it was sent");
        assert!(fx.writes().is_empty(), "typed into {:?}", fx.writes());
        assert!(fx.replies().is_empty(), "replied {:?}", fx.replies());
        let status = fx.svc.status();
        assert!(status.app_inbound_connected);
        assert_eq!((status.inbound_forwarded, status.inbound_server_handled), (1, 0));
    }

    #[tokio::test]
    async fn with_the_app_connected_a_reply_in_its_topic_is_the_apps_alone() {
        // Before, the server typed it itself, past the app's images, slash commands and turns.
        let fx = fixture();
        let offered = fx.connect_app();
        let app = app_takes_next(&fx.svc, offered, None);

        deliver(&fx, &text("ev1", "om_reply", Some(DESIGN_ROOT), "/esc 换个思路")).await;

        let (event, _) = app.await.unwrap();
        assert_eq!(event["payload"]["event"]["message"]["root_id"], DESIGN_ROOT);
        assert!(fx.writes().is_empty(), "typed into {:?}", fx.writes());
        assert!(fx.replies().is_empty());
    }

    #[tokio::test]
    async fn images_files_and_group_messages_go_to_the_app_untouched() {
        let fx = fixture();
        let mut offered = fx.connect_app();
        let payloads = vec![
            message_payload("ev1", "om_img", Some(DESIGN_ROOT), "p2p", "image",
                json!({ "image_key": "img_v3_02ab_5d1e7c0e-1f2a-4b3c-9d8e-7f6a5b4c3d2g" }), json!([])),
            message_payload("ev2", "om_file", Some(DESIGN_ROOT), "p2p", "file",
                json!({ "file_key": "file_v3_00ab_6e2f8d1f-2a3b-4c5d", "file_name": "crash.log" }), json!([])),
            message_payload("ev3", "om_group", None, "group", "text",
                json!({ "text": "@_user_1 /bind 设计" }),
                json!([{ "key": "@_user_1", "id": { "open_id": BOT, "union_id": "on_bot", "user_id": "" },
                         "name": "Fugue", "tenant_key": "2ed263bf32cf1651" }])),
        ];
        for payload in &payloads {
            let svc = Arc::clone(&fx.svc);
            let raw = payload.to_string();
            let delivery = tokio::spawn(async move { svc.handle_inbound_payload(raw.as_bytes()).await });
            let frame = offered.recv().await.unwrap();
            let event: Value = serde_json::from_slice(&frame.payload).unwrap();
            assert_eq!(&event["payload"], payload);
            fx.svc.app_inbound().claim(APP_SUB, event["id"].as_str().unwrap()).unwrap();
            delivery.await.unwrap();
        }
        assert!(fx.writes().is_empty(), "typed into {:?}", fx.writes());
        assert!(fx.replies().is_empty(), "replied {:?}", fx.replies());
        assert_eq!(fx.svc.status().inbound_forwarded, 3);
    }

    #[tokio::test]
    async fn a_message_delivered_twice_is_offered_once() {
        let fx = fixture();
        let mut offered = fx.connect_app();
        let first = text("ev1", "om_reply", Some(DESIGN_ROOT), "继续");
        let svc = Arc::clone(&fx.svc);
        let raw = first.to_string();
        let delivery = tokio::spawn(async move { svc.handle_inbound_payload(raw.as_bytes()).await });
        let frame = offered.recv().await.unwrap();
        let event: Value = serde_json::from_slice(&frame.payload).unwrap();
        fx.svc.app_inbound().claim(APP_SUB, event["id"].as_str().unwrap()).unwrap();
        delivery.await.unwrap();

        deliver(&fx, &first).await;
        deliver(&fx, &text("ev2", "om_reply", Some(DESIGN_ROOT), "继续")).await;

        assert!(offered.try_recv().is_err(), "offered again");
        assert!(fx.writes().is_empty());
        assert_eq!(fx.svc.status().inbound_forwarded, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn an_app_that_does_not_claim_a_reply_leaves_it_to_the_server_and_cannot_take_it_later() {
        let fx = fixture();
        let mut offered = fx.connect_app();

        deliver(&fx, &text("ev1", "om_reply", Some(DESIGN_ROOT), "开始实现一版吧")).await;

        assert_eq!(fx.writes(), vec![(DESIGN.to_string(), "开始实现一版吧".to_string()), (DESIGN.to_string(), "\r".to_string())]);
        let frame = offered.try_recv().expect("it was offered");
        let event: Value = serde_json::from_slice(&frame.payload).unwrap();
        assert!(
            fx.svc.app_inbound().claim(APP_SUB, event["id"].as_str().unwrap()).is_err(),
            "the server typed it: the app must not handle it too"
        );
        let status = fx.svc.status();
        assert_eq!((status.inbound_forwarded, status.inbound_server_handled), (0, 1));
    }

    #[tokio::test(start_paused = true)]
    async fn an_app_that_does_not_claim_a_new_message_gets_it_answered() {
        let fx = fixture();
        let _offered = fx.connect_app();

        deliver(&fx, &text("ev1", "om_top", None, "新开一个会话")).await;

        assert!(fx.writes().is_empty());
        assert_eq!(fx.replies().len(), 1);
        assert!(fx.replies()[0].contains("Fugue 没有响应"), "{:?}", fx.replies());
    }

    #[tokio::test]
    async fn without_the_app_a_new_message_is_answered_not_dropped() {
        let fx = fixture();

        deliver(&fx, &text("ev1", "om_top", None, "帮我看看这个仓库")).await;

        assert!(fx.writes().is_empty(), "typed into {:?}", fx.writes());
        assert_eq!(fx.replies().len(), 1);
        assert!(fx.replies()[0].starts_with("Fugue 未运行"), "{:?}", fx.replies());
        assert!(fx.replies()[0].contains("/launch"));
        let status = fx.svc.status();
        assert!(!status.app_inbound_connected);
        assert_eq!(status.inbound_server_handled, 1);
    }

    #[tokio::test]
    async fn without_the_app_a_reply_in_its_topic_is_typed_and_the_topic_told_once() {
        let fx = fixture();

        deliver(&fx, &text("ev1", "om_r1", Some(DESIGN_ROOT), "第一条")).await;
        deliver(&fx, &text("ev2", "om_r2", Some(DESIGN_CARD), "第二条")).await;

        assert_eq!(
            fx.writes(),
            vec![
                (DESIGN.to_string(), "第一条".to_string()),
                (DESIGN.to_string(), "\r".to_string()),
                (DESIGN.to_string(), "第二条".to_string()),
                (DESIGN.to_string(), "\r".to_string()),
            ]
        );
        assert_eq!(fx.replies().len(), 1, "{:?}", fx.replies());
        assert!(fx.replies()[0].contains("输出不会同步"));

        // Back and gone again: the topic is told again.
        drop(fx.connect_app());
        fx.svc.app_inbound().unsubscribe_connection(APP_SUB);
        deliver(&fx, &text("ev3", "om_r3", Some(DESIGN_ROOT), "第三条")).await;
        assert_eq!(fx.replies().len(), 2);
    }

    #[tokio::test]
    async fn without_the_app_a_reply_in_an_unknown_topic_is_answered() {
        let fx = fixture();

        deliver(&fx, &text("ev1", "om_r1", Some("om_closed_topic"), "还在吗")).await;

        assert!(fx.writes().is_empty());
        assert_eq!(fx.replies().len(), 1);
        assert!(fx.replies()[0].contains("Fugue 未运行"), "{:?}", fx.replies());
    }

    #[tokio::test]
    async fn without_the_app_a_file_is_downloaded_and_typed() {
        let fx = fixture();
        {
            let mut cfg = fx.svc.config.write();
            cfg.app_id = "cli_test".to_string();
            cfg.app_secret = "secret".to_string();
        }
        let feishu = crate::bridge::messenger::RecordingMessenger::new();
        feishu.set_resource(
            "om_file",
            "file_v3_00ab_6e2f8d1f",
            Ok(crate::bridge::media::ResourceBody { content_type: "text/plain".into(), bytes: b"panic".to_vec() }),
        );
        fx.svc.set_messenger(feishu.clone());
        let file = message_payload("ev1", "om_file", Some(DESIGN_ROOT), "p2p", "file",
            json!({ "file_key": "file_v3_00ab_6e2f8d1f", "file_name": "crash.log" }), json!([]));

        deliver(&fx, &file).await;

        let writes = fx.writes();
        assert_eq!(writes.len(), 2, "{writes:?}");
        assert_eq!(writes[0].0, DESIGN);
        assert!(writes[0].1.contains("[Attached file (crash.log): "), "{writes:?}");
        assert_eq!(writes[1].1, "\r");
    }

    #[tokio::test]
    async fn without_the_app_group_chatter_and_other_bots_are_left_alone() {
        let fx = fixture();
        let chatter = message_payload("ev1", "om_g1", None, "group", "text",
            json!({ "text": "午饭吃什么" }), json!([]));
        let mut other_bot = message_payload("ev2", "om_g2", None, "p2p", "text",
            json!({ "text": "构建完成" }), json!([]));
        other_bot["event"]["sender"]["sender_type"] = json!("app");

        deliver(&fx, &chatter).await;
        deliver(&fx, &other_bot).await;

        assert!(fx.writes().is_empty());
        assert!(fx.replies().is_empty(), "{:?}", fx.replies());
    }

    #[tokio::test]
    async fn a_reply_in_the_servers_own_topic_stays_with_the_server() {
        // The app does not know the topics the server started (`/new`, its launcher).
        let fx = fixture();
        let mut offered = fx.connect_app();

        deliver(&fx, &text("ev1", "om_r1", Some(SERVER_ROOT), "ls")).await;

        assert_eq!(fx.writes(), vec![(SHOP.to_string(), "ls".to_string()), (SHOP.to_string(), "\r".to_string())]);
        assert!(offered.try_recv().is_err(), "offered to the app too");
        assert!(fx.replies().is_empty(), "{:?}", fx.replies());
    }

    #[tokio::test]
    async fn the_apps_card_buttons_go_to_the_app_and_its_answer_is_the_callback_answer() {
        let fx = fixture();
        let offered = fx.connect_app();
        let toast = json!({ "toast": { "type": "success", "content": "Starting Claude Code…" } });
        let app = app_takes_next(&fx.svc, offered, Some(toast.clone()));
        let press = card_action("ev_c1", "om_launcher", json!({ "op": "launcher_submit", "draft": "d1" }));

        let answer = deliver(&fx, &press).await;

        let (event, _) = app.await.unwrap();
        assert_eq!(event["kind"], "card_action");
        assert_eq!(event["payload"], press);
        assert_eq!(answer, Some(toast));
        assert!(fx.writes().is_empty());
    }

    /// `/esc`, `/stop` and the card's stop button on a Claude Code before its answer: the prompt it
    /// puts back does not go along with the next message.
    #[tokio::test(flavor = "multi_thread")]
    async fn an_interrupt_from_feishu_deletes_the_prompt_that_comes_back() {
        use crate::claude_terminal_stand_in::{ClaudeTerminal, ID};
        let (esc, stop) = (text("ev1", "om_1", Some(SERVER_ROOT), "/esc"), text("ev1", "om_1", Some(SERVER_ROOT), "/stop"));
        let button = card_action("ev1", "om_server_card", json!({ "action": "stop", "block_id": ID }));
        let esc_with_more = text("ev1", "om_1", Some(SERVER_ROOT), "/esc the new one");
        for (interrupt, then) in [(esc, true), (stop, true), (button, true), (esc_with_more, false)] {
            let term = Arc::new(ClaudeTerminal { returns_after: Duration::from_millis(200), ..Default::default() });
            let dir = std::env::temp_dir().join(format!("fugue-feishu-interrupt-{}", Uuid::new_v4()));
            std::fs::create_dir_all(&dir).unwrap();
            let svc = FeishuService::new(dir.clone(), term.clone() as Arc<dyn ServerBridge>);
            svc.config.write().owner_open_id = OWNER.to_string();
            let mut b = crate::bridge::topics::TopicBinding::new(ID, SERVER_ROOT.to_string(), chrono::Utc::now());
            b.card_message_id = Some("om_server_card".to_string());
            svc.topics.write().set_binding(b);
            term.sent("the old task", None);
            svc.handle_inbound_payload(interrupt.to_string().as_bytes()).await;
            if then {
                let next = text("ev2", "om_2", Some(SERVER_ROOT), "the new one");
                svc.handle_inbound_payload(next.to_string().as_bytes()).await;
            }
            assert_eq!(term.prompts(), ["the old task", "the new one"], "{interrupt}");
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[tokio::test]
    async fn the_servers_card_buttons_stay_with_the_server() {
        let fx = fixture();
        let mut offered = fx.connect_app();

        deliver(&fx, &card_action("ev_c1", "om_server_card", json!({ "action": "stop", "block_id": SHOP })))
            .await;

        assert_eq!(fx.writes(), vec![(SHOP.to_string(), "\u{3}".to_string())]);
        assert!(offered.try_recv().is_err(), "offered to the app too");
    }

    #[tokio::test]
    async fn without_the_app_its_card_buttons_say_so() {
        let fx = fixture();

        let answer = deliver(&fx, &card_action("ev_c1", "om_launcher", json!({ "op": "open_web_terminal" }))).await;

        let content = answer.unwrap()["toast"]["content"].as_str().unwrap().to_string();
        assert!(content.starts_with("Fugue 未运行"), "{content}");
        assert!(fx.writes().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn a_card_answer_later_than_feishu_allows_is_dropped() {
        let fx = fixture();
        let mut offered = fx.connect_app();
        let svc = Arc::clone(&fx.svc);
        let press = card_action("ev_c1", "om_launcher", json!({ "op": "launcher_submit" })).to_string();
        let delivery = tokio::spawn(async move { svc.handle_inbound_payload(press.as_bytes()).await });
        let frame = offered.recv().await.unwrap();
        let event: Value = serde_json::from_slice(&frame.payload).unwrap();
        let id = event["id"].as_str().unwrap().to_string();
        fx.svc.app_inbound().claim(APP_SUB, &id).unwrap();

        assert_eq!(delivery.await.unwrap(), None, "acknowledged without a toast");
        assert!(fx.svc.app_inbound().answer(APP_SUB, &id, None).is_err());
        assert!(fx.writes().is_empty(), "the app claimed it: the server does nothing");
    }

    #[tokio::test]
    async fn without_the_app_a_stop_with_no_terminal_is_answered() {
        let fx = fixture();

        deliver(&fx, &text("ev1", "om_top", None, "/stop")).await;

        assert!(fx.writes().is_empty());
        assert_eq!(fx.replies().len(), 1);
        assert!(fx.replies()[0].contains("没有找到要操作的终端"), "{:?}", fx.replies());
    }
}
