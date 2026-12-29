//! A Codex/TRAE CLI's thread as its app-server JSON-RPC traffic tells it.
//!
//! fugue-server hosts `codex app-server` / `traex app-server` and proxies the CLI terminal UIs
//! (`codex --remote …`) through itself, so it sees every message of a block's connection. One
//! [`AppServerTracker`] per connection folds those messages into what the block shows: which
//! thread the CLI runs (the one it started or resumed, not the ephemeral title thread or a
//! sub-agent's), its turns with the prompt, the agent's messages, reasoning and tool rows, the
//! approvals and questions waiting for an answer, the plan, token usage and the thread's name.
//!
//! Pure: no I/O, no clock. The server feeds [`AppServerTracker::observe`] with each message and
//! its direction, and reads [`AppServerTracker::report`], [`AppServerTracker::todos`] and the
//! turns. Fixture-tested with traffic recorded from a real Codex 0.175 run.

use crate::facts::AppServerReport;
use crate::todos::{TodoEntry, TodoSnapshot};
use fugue_protocol::{BlockedKind, Phase, QuotaCreditsSnapshot, QuotaWindowSnapshot, TodoSource, TodoStatus};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

/// Turns kept per connection (the newest).
pub const MAX_TURNS: usize = 60;
/// Items kept per turn (the newest).
pub const MAX_ITEMS_PER_TURN: usize = 400;
/// An item's text is cut to this many bytes (agent messages, reasoning, command output).
pub const MAX_TEXT_BYTES: usize = 64 * 1024;
/// A command's output kept for a tool row.
pub const MAX_OUTPUT_BYTES: usize = 8 * 1024;

/// Who sent a message on the proxied connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    /// The CLI (or a client acting for the user through the server) to the app-server.
    ClientToServer,
    /// The app-server to the CLI.
    ServerToClient,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ItemKind {
    UserMessage,
    AgentMessage,
    Reasoning,
    Command,
    FileChange,
    Tool,
    Plan,
    Other,
}

/// One item of a turn (a message, a reasoning summary, a tool call).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ItemRecord {
    pub id: String,
    pub kind: ItemKind,
    /// The app-server's item type (`agentMessage`, `commandExecution`, `mcpToolCall`, …).
    pub item_type: String,
    /// Message or reasoning text; a tool's detail (the command, the files, the query).
    pub text: String,
    /// `commentary` or `final_answer` for agent messages.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<String>,
    /// A tool's name as Deck and Feishu show it (`Bash`, `Edit`, `server.tool`, `WebSearch`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    /// The item's status when it has one (`inProgress`, `completed`, `failed`, `declined`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    pub completed: bool,
    /// A tool item as the app-server sent it, its output left out (kept in `output`): what Fugue
    /// Deck's row reads besides (`changes` with their diffs, `durationMs`, an MCP call's result,
    /// a web search's action, a subagent call's states). Not serialized.
    #[serde(skip)]
    pub raw: Option<Value>,
}

/// One turn of the CLI's thread.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct TurnRecord {
    pub id: String,
    /// `inProgress`, `completed`, `interrupted` or `failed`.
    pub status: String,
    /// The user's prompt (the turn's first user message).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    pub items: Vec<ItemRecord>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub completed_at: Option<i64>,
    /// Started while the server watched (not history a resume brought back).
    #[serde(skip)]
    pub live: bool,
}

impl TurnRecord {
    fn new(id: String) -> Self {
        Self {
            id,
            status: "inProgress".into(),
            prompt: None,
            items: Vec::new(),
            error: None,
            started_at: None,
            completed_at: None,
            live: false,
        }
    }

    /// Brings a turn read from history up to `seen`, the same turn as the events told it.
    fn catch_up(&mut self, seen: TurnRecord) {
        for item in seen.items {
            match self.items.iter_mut().find(|i| i.id == item.id) {
                Some(known) if item.completed || !known.completed => *known = item,
                // Its end was not heard: the history has it whole.
                Some(_) => {}
                None => self.items.push(item),
            }
        }
        let extra = self.items.len().saturating_sub(MAX_ITEMS_PER_TURN);
        self.items.drain(..extra);
        // `inProgress` is also what a turn known only by its items is given.
        if seen.live || seen.status != "inProgress" {
            self.status = seen.status;
        }
        self.live = seen.live;
        self.prompt = self.prompt.take().or(seen.prompt);
        self.error = seen.error.or(self.error.take());
        self.started_at = self.started_at.or(seen.started_at);
        self.completed_at = seen.completed_at.or(self.completed_at);
    }

    /// The agent's final answer: its last `final_answer` message, else its last message.
    pub fn final_answer(&self) -> Option<&str> {
        let messages = || {
            self.items
                .iter()
                .rev()
                .filter(|i| i.kind == ItemKind::AgentMessage && !i.text.trim().is_empty())
        };
        messages()
            .find(|i| i.phase.as_deref() == Some("final_answer"))
            .or_else(|| messages().find(|i| i.phase.as_deref() != Some("commentary")))
            .map(|i| i.text.as_str())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RequestKind {
    /// A command to run (`item/commandExecution/requestApproval`, `execCommandApproval`).
    Command,
    /// File changes to apply (`item/fileChange/requestApproval`, `applyPatchApproval`).
    FileChange,
    /// More sandbox permissions (`item/permissions/requestApproval`).
    Permissions,
    /// Questions for the user (`item/tool/requestUserInput`).
    UserInput,
    /// An MCP server's form (`mcpServer/elicitation/request`).
    Elicitation,
}

impl RequestKind {
    pub fn from_method(method: &str) -> Option<Self> {
        Some(match method {
            "item/commandExecution/requestApproval" | "execCommandApproval" => Self::Command,
            "item/fileChange/requestApproval" | "applyPatchApproval" => Self::FileChange,
            "item/permissions/requestApproval" => Self::Permissions,
            "item/tool/requestUserInput" => Self::UserInput,
            "mcpServer/elicitation/request" => Self::Elicitation,
            _ => return None,
        })
    }

    pub fn blocked_kind(self) -> BlockedKind {
        match self {
            Self::Command | Self::FileChange => BlockedKind::Approval,
            Self::Permissions => BlockedKind::Permission,
            Self::UserInput | Self::Elicitation => BlockedKind::Question,
        }
    }
}

/// One option of a question.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct QuestionOption {
    pub label: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub description: String,
}

/// A question of `item/tool/requestUserInput`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Question {
    pub id: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub header: String,
    pub question: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<QuestionOption>,
    pub is_other: bool,
    pub is_secret: bool,
}

