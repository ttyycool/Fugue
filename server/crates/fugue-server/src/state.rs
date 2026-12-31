use anyhow::{anyhow, Result};
use chrono::Utc;
use fugue_agents::{ActivityMachine, ProcessFacts, Signal, Transition};
use fugue_feishu::{FeishuService, ServerBridge};
use fugue_protocol::{
    ActivityChangedPayload, BlockMetaPayload, BlockSnapshot, FloatingLayerSnapshot, Frame,
    FrameKind, LayoutNode, ProgramStatusRecord, PtySizePayload, ServerEvent, ServerStateSnapshot,
    SessionSnapshot, SnapshotBeginPayload, SnapshotFormat, SnapshotReadyPayload, SplitAxis,
    WindowActivity, WindowSnapshot, DEFAULT_SNAPSHOT_CHUNK_LEN,
};
use fugue_pty::{inspect_process, BurstReader, PtyHandle, SpawnRequest};
use fugue_vt::{HeadlessTerminal, VtEffects};
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use tokio::sync::{broadcast, mpsc};
use tracing::{debug, info, warn};
use uuid::Uuid;

mod activity;
pub use activity::ActivityWatch;
mod meta_throttle;
pub use meta_throttle::TITLE_META_INTERVAL_MS;
mod handoff;
pub use handoff::HandoffReport;
mod holders;
#[cfg(windows)]
pub mod windows_holder;
#[cfg(unix)]
mod holder_restart;
#[cfg(unix)]
pub use holder_restart::RestartMode;
mod holder_config;
pub use holder_config::{HolderConfig, HOLDERS_ON_BY_DEFAULT, PTY_HOLDERS_ENV, PTY_HOLDERS_FEATURE, PTY_HOLDER_RESTART_FEATURE};

/// The variable that makes in-process servers start their terminals in holders (tests).
pub fn holder_config_test_env() -> &'static str {
    holder_config::TEST_EXE_ENV
}

pub const SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const FLOATING_FEATURE: &str = "floating.v1";
/// The event every client hears as the server begins to stop (`ServerState::announce_stopping`).
pub const STOPPING_EVENT: &str = "server.stopping";
pub const STOPPING_FEATURE: &str = "server_stopping.v1";
/// How long a stopping server with terminals waits after `server.stopping` before it ends them:
/// time for a connected Terminal to save what runs in them. Short, as logout and `fugue-server
/// stop` wait for the server too.
pub const STOPPING_GRACE: std::time::Duration = std::time::Duration::from_millis(400);
/// Capabilities beyond protocol 1, in `server.version` and `server.info`. Additive: the protocol
/// number stays 1 (the Swift CLI accepts exactly 1), and a client checks for what it uses.
pub const SERVER_FEATURES: &[&str] = &[
    fugue_protocol::ACTIVITY_FEATURE,
    // block.close can check both agents and the source turn during a tab handoff.
    "block.close_handoff.v1",
    // `build`, `revision` and `executable` in `server.version` and `server.info` (`build_identity`).
    crate::build_identity::FEATURE,
    // `server.set_config` takes `tunnel_secret` with `tunnel_id` (`server_config`).
    crate::server_config::TUNNEL_IDENTITY_FEATURE,
    // Floating layers kept for every client: `block.float`, `block.dock`, `block.new_floating`,
    // `window.set_layers`, `window.set_floating`, and `block.move_to_window` (`state_floating`).
    FLOATING_FEATURE,
    // `block.prompt_sent` holds a block working until its agent takes the prompt.
    "activity.prompt_sent",
    // `block.report_activity`: app-server threads linked to a tab, with a lease.
    "activity.report",
    // `block.acknowledge`, and typed input acknowledges (done/error become idle).
    "activity.ack",
    // `block.interrupted`, and Ctrl+C typed into a block ends a held prompt.
    "activity.interrupt",
    // `restored: true` on session.create / window.new / block.split (restore suppression).
    "activity.restored",
    // `block.agent_hook`: an agent's hook (Cursor's Stop) ends its turn at once.
    "activity.agent_hook",
    // Normalized SessionStart events, without the conversation identifier.
    "activity.session_start.v1",
    // `activity.todos` in a block's activity (the agent's to-do list) and `block.todos`.
    fugue_protocol::TODOS_FEATURE,
    // `agent` / `agent_title` per block, `muted` per window and `window.set_muted` (C1).
    fugue_protocol::AGENT_META_FEATURE,
    // `remote_hosts.*` and `remote_hosts.changed`: the saved remote host list (`remote_hosts/`).
    crate::remote_hosts::FEATURE,
    // `block.search_history`: a Web Shell find bar's history matches (scrollback, transcript).
    crate::remote_web::HISTORY_FEATURE,
    fugue_protocol::vt_images::FEATURE,
    // `block.deck_transcript`: Fugue Agents' own reading of a tab's conversation (Web Shell Deck mode).
    crate::remote_web::DECK_FEATURE,
    "agent_status.v1",
    // `block.side_question`: the `/btw` of the agents; side chats, Claude Code's too, asked on and
    // closed.
    fugue_feishu::side_question::FEATURE,
    fugue_feishu::side_chats::FEATURE,
    // `block.agent_queue`: the prompts waiting in an agent's own queue; `block.submit_prompt` takes
    // `clear`.
    fugue_feishu::agent_queue::FEATURE,
    // `block.read_bytes`: any file of this machine, in base64 pieces (`rpc::read_file_bytes`).
    "file_bytes.v1",
    // `agent.catalog`, `agent.launch`, `agent.integrations.*` (`agent_launch/`).
    crate::agent_launch::FEATURE,
    // `agent.resume_by_hand {block_id}` (`agent_launch/claude_setup`).
    crate::agent_launch::claude_setup::FEATURE,
    crate::agent_launch::claude_setup::CODEX_FEATURE,
    // `agent.commands.*`: the commands registered for agents, and starting one
    // (`agent_launch/own_commands`).
    crate::agent_launch::own_commands::FEATURE,
    // `agent.launch {agent: "cursor", prompt}` puts the prompt after `--` (`agent_launch/command`).
    crate::agent_launch::CURSOR_PROMPT_FEATURE,
    // The same for `agent.launch {agent: "claude", prompt}`.
    crate::agent_launch::CLAUDE_PROMPT_FEATURE,
    // And for Codex, TRAE and Antigravity.
    crate::agent_launch::CODEX_PROMPT_FEATURE,
    crate::agent_launch::TRAEX_PROMPT_FEATURE,
    crate::agent_launch::AGY_PROMPT_FEATURE,
    // `agent.launch {trust_folder}` (`agent_launch/folder_trust`).
    crate::agent_launch::TRUST_FOLDER_FEATURE,
    // The server hosts the Codex/TRAE app-server, attaches the CLIs it starts and serves their
    // threads: `app_server.*` and `app_server.changed` (`app_server/`).
    crate::app_server::FEATURE,
    // `ui.reveal {block_id}` broadcasts event `ui.reveal` (contract C4, `ui_rpc`).
    crate::ui_rpc::UI_REVEAL_FEATURE,
    // `server.permissions` / `server.permissions.request`: the macOS permissions the server's
    // terminals get, asked of and requested by the server itself (`permissions_rpc`).
    crate::permissions_rpc::FEATURE,
    // Requests go through the menu bar helper; statuses are read fresh, with `restart_required`.
    crate::permissions_rpc::HELPER_FEATURE,
    crate::ui_rpc::UI_FOCUS_FEATURE,
    // `server.busy_terminals`: what stopping the server would end (`busy_rpc`).
    crate::busy_rpc::FEATURE,
    // `relay.note` / `relay.list` and event `relay.noted`: clients' relays join the Web Shell's (`relay_rpc`).
    crate::relay_rpc::FEATURE,
    crate::relay_rpc::PREPARE,
    // `window.note_focus {block_id}` and windows' `recent_focus`: panes in the order they were
    // last focused, by any client (the app's stacked tab icons).
    FOCUS_ORDER_FEATURE,
    // A desktop window reports the tab it actually shows, independently of pane focus.
    "window_view.v1",
    // `block.submit_prompt {block_id, text}`: a prompt typed and submitted with one Enter once
    // the screen shows it (`fugue_feishu::agent_input`), for Fugue Agents' desktop.
    crate::rpc::SUBMIT_PROMPT_FEATURE,
    // `feishu.schedule.*`: the server runs the Feishu scheduled tasks and `/schedule`
    // (`fugue_feishu::schedule::service`).
    fugue_feishu::schedule::service::FEATURE,
    // The owner's new Feishu messages open the server's session launcher (`/new`, `/launch`,
    // its pickers and `agent.launch`), app or no app (`fugue_feishu::bridge::launcher`).
    fugue_feishu::bridge::launcher::FEATURE,
    // `feishu.grants.*`: the server keeps the collaborator grants and answers replies in its
    // topics (owner commands, collaborators, read-only guests; `fugue_feishu::bridge::topic_inbound`).
    fugue_feishu::bridge::topic_inbound::FEATURE,
    // Every Feishu topic streams from the server (Card 2.0 segments, auto-binding) and the app
    // hands over its topics once with `feishu.topics.import` (`fugue_feishu::bridge::sync`).
    fugue_feishu::bridge::sync::FEATURE,
    fugue_feishu::bridge::sync::pane::FEATURE,
    // Flat groups, `/bind`, `/unbind`, `/primary`, the mention rules, `/share` and the share
    // picker, quoted messages, and `feishu.groups.*` run in the server
    // (`fugue_feishu::bridge::groups`).
    fugue_feishu::bridge::groups::FEATURE,
    // `restored_from_block_id` on `session.create` / `window.new` / `block.split` carries flat
    // group bindings across restarts and keeps pre-restart bindings through batched restores.
    fugue_feishu::bridge::groups::REBIND_FEATURE,
    // `feishu.topic.title`: `fugue feishu title` on the server's topics.
    fugue_feishu::bridge::sync::title::FEATURE,
    // Images, files and voice messages sent to the bot become prompts in the server
    // (`fugue_feishu::bridge::media`).
    fugue_feishu::bridge::media::FEATURE,
    // `fugue feishu send|chats|status` over the control socket and `feishu.cli`, silent
    // scheduled runs' topics included (`feishu_cli`, `fugue_feishu::bridge::proactive`).
    fugue_feishu::bridge::proactive::FEATURE,
    fugue_feishu::bridge::send_as_user::FEATURE,
    "feishu_personal_trigger.v1",
    "feishu_send_as_user_plugins.v1",
    "feishu_send_as_user_footer.v1",
    // The user OAuth hosted by the server: `/auth`, `fugue feishu auth` (`feishu.cli`), the
    // keepalive, the loopback callback and `feishu.oauth.import` (`fugue_feishu::bridge::user_oauth`).
    fugue_feishu::bridge::user_oauth::FEATURE,
    // The streaming sync keeps each topic's last segment text for its exit card
    // (`feishu.exit_cache.import`, `fugue_feishu::bridge::exit_cache`).
    fugue_feishu::bridge::exit_cache::FEATURE,
    // One-click bot registration (`feishu.registration.*`, `fugue_feishu::bridge::registration`).
    fugue_feishu::bridge::registration::FEATURE,
    // `settings.changed {area, revision}` after every server-level settings change, and
    // `settings.revisions` (`settings_events`).
    crate::settings_events::FEATURE,
    // `server.stopping` to every client as the server begins to stop, before its terminals end
    // (`ServerState::announce_stopping`).
    STOPPING_FEATURE,
    // Terminals run in PTY holders and can outlive the server: `server.info.pty_holders`,
    // `server.restart` (`state/holders.rs`, `state/handoff.rs`).
    PTY_HOLDERS_FEATURE,
    // Holders restarted under the server's control: `block.restart_holder`,
    // `server.restart_holders`, `outdated` per holder (`state/holder_restart.rs`).
    #[cfg(unix)]
    PTY_HOLDER_RESTART_FEATURE,
    // `feishu.update_config {patch}`: only the fields named, merged into the server's settings
    // (`fugue_feishu::bridge::config_patch`).
    fugue_feishu::bridge::config_patch::FEATURE,
    // Topic routing: `feishu.route.*`, `feishu.session_route.*`, `feishu.routes.*`,
    // `fugue feishu route`, `feishu_route` on `window.new` and the `feishu_routes` settings area
    // (`feishu_routes`, `fugue_feishu::bridge::routing`).
    fugue_feishu::bridge::routing::FEATURE,
    // `feishu.permissions.audit` and the permission top-up scan (`feishu.registration.begin
    // {existing_app_id, scopes}`; `fugue_feishu::bridge::permissions`).
    fugue_feishu::bridge::permissions::FEATURE,
    // `feishu.card_footer.test`: the card footer script run once (`fugue_feishu::bridge::settings_rpc`).
    fugue_feishu::bridge::settings_rpc::CARD_FOOTER_TEST_FEATURE,
    // The web terminal's launcher offers the installed coding agents, each started with its
    // permission prompts (`fugue_feishu::web_terminal::agents`).
    fugue_feishu::web_terminal::agents::FEATURE,
    // `fs.dir_info`, `fs.list_dirs`, `fs.recent_dirs`, `fs.make_dir` (folders on this machine for a
    // client choosing where to start), and `require_cwd` on session.create / window.new /
    // block.split / agent.launch (`fs_rpc`).
    crate::fs_rpc::FEATURE,
    // `agent.quota` RPC and `agent.quota_changed` event: local-only account quota snapshots for
    // Codex, Claude Code and Antigravity (`agent_quota.rs`).
    fugue_protocol::AGENT_QUOTA_FEATURE,
];
const DEFAULT_SCROLLBACK_BYTES: usize = 32 * 1024 * 1024;
const RAW_BROADCAST_CAPACITY: usize = 256;

#[derive(Debug, Clone)]
pub struct BlockMetadata {
    pub block_id: String,
    pub window_id: String,
    pub session_id: String,
    pub title: String,
    pub label: Option<String>,
    pub program_name: String,
    pub cwd: String,
    pub cols: u16,
    pub rows: u16,
    pub cell_width: u32,
    pub cell_height: u32,
    pub pid: i32,
    pub foreground_group: i32,
    pub starting: bool,
    pub exited: Option<i32>,
    pub statuses: BTreeMap<String, ProgramStatusRecord>,
    pub osc_title_group: i32,
    pub last_polled_cwd: String,
    pub osc7_cwd_seen: bool,
    /// The block's agent activity (`fugue-agents`), fed from the same places as `statuses`.
    pub activity: ActivityMachine,
    /// What the activity pump needs without this lock (shared with the `BlockActor`).
    pub activity_watch: Arc<ActivityWatch>,
    /// The foreground program's argv, read when it changes (tells Cursor's CLI under `node`).
    pub argv: Vec<String>,
    /// The program clients show (`fugue_feishu`'s `program_name`, the app's rule): argv[0] for a
    /// program started through a link when only that name is known. Empty: `program_name`.
    pub program_shown: String,
    /// The foreground process (the group's member the process poll reads), for title lookups.
    pub foreground_pid: i32,
    /// Whether the foreground program has entered a terminal UI: the terminal has read its input
    /// raw under it (`fugue_pty::foreground_reads_raw_input`) since it came to the foreground.
    /// It stays so until another program is in front. None: the terminal's mode cannot be read
    /// (Windows, no pty), and nothing is held back. An agent's program is the block's agent only
    /// once this holds (`detect_agent`).
    pub entered_tui: Option<bool>,
    /// The conversation title resolved for an agent (`agent_meta.rs`), with the agent it is for:
    /// shown only while that agent still runs.
    pub agent_title: Option<(String, String)>,
    pub agent_resume: Option<(String, String)>,
    /// The registered command the agent runs on (`own_command_run`).
    pub(crate) own_command: own_command_run::OwnRun,
    /// Unix timestamp (ms) of the last genuine user input (`write_user_input` with `facts.typed`,
    /// `prompt_sent`, or `interrupted`). Excludes terminal query replies, focus/mouse events, and
    /// automated launch/restore writes.
    pub last_user_input_ms: Option<i64>,
    /// Unix timestamp (ms) when this block was created by session restore (`mark_restored`).
    pub restored_at_ms: Option<i64>,
}

impl BlockMetadata {
    fn to_snapshot(&self, output_seq: u64) -> BlockSnapshot {
        BlockSnapshot {
            block_id: self.block_id.clone(),
            window_id: self.window_id.clone(),
            session_id: self.session_id.clone(),
            title: self.title.clone(),
            label: self.label.clone(),
            program_name: self.shown_program().to_string(),
            cwd: self.cwd.clone(),
            cols: self.cols,
            rows: self.rows,
            cell_width: self.cell_width,
            cell_height: self.cell_height,
            pid: self.pid,
            foreground_group: self.foreground_group,
            starting: self.starting,
            exited: self.exited,
            output_seq,
            statuses: self.outbound_statuses(),
            activity: Some(self.activity.activity().clone()),
            agent: self.canonical_agent().map(String::from),
            agent_title: self.current_agent_title(),
            agent_command: self.agent_command(),
            own_account: self.own_account(),
        }
    }

    /// The program clients see: [`Self::program_shown`], else the process name.
    pub(crate) fn shown_program(&self) -> &str {
        if self.program_shown.is_empty() { &self.program_name } else { &self.program_shown }
    }

    fn process_facts(&self) -> ProcessFacts {
        ProcessFacts {
            program_name: self.program_name.clone(),
            argv: self.argv.clone(),
            title: self.title.clone(),
            foreground_group: self.foreground_group,
            entered_tui: self.entered_tui,
        }
    }

    /// Whether the terminal's input mode is still worth asking for: the foreground program has
    /// not entered a terminal UI yet and is no shell (a shell's line editor reads raw input too,
    /// and a shell is never an agent).
    fn awaits_tui(&self) -> bool {
        self.entered_tui == Some(false)
            && self.exited.is_none()
            && !fugue_agents::detect::is_shell(&self.program_name)
    }

    /// Takes what a process poll read of the terminal's input mode under the foreground
    /// program; true when `entered_tui` changed. A program that has entered its terminal UI
    /// stays so; a mode that cannot be read is unknown again, so that a terminal the server
    /// cannot ask never loses its agents.
    fn note_raw_input(&mut self, raw: Option<bool>) -> bool {
        let next = match raw {
            None => None,
            Some(_) if self.entered_tui == Some(true) => Some(true),
            Some(raw) => Some(raw && !fugue_agents::detect::is_shell(&self.program_name)),
        };
        let changed = next != self.entered_tui;
        self.entered_tui = next;
        changed
    }

    /// The status records clients see: the program's own reports, plus Cursor's state as the
    /// raw `""` record (app `cursor-agent`) for clients that predate `activity` (Cursor reports
    /// nothing itself; old Fugue treats a live server record of that id as native and stops its
    /// own synthesis, so both agree). A native `""` record always wins.
    fn outbound_statuses(&self) -> BTreeMap<String, ProgramStatusRecord> {
        let mut out = self.statuses.clone();
        if !out.contains_key("") {
            if let Some(record) = self.activity.cursor_status_record() {
                out.insert(String::new(), record);
            }
        }
        out
    }

    /// Feeds the activity machine in order, then runs its timers. One transition for the lot:
    /// the first change's `prev`, the last change's activity.
    fn feed_activity(&mut self, signals: Vec<Signal>) -> Option<Transition> {
        let now = Utc::now().timestamp_millis();
        let mut prev = None;
        let mut last = None;
        let mut todos_changed = false;
        for signal in signals.into_iter().map(Some).chain(std::iter::once(None)) {
            if let Some(signal) = &signal {
                self.own_command.heard(signal);
            }
            let step = match signal {
                Some(signal) => self.activity.apply(signal, now),
                None => self.activity.tick(now),
            };
            if let Some(t) = step {
                prev.get_or_insert(t.prev);
                todos_changed |= t.todos_changed;
                last = Some(t.activity);
            }
        }
        self.own_command.settle(self.canonical_agent().is_some(), self.activity.launched());
        self.activity_watch
            .sync(&self.activity, self.foreground_group, now);
        Some(Transition {
            prev: prev?,
            activity: last?,
            todos_changed,
        })
    }

    fn to_meta_payload(&self) -> BlockMetaPayload {
        BlockMetaPayload {
            block_id: self.block_id.clone(),
            title: self.title.clone(),
            label: self.label.clone(),
            program_name: self.shown_program().to_string(),
            cwd: self.cwd.clone(),
            pid: self.pid,
            foreground_group: self.foreground_group,
            exited: self.exited,
            statuses: self.outbound_statuses(),
            pty_size: None,
            activity: Some(self.activity.activity().clone()),
            agent: self.canonical_agent().map(String::from),
            agent_title: self.current_agent_title(),
            agent_resume_id: self.agent_resume.as_ref()
                .filter(|(agent, _)| self.canonical_agent() == Some(agent.as_str()))
                .map(|(_, id)| id.clone()),
            agent_command: self.agent_command(),
            own_account: self.own_account(),
        }
    }
}

struct BlockSubscriber {
    stream_id: u32,
    tx: mpsc::Sender<Frame>,
    /// The snapshot format it subscribed with, for a fresh snapshot after it fell behind.
    format: SnapshotFormat,
    /// Its client's queue was full when output came: the output it missed is not resent, and
    /// nothing more is sent until a fresh snapshot is (`resync_lagging_subscribers`). It used to
    /// be dropped without a word, and its client's terminal stopped there for good (2026-12-17:
    /// four of the Terminal's panes froze during a release build).
    lagging: bool,
}

/// A lagging subscriber gets its fresh snapshot once its queue has at least this much room.
const RESYNC_MIN_FREE_SLOTS: usize = 64;

// Reserve Begin, Ready and BlockMeta as well as every chunk of the screen.
// A large history may need larger chunks to fit in one subscriber queue.
fn snapshot_chunk_size(bytes: usize, capacity: usize) -> Result<usize> {
    anyhow::ensure!(capacity >= 4, "subscriber queue too small for a snapshot");
    let size = DEFAULT_SNAPSHOT_CHUNK_LEN.max(bytes.div_ceil(capacity - 3));
    anyhow::ensure!(size <= fugue_protocol::MAX_FRAME_PAYLOAD_LEN, "snapshot exceeds subscriber queue");
    Ok(size)
}

fn queue_snapshot(tx: &mpsc::Sender<Frame>, frames: Vec<Frame>) -> Result<bool> {
    let permits = match tx.try_reserve_many(frames.len()) {
        Ok(permits) => permits,
        Err(mpsc::error::TrySendError::Full(_)) => return Ok(false),
        Err(mpsc::error::TrySendError::Closed(_)) => anyhow::bail!("subscriber disconnected"),
    };
    for (permit, frame) in permits.zip(frames) {
        permit.send(frame);
    }
    Ok(true)
}

struct VtState {
    terminal: HeadlessTerminal,
    output_seq: u64,
    subscribers: HashMap<(u64, u32), BlockSubscriber>,
}

/// The terminal's master as this server holds it: for resizing (input goes through `pty_writer`,
/// the foreground group and mode are read on `master_fd`).
enum PtyMaster {
    /// The server started the program itself (holders off or unavailable): portable-pty's master.
    Direct(Box<dyn portable_pty::MasterPty + Send>),
    /// A PTY holder started it and passed this copy of its master (`state/holders.rs`).
    #[cfg(unix)]
    Holder(std::fs::File),
    #[cfg(windows)]
    Holder(windows_holder::HolderWriter),
}

impl PtyMaster {
    fn resize(&self, size: portable_pty::PtySize) {
        match self {
            PtyMaster::Direct(master) => {
                let _ = master.resize(size);
            }
            #[cfg(windows)]
            PtyMaster::Holder(writer) => { let _ = writer.resize(size); }
            #[cfg(unix)]
            PtyMaster::Holder(file) => {
                use std::os::fd::AsRawFd;
                let ws = libc::winsize {
                    ws_row: size.rows,
                    ws_col: size.cols,
                    ws_xpixel: size.pixel_width,
                    ws_ypixel: size.pixel_height,
                };
                unsafe { libc::ioctl(file.as_raw_fd(), libc::TIOCSWINSZ, &ws) };
            }
        }
    }
}

/// What runs a new or restored block's terminal.
pub(crate) enum Backend {
    /// The server starts the program itself.
    Direct(PtyHandle),
    /// A PTY holder runs it (`state/holders.rs`).
    Holder(holders::Attach),
    /// Nothing: a block restored after its program had ended (`state/handoff.rs`).
    #[cfg_attr(not(unix), allow(dead_code))]
    Ended,
}

impl Backend {
    fn pid(&self) -> i32 {
        match self {
            Backend::Direct(h) => h.pid,
            Backend::Holder(a) => a.pid(),
            Backend::Ended => 0,
        }
    }

