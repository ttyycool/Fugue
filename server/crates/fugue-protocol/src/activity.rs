//! Server-owned agent activity: one state per terminal (block) and one per window (tab), computed
//! once by fugue-server (`fugue-agents`) and pushed to every client, so the Fugue app, Fugue Agents,
//! the mobile page and Feishu cards cannot disagree.
//!
//! Additive to protocol 1: servers that predate it send no `activity`, and clients that predate it
//! ignore the field and keep reading the raw `statuses`. A server that sends it lists
//! [`ACTIVITY_FEATURE`] in `server.version`/`server.info` `features`.
//!
//! Forward compatibility for clients: an unknown `phase` reads as idle, an unknown `blocked.kind`
//! as a generic wait, an unknown `working.sub` as `turn`. [`BlockActivity::v`] changes only when a
//! field changes meaning incompatibly.

use crate::todos::{TodoCounts, TodoList};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// [`BlockActivity::v`] of this build.
pub const ACTIVITY_VERSION: u32 = 1;

/// The `features` entry of a server that publishes [`BlockActivity`].
pub const ACTIVITY_FEATURE: &str = "activity.v1";

/// The coding agent a terminal runs. Serialised as its id (`"claude"`, `"codex"`, …); any other
/// program that reports status is serialised as the `app` it reports (`Other`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AgentId {
    Claude,
    Codex,
    Traex,
    Cursor,
    Agy,
    Grok,
    Other(String),
}

impl AgentId {
    pub fn as_str(&self) -> &str {
        match self {
            AgentId::Claude => "claude",
            AgentId::Codex => "codex",
            AgentId::Traex => "traex",
            AgentId::Cursor => "cursor",
            AgentId::Agy => "agy",
            AgentId::Grok => "grok",
            AgentId::Other(app) => app,
        }
    }

    pub fn from_id(id: &str) -> Self {
        match id {
            "claude" => AgentId::Claude,
            "codex" => AgentId::Codex,
            "traex" => AgentId::Traex,
            "cursor" => AgentId::Cursor,
            "agy" => AgentId::Agy,
            "grok" => AgentId::Grok,
            other => AgentId::Other(other.to_string()),
        }
    }
}

impl Serialize for AgentId {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for AgentId {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Ok(AgentId::from_id(&raw))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Idle,
    Working,
    Blocked,
    Done,
    Error,
}

impl Phase {
    /// Done, blocked and error ask for the user's attention: unseen, they carry the unseen dot.
    pub fn is_attention(self) -> bool {
        matches!(self, Phase::Blocked | Phase::Done | Phase::Error)
    }

    /// The Activity group of a phase (idle is in none).
    pub fn group(self) -> Option<Group> {
        match self {
            Phase::Blocked => Some(Group::Blocked),
            Phase::Error => Some(Group::Failed),
            Phase::Working => Some(Group::Working),
            Phase::Done => Some(Group::Done),
            Phase::Idle => None,
        }
    }
}

/// The canonical Activity group. Declaration order is the one order every client groups and
/// sorts by: blocked, failed, working, done.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Group {
    Blocked,
    Failed,
    Working,
    Done,
}

