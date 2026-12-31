//! The streaming sync, moved from the Mac app into fugue-server: every topic's agent output as
//! Card 2.0 terminal segment cards, the topic root card's state, turn-complete notices with an
//! @mention, finished-turn reposts, exit finalization and resume, the question cards, and
//! auto-binding of agent blocks. A port of `FeishuBridgeSyncEngine`
//! (Sources/Fugue/FeishuBridgeSyncEngine.swift) driven by the server's blocks.
//!
//! What the server does differently from the app, and why:
//! - The agent's state is the server's activity (`activity.v1`: hooks, status records and screen
//!   hints already folded), not the app's OSC fold with its own idle-settle timers, screen
//!   classification and Stop-hook bookkeeping. A turn ends when the server says so.
//! - A block "runs an agent" when the server names one (`agent`, contract C1), the app's
//!   foreground-process check. Blocks the server itself just launched an agent in get the app's
//!   8 s launch grace.
//! - Track A is read by the server's transcript readers (`track_a`), rendered like the app's
//!   virtual screen; the footer's usage (model, context, quota windows, turn duration) is read
//!   from the end of the same record (`usage`), not from the app's incremental tail reader.
//! - The cards' conversation comes from the agents' records alone (`transcript_stream_lines`,
//!   `record_lines`): the app's fallback to the terminal screen is gone, with the resume and
//!   settle windows it needed. An agent the server reads no record of (`reads_record_of`) has
//!   a topic with its state, its turn-complete notices and the prompts it waits on, which are
//!   the one thing still read off the screen (`live_interactive_prompt_lines`, `live_question`).
//! - Output wakes the sync by polling each bound block's `output_seq` every tick (1 s), not by
//!   PTY output observers with a 250 ms debounce; Feishu's 1.5 s patch interval still paces it.
//! - No exit cache files, no typing-reaction removal. (Flat groups follow their session's name
//!   in `group_rename`, run after each pass.)

mod images;
mod own_message;
pub mod pane;
pub(crate) mod share;
mod shown;
pub mod statusline;
pub mod stream_buffer;
pub mod title;
pub mod track_a;
pub mod usage;

#[cfg(test)]
mod tests;

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::panic::AssertUnwindSafe;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use chrono::{DateTime, Utc};
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, Phase};
use futures_util::FutureExt;
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use tracing::{info, warn};

use self::images::CardTarget;
use self::stream_buffer::TerminalStreamBuffer;
use self::track_a::{render_virtual_screen, AgentFilesTrackA, TrackAReading, TrackASource};
use super::auth::{resolved_mention_open_id, FeishuAuthSettings, FeishuReceiveIdType};
use super::card_footer::{build_footer, compact_model_name, FooterContext, FooterExtensionCache, FooterExtensionConfig, UsageSnapshot};
use super::classifier::{classify_normalized_lines, segment_classified_for_feishu_cards, ClassifiedSegment, OutputCategory, OutputDisplayOptions, SegmentOptions};
use super::segment_card::{build_terminal_segment_card_object, CursorPendingQuestion, CursorQuestionOption, TerminalSegmentCardInput};
use super::segmenter::{
    extract_boxed_callout_inner, extract_clean_and_activity_tail_lines, is_horizontal_border_line, is_slash_clear_command,
    is_slash_resume_command, is_tool_header_body, last_top_level_user_prompt_index, trim_hws, trim_ws_nl,
};
use super::settings::{BridgeSettings, GroupLayout};
use super::topics::{
    parse_segment_payload_signature, segment_payload_signature, GroupBinding, LastCard, PaneRoute, ParsedSegmentSignature, ResumeTarget,
    SegmentSignatureInput, SessionKeySources, SessionLayout, ShownRecord, TopicActivityState, TopicBinding, SHA256_PREFIX,
};
use crate::card20::{self, AgentActivityState as CardState, TopicRootCardInput};
use crate::dual_track;
use crate::FeishuService;

/// The feature fugue-server lists in `server.version` once it streams every topic itself.
pub const FEATURE: &str = "feishu_sync.v1";

/// How often the sync looks at the blocks and what it waits for (the app's constants).
#[derive(Debug, Clone, Copy)]
pub struct SyncTiming {
    pub tick: Duration,
    /// The least time between two patches of a card while a turn streams (`minPatchInterval`).
    pub min_patch_interval: f64,
    /// How long a prompt sent from Feishu counts as a working turn before output shows
    /// (`pendingTurnBridgeWindow`).
    pub pending_turn_bridge_window: f64,
    /// How long the agent a topic was opened for may take to appear (`shellLaunchGraceWindow`).
    pub launch_grace: f64,
    /// New segment cards one pass may post (`maxNewRepliesPerTick`).
    pub max_new_replies_per_pass: usize,
    /// The waits between the attempts of a send (`withSendRetries`).
    pub send_retry_delays: [Duration; 3],
    /// How long a block must run an agent before auto-binding opens a topic for it, so the
    /// launcher and the scheduler, which open their own, bind it first.
    pub auto_bind_delay: f64,
    /// How long a topic an earlier server wrote waits for its agent's record to be found before
    /// its state is shown without it.
    pub restore_grace: f64,
    /// How long a card waits for an image it shows to upload, from when that began, and all
    /// cards of one pass together; one that takes longer is added to the card when it is there.
    pub image_wait: Duration,
}

impl Default for SyncTiming {
    fn default() -> Self {
        Self {
            tick: Duration::from_secs(1),
            min_patch_interval: 1.5,
            pending_turn_bridge_window: 12.0,
            launch_grace: 8.0,
            max_new_replies_per_pass: 2,
            send_retry_delays: [Duration::ZERO, Duration::from_millis(300), Duration::from_millis(700)],
            auto_bind_delay: 2.0,
            restore_grace: 8.0,
            image_wait: Duration::from_secs(2),
        }
    }
}

/// A pass can update multiple roots and retry segment sends. Bound the whole operation as
/// well as the individual HTTP requests so one stuck topic cannot stop the serial pump.
const SYNC_PASS_TIMEOUT: Duration = Duration::from_secs(120);

/// Isolate a topic's work in the shared pump. Like cancellation on reload, a timeout or
/// unwind drops the in-flight future. The caller releases its guard and reports the failure.
fn bounded_sync<T>(pass: impl Future<Output = T>) -> impl Future<Output = Result<T>> {
    // Keep the large card-building future off the pump's stack, including in debug builds.
    let pass = Box::pin(pass);
    async move {
        tokio::time::timeout(SYNC_PASS_TIMEOUT, AssertUnwindSafe(pass).catch_unwind())
            .await
            .map_err(|_| anyhow!("Feishu topic sync timed out after {}s", SYNC_PASS_TIMEOUT.as_secs()))?
            .map_err(|_| anyhow!("Feishu topic sync panicked"))
    }
}

/// Rejected patches in a row after which a card is given up on (`maxCardPatchRejections`).
const MAX_CARD_PATCH_REJECTIONS: u32 = 3;
const SEND_RETRY_BASE_DELAY: f64 = 2.0;
const SEND_RETRY_MAX_DELAY: f64 = 60.0;
/// Rows of scrollback a capture keeps (`defaultTailCaptureRows`).
const TAIL_CAPTURE_ROWS: usize = 1200;
/// Feishu's "too many requests" codes.
const RATE_LIMIT_ERROR_CODES: [i64; 5] = [99991400, 230020, 11232, 11233, 11247];

/// `FeishuCardSendFailure`: failed sends of a block's cards, and when to try again.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct SendFailure {
    card_id: Option<String>,
    attempts: u32,
    rejections: u32,
    retry_at: Option<DateTime<Utc>>,
}

/// What a block looked like at its last complete sync (`FeishuSyncedPaneRevision`).
#[derive(Debug, Clone, PartialEq, Eq)]
struct Revision {
    output_seq: u64,
    title: String,
    label: Option<String>,
    tab_title: String,
    workspace: String,
    cwd: String,
    program_name: String,
    foreground_group: i32,
    agent: Option<String>,
    phase: Option<Phase>,
    turn: u64,
    exited: Option<i32>,
}

/// The sync's memory of one block (`FeishuPaneState`): its stream buffer and turn tracking.
#[derive(Debug, Clone, Default)]
pub(crate) struct PaneState {
    pub(crate) buffer: Option<TerminalStreamBuffer>,
    last_track_a: Option<(Vec<String>, i32)>,
    revived_at: Option<DateTime<Utc>>,
    active_session_key: Option<String>,
    last_observed_turn_text: Option<String>,
    last_patch_time: Option<DateTime<Utc>>,
    send_failure: Option<SendFailure>,
    last_synced: Option<Revision>,
    last_completed_turn_elapsed: Option<f64>,
    observed_working: bool,
    /// The latest usage the agent's record reported (`latestUsage`); kept while a read of the
    /// same conversation has none.
    latest_usage: Option<UsageSnapshot>,
    /// The conversation `latest_usage` was read from (the reading's session key).
    latest_usage_key: Option<String>,
    /// A sync this block asked for later (a pending turn's window, a footer refresh).
    resync_at: Option<DateTime<Utc>>,
    /// Which turns of the agent's record are history, while the record has turns
    /// (`transcript_stream_lines`).
    transcript: Option<TranscriptFeed>,
    /// The card a finished turn ended on, and that turn (`own_turn`). It stays as it is: what the
    /// agent does next goes into a card of its own.
    finished_card: Option<(String, u64)>,
    /// The turn that was over when the last prompt from Feishu was typed: as long as the agent is
    /// at none after it, it has not taken the prompt.
    over_at_prompt: Option<u64>,
    /// A topic an earlier server wrote, not taken up yet (`restore_stream`): since when this
    /// one waits for the agent's record, and how the topic's last card stands.
    restoring: Option<(DateTime<Utc>, LastCard)>,
}

impl PaneState {
    /// Keeps the usage `reading` reports. A reading without any keeps the last one only while it
    /// is of the same conversation: the model and context of the conversation the tab ran before
    /// (`/new`, `/resume`, another agent started in the tab) are not this one's.
    fn take_usage(&mut self, reading: &TrackAReading) {
        match &reading.usage {
            Some(usage) => {
                self.latest_usage = Some(usage.clone());
                self.latest_usage_key = reading.session_key.clone();
            }
            None if reading.session_key.is_some() && reading.session_key != self.latest_usage_key => {
                self.latest_usage = None;
                self.latest_usage_key = None;
            }
            None => {}
        }
    }
}

/// A conversation whose record has turns: the user turns that were already there when its topic
/// bound or was revived, or when the terminal switched to it. They are history and never stream
/// again; every later user turn and what follows it does. A screen can only be compared with how
/// it looked before, which is why following one needed resume and settle windows that could
/// swallow a real reply (user report 2026-12-17); turn ids say it exactly.
#[derive(Debug, Clone, Default, PartialEq)]
struct TranscriptFeed {
    session_key: Option<String>,
    history: HashSet<String>,
    /// The agent has shown a conversation it had not written (see `transcript_stream_lines`)
    /// since this was fixed: the record that comes next may be that conversation's.
    unwritten: bool,
    /// Nobody had said anything in the conversation when this was fixed, nor since: what comes
    /// first is new, whoever says it.
    blank: bool,
    /// The agent's turn that came first then, with no prompt before it.
    opening: Option<String>,
}

/// The lines the cards follow when `reading` has turns: from the first user turn that is not
/// history on, as the agent's screen shows them, then the reading's trailer and any picker live
/// on the screen. History is fixed the first time the conversation is read here (a bind, a
/// revive) or when it changes: every user turn is history then, except the
/// last one while the agent is working on it, or a brand-new topic's only one. True in the second
/// value when the history was fixed just now. None when the reading has no turns. (A topic an
/// earlier server wrote has its history from `restore_stream`.)
///
/// A conversation the agent has not written yet (no record, so no key and no turns: a Codex,
/// TRAE, Cursor or Antigravity before its first prompt) shows nothing. Its record, when it
/// comes, is that conversation's as long as it has one user turn: the turn streams, though it
/// finished before this read (a one-word test takes seconds). After a written conversation in
/// the same agent process (`/clear`, a side conversation, a lookup that failed once) the cards
/// stay as they are until a record is found again.
///
/// The agent may open a conversation itself: a command left in the background before `/clear` is
/// over and wakes it, or the user starts with a slash command, which is no user turn. The agent's
/// turn streams as a user turn does, if nobody had said anything when the history was fixed. One
/// that was there by then is history, except the conversation's only one while the agent is
/// working on it, or in a record that has just come.
fn transcript_stream_lines(
    ps: &mut PaneState,
    reading: &TrackAReading,
    screen: &[String],
    working: bool,
    new_topic: bool,
    include_thinking: bool,
    foreground_group: i32,
) -> Option<(Vec<String>, bool)> {
    let turns = reading.turns.as_ref()?;
    let unwritten = reading.session_key.is_none() && turns.is_empty();
    if unwritten {
        let same_process = ps.last_track_a.as_ref().map(|(lines, group)| (lines.clone(), *group)).filter(|(_, g)| *g == foreground_group);
        if let (Some(feed), Some((lines, _))) = (ps.transcript.as_mut().filter(|f| f.session_key.is_some()), same_process) {
            feed.unwritten = true;
            return Some((append_live_interactive_prompt_lines(&live_interactive_prompt_lines(screen), &lines), false));
        }
    }
    let users: Vec<&str> = turns
        .iter()
        .filter(|t| t.kind == dual_track::TranscriptTurnKind::User)
        .map(|t| t.id.as_str())
        .collect();
    let blank = shown::is_blank(turns);
    let fixed_now = ps.transcript.as_ref().is_none_or(|f| f.session_key != reading.session_key);
    if fixed_now {
        let was_unwritten = ps.transcript.as_ref().is_some_and(|f| f.unwritten);
        let mut history: HashSet<String> = users.iter().map(|id| id.to_string()).collect();
        if let Some(last) = users.last() {
            if working || ((new_topic || was_unwritten) && users.len() == 1) {
                history.remove(*last);
            }
        }
        let opening = shown::only_opening(turns).filter(|_| working || was_unwritten).map(|at| turns[at].id.clone());
        ps.transcript = Some(TranscriptFeed { session_key: reading.session_key.clone(), history, unwritten, blank, opening });
    } else if let Some(feed) = ps.transcript.as_mut().filter(|_| !unwritten) {
        // The conversation it was fixed on is read again: nothing unwritten is pending.
        feed.unwritten = false;
        if feed.blank && !blank {
            feed.blank = false;
            feed.opening = shown::opening(turns).map(|at| turns[at].id.clone());
        }
    }
    let feed = ps.transcript.as_ref()?;
    let first_new = turns.iter().position(|t| match t.kind {
        dual_track::TranscriptTurnKind::User => !feed.history.contains(&t.id),
        _ => feed.opening.as_ref() == Some(&t.id),
    });
    let mut lines = first_new.map(|i| render_virtual_screen(&turns[i..], include_thinking)).unwrap_or_default();
    lines.extend(reading.trailer.iter().cloned());
    ps.last_track_a = Some((lines.clone(), foreground_group));
    Some((append_live_interactive_prompt_lines(&live_interactive_prompt_lines(screen), &lines), fixed_now))
}

/// The sync's state in the service.
pub struct SyncRuntime {
    panes: Mutex<HashMap<String, PaneState>>,
    pub(crate) locks: super::topics::BlockLocks,
    footer_cache: FooterExtensionCache,
    track_a: RwLock<Option<Arc<dyn TrackASource>>>,
    timing: RwLock<SyncTiming>,
    /// Blocks a footer refresh or a hook asked to sync at once.
    forced: Arc<Mutex<HashSet<String>>>,
    /// Unbound agent blocks and when auto-binding first saw their agent.
    candidates: Mutex<HashMap<String, DateTime<Utc>>>,
    /// Where `fugue __internal statusline` keeps each terminal's latest report (`None`: nowhere,
    /// footers use the agent's record alone).
    statusline_dir: RwLock<Option<PathBuf>>,
    /// The images in the topics' cards.
    images: images::CardImages,
}

impl Default for SyncRuntime {
    fn default() -> Self {
        Self {
            panes: Mutex::new(HashMap::new()),
            locks: super::topics::BlockLocks::new(),
            footer_cache: FooterExtensionCache::default(),
            track_a: RwLock::new(Some(Arc::new(AgentFilesTrackA))),
            timing: RwLock::new(SyncTiming::default()),
            forced: Arc::new(Mutex::new(HashSet::new())),
            candidates: Mutex::new(HashMap::new()),
            statusline_dir: RwLock::new(None),
            images: images::CardImages::default(),
        }
    }
}

impl SyncRuntime {
    fn pane(&self, block_id: &str) -> PaneState {
        self.panes.lock().get(block_id).cloned().unwrap_or_default()
    }
    fn put_pane(&self, block_id: &str, state: PaneState) {
        self.panes.lock().insert(block_id.to_string(), state);
    }
    fn update_pane(&self, block_id: &str, f: impl FnOnce(&mut PaneState)) {
        f(self.panes.lock().entry(block_id.to_string()).or_default());
    }
    pub(crate) fn forget_block(&self, block_id: &str) -> Option<PaneState> {
        self.forced.lock().remove(block_id);
        self.images.forget_block(block_id);
        self.panes.lock().remove(block_id)
    }
    pub(crate) fn timing(&self) -> SyncTiming {
        *self.timing.read()
    }
    fn track_a(&self) -> Option<Arc<dyn TrackASource>> {
        self.track_a.read().clone()
    }
}

/// What a new topic binding starts with (`new_topic_binding`).
#[derive(Debug, Clone, Default)]
pub struct NewTopic {
    pub block_id: String,
    pub session_id: String,
    pub chat_id: String,
    /// `p2p` or `group`; derived from the chat id when absent.
    pub chat_type: Option<String>,
    pub root_message_id: String,
    /// A card already posted in the topic that the first segment goes into.
    pub first_card_message_id: Option<String>,
    pub tab_title: String,
    /// The server just started the block's agent: it gets the launch grace before it counts as gone.
    pub launched: bool,
    pub scheduled_task_id: Option<String>,
    pub custom_title: Option<String>,
    pub notify_open_id: Option<String>,
}