    fn has_master(&self) -> bool {
        match self {
            Backend::Direct(h) => h.master_raw_fd().is_some(),
            Backend::Holder(_) => cfg!(unix),
            Backend::Ended => false,
        }
    }
}

/// Which output effects to leave out: output a holder kept while no server read it has been
/// seen (or not) by the programs and clients already.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) enum Quiet {
    /// Live output: everything.
    No,
    /// Output made while no server ran: no replies to the program (a query long answered or
    /// timed out would come back as typed input).
    Replies,
    /// The holder's buffer replayed into a fresh terminal: no replies, bells, clipboard writes,
    /// notifications or progress reports either (they happened already).
    Replay,
}

pub struct BlockActor {
    pub id: String,
    vt: Mutex<VtState>,
    final_retry: std::sync::atomic::AtomicBool,
    pty_writer: Mutex<Option<Box<dyn Write + Send>>>,
    pty_master: Mutex<Option<PtyMaster>>,
    child: Mutex<Option<Box<dyn portable_pty::Child + Send + Sync>>>,
    master_fd: Option<i32>,
    /// A PTY holder runs the program: its exit comes from the holder, not from `child`.
    holder_backed: bool,
    /// The holder and the connection to it (`state/holders.rs`).
    holder: Mutex<Option<holders::HolderSide>>,
    /// Handed off to the next server (`server.restart {keep_terminals}`): output from here on is
    /// left to it, and nothing ends the program.
    frozen: std::sync::atomic::AtomicBool,
    /// A successor holder is taking over (`state/holder_restart.rs`): the old holder's connection
    /// ending is expected.
    #[cfg_attr(not(unix), allow(dead_code))]
    handing_over: std::sync::atomic::AtomicBool,
    meta: RwLock<BlockMetadata>,
    raw_tx: broadcast::Sender<Vec<u8>>,
    closed: AtomicU64,
    /// The Claude Code log tail while the block runs Claude Code (`activity_hints`).
    log_tail: Mutex<Option<fugue_agents::logs::claude::ClaudeLogTail>>,
    /// The to-do reader while the block runs Codex, TRAE, Cursor or Antigravity (`activity_todos`).
    todo_reader: Mutex<Option<activity_todos::TodoReader>>,
    /// The activity pump's view of this block (`state/activity.rs`).
    activity_watch: Arc<ActivityWatch>,
    /// The agent conversation title lookups of this block (`agent_meta.rs`).
    agent_meta: Mutex<agent_meta::AgentMetaTracker>,
    hook_session: Mutex<activity::HookSession>,
    hook_reply: Mutex<Option<activity::LabelReply>>,
    /// When the command the agent runs on was looked at (`own_command_run`).
    own_run: Mutex<own_command_run::OwnRunTracker>,
    /// Changes of the title alone, coalesced (`state/meta_throttle.rs`).
    meta_throttle: meta_throttle::MetaThrottle,
    /// The last prompt Fugue submitted here (`fugue_feishu::interrupt`).
    pub(crate) last_prompt: Arc<fugue_feishu::interrupt::LastPrompt>,
    /// The agent launched here is not to ask whether its folder is trusted (`agent_launch/folder_trust`).
    pub(crate) folder_trust: crate::agent_launch::folder_trust::FolderTrust,
}

// These two variables belong to a single new PTY. Keeping them out of the typed
// command prevents both shell history and terminal capture from recording a grant.
tokio::task_local! {
    pub(crate) static TRIGGER_ENV: (String, String);
}

impl BlockActor {
    pub fn spawn(
        state: Arc<ServerState>,
        block_id: String,
        window_id: String,
        session_id: String,
        cwd: PathBuf,
        command: Option<Vec<String>>,
        label: Option<String>,
        cols: u16,
        rows: u16,
    ) -> Result<Arc<Self>> {
        let cols = cols.max(2);
        let rows = rows.max(2);
        let vt = HeadlessTerminal::new(cols, rows, DEFAULT_SCROLLBACK_BYTES)
            .map_err(|e| anyhow!("vt init failed: {e}"))?;

        let mut env = HashMap::new();
        // A program started directly (`fugue split/run/window new -- cmd`) gets the user's full
        // login-shell environment (proxies, LANG, nvm, Homebrew…), as if typed in a terminal; a
        // shell loads it itself. Fugue's own variables below override it.
        if command.as_ref().is_some_and(|argv| !argv.is_empty()) {
            for (key, value) in crate::terminal_env::login_environment() {
                env.insert(key, value);
            }
        }
        let _ = TRIGGER_ENV.try_with(|(id, token)| {
            state.feishu().register_trigger_pane(&block_id);
            env.insert("FUGUE_TRIGGER_ID".into(), id.clone());
            env.insert("FUGUE_TRIGGER_SESSION_TOKEN".into(), token.clone());
        });
        env.insert("FUGUE_PANE".to_string(), block_id.clone());
        env.insert("FUGUE_BLOCK".to_string(), block_id.clone());
        env.insert("FUGUE_SESSION".to_string(), session_id.clone());
        if let Some(sock) = state.control_socket_path() {
            env.insert("FUGUE_SOCKET".to_string(), sock);
        }
        if let Some(srv_sock) = state.server_socket_path() {
            env.insert("FUGUE_SERVER_SOCKET".to_string(), srv_sock);
        }
        // Where the agent's status line command (`fugue __internal statusline`) leaves its report
        // for this server's card footers.
        env.insert("FUGUE_STATUSLINE_DIR".to_string(), state.statusline_dir.to_string_lossy().into_owned());
        for (key, value) in crate::terminal_env::cli_environment() {
            env.insert(key, value);
        }
        // A Codex/TRAE terminal UI runs on the hosted app-server (`app_server/`).
        let command = crate::app_server::prepare_block(&state, &block_id, &cwd, command, &mut env);

        let program_default = command
            .as_ref()
            .and_then(|v| v.first())
            .and_then(|s| std::path::Path::new(s).file_name())
            .map(|s| {
                let raw = s.to_string_lossy().into_owned();
                if cfg!(windows) {
                    raw.strip_suffix(".exe")
                        .or_else(|| raw.strip_suffix(".EXE"))
                        .unwrap_or(&raw)
                        .to_string()
                } else {
                    raw
                }
            })
            .unwrap_or_else(fugue_pty::default_shell_program_name);
        // The command is the first program's argv; the process poll reads it again on a change.
        let argv: Vec<String> = command
            .iter()
            .flatten()
            .take(fugue_pty::MAX_ARGV)
            .cloned()
            .collect();

        let request = SpawnRequest {
            shell: None,
            command,
            cwd: cwd.clone(),
            cols,
            rows,
            cell_width: 9,
            cell_height: 20,
            env,
            shell_integration_dir: state.shell_integration_dir.clone(),
        };
        // In a PTY holder when the server has them (the program then outlives the server), else
        // started here as before; a holder that cannot start falls back to that too.
        let backend = match holders::spawn(&state, &block_id, &session_id, &window_id, label.as_deref(), &request) {
            Some(attach) => Backend::Holder(attach),
            None => Backend::Direct(PtyHandle::spawn(request)?),
        };
        let pid = backend.pid();
        let has_master = backend.has_master();

        let mut meta = BlockMetadata {
            block_id: block_id.clone(),
            window_id,
            session_id,
            title: program_default.clone(),
            label,
            program_name: program_default,
            cwd: cwd.to_string_lossy().into_owned(),
            cols,
            rows,
            cell_width: 9,
            cell_height: 20,
            pid,
            foreground_group: pid,
            starting: false,
            exited: None,
            statuses: BTreeMap::new(),
            osc_title_group: pid,
            last_polled_cwd: String::new(),
            osc7_cwd_seen: false,
            activity: ActivityMachine::new(Utc::now().timestamp_millis(), false),
            activity_watch: Arc::new(ActivityWatch::default()),
            argv,
            program_shown: String::new(),
            foreground_pid: pid,
            // The program has just been started: whatever it is, it has drawn nothing yet.
            entered_tui: has_master.then_some(false),
            agent_title: None,
            agent_resume: None,
            own_command: Default::default(),
            last_user_input_ms: None,
            restored_at_ms: None,
        };
        let facts = meta.process_facts();
        meta.feed_activity(vec![Signal::Process(facts)]);
        let vt = VtState { terminal: vt, output_seq: 0, subscribers: HashMap::new() };
        Self::assemble(state, block_id, meta, vt, backend)
    }