/// A request of the app-server waiting for the user's answer.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct PendingRequest {
    /// JSON-RPC ids can be reused, even on the same thread. A UI decision
    /// applies only to the exact occurrence the user saw.
    #[serde(skip)]
    pub instance: uuid::Uuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub grant_root: Option<String>,
    /// The JSON-RPC id, as the app-server sent it (a number or a string).
    pub id: Value,
    pub method: String,
    pub kind: RequestKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_id: Option<String>,
    /// One line for a card or a status row: the command, the reason, the first question.
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub questions: Vec<Question>,
    /// The decisions the app-server offers (`accept`, `acceptForSession`, `decline`, `cancel`,
    /// or objects), as it sent them; empty when it does not list them.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub available_decisions: Vec<Value>,
    /// What a permission request asks for (granted as is when the user accepts).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissions: Option<Value>,
}

impl PendingRequest {
    /// The id as a map key (`7`, `"abc"`).
    pub fn id_key(&self) -> String {
        id_key(&self.id)
    }
}

/// A JSON-RPC id as a map key.
pub fn id_key(id: &Value) -> String {
    match id {
        Value::String(s) => format!("s:{s}"),
        other => format!("n:{other}"),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PlanStep {
    pub step: String,
    pub status: TodoStatus,
}

/// Settings the composer can request for a new Codex or TRAE turn.
/// Keep the wire mapping here so readback and submission agree.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum AccessMode {
    ReadOnly,
    WorkspaceWrite,
    FullAccess,
}

impl AccessMode {
    pub const ALL: [Self; 3] = [Self::ReadOnly, Self::WorkspaceWrite, Self::FullAccess];

    pub fn policy(self) -> &'static str {
        match self {
            Self::ReadOnly | Self::WorkspaceWrite => "on-request",
            Self::FullAccess => "never",
        }
    }

    pub fn sandbox(self) -> &'static str {
        match self {
            Self::ReadOnly => "readOnly",
            Self::WorkspaceWrite => "workspaceWrite",
            Self::FullAccess => "dangerFullAccess",
        }
    }
}

/// Only the two display fields are exposed. Paths, network settings and
/// individual granular rules stay on the app-server.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct ThreadPermissions {
    pub approval_policy: String,
    pub sandbox: String,
}

impl ThreadPermissions {
    fn read(value: &Value) -> Option<Self> {
        let policy = value.get("approvalPolicy")?;
        let policy = policy.as_str().or_else(|| policy.as_object()?.keys().min().map(String::as_str))?;
        let sandbox = value.get("sandboxPolicy").filter(|v| !v.is_null()).or_else(|| value.get("sandbox"))?;
        let sandbox = sandbox.as_str().or_else(|| sandbox.get("type")?.as_str())?;
        let sandbox = match sandbox {
            "read-only" => "readOnly",
            "workspace-write" => "workspaceWrite",
            "danger-full-access" => "dangerFullAccess",
            text => text,
        };
        if policy.is_empty() || sandbox.is_empty() {
            return None;
        }
        Some(Self { approval_policy: policy.into(), sandbox: sandbox.into() })
    }

    pub fn mode(&self) -> Option<AccessMode> {
        AccessMode::ALL.into_iter().find(|mode| {
            self.approval_policy == mode.policy() && self.sandbox == mode.sandbox()
        })
    }
}

/// Everything a client shows about the CLI's thread (`app_server.block`).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ThreadView {
    pub provider: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
    /// The thread's service tier ("speed"): `default` (standard) or a tier the model offers
    /// (Codex's Fast is `priority`); left out until the app-server or a turn named one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub service_tier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissions: Option<ThreadPermissions>,
    /// `idle`, `working`, `blocked`, `done` or `error`.
    pub phase: Phase,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_turn_id: Option<String>,
    pub turns: Vec<TurnRecord>,
    pub pending_requests: Vec<PendingRequest>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub plan: Vec<PlanStep>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan_explanation: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token_usage: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    pub revision: u64,
}

/// Account-level rate limits parsed from Codex's `account/rateLimits/updated` notification or
/// `token_count.rate_limits` rollout event. Pure data without wall-clock timestamps.
#[derive(Debug, Clone, PartialEq)]
pub struct CodexRateLimitsUpdate {
    pub windows: Vec<QuotaWindowSnapshot>,
    pub plan_type: Option<String>,
    pub credits: Option<QuotaCreditsSnapshot>,
}

fn rate_limit_f64(obj: &Value, keys: &[&str]) -> Option<f64> {
    keys.iter()
        .find_map(|k| obj.get(*k))
        .and_then(|v| match v {
            Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
            _ => None,
        })
}

fn rate_limit_i64(obj: &Value, keys: &[&str]) -> Option<i64> {
    keys.iter().find_map(|k| obj.get(*k)).and_then(|v| {
        if let Some(i) = v.as_i64() {
            return Some(i);
        }
        v.as_f64()
            .filter(|f| f.is_finite() && f.abs() < i64::MAX as f64)
            .map(|f| f.round() as i64)
    })
}

fn rate_limit_resets_at_ms(obj: &Value, keys: &[&str]) -> Option<i64> {
    for key in keys {
        let Some(v) = obj.get(*key) else { continue };
        if let Some(n) = v.as_f64().filter(|f| f.is_finite() && *f > 0.0) {
            let ms = if n < 1e12 { (n * 1000.0).round() } else { n.round() };
            if ms.is_finite() && ms > 0.0 && ms < i64::MAX as f64 {
                return Some(ms as i64);
            }
        }
        if let Some(text) = v.as_str() {
            if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(text) {
                let ms = dt.timestamp_millis();
                if ms > 0 {
                    return Some(ms);
                }
            }
        }
    }
    None
}