/// A block with the names around it, as the sync shows it.
#[derive(Debug, Clone)]
pub(crate) struct BlockContext {
    pub(crate) block: BlockSnapshot,
    session_label: String,
    window_label: String,
}

impl BlockContext {
    pub(crate) fn session_label(&self) -> &str {
        &self.session_label
    }
    pub(crate) fn tab_title_text(&self) -> String {
        self.tab_title()
    }
    fn agent_name(&self) -> String {
        agent_display_name(&self.block)
    }
    /// `tab.label ?? (pane.title.isEmpty ? workspaceName : pane.title)`, with the agent's
    /// conversation title as the server resolves it standing in for the tab label the app's
    /// title coordinator sets.
    fn tab_title(&self) -> String {
        [self.window_label.as_str(), self.block.label.as_deref().unwrap_or(""), self.block.agent_title.as_deref().unwrap_or(""), self.block.title.as_str()]
            .into_iter()
            .map(str::trim)
            .find(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| self.session_label.clone())
    }
    fn display_path(&self) -> String {
        abbreviate_home(&self.block.cwd)
    }
    fn revision(&self) -> Revision {
        let b = &self.block;
        Revision {
            output_seq: b.output_seq,
            title: b.title.clone(),
            label: b.label.clone(),
            tab_title: self.tab_title(),
            workspace: self.session_label.clone(),
            cwd: b.cwd.clone(),
            program_name: b.program_name.clone(),
            foreground_group: b.foreground_group,
            agent: b.agent.clone(),
            phase: b.activity.as_ref().map(|a| a.phase),
            turn: own_turn(b),
            exited: b.exited,
        }
    }
}

fn abbreviate_home(path: &str) -> String {
    let home = std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")).unwrap_or_default();
    if !home.is_empty() && path.starts_with(&home) && (path.len() == home.len() || path[home.len()..].starts_with(['/', '\\'])) {
        return format!("~{}", &path[home.len()..]);
    }
    path.to_string()
}

/// The agent's name on cards (`resolveAgentDisplayName`), from the server's agent id.
pub fn agent_display_name(block: &BlockSnapshot) -> String {
    match block.agent.as_deref() {
        Some("claude") => "Claude Code".into(),
        Some("codex") => "Codex".into(),
        Some("traex") => "TRAE".into(),
        Some("agy") => "Antigravity".into(),
        Some("cursor") => "Cursor".into(),
        Some("grok") => "Grok".into(),
        Some("gemini") => "Gemini".into(),
        Some(other) if !other.trim().is_empty() => {
            let mut chars = other.trim().chars();
            chars.next().map(|c| c.to_uppercase().chain(chars).collect()).unwrap_or_else(|| "Agent".into())
        }
        _ => {
            let name = dual_track::detect_agent_name(&block.program_name, &block.title);
            if name.is_empty() { "Agent".into() } else { name }
        }
    }
}

/// Whether the block runs a coding agent now (`isAgentRunningInForeground`): the server names
/// one (contract C1) for a live block.
pub fn block_runs_agent(block: &BlockSnapshot) -> bool {
    block.exited.is_none() && block.agent.as_deref().is_some_and(|a| !a.trim().is_empty())
}

/// The block's state as the server resolves it (`resolveActivityStatus`): its activity phase,
/// else the status records' fold (blocked > error > working > done > idle).
pub fn block_state(block: &BlockSnapshot) -> TopicActivityState {
    if let Some(activity) = &block.activity {
        return match activity.phase {
            Phase::Working => TopicActivityState::Working,
            Phase::Blocked => TopicActivityState::Blocked,
            Phase::Done => TopicActivityState::Done,
            Phase::Error => TopicActivityState::Error,
            Phase::Idle => TopicActivityState::Idle,
        };
    }
    let rank = |s: i32| [3, 4, 1, 2, 0].iter().position(|r| *r == s).unwrap_or(5);
    match block.statuses.values().min_by_key(|s| rank(s.state)).map(|s| s.state) {
        Some(1) => TopicActivityState::Working,
        Some(2) => TopicActivityState::Done,
        Some(3) => TopicActivityState::Blocked,
        Some(4) => TopicActivityState::Error,
        _ => TopicActivityState::Idle,
    }
}

/// The block's state as its cards show it. A turn is over when the agent has ended it, though
/// work it started goes on and may wake the agent later, for something new (in the app the
/// agent's `Stop` hook ended it, whatever its status said). To everything else the block is
/// working until that is done too (`block_state`).
pub(super) fn turn_state(block: &BlockSnapshot) -> TopicActivityState {
    match left_running(block) {
        true => TopicActivityState::Done,
        false => block_state(block),
    }
}

fn left_running(block: &BlockSnapshot) -> bool {
    block.activity.as_ref().is_some_and(|a| a.left_running())
}

/// Which turn the agent is at, or ended last (`BlockActivity::own_turn`).
pub(super) fn own_turn(block: &BlockSnapshot) -> u64 {
    block.activity.as_ref().map(|a| a.own_turn).unwrap_or(0)
}

fn card_state(state: TopicActivityState) -> CardState {
    match state {
        TopicActivityState::Idle => CardState::Idle,
        TopicActivityState::Working => CardState::Working,
        TopicActivityState::Blocked => CardState::Blocked,
        TopicActivityState::Done => CardState::Done,
        TopicActivityState::Error => CardState::Error,
        TopicActivityState::Exited => CardState::Exited,
    }
}

fn card_layout(layout: SessionLayout) -> card20::SessionLayout {
    match layout {
        SessionLayout::Topic => card20::SessionLayout::Topic,
        SessionLayout::Flat => card20::SessionLayout::Flat,
    }
}

fn seconds_since(now: DateTime<Utc>, then: DateTime<Utc>) -> f64 {
    (now - then).num_milliseconds() as f64 / 1000.0
}

fn after(now: DateTime<Utc>, seconds: f64) -> DateTime<Utc> {
    now + chrono::Duration::milliseconds((seconds * 1000.0) as i64)
}

/// `hasAgentProcessExited`: the block is gone or exited, or neither an agent nor an agent's
/// program runs in it and the agent the server launched there is past its grace.
pub fn agent_exited(block: Option<&BlockSnapshot>, binding: &TopicBinding, timing: &SyncTiming, now: DateTime<Utc>) -> bool {
    let Some(block) = block else { return true };
    if block.exited.is_some() {
        return true;
    }
    if block.pid <= 0 || block.starting {
        return false;
    }
    if block_runs_agent(block) || agent_program_in_front(block) {
        return false;
    }
    !awaiting_launched_agent(binding, timing, now)
}

/// An agent's own program is in front though the server names no agent: its terminal UI is not
/// open (the server names a block's agent only once it is). For a block that has a topic this
/// is an agent on its way: started and slow to draw (a cold cache or a busy machine can take
/// that past the launch grace, and a scheduled run whose topic ended meanwhile is lost), or
/// starting again in place. The topic ends when the program is gone from the foreground.
fn agent_program_in_front(block: &BlockSnapshot) -> bool {
    fugue_agents::detect::agent_by_program(&block.program_name).is_some()
}

/// `isAwaitingLaunchedAgent`.
fn awaiting_launched_agent(binding: &TopicBinding, timing: &SyncTiming, now: DateTime<Utc>) -> bool {
    if binding.has_observed_foreground_agent == Some(true) {
        return false;
    }
    binding.launched_from_shell_at.is_some_and(|at| seconds_since(now, at) < timing.launch_grace)
}

/// `hasSettledTurn`: nothing runs, waits for an answer, or is still to be announced.
pub fn has_settled_turn(binding: &TopicBinding) -> bool {
    !matches!(binding.activity_state, TopicActivityState::Working | TopicActivityState::Blocked)
        && binding.pending_turn_prompt.is_none()
        && binding.pending_completion_notify_open_id.is_none()
}

fn auth_settings(cfg: &FeishuConfigDto, settings: &BridgeSettings) -> FeishuAuthSettings {
    FeishuAuthSettings {
        owner_open_id: cfg.owner_open_id.clone(),
        target_id: cfg.receive_id.clone(),
        receive_id_type: FeishuReceiveIdType::parse(&cfg.receive_id_type).unwrap_or(FeishuReceiveIdType::ChatId),
        allow_inbound_control: settings.allow_inbound_control,
        allow_guest_read_only_web_terminal: settings.allow_guest_read_only_web_terminal,
    }
}

/// How `block`'s cards are written.
fn display_options_for(cfg: &FeishuConfigDto, block: &BlockSnapshot) -> OutputDisplayOptions {
    OutputDisplayOptions { recordless: !track_a::reads_record_of(block.agent.as_deref()), ..display_options(cfg) }
}

fn display_options(cfg: &FeishuConfigDto) -> OutputDisplayOptions {
    // Cards are made from the agents' records alone (`record_lines`).
    OutputDisplayOptions { show_tool_calls: cfg.show_tools, show_thinking_process: cfg.show_thinking, transcript: true, recordless: false }
}

fn classify(lines: &[String], display: OutputDisplayOptions) -> Vec<ClassifiedSegment> {
    if lines.is_empty() {
        return Vec::new();
    }
    segment_classified_for_feishu_cards(lines, &SegmentOptions { display_options: display, ..Default::default() })
}

/// `liveInteractivePromptLines`: the interactive prompt still at the bottom of the screen.
pub fn live_interactive_prompt_lines(screen_clean_lines: &[String]) -> Vec<String> {
    let tail = &screen_clean_lines[screen_clean_lines.len().saturating_sub(30)..];
    let classified = classify_normalized_lines(tail, None);
    let blocks = &classified.blocks;
    let Some(last) = blocks.iter().rposition(|b| b.category == OutputCategory::InteractivePrompt) else {
        return Vec::new();
    };
    if !blocks[last + 1..]
        .iter()
        .all(|b| matches!(b.category, OutputCategory::ChromeNoise | OutputCategory::InteractivePrompt))
    {
        return Vec::new();
    }
    let mut start = last;
    while start > 0 && blocks[start - 1].category == OutputCategory::InteractivePrompt {
        start -= 1;
    }
    blocks[start..=last].iter().flat_map(|b| b.lines.clone()).collect()
}

/// `appendLiveInteractivePromptLines`: the live prompt after the transcript, unless its text is
/// already the end of the agent's last reply.
pub fn append_live_interactive_prompt_lines(prompt_lines: &[String], track_a_lines: &[String]) -> Vec<String> {
    let mut prompt: Vec<String> = prompt_lines.to_vec();
    while prompt.first().is_some_and(|l| trim_ws_nl(l).is_empty()) {
        prompt.remove(0);
    }
    while prompt.last().is_some_and(|l| trim_ws_nl(l).is_empty()) {
        prompt.pop();
    }
    if prompt.is_empty() {
        return track_a_lines.to_vec();
    }
    let trailing = normalized_trailing_reply(track_a_lines, (prompt.len() * 4).max(32));
    if !trailing.is_empty() {
        for count in (1..=prompt.len()).rev() {
            let prefix = normalized_dedup_text(&prompt[..count]);
            if prefix.is_empty() || (count < prompt.len() && prefix.chars().count() < 6) {
                continue;
            }
            if trailing.ends_with(&prefix) {
                if count == prompt.len() {
                    return track_a_lines.to_vec();
                }
                let mut remaining: Vec<String> = prompt[count..].to_vec();
                while remaining.first().is_some_and(|l| trim_ws_nl(l).is_empty()) {
                    remaining.remove(0);
                }
                let mut out = track_a_lines.to_vec();
                if !remaining.is_empty() {
                    out.push(String::new());
                    out.extend(remaining);
                }
                return out;
            }
        }
    }
    let mut out = track_a_lines.to_vec();
    out.push(String::new());
    out.extend(prompt);
    out
}

fn normalized_trailing_reply(lines: &[String], max_non_empty: usize) -> String {
    let turn_start = last_top_level_user_prompt_index(lines).map(|i| i + 1).unwrap_or(0);
    if turn_start >= lines.len() {
        return String::new();
    }
    let mut reply_start = turn_start;
    for idx in (turn_start..lines.len()).rev() {
        let line = &lines[idx];
        if !line.starts_with(' ') && !line.starts_with('\t') && (line.starts_with('●') || line.starts_with('⏺')) {
            let rest: String = line.chars().skip(1).collect();
            if is_tool_header_body(trim_hws(&rest)) {
                reply_start = idx + 1;
                break;
            }
        }
    }
    let mut tail: Vec<String> = lines[reply_start..]
        .iter()
        .rev()
        .filter(|l| !trim_ws_nl(l).is_empty())
        .take(max_non_empty)
        .cloned()
        .collect();
    tail.reverse();
    normalized_dedup_text(&tail)
}

fn normalized_dedup_text(lines: &[String]) -> String {
    static LINK: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let link = LINK.get_or_init(|| regex::Regex::new(r"\[([^\]]+)\]\([^\)]+\)").unwrap());
    let mut compact = String::new();
    for raw in lines {
        let mut line = trim_ws_nl(raw).to_string();
        if line.is_empty() {
            continue;
        }
        if let Some(boxed) = extract_boxed_callout_inner(&line) {
            line = boxed;
        }
        for bullet in ["● ", "⏺ ", "• "] {
            if let Some(rest) = line.strip_prefix(bullet) {
                line = trim_hws(rest).to_string();
                break;
            }
        }
        if line.contains("](") {
            line = link.replace_all(&line, "$1").into_owned();
        }
        let line = line.replace('`', "").replace("**", "").replace("__", "").replace("~~", "");
        compact.extend(line.to_lowercase().chars().filter(|c| !c.is_whitespace() && *c != '\u{A0}'));
    }
    compact
}

/// `isEchoedPromptOnly`: the delta is only the prompt the agent echoed, before any reply.
pub fn is_echoed_prompt_only(delta: &[String], pending_prompt: Option<&str>) -> bool {
    let Some(prompt) = pending_prompt.map(trim_ws_nl).filter(|p| !p.is_empty()) else { return false };
    let unwrap = |raw: &str| -> Option<String> {
        let trimmed = trim_hws(raw);
        if trimmed.is_empty() || is_horizontal_border_line(trimmed) {
            return None;
        }
        let mut c = trimmed.to_string();
        for ch in ["│", "┃", "|"] {
            if let Some(rest) = c.strip_prefix(ch) {
                c = trim_hws(rest).to_string();
            }
            if let Some(rest) = c.strip_suffix(ch) {
                c = trim_hws(rest).to_string();
            }
        }
        for p in ["> ", "❯ ", "› "] {
            if let Some(rest) = c.strip_prefix(p) {
                c = trim_hws(rest).to_string();
                break;
            }
        }
        (!c.is_empty()).then_some(c)
    };
    if prompt.starts_with("⇄ ") {
        let mut saw_header = false;
        let mut saw_blank_after = false;
        for raw in delta {
            if trim_hws(raw).is_empty() {
                if saw_header {
                    saw_blank_after = true;
                }
                continue;
            }
            let Some(c) = unwrap(raw) else { continue };
            if !saw_header {
                if c.starts_with("[Fugue Agent Relay from ") {
                    saw_header = true;
                    continue;
                }
                return false;
            }
            if saw_blank_after || ["⏺", "●", "• ", "⚙", "🔧", "→ "].iter().any(|p| c.starts_with(p)) {
                return false;
            }
        }
        return saw_header;
    }
    let expected: Vec<&str> = prompt.split('\n').map(trim_hws).filter(|l| !l.is_empty()).collect();
    if expected.is_empty() {
        return false;
    }
    let mut matched = 0;
    for raw in delta {
        let Some(c) = unwrap(raw) else { continue };
        if matched < expected.len() && c == expected[matched] {
            matched += 1;
            continue;
        }
        return false;
    }
    matched > 0
}

/// `stripLeadingShellLaunchEcho`: drops the shell's echo of the launch command typed for the agent.
pub fn strip_leading_shell_launch_echo(lines: &[String], launch_command: Option<&str>) -> Vec<String> {
    let Some(command) = launch_command.filter(|c| !c.is_empty()) else { return lines.to_vec() };
    let mut idx = 0;
    let mut stripped = false;
    while idx < lines.len() {
        let trimmed = trim_hws(&lines[idx]);
        if trimmed.is_empty() {
            idx += 1;
            continue;
        }
        if !stripped {
            if trimmed.contains(command) {
                stripped = true;
                idx += 1;
                continue;
            }
            if command.chars().count() > 24 && idx + 1 < lines.len() {
                let max_end = (idx + 3).min(lines.len() - 1);
                let mut joined = trimmed.to_string();
                let mut matched_end = None;
                for end in idx + 1..=max_end {
                    joined.push_str(trim_hws(&lines[end]));
                    if joined.contains(command) {
                        matched_end = Some(end);
                        break;
                    }
                }
                if let Some(end) = matched_end {
                    stripped = true;
                    idx = end + 1;
                    continue;
                }
            }
        }
        break;
    }
    if !stripped {
        return lines.to_vec();
    }
    while idx < lines.len() && trim_hws(&lines[idx]).is_empty() {
        idx += 1;
    }
    lines[idx.min(lines.len())..].to_vec()
}

/// `hasBalancedCodeFences`: an even number of fences before `cut`.
pub fn has_balanced_code_fences(lines: &[String], cut: usize) -> bool {
    let mut in_fence = false;
    for line in &lines[..cut.min(lines.len())] {
        let t = trim_hws(line);
        if t.starts_with("```") || t.starts_with("~~~") {
            in_fence = !in_fence;
        }
    }
    !in_fence
}

/// `sendRetryDelay`: 2 s, doubling, at most a minute.
fn send_retry_delay(failures: u32) -> f64 {
    let n = failures.clamp(1, 16) - 1;
    (SEND_RETRY_BASE_DELAY * 2f64.powi(n as i32)).min(SEND_RETRY_MAX_DELAY)
}

/// `classifySendFailure`: only a Feishu error code other than a rate limit is a rejection.
fn is_rejection(error: &anyhow::Error) -> bool {
    let text = error.to_string();
    static CODE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let re = CODE.get_or_init(|| regex::Regex::new(r"code[\s=:]+(\d{4,})").unwrap());
    re.captures(&text)
        .and_then(|c| c[1].parse::<i64>().ok())
        .is_some_and(|code| code > 0 && !RATE_LIMIT_ERROR_CODES.contains(&code))
}