    /// The actor for `meta` and `vt`, run by `backend`: its output reader and its process poll.
    fn assemble(
        state: Arc<ServerState>,
        block_id: String,
        meta: BlockMetadata,
        vt: VtState,
        backend: Backend,
    ) -> Result<Arc<Self>> {
        let activity_watch = Arc::clone(&meta.activity_watch);
        let (raw_tx, _) = broadcast::channel(RAW_BROADCAST_CAPACITY);
        let mut direct_reader = None;
        let mut holder_start = None;
        let (writer, master, child, master_fd, holder_backed): (
            Option<Box<dyn Write + Send>>,
            Option<PtyMaster>,
            Option<Box<dyn portable_pty::Child + Send + Sync>>,
            Option<i32>,
            bool,
        ) = match backend {
            Backend::Direct(handle) => {
                let fd = handle.master_raw_fd();
                direct_reader = Some(handle.reader);
                (Some(handle.writer), Some(PtyMaster::Direct(handle.master)), Some(handle.child), fd, false)
            }
            Backend::Holder(attach) => {
                let (parts, start) = attach.open()?;
                holder_start = Some(start);
                (Some(parts.writer), Some(PtyMaster::Holder(parts.master)), None, parts.master_fd, true)
            }
            Backend::Ended => (None, None, None, None, false),
        };
        let ended = !holder_backed && child.is_none();

        let actor = Arc::new(Self {
            id: block_id,
            vt: Mutex::new(vt),
            final_retry: Default::default(),
            pty_writer: Mutex::new(writer),
            pty_master: Mutex::new(master),
            child: Mutex::new(child),
            master_fd,
            holder_backed,
            holder: Mutex::new(None),
            frozen: std::sync::atomic::AtomicBool::new(false),
            handing_over: std::sync::atomic::AtomicBool::new(false),
            meta: RwLock::new(meta),
            raw_tx,
            closed: AtomicU64::new(0),
            log_tail: Mutex::new(None),
            todo_reader: Mutex::new(None),
            activity_watch,
            agent_meta: Mutex::new(Default::default()),
            hook_session: Mutex::new(Default::default()),
            hook_reply: Mutex::new(None),
            own_run: Default::default(),
            meta_throttle: Default::default(),
            last_prompt: Default::default(),
            folder_trust: Default::default(),
        });
        state.ensure_activity_pump();

        if let Some(reader) = direct_reader {
            // Dedicated PTY reader thread
            let reader_actor = Arc::clone(&actor);
            let reader_state = Arc::clone(&state);
            // A burst at a time: a program's single write reaches every client in one frame
            // (`BurstReader`), so none draws it half done.
            let mut reader = BurstReader::new(reader, master_fd);
            std::thread::Builder::new()
                .name(format!("pty-read-{}", &reader_actor.id))
                .spawn(move || {
                    loop {
                        match reader.read_burst() {
                            Ok([]) => break,
                            Ok(burst) => {
                                reader_actor.handle_output(&reader_state, None, burst, Quiet::No);
                            }
                            Err(err) => {
                                debug!(block_id = %reader_actor.id, error = %err, "PTY reader ended");
                                break;
                            }
                        }
                    }
                    reader_actor.check_child_exit(&reader_state, true);
                })?;
        }
        if let Some(start) = holder_start {
            holders::start(&actor, &state, start)?;
        }
        if ended {
            return Ok(actor);
        }

        // Lightweight process metadata & exit poll task (offloaded to blocking pool with fast-path)
        let poll_actor = Arc::clone(&actor);
        let poll_state = Arc::clone(&state);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(std::time::Duration::from_millis(500));
            let mut tick: u64 = 0;
            loop {
                interval.tick().await;
                if poll_actor.is_closed() {
                    break;
                }
                tick = tick.wrapping_add(1);
                let actor_bg = Arc::clone(&poll_actor);
                let state_bg = Arc::clone(&poll_state);
                let should_stop = tokio::task::spawn_blocking(move || {
                    if actor_bg.check_child_exit(&state_bg, false) {
                        return true;
                    }
                    actor_bg.refresh_process_info(&state_bg, tick);
                    actor_bg.resync_lagging_subscribers();
                    // The agent's conversation title, when its inputs changed or a refresh is due
                    // (`agent_meta.rs`; cached lookups, a few stats when nothing changed).
                    actor_bg.refresh_agent_meta(&state_bg);
                    actor_bg.refresh_own_command(&state_bg);
                    if tick % 2 == 0 {
                        // Once a second: what Claude Code's log says (only for a Claude Code block),
                        // and a Codex/TRAE/Cursor/Antigravity block's to-do list. File and SQLite
                        // reads (a first read can take a few hundred ms), so off the async workers.
                        actor_bg.refresh_agent_log(&state_bg);
                        actor_bg.refresh_agent_todos(&state_bg);
                        // Prompts typed into Antigravity or Cursor that an interrupt left waiting:
                        // sent once the agent rests (`typed_queue`), on a thread of its own too.
                        if fugue_feishu::typed_queue::has_waiting(&actor_bg.id) {
                            let bridge = StateBridge(Arc::clone(&state_bg));
                            if fugue_feishu::typed_queue::due(&bridge, &actor_bg.id) {
                                let id = actor_bg.id.clone();
                                std::thread::spawn(move || {
                                    if let Err(why) = fugue_feishu::typed_queue::send_left(&bridge, &id) {
                                        tracing::info!(block = %id, why, "prompts left waiting by an interrupt were not sent");
                                    }
                                });
                            }
                        }
                        // A prompt the server handed to Codex's/TRAE's queue, left there by an
                        // interrupted turn: sent once the agent rests (`queue_after_interrupt`),
                        // on a thread of its own (it waits up to seconds for the agent).
                        if fugue_feishu::queue_after_interrupt::has_waiting(&actor_bg.id) {
                            let bridge = StateBridge(Arc::clone(&state_bg));
                            if let Some((block, text)) = fugue_feishu::queue_after_interrupt::due(&bridge, &actor_bg.id) {
                                std::thread::spawn(move || {
                                    let _ = fugue_feishu::queue_after_interrupt::send_now(&bridge, &block, &text, true);
                                });
                            }
                        }
                    }
                    false
                })
                .await
                .unwrap_or(true);
                if should_stop {
                    poll_actor.retry_final_snapshot();
                    break;
                }
            }
        });

        Ok(actor)
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire) != 0
    }

    /// Output from the terminal: into the server's terminal, to every subscriber and auxiliary
    /// listener, then its effects. `seq`: the sequence number of its first byte, when a holder
    /// numbers the output (overlap with what was taken already is skipped, a gap is jumped).
    pub(crate) fn handle_output(&self, state: &ServerState, seq: Option<u64>, data: &[u8], quiet: Quiet) {
        if data.is_empty() || self.is_closed() {
            return;
        }
        let (mut effects, skip) = {
            let mut vt = self.vt.lock();
            if self.frozen.load(Ordering::Acquire) {
                return;
            }
            let skip = match seq {
                None => 0,
                Some(first) => {
                    let end = first + data.len() as u64;
                    if end <= vt.output_seq {
                        return;
                    }
                    if first > vt.output_seq {
                        debug!(block_id = %self.id, from = vt.output_seq, to = first, "output the holder no longer had is missing");
                        vt.output_seq = first;
                    }
                    (vt.output_seq - first) as usize
                }
            };
            let data = &data[skip..];
            let effects = vt.terminal.write(data);
            vt.output_seq = vt.output_seq.saturating_add(data.len() as u64);
            let seq = vt.output_seq;
            let mut dropped = Vec::new();
            if !vt.subscribers.is_empty() {
                // Pack once and share the Bytes buffer zero-copy across all subscribers.
                let shared_payload = Frame::pty_output_payload(seq, data);
                for (&sub_key, sub) in vt.subscribers.iter_mut() {
                    if sub.lagging {
                        continue;
                    }
                    let frame = Frame::new(
                        FrameKind::PtyOutput,
                        sub.stream_id,
                        shared_payload.clone(),
                    );
                    match sub.tx.try_send(frame) {
                        Ok(()) => {}
                        Err(mpsc::error::TrySendError::Full(_)) => {
                            warn!(block_id = %self.id, sub_id = sub_key.0, stream_id = sub_key.1, "a subscriber fell behind; it gets a fresh snapshot when its queue has room");
                            sub.lagging = true;
                        }
                        Err(mpsc::error::TrySendError::Closed(_)) => {
                            dropped.push(sub_key);
                        }
                    }
                }
            }
            for id in &dropped {
                vt.subscribers.remove(id);
            }
            self.resync_lagging_locked(&mut vt);
            (effects, skip)
        };
        let data = &data[skip..];
        match quiet {
            Quiet::No => {}
            Quiet::Replies => effects.pty_replies.clear(),
            Quiet::Replay => {
                effects.pty_replies.clear();
                effects.bell_count = 0;
                effects.clipboard_writes.clear();
                effects.notifications.clear();
                effects.progress_reports.clear();
            }
        }

        // Only allocate and broadcast raw bytes when an auxiliary listener (Web Terminal / Feishu) is attached.
        if self.raw_tx.receiver_count() > 0 {
            let _ = self.raw_tx.send(data.to_vec());
        }
        self.activity_watch.note_output();

        // Authoritative DSR/DA/size reply back to PTY
        for reply in &effects.pty_replies {
            let _ = self.write_input(reply);
        }

        self.apply_vt_effects(state, effects);
    }

    fn apply_vt_effects(&self, state: &ServerState, effects: VtEffects) {
        // A change of the title alone is coalesced (`meta_throttle`); any other goes out at once.
        let mut meta_changed = false;
        let mut title_changed = false;
        let shell_marks = shell_signals(&effects);
        let fresh_process = if effects.title.is_some() {
            let (pid, tracked_group) = {
                let meta = self.meta.read();
                (meta.pid, meta.foreground_group)
            };
            let group_changed_on_tty = {
                #[cfg(unix)]
                {
                    self.master_fd
                        .map(|fd| unsafe { libc::tcgetpgrp(fd) })
                        .is_some_and(|g| g > 0 && g != tracked_group)
                }
                #[cfg(not(unix))]
                {
                    let _ = tracked_group;
                    false
                }
            };
            if pid > 0 && group_changed_on_tty {
                Some(inspect_process(self.master_fd, pid))
            } else {
                None
            }
        } else {
            None
        };

        let (session_id, window_id, transition) = {
            let mut meta = self.meta.write();
            if let Some(info) = fresh_process {
                if apply_process_snapshot(&mut meta, info, cfg!(windows)) {
                    meta_changed = true;
                }
            }
            if let Some(title) = effects.title {
                meta.osc_title_group = meta.foreground_group;
                if title.is_empty() {
                    if !meta.program_name.is_empty() && meta.title != meta.shown_program() {
                        meta.title = meta.shown_program().to_string();
                        title_changed = true;
                    }
                } else if meta.title != title {
                    meta.title = title;
                    title_changed = true;
                    meta.apply_quick_agent_title();
                }
            }
            if let Some(pwd) = effects.pwd {
                let normalized = parse_file_url_or_path(&pwd);
                meta.osc7_cwd_seen = true;
                if !normalized.is_empty() && meta.cwd != normalized {
                    meta.cwd = normalized;
                    meta_changed = true;
                }
            }
            // A terminal UI sets its input mode before it draws: asked on its output, an agent
            // is known as it shows up instead of on the next process poll.
            if self.note_terminal_ui(&mut meta) {
                meta_changed = true;
            }
            let mut signals = Vec::new();
            if meta_changed || title_changed {
                signals.push(Signal::Process(meta.process_facts()));
            }
            signals.extend(shell_marks.into_iter().flatten());
            if apply_status_effects(&mut meta.statuses, effects.prompt_started, effects.statuses) {
                meta_changed = true;
                signals.push(Signal::Records(meta.statuses.clone()));
            }
            let transition = if signals.is_empty() {
                None
            } else {
                meta.feed_activity(signals)
            };
            (meta.session_id.clone(), meta.window_id.clone(), transition)
        };

        if effects.bell_count > 0 {
            state.emit_event(
                "terminal.bell",
                Some(session_id.clone()),
                Some(window_id.clone()),
                Some(self.id.clone()),
                json!({ "count": effects.bell_count }),
            );
        }
        for clip in effects.clipboard_writes {
            state.emit_event(
                "terminal.clipboard_written",
                Some(session_id.clone()),
                Some(window_id.clone()),
                Some(self.id.clone()),
                json!({ "text": clip }),
            );
        }
        for (st, prog) in effects.progress_reports {
            state.emit_event(
                "terminal.progress_report",
                Some(session_id.clone()),
                Some(window_id.clone()),
                Some(self.id.clone()),
                json!({ "state": st, "progress": prog }),
            );
        }
        for notice in effects.notifications {
            state.emit_event(
                "terminal.notification",
                Some(session_id.clone()),
                Some(window_id.clone()),
                Some(self.id.clone()),
                json!({ "title": notice.title, "body": notice.body }),
            );
        }

        if meta_changed || transition.is_some() {
            self.broadcast_meta(state);
        } else if title_changed
            && self
                .meta_throttle
                .title_changed(meta_throttle::now_ms(), state.title_meta_interval_ms())
        {
            self.broadcast_meta(state);
        }
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
    }

    /// Sends a title the block held back (`meta_throttle`) once it is due. The activity pump
    /// calls it on every pass.
    fn flush_held_title(&self, state: &ServerState) {
        if self.meta_throttle.take_due(meta_throttle::now_ms()) {
            self.broadcast_meta(state);
        }
    }

    /// Asks the terminal whether the foreground program has entered its terminal UI, as long as
    /// that is awaited (`BlockMetadata::awaits_tui`): three ioctls then, none for a shell or for
    /// a program that already has. True when it now has.
    fn note_terminal_ui(&self, meta: &mut BlockMetadata) -> bool {
        if !meta.awaits_tui()
            || fugue_pty::foreground_reads_raw_input(self.master_fd, meta.foreground_group) != Some(true)
        {
            return false;
        }
        meta.entered_tui = Some(true);
        true
    }

    fn refresh_process_info(&self, state: &ServerState, tick: u64) {
        let (pid, tracked_group, osc7_cwd_seen) = {
            let meta = self.meta.read();
            (meta.pid, meta.foreground_group, meta.osc7_cwd_seen)
        };
        if pid <= 0 {
            return;
        }
        // Fast path on Unix: tcgetpgrp(master_fd) is a ~1us ioctl. When the foreground process
        // group is unchanged and OSC 7 already reports cwd, only re-run full libproc/procfs
        // inspection every 4th tick (2s) instead of every 500ms.
        #[cfg(unix)]
        if osc7_cwd_seen && tick % 4 != 0 {
            if let Some(fd) = self.master_fd {
                let fg = unsafe { libc::tcgetpgrp(fd) };
                if fg > 0 && fg == tracked_group {
                    // Nothing to inspect but the terminal's input mode; the activity timers (the
                    // sent-prompt hold) still run on every 500 ms tick.
                    let (entered, transition) = {
                        let mut meta = self.meta.write();
                        let entered = self.note_terminal_ui(&mut meta);
                        let signals = if entered {
                            vec![Signal::Process(meta.process_facts())]
                        } else {
                            Vec::new()
                        };
                        (entered, meta.feed_activity(signals))
                    };
                    if entered || transition.is_some() {
                        self.broadcast_meta(state);
                    }
                    if let Some(t) = transition {
                        self.publish_activity(state, t);
                    }
                    return;
                }
            }
        }
        #[cfg(not(unix))]
        let _ = (tracked_group, osc7_cwd_seen, tick);

        let info = inspect_process(self.master_fd, pid);
        let (mut changed, snap_for_agent_cwd) = {
            let mut meta = self.meta.write();
            let c = apply_process_snapshot(&mut meta, info, cfg!(windows));
            let need_agent_cwd = tick % 4 == 0 || c;
            let snap = if need_agent_cwd {
                Some(meta.to_snapshot(0))
            } else {
                None
            };
            (c, snap)
        };
        if let Some(snap) = snap_for_agent_cwd {
            if let Some(agent_cwd) = fugue_feishu::codex_lookup::effective_codex_cwd(&snap) {
                let mut meta = self.meta.write();
                if meta.cwd != agent_cwd {
                    meta.cwd = agent_cwd;
                    changed = true;
                }
            }
        }
        let transition = {
            let mut meta = self.meta.write();
            // Also runs the activity timers (the sent-prompt hold) on this 500 ms poll.
            let signals = if changed {
                vec![Signal::Process(meta.process_facts())]
            } else {
                Vec::new()
            };
            meta.feed_activity(signals)
        };
        if changed || transition.is_some() {
            self.broadcast_meta(state);
        }
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
    }

    /// Whether the program has exited (then the process poll stops). A program the server
    /// started is waited for here; a holder's exit comes from the holder (`state/holders.rs`).
    fn check_child_exit(&self, state: &ServerState, blocking: bool) -> bool {
        if self.holder_backed {
            return self.meta.read().exited.is_some();
        }
        let mut guard = self.child.lock();
        let Some(child) = guard.as_mut() else {
            return true;
        };
        let status = if blocking {
            child.wait().ok()
        } else {
            child.try_wait().ok().flatten()
        };
        if let Some(exit_status) = status {
            let code = exit_status.exit_code() as i32;
            *guard = None;
            drop(guard);
            self.apply_exit(state, code);
            return true;
        }
        false
    }

    /// The program exited with `code`: the block shows it, clients hear it
    /// (`terminal.child_exited`). False when it was known already.
    pub(crate) fn apply_exit(&self, state: &ServerState, code: i32) -> bool {
        let (session_id, window_id, transition) = {
            let mut meta = self.meta.write();
            if meta.exited.is_some() {
                return false;
            }
            meta.exited = Some(code);
            meta.statuses.retain(|_, v| v.state == 2 || v.state == 4);
            let records = meta.statuses.clone();
            let transition = meta.feed_activity(vec![Signal::Exit(code), Signal::Records(records)]);
            (meta.session_id.clone(), meta.window_id.clone(), transition)
        };
        self.broadcast_meta(state);
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
        state.emit_event(
            "terminal.child_exited",
            Some(session_id),
            Some(window_id),
            Some(self.id.clone()),
            json!({ "exit_code": code }),
        );
        true
    }

    fn broadcast_meta(&self, state: &ServerState) {
        // Before the read: this broadcast carries a title held until now.
        self.meta_throttle.sent(meta_throttle::now_ms());
        let payload = self.meta.read().to_meta_payload();
        let (session_id, window_id) = {
            let m = self.meta.read();
            (m.session_id.clone(), m.window_id.clone())
        };
        if let Ok(frame) = Frame::json(FrameKind::BlockMeta, 0, &payload) {
            let vt = self.vt.lock();
            for sub in vt.subscribers.values().filter(|s| !s.lagging) {
                let mut f = frame.clone();
                f.stream_id = sub.stream_id;
                let _ = sub.tx.try_send(f);
            }
        }
        state.emit_event(
            "block.meta_changed",
            Some(session_id),
            Some(window_id),
            Some(self.id.clone()),
            serde_json::to_value(&payload).unwrap_or(Value::Null),
        );
    }

    /// A client showed this terminal's reports: its done, blocked and error reports are seen, for
    /// every client (`block.meta_changed`), and so is its activity's attention
    /// (`block.activity_changed`). False when there was nothing new to mark.
    pub fn mark_statuses_seen(&self, state: &ServerState) -> bool {
        let (records_changed, transition) = {
            let mut meta = self.meta.write();
            let records_changed = mark_attention_seen(&mut meta.statuses);
            (records_changed, meta.feed_activity(vec![Signal::Seen]))
        };
        let changed = records_changed || transition.is_some();
        if changed {
            self.broadcast_meta(state);
        }
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
        changed
    }

    /// Tells every client the block's activity changed (`block.activity_changed`), with its
    /// window's rollup and what it was before. Call with no lock of this block held.
    fn publish_activity(&self, state: &ServerState, transition: Transition) {
        let (session_id, window_id) = {
            let m = self.meta.read();
            (m.session_id.clone(), m.window_id.clone())
        };
        let quota_agent = transition
            .activity
            .agent
            .as_ref()
            .and_then(|a| crate::agent_quota::AgentQuotaStore::supported_agent(a.as_str()));
        let quota_trigger = matches!(
            transition.activity.phase,
            fugue_protocol::Phase::Done | fugue_protocol::Phase::Idle | fugue_protocol::Phase::Blocked
        );
        let payload = ActivityChangedPayload {
            block_id: self.id.clone(),
            session_id: session_id.clone(),
            window_id: window_id.clone(),
            activity: transition.activity,
            window_activity: state.window_activity(&window_id),
            prev: transition.prev,
            todos_changed: transition.todos_changed,
        };
        state.emit_event(
            "block.activity_changed",
            Some(session_id),
            Some(window_id),
            Some(self.id.clone()),
            serde_json::to_value(&payload).unwrap_or(Value::Null),
        );
        if quota_trigger {
            if let Some(agent) = quota_agent {
                state.schedule_agent_quota_refresh(agent);
            }
        }
    }

    /// The block's activity, and with `debug` the machine's inputs and the rule that decided.
    pub fn activity(&self, debug: bool) -> (fugue_protocol::BlockActivity, Option<Value>) {
        let meta = self.meta.read();
        let inputs = debug.then(|| {
            let mut inputs = meta.activity.debug();
            inputs["screen_reads"] = json!(self.activity_watch.reads());
            inputs
        });
        (meta.activity.activity().clone(), inputs)
    }

    pub fn snapshot(&self) -> BlockSnapshot {
        let seq = self.vt.lock().output_seq;
        self.meta.read().to_snapshot(seq)
    }

    pub fn set_label(&self, state: &ServerState, label: Option<String>) {
        {
            let mut meta = self.meta.write();
            meta.label = label.filter(|s| !s.trim().is_empty());
        }
        self.broadcast_meta(state);
    }

    pub fn update_placement(&self, session_id: String, window_id: String) {
        let mut meta = self.meta.write();
        meta.session_id = session_id;
        meta.window_id = window_id;
    }

    pub fn write_input(&self, data: &[u8]) -> Result<()> {
        if data.is_empty() || self.is_closed() {
            return Ok(());
        }
        let mut guard = self.pty_writer.lock();
        let Some(writer) = guard.as_mut() else {
            return Err(anyhow!("block PTY writer is closed"));
        };
        writer.write_all(data)?;
        writer.flush()?;
        Ok(())
    }

    /// Resizes the PTY and the server's terminal, then tells every subscriber (the asking client
    /// too) the size now in force, in order with the output. Several clients share one PTY
    /// (Fugue, Fugue Mobile, the Feishu web terminal), and the last one to ask sets its size:
    /// a client that is not told keeps drawing the program's redraws for another client's size
    /// on its own grid, which garbles its screen until something resizes the PTY again.
    pub fn resize(&self, cols: u16, rows: u16, cell_width: u32, cell_height: u32) -> Result<()> {
        let cols = cols.max(2);
        let rows = rows.max(2);
        let cw = cell_width.max(1);
        let ch = cell_height.max(1);
        let mut notice = self.meta.read().to_meta_payload();
        notice.pty_size = Some(PtySizePayload {
            cols,
            rows,
            cell_width: cw,
            cell_height: ch,
        });
        let notice = Frame::json(FrameKind::BlockMeta, 0, &notice)?;

        let mut vt = self.vt.lock();
        let unchanged = {
            let meta = self.meta.read();
            meta.cols == cols && meta.rows == rows && meta.cell_width == cw && meta.cell_height == ch
        };
        if !unchanged {
            vt.terminal
                .resize(cols, rows, cw, ch)
                .map_err(|e| anyhow!("{e}"))?;
            if let Some(master) = self.pty_master.lock().as_ref() {
                master.resize(portable_pty::PtySize {
                    rows,
                    cols,
                    pixel_width: cols.saturating_mul(cw.min(u16::MAX as u32) as u16),
                    pixel_height: rows.saturating_mul(ch.min(u16::MAX as u32) as u16),
                });
            }
            let mut meta = self.meta.write();
            meta.cols = cols;
            meta.rows = rows;
            meta.cell_width = cw;
            meta.cell_height = ch;
        }
        // Under the terminal lock, so no output frame can slip between the resize and the notice.
        let mut dropped = Vec::new();
        for (&key, sub) in vt.subscribers.iter_mut() {
            // A lagging subscriber's fresh snapshot carries the new size.
            if sub.lagging {
                continue;
            }
            let mut frame = notice.clone();
            frame.stream_id = sub.stream_id;
            match sub.tx.try_send(frame) {
                Ok(()) => {}
                Err(mpsc::error::TrySendError::Full(_)) => {
                    warn!(block_id = %self.id, sub_id = key.0, stream_id = key.1, "a subscriber fell behind; it gets a fresh snapshot when its queue has room");
                    sub.lagging = true;
                }
                Err(mpsc::error::TrySendError::Closed(_)) => dropped.push(key),
            }
        }
        for key in &dropped {
            vt.subscribers.remove(key);
        }
        Ok(())
    }

    pub fn reset(&self) {
        self.vt.lock().terminal.reset();
    }

    pub fn format_plain(&self, trim: bool, unwrap: bool) -> Result<String> {
        let vt = self.vt.lock();
        vt.terminal
            .format_plain(trim, unwrap)
            .map_err(|e| anyhow!("{e}"))
    }

    pub fn format_viewport(&self, trim: bool) -> Result<String> {
        let vt = self.vt.lock();
        vt.terminal
            .viewport_plain(trim)
            .map_err(|e| anyhow!("{e}"))
    }

    pub fn format_vt(&self) -> Result<Vec<u8>> {
        let vt = self.vt.lock();
        vt.terminal.format_vt().map_err(|e| anyhow!("{e}"))
    }

    /// `format_vt` without the scrollback, whose cursor position counts from its first line.
    pub fn format_screen_vt(&self) -> Result<Vec<u8>> {
        let vt = self.vt.lock();
        vt.terminal.format_screen_vt().map_err(|e| anyhow!("{e}"))
    }

    /// The terminal as it is now, for stream `stream_id`: SnapshotBegin, its chunks, SnapshotReady
    /// (at `output_seq`, so every later `PtyOutput` frame comes after it).
    fn snapshot_frames(
        &self,
        vt: &mut VtState,
        stream_id: u32,
        format: SnapshotFormat,
        capacity: usize,
    ) -> Result<Vec<Frame>> {
        let seq = vt.output_seq;
        let (cols, rows) = vt.terminal.dimensions();
        let mut prompts = None;
        let mut wire_format = format;
        let bytes = match format {
            SnapshotFormat::Ghostsnp => vt.terminal.encode_snapshot().map_err(|e| anyhow!("{e}"))?,
            SnapshotFormat::Vt | SnapshotFormat::VtImages => {
                // The normal screen's prompts (an alternate screen has none worth jumping to).
                if !vt.terminal.is_alt_screen() {
                    let (marks, total) = vt.terminal.prompt_rows();
                    let top = total as i64 - rows as i64;
                    prompts = Some(marks.into_iter().map(|r| r as i64 - top).collect());
                }
                let mut text = vt.terminal.format_vt().map_err(|e| anyhow!("{e}"))?;
                // Both views are produced under the same VT lock at the
                // same output sequence, including on slow-reader resync.
                wire_format = SnapshotFormat::Vt;
                if format == SnapshotFormat::VtImages && vt.terminal.has_graphics() {
                    if let Ok(snapshot) = vt.terminal.encode_snapshot() {
                        if fugue_protocol::vt_images::append(
                            &mut text, &snapshot, vt.terminal.is_alt_screen(), rows,
                        ) {
                            wire_format = SnapshotFormat::VtImages;
                        }
                    }
                }
                text
            }
        };
        let mut frames = vec![Frame::json(
            FrameKind::SnapshotBegin,
            stream_id,
            &SnapshotBeginPayload {
                block_id: self.id.clone(),
                stream_id,
                seq,
                format: wire_format,
                cols,
                rows,
                total_bytes: bytes.len(),
                prompts,
            },
        )?];
        let chunk_size = snapshot_chunk_size(bytes.len(), capacity)?;
        frames.extend(bytes.chunks(chunk_size).map(|c| Frame::new(FrameKind::SnapshotChunk, stream_id, c.to_vec())));
        frames.push(Frame::json(
            FrameKind::SnapshotReady,
            stream_id,
            &SnapshotReadyPayload { block_id: self.id.clone(), stream_id, seq },
        )?);
        frames.push(Frame::json(FrameKind::BlockMeta, stream_id, &self.meta.read().to_meta_payload())?);
        Ok(frames)
    }

    /// Subscribers that fell behind get the terminal as it is now, a fresh snapshot their
    /// clients apply in place of what they missed, once their queues have room for all of it;
    /// then live output resumes. Runs with each output and on the block's poll, so a terminal
    /// that went quiet catches up too.
    pub fn resync_lagging_subscribers(&self) {
        let mut vt = self.vt.lock();
        self.resync_lagging_locked(&mut vt);
    }

    // No output or process poll wakes an exited terminal. Keep retrying only
    // while it has a waiting reader, without keeping the block alive.
    fn retry_final_snapshot(self: &Arc<Self>) {
        let vt = self.vt.lock();
        if !vt.subscribers.values().any(|s| s.lagging) || self.final_retry.swap(true, Ordering::AcqRel) {
            return;
        }
        let actor = Arc::downgrade(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(std::time::Duration::from_millis(500)).await;
                let Some(block) = actor.upgrade() else { break };
                if block.is_closed() {
                    break;
                }
                let pending = tokio::task::spawn_blocking(move || {
                    let mut vt = block.vt.lock();
                    block.resync_lagging_locked(&mut vt);
                    let pending = vt.subscribers.values().any(|s| s.lagging);
                    if !pending {
                        block.final_retry.store(false, Ordering::Release);
                    }
                    pending
                }).await;
                if !matches!(pending, Ok(true)) {
                    break;
                }
            }
        });
    }

    fn resync_lagging_locked(&self, vt: &mut VtState) {
        vt.subscribers.retain(|_, s| !s.lagging || !s.tx.is_closed());
        let lagging: Vec<(u64, u32)> = vt
            .subscribers
            .iter()
            .filter(|(_, s)| s.lagging && s.tx.capacity() >= RESYNC_MIN_FREE_SLOTS.min(s.tx.max_capacity() / 2).max(1))
            .map(|(k, _)| *k)
            .collect();
        for key in lagging {
            let (stream_id, format, tx) = match vt.subscribers.get(&key) {
                Some(s) => (s.stream_id, s.format, s.tx.clone()),
                None => continue,
            };
            let Ok(frames) = self.snapshot_frames(vt, stream_id, format, tx.max_capacity()) else { continue };
            match queue_snapshot(&tx, frames) {
                Ok(true) => {
                    if let Some(sub) = vt.subscribers.get_mut(&key) {
                        sub.lagging = false;
                    }
                    info!(block_id = %self.id, sub_id = key.0, stream_id = key.1, "a subscriber that fell behind is back with a fresh snapshot");
                }
                Err(_) => {
                    vt.subscribers.remove(&key);
                }
                Ok(false) => {}
            }
        }
    }

    pub fn subscribe_raw(&self) -> broadcast::Receiver<Vec<u8>> {
        self.raw_tx.subscribe()
    }

    /// Atomically captures a snapshot (`GHOSTSNP` or `VT`) at `output_seq` and registers
    /// the subscriber so all subsequent `PtyOutput` frames have `seq > snapshot_seq`.
    pub fn subscribe_framed(
        self: &Arc<Self>,
        sub_id: u64,
        stream_id: u32,
        format: SnapshotFormat,
        tx: mpsc::Sender<Frame>,
    ) -> Result<()> {
        let lagging = {
            let mut vt = self.vt.lock();
            // A partial initial snapshot leaves the client waiting for Ready
            // forever. Use the same all-or-nothing rule as a slow-reader resync.
            let frames = self.snapshot_frames(&mut vt, stream_id, format, tx.max_capacity())?;
            let lagging = !queue_snapshot(&tx, frames)?;
            vt.subscribers.insert(
                (sub_id, stream_id),
                BlockSubscriber { stream_id, tx, format, lagging },
            );
            lagging
        };
        if lagging && self.meta.read().exited.is_some() {
            self.retry_final_snapshot();
        }
        Ok(())
    }

    /// Every subscriber, taken off this block (to be given to the block that replaces it).
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) fn take_subscribers(&self) -> Vec<(u64, u32, SnapshotFormat, mpsc::Sender<Frame>)> {
        self.vt
            .lock()
            .subscribers
            .drain()
            .map(|((sub_id, stream_id), s)| (sub_id, stream_id, s.format, s.tx))
            .collect()
    }

    pub fn unsubscribe_framed(&self, sub_id: u64, stream_id: u32) {
        self.vt.lock().subscribers.remove(&(sub_id, stream_id));
    }

    pub fn unsubscribe_subscriber(&self, sub_id: u64) {
        self.vt.lock().subscribers.retain(|k, _| k.0 != sub_id);
    }

    /// The connections streaming this block.
    pub fn subscriber_ids(&self) -> Vec<u64> {
        self.vt.lock().subscribers.keys().map(|k| k.0).collect()
    }

    pub fn is_alt_screen(&self) -> bool {
        self.vt.lock().terminal.is_alt_screen()
    }

    /// True when the program in this terminal has enabled DEC mode 2004 (bracketed paste).
    pub fn bracketed_paste(&self) -> bool {
        self.vt.lock().terminal.bracketed_paste()
    }

    /// Encodes text using Ghostty's paste encoder (`ghostty_paste_encode`) for this terminal's
    /// current DEC mode 2004 (bracketed paste) state.
    pub fn encode_paste(&self, data: &[u8]) -> Vec<u8> {
        self.vt.lock().terminal.encode_paste(data)
    }

    /// Ends the terminal: the program is hung up (a holder's too, which then exits).
    pub fn close(&self) {
        if self.closed.swap(1, Ordering::AcqRel) != 0 {
            return;
        }
        self.vt.lock().subscribers.clear();
        *self.pty_writer.lock() = None;
        *self.pty_master.lock() = None;
        self.hang_up_holder();
        if let Some(mut child) = self.child.lock().take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    /// Whether a PTY holder runs this block's program.
    pub fn is_holder_backed(&self) -> bool {
        self.holder_backed
    }
}

#[derive(Debug, Clone)]
struct WindowRecord {
    id: String,
    label: String,
    layout: LayoutNode,
    floating: Vec<FloatingLayerSnapshot>,
    focused_block_id: String,
    zoomed_block_id: Option<String>,
    /// The user muted this window (`window.set_muted`, `agent_meta.rs`).
    muted: bool,
    /// Its panes, most recently focused first (`WorkspaceTab.recentPaneFocus`): every focus
    /// change here ([`WindowRecord::set_focus`]) and the app's (`window.note_focus`).
    recent_focus: Vec<String>,
}

/// Advertised in `features`: windows' focus order (`recent_focus`, `window.note_focus`).
pub const FOCUS_ORDER_FEATURE: &str = "focus_order.v1";

/// How many panes a window's focus order keeps.
const RECENT_FOCUS_MAX: usize = 16;

impl WindowRecord {
    // The desktop closes in layout order. A surviving sibling at the
    // vacated index wins, then the preceding sibling at the end of a row.
    // Keep a tiled close within the tiled tree while that tree survives.
    fn close_pane(&mut self, target: &str) -> bool {
        let tiled = self.layout.contains_block(target);
        let focused = self.focused_block_id == target;
        let mut order = self.layout.block_ids();
        if !tiled && focused {
            for layer in self.floating.iter().filter(|layer| !layer.minimized) {
                order.extend(layer.layout.block_ids());
            }
        }
        let index = order.iter().position(|id| id == target).unwrap_or(0);
        if tiled {
            if let (Some(rest), true) = self.layout.remove_block(target) {
                self.layout = rest;
            } else if !self.floating.is_empty() {
                // WorkspaceSessionDomain promotes the first group, including
                // a minimized group, when the final tiled leaf disappears.
                self.layout = self.floating.remove(0).layout;
                order = self.layout.block_ids();
            } else {
                return true;
            }
        } else if let Some(i) = self.floating.iter().position(|l| l.layout.contains_block(target)) {
            let layer = &mut self.floating[i];
            if let (Some(rest), true) = layer.layout.remove_block(target) {
                layer.layout = rest;
                layer.anchors.retain(|a| a.block_id != target);
            } else {
                self.floating.remove(i);
            }
        } else {
            return false;
        }
        if focused {
            order.retain(|id| id != target);
            if let Some(next) = order.get(index).or_else(|| order.last()) {
                self.set_focus(next.clone());
            }
        }
        self.recent_focus.retain(|id| id != target);
        if self.zoomed_block_id.as_deref() == Some(target) {
            self.zoomed_block_id = None;
        }
        false
    }

    /// Focuses `block`, as the app's `WorkspaceTab.focused` does: it and the pane focused before
    /// it go first in the focus order.
    fn set_focus(&mut self, block: String) {
        if block != self.focused_block_id {
            let old = std::mem::replace(&mut self.focused_block_id, block);
            self.note_focus(&old);
        }
        let current = self.focused_block_id.clone();
        self.note_focus(&current);
    }

    /// `block` first in the focus order (focus elsewhere unchanged).
    fn note_focus(&mut self, block: &str) {
        if block.is_empty() {
            return;
        }
        self.recent_focus.retain(|id| id != block);
        self.recent_focus.insert(0, block.to_string());
        self.recent_focus.truncate(RECENT_FOCUS_MAX);
    }

    /// The focus order of the panes it still has.
    fn live_recent_focus(&self) -> Vec<String> {
        let live = self.all_block_ids();
        self.recent_focus.iter().filter(|id| live.contains(id)).cloned().collect()
    }

    fn all_block_ids(&self) -> Vec<String> {
        let mut ids = self.layout.block_ids();
        for layer in &self.floating {
            ids.extend(layer.layout.block_ids());
        }
        ids
    }
}

#[derive(Debug, Clone)]
struct SessionRecord {
    id: String,
    label: String,
    cwd: String,
    active_window_id: Option<String>,
    revision: u64,
    windows: Vec<WindowRecord>,
}

impl SessionRecord {
    // Closing or moving a tab and removing its final pane all vacate a slot.
    fn remove_window_at(&mut self, index: usize) -> WindowRecord {
        let closed = self.windows.remove(index);
        if self.active_window_id.as_ref() == Some(&closed.id) {
            self.active_window_id = self.windows.get(index).or_else(|| self.windows.last())
                .map(|window| window.id.clone());
        }
        closed
    }
}

#[derive(Default)]
struct Registry {
    sessions: Vec<SessionRecord>,
    blocks: HashMap<String, Arc<BlockActor>>,
    viewers: HashMap<u64, ConnectionViews>,
}

tokio::task_local! {
    // Also follows a framed control call into its nested legacy RPC on the blocking pool.
    pub(crate) static FOCUS_SOURCE: u64;
}

#[derive(Default)]
struct ConnectionViews {
    windows: HashMap<Uuid, String>,
    explicit_focus: HashMap<String, String>,
    // Until this connection declares its actual views, protect all its subscriptions.
    streams: HashMap<u32, String>,
    reports_views: bool,
}

impl Registry {
    fn viewed(&self, window: &str, block: &str) -> bool {
        self.viewers.values().any(|v| {
            v.windows.values().any(|id| id == window)
                || v.explicit_focus.values().any(|id| id == window)
                || v.streams.values().any(|id| id == block)
        })
    }

    fn single_pane(&self, session: &str, window: &str, block: &str) -> bool {
        self.sessions.iter().find(|s| s.id == session)
            .and_then(|s| s.windows.iter().find(|w| w.id == window))
            .is_some_and(|w| w.all_block_ids().as_slice() == [block])
    }

    fn record_focus(&mut self, session: &str, window: &str) {
        let owner = match FOCUS_SOURCE.try_with(|id| *id) {
            Ok(id) => self.viewers.get_mut(&id),
            Err(_) => Some(self.viewers.entry(0).or_default()),
        };
        if let Some(view) = owner {
            view.explicit_focus.insert(session.into(), window.into());
        }
    }

    fn forget_focus(&mut self, session: &str, window: Option<&str>) {
        for view in self.viewers.values_mut() {
            if window.is_none_or(|id| view.explicit_focus.get(session).is_some_and(|focus| focus == id)) {
                view.explicit_focus.remove(session);
            }
        }
    }
}

/// A Deck switch launches a sibling, then closes the old agent. A remote
/// client can start a turn or move either pane between inspection and close.
#[derive(serde::Deserialize)]
pub(crate) struct CloseHandoff {
    session_id: String,
    window_id: String,
    pid: i32,
    foreground_group: i32,
    program: String,
    turn: u64,
    working: bool,
    replacement: String,
    target: String,
}