fn parse_codex_window(id: &str, raw: Option<&Value>) -> Option<QuotaWindowSnapshot> {
    let raw = raw?.as_object()?;
    let val = Value::Object(raw.clone());
    let used = rate_limit_f64(&val, &["usedPercent", "used_percent"])?.clamp(0.0, 100.0);
    let minutes = rate_limit_i64(&val, &["windowDurationMins", "window_minutes", "windowMinutes"])
        .filter(|m| *m > 0)?;
    let resets_at_ms = rate_limit_resets_at_ms(&val, &["resetsAt", "resets_at"]);
    Some(QuotaWindowSnapshot {
        id: id.to_string(),
        window_minutes: minutes,
        used_percent: used,
        resets_at_ms,
        reset_relative: false,
    })
}

fn parse_codex_credits(raw: Option<&Value>) -> Option<QuotaCreditsSnapshot> {
    let raw = raw?.as_object()?;
    let has_credits = raw
        .get("hasCredits")
        .or_else(|| raw.get("has_credits"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let unlimited = raw.get("unlimited").and_then(Value::as_bool).unwrap_or(false);
    let balance = raw.get("balance").and_then(|v| match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    });
    Some(QuotaCreditsSnapshot { has_credits, unlimited, balance })
}

/// Parses Codex rate limits from either `account/rateLimits/updated` params (camelCase:
/// `{rateLimits: {primary, secondary, planType, credits}}` or `rateLimitsByLimitId`) or a
/// rollout `token_count` `payload.rate_limits` object (snake_case). Returns `None` when no valid
/// window is present.
pub fn parse_codex_rate_limits(raw: &Value) -> Option<CodexRateLimitsUpdate> {
    let limits = raw
        .get("rateLimits")
        .or_else(|| raw.get("rate_limits"))
        .filter(|v| v.is_object())
        .or_else(|| {
            let by_id = raw.get("rateLimitsByLimitId").or_else(|| raw.get("rate_limits_by_limit_id"))?.as_object()?;
            by_id.get("codex").filter(|v| v.is_object()).or_else(|| by_id.values().find(|v| v.is_object()))
        })
        .unwrap_or(raw);
    if !limits.is_object() {
        return None;
    }
    let windows: Vec<QuotaWindowSnapshot> = [
        parse_codex_window("primary", limits.get("primary")),
        parse_codex_window("secondary", limits.get("secondary")),
    ]
    .into_iter()
    .flatten()
    .collect();
    if windows.is_empty() {
        return None;
    }
    let plan_type = limits
        .get("planType")
        .or_else(|| limits.get("plan_type"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);
    let credits = parse_codex_credits(limits.get("credits"));
    Some(CodexRateLimitsUpdate { windows, plan_type, credits })
}

/// What one connection's traffic says about the CLI's thread.
#[derive(Debug, Clone)]
pub struct AppServerTracker {
    provider: String,
    thread_id: Option<String>,
    thread_name: Option<String>,
    cwd: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    service_tier: Option<String>,
    permissions: Option<ThreadPermissions>,
    /// `turn/start` requests that named a service tier, waiting for their response: id key → tier.
    open_turn_tiers: HashMap<String, String>,
    status: Option<String>,
    /// Client requests waiting for their response: id key → method (thread start/resume/fork
    /// and whether it asked for an ephemeral thread).
    open_client_requests: HashMap<String, (String, bool)>,
    /// Threads that are not the CLI's: ephemeral (title generation) and sub-agents.
    foreign_threads: HashSet<String>,
    turns: Vec<TurnRecord>,
    active_turn: Option<String>,
    pending: Vec<PendingRequest>,
    plan: Vec<PlanStep>,
    plan_explanation: Option<String>,
    token_usage: Option<Value>,
    rate_limits: Option<CodexRateLimitsUpdate>,
    rate_limits_seq: u64,
    last_error: Option<String>,
    history: History,
    revision: u64,
}

/// The turns the thread had before the CLI took it up.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum History {
    /// Known, or there is none to know (a new thread).
    Settled,
    /// A resume or fork answer left the turns out: they are to be asked for.
    Missing,
    /// Someone asks for them (`take_missing_history`).
    Asked,
}

/// A service tier as the app-server names it: a tier id, or null for the standard one.
fn tier_of(v: &Value) -> Option<String> {
    match v {
        Value::Null => Some("default".to_string()),
        Value::String(t) if !t.trim().is_empty() => Some(t.trim().to_string()),
        _ => None,
    }
}

fn s(v: &Value, key: &str) -> Option<String> {
    v.get(key).and_then(Value::as_str).map(String::from)
}

fn cut(mut text: String, max: usize) -> String {
    if text.len() > max {
        let mut end = max;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
        text.push('…');
    }
    text
}

/// Text of a `string | [string]` field (reasoning summaries).
fn text_or_list(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(t)) => t.trim().to_string(),
        Some(Value::Array(parts)) => parts
            .iter()
            .filter_map(|p| p.as_str().or_else(|| p.get("text").and_then(Value::as_str)))
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// A user message's text: its `text` parts, mentions as `@name`.
fn user_message_text(item: &Value) -> String {
    if let Some(t) = item.get("text").and_then(Value::as_str) {
        return t.to_string();
    }
    item.get("content")
        .and_then(Value::as_array)
        .map(|parts| {
            parts
                .iter()
                .filter_map(|p| {
                    if let Some(t) = p.get("text").and_then(Value::as_str) {
                        return Some(t.to_string());
                    }
                    (p.get("type").and_then(Value::as_str) == Some("mention"))
                        .then(|| p.get("name").and_then(Value::as_str).map(|n| format!("@{n}")))
                        .flatten()
                })
                .collect::<Vec<_>>()
                .join("\n")
        })
        .unwrap_or_default()
}

fn error_text(raw: Option<&Value>) -> Option<String> {
    let raw = raw?;
    let message = raw
        .get("message")
        .and_then(Value::as_str)
        .or_else(|| raw.as_str())?
        .trim()
        .to_string();
    if message.is_empty() {
        return None;
    }
    let details = raw
        .get("additionalDetails")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    Some(if details.is_empty() || message.contains(details) {
        message
    } else {
        format!("{message}\n{details}")
    })
}

/// Bytes of a tool item kept beside its row (`ItemRecord::raw`); a larger one keeps only its
/// small fields.
const MAX_RAW_BYTES: usize = 256 * 1024;

/// A tool item without its output (kept apart), and without its big fields when it is large.
fn tool_raw(item: &Value) -> Value {
    let mut raw = item.clone();
    if let Some(o) = raw.as_object_mut() {
        o.remove("aggregatedOutput");
        if serde_json::to_vec(&*o).map(|b| b.len()).unwrap_or(0) > MAX_RAW_BYTES {
            o.retain(|_, v| !matches!(v, Value::Array(_) | Value::Object(_)) || serde_json::to_vec(v).map(|b| b.len() < 4096).unwrap_or(false));
        }
    }
    raw
}

/// A prompt's images (`image` parts with a URL, `localImage` parts with a path), kept for the
/// conversation's view; None when it has none.
fn prompt_images(item: &Value) -> Option<Value> {
    let parts: Vec<Value> = item
        .get("content")
        .and_then(Value::as_array)?
        .iter()
        .filter(|p| matches!(p.get("type").and_then(Value::as_str), Some("image" | "localImage" | "local_image")))
        .cloned()
        .collect();
    (!parts.is_empty()).then(|| serde_json::json!({ "content": parts }))
}

/// The tool name and detail of a tool item, as Deck names them.
fn tool_row(item_type: &str, item: &Value) -> Option<(ItemKind, String, String)> {
    Some(match item_type {
        "commandExecution" => (ItemKind::Command, "Bash".into(), s(item, "command").unwrap_or_default()),
        "fileChange" => {
            let paths: Vec<String> = item
                .get("changes")
                .and_then(Value::as_array)
                .map(|c| c.iter().filter_map(|x| s(x, "path")).collect())
                .unwrap_or_default();
            (ItemKind::FileChange, "Edit".into(), paths.join(", "))
        }
        "mcpToolCall" | "dynamicToolCall" => {
            let server = s(item, "server").or_else(|| s(item, "namespace")).unwrap_or_default();
            let tool = s(item, "tool").unwrap_or_default();
            let name = [server, tool].into_iter().filter(|p| !p.is_empty()).collect::<Vec<_>>().join(".");
            let detail = item
                .get("arguments")
                .and_then(Value::as_object)
                .and_then(|args| {
                    ["command", "path", "file_path", "query", "url", "prompt", "name"]
                        .iter()
                        .find_map(|k| args.get(*k).and_then(Value::as_str).map(String::from))
                })
                .unwrap_or_default();
            (ItemKind::Tool, if name.is_empty() { "MCP".into() } else { name }, detail)
        }
        "webSearch" => (ItemKind::Tool, "WebSearch".into(), s(item, "query").unwrap_or_default()),
        "imageView" => (ItemKind::Tool, "ImageView".into(), s(item, "path").unwrap_or_default()),
        "imageGeneration" => (ItemKind::Tool, "ImageGen".into(), s(item, "savedPath").unwrap_or_default()),
        "collabAgentToolCall" => (
            ItemKind::Tool,
            "Agent".into(),
            s(item, "prompt").map(|p| p.lines().next().unwrap_or("").to_string()).unwrap_or_default(),
        ),
        "enteredReviewMode" => (ItemKind::Tool, "Review".into(), s(item, "review").unwrap_or_default()),
        _ => return None,
    })
}

impl AppServerTracker {
    pub fn new(provider: impl Into<String>) -> Self {
        Self {
            provider: provider.into(),
            thread_id: None,
            thread_name: None,
            cwd: None,
            model: None,
            effort: None,
            service_tier: None,
            permissions: None,
            open_turn_tiers: HashMap::new(),
            status: None,
            open_client_requests: HashMap::new(),
            foreign_threads: HashSet::new(),
            turns: Vec::new(),
            active_turn: None,
            pending: Vec::new(),
            plan: Vec::new(),
            plan_explanation: None,
            token_usage: None,
            rate_limits: None,
            rate_limits_seq: 0,
            last_error: None,
            history: History::Settled,
            revision: 0,
        }
    }

    pub fn provider(&self) -> &str {
        &self.provider
    }

    /// The thread the CLI runs, once it started or resumed one.
    pub fn thread_id(&self) -> Option<&str> {
        self.thread_id.as_deref()
    }

    pub fn thread_name(&self) -> Option<&str> {
        self.thread_name.as_deref().filter(|n| !n.trim().is_empty())
    }

    pub fn active_turn(&self) -> Option<&str> {
        self.active_turn.as_deref()
    }

    /// The model the thread runs on, as the app-server last told the CLI (its start or resume, a
    /// later `/model`).
    pub fn model(&self) -> Option<&str> {
        self.model.as_deref().filter(|m| !m.trim().is_empty())
    }

    /// The thread's service tier, as the app-server last reported it or a turn asked for it.
    pub fn service_tier(&self) -> Option<&str> {
        self.service_tier.as_deref()
    }

    /// The last pair actually reported by this thread, independent of requested settings.
    pub fn permissions(&self) -> Option<&ThreadPermissions> {
        self.permissions.as_ref()
    }

    /// The thread's latest `thread/tokenUsage/updated`: `{last, total, modelContextWindow}`.
    pub fn token_usage(&self) -> Option<&Value> {
        self.token_usage.as_ref()
    }

    /// Composer updates need no copy of the entire turn history.
    pub fn reasoning_effort(&self) -> Option<&str> {
        self.effort.as_deref()
    }

    pub fn plan_steps(&self) -> &[PlanStep] {
        &self.plan
    }

    /// The latest account-level rate limits passively pushed by Codex `account/rateLimits/updated`.
    pub fn rate_limits(&self) -> Option<&CodexRateLimitsUpdate> {
        self.rate_limits.as_ref()
    }

    /// Monotonic counter incremented each time a valid `account/rateLimits/updated` arrives.
    pub fn rate_limits_seq(&self) -> u64 {
        self.rate_limits_seq
    }

    pub fn turns(&self) -> &[TurnRecord] {
        &self.turns
    }

    /// The thread whose turns a resume or fork answer left out, once: the caller asks the
    /// app-server for them and hands them to `add_history`.
    pub fn take_missing_history(&mut self) -> Option<String> {
        if self.history != History::Missing {
            return None;
        }
        self.history = History::Asked;
        self.thread_id.clone()
    }

    /// Whether the thread has earlier turns that are not here yet. Until they are, its turns are
    /// not the whole conversation.
    pub fn history_pending(&self) -> bool {
        self.history != History::Settled
    }

    /// The turns `thread_id` had before the CLI took it up (oldest first, with their items), or
    /// none when they could not be read. They go before the turns seen since; of a turn known
    /// from both, what the events said stands and the history adds the items they did not bring.
    pub fn add_history(&mut self, thread_id: &str, turns: &[Value]) {
        if self.thread_id.as_deref() != Some(thread_id) {
            return;
        }
        self.history = History::Settled;
        let seen = std::mem::take(&mut self.turns);
        for turn in turns {
            self.upsert_turn_from(turn);
        }
        for turn in seen {
            match self.turns.iter_mut().find(|t| t.id == turn.id) {
                Some(known) => known.catch_up(turn),
                None => self.turns.push(turn),
            }
        }
        let extra = self.turns.len().saturating_sub(MAX_TURNS);
        self.turns.drain(..extra);
        self.touch();
    }

    pub fn pending_requests(&self) -> &[PendingRequest] {
        &self.pending
    }

    /// Bumped on every change a client would show.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    fn touch(&mut self) {
        self.revision += 1;
    }

    /// Feeds one message. True when anything a client shows changed.
    pub fn observe(&mut self, direction: Direction, msg: &Value) -> bool {
        let before = self.revision;
        let method = msg.get("method").and_then(Value::as_str);
        let id = msg.get("id").filter(|v| !v.is_null());
        match (direction, method, id) {
            (Direction::ClientToServer, Some(method), Some(id)) => self.client_request(method, id, msg),
            (Direction::ClientToServer, None, Some(id)) => self.client_response(id),
            (Direction::ServerToClient, Some(method), Some(id)) => self.server_request(method, id, msg),
            (Direction::ServerToClient, Some(method), None) => self.notification(method, msg.get("params").unwrap_or(&Value::Null)),
            (Direction::ServerToClient, None, Some(id)) => self.server_response(id, msg),
            _ => {}
        }
        self.revision != before
    }

    fn client_request(&mut self, method: &str, id: &Value, msg: &Value) {
        // A turn on the thread with its own tier (the CLI's /fast, a client's speed): the thread
        // runs on it once the app-server took the turn.
        if method == "turn/start" {
            let params = msg.get("params").unwrap_or(&Value::Null);
            if let Some(tier) = params.get("serviceTier").filter(|_| self.is_ours(params)).and_then(tier_of) {
                self.open_turn_tiers.insert(id_key(id), tier);
            }
            return;
        }
        if matches!(method, "thread/start" | "thread/resume" | "thread/fork") {
            let params = msg.get("params").unwrap_or(&Value::Null);
            let ephemeral = params.get("ephemeral").and_then(Value::as_bool).unwrap_or(false);
            self.open_client_requests.insert(id_key(id), (method.to_string(), ephemeral));
        }
    }

    /// The CLI answered a request itself: it is no longer waiting.
    fn client_response(&mut self, id: &Value) {
        let key = id_key(id);
        let before = self.pending.len();
        self.pending.retain(|p| p.id_key() != key);
        if self.pending.len() != before {
            self.touch();
        }
    }

    fn server_response(&mut self, id: &Value, msg: &Value) {
        if let Some(tier) = self.open_turn_tiers.remove(&id_key(id)) {
            if msg.get("result").is_some() && self.service_tier.as_deref() != Some(tier.as_str()) {
                self.service_tier = Some(tier);
                self.touch();
            }
            return;
        }
        let Some((method, ephemeral)) = self.open_client_requests.remove(&id_key(id)) else { return };
        let Some(result) = msg.get("result") else { return };
        let Some(thread) = result.get("thread") else { return };
        let Some(thread_id) = s(thread, "id") else { return };
        let ephemeral = ephemeral || thread.get("ephemeral").and_then(Value::as_bool).unwrap_or(false);
        if ephemeral || thread.get("parentThreadId").is_some_and(|p| !p.is_null()) {
            self.foreign_threads.insert(thread_id);
            return;
        }
        self.adopt_thread(&thread_id, thread);
        self.permissions = ThreadPermissions::read(result).or_else(|| ThreadPermissions::read(thread));
        if let Some(m) = s(result, "model") {
            self.model = Some(m);
        }
        if let Some(e) = s(result, "reasoningEffort") {
            self.effort = Some(e);
        }
        if let Some(tier) = result.get("serviceTier").and_then(tier_of) {
            self.service_tier = Some(tier);
        }
        if let Some(cwd) = s(result, "cwd") {
            self.cwd = Some(cwd);
        }
        if method == "thread/resume" || method == "thread/fork" {
            // A resumed thread's history, when the response carries its turns. A CLI that pages
            // a long thread (`excludeTurns`) gets none here: the server asks for them itself.
            match thread.get("turns").and_then(Value::as_array).filter(|turns| !turns.is_empty()) {
                Some(turns) => {
                    for turn in turns {
                        self.upsert_turn_from(turn);
                    }
                    self.history = History::Settled;
                }
                None if self.turns.is_empty() => self.history = History::Missing,
                None => {}
            }
        }
        self.touch();
    }

    /// Makes `thread_id` the CLI's thread (a new one, or `/resume`, `/new`, `/fork` in the CLI).
    fn adopt_thread(&mut self, thread_id: &str, thread: &Value) {
        if self.thread_id.as_deref() != Some(thread_id) {
            self.thread_id = Some(thread_id.to_string());
            self.thread_name = None;
            self.turns.clear();
            self.active_turn = None;
            self.pending.clear();
            self.plan.clear();
            self.plan_explanation = None;
            self.token_usage = None;
            self.last_error = None;
            self.service_tier = None;
            self.permissions = None;
            self.open_turn_tiers.clear();
            self.history = History::Settled;
        }
        if let Some(name) = s(thread, "name").filter(|n| !n.is_empty()) {
            self.thread_name = Some(name);
        }
        if let Some(cwd) = s(thread, "cwd") {
            self.cwd = Some(cwd);
        }
        if let Some(model) = s(thread, "model") {
            self.model = Some(model);
        }
        if let Some(effort) = s(thread, "reasoningEffort") {
            self.effort = Some(effort);
        }
        if let Some(status) = thread.get("status").and_then(|st| s(st, "type")) {
            self.status = Some(status);
        }
    }

    fn is_ours(&self, params: &Value) -> bool {
        let thread = s(params, "threadId").or_else(|| s(params, "conversationId"));
        match (&self.thread_id, thread) {
            (Some(ours), Some(t)) => *ours == t,
            _ => false,
        }
    }

    fn server_request(&mut self, method: &str, id: &Value, msg: &Value) {
        let Some(kind) = RequestKind::from_method(method) else { return };
        let params = msg.get("params").unwrap_or(&Value::Null);
        if !self.is_ours(params) {
            return;
        }
        let command = match params.get("command") {
            Some(Value::String(c)) => Some(c.clone()),
            Some(Value::Array(words)) => Some(words.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" ")),
            _ => None,
        };
        let reason = s(params, "reason").filter(|r| !r.trim().is_empty());
        let questions: Vec<Question> = params
            .get("questions")
            .and_then(Value::as_array)
            .map(|qs| {
                qs.iter()
                    .filter_map(|q| {
                        let id = s(q, "id").unwrap_or_default();
                        let question = s(q, "question").unwrap_or_default();
                        if id.is_empty() && question.is_empty() {
                            return None;
                        }
                        let header = s(q, "header").unwrap_or_default();
                        Some(Question {
                            id: if id.is_empty() { header.clone() } else { id },
                            header,
                            question,
                            options: q
                                .get("options")
                                .and_then(Value::as_array)
                                .map(|os| {
                                    os.iter()
                                        .filter_map(|o| {
                                            Some(QuestionOption {
                                                label: s(o, "label").filter(|l| !l.is_empty())?,
                                                description: s(o, "description").unwrap_or_default(),
                                            })
                                        })
                                        .collect()
                                })
                                .unwrap_or_default(),
                            is_other: q.get("isOther").and_then(Value::as_bool).unwrap_or(false),
                            is_secret: q.get("isSecret").and_then(Value::as_bool).unwrap_or(false),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        let message = match kind {
            RequestKind::Command => command.clone().or_else(|| reason.clone()).unwrap_or_else(|| "Run a command".into()),
            RequestKind::FileChange => reason.clone().or_else(|| s(params, "grantRoot")).unwrap_or_else(|| "Apply file changes".into()),
            RequestKind::Permissions => reason.clone().unwrap_or_else(|| "Grant more permissions".into()),
            RequestKind::UserInput => questions.first().map(|q| q.question.clone()).unwrap_or_else(|| "Answer a question".into()),
            RequestKind::Elicitation => s(params, "message").unwrap_or_else(|| "Answer an MCP server".into()),
        };
        let available_decisions = params
            .get("availableDecisions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let request = PendingRequest {
            instance: uuid::Uuid::new_v4(),
            grant_root: s(params, "grantRoot"),
            id: id.clone(),
            method: method.to_string(),
            kind,
            turn_id: s(params, "turnId"),
            item_id: s(params, "itemId").or_else(|| s(params, "callId")),
            message: cut(message, 2000),
            command,
            reason,
            cwd: s(params, "cwd"),
            questions,
            available_decisions,
            permissions: params.get("permissions").filter(|p| !p.is_null()).cloned(),
        };
        let key = request.id_key();
        self.pending.retain(|p| p.id_key() != key);
        self.pending.push(request);
        self.touch();
    }

    fn turn_mut(&mut self, turn_id: &str) -> &mut TurnRecord {
        if let Some(i) = self.turns.iter().position(|t| t.id == turn_id) {
            return &mut self.turns[i];
        }
        self.turns.push(TurnRecord::new(turn_id.to_string()));
        if self.turns.len() > MAX_TURNS {
            let drop = self.turns.len() - MAX_TURNS;
            self.turns.drain(..drop);
        }
        self.turns.last_mut().expect("just pushed")
    }

    fn upsert_turn_from(&mut self, turn: &Value) {
        let Some(turn_id) = s(turn, "id") else { return };
        let status = s(turn, "status");
        let error = error_text(turn.get("error"));
        let started = turn.get("startedAt").and_then(Value::as_i64);
        let completed = turn.get("completedAt").and_then(Value::as_i64);
        let items: Vec<Value> = turn.get("items").and_then(Value::as_array).cloned().unwrap_or_default();
        {
            let record = self.turn_mut(&turn_id);
            if let Some(st) = status {
                record.status = st;
            }
            if error.is_some() {
                record.error = error;
            }
            record.started_at = record.started_at.or(started);
            record.completed_at = completed.or(record.completed_at);
        }
        for item in &items {
            self.upsert_item(&turn_id, item, true);
        }
    }

    fn upsert_item(&mut self, turn_id: &str, item: &Value, completed: bool) {
        let Some(item_id) = s(item, "id") else { return };
        let item_type = s(item, "type").unwrap_or_default();
        let status = s(item, "status");
        let (kind, tool, text, phase, output, exit_code) = match item_type.as_str() {
            "userMessage" => (ItemKind::UserMessage, None, user_message_text(item), None, None, None),
            "agentMessage" => (ItemKind::AgentMessage, None, s(item, "text").unwrap_or_default(), s(item, "phase"), None, None),
            "reasoning" => {
                let summary = text_or_list(item.get("summary"));
                let content = text_or_list(item.get("content"));
                let text = [summary, content].into_iter().filter(|t| !t.is_empty()).collect::<Vec<_>>().join("\n");
                (ItemKind::Reasoning, None, text, None, None, None)
            }
            "plan" => (ItemKind::Plan, Some("Plan".to_string()), s(item, "text").unwrap_or_default(), None, None, None),
            other => match tool_row(other, item) {
                Some((kind, name, detail)) => {
                    let output = s(item, "aggregatedOutput").filter(|o| !o.is_empty()).map(|o| {
                        // The end of a command's output is what matters.
                        if o.len() > MAX_OUTPUT_BYTES {
                            let mut start = o.len() - MAX_OUTPUT_BYTES;
                            while !o.is_char_boundary(start) {
                                start += 1;
                            }
                            format!("…{}", &o[start..])
                        } else {
                            o
                        }
                    });
                    (kind, Some(name), detail, None, output, item.get("exitCode").and_then(Value::as_i64))
                }
                None => (ItemKind::Other, None, String::new(), None, None, None),
            },
        };
        if kind == ItemKind::Other {
            return;
        }
        let text = cut(text, MAX_TEXT_BYTES);
        let record = self.turn_mut(turn_id);
        if kind == ItemKind::UserMessage && record.prompt.is_none() && !text.trim().is_empty() {
            record.prompt = Some(text.clone());
        }
        let raw = if tool.is_some() {
            Some(tool_raw(item))
        } else if kind == ItemKind::UserMessage {
            prompt_images(item)
        } else if kind == ItemKind::AgentMessage && item.get("delivery").and_then(Value::as_str) == Some("async") {
            // Codex's async question or message to the user (`codex_ask`): what makes it one.
            Some(serde_json::json!({ "delivery": "async", "questions": item.get("questions").cloned().unwrap_or(Value::Null) }))
        } else {
            None
        };
        let new_item = ItemRecord {
            id: item_id.clone(),
            kind,
            item_type,
            text,
            phase,
            tool,
            output,
            exit_code,
            status,
            completed,
            raw,
        };
        match record.items.iter_mut().find(|i| i.id == item_id) {
            Some(existing) => {
                // A started item's streamed text stays until the completed one brings its own.
                let streamed = std::mem::take(&mut existing.text);
                *existing = new_item;
                if existing.text.is_empty() {
                    existing.text = streamed;
                }
            }
            None => {
                record.items.push(new_item);
                if record.items.len() > MAX_ITEMS_PER_TURN {
                    let drop = record.items.len() - MAX_ITEMS_PER_TURN;
                    record.items.drain(..drop);
                }
            }
        }
    }

    fn append_delta(&mut self, params: &Value, kind: ItemKind) {
        let (Some(turn_id), Some(item_id), Some(delta)) = (s(params, "turnId"), s(params, "itemId"), s(params, "delta")) else {
            return;
        };
        let record = self.turn_mut(&turn_id);
        let item = match record.items.iter_mut().position(|i| i.id == item_id) {
            Some(i) => &mut record.items[i],
            None => {
                record.items.push(ItemRecord {
                    id: item_id,
                    kind,
                    item_type: if kind == ItemKind::Reasoning { "reasoning".into() } else { "agentMessage".into() },
                    text: String::new(),
                    phase: None,
                    tool: None,
                    output: None,
                    exit_code: None,
                    status: None,
                    completed: false,
                    raw: None,
                });
                record.items.last_mut().expect("just pushed")
            }
        };
        if item.text.len() < MAX_TEXT_BYTES {
            item.text.push_str(&delta);
        }
    }

    fn notification(&mut self, method: &str, params: &Value) {
        // Account-level quota push from Codex app-server (no `threadId` on this notification).
        // Passively observed only; we never send `account/rateLimits/read` (which hits the network).
        if method == "account/rateLimits/updated" {
            if self.provider == "codex" {
                if let Some(update) = parse_codex_rate_limits(params) {
                    self.rate_limits = Some(update);
                    self.rate_limits_seq += 1;
                }
            }
            return;
        }
        // A thread the CLI started: adopt it when nothing else names one (the response to
        // `thread/start` normally does it first).
        if method == "thread/started" {
            let Some(thread) = params.get("thread") else { return };
            let Some(thread_id) = s(thread, "id") else { return };
            let ephemeral = thread.get("ephemeral").and_then(Value::as_bool).unwrap_or(false);
            let child = thread.get("parentThreadId").is_some_and(|p| !p.is_null());
            if ephemeral || child {
                self.foreign_threads.insert(thread_id);
                return;
            }
            let asked = self.open_client_requests.values().any(|(m, eph)| m == "thread/start" && !eph);
            if self.thread_id.is_none() && asked {
                self.adopt_thread(&thread_id, thread);
                self.touch();
            }
            return;
        }
        if !self.is_ours(params) {
            return;
        }
        match method {
            "thread/name/updated" => {
                let name = s(params, "threadName").or_else(|| s(params, "name"));
                if name != self.thread_name {
                    self.thread_name = name;
                    self.touch();
                }
            }
            "thread/status/changed" => {
                self.status = params.get("status").and_then(|st| s(st, "type"));
                self.touch();
            }
            "thread/settings/updated" => {
                if let Some(settings) = params.get("threadSettings") {
                    if ["approvalPolicy", "sandboxPolicy", "sandbox"].iter().any(|key| settings.get(*key).is_some()) {
                        self.permissions = ThreadPermissions::read(settings);
                    }
                    if let Some(cwd) = s(settings, "cwd") {
                        self.cwd = Some(cwd);
                    }
                    if let Some(model) = s(settings, "model") {
                        self.model = Some(model);
                    }
                    if let Some(effort) = s(settings, "reasoningEffort").or_else(|| s(settings, "effort")) {
                        self.effort = Some(effort);
                    }
                    if let Some(tier) = settings.get("serviceTier").and_then(tier_of) {
                        self.service_tier = Some(tier);
                    }
                    self.touch();
                }
            }
            "turn/started" => {
                if let Some(turn) = params.get("turn") {
                    self.upsert_turn_from(turn);
                    self.active_turn = s(turn, "id");
                    if let Some(id) = self.active_turn.clone() {
                        self.turn_mut(&id).live = true;
                    }
                    self.last_error = None;
                    self.touch();
                }
            }
            "turn/completed" => {
                if let Some(turn) = params.get("turn") {
                    self.upsert_turn_from(turn);
                    let id = s(turn, "id");
                    if self.active_turn == id || self.active_turn.is_none() {
                        self.active_turn = None;
                    }
                    if let Some(turn_id) = id {
                        // Whatever waited in this turn is over.
                        self.pending.retain(|p| p.turn_id.as_deref() != Some(turn_id.as_str()));
                        if let Some(err) = self.turns.iter().find(|t| t.id == turn_id).and_then(|t| t.error.clone()) {
                            self.last_error = Some(err);
                        }
                    }
                    self.touch();
                }
            }
            "item/started" | "item/completed" => {
                if let (Some(turn_id), Some(item)) = (s(params, "turnId"), params.get("item")) {
                    self.upsert_item(&turn_id, item, method == "item/completed");
                    self.touch();
                }
            }
            "item/agentMessage/delta" => {
                self.append_delta(params, ItemKind::AgentMessage);
                self.touch();
            }
            // A running command's output, as Deck streams it into the row; the completed item
            // brings the whole output in its place.
            "item/commandExecution/outputDelta" => {
                if let (Some(turn_id), Some(item_id), Some(delta)) = (s(params, "turnId"), s(params, "itemId"), s(params, "delta")) {
                    let record = self.turn_mut(&turn_id);
                    if let Some(item) = record.items.iter_mut().find(|i| i.id == item_id && !i.completed) {
                        let out = item.output.get_or_insert_with(String::new);
                        out.push_str(&delta);
                        if out.len() > MAX_OUTPUT_BYTES * 2 {
                            let mut start = out.len() - MAX_OUTPUT_BYTES;
                            while !out.is_char_boundary(start) {
                                start += 1;
                            }
                            *out = format!("…{}", &out[start..]);
                        }
                        self.touch();
                    }
                }
            }
            "item/reasoning/summaryTextDelta" => {
                self.append_delta(params, ItemKind::Reasoning);
                self.touch();
            }
            "turn/plan/updated" => {
                self.plan = params
                    .get("plan")
                    .and_then(Value::as_array)
                    .map(|steps| {
                        steps
                            .iter()
                            .filter_map(|p| {
                                Some(PlanStep {
                                    step: s(p, "step").filter(|t| !t.trim().is_empty())?,
                                    status: s(p, "status").and_then(|w| TodoStatus::parse(&w)).unwrap_or(TodoStatus::Pending),
                                })
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                self.plan_explanation = s(params, "explanation").filter(|e| !e.trim().is_empty());
                self.touch();
            }
            "thread/tokenUsage/updated" => {
                self.token_usage = params.get("tokenUsage").cloned();
                self.touch();
            }
            "serverRequest/resolved" => {
                if let Some(id) = params.get("requestId") {
                    let key = id_key(id);
                    let before = self.pending.len();
                    self.pending.retain(|p| p.id_key() != key);
                    if before != self.pending.len() {
                        self.touch();
                    }
                }
            }
            "error" => {
                let will_retry = params.get("willRetry").and_then(Value::as_bool).unwrap_or(false);
                if !will_retry {
                    if let Some(err) = error_text(params.get("error")) {
                        if let Some(turn_id) = s(params, "turnId") {
                            self.turn_mut(&turn_id).error = Some(err.clone());
                        }
                        self.last_error = Some(err);
                        self.touch();
                    }
                }
            }
            _ => {}
        }
    }

    /// The async question (`request_user_input_async`, `codex_ask`) the user has not answered:
    /// asked by an agent message, answered by a reply to it or any later prompt.
    pub fn async_question(&self) -> Option<crate::codex_ask::Outstanding> {
        let mut fold = crate::codex_ask::AskFold::default();
        for item in self.turns.iter().flat_map(|t| t.items.iter()) {
            match item.kind {
                ItemKind::AgentMessage => {
                    if let Some(raw) = item.raw.as_ref() {
                        fold.asked(&item.id, crate::codex_ask::questions_of_item(raw));
                    }
                }
                ItemKind::UserMessage => fold.user_message(&item.text),
                _ => {}
            }
        }
        fold.outstanding
    }

    /// The thread's phase: a request waiting is blocked; a running turn working, also past an
    /// async question (it holds nothing up); after a turn, error (failed), blocked while an async
    /// question is unanswered, done (completed) or idle (interrupted); idle before the first turn.
    pub fn phase(&self) -> Phase {
        if !self.pending.is_empty() {
            return Phase::Blocked;
        }
        if self.active_turn.is_some() {
            return Phase::Working;
        }
        // History a resume brought back is not a fresh done or error.
        match self.turns.last().filter(|t| t.live).map(|t| t.status.as_str()) {
            Some("failed") => Phase::Error,
            Some("inProgress") => Phase::Working,
            _ if self.async_question().is_some() => Phase::Blocked,
            Some("completed") => Phase::Done,
            _ => Phase::Idle,
        }
    }

    /// The activity report for the block's machine (`Signal::AppServer`), once the CLI runs a
    /// thread.
    pub fn report(&self, lease_ms: i64) -> Option<AppServerReport> {
        let thread_id = self.thread_id.clone()?;
        let phase = self.phase();
        let first = self.pending.first();
        let asked = if first.is_none() && phase == Phase::Blocked { self.async_question() } else { None };
        Some(AppServerReport {
            provider: self.provider.clone(),
            thread_id,
            turn_id: self.active_turn.clone().or_else(|| self.turns.last().map(|t| t.id.clone())),
            phase,
            blocked_kind: first.map(|p| p.kind.blocked_kind()).or(asked.as_ref().map(|_| BlockedKind::Question)),
            error: (phase == Phase::Error).then(|| self.last_error.clone()).flatten(),
            lease_ms,
            message: first.map(|p| p.message.clone()).or(asked.map(|q| q.message())),
        })
    }

    /// The plan as the block's to-do list (`Signal::Todos`): the session key and the list, or
    /// None before the CLI runs a thread.
    pub fn todos(&self) -> Option<(String, Option<TodoSnapshot>)> {
        let thread = self.thread_id.as_ref()?;
        let snapshot = (!self.plan.is_empty()).then(|| TodoSnapshot {
            source: TodoSource::CodexPlan,
            items: self
                .plan
                .iter()
                .map(|p| TodoEntry {
                    id: None,
                    text: p.step.clone(),
                    active_text: None,
                    status: p.status,
                })
                .collect(),
            explanation: self.plan_explanation.clone(),
        });
        Some((format!("{}:{thread}", self.provider), snapshot))
    }

    /// The final answer of the newest completed turn.
    pub fn last_final_answer(&self) -> Option<&str> {
        self.turns.iter().rev().find(|t| t.status != "inProgress").and_then(TurnRecord::final_answer)
    }

    pub fn view(&self) -> ThreadView {
        ThreadView {
            provider: self.provider.clone(),
            thread_id: self.thread_id.clone(),
            thread_name: self.thread_name().map(String::from),
            cwd: self.cwd.clone(),
            model: self.model.clone(),
            reasoning_effort: self.effort.clone(),
            service_tier: self.service_tier.clone(),
            permissions: self.permissions.clone(),
            phase: self.phase(),
            active_turn_id: self.active_turn.clone(),
            turns: self.turns.clone(),
            pending_requests: self.pending.clone(),
            plan: self.plan.clone(),
            plan_explanation: self.plan_explanation.clone(),
            token_usage: self.token_usage.clone(),
            last_error: self.last_error.clone(),
            revision: self.revision,
        }
    }
}

#[cfg(test)]
#[path = "app_server_tests.rs"]
mod tests;
