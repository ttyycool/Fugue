//! Signals the machine takes besides the native records, the process and the hints. Screen facts
//! and Cursor observations come from `screen` (rollout steps 3 and 4), Claude log facts from
//! `logs` (step 5), app-server reports from clients (step 6). The rules that act on them are in
//! `machine.rs` and its `screen_rules`, `cursor_rules` and `machine_hints`.
//!
//! - Screen facts (S): step 3 (Claude session dialogs, interstitials, approval prompts, waiting
//!   for background agents, compacting, API retry, agy prompt error, generic busy words).
//! - Cursor observation: step 4 (probe + state machine ported from `CursorActivityMonitor`).
//! - Claude log facts (L): step 5 (turn open/closed, pending AskUserQuestion, system error, last
//!   prompt answered).
//! - App-server reports (A) and the Stop agent hook: step 6 / step 4.

use fugue_protocol::{ApiRetry, BlockedKind, Phase};
use serde::{Deserialize, Serialize};

/// What the block's own screen (bottom ≤44 rows) shows. Every field is optional: a detector that
/// found nothing leaves it unset.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenFacts {
    /// A Claude session dialog (`session_paused`, `choice`): blocked even while native says working.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_dialog: Option<String>,
    /// The session dialog's own heading ("Session paused").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_dialog_heading: Option<String>,
    /// A folder-trust / hooks-review / update interstitial.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interstitial: Option<String>,
    /// The interstitial's own question ("Do you trust the contents of this directory? …").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interstitial_message: Option<String>,
    /// An approval prompt ("Do you want …?", numbered choices).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval_prompt: Option<String>,
    /// "✻ Waiting for N background agents".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting_for_background_agents: Option<u32>,
    #[serde(default)]
    pub compacting: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_retry: Option<ApiRetry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agy_prompt_error: Option<String>,
    /// "esc to interrupt" / "thinking" / "working" in the last lines (heuristic, no-native agents).
    #[serde(default)]
    pub generic_busy: bool,
    /// The detectors that found something in this reading (`screen::DETECTORS` names), for
    /// `block.activity {debug}`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub fired: Vec<String>,
}

/// What the Claude Code log says (incremental tail of the registered session log, `logs::claude`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LogFacts {
    /// Some(true): the conversation's last record opens or continues a turn (a prompt, a tool
    /// call or its result); Some(false): an assistant `end_turn`/`stop_sequence`, a
    /// `system/turn_duration` or the user's interrupt closed it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_open: Option<bool>,
    /// The last turn opened while the server read the log (not in the backlog read on attach):
    /// only such a turn may make a block working or done when the agent reports nothing itself.
    #[serde(default)]
    pub live_turn: bool,
    /// The last turn ended with the user's interrupt (`[Request interrupted by user]`).
    #[serde(default)]
    pub interrupted: bool,
    /// A pending AskUserQuestion `tool_use_id`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_question: Option<String>,
    /// The pending question's text (its first question), for `blocked.message`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub question: Option<String>,
    /// The last turn ended on a failed request (usage limit, overload, network), logged while
    /// the server read the log. One line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_turn_system_error: Option<String>,
    /// Whether the agent logged anything after the last prompt (it took it).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_prompt_answered: Option<bool>,
    /// Prompts read from the log since the tail started (monotonic across `/clear` and
    /// `/resume`): a prompt hold ends when this grows and the prompt was answered.
    #[serde(default)]
    pub prompts: u64,
    /// SHA-256 (hex) of the last prompt's text, trimmed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_prompt_sha256: Option<String>,
}

/// One reading of Cursor's screen probe.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum CursorObservation {
    Working,
    Idle { cancelled: bool },
    Blocked { kind: BlockedKind, message: String },
    Unknown,
}

/// A Codex/TRAE app-server thread's state, reported by the client linked to the block.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppServerReport {
    pub provider: String,
    pub thread_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub phase: Phase,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub blocked_kind: Option<BlockedKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub lease_ms: i64,
    /// What waits (the command to approve, the question) or what runs, in a line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}