impl CloseHandoff {
    fn matches(&self, old: &BlockMetadata, new: &BlockMetadata) -> bool {
        use fugue_protocol::Phase;
        let in_tab = |m: &BlockMetadata, name: &str| {
            m.session_id == self.session_id && m.window_id == self.window_id
                && m.exited.is_none() && !name.is_empty()
                && m.canonical_agent().map_or(m.shown_program(), |id| id) == name
        };
        let activity = old.activity.activity();
        old.block_id != new.block_id
            && new.block_id == self.replacement
            && in_tab(old, &self.program)
            && in_tab(new, &self.target)
            && old.pid == self.pid
            && old.foreground_group == self.foreground_group
            && activity.turn == self.turn
            && activity.phase != Phase::Blocked
            && (activity.phase != Phase::Working || self.working)
    }
}

pub struct ServerState {
    /// The persistent directory: configuration, token, relay identity, Feishu settings.
    pub state_dir: PathBuf,
    /// The runtime directory: sockets, pid, `server.http`, `server-info.json`, Feishu media.
    pub runtime_dir: PathBuf,
    /// Where the agents' status line reports are kept (`StateLayout::statusline_dir`).
    pub statusline_dir: PathBuf,
    pub shell_integration_dir: Option<PathBuf>,
    registry: RwLock<Registry>,
    events_tx: broadcast::Sender<ServerEvent>,
    /// The last event's `seq`. Locked while an event is numbered and sent, so clients receive
    /// events in `seq` order: numbered first and sent after, two threads' events could reach the
    /// channel in the other order, which clients that keep the state from events
    /// (`FugueServerStateMirror`) must take as a missed event.
    event_seq: Mutex<u64>,
    next_sub_id: AtomicU64,
    server_socket: RwLock<Option<String>>,
    control_socket: RwLock<Option<String>>,
    http_base_url: RwLock<Option<String>>,
    auth_token: RwLock<Option<String>>,
    /// The configuration and the HTTP listener it asked for (see `server_config.rs`).
    pub(crate) server_config: RwLock<crate::server_config::ServerConfigState>,
    pub(crate) http_listener: tokio::sync::Mutex<crate::server_config::HttpListener>,
    feishu: OnceLock<Arc<FeishuService>>,
    shutdown_notify: Arc<tokio::sync::Notify>,
    started_at: chrono::DateTime<Utc>,
    /// Connections serving another machine's terminals (`peer.register`, see `peers.rs`).
    peers: crate::peers::PeerRegistry,
    /// The activity pump's bookkeeping, set once it runs (`state/activity.rs`).
    activity_pump: OnceLock<activity::PumpStats>,
    /// How long a change of a block's title alone may be held (`state/meta_throttle.rs`).
    title_meta_interval_ms: std::sync::atomic::AtomicI64,
    /// The saved remote hosts (`remote_hosts/`), loaded on first use.
    pub(crate) remote_hosts: OnceLock<crate::remote_hosts::RemoteHostRegistry>,
    /// The commands registered for agents (`agent_launch/own_commands`), loaded on first use.
    pub(crate) own_commands: OnceLock<crate::agent_launch::own_commands::OwnCommands>,
    /// Which settings areas changed, for `settings.changed` (`settings_events`).
    settings_events: crate::settings_events::SettingsEvents,
    /// The hosted Codex/TRAE app-server (`app_server/`), set up on first use.
    app_server: OnceLock<Arc<crate::app_server::AppServerHub>>,
    /// Account-level local quota snapshots for Codex, Claude Code and Antigravity (`agent_quota.rs`).
    agent_quota: RwLock<Arc<crate::agent_quota::AgentQuotaStore>>,
    /// Weak self-handle set once in `with_layout` so event-driven hooks can spawn background tasks.
    self_weak: OnceLock<std::sync::Weak<ServerState>>,
    /// Set once the task that tells open Web Shell pages about workspace changes runs
    /// (`web_shell_rpc::spawn_nav_push`).
    pub(crate) web_nav_push: OnceLock<()>,
    /// The Web Shell's links to the saved remote hosts (`remote_web`), closed when stopping.
    pub(crate) remote_hub: OnceLock<Arc<crate::remote_web::RemoteHub>>,
    /// Shared through spawn and registry insertion. The stop path closes admission
    /// and waits for in-flight starts before taking the final set of terminals.
    accepting_terminals: RwLock<bool>,
    /// New terminals start in PTY holders when set (`state/holders.rs`).
    holder_config: RwLock<Option<HolderConfig>>,
    /// How this server came up: what it took over from the previous one (`state/handoff.rs`).
    last_start: Mutex<Option<Value>>,
    /// The app-server endpoints the previous server listened on (`state/handoff.rs`).
    #[cfg_attr(not(unix), allow(dead_code))]
    app_server_carry: Mutex<Vec<crate::app_server::EndpointKey>>,
    /// What the next stop is to be (`server.restart`, signals; `StopRequest`).
    stop_request: Mutex<Option<StopRequest>>,
}

/// What a stop is to do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StopRequest {
    /// A restart (another server follows), not a stop.
    pub restart: bool,
    /// The terminals run on in their holders for the next server (a handoff).
    pub keep_terminals: bool,
    /// The server starts its own binary again (`relaunch` in `main.rs`) for whoever cannot, such
    /// as its own menu.
    pub relaunch: bool,
}

impl StopRequest {
    /// Stop for real: every terminal ends.
    pub const STOP: Self = Self { restart: false, keep_terminals: false, relaunch: false };
}

impl ServerState {
    pub fn peers(&self) -> &crate::peers::PeerRegistry {
        &self.peers
    }

    pub fn settings_events(&self) -> &crate::settings_events::SettingsEvents {
        &self.settings_events
    }

    /// How long after a block's last meta broadcast a change of its title alone may go out
    /// (`state/meta_throttle.rs`; [`TITLE_META_INTERVAL_MS`] unless set).
    pub fn title_meta_interval_ms(&self) -> i64 {
        self.title_meta_interval_ms.load(Ordering::Relaxed)
    }

    /// Sets that interval (tests).
    pub fn set_title_meta_interval_ms(&self, interval_ms: i64) {
        self.title_meta_interval_ms
            .store(interval_ms.max(0), Ordering::Relaxed);
    }

    /// Everything in one directory (tests, `--state-dir`).
    pub fn new(state_dir: PathBuf, shell_integration_dir: Option<PathBuf>) -> Arc<Self> {
        crate::terminal_env::warm();
        Self::with_layout(
            &crate::state_dirs::StateLayout::single(state_dir),
            shell_integration_dir,
        )
    }

    pub fn with_layout(
        layout: &crate::state_dirs::StateLayout,
        shell_integration_dir: Option<PathBuf>,
    ) -> Arc<Self> {
        let state_dir = layout.persistent_dir.clone();
        let runtime_dir = layout.runtime_dir.clone();
        let (events_tx, _) = broadcast::channel(512);
        let statusline_dir = layout.statusline_dir(crate::state_dirs::Platform::current());
        let state = Arc::new(Self {
            state_dir: state_dir.clone(),
            runtime_dir: runtime_dir.clone(),
            statusline_dir: statusline_dir.clone(),
            shell_integration_dir,
            registry: RwLock::new(Registry::default()),
            events_tx,
            event_seq: Mutex::new(0),
            next_sub_id: AtomicU64::new(1),
            server_socket: RwLock::new(None),
            control_socket: RwLock::new(None),
            http_base_url: RwLock::new(None),
            auth_token: RwLock::new(None),
            server_config: RwLock::new(Default::default()),
            http_listener: tokio::sync::Mutex::new(Default::default()),
            feishu: OnceLock::new(),
            shutdown_notify: Arc::new(tokio::sync::Notify::new()),
            started_at: Utc::now(),
            peers: Default::default(),
            activity_pump: OnceLock::new(),
            title_meta_interval_ms: std::sync::atomic::AtomicI64::new(TITLE_META_INTERVAL_MS),
            remote_hosts: OnceLock::new(),
            own_commands: OnceLock::new(),
            settings_events: Default::default(),
            app_server: OnceLock::new(),
            agent_quota: RwLock::new(Arc::new(crate::agent_quota::AgentQuotaStore::new(statusline_dir))),
            self_weak: OnceLock::new(),
            web_nav_push: OnceLock::new(),
            remote_hub: OnceLock::new(),
            accepting_terminals: RwLock::new(true),
            holder_config: RwLock::new(None),
            last_start: Mutex::new(None),
            app_server_carry: Mutex::new(Vec::new()),
            stop_request: Mutex::new(None),
        });
        let _ = state.self_weak.set(Arc::downgrade(&state));
        let bridge: Arc<dyn ServerBridge> = Arc::new(StateBridge(Arc::clone(&state)));
        // The web terminal's pages also reach the saved remote hosts (owner Web Shell pages only,
        // `remote_web`); the Feishu bot keeps this machine's terminals.
        let hub = crate::remote_web::RemoteHub::new(Arc::downgrade(&state));
        let _ = state.remote_hub.set(Arc::clone(&hub));
        let web_bridge: Arc<dyn ServerBridge> = Arc::new(crate::remote_web::RoutingBridge::new(Arc::clone(&bridge), hub));
        let _ = state.feishu.set(FeishuService::with_bridges(
            state_dir,
            runtime_dir.join("feishu-media"),
            layout.plugins_dir(crate::state_dirs::Platform::current()),
            bridge,
            web_bridge,
        ));
        // The cards of a block whose CLI runs on the hosted app-server follow its events.
        if let Some(feishu) = state.feishu.get() {
            feishu.set_statusline_dir(Some(state.statusline_dir.clone()));
            feishu.set_track_a_source(Some(Arc::new(crate::app_server::transcript::AppServerTrackA::new(&state))));
        }
        // Where `settings.changed` starts counting from (`settings_events`).
        crate::settings_events::baseline(&state);
        if let Some(holders) = holder_config::for_tests_from_environment() {
            state.enable_pty_holders(holders);
        }
        state
    }

    /// The hosted Codex/TRAE app-server (`app_server/`), set up on first use.
    pub fn app_server(self: &Arc<Self>) -> Arc<crate::app_server::AppServerHub> {
        Arc::clone(self.app_server.get_or_init(|| Arc::new(crate::app_server::AppServerHub::new(self))))
    }

    /// The hosted app-server when something used it already.
    pub fn app_server_if_started(&self) -> Option<&Arc<crate::app_server::AppServerHub>> {
        self.app_server.get()
    }

    /// Account-level local quota store for Codex, Claude Code and Antigravity.
    pub fn agent_quota(&self) -> Arc<crate::agent_quota::AgentQuotaStore> {
        Arc::clone(&self.agent_quota.read())
    }

    /// Tests: replace the quota store (e.g. pointing at temporary directories instead of `$HOME`).
    pub fn set_agent_quota_store(&self, store: Arc<crate::agent_quota::AgentQuotaStore>) {
        *self.agent_quota.write() = store;
    }