/// What the working phase stands for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkingSub {
    /// The agent works on its own turn.
    Turn,
    /// The agent's own turn is over or on hold; work it started (subagents, shells) still runs.
    BackgroundOnly,
    /// A client sent a prompt the agent has not reported taking yet (held for up to 10 s).
    PendingPrompt,
    Compacting,
    ApiRetry,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApiRetry {
    pub seconds: u32,
    pub attempt: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkingDetail {
    pub sub: WorkingSub,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry: Option<ApiRetry>,
    #[serde(default)]
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BlockedKind {
    Permission,
    Question,
    Auth,
    Approval,
    Interstitial,
    SessionDialog,
    /// Blocked with no kind given (a status report with `kind` unset).
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockedDetail {
    pub kind: BlockedKind,
    /// A finer name of what waits (`folder_trust`, `session_paused`, `ask_user_question`, …).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(default)]
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BgPhase {
    /// The agent works and work it started runs beside it.
    Alongside,
    /// Its own reply is done and it waits for background subagents to finish.
    WaitingForAgents,
    /// The turn is over and work it started goes on ("1 shell still running", or it says done).
    TurnEnded,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BgTaskKind {
    Agent,
    Shell,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BgTask {
    /// The agent's task id; empty when only a count is known ("2 shells still running").
    pub id: String,
    pub kind: BgTaskKind,
    pub title: String,
    pub since_ms: i64,
}

/// Work the agent started that accompanies or outlives its own turn. Rows show the working dots
/// for it; `phase` only says what they stand for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Background {
    pub phase: BgPhase,
    pub own_turn_over: bool,
    pub agents: u32,
    pub shells: u32,
    pub other: u32,
    /// Subagents first, then shells, then the rest; oldest first within each. At most 16.
    #[serde(default)]
    pub tasks: Vec<BgTask>,
}

/// A prompt a client said it sent that the agent has not been seen taking yet.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingPrompt {
    pub prompt_id: String,
    pub sent_at_ms: i64,
    pub client: String,
}

/// Which signal decided `phase`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Source {
    /// The program's own status reports (OSC 7501).
    Native,
    /// A Codex/TRAE app-server thread a client reports for the tab it is linked to.
    AppServer,
    /// The agent's own log.
    Log,
    /// The terminal's screen.
    Screen,
    /// A client hint (a sent prompt, an interrupt, an acknowledge).
    Hint,
    /// The process itself: nothing reported, or how it exited.
    Process,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Confidence {
    /// The agent said so.
    Native,
    /// Read from a structured source (a log, a structured screen, the process).
    Derived,
    /// Guessed from loose screen text.
    Heuristic,
}

/// The activity of one terminal, as fugue-server resolves it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockActivity {
    /// [`ACTIVITY_VERSION`]; changes only for an incompatible change of meaning.
    pub v: u32,
    /// +1 on every change of this block's activity; a client drops one older than what it has.
    pub rev: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<AgentId>,
    pub phase: Phase,
    /// When `phase` began; kept while the phase stays, whatever else changes.
    pub since_ms: i64,
    /// When the answer the agent works on began: at its prompt, or when it went to work again
    /// after the answer before. Kept until that answer is over, through questions, approvals and
    /// everything it puts out (`since_ms` starts again at each of them that changes the phase).
    /// None while the agent answers nothing: idle, done, failed, or only background work runs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answering_since_ms: Option<i64>,
    /// +1 each time a new turn starts (the block goes to work, or asks, from idle, done or error).
    pub turn: u64,
    /// +1 each time the agent goes to work. Not as `turn`: also when it goes on after a turn it had
    /// ended with work of its own still running ([`left_running`](Self::left_running)), and not
    /// when it only asks something (whether it may work in this folder). 0: it has not worked yet.
    #[serde(default)]
    pub own_turn: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub working: Option<WorkingDetail>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub blocked: Option<BlockedDetail>,
    /// One line about the error, when known (phase error only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub background: Option<Background>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_pending: Option<PendingPrompt>,
    /// False only while an attention phase (done, blocked, error) has not been shown on any
    /// client: that is the unseen dot. A new attention (a new turn's done, the next question) is
    /// unseen again.
    pub seen: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<Group>,
    pub source: Source,
    pub confidence: Confidence,
    /// The agent's to-do list (its plan), when it keeps one (`activity.todos`). A change of the
    /// list alone is a change of the activity (`rev` +1, `block.activity_changed` with
    /// `todos_changed`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub todos: Option<TodoList>,
}

impl BlockActivity {
    /// An idle block nothing has reported on.
    pub fn idle(now_ms: i64) -> Self {
        Self {
            v: ACTIVITY_VERSION,
            rev: 0,
            agent: None,
            phase: Phase::Idle,
            since_ms: now_ms,
            answering_since_ms: None,
            turn: 0,
            own_turn: 0,
            working: None,
            blocked: None,
            error: None,
            background: None,
            prompt_pending: None,
            seen: true,
            group: None,
            source: Source::Process,
            confidence: Confidence::Derived,
            todos: None,
        }
    }

    /// The agent has ended its turn, and only what it started runs on ("1 shell still running");
    /// the block counts as working. The agent's own words begin with the number: a tool it runs
    /// may have "still running" in its description, too.
    pub fn left_running(&self) -> bool {
        let says_so = |message: &str| {
            let message = message.trim();
            message.split(' ').next().is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())) && message.ends_with("still running")
        };
        self.phase == Phase::Working
            && self.background.as_ref().is_some_and(|b| b.phase == BgPhase::TurnEnded)
            && self.working.as_ref().is_some_and(|w| w.sub == WorkingSub::BackgroundOnly && says_so(&w.message))
    }

    /// Unread: an attention phase no client has shown yet.
    pub fn is_unread(&self) -> bool {
        self.phase.is_attention() && !self.seen
    }

    pub fn prev(&self) -> PrevActivity {
        PrevActivity {
            phase: self.phase,
            since_ms: self.since_ms,
            turn: self.turn,
            todos: self.todos.as_ref().map(TodoList::counts),
        }
    }
}

/// A window's (tab's) activity: the rollup over its blocks.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowActivity {
    pub phase: Phase,
    pub since_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<Group>,
    /// False when some block of the window is unread.
    pub seen: bool,
    /// The block the rollup took its phase from; none for an empty window.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub block_id_of_best: Option<String>,
}