/// The question an agent's picker shows on screen, as the segment card shows it, with whose
/// picker it is (`cursor` or `claude`).
#[derive(Debug, Clone)]
pub(crate) struct LiveQuestion {
    pub(crate) card: CursorPendingQuestion,
    pub(crate) kind: &'static str,
}

impl LiveQuestion {
    fn signature(&self) -> String {
        let q = &self.card;
        let selected: Vec<String> = q.options.iter().map(|o| if o.is_selected { "1".into() } else { "0".into() }).collect();
        format!("{}|{}|{}|{}|{}", q.id, q.question_index, q.highlighted_index, selected.join(""), q.other_text)
    }
}

/// `AgentInteractiveQuestionParser.parseScreen` for the pickers the server reads: Cursor's
/// AskQuestion form on screen, and Claude Code's AskUserQuestion picker on screen with its
/// question from the log.
pub(crate) fn live_question(block: &BlockSnapshot, viewport: &str) -> Option<LiveQuestion> {
    if block.exited.is_some() {
        return None;
    }
    if let Some(pq) = dual_track::cursor_pending_question_on_screen(viewport) {
        let index = pq.current_question.unwrap_or(0);
        let item = pq.questions.get(index).or_else(|| pq.questions.first())?;
        let highlighted = pq.highlighted_option.unwrap_or(0);
        return Some(LiveQuestion {
            card: CursorPendingQuestion {
                id: pq.tool_use_id.clone(),
                title: if item.header.is_empty() { "Question".into() } else { item.header.clone() },
                question_index: index,
                total_questions: pq.total_questions.unwrap_or(pq.questions.len()).max(1),
                prompt: item.question.clone(),
                allow_multiple: item.multi_select,
                options: item
                    .options
                    .iter()
                    .enumerate()
                    .map(|(i, o)| CursorQuestionOption { label: o.label.clone(), is_selected: false, is_highlighted: i == highlighted })
                    .collect(),
                highlighted_index: highlighted,
                other_selected: false,
                other_text: String::new(),
            },
            kind: "cursor",
        });
    }
    if block.agent.as_deref() == Some("claude") {
        let row = dual_track::claude_picker_cursor_row(viewport, "")?;
        let pq = dual_track::extract_dual_track(block, viewport).pending_question?;
        if pq.picker_kind.as_deref().is_some_and(|k| k != "claude") {
            return None;
        }
        let index = pq.current_question.unwrap_or(0);
        let item = pq.questions.get(index).or_else(|| pq.questions.first())?;
        dual_track::claude_picker_cursor_row(viewport, &dual_track::claude_question_key(&item.question))?;
        return Some(LiveQuestion {
            card: CursorPendingQuestion {
                id: pq.tool_use_id.clone(),
                title: if item.header.is_empty() { "Question".into() } else { item.header.clone() },
                question_index: index,
                total_questions: pq.questions.len().max(1),
                prompt: item.question.clone(),
                allow_multiple: item.multi_select,
                options: item
                    .options
                    .iter()
                    .enumerate()
                    .map(|(i, o)| CursorQuestionOption { label: o.label.clone(), is_selected: false, is_highlighted: i == row })
                    .collect(),
                highlighted_index: row,
                other_selected: false,
                other_text: String::new(),
            },
            kind: "claude",
        });
    }
    None
}

struct Capture {
    /// The end of the screen, cleaned: read for a prompt the agent waits on, never as the
    /// conversation.
    screen_clean_lines: Vec<String>,
    viewport: String,
}

/// What a segment card shows, for `segment_card`.
struct SegmentCard<'a> {
    agent_name: &'a str,
    tab_title: &'a str,
    display_path: &'a str,
    state: TopicActivityState,
    text: &'a str,
    index: usize,
    sealed: bool,
    pending_prompt: Option<&'a str>,
    block_id: &'a str,
    allow_inbound: bool,
    mention: Option<&'a str>,
    footer: Option<&'a str>,
    question: Option<&'a LiveQuestion>,
}

impl SegmentCard<'_> {
    fn signature(&self) -> String {
        let qsig = self.question.map(LiveQuestion::signature);
        segment_payload_signature(&SegmentSignatureInput {
            agent_name: self.agent_name,
            tab_title: self.tab_title,
            display_path: self.display_path,
            activity_state: self.state,
            terminal_text: self.text,
            segment_index: self.index as i64,
            is_sealed: self.sealed,
            pending_prompt: self.pending_prompt,
            mention_open_id: self.mention,
            footer: self.footer,
            cursor_question_signature: qsig.as_deref(),
        })
    }

    fn card(&self, display: OutputDisplayOptions, visible: Option<&ClassifiedSegment>) -> Value {
        build_terminal_segment_card_object(&TerminalSegmentCardInput {
            agent_name: self.agent_name.into(),
            tab_title: self.tab_title.into(),
            display_path: self.display_path.into(),
            activity_state: card_state(self.state),
            terminal_text: self.text.into(),
            segment_index: self.index.max(1),
            is_sealed: self.sealed,
            pending_prompt: self.pending_prompt.map(str::to_string),
            block_id: self.block_id.into(),
            allow_inbound_control: self.allow_inbound,
            mention_open_id: self.mention.map(str::to_string),
            preclassified_visible_items: visible.map(|s| s.visible_items.clone()),
            display_options: display,
            footer: self.footer.map(str::to_string),
            cursor_question: self.question.map(|q| q.card.clone()),
        })
    }
}

impl FeishuService {
    // MARK: - Test seams

    /// Where Track A is read from (`None`: no agent has a record). Tests pass a fake.
    #[doc(hidden)]
    pub fn set_track_a_source(&self, source: Option<Arc<dyn TrackASource>>) {
        *self.sync.track_a.write() = source;
    }

    /// The directory `fugue __internal statusline` writes to in this server's terminals
    /// (`FUGUE_STATUSLINE_DIR`); card footers read the agents' status line reports from it.
    pub fn set_statusline_dir(&self, dir: Option<PathBuf>) {
        *self.sync.statusline_dir.write() = dir;
    }

    /// Where the terminals' status line reports are kept (`set_statusline_dir`).
    pub fn statusline_dir(&self) -> Option<PathBuf> {
        self.sync.statusline_dir.read().clone()
    }

    /// Drops a terminal's status line report: the file after `/clear`, the folder once the
    /// terminal is gone (`clearStatuslineSnapshot`).
    pub(crate) fn clear_statusline_report(&self, block_id: &str, remove_directory: bool) {
        let dir = self.sync.statusline_dir.read().clone();
        if let (Some(dir), Some(key)) = (dir, statusline::pane_key(block_id)) {
            statusline::remove(&dir, &key, remove_directory);
        }
    }

    /// The record's usage with the agent's own status line report laid over it (`mergeUsage`).
    fn usage_with_statusline(&self, ctx: &BlockContext, binding: &TopicBinding, ps: &PaneState, now: DateTime<Utc>) -> Option<UsageSnapshot> {
        let base = ps.latest_usage.clone();
        let agent = ctx.block.agent.as_deref().filter(|a| matches!(*a, "claude" | "agy"));
        let (Some(agent), Some(dir)) = (agent, self.sync.statusline_dir.read().clone()) else { return base };
        let Some(key) = statusline::pane_key(&ctx.block.block_id) else { return base };
        let now_ms = now.timestamp_millis();
        let report = statusline::read_fresh(&dir, &key, now_ms);
        let session_key = binding.agent_session_key.clone().or(ps.active_session_key.clone()).unwrap_or_default();
        let session_id = session_key.trim().split_once(':').map(|(_, id)| id.to_string()).unwrap_or(session_key.trim().to_string());
        statusline::merge_usage(base, report.as_ref(), Some(agent), &session_id, now_ms)
    }

    /// The sync's waits and limits (tests shorten them).
    #[doc(hidden)]
    pub fn set_sync_timing(&self, timing: SyncTiming) {
        *self.sync.timing.write() = timing;
    }

    // MARK: - Topics

    /// A binding for a topic the server opened (its launcher, a scheduled run, `/new`,
    /// `feishu.bind_block`), as the app's `launchAgentAndBindTopic` fills one.
    pub(crate) fn new_topic_binding(&self, topic: NewTopic) -> TopicBinding {
        let now = Utc::now();
        let mut b = TopicBinding::new(&topic.block_id, &topic.root_message_id, now);
        b.binding_id = uuid::Uuid::new_v4().to_string();
        b.session_id = topic.session_id.clone();
        let chat_id = topic.chat_id.trim().to_string();
        let chat_type = topic.chat_type.clone().filter(|t| !t.trim().is_empty()).unwrap_or_else(|| {
            if chat_id.starts_with("oc_") { "group".into() } else { "p2p".into() }
        });
        b.chat_id = (!chat_id.is_empty()).then(|| chat_id.clone());
        b.chat_type = Some(chat_type.clone());
        b.record_root_thread(&topic.root_message_id, b.chat_id.clone().as_deref(), Some(&chat_type), SessionLayout::Topic);
        b.streaming_message_id = topic.root_message_id.clone();
        if let Some(card) = topic.first_card_message_id.as_deref().filter(|c| !c.is_empty()) {
            b.streaming_message_id = card.to_string();
            b.card_message_id = Some(card.to_string());
            b.append_historical_card_id(card);
        }
        b.tab_title = topic.tab_title.clone();
        b.scheduled_task_id = topic.scheduled_task_id.clone();
        b.custom_topic_title = topic.custom_title.clone();
        b.notify_open_id = topic.notify_open_id.clone();
        b.activity_state = TopicActivityState::Working;
        if topic.launched {
            b.launched_from_shell_at = Some(now);
        }
        if let Some(block) = self.bridge.get_block(&topic.block_id) {
            b.agent_name = agent_display_name(&block);
            b.display_path = abbreviate_home(&block.cwd);
            if block_runs_agent(&block) {
                b.has_observed_foreground_agent = Some(true);
            }
            if b.tab_title.is_empty() {
                b.tab_title = block.label.clone().unwrap_or(block.title.clone());
            }
        }
        if let Some(session) = self.bridge.list_sessions().into_iter().find(|s| s.session_id == topic.session_id) {
            b.workspace_name = session.label;
        }
        b
    }

    /// Takes `binding` into the store (replacing the block's previous one) and starts its stream
    /// from what the block shows now.
    pub(crate) fn adopt_topic_binding(&self, binding: TopicBinding) {
        let block_id = binding.block_id.clone();
        let initial_card = binding.card_message_id.clone();
        self.sync.forget_block(&block_id);
        {
            let mut topics = self.topics.write();
            topics.set_binding(binding);
            topics.flush();
        }
        // The card streams the agent's record from its first sync on; nothing on the screen
        // is its history.
        let mut buffer = TerminalStreamBuffer::new();
        buffer.initialize_on_bind(&[], initial_card.as_deref(), false);
        self.sync.update_pane(&block_id, |p| {
            p.buffer = Some(buffer);
            p.last_patch_time = Some(Utc::now());
        });
    }

    /// Opens a topic for `block` in the thread of `reply_to` (`/new`, the six-button card): its root
    /// card there, the stream after it.
    pub(crate) async fn open_topic_in_thread(&self, block: &BlockSnapshot, reply_to: &str, chat_id: &str, chat_type: Option<&str>) {
        if self.is_personal_trigger_block(&block.block_id) { return; }
        let cfg = self.get_config();
        let ctx = self.block_context(&block.block_id).unwrap_or(BlockContext {
            block: block.clone(),
            session_label: String::new(),
            window_label: String::new(),
        });
        let mut root = TopicRootCardInput {
            agent_name: ctx.agent_name(),
            tab_title: ctx.tab_title(),
            workspace_name: ctx.session_label.clone(),
            display_path: ctx.display_path(),
            activity_state: CardState::Working,
            block_id: block.block_id.clone(),
            layout: card20::SessionLayout::Topic,
            ..Default::default()
        };
        self.fill_root_card_options(
            &mut root,
            &cfg,
            chat_type.unwrap_or(if chat_id.starts_with("oc_") { "group" } else { "p2p" }),
            Some(chat_id).filter(|c| !c.is_empty()),
        );
        let card = card20::build_topic_root_card_object(&root);
        let Ok(root_id) = self.messenger().reply_card_in_thread(&cfg, reply_to, &card).await else {
            warn!(block = %block.block_id, "could not post the topic's root card");
            return;
        };
        let mut binding = self.new_topic_binding(NewTopic {
            block_id: block.block_id.clone(),
            session_id: block.session_id.clone(),
            chat_id: chat_id.to_string(),
            chat_type: chat_type.map(str::to_string),
            root_message_id: root_id,
            tab_title: ctx.tab_title(),
            launched: true,
            ..Default::default()
        });
        // A reply to the message that opened the topic goes to the block too.
        binding.append_historical_card_id(reply_to);
        self.adopt_topic_binding(binding);
    }

    /// The topic options of a root card the server posts (`buildTopicRootCardData`'s
    /// arguments): the web terminal link, the relay and share buttons while inbound control is
    /// on, and whether group members must @mention the bot (`groupRequiresBotMention`, from what
    /// the server knows of the group's bots without waiting).
    pub(crate) fn fill_root_card_options(&self, root: &mut TopicRootCardInput, cfg: &FeishuConfigDto, chat_type: &str, chat_id: Option<&str>) {
        let bot = self.runtime.read().bot_identity.clone();
        let settings = BridgeSettings::from_config(cfg);
        root.allow_inbound_control = settings.allow_inbound_control;
        root.enable_share_to_group_callback = settings.allow_inbound_control;
        root.enable_web_terminal_callback = false;
        root.web_terminal_url = if root.activity_state == CardState::Exited {
            None
        } else {
            self.create_web_link(&root.block_id, true, false, "http://127.0.0.1").ok().map(|l| l.url)
        };
        root.requires_group_bot_mention = chat_type != "p2p" && self.group_requires_bot_mention_now(chat_id, &settings);
        root.mention_scope_missing = self.group_scope_missing();
        root.bot_mention_name = bot.bot_name.clone();
    }

    /// The block with its session and window names.
    pub(crate) fn block_context(&self, block_id: &str) -> Option<BlockContext> {
        for session in self.bridge.list_sessions() {
            for window in &session.windows {
                if let Some(block) = window.blocks.iter().find(|b| b.block_id == block_id) {
                    return Some(BlockContext {
                        block: block.clone(),
                        session_label: session.label.clone(),
                        window_label: window.label.clone(),
                    });
                }
            }
        }
        self.bridge.get_block(block_id).map(|block| BlockContext { block, session_label: String::new(), window_label: String::new() })
    }

    fn all_block_contexts(&self) -> Vec<BlockContext> {
        let mut out = Vec::new();
        for session in self.bridge.list_sessions() {
            for window in &session.windows {
                for block in &window.blocks {
                    out.push(BlockContext {
                        block: block.clone(),
                        session_label: session.label.clone(),
                        window_label: window.label.clone(),
                    });
                }
            }
        }
        out
    }

    fn capture(&self, block_id: &str) -> Option<Capture> {
        let raw = self.bridge.capture_plain(block_id, false).ok()?;
        let lines: Vec<&str> = raw.split('\n').collect();
        let tail = lines[lines.len().saturating_sub(TAIL_CAPTURE_ROWS)..].join("\n");
        let (clean, _) = extract_clean_and_activity_tail_lines(&tail, None, 24);
        let viewport = self.bridge.capture_viewport(block_id, false).unwrap_or_default();
        Some(Capture { screen_clean_lines: clean, viewport })
    }

    // MARK: - The loop

    /// Runs the sync while the bridge is on: every tick it streams the bound blocks that changed,
    /// ends the topics of agents that exited, and auto-binds new agent blocks.
    pub(crate) async fn run_sync_loop(self: Arc<Self>) {
        loop {
            let tick = self.sync.timing().tick;
            tokio::time::sleep(tick).await;
            self.sync_tick().await;
            self.schedule_flat_group_auto_renames(Utc::now());
            if self.get_config().enabled {
                self.reconcile_group_bindings().await;
            }
            self.reconcile_pane_routes();
        }
    }