    /// Event-driven trigger: refreshes `agent`'s local quota files off the hot path when a tokio
    /// runtime is active, emitting `agent.quota_changed` if anything changed.
    pub fn schedule_agent_quota_refresh(&self, agent: &'static str) {
        let Some(state) = self.self_weak.get().and_then(std::sync::Weak::upgrade) else {
            return;
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || {
                let _ = state.refresh_agent_quotas(Some(&[agent]));
            });
        }
    }

    /// New terminals start in PTY holders (`fugue-server pty-holder`) from now on, so they outlive
    /// this server. The server binary sets it at startup (`HolderConfig::from_environment`);
    /// tests point it at the built binary. Windows hosts own the ConPTY handles.
    pub fn enable_pty_holders(&self, config: HolderConfig) {
        #[cfg(unix)]
        fugue_pty::holder::reserve_terminal_descriptors();
        *self.holder_config.write() = Some(config);
    }

    pub fn holder_config(&self) -> Option<HolderConfig> {
        self.holder_config.read().clone()
    }

    /// Where this server's holders keep their sockets and metadata.
    pub fn holders_dir(&self) -> PathBuf {
        self.runtime_dir.join("holders")
    }

    /// `server.info`'s `pty_holders`: whether new terminals start in holders, how many run in
    /// one, and whether a restart would keep every terminal running.
    pub fn holders_info(&self) -> Value {
        let enabled = self.holder_config.read().is_some();
        let (mut held, mut direct) = (0usize, 0usize);
        for block in self.registry.read().blocks.values() {
            if block.meta.read().exited.is_some() {
                continue;
            }
            if block.is_holder_backed() {
                held += 1;
            } else {
                direct += 1;
            }
        }
        let (protocol, min_protocol, fingerprint) =
            (fugue_pty::holder::protocol::VERSION, fugue_pty::holder::protocol::MIN_VERSION, Some(fugue_pty::holder::FINGERPRINT));
        // Each holder: its pids, the protocol it speaks and its version.
        let exe = self.holder_config().map(|c| c.exe);
        let blocks: Vec<Value> = self
            .registry
            .read()
            .blocks
            .values()
            .filter_map(|b| {
                let mut info = b.holder_info(exe.as_deref())?;
                info["block_id"] = json!(b.id);
                Some(info)
            })
            .collect();
        json!({
            "enabled": enabled,
            "protocol": protocol,
            "min_protocol": min_protocol,
            // The holder code new holders run; a holder whose `fingerprint` differs is outdated, as is
            // one an update left running from the app it moved aside.
            "fingerprint": fingerprint,
            "holder_blocks": held,
            "direct_blocks": direct,
            "terminals_survive_restart": direct == 0 && (enabled || held > 0),
            "blocks": blocks,
            "last_start": self.last_start(),
        })
    }

    pub fn shutdown_handle(&self) -> Arc<tokio::sync::Notify> {
        Arc::clone(&self.shutdown_notify)
    }

    pub fn request_shutdown(&self) {
        self.shutdown_notify.notify_waiters();
    }

    /// Tells every client this server is stopping (`server.stopping`), whatever stops it: the menu
    /// bar helper's Stop or Restart Server, another client's `server.shutdown`, SIGTERM at logout.
    /// Sent before the terminals end, so a client still connected can save what runs in them while
    /// it runs, and knows the programs it then sees end were ended by the server, not by the user
    /// (2026-12-17: the Terminal, quit while the helper stopped the server, saved its agents as
    /// plain shells). True when there are terminals, so the caller waits `STOPPING_GRACE` for that.
    pub fn announce_stopping(&self) -> bool {
        self.announce_stopping_as(StopRequest::STOP)
    }

    /// `announce_stopping` for a stop of kind `request`: the payload says whether it is a restart
    /// and whether the terminals keep running (`keep_terminals`: then the programs a client sees
    /// go on in the next server, with the same block ids, and nothing needs saving as ending).
    /// Old clients read only `block_count` and save as before, which does no harm.
    pub fn announce_stopping_as(&self, request: StopRequest) -> bool {
        let blocks = self.registry.read().blocks.len();
        self.emit_event(
            STOPPING_EVENT,
            None,
            None,
            None,
            json!({
                "block_count": blocks,
                "restart": request.restart,
                "keep_terminals": request.keep_terminals,
                "relaunch": request.relaunch,
            }),
        );
        blocks > 0
    }

    /// Asks the server to stop as `request` says (`server.restart`, `server.shutdown`, signals).
    pub fn request_stop(&self, request: StopRequest) {
        *self.stop_request.lock() = Some(request);
        let notify = self.shutdown_handle();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            notify.notify_waiters();
        });
    }

    /// What the stop under way is to do (a plain stop unless something asked otherwise).
    pub fn take_stop_request(&self) -> StopRequest {
        self.stop_request.lock().take().unwrap_or(StopRequest::STOP)
    }

    /// Whether a restart can keep the terminals: holders are on, or some terminal runs in one.
    pub fn can_keep_terminals(&self) -> bool {
        self.holder_config.read().is_some()
            || self.registry.read().blocks.values().any(|b| b.is_holder_backed())
    }

    /// Binds the hosted app-server endpoints the previous server listened on (on their saved
    /// ports when free), so the Codex/TRAE CLIs it left running reconnect within seconds. Call
    /// after `init_server_config` (hosting may be off) and after the terminals were taken over
    /// (their tokens name their blocks). The number bound.
    pub fn rebind_app_server_endpoints(self: &Arc<Self>) -> usize {
        #[cfg_attr(not(unix), allow(unused_mut))]
        let mut keys = std::mem::take(&mut *self.app_server_carry.lock());
        let hub = self.app_server();
        // And those whose app-servers an earlier server's keepers still run (adopted on bind).
        #[cfg(unix)]
        for key in hub.kept_endpoint_keys() {
            if !keys.contains(&key) {
                keys.push(key);
            }
        }
        if keys.is_empty() {
            return 0;
        }
        // Hosting turned off altogether: nothing is served again.
        if !hub.enabled() {
            return 0;
        }
        // Whether new sessions of a provider are hosted (`enabled_for`) does not decide here: the
        // CLIs in the handed-over terminals still point at these endpoints (`--remote`), also
        // after an upgrade that hosts new Codex sessions no longer (a config without
        // `codex_hosted_app_server`). Those are served until no terminal uses them.
        let bound = keys
            .into_iter()
            .filter(|key| match hub.endpoint(key.clone()) {
                Ok(_) => {
                    if !hub.enabled_for(key.provider) {
                        hub.keep_for_terminals(key.clone());
                    }
                    true
                }
                Err(err) => {
                    warn!(provider = key.provider.id(), error = %err, "could not listen on the app-server endpoint again");
                    false
                }
            })
            .count();
        if hub.keeps_endpoints_for_terminals() {
            self.watch_endpoints_kept_for_terminals();
        }
        bound
    }

    /// Stops the app-server endpoints kept only for terminals (`rebind_app_server_endpoints`) that
    /// `in_use(key, url)` says no terminal depends on any more. The number stopped.
    pub fn retire_unused_app_server_endpoints(self: &Arc<Self>, in_use: impl Fn(&crate::app_server::EndpointKey, &str) -> bool) -> usize {
        self.app_server().retire_unused(in_use)
    }

    /// Whether a live terminal's program in front names the endpoint at `url`: a CLI started with
    /// `--remote <url>` (or `--remote=<url>`), waiting to reconnect. The endpoint's own count of
    /// connections tells the connected ones (`AppServerHub::retire_unused`).
    pub fn app_server_endpoint_in_use(self: &Arc<Self>, _key: &crate::app_server::EndpointKey, url: &str) -> bool {
        let blocks: Vec<Arc<BlockActor>> = self.registry.read().blocks.values().cloned().collect();
        blocks.iter().any(|b| {
            let meta = b.meta.read();
            meta.exited.is_none() && meta.argv.iter().any(|a| crate::app_server::names_url(a, url))
        })
    }

    /// Checks now and then, once the CLIs had time to reconnect, whether the endpoints kept only
    /// for terminals are still used; ends when none is kept any more.
    fn watch_endpoints_kept_for_terminals(self: &Arc<Self>) {
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let weak = Arc::downgrade(self);
        runtime.spawn(async move {
            // The CLIs retry for up to 120 s after a restart.
            tokio::time::sleep(std::time::Duration::from_secs(150)).await;
            loop {
                let Some(state) = weak.upgrade() else { return };
                let stopped = state.retire_unused_app_server_endpoints(|key, url| state.app_server_endpoint_in_use(key, url));
                if stopped > 0 {
                    info!(stopped, "stopped app-server endpoints no terminal uses any more");
                }
                let hub = state.app_server();
                if hub.retiring_stopped() || !hub.keeps_endpoints_for_terminals() {
                    return;
                }
                drop(hub);
                drop(state);
                tokio::time::sleep(std::time::Duration::from_secs(60)).await;
            }
        });
    }

    /// `server.info.pty_holders.last_start`.
    pub fn last_start(&self) -> Option<Value> {
        self.last_start.lock().clone()
    }

    pub fn mobile_url(&self) -> Option<String> {
        let base = self.http_base_url.read().clone()?;
        Some(crate::server_config::local_mobile_page(&base, self.auth_token.read().as_deref()))
    }

    pub fn info_json(&self) -> Value {
        let snap = self.snapshot();
        let feishu_status = self.feishu().status();
        let (home_dir, canonical_home_dir) = resolved_home_dirs();
        let block_count: usize = snap
            .sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .map(|w| w.blocks.len())
            .sum();
        let window_count: usize = snap.sessions.iter().map(|s| s.windows.len()).sum();
        let mut info = json!({
            "protocol": snap.protocol,
            "server_pid": snap.server_pid,
            "version": snap.version,
            "features": SERVER_FEATURES,
            "uptime_seconds": (Utc::now() - self.started_at).num_seconds().max(0),
            "started_at_ms": self.started_at.timestamp_millis(),
            "state_dir": self.state_dir.to_string_lossy(),
            "runtime_dir": self.runtime_dir.to_string_lossy(),
            "home_dir": home_dir,
            "canonical_home_dir": canonical_home_dir,
            "server_socket": self.server_socket.read().clone(),
            "control_socket": self.control_socket.read().clone(),
            "http_base_url": self.http_base_url.read().clone(),
            "mobile_url": self.mobile_url(),
            "mobile_pairing": self.mobile_pairing(),
            "session_count": snap.sessions.len(),
            "window_count": window_count,
            "block_count": block_count,
            "feishu_enabled": feishu_status.enabled,
            "feishu_state": feishu_status.connection_state,
            "feishu_bot_name": feishu_status.bot_name,
            "feishu_bindings": feishu_status.active_bindings.len(),
            "relay_state": feishu_status.relay_state,
            "relay_tunnel_id": feishu_status.relay_tunnel_id,
            "relay_url": self.feishu().relay_public_url(),
            "pty_holders": self.holders_info(),
            "sessions": snap.sessions.iter().map(|s| json!({
                "session_id": s.session_id,
                "label": s.label,
                "cwd": s.cwd,
                "window_count": s.windows.len(),
                "block_count": s.windows.iter().map(|w| w.blocks.len()).sum::<usize>(),
            })).collect::<Vec<_>>(),
        });
        crate::build_identity::current().write_into(&mut info);
        info
    }

    pub fn feishu(&self) -> &Arc<FeishuService> {
        self.feishu.get().expect("feishu initialized in ServerState::new")
    }

    pub fn set_endpoints(
        &self,
        server_socket: Option<String>,
        control_socket: Option<String>,
        http_base_url: Option<String>,
    ) {
        *self.server_socket.write() = server_socket;
        *self.control_socket.write() = control_socket;
        *self.http_base_url.write() = http_base_url;
    }

    pub fn server_socket_path(&self) -> Option<String> {
        self.server_socket.read().clone()
    }

    pub fn control_socket_path(&self) -> Option<String> {
        self.control_socket.read().clone()
    }

    pub fn http_base_url(&self) -> Option<String> {
        self.http_base_url.read().clone()
    }

    pub fn set_http_base_url(&self, url: Option<String>) {
        *self.http_base_url.write() = url;
    }

    pub fn set_auth_token(&self, token: Option<String>) {
        *self.auth_token.write() = token.filter(|s| !s.trim().is_empty());
    }

    pub fn auth_token(&self) -> Option<String> {
        self.auth_token.read().clone()
    }

    pub fn authorize_http(&self, bearer: Option<&str>, query_token: Option<&str>) -> bool {
        let Some(expected) = self.auth_token.read().clone() else {
            return true;
        };
        if let Some(b) = bearer {
            if b.strip_prefix("Bearer ").map(|t| t == expected).unwrap_or(false) {
                return true;
            }
        }
        if let Some(q) = query_token {
            if q == expected {
                return true;
            }
        }
        false
    }

    pub fn next_subscriber_id(&self) -> u64 {
        self.next_sub_id.fetch_add(1, Ordering::Relaxed)
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<ServerEvent> {
        self.events_tx.subscribe()
    }

    pub fn emit_event(
        &self,
        event: &str,
        session_id: Option<String>,
        window_id: Option<String>,
        block_id: Option<String>,
        payload: Value,
    ) {
        let mut last = self.event_seq.lock();
        *last += 1;
        let _ = self.events_tx.send(ServerEvent {
            seq: *last,
            event: event.to_string(),
            session_id,
            window_id,
            block_id,
            payload,
        });
    }

    pub fn snapshot(&self) -> ServerStateSnapshot {
        let reg = self.registry.read();
        let sessions = reg
            .sessions
            .iter()
            .map(|s| self.build_session_snapshot(&reg, s))
            .collect();
        ServerStateSnapshot {
            protocol: 1,
            server_pid: std::process::id(),
            version: SERVER_VERSION.to_string(),
            sessions,
        }
    }

    pub(crate) fn window_label(&self, window_id: &str) -> Option<String> {
        let reg = self.registry.read();
        reg.sessions.iter().flat_map(|s| &s.windows)
            .find(|w| w.id == window_id).map(|w| w.label.clone()).filter(|s| !s.is_empty())
    }

    pub fn session_snapshot(&self, session_id: &str) -> Option<SessionSnapshot> {
        let reg = self.registry.read();
        let normalized = normalize_id(session_id, "session");
        reg.sessions
            .iter()
            .find(|s| s.id == normalized)
            .map(|s| self.build_session_snapshot(&reg, s))
    }

    fn build_session_snapshot(&self, reg: &Registry, s: &SessionRecord) -> SessionSnapshot {
        let windows = s
            .windows
            .iter()
            .map(|w| {
                let blocks: Vec<BlockSnapshot> = w
                    .all_block_ids()
                    .into_iter()
                    .filter_map(|id| reg.blocks.get(&id))
                    .map(|b| b.snapshot())
                    .collect();
                WindowSnapshot {
                    window_id: w.id.clone(),
                    session_id: s.id.clone(),
                    label: w.label.clone(),
                    focused_block_id: w.focused_block_id.clone(),
                    layout: w.layout.clone(),
                    floating: w.floating.clone(),
                    zoomed_block_id: w.zoomed_block_id.clone(),
                    activity: rollup_blocks(&blocks),
                    blocks,
                    muted: w.muted,
                    recent_focus: w.live_recent_focus(),
                }
            })
            .collect();
        SessionSnapshot {
            session_id: s.id.clone(),
            label: s.label.clone(),
            cwd: s.cwd.clone(),
            active_window_id: s.active_window_id.clone(),
            revision: s.revision,
            windows,
        }
    }

    /// A window's activity: the rollup over its blocks. None for an unknown or empty window.
    pub fn window_activity(&self, window_id: &str) -> Option<WindowActivity> {
        let reg = self.registry.read();
        let window = reg
            .sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .find(|w| w.id == window_id)?;
        let activities: Vec<(String, fugue_protocol::BlockActivity)> = window
            .all_block_ids()
            .into_iter()
            .filter_map(|id| {
                let block = reg.blocks.get(&id)?;
                let activity = block.meta.read().activity.activity().clone();
                Some((id, activity))
            })
            .collect();
        fugue_agents::rollup(activities.iter().map(|(id, a)| (id.as_str(), a)))
    }

    pub(crate) fn note_client_input(&self, block_id: &str) -> Result<()> {
        // Serialize with the final removal check. A stale request cannot reach a closed tab.
        let reg = self.registry.read();
        let actor = reg.blocks.get(&normalize_id(block_id, "block")).ok_or_else(|| anyhow!("terminal closed"))?;
        actor.note_client_input();
        Ok(())
    }

    pub fn get_block(&self, block_id: &str) -> Option<Arc<BlockActor>> {
        let normalized = normalize_id(block_id, "block");
        self.registry.read().blocks.get(&normalized).cloned()
    }

    pub fn create_session(
        self: &Arc<Self>,
        label: Option<String>,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        cols: u16,
        rows: u16,
    ) -> Result<SessionSnapshot> {
        let resolved_cwd = resolve_cwd(cwd.as_deref());
        crate::fs_rpc::note_started_dir(&self.state_dir, cwd.as_deref(), &resolved_cwd);
        let session_id = format!("session:{}", Uuid::new_v4().to_string().to_uppercase());
        let window_id = format!("window:{}", Uuid::new_v4().to_string().to_uppercase());
        let block_id = format!("block:{}", Uuid::new_v4().to_string().to_uppercase());
        let existing_labels: HashSet<String> = {
            let reg = self.registry.read();
            reg.sessions
                .iter()
                .map(|s| s.label.to_lowercase())
                .collect()
        };
        let session_label = label
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| generate_default_session_label(&existing_labels));

        let _start = self.terminal_start()?;
        let actor = BlockActor::spawn(
            Arc::clone(self),
            block_id.clone(),
            window_id.clone(),
            session_id.clone(),
            resolved_cwd.clone(),
            command,
            None,
            cols,
            rows,
        )?;

        let window = WindowRecord {
            id: window_id.clone(),
            label: String::new(),
            layout: LayoutNode::Terminal {
                block_id: block_id.clone(),
            },
            floating: Vec::new(),
            focused_block_id: block_id.clone(),
            zoomed_block_id: None,
            muted: false,
            recent_focus: vec![block_id.clone()],
        };
        let session = SessionRecord {
            id: session_id.clone(),
            label: session_label,
            cwd: resolved_cwd.to_string_lossy().into_owned(),
            active_window_id: Some(window_id.clone()),
            revision: 1,
            windows: vec![window],
        };

        let snapshot = {
            let mut reg = self.registry.write();
            reg.blocks.insert(block_id.clone(), actor);
            reg.sessions.push(session);
            let s = reg.sessions.last().unwrap();
            self.build_session_snapshot(&reg, s)
        };

        self.emit_event(
            "session.created",
            Some(session_id),
            Some(window_id),
            Some(block_id),
            serde_json::to_value(&snapshot).unwrap_or(Value::Null),
        );
        Ok(snapshot)
    }

    pub fn new_window(
        self: &Arc<Self>,
        session_id: Option<&str>,
        label: Option<String>,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        focus: bool,
        cols: u16,
        rows: u16,
    ) -> Result<BlockSnapshot> {
        let target_session_id = self.resolve_or_create_session_id(session_id, cwd.as_deref())?;
        let fallback_cwd = self
            .session_snapshot(&target_session_id)
            .map(|s| s.cwd)
            .unwrap_or_else(|| resolve_cwd(None).to_string_lossy().into_owned());
        let resolved_cwd = resolve_cwd(cwd.as_deref().or(Some(fallback_cwd.as_str())));
        crate::fs_rpc::note_started_dir(&self.state_dir, cwd.as_deref(), &resolved_cwd);
        let window_id = format!("window:{}", Uuid::new_v4().to_string().to_uppercase());
        let block_id = format!("block:{}", Uuid::new_v4().to_string().to_uppercase());

        let _start = self.terminal_start()?;
        let actor = BlockActor::spawn(
            Arc::clone(self),
            block_id.clone(),
            window_id.clone(),
            target_session_id.clone(),
            resolved_cwd,
            command,
            None,
            cols,
            rows,
        )?;
        let block_snap = actor.snapshot();

        {
            let mut reg = self.registry.write();
            reg.blocks.insert(block_id.clone(), actor);
            let session = reg
                .sessions
                .iter_mut()
                .find(|s| s.id == target_session_id)
                .ok_or_else(|| anyhow!("session not found: {target_session_id}"))?;
            session.windows.push(WindowRecord {
                id: window_id.clone(),
                label: label.unwrap_or_default(),
                layout: LayoutNode::Terminal {
                    block_id: block_id.clone(),
                },
                floating: Vec::new(),
                focused_block_id: block_id.clone(),
                zoomed_block_id: None,
                muted: false,
                recent_focus: vec![block_id.clone()],
            });
            if focus || session.active_window_id.is_none() {
                session.active_window_id = Some(window_id.clone());
            }
            session.revision += 1;
        }

        self.emit_event(
            "window.created",
            Some(target_session_id),
            Some(window_id),
            Some(block_id),
            serde_json::to_value(&block_snap).unwrap_or(Value::Null),
        );
        Ok(block_snap)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn split_block(
        self: &Arc<Self>,
        anchor_block_id: &str,
        direction: &str,
        ratio: f64,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        label: Option<String>,
        focus: bool,
    ) -> Result<BlockSnapshot> {
        self.split_block_with_id(anchor_block_id, direction, ratio, cwd, command, label, focus, None)
    }

    /// `split_block` with the new split's id chosen by the client (`block.split {split_id}`): the
    /// Mac app names the divider it draws, so the ratios it sends later (`window.set_ratios`)
    /// find it. An empty, overlong or already used id is replaced by a new one.
    #[allow(clippy::too_many_arguments)]
    pub fn split_block_with_id(
        self: &Arc<Self>,
        anchor_block_id: &str,
        direction: &str,
        ratio: f64,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        label: Option<String>,
        focus: bool,
        split_id: Option<String>,
    ) -> Result<BlockSnapshot> {
        let (axis, before) = SplitAxis::from_direction(direction)
            .ok_or_else(|| anyhow!("invalid split direction: {direction}"))?;
        let anchor_id = normalize_id(anchor_block_id, "block");
        let (session_id, window_id, anchor_cwd, cols, rows) = {
            let reg = self.registry.read();
            let block = reg
                .blocks
                .get(&anchor_id)
                .ok_or_else(|| anyhow!("block not found: {anchor_id}"))?;
            let snap = block.snapshot();
            (
                snap.session_id,
                snap.window_id,
                snap.cwd,
                snap.cols,
                snap.rows,
            )
        };

        let resolved_cwd = resolve_cwd(cwd.as_deref().or(Some(anchor_cwd.as_str())));
        crate::fs_rpc::note_started_dir(&self.state_dir, cwd.as_deref(), &resolved_cwd);
        let new_block_id = format!("block:{}", Uuid::new_v4().to_string().to_uppercase());
        let requested_split = split_id
            .map(|id| id.trim().to_string())
            .filter(|id| !id.is_empty() && id.len() <= 64);

        let _start = self.terminal_start()?;
        let actor = BlockActor::spawn(
            Arc::clone(self),
            new_block_id.clone(),
            window_id.clone(),
            session_id.clone(),
            resolved_cwd,
            command,
            label,
            cols,
            rows,
        )?;
        let block_snap = actor.snapshot();

        {
            let mut reg = self.registry.write();
            let session = reg
                .sessions
                .iter_mut()
                .find(|s| s.id == session_id)
                .ok_or_else(|| anyhow!("session not found"))?;
            let window = session
                .windows
                .iter_mut()
                .find(|w| w.id == window_id)
                .ok_or_else(|| anyhow!("window not found"))?;
            let split_id = requested_split
                .filter(|id| !window.layout.contains_split(id) && !window.floating.iter().any(|l| l.layout.contains_split(id)))
                .unwrap_or_else(|| Uuid::new_v4().to_string().to_uppercase());
            // A floating pane splits inside its layer, as in the app.
            let target_layout = if window.layout.contains_block(&anchor_id) {
                &mut window.layout
            } else {
                window
                    .floating
                    .iter_mut()
                    .find(|l| l.layout.contains_block(&anchor_id))
                    .map(|l| &mut l.layout)
                    .ok_or_else(|| anyhow!("anchor block not in window layout"))?
            };
            let updated_layout = target_layout
                .split_block(
                    &anchor_id,
                    new_block_id.clone(),
                    split_id,
                    axis,
                    before,
                    ratio,
                )
                .ok_or_else(|| anyhow!("anchor block not in window layout"))?;
            *target_layout = updated_layout;
            if focus {
                window.set_focus(new_block_id.clone());
            }
            window.zoomed_block_id = None;
            session.revision += 1;
            reg.blocks.insert(new_block_id.clone(), actor);
        }

        self.feishu().copy_block_route(&anchor_id, &new_block_id);
        self.emit_event(
            "block.created",
            Some(session_id),
            Some(window_id),
            Some(new_block_id),
            serde_json::to_value(&block_snap).unwrap_or(Value::Null),
        );
        Ok(block_snap)
    }

    pub(crate) fn note_window_view(&self, connection: u64, view: Uuid, window: Option<&str>) -> Result<()> {
        let mut reg = self.registry.write();
        let selected = if let Some(window) = window {
            let id = normalize_id(window, "window");
            let session = reg.sessions.iter().find(|s| s.windows.iter().any(|w| w.id == id))
                .ok_or_else(|| anyhow!("window no longer exists"))?.id.clone();
            Some((session, id))
        } else {
            None
        };
        let views = reg.viewers.entry(connection).or_default();
        views.reports_views = true;
        views.streams.clear();
        if let Some((session, id)) = selected {
            views.explicit_focus.remove(&session);
            views.windows.insert(view, id);
        } else {
            views.windows.remove(&view);
        }
        Ok(())
    }

    pub(crate) fn open_window_views(&self, connection: u64) {
        self.registry.write().viewers.entry(connection).or_default();
    }

    pub(crate) fn note_stream_view(&self, connection: u64, stream: u32, block: Option<&str>) {
        let mut reg = self.registry.write();
        let views = reg.viewers.entry(connection).or_default();
        if views.reports_views {
            return;
        }
        if let Some(id) = block {
            views.streams.insert(stream, id.into());
        } else {
            views.streams.remove(&stream);
        }
    }

    pub(crate) fn forget_window_views(&self, connection: u64) {
        self.registry.write().viewers.remove(&connection);
    }

    pub fn close_block(&self, block_id: &str) -> Result<()> {
        self.close_block_checked(block_id, None)
    }

    pub(crate) fn close_block_checked(&self, block_id: &str, handoff: Option<CloseHandoff>) -> Result<()> {
        self.close_block_if_unchanged(block_id, handoff, None).map(|_| ())
    }

    fn close_block_if_unchanged(
        &self, block_id: &str, handoff: Option<CloseHandoff>, idle: Option<(&BlockSnapshot, Option<i64>)>,
    ) -> Result<bool> {
        let target = normalize_id(block_id, "block");
        let (removed_actor, session_id, window_id, session_ended) = {
            let mut reg = self.registry.write();
            let actor = reg.blocks.get(&target).cloned()
                .ok_or_else(|| anyhow!("block not found: {target}"))?;
            let (session_id, window_id) = {
                // Keep the metadata stable through removal. Never lock the same
                // block twice, even for a malformed handoff.
                let replacement = handoff.as_ref().map(|check| {
                    reg.blocks.get(&check.replacement)
                        .filter(|other| !Arc::ptr_eq(other, &actor))
                        .cloned()
                        .ok_or_else(|| anyhow!("handoff replacement is missing"))
                }).transpose()?;
                let meta = actor.meta.read();
                // Neither a focus change nor an input/activity update may slip between
                // the idle check and removal. Ordinary output alone does not imply input.
                if let Some((expected, input)) = idle {
                    if reg.viewed(&meta.window_id, &target)
                        || !reg.single_pane(&meta.session_id, &meta.window_id, &target)
                        || meta.last_user_input_ms != input
                        || meta.to_snapshot(expected.output_seq) != *expected
                    {
                        return Ok(false);
                    }
                }
                let next = replacement.as_ref().map(|other| other.meta.read());
                if let (Some(check), Some(other)) = (&handoff, next.as_ref()) {
                    if !check.matches(&meta, other) {
                        return Err(anyhow!("handoff source or replacement changed"));
                    }
                }
                reg.blocks.remove(&target);
                (meta.session_id.clone(), meta.window_id.clone())
            };
            let mut remove_session = None;
            if let Some(s_idx) = reg.sessions.iter().position(|s| s.id == session_id) {
                let session = &mut reg.sessions[s_idx];
                if let Some(w_idx) = session.windows.iter().position(|w| w.id == window_id) {
                    if session.windows[w_idx].close_pane(&target) {
                        session.remove_window_at(w_idx);
                    }
                    session.revision += 1;
                }
                if session.windows.is_empty() {
                    remove_session = Some(s_idx);
                }
            }
            if let Some(idx) = remove_session {
                reg.sessions.remove(idx);
                reg.forget_focus(&session_id, None);
            }
            (
                actor,
                session_id,
                window_id,
                remove_session.is_some(),
            )
        };

        self.feishu().user_send_block_closed(&target);
        removed_actor.close();
        self.emit_event(
            "block.closed",
            Some(session_id.clone()),
            Some(window_id),
            Some(target),
            json!({}),
        );
        if session_ended {
            // The session's last terminal: clients drop the session as `session.destroy` has them.
            self.emit_event("session.closed", Some(session_id), None, None, json!({}));
        }
        Ok(true)
    }

    pub fn close_window(&self, window_id: &str) -> Result<()> {
        let target = normalize_id(window_id, "window");
        let (actors, session_id, session_ended) = {
            let mut reg = self.registry.write();
            let mut found_session = None;
            let mut session_ended = false;
            let mut block_ids = Vec::new();
            for s_idx in 0..reg.sessions.len() {
                if let Some(w_idx) = reg.sessions[s_idx]
                    .windows
                    .iter()
                    .position(|w| w.id == target)
                {
                    let win = reg.sessions[s_idx].remove_window_at(w_idx);
                    block_ids = win.all_block_ids();
                    let sid = reg.sessions[s_idx].id.clone();
                    reg.sessions[s_idx].revision += 1;
                    if reg.sessions[s_idx].windows.is_empty() {
                        reg.sessions.remove(s_idx);
                        session_ended = true;
                    }
                    found_session = Some(sid);
                    break;
                }
            }
            let sid = found_session.ok_or_else(|| anyhow!("window not found: {target}"))?;
            reg.forget_focus(&sid, (!session_ended).then_some(target.as_str()));
            let actors: Vec<Arc<BlockActor>> = block_ids
                .into_iter()
                .filter_map(|id| reg.blocks.remove(&id))
                .collect();
            (actors, sid, session_ended)
        };

        for actor in actors {
            self.feishu().user_send_block_closed(&actor.id);
            actor.close();
        }
        self.emit_event(
            "window.closed",
            Some(session_id.clone()),
            Some(target),
            None,
            json!({}),
        );
        if session_ended {
            // The session's last tab: clients drop the session as `session.destroy` has them.
            self.emit_event("session.closed", Some(session_id), None, None, json!({}));
        }
        Ok(())
    }

    pub fn destroy_session(&self, session_id: &str) -> Result<()> {
        let target = normalize_id(session_id, "session");
        let actors = {
            let mut reg = self.registry.write();
            let idx = reg
                .sessions
                .iter()
                .position(|s| s.id == target)
                .ok_or_else(|| anyhow!("session not found: {target}"))?;
            let session = reg.sessions.remove(idx);
            reg.forget_focus(&target, None);
            let mut actors = Vec::new();
            for win in session.windows {
                for bid in win.all_block_ids() {
                    if let Some(actor) = reg.blocks.remove(&bid) {
                        actors.push(actor);
                    }
                }
            }
            actors
        };
        for actor in actors {
            self.feishu().user_send_block_closed(&actor.id);
            actor.close();
        }
        self.emit_event("session.closed", Some(target), None, None, json!({}));
        Ok(())
    }

    pub fn set_session_label(&self, session_id: &str, label: String) -> Result<()> {
        let target = normalize_id(session_id, "session");
        {
            let mut reg = self.registry.write();
            let session = reg
                .sessions
                .iter_mut()
                .find(|s| s.id == target)
                .ok_or_else(|| anyhow!("session not found: {target}"))?;
            session.label = label.trim().to_string();
            session.revision += 1;
        }
        self.emit_event(
            "session.label_changed",
            Some(target),
            None,
            None,
            json!({ "label": label }),
        );
        Ok(())
    }

    pub fn set_window_label(&self, window_id: &str, label: String) -> Result<()> {
        let target = normalize_id(window_id, "window");
        let session_id = {
            let mut reg = self.registry.write();
            let mut sid = None;
            for session in &mut reg.sessions {
                if let Some(win) = session.windows.iter_mut().find(|w| w.id == target) {
                    win.label = label.trim().to_string();
                    session.revision += 1;
                    sid = Some(session.id.clone());
                    break;
                }
            }
            sid.ok_or_else(|| anyhow!("window not found: {target}"))?
        };
        self.emit_event(
            "window.label_changed",
            Some(session_id),
            Some(target),
            None,
            json!({ "label": label }),
        );
        Ok(())
    }

    pub fn set_block_label(&self, block_id: &str, label: String) -> Result<()> {
        let target = normalize_id(block_id, "block");
        let actor = self
            .get_block(&target)
            .ok_or_else(|| anyhow!("block not found: {target}"))?;
        let trimmed = label.trim().to_string();
        actor.set_label(self, if trimmed.is_empty() { None } else { Some(trimmed) });
        Ok(())
    }

    pub fn focus_block(&self, block_id: &str) -> Result<()> {
        let target = normalize_id(block_id, "block");
        let (session_id, window_id) = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                for win in &mut session.windows {
                    if win.all_block_ids().contains(&target) {
                        win.set_focus(target.clone());
                        session.active_window_id = Some(win.id.clone());
                        session.revision += 1;
                        found = Some((session.id.clone(), win.id.clone()));
                        break;
                    }
                }
                if found.is_some() {
                    break;
                }
            }
            let pair = found.ok_or_else(|| anyhow!("block not found: {target}"))?;
            reg.record_focus(&pair.0, &pair.1);
            pair
        };
        self.emit_event(
            "block.focused",
            Some(session_id),
            Some(window_id),
            Some(target),
            json!({}),
        );
        Ok(())
    }

    /// A client focused `block_id` in its own view (the Mac app's pane focus, which the server's
    /// focused pane does not follow): it goes first in its window's focus order. Pages hear
    /// `window.focus_noted`.
    pub fn note_focus(&self, block_id: &str) -> Result<()> {
        let target = normalize_id(block_id, "block");
        let (session_id, window_id) = {
            let mut reg = self.registry.write();
            let found = reg.sessions.iter_mut().find_map(|session| {
                let id = session.id.clone();
                session.windows.iter_mut().find(|w| w.all_block_ids().contains(&target)).map(|w| {
                    let changed = w.recent_focus.first() != Some(&target);
                    w.note_focus(&target);
                    (id, w.id.clone(), changed)
                })
            });
            let (session_id, window_id, changed) = found.ok_or_else(|| anyhow!("block not found: {target}"))?;
            if !changed {
                return Ok(());
            }
            (session_id, window_id)
        };
        self.emit_event("window.focus_noted", Some(session_id), Some(window_id), Some(target), json!({}));
        Ok(())
    }

    pub fn focus_window(&self, window_id: &str) -> Result<()> {
        let target = normalize_id(window_id, "window");
        let session_id = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                if session.windows.iter().any(|w| w.id == target) {
                    session.active_window_id = Some(target.clone());
                    session.revision += 1;
                    found = Some(session.id.clone());
                    break;
                }
            }
            let id = found.ok_or_else(|| anyhow!("window not found: {target}"))?;
            reg.record_focus(&id, &target);
            id
        };
        self.emit_event(
            "window.focused",
            Some(session_id),
            Some(target),
            None,
            json!({}),
        );
        Ok(())
    }

    pub fn zoom_block(&self, block_id: &str, enabled: Option<bool>) -> Result<bool> {
        let target = normalize_id(block_id, "block");
        let (session_id, window_id, zoomed) = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                for win in &mut session.windows {
                    if win.all_block_ids().contains(&target) {
                        let next = match enabled {
                            Some(true) => Some(target.clone()),
                            Some(false) => None,
                            None => {
                                if win.zoomed_block_id.as_deref() == Some(&target) {
                                    None
                                } else {
                                    Some(target.clone())
                                }
                            }
                        };
                        win.zoomed_block_id = next.clone();
                        session.revision += 1;
                        found = Some((session.id.clone(), win.id.clone(), next.is_some()));
                        break;
                    }
                }
                if found.is_some() {
                    break;
                }
            }
            found.ok_or_else(|| anyhow!("block not found: {target}"))?
        };
        self.emit_event(
            "window.layout_changed",
            Some(session_id),
            Some(window_id),
            Some(target),
            json!({ "zoomed": zoomed }),
        );
        Ok(zoomed)
    }

    /// Sets split ratios by split id (`window.set_ratios`, a divider dragged in the Mac app or the
    /// Web Shell). Each window whose layout changes hears `window.layout_changed`. Returns how many
    /// of the splits were found; unknown ids are skipped.
    pub fn set_split_ratios(&self, ratios: &[(String, f64)]) -> Result<usize> {
        let mut found = 0;
        let mut changed_windows = Vec::new();
        {
            let mut reg = self.registry.write();
            for session in &mut reg.sessions {
                let mut session_changed = false;
                for win in &mut session.windows {
                    let mut changed = false;
                    for (split, ratio) in ratios {
                        if !ratio.is_finite() {
                            continue;
                        }
                        let hit = win.layout.set_ratio(split, *ratio).or_else(|| {
                            win.floating.iter_mut().find_map(|layer| layer.layout.set_ratio(split, *ratio))
                        });
                        if let Some(did) = hit {
                            found += 1;
                            changed |= did;
                        }
                    }
                    if changed {
                        session_changed = true;
                        changed_windows.push((session.id.clone(), win.id.clone()));
                    }
                }
                if session_changed {
                    session.revision += 1;
                }
            }
        }
        for (session_id, window_id) in changed_windows {
            self.emit_event(
                "window.layout_changed",
                Some(session_id),
                Some(window_id),
                None,
                json!({ "ratios": true }),
            );
        }
        Ok(found)
    }

    /// The Mac app's Balance Splits for one window (`window.balance`): its tiled layout's panes
    /// share their axis equally. Returns whether anything moved.
    pub fn balance_window(&self, window_id: &str) -> Result<bool> {
        let target = normalize_id(window_id, "window");
        let (session_id, changed) = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                if let Some(win) = session.windows.iter_mut().find(|w| w.id == target) {
                    let balanced = win.layout.balanced();
                    let changed = balanced != win.layout;
                    if changed {
                        win.layout = balanced;
                        session.revision += 1;
                    }
                    found = Some((session.id.clone(), changed));
                    break;
                }
            }
            found.ok_or_else(|| anyhow!("window not found: {target}"))?
        };
        if changed {
            self.emit_event(
                "window.layout_changed",
                Some(session_id),
                Some(target),
                None,
                json!({ "balanced": true }),
            );
        }
        Ok(changed)
    }

    pub fn swap_blocks(&self, first_id: &str, second_id: &str) -> Result<()> {
        let a = normalize_id(first_id, "block");
        let b = normalize_id(second_id, "block");
        let (session_id, window_id) = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                for win in &mut session.windows {
                    if win.layout.contains_block(&a) && win.layout.contains_block(&b) {
                        win.layout = win.layout.swap_blocks(&a, &b);
                        session.revision += 1;
                        found = Some((session.id.clone(), win.id.clone()));
                        break;
                    }
                    // Two panes of one floating layer (a pane moves within its own layer).
                    if let Some(layer) = win.floating.iter_mut().find(|l| l.layout.contains_block(&a) && l.layout.contains_block(&b)) {
                        layer.layout = layer.layout.swap_blocks(&a, &b);
                        session.revision += 1;
                        found = Some((session.id.clone(), win.id.clone()));
                        break;
                    }
                }
                if found.is_some() {
                    break;
                }
            }
            match found {
                Some(found) => found,
                None => {
                    drop(reg);
                    return self.swap_blocks_across_windows(&a, &b);
                }
            }
        };
        self.emit_event(
            "window.layout_changed",
            Some(session_id),
            Some(window_id),
            None,
            json!({ "swapped": [a, b] }),
        );
        Ok(())
    }

    /// Two panes of different windows (tabs) of one session trade places, as the app's control
    /// API swaps them (`WorkspaceSessionDomain.swapPanes`): each takes the other's place in its
    /// layout or floating layer, and its focus; a zoom in either window ends. Clients hear
    /// `window.layout_changed` for both windows.
    fn swap_blocks_across_windows(&self, a: &str, b: &str) -> Result<()> {
        let events = {
            let mut reg = self.registry.write();
            let holder = |reg: &Registry, id: &str| {
                reg.sessions.iter().enumerate().find_map(|(s, session)| {
                    session
                        .windows
                        .iter()
                        .position(|w| w.layout.contains_block(id) || w.floating.iter().any(|l| l.layout.contains_block(id)))
                        .map(|w| (s, w))
                })
            };
            let (Some((sa, wa)), Some((sb, wb))) = (holder(&reg, a), holder(&reg, b)) else {
                return Err(anyhow!("blocks must belong to the same session"));
            };
            if sa != sb || wa == wb {
                return Err(anyhow!("blocks must belong to the same session"));
            }
            let session = &mut reg.sessions[sa];
            for w in [wa, wb] {
                let window = &mut session.windows[w];
                window.layout = window.layout.swap_blocks(a, b);
                for layer in &mut window.floating {
                    layer.layout = layer.layout.swap_blocks(a, b);
                }
                if window.focused_block_id == a {
                    window.set_focus(b.to_string());
                } else if window.focused_block_id == b {
                    window.set_focus(a.to_string());
                }
                window.zoomed_block_id = None;
            }
            session.revision += 1;
            let (session_id, window_a, window_b) = (session.id.clone(), session.windows[wa].id.clone(), session.windows[wb].id.clone());
            if let Some(block) = reg.blocks.get(a) {
                block.update_placement(session_id.clone(), window_b.clone());
            }
            if let Some(block) = reg.blocks.get(b) {
                block.update_placement(session_id.clone(), window_a.clone());
            }
            [(session_id.clone(), window_a), (session_id, window_b)]
        };
        for (session_id, window_id) in events {
            self.emit_event("window.layout_changed", Some(session_id), Some(window_id), None, json!({ "swapped": [a, b] }));
        }
        Ok(())
    }

    /// A pane dragged onto an edge of another pane of its window (the Mac app's and the Web
    /// Shell's pane drag): it leaves its place and splits `target_id` on `direction`'s side (left,
    /// right, up, down) at half. A zoom in the window ends. Clients hear `window.layout_changed`.
    pub fn move_block(&self, block_id: &str, target_id: &str, direction: &str) -> Result<()> {
        let a = normalize_id(block_id, "block");
        let b = normalize_id(target_id, "block");
        // A plain id, as `block.split` names its splits: the Mac app reads split ids as UUIDs.
        let split_id = Uuid::new_v4().to_string().to_uppercase();
        let (session_id, window_id) = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                for win in &mut session.windows {
                    if let Some(layer) = win.floating.iter_mut().find(|l| l.layout.contains_block(&a) && l.layout.contains_block(&b)) {
                        layer.layout = layer
                            .layout
                            .move_block(&a, &b, direction, split_id.clone())
                            .ok_or_else(|| anyhow!("cannot move {a} to {direction} of {b}"))?;
                        win.zoomed_block_id = None;
                        session.revision += 1;
                        found = Some((session.id.clone(), win.id.clone()));
                        break;
                    }
                    if win.layout.contains_block(&a) && win.layout.contains_block(&b) {
                        let next = win
                            .layout
                            .move_block(&a, &b, direction, split_id.clone())
                            .ok_or_else(|| anyhow!("cannot move {a} to {direction} of {b}"))?;
                        win.layout = next;
                        win.zoomed_block_id = None;
                        session.revision += 1;
                        found = Some((session.id.clone(), win.id.clone()));
                        break;
                    }
                }
                if found.is_some() {
                    break;
                }
            }
            found.ok_or_else(|| anyhow!("blocks must belong to the same window"))?
        };
        self.emit_event(
            "window.layout_changed",
            Some(session_id),
            Some(window_id),
            None,
            json!({ "moved": a, "target": b, "direction": direction }),
        );
        Ok(())
    }

    /// Moves a window, with its running blocks, to another session: the tab menu's Move Tab to.
    /// `to_session_id` names the session; with `create` a session that does not exist yet is made
    /// under that id (Move Tab to ▸ New Session / New Window), labelled `label`. `index` (zero-based)
    /// places it among the destination's windows (last when absent); `focus` makes it the
    /// destination's active window. A session left without windows ends, as closing its last
    /// window ends it. Clients hear `window.closed` in the old session and `window.created` in the
    /// new one (each with `moved: true`), and `session.created` / `session.closed` when a session
    /// begins or ends. Returns the destination session.
    pub fn move_window(
        &self,
        window_id: &str,
        to_session_id: &str,
        create: bool,
        label: Option<String>,
        index: Option<usize>,
        focus: bool,
    ) -> Result<SessionSnapshot> {
        let target = normalize_id(window_id, "window");
        let destination = normalize_id(to_session_id, "session");
        let (source_id, source_ended, created, snapshot, block_ids) = {
            let mut reg = self.registry.write();
            let s_idx = reg
                .sessions
                .iter()
                .position(|s| s.windows.iter().any(|w| w.id == target))
                .ok_or_else(|| anyhow!("window not found: {target}"))?;
            if reg.sessions[s_idx].id == destination {
                return Err(anyhow!("the window is already in {destination}"));
            }
            let exists = reg.sessions.iter().any(|s| s.id == destination);
            if !exists && !create {
                return Err(anyhow!("session not found: {destination}"));
            }
            if exists && create {
                return Err(anyhow!("session already exists: {destination}"));
            }

            let source = &mut reg.sessions[s_idx];
            let w_idx = source.windows.iter().position(|w| w.id == target).unwrap();
            let window = source.remove_window_at(w_idx);
            source.revision += 1;
            let source_id = source.id.clone();
            let source_cwd = source.cwd.clone();
            let source_ended = source.windows.is_empty();
            if source_ended {
                reg.sessions.remove(s_idx);
            }
            reg.forget_focus(&source_id, (!source_ended).then_some(target.as_str()));

            if !exists {
                let existing_labels: HashSet<String> = reg
                    .sessions
                    .iter()
                    .map(|s| s.label.to_lowercase())
                    .collect();
                let session_label = label
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| generate_default_session_label(&existing_labels));
                // The session's directory: where the moved window's first block is.
                let cwd = window
                    .all_block_ids()
                    .first()
                    .and_then(|id| reg.blocks.get(id))
                    .map(|b| b.snapshot().cwd)
                    .filter(|c| !c.is_empty())
                    .unwrap_or(source_cwd);
                reg.sessions.push(SessionRecord {
                    id: destination.clone(),
                    label: session_label,
                    cwd,
                    active_window_id: None,
                    revision: 0,
                    windows: Vec::new(),
                });
            }
            let block_ids = window.all_block_ids();
            let dest = reg
                .sessions
                .iter_mut()
                .find(|s| s.id == destination)
                .expect("destination session");
            let at = index.unwrap_or(dest.windows.len()).min(dest.windows.len());
            dest.windows.insert(at, window);
            if focus || dest.active_window_id.is_none() {
                dest.active_window_id = Some(target.clone());
            }
            dest.revision += 1;
            for id in &block_ids {
                if let Some(block) = reg.blocks.get(id) {
                    block.update_placement(destination.clone(), target.clone());
                }
            }
            let dest = reg.sessions.iter().find(|s| s.id == destination).unwrap();
            let snapshot = self.build_session_snapshot(&reg, dest);
            (source_id, source_ended, !exists, snapshot, block_ids)
        };

        self.emit_event(
            "window.closed",
            Some(source_id.clone()),
            Some(target.clone()),
            None,
            json!({ "moved": true, "to_session_id": destination }),
        );
        if source_ended {
            self.emit_event(
                "session.closed",
                Some(source_id.clone()),
                None,
                None,
                json!({ "moved": true }),
            );
        }
        if created {
            self.emit_event(
                "session.created",
                Some(destination.clone()),
                Some(target.clone()),
                block_ids.first().cloned(),
                serde_json::to_value(&snapshot).unwrap_or(Value::Null),
            );
        }
        self.emit_event(
            "window.created",
            Some(destination),
            Some(target),
            block_ids.first().cloned(),
            json!({ "moved": true, "from_session_id": source_id }),
        );
        Ok(snapshot)
    }

    /// Puts a session's windows in the order a client shows its tabs (Move Tab Up / Down, a tab
    /// dragged along the strip): the windows named in `window_ids` take the places they hold, in
    /// that order; ids the server does not have are skipped, and windows not named stay put.
    /// Clients hear `window.reordered`. Returns the session's windows in their new order.
    pub fn reorder_windows(&self, session_id: &str, window_ids: &[String]) -> Result<Vec<String>> {
        let target = normalize_id(session_id, "session");
        let wanted: Vec<String> = window_ids
            .iter()
            .map(|id| normalize_id(id, "window"))
            .collect();
        let (changed, order) = {
            let mut reg = self.registry.write();
            let session = reg
                .sessions
                .iter_mut()
                .find(|s| s.id == target)
                .ok_or_else(|| anyhow!("session not found: {target}"))?;
            let changed = reorder_among_slots(&mut session.windows, |w| w.id.as_str(), &wanted);
            if changed {
                session.revision += 1;
            }
            (
                changed,
                session
                    .windows
                    .iter()
                    .map(|w| w.id.clone())
                    .collect::<Vec<_>>(),
            )
        };
        if changed {
            self.emit_event(
                "window.reordered",
                Some(target),
                None,
                None,
                json!({ "window_ids": order }),
            );
        }
        Ok(order)
    }

    /// Puts sessions in the order a client lists them (Move Session Up / Down, a session dragged
    /// in the sidebar), so a client that attaches later lists them the same way: the sessions
    /// named in `session_ids` take the places they hold, in that order; unknown ids are skipped.
    /// Clients hear `session.reordered`. Returns every session in the new order.
    pub fn reorder_sessions(&self, session_ids: &[String]) -> Result<Vec<String>> {
        let wanted: Vec<String> = session_ids
            .iter()
            .map(|id| normalize_id(id, "session"))
            .collect();
        let (changed, order) = {
            let mut reg = self.registry.write();
            let changed = reorder_among_slots(&mut reg.sessions, |s| s.id.as_str(), &wanted);
            (
                changed,
                reg.sessions
                    .iter()
                    .map(|s| s.id.clone())
                    .collect::<Vec<_>>(),
            )
        };
        if changed {
            self.emit_event(
                "session.reordered",
                None,
                None,
                None,
                json!({ "session_ids": order }),
            );
        }
        Ok(order)
    }

    /// Moves one session in the server's session order (`session.move`), matching the app
    /// control API: by `step` (`-1` / `1`), before `before_session_id`, to one-based `index`
    /// (values past the end move it last), or to the end when no target is specified.
    /// Clients hear `session.reordered` when the order actually changes.
    pub fn move_session(
        &self,
        session_id: Option<&str>,
        block_id: Option<&str>,
        window_id: Option<&str>,
        target: SessionMoveTarget,
    ) -> Result<SessionMoveOutcome> {
        let (outcome, changed, order) = {
            let mut reg = self.registry.write();
            let from = if let Some(raw) = session_id {
                find_session_index(&reg.sessions, raw)
                    .ok_or_else(|| anyhow!("session_not_found: {raw}"))?
            } else if let Some(raw) = block_id {
                let norm = normalize_id(raw, "block");
                reg.sessions
                    .iter()
                    .position(|s| {
                        s.windows
                            .iter()
                            .any(|w| w.all_block_ids().iter().any(|b| b == &norm))
                    })
                    .or_else(|| {
                        reg.sessions.iter().position(|s| {
                            s.windows.iter().any(|w| {
                                w.all_block_ids()
                                    .iter()
                                    .any(|b| b.eq_ignore_ascii_case(&norm))
                            })
                        })
                    })
                    .ok_or_else(|| anyhow!("not_found: block {raw}"))?
            } else if let Some(raw) = window_id {
                let norm = normalize_id(raw, "window");
                reg.sessions
                    .iter()
                    .position(|s| s.windows.iter().any(|w| w.id == norm))
                    .or_else(|| {
                        reg.sessions
                            .iter()
                            .position(|s| s.windows.iter().any(|w| w.id.eq_ignore_ascii_case(&norm)))
                    })
                    .ok_or_else(|| anyhow!("not_found: window {raw}"))?
            } else if reg.sessions.len() == 1 {
                0
            } else if reg.sessions.is_empty() {
                return Err(anyhow!("session_not_found: no live sessions"));
            } else {
                return Err(anyhow!("session_id required"));
            };

            let canonical_id = reg.sessions[from].id.clone();
            let len = reg.sessions.len();
            let (destination, moved) = match target {
                SessionMoveTarget::Step(step) => {
                    if step != -1 && step != 1 {
                        return Err(anyhow!("bad_request: step must be -1 or 1"));
                    }
                    let next_idx = from as isize + step as isize;
                    if next_idx >= 0 && (next_idx as usize) < len {
                        (next_idx as usize, Some(true))
                    } else {
                        (from, Some(false))
                    }
                }
                SessionMoveTarget::Before(ref before_raw) => {
                    let other = find_session_index(&reg.sessions, before_raw)
                        .ok_or_else(|| anyhow!("session_not_found: {before_raw}"))?;
                    if other == from {
                        (from, None)
                    } else if other > from {
                        (other - 1, None)
                    } else {
                        (other, None)
                    }
                }
                SessionMoveTarget::Index(pos) => {
                    if pos < 1 {
                        return Err(anyhow!("bad_request: index counts from one"));
                    }
                    let dest = usize::try_from(pos - 1).unwrap_or(usize::MAX).min(len - 1);
                    (dest, None)
                }
                SessionMoveTarget::Last => (len - 1, None),
            };

            let changed = destination != from;
            if changed {
                let session = reg.sessions.remove(from);
                reg.sessions.insert(destination, session);
            }
            let order: Vec<String> = if changed {
                reg.sessions.iter().map(|s| s.id.clone()).collect()
            } else {
                Vec::new()
            };
            (
                SessionMoveOutcome {
                    session_id: canonical_id,
                    index: destination + 1,
                    moved,
                },
                changed,
                order,
            )
        };
        if changed {
            self.emit_event(
                "session.reordered",
                None,
                None,
                None,
                json!({ "session_ids": order }),
            );
        }
        Ok(outcome)
    }

    /// The Web Shell's remote host links check now: waiting ones try again, connected ones ping
    /// (what waking from sleep or a network change does by itself).
    pub fn nudge_remote_hosts(&self) {
        if let Some(hub) = self.remote_hub.get() {
            hub.nudge_all();
        }
    }

    /// A Windows restart may skip confirmation only when every live terminal
    /// has a host. Serialize that decision with terminal_start so no direct
    /// fallback can slip in between the reply and the shutdown grace period.
    #[cfg(windows)]
    pub(crate) fn prepare_held_restart(&self) -> Result<Value> {
        let mut accepting = self.accepting_terminals.write();
        if !*accepting {
            return Err(anyhow!("server is stopping"));
        }
        let info = self.holders_info();
        if info["terminals_survive_restart"] != true {
            return Err(anyhow!("A terminal was started without a holder. Refresh and confirm before restarting."));
        }
        *accepting = false;
        Ok(info)
    }

    /// Close the gap between an empty-service check in the UI and the
    /// daemon's shutdown grace period. A concurrent launch either finishes
    /// registering first (refusing the stop) or cannot start on this daemon.
    pub(crate) fn prepare_empty_stop(&self) -> Result<()> {
        let mut accepting = self.accepting_terminals.write();
        if !*accepting {
            return Err(anyhow!("server is stopping"));
        }
        if !self.registry.read().blocks.is_empty() {
            return Err(anyhow!("A terminal has started. Refresh and confirm before stopping."));
        }
        *accepting = false;
        Ok(())
    }

    fn terminal_start(&self) -> Result<parking_lot::RwLockReadGuard<'_, bool>> {
        let allowed = self.accepting_terminals.read();
        if !*allowed {
            return Err(anyhow!("server is stopping"));
        }
        Ok(allowed)
    }

    /// Before a stop lets the terminals go: the endpoints kept for them are retired no more
    /// (`watch_endpoints_kept_for_terminals` would find them unused as the registry empties, and
    /// end app-servers a next server serves on).
    pub(crate) fn stop_retiring_app_server_endpoints(&self) {
        if let Some(hub) = self.app_server.get() {
            hub.stop_retiring();
        }
    }

    pub fn shutdown_all(&self) {
        self.stop_retiring_app_server_endpoints();
        *self.accepting_terminals.write() = false;
        self.shutdown_services(false);
        let actors: Vec<Arc<BlockActor>> = {
            let mut reg = self.registry.write();
            reg.sessions.clear();
            reg.blocks.drain().map(|(_, v)| v).collect()
        };
        for actor in &actors {
            actor.close();
        }
        // Holders end their programs (SIGHUP, then SIGKILL) and exit: a stop is done when they
        // are, so nothing of this server's terminals outlives it.
        {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
            for actor in &actors {
                if !actor.wait_holder_gone(deadline) {
                    warn!(block_id = %actor.id, "a holder did not exit in time");
                }
            }
        }
    }

    /// What every stop ends besides the terminals: the links to remote hosts and the ssh tunnels
    /// this server opened, and the hosted app-servers, unless `keep_app_servers` (a restart that
    /// keeps the terminals: app-servers under keepers run on for the next server).
    pub(crate) fn shutdown_services(&self, keep_app_servers: bool) {
        if let Some(hub) = self.app_server.get() {
            hub.shutdown(keep_app_servers);
        }
        // The links to remote hosts stop (no reconnecting), and the ssh tunnels and ControlMasters
        // this server opened to its SSH hosts end (`remote_ssh`).
        if let Some(hub) = self.remote_hub.get() {
            hub.close_all();
        }
        #[cfg(unix)]
        {
            let targets: Vec<crate::remote_ssh::SshTarget> = self
                .remote_hosts
                .get()
                .map(|r| r.list().iter().filter_map(|(h, _)| crate::remote_ssh::SshTarget::parse(&h.address)).collect())
                .unwrap_or_default();
            crate::remote_ssh::shutdown(&self.runtime_dir, &targets);
        }
    }

    fn resolve_or_create_session_id(
        self: &Arc<Self>,
        session_id: Option<&str>,
        cwd: Option<&str>,
    ) -> Result<String> {
        if let Some(sid) = session_id {
            let normalized = normalize_id(sid, "session");
            if self
                .registry
                .read()
                .sessions
                .iter()
                .any(|s| s.id == normalized)
            {
                return Ok(normalized);
            }
            return Err(anyhow!("session not found: {normalized}"));
        }
        if let Some(first) = self.registry.read().sessions.first() {
            return Ok(first.id.clone());
        }
        let created = self.create_session(None, cwd.map(String::from), None, 80, 24)?;
        Ok(created.session_id)
    }
}