/// What a block's activity was before a change, so a client can alert on a transition without
/// keeping state of its own.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrevActivity {
    pub phase: Phase,
    pub since_ms: i64,
    pub turn: u64,
    /// The to-do list's progress before the change (none: there was no list).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub todos: Option<TodoCounts>,
}

/// Payload of the `block.activity_changed` server event.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActivityChangedPayload {
    pub block_id: String,
    pub session_id: String,
    pub window_id: String,
    pub activity: BlockActivity,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_activity: Option<WindowActivity>,
    pub prev: PrevActivity,
    /// The to-do list changed (items, statuses or text), not only the phase.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub todos_changed: bool,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn agent_ids_serialise_as_strings_and_unknown_apps_round_trip() {
        assert_eq!(
            serde_json::to_value(AgentId::Claude).unwrap(),
            json!("claude")
        );
        assert_eq!(
            serde_json::to_value(AgentId::Other("build".into())).unwrap(),
            json!("build")
        );
        let back: AgentId = serde_json::from_value(json!("cursor")).unwrap();
        assert_eq!(back, AgentId::Cursor);
        let other: AgentId = serde_json::from_value(json!("my-tool")).unwrap();
        assert_eq!(other, AgentId::Other("my-tool".into()));
    }

    #[test]
    fn block_activity_json_shape() {
        let mut a = BlockActivity::idle(1_000);
        a.agent = Some(AgentId::Claude);
        a.phase = Phase::Working;
        a.group = Phase::Working.group();
        a.working = Some(WorkingDetail {
            sub: WorkingSub::BackgroundOnly,
            retry: None,
            message: String::new(),
        });
        a.background = Some(Background {
            phase: BgPhase::WaitingForAgents,
            own_turn_over: true,
            agents: 1,
            shells: 0,
            other: 0,
            tasks: vec![BgTask {
                id: "a1".into(),
                kind: BgTaskKind::Agent,
                title: "Explore".into(),
                since_ms: 900,
            }],
        });
        a.source = Source::Native;
        a.confidence = Confidence::Native;
        let v = serde_json::to_value(&a).unwrap();
        assert_eq!(v["v"], json!(1));
        assert_eq!(v["phase"], json!("working"));
        assert_eq!(v["working"]["sub"], json!("background_only"));
        assert_eq!(v["background"]["phase"], json!("waiting_for_agents"));
        assert_eq!(v["group"], json!("working"));
        assert!(v.get("blocked").is_none(), "absent options are left out");
        let back: BlockActivity = serde_json::from_value(v).unwrap();
        assert_eq!(back, a);
    }

    #[test]
    fn group_order_is_blocked_failed_working_done() {
        let mut groups = vec![Group::Done, Group::Working, Group::Failed, Group::Blocked];
        groups.sort();
        assert_eq!(
            groups,
            vec![Group::Blocked, Group::Failed, Group::Working, Group::Done]
        );
        assert_eq!(Phase::Error.group(), Some(Group::Failed));
        assert_eq!(Phase::Idle.group(), None);
    }
}