    /// One pass of the sync (`tickStreamingLoop`).
    pub async fn sync_tick(&self) {
        let cfg = self.get_config();
        if !cfg.enabled || cfg.app_id.trim().is_empty() {
            return;
        }
        let settings = BridgeSettings::from_config(&cfg);
        let timing = self.sync.timing();
        self.sync.images.begin_pass();
        let now = Utc::now();
        let contexts = self.all_block_contexts();
        let by_id: HashMap<&str, &BlockContext> = contexts.iter().map(|c| (c.block.block_id.as_str(), c)).collect();
        let forced: HashSet<String> = std::mem::take(&mut *self.sync.forced.lock());

        // Bound blocks: end the topics of agents that are gone, stream the ones that changed.
        let bound: Vec<TopicBinding> = self.topics.read().bindings().values().cloned().collect();
        for binding in &bound {
            let ctx = by_id.get(binding.block_id.as_str()).copied();
            if self.sync.locks.is_locked(&binding.block_id) {
                continue;
            }
            if agent_exited(ctx.map(|c| &c.block), binding, &timing, now) {
                // While an active scheduled run is still waiting for its login shell / agent to
                // start (bounded by the scheduler's own `agent_startup_timeout`), do not tear down
                // its topic binding prematurely just because `launch_grace` elapsed.
                let awaiting_scheduled_launch = ctx.is_some_and(|c| c.block.exited.is_none())
                    && binding.has_observed_foreground_agent != Some(true)
                    && self
                        .schedules
                        .get()
                        .is_some_and(|rt| rt.engine.has_active_run_awaiting_agent(&binding.block_id));
                if !awaiting_scheduled_launch {
                    let reason = if ctx.is_none() { "its block is gone" } else { "the agent exited" };
                    self.finalize_exited_topic(&binding.block_id, ctx.map(|c| c.block.clone()), true, reason).await;
                    continue;
                }
            }
            let Some(ctx) = ctx else { continue };
            let force = forced.contains(&binding.block_id);
            let state = self.sync.pane(&binding.block_id);
            let due = state.resync_at.is_some_and(|at| now >= at);
            let pending = matches!(binding.activity_state, TopicActivityState::Working | TopicActivityState::Blocked)
                || binding.pending_turn_prompt.is_some()
                || binding.pending_completion_notify_open_id.is_some();
            if !force && !due && !pending && state.last_synced.as_ref() == Some(&ctx.revision()) {
                continue;
            }
            // The block as it is now: the topics before this one waited for Feishu, and what the
            // agent has written since is read, too. With the state of a moment ago that would be
            // taken for the end of a turn that was over then.
            let Some(block) = self.bridge.get_block(&binding.block_id) else { continue };
            if let Err(err) = self.sync_block(&BlockContext { block, ..ctx.clone() }, force || due, false).await {
                warn!(block = %binding.block_id, error = %err, "Feishu sync of a topic failed");
            }
        }
        // After the topics: a card just updated has its images already.
        self.show_late_images(&cfg).await;

        // Auto-binding: an agent block without a topic gets one in the default target, and a
        // routed block gets one in its route's group whether or not auto-binding is on
        // (`discoversPanes`).
        let auto_bind = self.may_auto_bind(&settings);
        if auto_bind || !self.topics.read().pane_routes().is_empty() {
            let app_routes: HashSet<String> = self.topic_routes.read().values().cloned().collect();
            let mut seen: HashMap<String, DateTime<Utc>> = HashMap::new();
            let previous = std::mem::take(&mut *self.sync.candidates.lock());
            for ctx in &contexts {
                let id = ctx.block.block_id.as_str();
                if !block_runs_agent(&ctx.block)
                    || self.topics.read().binding(id).is_some()
                    || app_routes.contains(id)
                    || self.sync.locks.is_locked(id)
                    || !(auto_bind || self.active_pane_route(id, &settings).is_some())
                    || !self.may_create_topic(id, &cfg, &settings)
                {
                    continue;
                }
                let first_seen = previous.get(id).copied().unwrap_or(now);
                if seconds_since(now, first_seen) < timing.auto_bind_delay {
                    seen.insert(id.to_string(), first_seen);
                    continue;
                }
                if let Err(err) = self.sync_block(ctx, false, true).await {
                    warn!(block = %id, error = %err, "Feishu auto-binding failed");
                }
            }
            *self.sync.candidates.lock() = seen;
        }
        self.save_topics();
    }

    /// Auto-binding runs when the settings ask for it and no older app streams its own topics:
    /// an app that is connected and never handed its topics over still auto-binds itself.
    fn may_auto_bind(&self, settings: &BridgeSettings) -> bool {
        settings.auto_bind_agent_panes && (!self.app_inbound.is_subscribed() || self.topics.read().app_imported_at().is_some())
    }

    /// `activeGroupBinding(forPane:)`: the flat group the block is bound to, while groups are flat.
    pub(crate) fn active_group_binding(&self, block_id: &str, settings: &BridgeSettings) -> Option<GroupBinding> {
        (settings.group_session_layout == GroupLayout::Flat)
            .then(|| self.topics.read().group_binding_for_block(block_id).cloned())
            .flatten()
    }

    /// The route the block's next topic follows: none while a flat group binding wins.
    fn active_pane_route(&self, block_id: &str, settings: &BridgeSettings) -> Option<PaneRoute> {
        if self.active_group_binding(block_id, settings).is_some() {
            return None;
        }
        self.topics.read().pane_route(block_id).cloned()
    }

    /// `mayCreateTopic` for an unbound block running an agent: never a scheduled run's (its
    /// topic is the scheduler's) or a silent one; a block bound to a flat group or routed to a
    /// group, whether or not auto-binding is on; else when the default target hosts topics.
    pub(crate) fn may_create_topic(&self, block_id: &str, cfg: &FeishuConfigDto, settings: &BridgeSettings) -> bool {
        if self.is_personal_trigger_block(block_id) { return false; }
        if let Some(rt) = self.schedules.get() {
            if rt.host.silent_run_blocks().iter().any(|b| b == block_id)
                || rt.engine.active_runs().iter().any(|r| r.pane_id.as_deref() == Some(block_id))
            {
                return false;
            }
        }
        if self.active_group_binding(block_id, settings).is_some() || self.topics.read().pane_route(block_id).is_some() {
            return true;
        }
        if !settings.auto_bind_agent_panes {
            return false;
        }
        let (_, chat_type) = default_target(cfg);
        session_layout(settings, &chat_type) == SessionLayout::Topic
    }

    /// Syncs the block's topic now, waiting for an operation on it to finish first.
    pub(crate) async fn sync_block_now(&self, block_id: &str) {
        if self.topics.read().binding(block_id).is_none() {
            return;
        }
        let Some(ctx) = self.block_context(block_id) else { return };
        let Some(_guard) = self.sync.locks.acquire(block_id, "sync_block_now", Duration::from_secs(5)).await else {
            return;
        };
        if let Err(err) = self.sync_block_locked(&ctx, true, false).await {
            warn!(block = %block_id, error = %err, "Feishu sync of a topic failed");
        }
        self.save_topics();
    }

    /// Asks the next pass to sync the block at once.
    pub(crate) fn request_sync(&self, block_id: &str) {
        self.sync.forced.lock().insert(block_id.to_string());
    }

    /// `syncPaneInternal`: streams one block into its topic, or opens one for it
    /// (`allow_create`). Holds the block for the pass.
    pub(crate) async fn sync_block(&self, ctx: &BlockContext, force: bool, allow_create: bool) -> Result<Option<TopicBinding>> {
        let block_id = &ctx.block.block_id;
        let Some(_guard) = self.sync.locks.try_acquire(block_id, "sync") else {
            return Ok(self.topics.read().binding(block_id).cloned());
        };
        self.sync_block_locked(ctx, force, allow_create).await
    }

    async fn sync_block_locked(&self, ctx: &BlockContext, force: bool, allow_create: bool) -> Result<Option<TopicBinding>> {
        let block_id = &ctx.block.block_id;
        if self.is_personal_trigger_block(block_id) { return Ok(None); }
        let existing = self.topics.read().binding(block_id).cloned();
        if !force && self.sync.pane(block_id).send_failure.and_then(|f| f.retry_at).is_some_and(|at| Utc::now() < at) {
            return Ok(existing);
        }
        let pass = async {
            match existing {
                Some(existing) => {
                    // Even an unchanged revision needs another pass if a forced refresh is
                    // cancelled. Only sync_bound marks a completed revision as synced.
                    if force {
                        self.sync.update_pane(block_id, |ps| ps.last_synced = None);
                    }
                    self.sync_bound(ctx, existing, force).await.map(Some)
                }
                None if allow_create => self.create_topic(ctx).await,
                None => Ok(None),
            }
        };
        bounded_sync(pass).await?
    }

    /// The lines the cards follow when the agent's record gave no turns to tell history by:
    /// the lines it gave (a reading without turns), else the ones it gave last (a record is not
    /// read once its agent has exited, and a lookup can fail once), else none, with a live
    /// interactive prompt from the screen appended. Never the screen itself: read as the
    /// conversation, it put banners, pickers and replayed history on cards. An agent the server
    /// reads no record of shows its state, and a prompt it waits on, only.
    fn record_lines(&self, ps: &mut PaneState, block: &BlockSnapshot, screen: &[String], fresh: Option<Vec<String>>) -> Vec<String> {
        let was_using = ps.last_track_a.is_some();
        let lines = match fresh.filter(|lines| !lines.is_empty() || was_using) {
            Some(lines) => {
                ps.last_track_a = Some((lines.clone(), block.foreground_group));
                lines
            }
            None => ps.last_track_a.as_ref().map(|(lines, _)| lines.clone()).unwrap_or_default(),
        };
        append_live_interactive_prompt_lines(&live_interactive_prompt_lines(screen), &lines)
    }

    fn read_track_a(&self, block: &BlockSnapshot, include_thinking: bool) -> Option<TrackAReading> {
        self.sync.track_a()?.read(block, include_thinking)
    }

    /// The conversation the block's agent runs, from evidence tied to its own processes only
    /// (`TrackASource::resumed_session_key`): what a closed tab's flat group follows.
    pub(crate) fn resumed_session_key_of(&self, block: &BlockSnapshot) -> Option<String> {
        self.sync.track_a()?.resumed_session_key(block).filter(|k| !k.is_empty())
    }

    fn mention_for(&self, preferred: Option<&str>, cfg: &FeishuConfigDto, settings: &BridgeSettings) -> Option<String> {
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        resolved_mention_open_id(preferred, true, &auth_settings(cfg, settings), bot.as_deref())
    }

    /// `pendingTurnCompletionMentionOpenID`: whom the finished turn's card @mentions, once the
    /// turn really ran and is no longer working.
    fn completion_mention(binding: &TopicBinding, state: TopicActivityState) -> Option<String> {
        let target = card20::sanitized_mention_open_id(binding.pending_completion_notify_open_id.as_deref())?;
        if matches!(state, TopicActivityState::Working | TopicActivityState::Exited) || binding.root_message_id.is_empty() {
            return None;
        }
        (binding.has_observed_turn_working_or_output == Some(true)
            || matches!(state, TopicActivityState::Done | TopicActivityState::Blocked | TopicActivityState::Error))
        .then_some(target)
    }

    /// `consumeTurnCompletionMentionTracking`.
    fn consume_completion(binding: &mut TopicBinding) {
        binding.pending_completion_notify_open_id = None;
        binding.pending_completion_is_local_turn = None;
        binding.pending_turn_started_at = None;
        binding.has_observed_turn_working_or_output = None;
    }

    fn turn_elapsed(binding: &TopicBinding, ps: &PaneState, completed: bool, now: DateTime<Utc>) -> Option<f64> {
        if !completed {
            return None;
        }
        if let Some(started) = binding.pending_turn_started_at.or(binding.pending_turn_sent_at) {
            let delta = seconds_since(now, started).max(0.0);
            if delta >= 0.1 {
                return Some(delta);
            }
        }
        ps.last_completed_turn_elapsed
    }

    /// `resolveCardFooter`: usage, reply timing and the extension command's segments under a
    /// turn's last card.
    #[allow(clippy::too_many_arguments)]
    fn card_footer(
        &self,
        ctx: &BlockContext,
        binding: &TopicBinding,
        ps: &PaneState,
        cfg: &FeishuConfigDto,
        settings: &BridgeSettings,
        is_final: bool,
        completed: bool,
        elapsed: Option<f64>,
        now: DateTime<Utc>,
    ) -> Option<String> {
        if !is_final {
            return None;
        }
        let merged = self.usage_with_statusline(ctx, binding, ps, now);
        let usage = merged.as_ref();
        let effective_elapsed = if completed { elapsed.or(usage.and_then(|u| u.turn_duration_seconds)) } else { None };
        let config = FooterExtensionConfig::new(&settings.card_footer_extension_command, settings.card_footer_extension_refresh_seconds as i64);
        let segments = match config.as_ref() {
            Some(config) => {
                let session_key = binding.agent_session_key.clone().or(ps.active_session_key.clone()).unwrap_or_default();
                let footer_ctx = FooterContext {
                    app_id: cfg.app_id.trim().to_string(),
                    agent_name: ctx.agent_name(),
                    workspace_name: ctx.session_label.clone(),
                    working_directory: ctx.block.cwd.clone(),
                    session_id: session_key.split_once(':').map(|(_, id)| id.to_string()).unwrap_or(session_key),
                    model: usage.and_then(|u| u.model.as_deref()).map(compact_model_name).unwrap_or_default(),
                    context_percent: usage.and_then(UsageSnapshot::context_percent),
                    elapsed_seconds: effective_elapsed,
                };
                let forced = Arc::clone(&self.sync.forced);
                let block_id = ctx.block.block_id.clone();
                self.sync.footer_cache.cached_segments(
                    Some(config),
                    &footer_ctx,
                    Some(Box::new(move || {
                        forced.lock().insert(block_id);
                    })),
                )
            }
            None => Vec::new(),
        };
        build_footer(usage, effective_elapsed, completed, &segments, now)
    }

    /// `sendSessionCard`: into the root's thread, or for a flat root a new message in its chat.
    async fn send_session_card(&self, binding: &TopicBinding, card: &Value) -> Result<String> {
        let cfg = self.get_config();
        let root = binding.root_message_id.clone();
        if binding.layout_for_root(&root) != SessionLayout::Flat {
            return self.send_card_showing_images(&cfg, &binding.block_id, CardTarget::Thread { root: &root }, card).await;
        }
        let (receive_id, receive_type) = match binding.chat_id_for_root(&root) {
            Some(chat) => (chat.to_string(), "chat_id"),
            None => {
                let owner = cfg.owner_open_id.trim().to_string();
                if owner.is_empty() {
                    return Err(anyhow!("the flat topic has no chat"));
                }
                (owner, "open_id")
            }
        };
        self.send_card_showing_images(&cfg, &binding.block_id, CardTarget::Chat { receive_id: &receive_id, receive_type }, card).await
    }

    /// `sendSessionCardWithRetry`: three attempts.
    pub(crate) async fn send_session_card_with_retry(&self, binding: &TopicBinding, card: &Value) -> Option<String> {
        let mut last = None;
        for delay in self.sync.timing().send_retry_delays {
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            match self.send_session_card(binding, card).await {
                Ok(id) => return Some(id),
                Err(err) => last = Some(err),
            }
        }
        if let Some(err) = last {
            warn!(error = %err, "sending a session card failed after retries");
        }
        None
    }

    /// `repostFinishedTurnCard`: with the setting on, a finished turn's card goes out again as a
    /// new message (Feishu alerts for new messages, not for updates) and the old one is recalled.
    async fn repost_finished_turn_card(&self, old_card_id: &str, binding: &TopicBinding, card: &Value, settings: &BridgeSettings) -> Option<String> {
        if !settings.repost_finished_turn_cards || old_card_id.is_empty() || binding.is_known_root_message_id(old_card_id) {
            return None;
        }
        let new_id = self.send_session_card_with_retry(binding, card).await?;
        self.sync.images.forget_card(old_card_id);
        if self.messenger().delete_message(&self.get_config(), old_card_id).await.is_err() {
            warn!("could not recall the card of a finished turn after sending it again");
        }
        Some(new_id)
    }

    /// `noteCardSendFailure`.
    fn note_send_failure(ps: &mut PaneState, buffer: &mut TerminalStreamBuffer, err: &anyhow::Error, card_id: Option<&str>, now: DateTime<Utc>) {
        let mut failure = ps.send_failure.clone().unwrap_or_default();
        if failure.card_id.as_deref() != card_id {
            failure.card_id = card_id.map(str::to_string);
            failure.rejections = 0;
        }
        failure.attempts += 1;
        if card_id.is_some() && is_rejection(err) {
            failure.rejections += 1;
        }
        if let Some(card) = card_id {
            if failure.rejections >= MAX_CARD_PATCH_REJECTIONS {
                buffer.abandon_card(card);
                ps.send_failure = None;
                warn!(card, "gave up on a card after rejected updates; its output continues on a new card");
                return;
            }
        }
        failure.retry_at = Some(after(now, send_retry_delay(failure.attempts)));
        ps.send_failure = Some(failure);
    }

    fn min_patch_elapsed(ps: &PaneState, timing: &SyncTiming, now: DateTime<Utc>) -> bool {
        ps.last_patch_time.is_none_or(|t| seconds_since(now, t) >= timing.min_patch_interval)
    }

    // MARK: - Root cards

    async fn root_card(&self, binding: &TopicBinding, root: &str, state: TopicActivityState) -> Value {
        let cfg = self.get_config();
        let mut input = TopicRootCardInput {
            agent_name: binding.agent_name.clone(),
            tab_title: binding.tab_title.clone(),
            workspace_name: binding.workspace_name.clone(),
            display_path: binding.display_path.clone(),
            activity_state: card_state(state),
            block_id: binding.block_id.clone(),
            layout: card_layout(binding.layout_for_root(root)),
            custom_title: binding.custom_topic_title.clone(),
            ..Default::default()
        };
        let chat_type = binding.chat_type_for_root(root).unwrap_or("p2p").to_string();
        let chat_id = binding.chat_id_for_root(root).map(str::to_string);
        self.fill_root_card_options(&mut input, &cfg, &chat_type, chat_id.as_deref());
        card20::build_topic_root_card_object(&input)
    }

    /// `patchAllTopicRootCards`: every root of the topic shows `state`.
    pub(crate) async fn patch_all_topic_root_cards(&self, binding: &TopicBinding, state: TopicActivityState) {
        let cfg = self.get_config();
        for root in binding.all_root_message_ids() {
            if root == binding.streaming_message_id && state != TopicActivityState::Exited {
                continue;
            }
            let card = self.root_card(binding, &root, state).await;
            if let Err(err) = self.messenger().patch_card(&cfg, &root, &card).await {
                warn!(root, error = %err, "failed to patch a topic root card");
            }
        }
    }

    // MARK: - Sync of a bound block