pub(crate) struct StateBridge(pub(crate) Arc<ServerState>);

impl ServerBridge for StateBridge {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        self.0.snapshot().sessions
    }

    fn is_trusting_folder(&self, block_id: &str) -> bool {
        self.0.get_block(block_id).is_some_and(|b| b.folder_trust.is_pending())
    }

    fn remote_hosts(&self) -> Vec<Value> {
        self.0
            .remote_hosts()
            .list()
            .into_iter()
            .map(|(host, _cli_name)| {
                let name = Some(host.name.trim()).filter(|n| !n.is_empty()).unwrap_or(&host.address);
                json!({ "id": host.id, "name": name, "kind": host.kind.as_str() })
            })
            .collect()
    }

    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
        self.0.get_block(block_id).map(|b| b.snapshot())
    }

    fn create_block(
        &self,
        session_id: Option<&str>,
        cwd: Option<&str>,
        command: Option<Vec<String>>,
        label: Option<String>,
    ) -> Result<BlockSnapshot> {
        self.0
            .new_window(session_id, label, cwd.map(String::from), command, true, 120, 36)
    }

    fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        block.write_user_input(&self.0, data)
    }

    fn resize_block(&self, block_id: &str, cols: u16, rows: u16) -> Result<()> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        block.resize(cols, rows, 9, 20)
    }

    fn capture_plain(&self, block_id: &str, trim: bool) -> Result<String> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        block.format_plain(trim, false)
    }

    fn block_transcript(&self, block_id: &str) -> Result<serde_json::Value> {
        crate::rpc::block_transcript(&self.0, block_id)
    }

    fn deck_transcript(&self, block_id: &str, params: &serde_json::Value) -> Result<serde_json::Value> {
        crate::rpc::deck_transcript(&self.0, block_id, params)
    }

    fn capture_viewport(&self, block_id: &str, trim: bool) -> Result<String> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        block.format_viewport(trim)
    }

    fn capture_vt(&self, block_id: &str) -> Result<Vec<u8>> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        block.format_screen_vt()
    }

    fn subscribe_raw_output(&self, block_id: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        Ok(block.subscribe_raw())
    }

    fn mark_block_seen(&self, block_id: &str) {
        if let Some(block) = self.0.get_block(block_id) {
            block.mark_statuses_seen(&self.0);
        }
    }

    fn block_last_user_input_ms(&self, block_id: &str) -> Option<i64> {
        self.0.get_block(block_id).and_then(|b| b.meta.read().last_user_input_ms)
    }

    fn trigger_tab_viewed(&self, block: &BlockSnapshot) -> bool {
        self.0.registry.read().viewed(&block.window_id, &block.block_id)
    }

    fn trigger_tab_is_single(&self, block: &BlockSnapshot) -> bool {
        self.0.registry.read().single_pane(&block.session_id, &block.window_id, &block.block_id)
    }

    fn close_idle_trigger_block(&self, block: &BlockSnapshot, last_input: Option<i64>) -> Result<bool> {
        self.0.close_block_if_unchanged(&block.block_id, None, Some((block, last_input)))
    }

    fn block_restored_at_ms(&self, block_id: &str) -> Option<i64> {
        self.0.get_block(block_id).and_then(|b| b.meta.read().restored_at_ms)
    }

    fn block_is_interactive_shell(&self, block_id: &str) -> Option<bool> {
        let block = self.0.get_block(block_id)?;
        let (pid, exited, cached_argv) = {
            let meta = block.meta.read();
            (meta.pid, meta.exited, meta.argv.clone())
        };
        if exited.is_some() || pid <= 0 {
            return Some(false);
        }
        let info = inspect_process(block.master_fd, pid);
        if !info.interactive_shell {
            return Some(false);
        }
        if info.foreground_group > 0 && info.foreground_group != pid {
            return Some(false);
        }
        if info.foreground_group > 0 && fugue_pty::pgrp_has_other_members(info.foreground_group, pid) {
            return Some(false);
        }
        let live_argv = fugue_pty::read_process_argv(info.foreground_pid);
        let argv = if live_argv.is_empty() { &cached_argv } else { &live_argv };
        Some(fugue_pty::is_interactive_shell_argv(&info.program_name, argv))
    }

    fn next_subscriber_id(&self) -> u64 {
        self.0.next_subscriber_id()
    }

    fn subscribe_frames(&self, block_id: &str, sub_id: u64, tx: mpsc::Sender<Frame>) -> Result<()> {
        let block = self
            .0
            .get_block(block_id)
            .ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        self.0.note_stream_view(sub_id, 1, Some(&block.id));
        let result = block.subscribe_framed(sub_id, 1, SnapshotFormat::Vt, tx);
        if result.is_err() {
            self.0.forget_window_views(sub_id);
        }
        result
    }

    fn note_deck_view(&self, sub_id: u64, block_id: Option<&str>) {
        // Stream 1 belongs to the terminal. Both views end with the page.
        self.0.note_stream_view(sub_id, 2, block_id);
    }

    fn unsubscribe_frames(&self, block_id: &str, sub_id: u64) {
        self.0.forget_window_views(sub_id);
        if let Some(block) = self.0.get_block(block_id) {
            block.unsubscribe_subscriber(sub_id);
        }
    }

    fn block_subscriber_ids(&self, block_id: &str) -> Vec<u64> {
        self.0
            .get_block(block_id)
            .map(|b| b.subscriber_ids())
            .unwrap_or_default()
    }

    fn is_alt_screen(&self, block_id: &str) -> bool {
        self.0.get_block(block_id).is_some_and(|b| b.is_alt_screen())
    }

    fn bracketed_paste(&self, block_id: &str) -> bool {
        self.0.get_block(block_id).is_some_and(|b| b.bracketed_paste())
    }

    fn encode_paste(&self, block_id: &str, data: &[u8]) -> Option<Vec<u8>> {
        self.0.get_block(block_id).map(|b| b.encode_paste(data))
    }

    fn last_prompt(&self, block_id: &str) -> Option<Arc<fugue_feishu::interrupt::LastPrompt>> {
        self.0.get_block(block_id).map(|b| Arc::clone(&b.last_prompt))
    }

    fn new_tab(&self, session_id: &str, cwd: Option<&str>) -> Result<BlockSnapshot> {
        let block = self.0.new_window(Some(session_id), None, cwd.map(String::from), None, false, 120, 36)?;
        // The Web Shell's new tab is the user's: it inherits its session's default Feishu
        // group. (`create_block`, the bridge's own `/new` and launcher tabs, does not.)
        crate::feishu_routes::apply_to_new_tab(&self.0, &block, &crate::feishu_routes::NewTabRoute::Inherit, false);
        Ok(block)
    }

    fn create_session(&self, cwd: Option<&str>) -> Result<BlockSnapshot> {
        let session = self.0.create_session(None, cwd.map(String::from), None, 120, 36)?;
        session
            .windows
            .first()
            .and_then(|w| w.blocks.first())
            .cloned()
            .ok_or_else(|| anyhow!("the new session has no terminal"))
    }

    fn split_block(&self, block_id: &str, direction: &str) -> Result<BlockSnapshot> {
        self.0.split_block(block_id, direction, 0.5, None, None, None, false)
    }

    fn close_block(&self, block_id: &str) -> Result<()> {
        self.0.close_block(block_id)
    }

    fn zoom_block(&self, block_id: &str, enabled: Option<bool>) -> Result<bool> {
        self.0.zoom_block(block_id, enabled)
    }

    fn set_split_ratio(&self, split_id: &str, ratio: f64) -> Result<bool> {
        Ok(self.0.set_split_ratios(&[(split_id.to_string(), ratio)])? > 0)
    }

    fn balance_window(&self, window_id: &str) -> Result<bool> {
        self.0.balance_window(window_id)
    }

    fn note_focus(&self, block_id: &str) -> Result<()> {
        self.0.note_focus(block_id)
    }

    fn close_window(&self, window_id: &str) -> Result<()> {
        self.0.close_window(window_id)
    }

    fn destroy_session(&self, session_id: &str) -> Result<()> {
        self.0.destroy_session(session_id)
    }

    fn launch_agent(&self, params: &serde_json::Value) -> Result<serde_json::Value> {
        if let (Some(id), Some(token)) = (params["env"]["FUGUE_TRIGGER_ID"].as_str(), params["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].as_str()) {
            let mut launch = params.clone();
            let env = launch["env"].as_object_mut().unwrap();
            env.remove("FUGUE_TRIGGER_ID");
            env.remove("FUGUE_TRIGGER_SESSION_TOKEN");
            return TRIGGER_ENV.sync_scope((id.into(), token.into()), || crate::agent_launch::rpc::launch(&self.0, &launch));
        }
        crate::agent_launch::rpc::launch(&self.0, params)
    }

    fn app_server_thread(&self, block_id: &str) -> Option<serde_json::Value> {
        let tracker = self.0.app_server_if_started()?.tracker(block_id)?;
        tracker.thread_id()?;
        serde_json::to_value(tracker.view()).ok()
    }

    fn app_server_prompt(&self, block_id: &str, text: &str) -> Result<serde_json::Value> {
        crate::app_server::rpc::prompt(&self.0.app_server(), block_id, text, &[], "auto")
    }

    fn queue_agent_prompt(&self, block_id: &str, text: &str) -> Result<bool> {
        crate::agent_launch::queue::queue_prompt(&self.0, block_id, text)
    }
    fn take_queued_prompt(&self, block_id: &str, prompts: &[String]) -> Result<Option<String>> {
        crate::agent_launch::queue::take_prompt(&self.0, block_id, prompts)
    }
    fn agent_own_setup(&self, block_id: &str) -> Option<bool> {
        self.0.get_block(block_id)?.agent_own_setup()
    }
    fn registered_agent_command(&self, id: &str) -> Option<String> {
        self.0.own_commands().get(id).map(|command| command.agent.id().to_string())
    }
    fn usual_agent_folder_has(&self, agent: &str, session_id: &str) -> bool {
        crate::agent_launch::agents::Agent::parse(agent).is_some_and(|agent| crate::agent_launch::claude_setup::usual_folder_has(agent, session_id))
    }

    fn app_server_respond(&self, block_id: &str, params: &serde_json::Value) -> Result<serde_json::Value> {
        crate::app_server::rpc::respond(&self.0.app_server(), block_id, params)
    }

    fn app_server_prompt_with(&self, block_id: &str, params: &serde_json::Value) -> Result<serde_json::Value> {
        let text = params.get("text").and_then(serde_json::Value::as_str).unwrap_or("");
        let mode = params.get("mode").and_then(serde_json::Value::as_str).filter(|m| !m.is_empty()).unwrap_or("auto");
        let plan = params.get("plan").and_then(serde_json::Value::as_bool).unwrap_or(false);
        let speed = params.get("speed").and_then(serde_json::Value::as_str);
        crate::app_server::rpc::prompt_with(&self.0.app_server(), block_id, text, &[], mode, plan, speed)
    }

    fn app_server_interrupt(&self, block_id: &str) -> Result<serde_json::Value> {
        crate::app_server::rpc::interrupt(&self.0.app_server(), block_id)
    }

    fn block_todos(&self, block_id: &str) -> Result<serde_json::Value> {
        let block = self.0.get_block(block_id).ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        Ok(serde_json::to_value(block.todos())?)
    }

    fn relay_noted(&self, record: &fugue_feishu::bridge::relay::AgentRelayRecord) {
        crate::relay_rpc::emit_noted(&self.0, record);
    }

    fn agent_catalog(&self, params: &serde_json::Value) -> Result<serde_json::Value> {
        crate::agent_launch::rpc::dispatch(&self.0, "agent.catalog", params)
            .unwrap_or_else(|| Err(anyhow!("agent.catalog is not available")))
    }

    fn set_window_label(&self, window_id: &str, label: &str) -> Result<()> {
        self.0.set_window_label(window_id, label.to_string())
    }

    fn set_session_label(&self, session_id: &str, label: &str) -> Result<()> {
        self.0.set_session_label(session_id, label.to_string())
    }

    fn set_block_label(&self, block_id: &str, label: &str) -> Result<()> {
        self.0.set_block_label(block_id, label.to_string())
    }

    fn set_window_muted(&self, window_id: &str, muted: bool) -> Result<bool> {
        self.0.set_window_muted(window_id, muted)
    }

    fn reorder_windows(&self, session_id: &str, window_ids: &[String]) -> Result<Vec<String>> {
        self.0.reorder_windows(session_id, window_ids)
    }

    fn reorder_sessions(&self, session_ids: &[String]) -> Result<Vec<String>> {
        self.0.reorder_sessions(session_ids)
    }

    fn move_window(&self, window_id: &str, to_session_id: Option<&str>, index: Option<usize>) -> Result<String> {
        let (destination, create) = match to_session_id {
            Some(id) => (id.to_string(), false),
            None => (format!("session:{}", Uuid::new_v4().to_string().to_uppercase()), true),
        };
        Ok(self.0.move_window(window_id, &destination, create, None, index, true)?.session_id)
    }

    fn swap_blocks(&self, block_id: &str, other_block_id: &str) -> Result<()> {
        self.0.swap_blocks(block_id, other_block_id)
    }

    fn move_block(&self, block_id: &str, target_block_id: &str, direction: &str) -> Result<()> {
        self.0.move_block(block_id, target_block_id, direction)
    }

    fn list_dirs(&self, path: &str, prefix: &str) -> Result<Value> {
        crate::fs_rpc::web_shell_dirs(path, prefix)
    }

    fn float_block(&self, block_id: &str, frame: Option<(f64, f64, f64, f64)>) -> Result<String> {
        self.0.float_block(block_id, frame)
    }

    fn dock_block(&self, block_id: &str, direction: Option<&str>) -> Result<()> {
        self.0.dock_block(block_id, direction)
    }

    fn set_layers(&self, changes: &[(String, Option<(f64, f64, f64, f64)>, Option<bool>)]) -> Result<()> {
        let changes: Vec<LayerChange> = changes
            .iter()
            .map(|(id, frame, minimized)| LayerChange { layer_id: id.clone(), frame: *frame, minimized: *minimized })
            .collect();
        self.0.set_layers(&changes)
    }

    fn new_floating_block(&self, anchor_block_id: &str, frame: Option<(f64, f64, f64, f64)>) -> Result<BlockSnapshot> {
        self.0.new_floating_block(anchor_block_id, frame, None, None, None)
    }

    fn move_block_to_window(&self, block_id: &str, to_window_id: Option<&str>) -> Result<String> {
        self.0.move_block_to_window(block_id, to_window_id)
    }
}