    async fn sync_bound(&self, ctx: &BlockContext, mut existing: TopicBinding, force: bool) -> Result<TopicBinding> {
        let block = &ctx.block;
        let block_id = block.block_id.clone();
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        let timing = self.sync.timing();
        let display = display_options_for(&cfg, block);
        let now = Utc::now();
        let mut ps = self.sync.pane(&block_id);
        ps.resync_at = None;
        // While the agent waits on a question with an Ask card, that card is the one that calls
        // for the user: the turn's own completion (its @mention, its repost) waits for the answer.
        let has_active_ask = self.has_active_ask(&block_id);
        let agent_name = ctx.agent_name();
        let tab_title = ctx.tab_title();
        let workspace_name = ctx.session_label.clone();
        let display_path = ctx.display_path();
        let allow_inbound = settings.allow_inbound_control;
        let osc_state = turn_state(block);
        let agent_turn = own_turn(block);
        let revision = ctx.revision();

        let Some(capture) = self.capture(&block_id) else { return Ok(existing) };
        let track_a = self.read_track_a(block, display.show_thinking_process);
        if let Some(reading) = track_a.as_ref() {
            ps.take_usage(reading);
        }
        let probed_session_key = track_a.as_ref().and_then(|r| r.session_key.clone());
        if !display.recordless && !self.restore_stream(&mut ps, &existing, track_a.as_ref(), display.show_thinking_process, now) {
            if ps.restoring.is_some_and(|(since, _)| seconds_since(now, since) < timing.restore_grace) {
                // Its cards stay as they are; the next pass looks again.
                self.sync.put_pane(&block_id, ps);
                return Ok(existing);
            }
            if ps.buffer.is_none() {
                ps.buffer = Some(self.stream_without_record(&ps, &existing));
            }
        }
        let had_feed = ps.transcript.is_some();
        // The feed is of a conversation the agent had not written: nothing of it is on a card.
        let had_unwritten_feed = ps.transcript.as_ref().is_some_and(|f| f.session_key.is_none() && f.unwritten);
        // A record found only after the topic was made (the agent was still starting) belongs
        // to that topic as long as it shows nothing but its first card: its turns are as new as
        // a new topic's.
        let fresh_topic = !had_feed
            && ps.revived_at.is_none()
            && ps.buffer.as_ref().is_none_or(|b| b.sealed_card_ids.is_empty() && b.segment_card_ids.len() <= 1);
        let transcript = track_a.as_ref().and_then(|r| {
            transcript_stream_lines(
                &mut ps,
                r,
                &capture.screen_clean_lines,
                osc_state == TopicActivityState::Working,
                fresh_topic,
                display.show_thinking_process,
                block.foreground_group,
            )
        });
        let clean_lines = match transcript {
            Some((lines, fixed_now)) => {
                if fixed_now {
                    if let Some(buffer) = ps.buffer.as_mut() {
                        // The record was found after the topic's first card was made (it
                        // waited for a conversation not written yet): that card follows the
                        // record now. A conversation switched to (`/resume`, `/clear`), or
                        // cards already sealed, start fresh cards.
                        if (!had_feed || had_unwritten_feed) && buffer.sealed_card_ids.is_empty() && buffer.segment_card_ids.len() <= 1 {
                            buffer.transition_initial_unsealed_card_to_track_a();
                        } else {
                            buffer.rebaseline_to_current_history(&[]);
                        }
                    }
                }
                lines
            }
            None => self.record_lines(&mut ps, block, &capture.screen_clean_lines, track_a.as_ref().map(|r| r.lines.clone())),
        };

        let mut changed = false;
        if existing.has_observed_foreground_agent != Some(true) && block_runs_agent(block) {
            existing.has_observed_foreground_agent = Some(true);
            changed = true;
        }
        if let Some((own, command)) = self.agent_setup(block) {
            changed |= (existing.agent_own_setup, &existing.agent_command_id) != (Some(own), &command);
            (existing.agent_own_setup, existing.agent_command_id) = (Some(own), command);
        }
        if osc_state == TopicActivityState::Working {
            ps.observed_working = true;
        }
        let question = live_question(block, &capture.viewport);
        let intrinsic = osc_state;
        // A prompt from Feishu, and the agent still says that the turn before it is over. (Without
        // `over_at_prompt`, after a restart, only one that left work running is told from the
        // prompt's own.)
        let not_taken = intrinsic == TopicActivityState::Done && ps.over_at_prompt.map_or(left_running(block), |turn| turn == agent_turn);
        let mut effective = if question.is_some() {
            TopicActivityState::Blocked
        } else if (intrinsic == TopicActivityState::Idle || not_taken)
            && existing.pending_turn_sent_at.is_some_and(|at| seconds_since(now, at) < timing.pending_turn_bridge_window)
        {
            TopicActivityState::Working
        } else {
            intrinsic
        };

        if let Some(key) = &probed_session_key {
            ps.active_session_key = Some(key.clone());
            if existing.agent_session_key.as_ref() != Some(key) {
                existing.agent_session_key = Some(key.clone());
                changed = true;
            }
        }

        let mut buffer = match ps.buffer.take() {
            Some(b) => b,
            None => {
                let mut restored = TerminalStreamBuffer::new();
                let initial = (existing.streaming_message_id != existing.root_message_id && !existing.streaming_message_id.is_empty())
                    .then(|| existing.streaming_message_id.clone());
                restored.initialize_on_bind(&clean_lines, initial.as_deref(), false);
                restored
            }
        };
        // The record says which turns are new, so nothing here waits for a screen to settle
        // after a resume, or holds output back in case the screen replays its history.
        let working_now = osc_state == TopicActivityState::Working;
        let finished = ps.finished_card.take().filter(|(card, _)| buffer.segment_card_ids.last() == Some(card));
        // It works on something new, or waits for the user in it.
        let works_again = finished
            .as_ref()
            .is_some_and(|(_, last)| matches!(effective, TopicActivityState::Working | TopicActivityState::Blocked) || agent_turn != *last);
        // What it waits for is on no card: neither on an Ask card nor in new text.
        let asks = effective == TopicActivityState::Blocked && !has_active_ask;
        let before = works_again.then(|| buffer.all_lines());
        let mut raw_delta = buffer.ingest(&clean_lines);

        let mut delta = strip_leading_shell_launch_echo(&raw_delta, existing.turn_launch_command.as_deref());
        let waiting_for_first_output = is_echoed_prompt_only(&delta, existing.pending_turn_prompt.as_deref());
        let mut classified = if waiting_for_first_output { Vec::new() } else { classify(&delta, display) };
        let mut segments: Vec<String> = classified.iter().map(|s| s.text().to_string()).collect();

        let mention_id = self.mention_for(existing.notify_open_id.as_deref(), &cfg, &settings);
        if existing.notify_open_id.is_none() && mention_id.is_some() {
            existing.notify_open_id = mention_id;
            changed = true;
        }

        let turn_text = segments.join("\u{1E}");
        let turn_text_changed = match &ps.last_observed_turn_text {
            Some(prev) => *prev != turn_text,
            None => !segments.is_empty(),
        };
        // Work without a prompt after a finished turn (Claude Code woken by a background task's
        // `<task-notification>`): the record goes on in the turn before. The finished card
        // stays, and only what is new goes into a card of its own, whose end alerts again
        // (`FeishuBridgeSyncEngine`'s autonomous post-completion continuation). The end of the
        // finished turn itself, written late, still goes into its card.
        let prompted = classified.iter().skip(buffer.segment_card_ids.len()).any(|s| s.starts_with_user_prompt());
        if let Some(before) = before.filter(|_| (turn_text_changed || asks) && !prompted && !buffer.did_replace_top_origin_without_scroll_shift()) {
            let mut next = buffer.clone();
            next.rebaseline_to_current_history(&before);
            let next_raw = next.ingest(&clean_lines);
            let next_delta = strip_leading_shell_launch_echo(&next_raw, existing.turn_launch_command.as_deref());
            let next_classified = classify(&next_delta, display);
            if !next_classified.is_empty() || asks {
                buffer = next;
                raw_delta = next_raw;
                delta = next_delta;
                classified = next_classified;
                segments = classified.iter().map(|s| s.text().to_string()).collect();
            }
        }
        // Until there is something new to show the finished card does not go back to "working".
        let kept_card = finished.clone().filter(|(card, _)| works_again && !turn_text_changed && buffer.segment_card_ids.last() == Some(card));
        ps.last_observed_turn_text = Some(segments.join("\u{1E}"));

        let mut bridge_window_expired = false;
        if !segments.is_empty() {
            if existing.pending_turn_prompt.is_some() || existing.pending_turn_sent_at.is_some() {
                existing.pending_turn_prompt = None;
                existing.pending_turn_sent_at = None;
                changed = true;
            }
        } else if existing.pending_turn_sent_at.is_some_and(|at| seconds_since(now, at) >= timing.pending_turn_bridge_window) {
            existing.pending_turn_prompt = None;
            existing.pending_turn_sent_at = None;
            bridge_window_expired = true;
            changed = true;
        } else if let Some(at) = existing.pending_turn_sent_at {
            // Look again when the window closes.
            ps.resync_at = Some(after(at, timing.pending_turn_bridge_window + 0.05));
        }

        if (turn_text_changed || intrinsic == TopicActivityState::Working)
            && existing.pending_completion_notify_open_id.is_some()
            && existing.has_observed_turn_working_or_output != Some(true)
        {
            existing.has_observed_turn_working_or_output = Some(true);
            changed = true;
        }

        let prior_pending_mention = existing.pending_completion_notify_open_id.clone();
        let prior_notify = existing.notify_open_id.clone();
        let owner = super::settings::effective_owner_open_id(&cfg);

        if !bridge_window_expired {
            let tail_card = buffer.segment_card_ids.last().cloned();
            let tail_parsed = tail_card
                .as_ref()
                .and_then(|id| buffer.last_sent_payload_by_card_id.get(id))
                .and_then(|sig| parse_segment_payload_signature(sig));
            let tail_mention = tail_parsed.as_ref().and_then(|p| p.mention_open_id.clone()).or_else(|| {
                // The finished turn's, while what comes next has no card: only output, or the agent
                // waiting for the user, starts a turn.
                let between_cards = tail_card.is_none() && ps.revived_at.is_none() && !display.recordless;
                (between_cards || tail_card.as_deref() == Some(existing.streaming_message_id.as_str()))
                    .then(|| existing.last_mention_open_id.clone())
                    .flatten()
            });
            let tail_text_empty = tail_parsed.as_ref().map(|p| trim_ws_nl(&p.terminal_text).is_empty()).unwrap_or(true);
            let creates_new_card = classified.len() > buffer.segment_card_ids.len();
            let substantive = !classified.is_empty() && !classified.iter().all(|s| s.is_startup_banner_only());
            let tail_starts_new_turn = classified.last().is_some_and(|s| s.starts_with_user_prompt());
            if existing.pending_completion_notify_open_id.is_none() && existing.pending_turn_sent_at.is_none() {
                // The turn alerted when it stopped to wait for the user, and goes on, or is over:
                // its end alerts too (`resumedAfterBlocked`). A prompt that is gone with the agent
                // idle was turned down.
                let after_wait = existing.activity_state == TopicActivityState::Blocked
                    && !has_active_ask
                    && !matches!(effective, TopicActivityState::Blocked | TopicActivityState::Idle)
                    && (substantive || (segments.is_empty() && working_now))
                    && !(creates_new_card && tail_starts_new_turn);
                let arm = (creates_new_card && substantive)
                    || after_wait
                    || (tail_mention.is_none() && substantive && (turn_text_changed || osc_state != TopicActivityState::Idle))
                    || (tail_mention.is_none() && segments.is_empty() && working_now)
                    || (tail_card.is_none() && asks);
                if arm {
                    // After a wait, whoever that told.
                    let prefer_owner = tail_starts_new_turn && (!tail_text_empty || creates_new_card) && !after_wait;
                    let preferred = if prefer_owner {
                        if owner.is_empty() { existing.notify_open_id.clone() } else { Some(owner.clone()) }
                    } else {
                        existing.notify_open_id.clone().or((!owner.is_empty()).then(|| owner.clone()))
                    };
                    if let Some(target) = self.mention_for(preferred.as_deref(), &cfg, &settings) {
                        existing.pending_completion_notify_open_id = Some(target.clone());
                        existing.pending_completion_is_local_turn = Some(true);
                        // When a turn that waited began is not known any more: its card says how
                        // long it took only if the agent's record does.
                        existing.pending_turn_started_at = (!after_wait).then_some(now);
                        existing.has_observed_turn_working_or_output = Some(true);
                        if prefer_owner {
                            existing.notify_open_id = Some(target);
                        }
                        changed = true;
                    }
                }
            } else if segments.len() > 1
                && creates_new_card
                && tail_starts_new_turn
                && existing.pending_turn_prompt.is_none()
                && existing.pending_turn_sent_at.is_none()
            {
                let candidate = if owner.is_empty() { existing.notify_open_id.clone() } else { Some(owner.clone()) };
                if let Some(target) = self.mention_for(candidate.as_deref(), &cfg, &settings) {
                    existing.pending_completion_notify_open_id = Some(target.clone());
                    existing.pending_completion_is_local_turn = Some(true);
                    existing.pending_turn_started_at = Some(now);
                    existing.has_observed_turn_working_or_output = Some(true);
                    existing.notify_open_id = Some(target);
                    changed = true;
                }
            }
        }

        if existing.pending_completion_notify_open_id.is_some() {
            let local = existing.pending_completion_is_local_turn == Some(true);
            let started = existing.pending_turn_started_at.or(existing.pending_turn_sent_at);
            // Its prompt is all there is of the turn: the agent is about to take it, and may go on
            // saying for a moment that the turn before is over.
            if local && !has_active_ask && matches!(effective, TopicActivityState::Idle | TopicActivityState::Done) && classified.last().is_some_and(|s| s.is_prompt_only()) {
                let elapsed = started.map(|s| seconds_since(now, s)).unwrap_or(f64::MAX);
                if elapsed < timing.pending_turn_bridge_window {
                    effective = TopicActivityState::Working;
                    ps.resync_at = Some(after(now, (timing.pending_turn_bridge_window - elapsed + 0.05).max(0.5)));
                } else {
                    Self::consume_completion(&mut existing);
                    changed = true;
                }
            }
            if bridge_window_expired && !has_active_ask && existing.has_observed_turn_working_or_output != Some(true) && (effective == TopicActivityState::Idle || not_taken) {
                Self::consume_completion(&mut existing);
                changed = true;
            }
        }
        if effective == TopicActivityState::Working {
            ps.last_completed_turn_elapsed = None;
        }

        let state_transition = existing.activity_state != effective;
        let root_meta_changed = existing.workspace_name != workspace_name
            || existing.tab_title != tab_title
            || existing.agent_name != agent_name
            || existing.display_path != display_path;
        if state_transition || root_meta_changed {
            let mut snapshot = existing.clone();
            snapshot.workspace_name = workspace_name.clone();
            snapshot.tab_title = tab_title.clone();
            snapshot.agent_name = agent_name.clone();
            snapshot.display_path = display_path.clone();
            snapshot.activity_state = effective;
            self.patch_all_topic_root_cards(&snapshot, effective).await;
            if self.topics.read().binding(&block_id).map(|b| b.root_message_id.clone()) != Some(existing.root_message_id.clone()) {
                ps.buffer = Some(buffer);
                self.sync.put_pane(&block_id, ps);
                return Ok(self.topics.read().binding(&block_id).cloned().unwrap_or(existing));
            }
        }

        let mut send_error: Option<anyhow::Error> = None;
        let mut did_add_card = false;
        let mut did_mutate = false;
        let mut deferred = false;
        let mut target_count = 0usize;
        let mut active_segments_len = segments.len();
        let mut unsent: Vec<ClassifiedSegment> = Vec::new();

        if segments.is_empty() {
            let completion = if has_active_ask { None } else { Self::completion_mention(&existing, effective) };
            if let Some(tail) = buffer.segment_card_ids.last().cloned() {
                if !buffer.sealed_card_ids.contains(&tail) {
                    let index = buffer.compacted_segment_count() + buffer.segment_card_ids.len();
                    let previous: Option<ParsedSegmentSignature> =
                        buffer.last_sent_payload_by_card_id.get(&tail).and_then(|s| parse_segment_payload_signature(s));
                    let existing_mention = previous.as_ref().and_then(|p| p.mention_open_id.clone()).or_else(|| {
                        (tail == existing.streaming_message_id).then(|| existing.last_mention_open_id.clone()).flatten()
                    });
                    let preserved = previous
                        .as_ref()
                        .filter(|p| !p.terminal_text.is_empty())
                        .map(|p| {
                            let lines: Vec<String> = p.terminal_text.split('\n').map(str::to_string).collect();
                            classify(&lines, display).iter().map(|s| s.text().to_string()).collect::<Vec<_>>().join("\n\n")
                        })
                        .unwrap_or_default();
                    let mention = completion.clone().or(existing_mention);
                    let completed = effective != TopicActivityState::Working;
                    let elapsed = Self::turn_elapsed(&existing, &ps, completed, now);
                    let footer = self.card_footer(ctx, &existing, &ps, &cfg, &settings, true, completed, elapsed, now);
                    let pending = if preserved.is_empty() { existing.pending_turn_prompt.clone() } else { None };
                    let seg = SegmentCard {
                        agent_name: &agent_name,
                        tab_title: &tab_title,
                        display_path: &display_path,
                        state: effective,
                        text: &preserved,
                        index,
                        sealed: false,
                        pending_prompt: pending.as_deref(),
                        block_id: &block_id,
                        allow_inbound,
                        mention: mention.as_deref(),
                        footer: footer.as_deref(),
                        question: question.as_ref(),
                    };
                    let sig = seg.signature();
                    if buffer.last_sent_payload_by_card_id.get(&tail) != Some(&sig) {
                        if completion.is_some() || force || state_transition || question.is_some() || Self::min_patch_elapsed(&ps, &timing, now) {
                            let card = seg.card(display, None);
                            let reposted = if completion.is_some() {
                                self.repost_finished_turn_card(&tail, &existing, &card, &settings).await
                            } else {
                                None
                            };
                            if reposted.is_none() {
                                if let Err(err) = self.patch_session_card(&cfg, &block_id, &tail, &card).await {
                                    Self::note_send_failure(&mut ps, &mut buffer, &err, Some(&tail), now);
                                    ps.last_synced = None;
                                    ps.buffer = Some(buffer);
                                    self.sync.put_pane(&block_id, ps);
                                    return Err(err);
                                }
                                ps.send_failure = None;
                            }
                            let sent_id = reposted.clone().unwrap_or(tail.clone());
                            if let Some(new_id) = &reposted {
                                buffer.replace_card_id(&tail, new_id);
                                existing.append_historical_card_id(new_id);
                                if existing.streaming_message_id == tail {
                                    existing.streaming_message_id = new_id.clone();
                                }
                                did_add_card = true;
                            }
                            buffer.record_sent_payload(&sig, &sent_id, false);
                            ps.last_patch_time = Some(Utc::now());
                            existing.apply_tail_state(&sig, index as i64, pending.as_deref(), mention.as_deref());
                            self.record_exit_cache(&block_id, seg.text);
                            did_mutate = true;
                            if completion.is_some() {
                                if let Some(e) = elapsed {
                                    ps.last_completed_turn_elapsed = Some(e);
                                }
                                Self::consume_completion(&mut existing);
                            }
                        } else {
                            deferred = true;
                        }
                    } else if completion.is_some() {
                        if let Some(e) = elapsed {
                            ps.last_completed_turn_elapsed = Some(e);
                        }
                        Self::consume_completion(&mut existing);
                        did_mutate = true;
                    }
                } else if completion.is_some() {
                    Self::consume_completion(&mut existing);
                    did_mutate = true;
                }
            } else if completion.is_some() && existing.streaming_message_id.is_empty() && existing.pending_turn_prompt.is_none() && !asks {
                // The agent's own message was the last of the turn (`own_message`), and told the
                // user already: no empty card follows it.
                Self::consume_completion(&mut existing);
                did_mutate = true;
            } else if !existing.root_message_id.is_empty()
                && (existing.historical_card_ids.as_ref().is_none_or(|h| h.is_empty())
                    || existing.pending_turn_prompt.is_some()
                    || completion.is_some()
                    || asks)
            {
                if force || completion.is_some() || Self::min_patch_elapsed(&ps, &timing, now) {
                    let completed = effective != TopicActivityState::Working;
                    let elapsed = Self::turn_elapsed(&existing, &ps, completed, now);
                    let footer = self.card_footer(ctx, &existing, &ps, &cfg, &settings, true, completed, elapsed, now);
                    let pending = existing.pending_turn_prompt.clone();
                    let seg = SegmentCard {
                        agent_name: &agent_name,
                        tab_title: &tab_title,
                        display_path: &display_path,
                        state: effective,
                        text: "",
                        index: 1,
                        sealed: false,
                        pending_prompt: pending.as_deref(),
                        block_id: &block_id,
                        allow_inbound,
                        mention: completion.as_deref(),
                        footer: footer.as_deref(),
                        question: question.as_ref(),
                    };
                    let sig = seg.signature();
                    let card = seg.card(display, None);
                    if let Some(reply) = self.send_session_card_with_retry(&existing, &card).await {
                        buffer.segment_card_ids.push(reply.clone());
                        buffer.record_sent_payload(&sig, &reply, false);
                        existing.append_historical_card_id(&reply);
                        existing.streaming_message_id = reply;
                        existing.apply_tail_state(&sig, 1, pending.as_deref(), completion.as_deref());
                        // Its text comes with the record.
                        shown::set_last_card(&mut ps, &mut existing, LastCard::Empty);
                        self.record_exit_cache(&block_id, "");
                        ps.last_patch_time = Some(Utc::now());
                        did_mutate = true;
                        did_add_card = true;
                        if completion.is_some() {
                            if let Some(e) = elapsed {
                                ps.last_completed_turn_elapsed = Some(e);
                            }
                            Self::consume_completion(&mut existing);
                        }
                    }
                } else {
                    deferred = true;
                }
            }
        } else {
            let mut active: Vec<ClassifiedSegment> = classified.clone();
            // Segments contracted into sealed cards: retire the stale sealed cards.
            if !active.is_empty()
                && active.len() <= buffer.segment_card_ids.len()
                && buffer.sealed_card_ids.contains(&buffer.segment_card_ids[active.len() - 1])
            {
                let leading_sealed = buffer
                    .segment_card_ids
                    .iter()
                    .position(|id| !buffer.sealed_card_ids.contains(id))
                    .unwrap_or(buffer.segment_card_ids.len());
                if leading_sealed > 0 {
                    let last = active.len() - 1;
                    let can_advance = last > 0
                        && active[last].start_line() >= active[last - 1].end_line()
                        && active[last].start_line() > 0
                        && has_balanced_code_fences(&delta, active[last].start_line());
                    let echo = raw_delta.len().saturating_sub(delta.len());
                    if can_advance {
                        buffer.retire_leading_sealed_cards(leading_sealed, Some(active[last].start_line()), echo, &delta);
                        active = vec![active[last].clone()];
                        ps.last_observed_turn_text = Some(active[0].text().to_string());
                    } else {
                        buffer.retire_leading_sealed_cards(leading_sealed, None, 0, &[]);
                    }
                }
            }
            active_segments_len = active.len();
            target_count = active.len().min(buffer.segment_card_ids.len() + timing.max_new_replies_per_pass);
            let completion = if target_count >= active.len() && !has_active_ask { Self::completion_mention(&existing, effective) } else { None };
            let mut sent_details: HashMap<String, (usize, Option<String>, String)> = HashMap::new();

            for idx in 0..target_count {
                if idx < buffer.segment_card_ids.len() && buffer.sealed_card_ids.contains(&buffer.segment_card_ids[idx]) {
                    continue;
                }
                let segment = &active[idx];
                let text = segment.text().to_string();
                let index = buffer.compacted_segment_count() + idx + 1;
                let sealed = idx < active.len() - 1;
                let is_final = !sealed;
                if is_final && kept_card.is_some() {
                    continue;
                }
                let state = if sealed { TopicActivityState::Done } else { effective };
                let previous_payload = (idx < buffer.segment_card_ids.len())
                    .then(|| buffer.last_sent_payload_by_card_id.get(&buffer.segment_card_ids[idx]).and_then(|s| parse_segment_payload_signature(s)))
                    .flatten();
                let existing_mention = (idx < buffer.segment_card_ids.len())
                    .then(|| {
                        let id = &buffer.segment_card_ids[idx];
                        previous_payload
                            .as_ref()
                            .and_then(|p| p.mention_open_id.clone())
                            .or_else(|| (*id == existing.streaming_message_id).then(|| existing.last_mention_open_id.clone()).flatten())
                    })
                    .flatten();
                let ends_turn = sealed && idx + 1 < active.len() && active[idx + 1].starts_with_user_prompt();
                let sealed_prior_turn_mention = if sealed
                    && existing_mention.is_none()
                    && idx + 1 < active.len()
                    && active[idx + 1].starts_with_user_prompt()
                    && !segment.is_startup_banner_only()
                    && !segment.is_prompt_only()
                {
                    let preferred = prior_pending_mention.clone().or(prior_notify.clone()).or(existing.notify_open_id.clone());
                    self.mention_for(preferred.as_deref(), &cfg, &settings)
                } else {
                    None
                };
                let mention = if is_final { completion.clone().or(existing_mention.clone()) } else { existing_mention.clone().or(sealed_prior_turn_mention) };
                let completed = is_final && effective != TopicActivityState::Working;
                let elapsed = Self::turn_elapsed(&existing, &ps, completed, now);
                let footer = if is_final {
                    self.card_footer(ctx, &existing, &ps, &cfg, &settings, is_final, completed, elapsed, now)
                } else if ends_turn {
                    // A turn's last card keeps the context line it showed: the usage read now is
                    // the next turn's. It used to lose it, keeping only its "Sent to".
                    previous_payload.and_then(|p| p.footer)
                } else {
                    None
                };
                let card_question = if is_final { question.as_ref() } else { None };
                let seg = SegmentCard {
                    agent_name: &agent_name,
                    tab_title: &tab_title,
                    display_path: &display_path,
                    state,
                    text: &text,
                    index,
                    sealed,
                    pending_prompt: None,
                    block_id: &block_id,
                    allow_inbound,
                    mention: mention.as_deref(),
                    footer: footer.as_deref(),
                    question: card_question,
                };
                let sig = seg.signature();
                if idx < buffer.segment_card_ids.len() {
                    let card_id = buffer.segment_card_ids[idx].clone();
                    let previous = buffer.last_sent_payload_by_card_id.get(&card_id).cloned();
                    let completion_patch = is_final && completion.is_some();
                    if previous.as_deref() != Some(sig.as_str()) {
                        let now_ok = sealed
                            || force
                            || state_transition
                            || card_question.is_some()
                            || completion_patch
                            || previous.is_none()
                            || Self::min_patch_elapsed(&ps, &timing, Utc::now());
                        if now_ok {
                            let card = seg.card(display, Some(segment));
                            let reposted = if completion_patch {
                                self.repost_finished_turn_card(&card_id, &existing, &card, &settings).await
                            } else {
                                None
                            };
                            if reposted.is_none() {
                                if let Err(err) = self.patch_session_card(&cfg, &block_id, &card_id, &card).await {
                                    Self::note_send_failure(&mut ps, &mut buffer, &err, Some(&card_id), now);
                                    send_error = Some(err);
                                    break;
                                }
                            }
                            let sent_id = reposted.clone().unwrap_or(card_id.clone());
                            if let Some(new_id) = &reposted {
                                buffer.replace_card_id(&card_id, new_id);
                                existing.append_historical_card_id(new_id);
                                if existing.streaming_message_id == card_id {
                                    existing.streaming_message_id = new_id.clone();
                                }
                                did_add_card = true;
                            }
                            buffer.record_sent_payload(&sig, &sent_id, sealed);
                            sent_details.insert(sent_id, (index, mention.clone(), text.clone()));
                            ps.last_patch_time = Some(Utc::now());
                            did_mutate = true;
                            if completion_patch {
                                if let Some(e) = elapsed {
                                    ps.last_completed_turn_elapsed = Some(e);
                                }
                                Self::consume_completion(&mut existing);
                            }
                        } else {
                            deferred = true;
                        }
                    } else if completion_patch {
                        if let Some(e) = elapsed {
                            ps.last_completed_turn_elapsed = Some(e);
                        }
                        Self::consume_completion(&mut existing);
                        did_mutate = true;
                    }
                } else {
                    let card = seg.card(display, Some(segment));
                    let new_id = match self.send_session_card(&existing, &card).await {
                        Ok(id) => id,
                        Err(err) => {
                            Self::note_send_failure(&mut ps, &mut buffer, &err, None, now);
                            send_error = Some(err);
                            break;
                        }
                    };
                    buffer.segment_card_ids.push(new_id.clone());
                    buffer.record_sent_payload(&sig, &new_id, sealed);
                    sent_details.insert(new_id.clone(), (index, mention.clone(), text.clone()));
                    existing.append_historical_card_id(&new_id);
                    existing.streaming_message_id = new_id;
                    ps.last_patch_time = Some(Utc::now());
                    did_mutate = true;
                    did_add_card = true;
                    if is_final && completion.is_some() {
                        if let Some(e) = elapsed {
                            ps.last_completed_turn_elapsed = Some(e);
                        }
                        Self::consume_completion(&mut existing);
                    }
                }
            }

            unsent.extend(active.iter().skip(buffer.segment_card_ids.len()).cloned());

            // Fold a sealed prefix of cards into history.
            let mut compacted = 0usize;
            if buffer.segment_card_ids.len() > 1 {
                let max_candidate = (buffer.segment_card_ids.len() - 1).min(active.len().saturating_sub(1));
                for candidate in (1..=max_candidate).rev() {
                    let all_sealed = buffer.segment_card_ids[..candidate].iter().all(|id| buffer.sealed_card_ids.contains(id));
                    let boundary = active[candidate].start_line() >= active[candidate - 1].end_line()
                        && active[candidate].start_line() > 0
                        && has_balanced_code_fences(&delta, active[candidate].start_line());
                    if all_sealed && boundary {
                        let echo = raw_delta.len().saturating_sub(delta.len());
                        buffer.compact_sealed_prefix(candidate, active[candidate].start_line(), echo, &delta);
                        compacted = candidate;
                        break;
                    }
                }
            }
            if compacted > 0 {
                ps.last_observed_turn_text = Some(active[compacted..].iter().map(|s| s.text().to_string()).collect::<Vec<_>>().join("\u{1E}"));
            }
            if !buffer.segment_card_ids.is_empty() {
                let adjusted = target_count.saturating_sub(compacted);
                let active_idx = adjusted.saturating_sub(1).min(buffer.segment_card_ids.len() - 1);
                let active_id = buffer.segment_card_ids[active_idx].clone();
                existing.streaming_message_id = active_id.clone();
                existing.append_historical_card_id(&active_id);
                if let Some(latest) = buffer.last_sent_payload_by_card_id.get(&active_id).cloned() {
                    if let Some((index, mention, text)) = sent_details.get(&active_id) {
                        existing.apply_tail_state(&latest, *index as i64, None, mention.as_deref());
                        self.record_exit_cache(&block_id, text);
                    } else if let Some(parsed) = parse_segment_payload_signature(&latest) {
                        existing.apply_tail_state(&latest, parsed.segment_index, parsed.pending_prompt.as_deref(), parsed.mention_open_id.as_deref());
                        self.record_exit_cache(&block_id, &parsed.terminal_text);
                    } else if latest.starts_with(SHA256_PREFIX) {
                        existing.last_signature = latest;
                        existing.last_segment_index = Some((buffer.compacted_segment_count() + active_idx + 1) as i64);
                    }
                }
            }
        }
        if send_error.is_none() && did_mutate {
            ps.send_failure = None;
        }
        let complete = !deferred && target_count >= active_segments_len && send_error.is_none();
        let tail = buffer.segment_card_ids.last().cloned();
        let was_finished = finished.as_ref().is_some_and(|(card, _)| tail.as_ref() == Some(card));
        ps.finished_card = if kept_card.is_some() {
            kept_card
        } else if complete
            && !matches!(effective, TopicActivityState::Working | TopicActivityState::Blocked)
            && existing.pending_completion_notify_open_id.is_none()
            && classified.last().is_some_and(|s| !s.is_prompt_only())
        {
            // The turn the card ended with, not a later one that has shown nothing yet.
            tail.clone().map(|card| finished.filter(|(c, _)| *c == card).unwrap_or((card, agent_turn)))
        } else {
            None
        };
        let pass = shown::Pass {
            buffer: &buffer,
            unsent: &unsent,
            complete,
            finished: ps.finished_card.is_some() || was_finished,
            no_text: segments.is_empty(),
            unanswered: waiting_for_first_output,
        };
        let shown = track_a.as_ref().and_then(|r| ShownRecord::after_pass(r, display.show_thinking_process, &pass));
        existing.shown = shown.or(existing.shown.take());

        ps.last_synced = complete.then_some(revision);
        // A turn's last words may reach the record a moment after the agent says that it is over,
        // with nothing more on the terminal: it is read once more (`postCompletionRecheck`).
        let just_finished = ps.finished_card.is_some() && !was_finished;
        if deferred || just_finished {
            ps.resync_at = Some(after(now, timing.min_patch_interval));
        }
        if ps.restoring.is_some() {
            // The record may turn up with nothing else changing.
            let again = after(now, timing.restore_grace);
            ps.resync_at = Some(ps.resync_at.map_or(again, |at| at.min(again)));
        }
        existing.workspace_name = workspace_name;
        existing.tab_title = tab_title;
        existing.agent_name = agent_name;
        existing.display_path = display_path;
        existing.activity_state = effective;
        if did_add_card || state_transition || changed || root_meta_changed {
            existing.last_updated_at = Utc::now();
        }
        ps.buffer = Some(buffer);
        self.sync.put_pane(&block_id, ps);
        {
            let mut topics = self.topics.write();
            if topics.binding(&block_id).map(|b| b.root_message_id.as_str()) == Some(existing.root_message_id.as_str()) {
                topics.set_binding(existing.clone());
                if did_add_card {
                    topics.flush();
                }
            }
        }
        match send_error {
            Some(err) => Err(err),
            None => Ok(existing),
        }
    }

    // MARK: - Opening a topic (auto-binding and resume)

    async fn create_topic(&self, ctx: &BlockContext) -> Result<Option<TopicBinding>> {
        let block = &ctx.block;
        let block_id = block.block_id.clone();
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        let display = display_options_for(&cfg, block);
        let now = Utc::now();
        let state = turn_state(block);
        let agent_name = ctx.agent_name();
        let tab_title = ctx.tab_title();
        let workspace_name = ctx.session_label.clone();
        let display_path = ctx.display_path();
        let allow_inbound = settings.allow_inbound_control;
        let Some(capture) = self.capture(&block_id) else { return Ok(None) };
        let mut ps = self.sync.pane(&block_id);
        let track_a = self.read_track_a(block, display.show_thinking_process);
        let probed_session_key = track_a.as_ref().and_then(|r| r.session_key.clone());
        // A new topic, or a revived one, fixes its history afresh.
        ps.transcript = None;
        let revivable = self.topics.read().has_resumable_binding(probed_session_key.as_deref());
        let transcript = track_a.as_ref().and_then(|r| {
            transcript_stream_lines(
                &mut ps,
                r,
                &capture.screen_clean_lines,
                state == TopicActivityState::Working,
                !revivable,
                display.show_thinking_process,
                block.foreground_group,
            )
        });
        let clean_lines = match transcript {
            Some((lines, _)) => lines,
            None => self.record_lines(&mut ps, block, &capture.screen_clean_lines, track_a.as_ref().map(|r| r.lines.clone())),
        };
        if let Some(key) = &probed_session_key {
            ps.active_session_key = Some(key.clone());
        }
        let mut group = self.active_group_binding(&block_id, &settings);
        // A closed tab's flat group waiting for this conversation binds to this block first, so
        // the revived topic below continues in the group's flat root.
        if group.is_none() && settings.group_session_layout == GroupLayout::Flat {
            if let Some(followed) = self.follow_resumed_session(block, now) {
                self.post_group_follow_notice(&followed).await;
                group = self.active_group_binding(&block_id, &settings);
            }
        }
        let restored_from = self.take_restored_from_block(&block_id);

        // Resume: the topic an earlier run of this conversation streamed into.
        let (revived, live) = {
            let live: HashSet<String> = self.all_block_contexts().into_iter().map(|c| c.block.block_id).collect();
            let mut cleared: Vec<String> = Vec::new();
            let taken = self.topics.write().take_resumable_binding(
                ResumeTarget {
                    block_id: &block_id,
                    restored_from_block_id: restored_from.as_deref(),
                    restored_agent_session_key: None,
                },
                probed_session_key.as_deref(),
                |b| live.contains(b),
                |b| cleared.push(b.to_string()),
            );
            for b in cleared {
                self.sync.forget_block(&b);
            }
            (taken, live)
        };
        if let Some(mut revived) = revived {
            if group.is_none()
                && settings.group_session_layout == GroupLayout::Flat
                && revived.block_id != block_id
                && !live.contains(&revived.block_id)
                && self.migrate_group_binding_for_revived_topic(&revived.block_id, &block_id)
            {
                group = self.active_group_binding(&block_id, &settings);
            }
            let route = if group.is_none() { self.topics.read().pane_route(&block_id).cloned() } else { None };
            if point_revived_binding(&mut revived, group.as_ref().map(|g| g.chat_id.as_str()), route.as_ref().map(|r| r.chat_id.as_str())) {
                self.topics.write().clear_exited_root_message_ids(&revived.all_root_message_ids());
                revived.block_id = block_id.clone();
                revived.session_id = block.session_id.clone();
                revived.workspace_name = workspace_name;
                revived.tab_title = tab_title;
                revived.agent_name = agent_name;
                revived.display_path = display_path;
                revived.activity_state = state;
                revived.agent_session_key = probed_session_key.clone().or(revived.agent_session_key.clone());
                (revived.agent_own_setup, revived.agent_command_id) = self.agent_setup(block).map_or((None, None), |(own, command)| (Some(own), command));
                revived.last_updated_at = now;
                revived.has_observed_foreground_agent = block_runs_agent(block).then_some(true);
                revived.pending_turn_prompt = None;
                revived.previous_turn_prompt_baseline = None;
                revived.pending_turn_sent_at = None;
                revived.pending_completion_notify_open_id = None;
                revived.pending_completion_is_local_turn = None;
                revived.pending_turn_started_at = None;
                revived.has_observed_turn_working_or_output = None;
                revived.turn_launch_command = None;
                revived.shown = track_a.as_ref().and_then(|r| ShownRecord::all_of(r, display.show_thinking_process, LastCard::Done));
                revived.active = true;
                let mut buffer = TerminalStreamBuffer::new();
                ps.revived_at = Some(now);
                // Only turns after the history just fixed stream, the one in progress included.
                buffer.initialize_on_bind(&[], None, false);
                ps.buffer = Some(buffer);
                ps.last_observed_turn_text = Some(String::new());
                ps.last_patch_time = Some(now);
                ps.last_synced = Some(ctx.revision());
                if state == TopicActivityState::Working {
                    ps.observed_working = true;
                }
                self.sync.put_pane(&block_id, ps);
                {
                    let mut topics = self.topics.write();
                    topics.set_binding(revived.clone());
                    topics.flush();
                }
                info!(block = %block_id, root = %revived.root_message_id, "resumed a Feishu topic for a resumed agent conversation");
                if let Some(chat) = revived.chat_id.as_deref().filter(|c| !c.is_empty()) {
                    self.ensure_bot_identity_loaded().await;
                    self.probe_group_scope_if_unknown(chat).await;
                }
                self.patch_all_topic_root_cards(&revived, state).await;
                return Ok(Some(revived));
            }
        }
        // A flat group binding wins; otherwise a route sends the block's topics to its group.
        let route = if group.is_none() { self.topics.read().pane_route(&block_id).cloned() } else { None };

        let mut buffer = TerminalStreamBuffer::new();
        buffer.initialize_on_bind(&clean_lines, None, false);
        let delta = buffer.ingest(&clean_lines);
        let classified = classify(&delta, display);
        let segments: Vec<String> = classified.iter().map(|s| s.text().to_string()).collect();

        // A block bound to a flat group publishes there, a routed block opens a topic in its
        // route's group (whatever the group layout setting says), any other block uses the
        // default target.
        let (target_chat, target_type) = default_target(&cfg);
        let explicit_chat = group.as_ref().map(|g| g.chat_id.clone()).or_else(|| route.as_ref().map(|r| r.chat_id.clone()));
        let chat_type = if explicit_chat.is_some() { "group".to_string() } else { target_type };
        let chat_id = explicit_chat.or(target_chat);
        let layout = if group.is_some() {
            SessionLayout::Flat
        } else if route.is_some() {
            SessionLayout::Topic
        } else {
            session_layout(&settings, &chat_type)
        };
        if chat_type != "p2p" {
            self.ensure_bot_identity_loaded().await;
            if let Some(chat) = chat_id.as_deref() {
                self.probe_group_scope_if_unknown(chat).await;
            }
        }
        let mention = self.mention_for(None, &cfg, &settings);
        let mut root_input = TopicRootCardInput {
            agent_name: agent_name.clone(),
            tab_title: tab_title.clone(),
            workspace_name: workspace_name.clone(),
            display_path: display_path.clone(),
            activity_state: card_state(state),
            block_id: block_id.clone(),
            layout: card_layout(layout),
            ..Default::default()
        };
        self.fill_root_card_options(&mut root_input, &cfg, &chat_type, chat_id.as_deref());
        let root_card = card20::build_topic_root_card_object(&root_input);
        let (receive_id, receive_type) = match chat_id.as_deref() {
            Some(chat) => (chat.to_string(), "chat_id"),
            None => {
                let target = cfg.receive_id.trim().to_string();
                let kind = if target.starts_with("ou_") || cfg.receive_id_type == "open_id" { "open_id" } else { "chat_id" };
                let target = if target.is_empty() { super::settings::effective_owner_open_id(&cfg) } else { target };
                if target.is_empty() {
                    return Ok(None);
                }
                (target, kind)
            }
        };
        let root_id = self.messenger().post_card(&cfg, &receive_id, receive_type, &root_card).await?;
        if self.topics.read().binding(&block_id).is_some() {
            return Ok(self.topics.read().binding(&block_id).cloned());
        }
        info!(block = %block_id, root = %root_id, "auto-bound an agent block to a new Feishu topic");

        let mut binding = TopicBinding::new(&block_id, &root_id, now);
        binding.binding_id = uuid::Uuid::new_v4().to_string();
        binding.session_id = block.session_id.clone();
        binding.streaming_message_id = root_id.clone();
        binding.workspace_name = workspace_name;
        binding.tab_title = tab_title.clone();
        binding.agent_name = agent_name.clone();
        binding.display_path = display_path.clone();
        binding.activity_state = state;
        binding.chat_id = chat_id.clone();
        binding.chat_type = Some(chat_type.clone());
        binding.notify_open_id = mention.clone();
        if state == TopicActivityState::Working {
            binding.pending_completion_notify_open_id = mention.clone();
            binding.pending_completion_is_local_turn = Some(true);
            binding.pending_turn_started_at = Some(now);
            binding.has_observed_turn_working_or_output = Some(true);
            ps.observed_working = true;
        }
        binding.has_observed_foreground_agent = block_runs_agent(block).then_some(true);
        binding.agent_session_key = probed_session_key;
        (binding.agent_own_setup, binding.agent_command_id) = self.agent_setup(block).map_or((None, None), |(own, command)| (Some(own), command));
        binding.record_root_thread(&root_id, chat_id.as_deref(), Some(&chat_type), layout);
        ps.last_observed_turn_text = Some(segments.join("\u{1E}"));

        let timing = self.sync.timing();
        let initial_count = if classified.is_empty() { 1 } else { classified.len().min(timing.max_new_replies_per_pass) };
        for idx in 0..initial_count {
            let segment = classified.get(idx);
            let text = segment.map(|s| s.text().to_string()).unwrap_or_default();
            let sealed = idx + 1 < segments.len();
            let seg = SegmentCard {
                agent_name: &agent_name,
                tab_title: &tab_title,
                display_path: &display_path,
                state: if sealed { TopicActivityState::Done } else { state },
                text: &text,
                index: idx + 1,
                sealed,
                pending_prompt: None,
                block_id: &block_id,
                allow_inbound,
                mention: None,
                footer: None,
                question: None,
            };
            let sig = seg.signature();
            let card = seg.card(display, segment);
            let Some(reply) = self.send_session_card_with_retry(&binding, &card).await else { break };
            buffer.segment_card_ids.push(reply.clone());
            buffer.record_sent_payload(&sig, &reply, sealed);
            binding.append_historical_card_id(&reply);
            binding.streaming_message_id = reply;
            binding.apply_tail_state(&sig, (idx + 1) as i64, None, None);
            self.record_exit_cache(&block_id, &text);
        }
        // A card Feishu refused is sent by the next pass.
        let unsent = &classified[buffer.segment_card_ids.len().min(classified.len())..];
        let complete = unsent.is_empty() && !buffer.segment_card_ids.is_empty();
        // The turn was over before it had a topic.
        let over = complete
            && !matches!(state, TopicActivityState::Working | TopicActivityState::Blocked)
            && classified.last().is_some_and(|s| !s.is_prompt_only());
        ps.finished_card = buffer.segment_card_ids.last().filter(|_| over).map(|card| (card.clone(), own_turn(block)));
        let pass = shown::Pass { buffer: &buffer, unsent, complete, finished: over, no_text: classified.is_empty(), unanswered: false };
        binding.shown = track_a.as_ref().and_then(|r| {
            ShownRecord::after_pass(r, display.show_thinking_process, &pass)
                // Not one card was taken: the turn they were for is still to be shown.
                .or_else(|| ShownRecord::all_but(1, r, display.show_thinking_process, LastCard::Done))
        });
        ps.buffer = Some(buffer);
        ps.last_patch_time = Some(Utc::now());
        ps.last_synced = complete.then(|| ctx.revision());
        self.sync.put_pane(&block_id, ps);
        {
            let mut topics = self.topics.write();
            if topics.binding(&block_id).is_some() {
                return Ok(topics.binding(&block_id).cloned());
            }
            topics.set_binding(binding.clone());
            topics.flush();
        }
        Ok(Some(binding))
    }