/// Where `session.move` places a session in the server's session order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionMoveTarget {
    /// One place earlier (`-1`) or later (`1`); no-op at either end.
    Step(i64),
    /// Immediately before this session (moving before itself is a no-op).
    Before(String),
    /// One-based target index (values past the end move it last; `< 1` is rejected).
    Index(i64),
    /// Move to the end of the list (the `session.move` default when no placement is passed).
    Last,
}

/// Result of `ServerState::move_session`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionMoveOutcome {
    pub session_id: String,
    /// One-based index after the move.
    pub index: usize,
    /// Present only for `SessionMoveTarget::Step`, matching the app control API.
    pub moved: Option<bool>,
}

fn find_session_index(sessions: &[SessionRecord], raw: &str) -> Option<usize> {
    let target = normalize_id(raw, "session");
    sessions
        .iter()
        .position(|s| s.id == target)
        .or_else(|| sessions.iter().position(|s| s.id.eq_ignore_ascii_case(&target)))
}

/// Reorders the items whose ids `wanted` names among the places they hold, in `wanted`'s order
/// (unknown and repeated ids skipped). True when the order changed.
fn reorder_among_slots<T: Clone>(
    items: &mut Vec<T>,
    id: impl Fn(&T) -> &str,
    wanted: &[String],
) -> bool {
    let mut seen = HashSet::new();
    let order: Vec<&String> = wanted
        .iter()
        .filter(|w| items.iter().any(|item| id(item) == w.as_str()) && seen.insert(w.as_str()))
        .collect();
    let slots: Vec<usize> = (0..items.len())
        .filter(|&i| order.iter().any(|w| w.as_str() == id(&items[i])))
        .collect();
    let mut next = items.clone();
    for (slot, w) in slots.iter().zip(order.iter()) {
        let item = items.iter().find(|item| id(item) == w.as_str()).unwrap();
        next[*slot] = item.clone();
    }
    let changed = (0..items.len()).any(|i| id(&items[i]) != id(&next[i]));
    if changed {
        *items = next;
    }
    changed
}

pub fn normalize_id(raw: &str, prefix: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.starts_with(&format!("{prefix}:")) {
        trimmed.to_string()
    } else {
        format!("{prefix}:{trimmed}")
    }
}

fn resolve_cwd(raw: Option<&str>) -> PathBuf {
    if let Some(p) = raw {
        let pb = PathBuf::from(p);
        if pb.is_dir() {
            return pb;
        }
    }
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .filter(|p| p.is_dir())
        .unwrap_or_else(std::env::temp_dir)
}

fn rollup_blocks(blocks: &[BlockSnapshot]) -> Option<WindowActivity> {
    fugue_agents::rollup(
        blocks
            .iter()
            .filter_map(|b| Some((b.block_id.as_str(), b.activity.as_ref()?))),
    )
}

/// Updates block process, title, and working-directory metadata from a poll snapshot
/// without letting stale shell OSC titles or PowerShell's static PEB cwd clobber newer state.
fn apply_process_snapshot(
    meta: &mut BlockMetadata,
    info: fugue_pty::ProcessSnapshot,
    is_windows: bool,
) -> bool {
    let mut changed = false;
    if info.foreground_pid > 0 {
        meta.foreground_pid = info.foreground_pid;
    }
    let prog_changed = !info.program_name.is_empty() && meta.program_name != info.program_name;
    let group_changed = info.foreground_group > 0 && meta.foreground_group != info.foreground_group;
    // The title is still the name a poll gave the program in front: it follows the program,
    // also one started in its place (`sh -c 'exec claude'`: the same process group). Left as
    // it was, the shell's name counted as a title the new program set (`own_title`), and as
    // Claude Code's conversation title with it.
    let title_generated = !meta.title.is_empty() && meta.has_program_title();

    if prog_changed {
        meta.program_name = info.program_name.clone();
        changed = true;
    }
    if group_changed {
        meta.foreground_group = info.foreground_group;
        changed = true;
    }
    // argv only when the foreground program changes: Cursor's CLI runs as `node` with argv[0]
    // `agent` or `cursor-agent`, and a program started through a link is named by argv[0]
    // (`program_shown`, as the app names it).
    if prog_changed || group_changed {
        // A new CLI can have the same name as its predecessor.
        meta.agent_resume = None;
        meta.agent_title = None;
        // Another program is in front: it has yet to enter a terminal UI of its own.
        if meta.entered_tui == Some(true) {
            meta.entered_tui = Some(false);
        }
        let argv = fugue_pty::read_process_argv(info.foreground_pid);
        let shown = shown_program_name(&meta.program_name, &argv, || fugue_pty::executable_path(info.foreground_pid));
        if argv != meta.argv {
            meta.argv = argv;
            changed = true;
        }
        if shown != meta.program_shown {
            meta.program_shown = shown;
            changed = true;
        }
    }
    if (prog_changed || group_changed)
        && !meta.program_name.is_empty()
        && (info.interactive_shell || meta.osc_title_group != meta.foreground_group || title_generated)
        && meta.title != meta.shown_program()
    {
        meta.title = meta.shown_program().to_string();
        changed = true;
    }
    if meta.note_raw_input(info.raw_input) {
        changed = true;
    }
    if info.interactive_shell && !info.cwd.is_empty() {
        let prev_polled = std::mem::replace(&mut meta.last_polled_cwd, info.cwd.clone());
        let polled_changed = !prev_polled.is_empty() && prev_polled != info.cwd;
        let is_ps = is_windows && fugue_pty::is_powershell(&info.program_name);
        if (!is_ps && meta.cwd != info.cwd)
            || (is_ps && (polled_changed || (!meta.osc7_cwd_seen && meta.cwd != info.cwd)))
        {
            meta.cwd = info.cwd;
            changed = true;
        }
    }
    changed
}

/// The name clients show for a process (`program_shown`): empty when it is the process name.
/// argv[0]'s file name, without a login shell's `-`, is the command a link gave it.
fn shown_program_name(process: &str, argv: &[String], executable_path: impl FnOnce() -> Option<String>) -> String {
    let command = argv.first().map(|a| {
        let base = a.rsplit('/').next().unwrap_or(a);
        base.trim_start_matches('-').to_string()
    });
    let shown = fugue_feishu::web_terminal::icons::program_name(process, command.as_deref().unwrap_or(""), executable_path);
    if shown == process { String::new() } else { shown }
}