    // MARK: - Exit

    /// `finalizeExitedTopic`: archives the topic for a later resume and, with `patch_cards`,
    /// marks its cards exited.
    pub(crate) async fn finalize_exited_topic(&self, block_id: &str, live: Option<BlockSnapshot>, patch_cards: bool, reason: &str) -> bool {
        let Some(guard) = self.sync.locks.acquire(block_id, "finalize_exited_topic", Duration::from_secs(5)).await else {
            return false;
        };
        let binding = {
            let mut topics = self.topics.write();
            let removed = topics.remove_binding(block_id);
            topics.flush();
            removed
        };
        let Some(binding) = binding else { return true };
        info!(block = %block_id, reason, "ending a Feishu topic");
        let live_ids: HashSet<String> = self.all_block_contexts().into_iter().map(|c| c.block.block_id).collect();
        let owned_elsewhere = !binding.root_message_id.is_empty()
            && self
                .topics
                .read()
                .bindings()
                .values()
                .any(|o| o.block_id != block_id && o.root_message_id == binding.root_message_id && live_ids.contains(&o.block_id));
        let state = self.sync.forget_block(block_id).unwrap_or_default();
        self.clear_statusline_report(block_id, true);
        self.ask_block_cleared_or_closed(block_id);
        // The exit cache's text for the last card, unless the buffer still knows it.
        let need_read = !owned_elsewhere && !state.buffer.as_ref().is_some_and(|b| !b.last_sent_payload_by_card_id.is_empty());
        let exit_text = self.exit_cache.take_and_delete(block_id, need_read);
        if !owned_elsewhere {
            let runtime = state.active_session_key.clone();
            let mut topics = self.topics.write();
            topics.archive_binding_for_resume(
                &binding,
                SessionKeySources { explicit: None, runtime: runtime.as_deref(), probe: None },
                true,
                Utc::now(),
            );
            topics.record_exited_root_message_ids(&binding.all_root_message_ids());
        }
        drop(guard);
        if !owned_elsewhere && patch_cards {
            let patch = self.patch_exited_cards(&binding, state, live.as_ref(), exit_text.as_deref());
            if let Err(err) = bounded_sync(patch).await {
                warn!(block = %block_id, error = %err, "failed to sync exited topic cards");
            }
        }
        true
    }

    /// `patchExitedCards`: the root cards and the last segment card say the agent exited.
    async fn patch_exited_cards(&self, binding: &TopicBinding, mut state: PaneState, live: Option<&BlockSnapshot>, exit_text: Option<&str>) {
        let buffer = state.buffer.take();
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        let display = display_options(&cfg);
        self.patch_all_topic_root_cards(binding, TopicActivityState::Exited).await;
        let patch = |card_id: String, text: String, index: usize, (mention, footer): (Option<String>, Option<String>), pending: Option<String>, visible: Option<ClassifiedSegment>| {
            let seg = SegmentCard {
                agent_name: &binding.agent_name,
                tab_title: &binding.tab_title,
                display_path: &binding.display_path,
                state: TopicActivityState::Exited,
                text: &text,
                index,
                sealed: false,
                pending_prompt: pending.as_deref(),
                block_id: &binding.block_id,
                allow_inbound: settings.allow_inbound_control,
                mention: mention.as_deref(),
                footer: footer.as_deref(),
                question: None,
            };
            (card_id, seg.card(display, visible.as_ref()))
        };
        if let Some(mut buffer) = buffer.filter(|b| !b.segment_card_ids.is_empty()) {
            let pre_tail = buffer.segment_card_ids.last().cloned().unwrap_or_default();
            let pre_count = buffer.segment_card_ids.len();
            let pre_compacted = buffer.compacted_segment_count();
            let pre_sealed = buffer.sealed_card_ids.contains(&pre_tail);
            let pre_parsed = buffer.last_sent_payload_by_card_id.get(&pre_tail).and_then(|s| parse_segment_payload_signature(s));
            let final_segments = match live.and_then(|b| self.capture(&b.block_id).map(|c| (b, c))) {
                Some((block, capture)) => {
                    let track_a = self.read_track_a(block, display.show_thinking_process);
                    let lines = self.record_lines(&mut state, block, &capture.screen_clean_lines, track_a.map(|r| r.lines));
                    let delta = buffer.ingest(&lines);
                    if buffer.did_reset_on_last_ingest() || buffer.segment_card_ids.is_empty() {
                        Vec::new()
                    } else {
                        classify(&strip_leading_shell_launch_echo(&delta, binding.turn_launch_command.as_deref()), display)
                    }
                }
                None => Vec::new(),
            };
            let use_pre = buffer.did_reset_on_last_ingest() || buffer.segment_card_ids.is_empty();
            let tail = if use_pre { pre_tail.clone() } else { buffer.segment_card_ids.last().cloned().unwrap_or(pre_tail.clone()) };
            let sealed = if use_pre { pre_sealed } else { buffer.sealed_card_ids.contains(&tail) };
            if sealed {
                return;
            }
            let index = if use_pre { pre_compacted + pre_count } else { buffer.compacted_segment_count() + buffer.segment_card_ids.len() };
            let parsed = if use_pre { None } else { buffer.last_sent_payload_by_card_id.get(&tail).and_then(|s| parse_segment_payload_signature(s)) }
                .or(pre_parsed)
                .or_else(|| (tail == binding.streaming_message_id).then(|| binding.recover_persisted_tail(exit_text)).flatten());
            let (text, visible) = if final_segments.is_empty() {
                (parsed.as_ref().map(|p| p.terminal_text.clone()).unwrap_or_default(), None)
            } else {
                let active = if use_pre { pre_count } else { buffer.segment_card_ids.len() };
                let target = active.saturating_sub(1).min(final_segments.len() - 1);
                (final_segments[target].text().to_string(), Some(final_segments[target].clone()))
            };
            let pending = if text.is_empty() { binding.pending_turn_prompt.clone() } else { None };
            let (id, card) = patch(tail, text, index, parsed.map(|p| (p.mention_open_id, p.footer)).unwrap_or_default(), pending, visible);
            if let Err(err) = self.patch_session_card(&cfg, &binding.block_id, &id, &card).await {
                warn!(error = %err, "failed to patch the exited segment card");
            }
        } else if !binding.streaming_message_id.is_empty() && !binding.is_known_root_message_id(&binding.streaming_message_id) {
            let parsed = binding.recover_persisted_tail(exit_text);
            let text = parsed.as_ref().map(|p| p.terminal_text.clone()).unwrap_or_default();
            let pending = if text.is_empty() { parsed.as_ref().and_then(|p| p.pending_prompt.clone()).or(binding.pending_turn_prompt.clone()) } else { None };
            let index = parsed.as_ref().map(|p| p.segment_index.max(1) as usize).unwrap_or(1);
            let (id, card) = patch(binding.streaming_message_id.clone(), text, index, parsed.map(|p| (p.mention_open_id, p.footer)).unwrap_or_default(), pending, None);
            if let Err(err) = self.patch_session_card(&cfg, &binding.block_id, &id, &card).await {
                warn!(error = %err, "failed to patch the exited segment card");
            }
        }
    }

    // MARK: - A prompt from Feishu

    /// The stream's side of a prompt typed into a topic's block from Feishu (the app's
    /// `deliverPromptToBoundTopic`): the active segment card is sealed, a fresh card shows the
    /// pending prompt below the message, the next turn streams into it, and its end @mentions
    /// `sender_open_id` (else the topic's notify target). `/resume` and `/clear` rebaseline the
    /// stream instead. Call it right after the prompt was written into the block.
    pub async fn note_prompt_delivered_to_topic(&self, block_id: &str, prompt: &str, sender_open_id: Option<&str>) {
        let Some(ctx) = self.block_context(block_id) else { return };
        let Some(_guard) = self.sync.locks.acquire(block_id, "prompt_delivered", super::topics::locks::INBOUND_LOCK_TIMEOUT).await else {
            return;
        };
        if let Err(err) = bounded_sync(self.prompt_delivered_locked(&ctx, prompt, sender_open_id)).await {
            warn!(block = %block_id, error = %err, "failed to sync a delivered prompt");
            self.request_sync(block_id);
        }
    }

    async fn prompt_delivered_locked(&self, ctx: &BlockContext, prompt: &str, sender_open_id: Option<&str>) {
        let block_id = ctx.block.block_id.clone();
        let Some(mut binding) = self.topics.read().binding(&block_id).cloned() else { return };
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        let display = display_options_for(&cfg, &ctx.block);
        let now = Utc::now();
        let agent_name = ctx.agent_name();
        let tab_title = ctx.tab_title();
        let display_path = ctx.display_path();
        let turn_mention = self.mention_for(sender_open_id.or(binding.notify_open_id.as_deref()), &cfg, &settings);
        let clean = self.capture(&block_id).map(|c| c.screen_clean_lines).unwrap_or_default();
        let mut ps = self.sync.pane(&block_id);
        let track_a = self.read_track_a(&ctx.block, display.show_thinking_process);
        if !display.recordless {
            self.restore_stream(&mut ps, &binding, track_a.as_ref(), display.show_thinking_process, now);
        }
        let transcript = track_a.as_ref().and_then(|r| {
            transcript_stream_lines(
                &mut ps,
                r,
                &clean,
                turn_state(&ctx.block) == TopicActivityState::Working,
                false,
                display.show_thinking_process,
                ctx.block.foreground_group,
            )
        });
        let current = match transcript {
            Some((lines, _)) => lines,
            None => self.record_lines(&mut ps, &ctx.block, &clean, track_a.as_ref().map(|r| r.lines.clone())),
        };
        // All there is by now belongs above the prompt.
        let shown = track_a.as_ref().and_then(|r| ShownRecord::all_of(r, display.show_thinking_process, LastCard::Done));
        binding.shown = shown.or(binding.shown.take());
        ps.last_synced = None;
        let resume = is_slash_resume_command(prompt);
        let clear = is_slash_clear_command(prompt);

        if !resume && !clear && binding.activity_state != TopicActivityState::Working {
            let mut snapshot = binding.clone();
            snapshot.agent_name = agent_name.clone();
            snapshot.tab_title = tab_title.clone();
            snapshot.display_path = display_path.clone();
            snapshot.workspace_name = ctx.session_label.clone();
            snapshot.activity_state = TopicActivityState::Working;
            self.patch_all_topic_root_cards(&snapshot, TopicActivityState::Working).await;
        }
        self.seal_active_segment_card(&mut ps, &binding, &current, &agent_name, &tab_title, &display_path, &settings, display).await;

        if resume || clear {
            let trimmed = trim_ws_nl(prompt).to_string();
            let card = if resume {
                let text = format!(
                    "› {trimmed}\n{}",
                    crate::i18n::l("Resume command sent to terminal. Historical messages are skipped; only new messages after resuming will sync here.")
                );
                SegmentCard {
                    agent_name: &agent_name,
                    tab_title: &tab_title,
                    display_path: &display_path,
                    state: TopicActivityState::Idle,
                    text: &text,
                    index: 1,
                    sealed: true,
                    pending_prompt: None,
                    block_id: &block_id,
                    allow_inbound: settings.allow_inbound_control,
                    mention: None,
                    footer: None,
                    question: None,
                }
                .card(display, None)
            } else {
                super::cards::build_session_cleared_card_object(
                    &agent_name,
                    &tab_title,
                    &display_path,
                    &trimmed,
                    Some(binding.tab_title.as_str()).filter(|t| !t.is_empty()),
                    binding.agent_session_key.as_deref().and_then(|k| k.split_once(':').map(|(_, id)| id)),
                    None,
                )
            };
            if binding.activity_state != TopicActivityState::Idle {
                let mut snapshot = binding.clone();
                snapshot.activity_state = TopicActivityState::Idle;
                self.patch_all_topic_root_cards(&snapshot, TopicActivityState::Idle).await;
            }
            let reply = self.send_session_card_with_retry(&binding, &card).await;
            let mut buffer = ps.buffer.take().unwrap_or_default();
            buffer.rebaseline_to_current_history(&current);
            ps.buffer = Some(buffer);
            if !resume {
                ps.active_session_key = None;
                binding.agent_session_key = None;
                // The cleared session's question and status line report are not the new one's.
                self.ask_block_cleared_or_closed(&binding.block_id);
                self.clear_statusline_report(&binding.block_id, false);
            }
            ps.last_observed_turn_text = Some(String::new());
            ps.observed_working = false;
            if let Some(reply) = reply {
                binding.streaming_message_id = reply.clone();
                binding.append_historical_card_id(&reply);
            }
            binding.agent_name = agent_name;
            binding.tab_title = tab_title;
            binding.display_path = display_path;
            binding.pending_turn_prompt = None;
            binding.pending_turn_sent_at = None;
            binding.turn_launch_command = None;
            binding.notify_open_id = turn_mention;
            Self::consume_completion(&mut binding);
            binding.last_segment_index = Some(1);
            binding.last_pending_prompt = None;
            binding.last_mention_open_id = None;
            binding.activity_state = TopicActivityState::Idle;
            binding.last_updated_at = now;
        } else {
            let seg = SegmentCard {
                agent_name: &agent_name,
                tab_title: &tab_title,
                display_path: &display_path,
                state: TopicActivityState::Working,
                text: "",
                index: 1,
                sealed: false,
                pending_prompt: Some(prompt),
                block_id: &block_id,
                allow_inbound: settings.allow_inbound_control,
                mention: None,
                footer: None,
                question: None,
            };
            let sig = seg.signature();
            let reply = self.send_session_card_with_retry(&binding, &seg.card(display, None)).await;
            let mut buffer = ps.buffer.take().unwrap_or_default();
            buffer.reset_for_new_turn(&current, reply.as_deref());
            if let Some(reply) = &reply {
                buffer.record_sent_payload(&sig, reply, false);
                binding.streaming_message_id = reply.clone();
                binding.append_historical_card_id(reply);
                binding.apply_tail_state(&sig, 1, Some(prompt), None);
                self.record_exit_cache(&ctx.block.block_id, "");
            }
            ps.buffer = Some(buffer);
            ps.last_observed_turn_text = Some(String::new());
            ps.observed_working = turn_state(&ctx.block) == TopicActivityState::Working;
            ps.over_at_prompt = (!ps.observed_working).then(|| own_turn(&ctx.block));
            binding.agent_name = agent_name;
            binding.tab_title = tab_title;
            binding.display_path = display_path;
            binding.pending_turn_prompt = Some(prompt.to_string());
            binding.pending_turn_sent_at = Some(now);
            binding.turn_launch_command = None;
            binding.notify_open_id = turn_mention.clone();
            binding.pending_completion_notify_open_id = turn_mention;
            binding.pending_completion_is_local_turn = None;
            binding.pending_turn_started_at = Some(now);
            binding.has_observed_turn_working_or_output = Some(false);
            binding.activity_state = TopicActivityState::Working;
            binding.last_updated_at = now;
            ps.resync_at = Some(after(now, 1.0));
        }
        let last_card = if ps.buffer.as_ref().is_some_and(|b| !b.segment_card_ids.is_empty()) { LastCard::Empty } else { LastCard::Done };
        shown::set_last_card(&mut ps, &mut binding, last_card);
        ps.last_patch_time = Some(Utc::now());
        self.sync.put_pane(&block_id, ps);
        let mut topics = self.topics.write();
        topics.set_binding(binding);
        topics.flush();
    }

    /// `sealActiveSegmentCardIfNeeded`: the card the last turn streamed into is finished.
    #[allow(clippy::too_many_arguments)]
    async fn seal_active_segment_card(
        &self,
        ps: &mut PaneState,
        binding: &TopicBinding,
        current: &[String],
        agent_name: &str,
        tab_title: &str,
        display_path: &str,
        settings: &BridgeSettings,
        display: OutputDisplayOptions,
    ) {
        let Some(mut buffer) = ps.buffer.clone() else { return };
        let Some(previous) = buffer.segment_card_ids.last().cloned() else { return };
        if previous == binding.root_message_id || buffer.sealed_card_ids.contains(&previous) {
            return;
        }
        let pre_count = buffer.segment_card_ids.len();
        let pre_compacted = buffer.compacted_segment_count();
        let pre_parsed = buffer.last_sent_payload_by_card_id.get(&previous).and_then(|s| parse_segment_payload_signature(s));
        let delta = buffer.ingest(current);
        let use_pre = buffer.did_reset_on_last_ingest() || buffer.segment_card_ids.is_empty();
        let segments = if use_pre { Vec::new() } else { classify(&delta, display) };
        let fallback = match pre_parsed.as_ref().filter(|p| !trim_ws_nl(&p.terminal_text).is_empty()) {
            Some(p) => p.terminal_text.clone(),
            None => binding.pending_turn_prompt.as_ref().map(|p| format!("› {p}")).unwrap_or_default(),
        };
        let tail_segment = (!segments.is_empty()).then(|| {
            let active = if use_pre { pre_count } else { buffer.segment_card_ids.len() };
            segments[active.saturating_sub(1).min(segments.len() - 1)].clone()
        });
        let raw_tail = tail_segment.as_ref().map(|s| s.text().to_string()).unwrap_or_default();
        let text = if trim_ws_nl(&raw_tail).is_empty() { fallback } else { raw_tail.clone() };
        if text.is_empty() {
            return;
        }
        let index = if use_pre { pre_compacted + pre_count.max(1) } else { buffer.compacted_segment_count() + buffer.segment_card_ids.len().max(1) };
        let substantive = !trim_ws_nl(&raw_tail).is_empty() || pre_parsed.as_ref().is_some_and(|p| !trim_ws_nl(&p.terminal_text).is_empty());
        let sent = buffer.last_sent_payload_by_card_id.get(&previous).and_then(|s| parse_segment_payload_signature(s));
        let footer = sent.as_ref().and_then(|p| p.footer.clone()).or_else(|| pre_parsed.as_ref().and_then(|p| p.footer.clone()));
        let mention = sent
            .and_then(|p| p.mention_open_id)
            .or(pre_parsed.and_then(|p| p.mention_open_id))
            .or_else(|| (previous == binding.streaming_message_id).then(|| binding.last_mention_open_id.clone()).flatten())
            .or_else(|| substantive.then(|| binding.pending_completion_notify_open_id.clone()).flatten());
        let visible = if trim_ws_nl(&raw_tail).is_empty() { None } else { tail_segment };
        let card = SegmentCard {
            agent_name,
            tab_title,
            display_path,
            state: TopicActivityState::Done,
            text: &text,
            index,
            sealed: true,
            pending_prompt: None,
            block_id: &binding.block_id,
            allow_inbound: settings.allow_inbound_control,
            mention: mention.as_deref(),
            footer: footer.as_deref(),
            question: None,
        }
        .card(display, visible.as_ref());
        if let Err(err) = self.patch_session_card(&self.get_config(), &binding.block_id, &previous, &card).await {
            warn!(card = %previous, error = %err, "failed to seal the previous segment card");
        }
        buffer.seal_card(&previous);
        ps.buffer = Some(buffer);
    }

    // MARK: - Question cards

    /// A button or form of a question card the sync posted (`cursor_question_pick`,
    /// `cursor_question_submit`) for one of the server's topics: the answer is typed into the
    /// picker still on screen. `None` when the card is not one of the server's topics.
    pub(crate) async fn answer_question_card(&self, action: &crate::inbound::FeishuInboundCardAction) -> Option<Value> {
        let op = action.value.get("op").and_then(Value::as_str)?;
        if op != "cursor_question_pick" && op != "cursor_question_submit" {
            return None;
        }
        let named = action.value_map.get("block_id").map(|b| b.trim().to_string()).filter(|b| !b.is_empty());
        let block_id = {
            let topics = self.topics.read();
            match named.as_deref().filter(|b| topics.binding(b).is_some()) {
                Some(b) => b.to_string(),
                None => topics.find_binding_for_card_action(action)?.block_id.clone(),
            }
        };
        let toast = |kind: &str, text: &str| json!({ "toast": { "type": kind, "content": text } });
        if !self.is_authorized(&action.operator_open_id) {
            return Some(toast("warning", "无操作权限"));
        }
        let Some(block) = self.bridge.get_block(&block_id) else {
            return Some(toast("warning", "未找到对应的终端标签页"));
        };
        let viewport = self.bridge.capture_viewport(&block_id, false).unwrap_or_default();
        let Some(question) = live_question(&block, &viewport) else {
            return Some(toast("info", "该问题已在终端中回答或已关闭"));
        };
        let q = &question.card;
        let mut selected: Vec<usize> = Vec::new();
        let mut custom: Option<String> = None;
        let mut skip = false;
        let mut message = "已提交回答".to_string();
        if op == "cursor_question_pick" {
            let raw = action.value_map.get("option_index").map(|s| s.trim().to_string()).unwrap_or_default();
            if raw == "skip" {
                skip = true;
                message = "已跳过提问".into();
            } else if let Some(idx) = raw.parse::<usize>().ok().filter(|i| *i < q.options.len()) {
                selected.push(idx);
                message = format!("已选择：{}", truncate_label(&q.options[idx].label, 32));
            } else {
                return Some(toast("warning", "选项已变化，请按最新卡片选择"));
            }
        } else {
            for idx in 0..q.options.len() {
                let raw = action.form_value.get(&format!("opt_{idx}")).map(|s| s.trim().to_lowercase()).unwrap_or_default();
                if matches!(raw.as_str(), "true" | "1" | "yes" | "on") {
                    selected.push(idx);
                }
            }
            custom = action.form_value.get("custom_answer").map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            if selected.is_empty() && custom.is_none() {
                return Some(toast("warning", "请至少选择一个选项或输入自定义回答"));
            }
        }
        let chunks = match question.kind {
            "claude" if skip => vec![b"\x1b".to_vec()],
            "claude" => dual_track::claude_picker_key_chunks(&selected, custom.as_deref(), q.options.len(), q.allow_multiple, q.highlighted_index),
            _ => dual_track::cursor_picker_key_chunks(&selected, custom.as_deref(), q.options.len(), q.allow_multiple, q.highlighted_index, skip),
        };
        if chunks.is_empty() {
            return Some(toast("warning", "选项无效或已过期"));
        }
        if question.kind == "claude" && !skip {
            self.type_claude_answer(&block_id, chunks).await;
        } else {
            // A card callback: text of the user's own waits for the picker's field briefly.
            let timing = crate::agent_input::SubmitTiming { deadline: crate::CARD_SUBMIT_DEADLINE, ..crate::agent_input::SubmitTiming::for_text("") };
            let _ = self.type_picker_answer(&block_id, chunks, timing).await;
        }
        self.request_sync(&block_id);
        Some(toast("success", &message))
    }

    // MARK: - Hand-over from the app

    /// `feishu.topics.import`: the app's topic store, once (`TopicStore::import_app_defaults`).
    /// `params.defaults` holds the app's UserDefaults values by key (each the JSON its `Data`
    /// held, the exited roots as an array); `params.pane_blocks` maps the app's pane UUIDs to the
    /// server's blocks. Imported topics continue streaming from their last card.
    pub fn import_app_topics(&self, params: &Value) -> Result<Value> {
        let defaults = params.get("defaults").cloned().unwrap_or(Value::Null);
        let field = |key: &str| defaults.get(key).cloned().unwrap_or(Value::Null);
        let app = super::topics::AppTopicDefaults {
            topic_bindings: field("feishuBridgeTopicBindings"),
            archived_by_session_key: field("feishuBridgeArchivedTopicBindingsBySessionKey"),
            archived_by_pane_id: field("feishuBridgeArchivedTopicBindingsByPaneID"),
            exited_root_message_ids: field("feishuBridgeExitedRootMessageIDs"),
            group_bindings: field("feishuBridgeGroupBindings"),
            group_primary_bot: field("feishuBridgeGroupPrimaryBot"),
        };
        let pane_blocks: HashMap<String, String> = params
            .get("pane_blocks")
            .and_then(Value::as_object)
            .map(|m| {
                m.iter()
                    .filter_map(|(k, v)| v.as_str().map(|b| (k.trim().to_lowercase(), b.trim().to_string())))
                    .filter(|(_, b)| !b.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        let bridge = Arc::clone(&self.bridge);
        let map_pane = |pane: &str| {
            let key = pane.trim().to_lowercase();
            let key = key.strip_prefix("block:").unwrap_or(&key).to_string();
            pane_blocks.get(&key).filter(|b| bridge.get_block(b).is_some()).cloned()
        };
        let outcome = self.topics.write().import_app_defaults(&app, map_pane, Utc::now());
        if outcome.imported {
            let imported: Vec<String> = self.topics.read().bindings().keys().cloned().collect();
            for block in imported {
                self.sync.forget_block(&block);
            }
        }
        Ok(serde_json::to_value(outcome)?)
    }
}

fn truncate_label(text: &str, max: usize) -> String {
    card20::truncate_inline(text, max)
}

/// `defaultTarget`: the chat auto-bound topics go to and its kind.
fn default_target(cfg: &FeishuConfigDto) -> (Option<String>, String) {
    let target = cfg.receive_id.trim();
    let is_open_id = target.starts_with("ou_") || (!target.starts_with("oc_") && cfg.receive_id_type.trim() == "open_id");
    if is_open_id || target.is_empty() {
        (None, "p2p".into())
    } else {
        (Some(target.to_string()), "group".into())
    }
}

/// `sessionLayout(forChatType:)`: direct messages are topics; groups follow the setting.
fn session_layout(settings: &BridgeSettings, chat_type: &str) -> SessionLayout {
    if chat_type == "p2p" {
        return SessionLayout::Topic;
    }
    match settings.group_session_layout {
        GroupLayout::Topic => SessionLayout::Topic,
        GroupLayout::Flat => SessionLayout::Flat,
    }
}

/// `pointRevivedBinding`: the root a revived topic streams into: the group's flat root for a
/// block bound to a flat group, a topic in the route's group for a routed block, else one of its
/// topic roots; false when it has none (the caller then opens a new topic).
fn point_revived_binding(binding: &mut TopicBinding, group_chat: Option<&str>, routed_chat: Option<&str>) -> bool {
    let snapshot = binding.clone();
    let routed_chat = routed_chat.filter(|chat| !chat.is_empty());
    let wanted = |root: &str| match (group_chat, routed_chat) {
        (Some(chat), _) => snapshot.chat_id_for_root(root) == Some(chat) && snapshot.layout_for_root(root) == SessionLayout::Flat,
        (None, Some(chat)) => snapshot.chat_id_for_root(root) == Some(chat) && snapshot.layout_for_root(root) == SessionLayout::Topic,
        (None, None) => snapshot.layout_for_root(root) == SessionLayout::Topic,
    };
    if wanted(&binding.root_message_id) {
        return true;
    }
    let Some(root) = binding.all_root_message_ids().into_iter().find(|r| wanted(r)) else { return false };
    binding.chat_id = snapshot.chat_id_for_root(&root).map(str::to_string);
    binding.chat_type = snapshot.chat_type_for_root(&root).map(str::to_string);
    binding.root_message_id = root;
    true
}