fn resolved_home_dirs() -> (Option<String>, Option<String>) {
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .filter(|p| !p.as_os_str().is_empty());
    let Some(home_path) = home else {
        return (None, None);
    };
    let raw = home_path.to_string_lossy().into_owned();
    let canonical = std::fs::canonicalize(&home_path)
        .ok()
        .map(|p| {
            let s = p.to_string_lossy().into_owned();
            s.strip_prefix(r"\\?\")
                .map(String::from)
                .unwrap_or(s)
        })
        .filter(|s| !s.is_empty() && s != &raw);
    (Some(raw), canonical)
}

/// What the shell said of its prompt and commands in one piece of output. The prompt goes first:
/// with a command's start it is the one the command was given at, drawn again (a prompt theme does
/// that on Return), and with a command's end that end says enough.
fn shell_signals(effects: &VtEffects) -> [Option<Signal>; 3] {
    let prompt = effects.prompt_started.then_some(Signal::PromptStart);
    let started = effects.command_started.then_some(Signal::CommandStart);
    let ended = effects.command_ended.then_some(Signal::CommandEnd);
    [prompt, started, ended]
}

/// Applies OSC 133;A prompt clearing and OSC 7501 status updates while preserving `updated_at_ms`
/// when a status record remains in the same `state`, so clients never see stale unread badges return.
fn apply_status_effects(
    statuses: &mut BTreeMap<String, ProgramStatusRecord>,
    prompt_started: bool,
    incoming: Vec<fugue_vt::VtProgramStatus>,
) -> bool {
    let mut changed = false;
    if prompt_started {
        let before = statuses.len();
        statuses.retain(|_, v| v.state == 2 || v.state == 4);
        if statuses.len() != before {
            changed = true;
        }
    }
    for st in incoming {
        if st.state == 5 {
            let prefix = format!("{}/", st.id);
            let before = statuses.len();
            statuses.retain(|k, _| !st.id.is_empty() && k != &st.id && !k.starts_with(&prefix));
            if statuses.len() != before {
                changed = true;
            }
        } else {
            let now_ms = Utc::now().timestamp_millis();
            let prev = statuses.get(&st.id);
            let same_state = prev.filter(|p| p.state == st.state);
            let since_ms = same_state.map(|p| p.updated_at_ms).unwrap_or(now_ms);
            let next_rec = ProgramStatusRecord {
                id: st.id.clone(),
                state: st.state,
                kind: st.kind,
                progress: st.progress,
                app: st.app,
                message: st.message,
                title: st.title,
                updated_at_ms: since_ms,
                seen: same_state.is_some_and(|p| p.seen),
            };
            if prev != Some(&next_rec) {
                statuses.insert(st.id, next_rec);
                changed = true;
            }
        }
    }
    changed
}

/// Marks the reports a tab shows an unseen dot for (done 2, blocked 3, error 4) as seen.
fn mark_attention_seen(statuses: &mut BTreeMap<String, ProgramStatusRecord>) -> bool {
    let mut changed = false;
    for rec in statuses.values_mut() {
        if matches!(rec.state, 2..=4) && !rec.seen {
            rec.seen = true;
            changed = true;
        }
    }
    changed
}

const DEFAULT_SESSION_ADJECTIVES: [&str; 36] = [
    "amber", "arid", "bold", "brave", "calm", "cosmic", "crisp", "dawn", "drifting",
    "dusty", "eager", "electric", "fading", "floral", "gentle", "hidden", "humming", "icy",
    "lively", "lunar", "misty", "morning", "polished", "quiet", "restless", "rolling", "shy",
    "silent", "solar", "sparkling", "still", "sunlit", "tidal", "twilight", "wandering", "wispy",
];

const DEFAULT_SESSION_NOUNS: [&str; 48] = [
    "atoll", "basin", "bay", "brook", "canyon", "cedar", "cliff", "cove", "dune", "ember",
    "fjord", "forest", "glade", "harbour", "hollow", "lagoon", "meadow", "mesa", "moor", "orchard",
    "pine", "prairie", "reef", "ridge", "river", "shoal", "sierra", "spire", "steppe", "summit",
    "thicket", "tundra", "valley", "willow", "alcove", "bluff", "creek", "delta", "grotto", "isle",
    "marsh", "narrows", "oasis", "quarry", "savanna", "strait", "terrace", "vale",
];

/// Random `<adjective>-<noun>` session name generator avoiding collisions within a host.
fn generate_default_session_label(existing_lowercase: &HashSet<String>) -> String {
    for _ in 0..64 {
        let bytes = *Uuid::new_v4().as_bytes();
        let adj_idx = (u16::from_le_bytes([bytes[0], bytes[1]]) as usize) % DEFAULT_SESSION_ADJECTIVES.len();
        let noun_idx = (u16::from_le_bytes([bytes[2], bytes[3]]) as usize) % DEFAULT_SESSION_NOUNS.len();
        let candidate = format!("{}-{}", DEFAULT_SESSION_ADJECTIVES[adj_idx], DEFAULT_SESSION_NOUNS[noun_idx]);
        if !existing_lowercase.contains(&candidate) {
            return candidate;
        }
    }

    let seed = Uuid::new_v4().as_bytes()[0] as usize;
    let total = DEFAULT_SESSION_ADJECTIVES.len() * DEFAULT_SESSION_NOUNS.len();
    for offset in 0..total {
        let idx = (seed + offset) % total;
        let adj = DEFAULT_SESSION_ADJECTIVES[idx / DEFAULT_SESSION_NOUNS.len()];
        let noun = DEFAULT_SESSION_NOUNS[idx % DEFAULT_SESSION_NOUNS.len()];
        let candidate = format!("{adj}-{noun}");
        if !existing_lowercase.contains(&candidate) {
            return candidate;
        }
    }

    let base = format!("{}-{}", DEFAULT_SESSION_ADJECTIVES[0], DEFAULT_SESSION_NOUNS[0]);
    let mut suffix = 2usize;
    loop {
        let candidate = format!("{base}-{suffix}");
        if !existing_lowercase.contains(&candidate) {
            return candidate;
        }
        suffix += 1;
    }
}

fn parse_file_url_or_path(raw: &str) -> String {
    if let Some(rest) = raw.strip_prefix("file://") {
        // file://hostname/path -> /path (or C:/path on Windows drive URLs)
        if let Some(slash) = rest.find('/') {
            let decoded = percent_decode(&rest[slash..]);
            let bytes = decoded.as_bytes();
            if bytes.len() >= 3 && bytes[0] == b'/' && bytes[1].is_ascii_alphabetic() && bytes[2] == b':' {
                return decoded[1..].to_string();
            }
            return decoded;
        }
    }
    raw.to_string()
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (from_hex(bytes[i + 1]), from_hex(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn from_hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

// Activity hints (rollout steps 5 and 6): the Claude log tail, input hints, and the
// acknowledge / prompt_sent / interrupted / report_activity / restored operations.
#[path = "activity_hints.rs"]
mod activity_hints;
#[path = "activity_todos.rs"]
pub(crate) mod activity_todos;
#[path = "agent_meta.rs"]
mod agent_meta;
#[path = "state/own_command_run.rs"]
pub(crate) mod own_command_run;
#[path = "app_server_link.rs"]
mod app_server_link;
// Floating panes and moving a pane to another window (`state_floating.rs`).
#[path = "state_floating.rs"]
pub(crate) mod floating;
pub use floating::LayerChange;
// The layouts a client sends with a pane it moved to another window (`state_pane_moves.rs`).
#[path = "state_pane_moves.rs"]
mod pane_moves;
pub use pane_moves::WindowLayoutSpec;

#[cfg(test)]
mod close_focus_tests;

#[cfg(test)]
mod tests {
    use super::*;

    /// The user's own command for an agent, in a shell whose marks come in these pieces: the
    /// unknown program that shows up next is the agent only while that command runs.
    #[test]
    fn a_prompt_drawn_again_as_a_command_starts_does_not_end_it() {
        let agent_after = |pieces: &[&[u8]]| {
            let mut vt = HeadlessTerminal::new(40, 8, 1024 * 1024).unwrap();
            let mut machine = ActivityMachine::new(0, false);
            let front = |program: &str, group: i32| {
                Signal::Process(ProcessFacts { program_name: program.into(), foreground_group: group, entered_tui: Some(true), ..Default::default() })
            };
            machine.apply(front("zsh", 1), 0);
            machine.apply(Signal::LaunchedAs { agent: fugue_protocol::AgentId::Claude, shell: 1 }, 0);
            for piece in pieces {
                for signal in shell_signals(&vt.write(piece)).into_iter().flatten() {
                    machine.apply(signal, 20);
                }
            }
            machine.apply(front("acme", 2), 400);
            machine.activity().agent.clone()
        };
        let runs = Some(fugue_protocol::AgentId::Claude);
        assert_eq!(agent_after(&[b"\x1b]133;A\x07% "]), runs, "the prompt it was typed at, read late");
        assert_eq!(agent_after(&[b"\x1b]133;A\x07% acme\r\n\x1b]133;C\x07"]), runs, "drawn again, all in one read");
        assert_eq!(agent_after(&[b"\x1b]133;C\x07", b"not found\r\n\x1b]133;D;127\x07\x1b]133;A\x07% "]), None);
        assert_eq!(agent_after(&[b"\x1b]133;C\x07not found\r\n\x1b]133;D;127\x07\x1b]133;A\x07% "]), None, "over in one read");
    }

    #[test]
    fn empty_stop_closes_admission_before_the_shutdown_grace_period() {
        let dir = std::env::temp_dir().join(format!("fugue-empty-stop-{}", Uuid::new_v4()));
        let state = ServerState::new(dir.clone(), None);
        assert!(state.terminal_start().is_ok());
        state.prepare_empty_stop().unwrap();
        assert!(state.terminal_start().is_err());
        assert!(state.prepare_empty_stop().is_err());
        drop(state);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn snapshot_queue_reserves_the_whole_screen_and_metadata() {
        let (tx, mut rx) = mpsc::channel(4);
        let kinds = [
            FrameKind::SnapshotBegin, FrameKind::SnapshotChunk,
            FrameKind::SnapshotReady, FrameKind::BlockMeta,
        ];
        let batch = || kinds.iter().map(|&kind| Frame::new(kind, 7, Vec::new())).collect();
        tx.try_send(Frame::new(FrameKind::Pong, 0, Vec::new())).unwrap();
        assert!(!queue_snapshot(&tx, batch()).unwrap());
        assert_eq!(rx.try_recv().unwrap().kind, FrameKind::Pong);
        assert!(rx.try_recv().is_err());
        assert!(queue_snapshot(&tx, batch()).unwrap());
        for kind in kinds {
            assert_eq!(rx.try_recv().unwrap().kind, kind);
        }
        drop(rx);
        assert!(queue_snapshot(&tx, batch()).is_err());
    }

    #[test]
    fn large_snapshots_fit_the_queue_without_oversized_frames() {
        let normal = DEFAULT_SNAPSHOT_CHUNK_LEN;
        assert_eq!(snapshot_chunk_size(42, 1024).unwrap(), normal);
        assert_eq!(snapshot_chunk_size(2 * normal + 1, 5).unwrap(), normal + 1);
        assert!(snapshot_chunk_size(1, 3).is_err());
        assert!(snapshot_chunk_size(fugue_protocol::MAX_FRAME_PAYLOAD_LEN + 1, 4).is_err());
    }

    #[test]
    fn vt_images_preserve_the_live_snapshot_and_graphics_across_handoff() {
        use fugue_protocol::vt_images;
        let mut vt = HeadlessTerminal::new(80, 24, 1 << 20).unwrap();
        vt.write(b"before\r\n\x1b_Ga=T,f=24,s=1,v=1,i=9,c=4,r=2,C=1,q=2;/wAA\x1b\\");
        vt.write(b"\x1b_Ga=f,i=9,f=24,s=1,v=1,z=40,q=2;AAD/\x1b\\after");
        assert!(vt.has_graphics());
        let restored = HeadlessTerminal::decode_snapshot(&vt.encode_snapshot().unwrap()).unwrap();
        for term in [&vt, &restored] {
            let text = term.format_vt().unwrap();
            let mut wire = text.clone();
            assert!(vt_images::append(&mut wire, &term.encode_snapshot().unwrap(), false, 24));
            let (prefix, graphics) = vt_images::split(&wire).unwrap();
            assert_eq!(prefix, text);
            let mut reader = vt_images::Input(graphics);
            assert_eq!(reader.u16(), Some(0));
            let pages = reader.u16().unwrap();
            reader.take(pages as usize * 4).unwrap();
            let mut frames = Vec::new();
            while !reader.0.is_empty() {
                let tag = reader.u16().unwrap();
                let len = reader.u32().unwrap();
                if tag == 10 { reader.u32().unwrap(); }
                let mut record = vt_images::Input(reader.take(len as usize).unwrap());
                if tag == 9 {
                    assert_eq!(record.u16(), Some(0));
                    assert_eq!(record.u32(), Some(9));
                    let number = record.u32().unwrap();
                    assert_eq!(record.u64(), Some(4));
                    frames.push((number, record.0.to_vec()));
                }
            }
            frames.sort();
            assert_eq!(frames, [(1, vec![255, 0, 0, 255]), (2, vec![0, 0, 255, 255])]);
        }
    }

    #[test]
    fn parses_unix_and_windows_osc7_file_urls() {
        assert_eq!(
            parse_file_url_or_path("file://macbook.local/Users/dev/my%20repo"),
            "/Users/dev/my repo"
        );
        assert_eq!(
            parse_file_url_or_path("file://DESKTOP-1/C:/Users/dev/my%20repo"),
            "C:/Users/dev/my repo"
        );
        assert_eq!(parse_file_url_or_path("/plain/path"), "/plain/path");
    }

    #[test]
    fn generates_unique_random_default_session_labels() {
        let mut existing = HashSet::new();
        for _ in 0..40 {
            let label = generate_default_session_label(&existing);
            let parts: Vec<&str> = label.split('-').collect();
            assert_eq!(parts.len(), 2, "expected adjective-noun slug, got {label}");
            assert!(DEFAULT_SESSION_ADJECTIVES.contains(&parts[0]));
            assert!(DEFAULT_SESSION_NOUNS.contains(&parts[1]));
            assert!(existing.insert(label));
        }

        // Fill nearly the entire table except one remaining pair and confirm case-insensitive avoidance
        let mut almost_full = HashSet::new();
        for (ai, adj) in DEFAULT_SESSION_ADJECTIVES.iter().enumerate() {
            for (ni, noun) in DEFAULT_SESSION_NOUNS.iter().enumerate() {
                if !(ai == 3 && ni == 7) {
                    almost_full.insert(format!("{adj}-{noun}"));
                }
            }
        }
        let only_left = generate_default_session_label(&almost_full);
        assert_eq!(
            only_left,
            format!("{}-{}", DEFAULT_SESSION_ADJECTIVES[3], DEFAULT_SESSION_NOUNS[7])
        );
    }

    #[test]
    fn preserves_status_timestamp_on_same_state_and_clears_transient_on_prompt() {
        let mut statuses = BTreeMap::new();
        let st_done = fugue_vt::VtProgramStatus {
            state: 2,
            kind: 0,
            progress: -1,
            id: "agent".to_string(),
            app: "claude".to_string(),
            message: "Done".to_string(),
            title: "Done".to_string(),
        };
        assert!(apply_status_effects(&mut statuses, false, vec![st_done.clone()]));
        let first_ts = statuses["agent"].updated_at_ms;
        std::thread::sleep(std::time::Duration::from_millis(5));

        // Repeating the same state (2 -> 2) preserves updated_at_ms and reports no metadata change
        assert!(!apply_status_effects(&mut statuses, false, vec![st_done]));
        assert_eq!(statuses["agent"].updated_at_ms, first_ts);

        // New working status gets its own timestamp; prompt_started clears transient states (1/3)
        // while keeping completed/failed reports (2/4).
        assert!(apply_status_effects(
            &mut statuses,
            false,
            vec![fugue_vt::VtProgramStatus {
                state: 1,
                kind: 0,
                progress: -1,
                id: "worker".to_string(),
                app: "claude".to_string(),
                message: "Working".to_string(),
                title: "Working".to_string(),
            }],
        ));
        assert!(statuses.contains_key("worker"));

        assert!(apply_status_effects(&mut statuses, true, vec![]));
        assert!(!statuses.contains_key("worker"));
        assert_eq!(statuses.get("agent").map(|s| s.state), Some(2));
        assert_eq!(statuses["agent"].updated_at_ms, first_ts);

        // Actual state transition (2 -> 1 -> 2) generates a fresh timestamp
        assert!(apply_status_effects(
            &mut statuses,
            false,
            vec![fugue_vt::VtProgramStatus {
                state: 1,
                kind: 0,
                progress: -1,
                id: "agent".to_string(),
                app: "claude".to_string(),
                message: "Working".to_string(),
                title: "Working".to_string(),
            }],
        ));
        std::thread::sleep(std::time::Duration::from_millis(5));
        assert!(apply_status_effects(
            &mut statuses,
            false,
            vec![fugue_vt::VtProgramStatus {
                state: 2,
                kind: 0,
                progress: -1,
                id: "agent".to_string(),
                app: "claude".to_string(),
                message: "Done".to_string(),
                title: "Done".to_string(),
            }],
        ));
        assert!(statuses["agent"].updated_at_ms > first_ts);
    }

    #[test]
    fn seen_reports_stay_seen_in_the_same_state_and_a_new_state_is_unseen() {
        let report = |id: &str, state: i32| fugue_vt::VtProgramStatus {
            state,
            kind: 0,
            progress: -1,
            id: id.to_string(),
            app: "claude".to_string(),
            message: String::new(),
            title: String::new(),
        };
        let mut statuses = BTreeMap::new();
        apply_status_effects(&mut statuses, false, vec![report("agent", 2), report("job", 1)]);
        assert!(!statuses["agent"].seen, "a new report is unseen");

        // Only the reports a tab shows a dot for are marked; marking again changes nothing.
        assert!(mark_attention_seen(&mut statuses));
        assert!(statuses["agent"].seen);
        assert!(!statuses["job"].seen, "working reports carry no dot");
        assert!(!mark_attention_seen(&mut statuses));

        // The same state reported again stays seen, as its timestamp stays.
        assert!(!apply_status_effects(&mut statuses, false, vec![report("agent", 2)]));
        assert!(statuses["agent"].seen);

        // A new turn (working, then done again) is a new reply: unseen.
        apply_status_effects(&mut statuses, false, vec![report("agent", 1)]);
        assert!(!statuses["agent"].seen);
        apply_status_effects(&mut statuses, false, vec![report("agent", 2)]);
        assert!(!statuses["agent"].seen);
    }

    #[test]
    fn status_records_from_older_servers_decode_as_unseen() {
        let rec: ProgramStatusRecord = serde_json::from_value(json!({
            "id": "agent", "state": 2, "kind": 0, "progress": -1, "app": "claude",
            "message": "", "title": "", "updated_at_ms": 1
        }))
        .unwrap();
        assert!(!rec.seen);
        let back = serde_json::to_value(&rec).unwrap();
        assert_eq!(back["seen"], json!(false), "always sent, so clients tell a new server from an old one");
    }

    /// A block's metadata as a process poll finds it, with its machine fed as the poll feeds it.
    fn polled(meta: &mut BlockMetadata, group: i32, program: &str, raw_input: Option<bool>) -> (bool, Option<String>) {
        let changed = apply_process_snapshot(
            meta,
            fugue_pty::ProcessSnapshot {
                pid: 100,
                foreground_pid: group,
                foreground_group: group,
                program_name: program.to_string(),
                cwd: String::new(),
                interactive_shell: fugue_pty::is_known_shell(program),
                raw_input,
            },
            false,
        );
        let facts = meta.process_facts();
        meta.feed_activity(vec![Signal::Process(facts)]);
        (changed, meta.to_snapshot(0).agent)
    }

    fn shell_block(entered_tui: Option<bool>) -> BlockMetadata {
        BlockMetadata {
            block_id: "block:B1".to_string(),
            window_id: "window:W1".to_string(),
            session_id: "session:S1".to_string(),
            title: "zsh".to_string(),
            label: None,
            program_name: "zsh".to_string(),
            cwd: "/tmp".to_string(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 100,
            foreground_group: 100,
            starting: false,
            exited: None,
            statuses: BTreeMap::new(),
            osc_title_group: 100,
            last_polled_cwd: String::new(),
            osc7_cwd_seen: false,
            activity: ActivityMachine::new(0, false),
            activity_watch: Default::default(),
            argv: Vec::new(),
            program_shown: String::new(),
            foreground_pid: 100,
            entered_tui,
            agent_title: None,
            agent_resume: None,
            own_command: Default::default(),
            last_user_input_ms: None,
            restored_at_ms: None,
        }
    }

    #[test]
    fn handoff_close_requires_both_agents_in_the_same_tab_and_the_original_turn() {
        let mut old = shell_block(Some(false));
        let mut new = shell_block(Some(false));
        new.block_id = "block:B2".into();
        polled(&mut old, 300, "codex", Some(true));
        polled(&mut new, 400, "claude", Some(true));
        let mut check: CloseHandoff = serde_json::from_value(json!({
            "session_id":old.session_id, "window_id":old.window_id,
            "pid":old.pid, "foreground_group":old.foreground_group, "program":"codex",
            "turn":old.activity.activity().turn, "working":true,
            "replacement":new.block_id, "target":"claude"
        })).unwrap();
        assert!(check.matches(&old, &new));
        assert!(!check.matches(&old, &old));
        check.turn += 1;
        assert!(!check.matches(&old, &new));
        check.turn -= 1;
        new.window_id = "window:W2".into();
        assert!(!check.matches(&old, &new));
        new.window_id.clone_from(&old.window_id);
        new.exited = Some(0);
        assert!(!check.matches(&old, &new));
        new.exited = None;
        old.foreground_group += 1;
        assert!(!check.matches(&old, &new));
    }

    #[test]
    fn agent_resume_id_is_scoped_to_the_live_process_and_agent() {
        let mut meta = shell_block(Some(false));
        polled(&mut meta, 300, "codex", Some(true));
        meta.agent_resume = Some(("codex".into(), "thread".into()));
        meta.agent_title = Some(("codex".into(), "Build".into()));
        assert_eq!(meta.to_meta_payload().agent_resume_id.as_deref(), Some("thread"));
        meta.exited = Some(0);
        assert!(meta.to_meta_payload().agent_resume_id.is_none());
        meta.exited = None;
        polled(&mut meta, 301, "codex", Some(true));
        let frame = meta.to_meta_payload();
        assert!(frame.agent_resume_id.is_none() && frame.agent_title.is_none());
        meta.agent_resume = Some(("claude".into(), "other".into()));
        assert!(meta.to_meta_payload().agent_resume_id.is_none());
    }

    #[test]
    fn an_agents_program_is_the_blocks_agent_once_it_has_entered_its_terminal_ui() {
        let mut meta = shell_block(Some(false));
        // The shell's line editor reads raw input and is no terminal UI of an agent.
        assert_eq!(polled(&mut meta, 100, "zsh", Some(true)), (false, None));
        assert_eq!(meta.entered_tui, Some(false));

        // `codex update`: the agent's program, which only prints. Never the block's agent.
        assert_eq!(polled(&mut meta, 200, "codex", Some(false)), (true, None));
        assert_eq!(polled(&mut meta, 200, "codex", Some(false)), (false, None));
        assert_eq!(polled(&mut meta, 100, "zsh", Some(true)), (true, None));

        // `codex`: its terminal UI opens a moment after the process shows up.
        assert_eq!(polled(&mut meta, 300, "codex", Some(false)), (true, None));
        assert_eq!(polled(&mut meta, 300, "codex", Some(true)), (true, Some("codex".to_string())));
        // It stays the agent while it is in front, also when it lends the terminal to a child
        // that reads lines (an editor's save prompt, a password).
        assert_eq!(polled(&mut meta, 300, "codex", Some(false)), (false, Some("codex".to_string())));

        // Back at the shell, then the same program again without its terminal UI.
        assert_eq!(polled(&mut meta, 100, "zsh", Some(true)), (true, None));
        assert_eq!(polled(&mut meta, 400, "codex", Some(false)), (true, None));
        // An editor's terminal UI is no agent's.
        assert_eq!(polled(&mut meta, 500, "vim", Some(true)), (true, None));
        assert_eq!(meta.entered_tui, Some(true));

        // Every agent the server names, started the same way.
        for (group, (program, id)) in [("claude", "claude"), ("traex", "traex"), ("agy", "agy"), ("cursor-agent", "cursor"), ("gemini", "gemini")]
            .into_iter()
            .enumerate()
        {
            let group = 600 + group as i32;
            assert_eq!(polled(&mut meta, group, program, Some(false)).1, None, "{program}");
            assert_eq!(polled(&mut meta, group, program, Some(true)).1, Some(id.to_string()), "{program}");
        }
    }

    #[test]
    fn conpty_startup_path_never_becomes_a_conversation_title() {
        let mut meta = shell_block(Some(true));
        assert_eq!(polled(&mut meta, 100, "claude", Some(true)).1.as_deref(), Some("claude"));
        meta.title = r"C:\Program Files\Claude\CLAUDE.exe".into();
        meta.apply_quick_agent_title();
        assert_eq!(meta.current_agent_title(), None);
        meta.title = "Review installer.exe".into();
        meta.apply_quick_agent_title();
        assert_eq!(meta.current_agent_title().as_deref(), Some("Review installer.exe"));
    }

    #[test]
    fn a_title_that_was_the_programs_name_follows_the_program_started_in_its_place() {
        // `sh -c 'exec claude'`: another program in the same process group. The shell's name is
        // no title Claude Code set, so it is no conversation title either.
        let mut meta = shell_block(Some(false));
        assert_eq!(polled(&mut meta, 100, "claude", Some(true)), (true, Some("claude".to_string())));
        assert_eq!(meta.title, "claude");
        meta.apply_quick_agent_title();
        assert_eq!(meta.agent_title, None);

        // A title the program in front set itself stays when it starts another in its place.
        let mut meta = shell_block(Some(false));
        meta.title = "nightly build".to_string();
        assert_eq!(polled(&mut meta, 100, "claude", Some(true)), (true, Some("claude".to_string())));
        assert_eq!(meta.title, "nightly build");
    }

    #[test]
    fn a_server_that_cannot_read_the_terminals_mode_names_an_agent_by_its_program() {
        // Windows, or a block without a pty: as before the terminal UI was asked for.
        let mut meta = shell_block(None);
        assert_eq!(polled(&mut meta, 200, "codex", None), (true, Some("codex".to_string())));
        assert_eq!(meta.entered_tui, None);

        // A terminal whose mode stops answering holds nothing back either: the program that
        // was waiting for its terminal UI is the agent again, and one that had it stays.
        let mut meta = shell_block(Some(false));
        assert_eq!(polled(&mut meta, 300, "claude", Some(false)), (true, None));
        assert_eq!(polled(&mut meta, 300, "claude", None), (true, Some("claude".to_string())));
        assert_eq!(polled(&mut meta, 300, "claude", Some(true)), (true, Some("claude".to_string())));
        assert_eq!(polled(&mut meta, 300, "claude", None), (true, Some("claude".to_string())));
        assert_eq!(meta.entered_tui, None);
    }

    #[test]
    fn process_transitions_reset_stale_shell_title_and_preserve_powershell_osc7() {
        use fugue_pty::ProcessSnapshot;

        let mut meta = BlockMetadata {
            block_id: "block:B1".to_string(),
            window_id: "window:W1".to_string(),
            session_id: "session:S1".to_string(),
            title: "user@devbox: /data00/home/user".to_string(),
            label: None,
            program_name: "bash".to_string(),
            cwd: "/data00/home/user".to_string(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 100,
            foreground_group: 100,
            starting: false,
            exited: None,
            statuses: BTreeMap::new(),
            osc_title_group: 100,
            last_polled_cwd: "/data00/home/user".to_string(),
            osc7_cwd_seen: false,
            activity: ActivityMachine::new(0, false),
            activity_watch: Default::default(),
            argv: Vec::new(),
            program_shown: String::new(),
            foreground_pid: 0,
            entered_tui: None,
            agent_title: None,
            agent_resume: None,
            own_command: Default::default(),
            last_user_input_ms: None,
            restored_at_ms: None,
        };

        // 1. Launching `agy` drops stale bash OSC title and resets title to `agy`
        let changed = apply_process_snapshot(
            &mut meta,
            ProcessSnapshot {
                pid: 100,
                foreground_pid: 200,
                foreground_group: 200,
                program_name: "agy".to_string(),
                cwd: "/data00/home/user".to_string(),
                interactive_shell: false,
                raw_input: None,
            },
            false,
        );
        assert!(changed);
        assert_eq!(meta.program_name, "agy");
        assert_eq!(meta.title, "agy");

        // 2. Agent sets its own OSC title in group 200; repeat polls keep it
        meta.title = "Fix remote metadata".to_string();
        meta.osc_title_group = 200;
        let unchanged = apply_process_snapshot(
            &mut meta,
            ProcessSnapshot {
                pid: 100,
                foreground_pid: 200,
                foreground_group: 200,
                program_name: "agy".to_string(),
                cwd: "/data00/home/user/sub".to_string(),
                interactive_shell: false,
                raw_input: None,
            },
            false,
        );
        assert!(!unchanged);
        assert_eq!(meta.title, "Fix remote metadata");
        // Non-interactive program cwd does not replace shell cwd
        assert_eq!(meta.cwd, "/data00/home/user");

        // 3. Returning to interactive `bash` in a new directory updates both title & cwd
        let back_to_shell = apply_process_snapshot(
            &mut meta,
            ProcessSnapshot {
                pid: 100,
                foreground_pid: 100,
                foreground_group: 100,
                program_name: "bash".to_string(),
                cwd: "/data00/home/user/project".to_string(),
                interactive_shell: true,
                raw_input: None,
            },
            false,
        );
        assert!(back_to_shell);
        assert_eq!(meta.program_name, "bash");
        assert_eq!(meta.title, "bash");
        assert_eq!(meta.cwd, "/data00/home/user/project");

        // 4. Windows PowerShell OSC 7 cwd is not overwritten by unchanged PEB cwd,
        //    whereas cmd.exe PEB cwd changes still update `meta.cwd`.
        let mut win_meta = BlockMetadata {
            block_id: "block:B2".to_string(),
            window_id: "window:W2".to_string(),
            session_id: "session:S2".to_string(),
            title: "pwsh".to_string(),
            label: None,
            program_name: "pwsh".to_string(),
            cwd: "C:/Users/dev/repos".to_string(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 500,
            foreground_group: 500,
            starting: false,
            exited: None,
            statuses: BTreeMap::new(),
            osc_title_group: 500,
            last_polled_cwd: String::new(),
            osc7_cwd_seen: true,
            activity: ActivityMachine::new(0, false),
            activity_watch: Default::default(),
            argv: Vec::new(),
            program_shown: String::new(),
            foreground_pid: 0,
            entered_tui: None,
            agent_title: None,
            agent_resume: None,
            own_command: Default::default(),
            last_user_input_ms: None,
            restored_at_ms: None,
        };
        let ps_tick1 = apply_process_snapshot(
            &mut win_meta,
            ProcessSnapshot {
                pid: 500,
                foreground_pid: 500,
                foreground_group: 500,
                program_name: "pwsh".to_string(),
                cwd: r"C:\Users\dev".to_string(),
                interactive_shell: true,
                raw_input: None,
            },
            true,
        );
        assert!(!ps_tick1);
        assert_eq!(win_meta.cwd, "C:/Users/dev/repos");

        let ps_tick2 = apply_process_snapshot(
            &mut win_meta,
            ProcessSnapshot {
                pid: 500,
                foreground_pid: 500,
                foreground_group: 500,
                program_name: "pwsh".to_string(),
                cwd: r"C:\Users\dev".to_string(),
                interactive_shell: true,
                raw_input: None,
            },
            true,
        );
        assert!(!ps_tick2);
        assert_eq!(win_meta.cwd, "C:/Users/dev/repos");

        let cmd_tick = apply_process_snapshot(
            &mut win_meta,
            ProcessSnapshot {
                pid: 500,
                foreground_pid: 700,
                foreground_group: 700,
                program_name: "cmd".to_string(),
                cwd: r"D:\Work".to_string(),
                interactive_shell: true,
                raw_input: None,
            },
            true,
        );
        assert!(cmd_tick);
        assert_eq!(win_meta.cwd, r"D:\Work");
        assert_eq!(win_meta.program_name, "cmd");
    }
}
