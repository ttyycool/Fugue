//! Scheduled tasks, run records and their bookkeeping: a port of the model part of the Mac
//! app's `FeishuScheduleStore.swift` (and the persisted types of `FeishuScheduleTabCleanup.swift`).
//!
//! The JSON on disk is what the app's Swift `Codable` wrote (camelCase keys, ISO 8601 dates),
//! read as leniently as the app read it: missing keys take their defaults, and the fields the app
//! decoded with `try?` fall back instead of failing the whole file. One difference: a pane is a
//! fugue-server block id (`block:UPPERCASE-UUID`), kept under the same `paneID` key; the app's
//! UUIDs are mapped when its files are imported (`store::ScheduleStore::import_app_files`).

use super::types::{
    iso8601, CalendarCheck, CalendarDayType, CalendarSourceKind, LauncherAgent, ScheduleTarget,
    ScheduleTrigger,
};
use chrono::{DateTime, Utc};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Map, Value};

/// Now, in whole seconds (what the app's ISO 8601 files keep).
pub fn now_whole_seconds() -> DateTime<Utc> {
    super::types::utc_from_unix(Utc::now().timestamp())
}

/// A value the app decoded with `try?`: `None` when it is missing or does not read as `T`.
fn lossy<T: DeserializeOwned>(value: Option<Value>) -> Option<T> {
    value.and_then(|v| serde_json::from_value(v).ok())
}

fn lossy_date(value: Option<Value>) -> Option<DateTime<Utc>> {
    value.and_then(|v| v.as_str().and_then(iso8601::parse))
}

/// `Int` as Swift decodes it from a JSON number (an integral double too).
fn lossy_int(value: Option<Value>) -> Option<i64> {
    let v = value?;
    v.as_i64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0 && f.is_finite()).map(|f| f as i64))
}

/// `LossyDecodableArray`: the elements of a JSON array that decode as `T`, the others skipped.
/// `None` when `value` is not an array.
pub fn decode_lossy_array<T: DeserializeOwned>(value: &Value) -> Option<Vec<T>> {
    let items = value.as_array()?;
    Some(items.iter().filter_map(|item| serde_json::from_value(item.clone()).ok()).collect())
}

/// The block id a pane id names, as `jsonObject()`'s `block_id` shows it: already a block id, or
/// `block:` and the app's UUID in lower case.
pub fn block_id_label(pane_id: &str) -> String {
    if pane_id.starts_with("block:") {
        pane_id.to_string()
    } else {
        format!("block:{}", pane_id.to_lowercase())
    }
}

// MARK: - Precondition

/// `FeishuSchedulePrecondition`: a Bash script deciding whether a run goes ahead.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SchedulePrecondition {
    pub script: String,
    pub enabled: bool,
}

impl SchedulePrecondition {
    pub const MAX_SCRIPT_BYTES: usize = 64 * 1024;

    pub fn new(script: impl Into<String>, enabled: bool) -> Self {
        Self { script: script.into(), enabled }
    }
}

impl<'de> Deserialize<'de> for SchedulePrecondition {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            script: String,
            #[serde(default)]
            enabled: Option<bool>,
        }
        let raw = Raw::deserialize(d)?;
        Ok(Self { script: raw.script, enabled: raw.enabled.unwrap_or(true) })
    }
}

// MARK: - Patch

/// How a patch changes a task's precondition.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreconditionPatch {
    Set { script: String, enabled: Option<bool> },
    Clear,
    SetEnabled(bool),
}

/// How a patch changes an optional number.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum OptionalDoublePatch {
    Set(f64),
    Clear,
}

/// `FeishuScheduledTaskPatch`: the fields an update changes (`None` leaves a field as it is).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ScheduledTaskPatch {
    pub name: Option<String>,
    pub trigger: Option<ScheduleTrigger>,
    /// Explicit cron time zone override (IANA name). With `trigger == None`, updates only an
    /// existing cron task's time zone.
    pub time_zone_id: Option<String>,
    /// `"none"` or `""` clears the bound work calendar.
    pub calendar_id: Option<String>,
    pub calendar_day_type: Option<CalendarDayType>,
    pub agent: Option<LauncherAgent>,
    /// `""` clears the task's own agent command.
    pub agent_command: Option<String>,
    /// `""` clears the model override.
    pub model: Option<String>,
    /// `""` clears the effort override.
    pub effort: Option<String>,
    pub working_directory: Option<String>,
    pub prompt: Option<String>,
    pub delivery_mode: Option<DeliveryMode>,
    pub target: Option<ScheduleTarget>,
    /// `""` clears the title template (the default applies).
    pub title_template: Option<String>,
    pub precondition: Option<PreconditionPatch>,
    pub silent: Option<bool>,
    pub missed_alert: Option<bool>,
    /// `Set(hours)` overrides (0 disables auto-close); `Clear` reverts to the global default.
    pub tab_idle_close_hours: Option<OptionalDoublePatch>,
}

impl ScheduledTaskPatch {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

// MARK: - Stats

/// `FeishuScheduleStats`: a task's ledger.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ScheduleStats {
    pub dispatched: i64,
    pub completed: i64,
    pub skipped: i64,
    pub failed: i64,
    pub missed: i64,
    pub consecutive_failures: i64,
    pub last_missed_at: Option<DateTime<Utc>>,
    pub failure_alert_sent_at: Option<DateTime<Utc>>,
    pub calendar_out_of_coverage_alert_sent_at: Option<DateTime<Utc>>,
}

impl ScheduleStats {
    /// Counters below zero become zero, as the Swift initializer clamps them.
    pub fn clamped(mut self) -> Self {
        self.dispatched = self.dispatched.max(0);
        self.completed = self.completed.max(0);
        self.skipped = self.skipped.max(0);
        self.failed = self.failed.max(0);
        self.missed = self.missed.max(0);
        self.consecutive_failures = self.consecutive_failures.max(0);
        self
    }

    /// `jsonObject()` (snake_case keys, for the CLI and RPC answers).
    pub fn json_object(&self) -> Value {
        let mut map = Map::new();
        map.insert("dispatched".into(), json!(self.dispatched));
        map.insert("completed".into(), json!(self.completed));
        map.insert("skipped".into(), json!(self.skipped));
        map.insert("failed".into(), json!(self.failed));
        map.insert("missed".into(), json!(self.missed));
        map.insert("consecutive_failures".into(), json!(self.consecutive_failures));
        if let Some(d) = &self.last_missed_at {
            map.insert("last_missed_at".into(), json!(iso8601::format(d)));
        }
        if let Some(d) = &self.failure_alert_sent_at {
            map.insert("failure_alert_sent_at".into(), json!(iso8601::format(d)));
        }
        if let Some(d) = &self.calendar_out_of_coverage_alert_sent_at {
            map.insert("calendar_out_of_coverage_alert_sent_at".into(), json!(iso8601::format(d)));
        }
        Value::Object(map)
    }
}

impl Serialize for ScheduleStats {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut map = Map::new();
        map.insert("dispatched".into(), json!(self.dispatched));
        map.insert("completed".into(), json!(self.completed));
        map.insert("skipped".into(), json!(self.skipped));
        map.insert("failed".into(), json!(self.failed));
        map.insert("missed".into(), json!(self.missed));
        map.insert("consecutiveFailures".into(), json!(self.consecutive_failures));
        if let Some(d) = &self.last_missed_at {
            map.insert("lastMissedAt".into(), json!(iso8601::format(d)));
        }
        if let Some(d) = &self.failure_alert_sent_at {
            map.insert("failureAlertSentAt".into(), json!(iso8601::format(d)));
        }
        if let Some(d) = &self.calendar_out_of_coverage_alert_sent_at {
            map.insert("calendarOutOfCoverageAlertSentAt".into(), json!(iso8601::format(d)));
        }
        Value::Object(map).serialize(s)
    }
}

impl<'de> Deserialize<'de> for ScheduleStats {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let mut map = Map::<String, Value>::deserialize(d)?;
        let mut int = |key: &str| lossy_int(map.remove(key)).unwrap_or(0).max(0);
        let dispatched = int("dispatched");
        let completed = int("completed");
        let skipped = int("skipped");
        let failed = int("failed");
        let missed = int("missed");
        let consecutive_failures = int("consecutiveFailures");
        Ok(Self {
            dispatched,
            completed,
            skipped,
            failed,
            missed,
            consecutive_failures,
            last_missed_at: lossy_date(map.remove("lastMissedAt")),
            failure_alert_sent_at: lossy_date(map.remove("failureAlertSentAt")),
            calendar_out_of_coverage_alert_sent_at: lossy_date(map.remove("calendarOutOfCoverageAlertSentAt")),
        })
    }
}

// MARK: - Task

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum TaskState {
    #[default]
    Active,
    Paused,
    Completed,
}

impl TaskState {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Paused => "paused",
            Self::Completed => "completed",
        }
    }
}

/// What a run does: start an agent whose run streams to Feishu, or only post a reminder card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
pub enum DeliveryMode {
    #[default]
    #[serde(rename = "launchAgent")]
    LaunchAgent,
    #[serde(rename = "notifyOnly")]
    NotifyOnly,
}

impl DeliveryMode {
    pub fn raw(self) -> &'static str {
        match self {
            Self::LaunchAgent => "launchAgent",
            Self::NotifyOnly => "notifyOnly",
        }
    }

    pub fn label(self) -> String {
        fugue_conversations::i18n::l(match self {
            Self::LaunchAgent => "Launch Agent Session",
            Self::NotifyOnly => "Reminder Card Only",
        })
    }
}

/// `FeishuScheduledTask`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawScheduledTask")]
pub struct ScheduledTask {
    pub id: String,
    pub name: String,
    pub state: TaskState,
    pub trigger: ScheduleTrigger,
    /// Optional work calendar id (`cn` for the China statutory work calendar).
    #[serde(rename = "calendarID", skip_serializing_if = "Option::is_none")]
    pub calendar_id: Option<String>,
    #[serde(rename = "calendarDayType")]
    pub calendar_day_type: CalendarDayType,
    pub agent: LauncherAgent,
    /// The command typed to start the agent instead of its usual name (`agent_command`).
    #[serde(rename = "agentCommand", skip_serializing_if = "Option::is_none")]
    pub agent_command: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(rename = "workingDirectory")]
    pub working_directory: String,
    pub prompt: String,
    pub target: ScheduleTarget,
    #[serde(rename = "deliveryMode")]
    pub delivery_mode: DeliveryMode,
    #[serde(rename = "titleTemplate", skip_serializing_if = "Option::is_none")]
    pub title_template: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub precondition: Option<SchedulePrecondition>,
    pub silent: bool,
    #[serde(rename = "missedAlert")]
    pub missed_alert: bool,
    /// Idle tab auto-close override in hours (`None` = global default, `0` = never).
    #[serde(rename = "tabIdleCloseHours", skip_serializing_if = "Option::is_none")]
    pub tab_idle_close_hours: Option<f64>,
    #[serde(rename = "createdAt", with = "iso8601")]
    pub created_at: DateTime<Utc>,
    #[serde(rename = "updatedAt", with = "iso8601")]
    pub updated_at: DateTime<Utc>,
    #[serde(rename = "lastRunAt", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub last_run_at: Option<DateTime<Utc>>,
    #[serde(rename = "lastRunOutcome", skip_serializing_if = "Option::is_none")]
    pub last_run_outcome: Option<RunOutcome>,
    #[serde(rename = "lastRunSummary", skip_serializing_if = "Option::is_none")]
    pub last_run_summary: Option<String>,
    #[serde(rename = "nextRunAt", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub next_run_at: Option<DateTime<Utc>>,
    pub stats: ScheduleStats,
}

#[derive(Deserialize)]
struct RawScheduledTask {
    id: String,
    name: String,
    #[serde(default)]
    state: Option<TaskState>,
    trigger: ScheduleTrigger,
    #[serde(default, rename = "calendarID")]
    calendar_id: Option<String>,
    #[serde(default, rename = "calendarDayType")]
    calendar_day_type: Option<CalendarDayType>,
    /// A raw value: a task may name an agent Fugue no longer starts.
    #[serde(default)]
    agent: Option<String>,
    #[serde(default, rename = "agentCommand")]
    agent_command: Option<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<String>,
    #[serde(default, rename = "workingDirectory")]
    working_directory: Option<String>,
    prompt: String,
    #[serde(default)]
    target: Option<ScheduleTarget>,
    #[serde(default, rename = "targetChatID")]
    target_chat_id: Option<String>,
    #[serde(default, rename = "deliveryMode")]
    delivery_mode: Option<DeliveryMode>,
    #[serde(default, rename = "titleTemplate")]
    title_template: Option<String>,
    #[serde(default)]
    precondition: Option<SchedulePrecondition>,
    #[serde(default)]
    silent: Option<bool>,
    #[serde(default, rename = "missedAlert")]
    missed_alert: Option<bool>,
    #[serde(default, rename = "tabIdleCloseHours")]
    tab_idle_close_hours: Option<f64>,
    #[serde(default, rename = "createdAt", with = "iso8601::option")]
    created_at: Option<DateTime<Utc>>,
    #[serde(default, rename = "updatedAt", with = "iso8601::option")]
    updated_at: Option<DateTime<Utc>>,
    #[serde(default, rename = "lastRunAt", with = "iso8601::option")]
    last_run_at: Option<DateTime<Utc>>,
    #[serde(default, rename = "lastRunOutcome")]
    last_run_outcome: Option<Value>,
    #[serde(default, rename = "lastRunSummary")]
    last_run_summary: Option<String>,
    #[serde(default, rename = "nextRunAt", with = "iso8601::option")]
    next_run_at: Option<DateTime<Utc>>,
    #[serde(default)]
    stats: Option<Value>,
}

impl From<RawScheduledTask> for ScheduledTask {
    fn from(raw: RawScheduledTask) -> Self {
        let target = match raw.target {
            Some(target) => target,
            None => match raw.target_chat_id.as_deref() {
                Some(legacy) => ScheduleTarget::migrated_from_legacy_target_chat_id(Some(legacy)),
                None => ScheduleTarget::Inherit,
            },
        };
        let created = raw.created_at.unwrap_or_else(now_whole_seconds);
        // A task for an agent Fugue does not start (OpenCode, once supported) is kept, and the
        // tasks saved beside it still read. It is paused, so that no other agent runs its prompt
        // unasked, and loses the command, model and effort that were that agent's.
        let agent = raw.agent.as_deref().map(LauncherAgent::parse);
        let unsupported = agent == Some(None);
        let state = raw.state.unwrap_or_default();
        Self {
            id: raw.id,
            name: raw.name,
            state: if unsupported && state == TaskState::Active { TaskState::Paused } else { state },
            trigger: raw.trigger,
            calendar_id: raw.calendar_id,
            calendar_day_type: raw.calendar_day_type.unwrap_or_default(),
            agent: agent.flatten().unwrap_or_default(),
            agent_command: raw.agent_command.filter(|_| !unsupported),
            model: raw.model.filter(|_| !unsupported),
            effort: raw.effort.filter(|_| !unsupported),
            working_directory: raw.working_directory.unwrap_or_else(|| "~".to_string()),
            prompt: raw.prompt,
            target,
            delivery_mode: raw.delivery_mode.unwrap_or_default(),
            title_template: raw.title_template,
            precondition: raw.precondition,
            silent: raw.silent.unwrap_or(false),
            missed_alert: raw.missed_alert.unwrap_or(true),
            tab_idle_close_hours: raw.tab_idle_close_hours.filter(|h| h.is_finite() && *h >= 0.0),
            created_at: created,
            updated_at: raw.updated_at.unwrap_or(created),
            last_run_at: raw.last_run_at,
            last_run_outcome: lossy(raw.last_run_outcome),
            last_run_summary: raw.last_run_summary,
            next_run_at: raw.next_run_at,
            stats: lossy::<ScheduleStats>(raw.stats).unwrap_or_default(),
        }
    }
}

impl ScheduledTask {
    /// A task with the app's defaults for everything but its identity, trigger and prompt.
    pub fn new(id: impl Into<String>, name: impl Into<String>, trigger: ScheduleTrigger, prompt: impl Into<String>) -> Self {
        let now = now_whole_seconds();
        Self {
            id: id.into(),
            name: name.into(),
            state: TaskState::Active,
            trigger,
            calendar_id: None,
            calendar_day_type: CalendarDayType::Workday,
            agent: LauncherAgent::Claude,
            agent_command: None,
            model: None,
            effort: None,
            working_directory: "~".into(),
            prompt: prompt.into(),
            target: ScheduleTarget::Inherit,
            delivery_mode: DeliveryMode::LaunchAgent,
            title_template: None,
            precondition: None,
            silent: false,
            missed_alert: true,
            tab_idle_close_hours: None,
            created_at: now,
            updated_at: now,
            last_run_at: None,
            last_run_outcome: None,
            last_run_summary: None,
            next_run_at: None,
            stats: ScheduleStats::default(),
        }
    }

    /// The group a legacy caller asked for (`targetChatID`); new code reads `target`.
    pub fn target_chat_id(&self) -> Option<&str> {
        match &self.target {
            ScheduleTarget::Group(chat) => Some(chat.as_str()),
            _ => None,
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.state == TaskState::Active
    }

    /// The first 8 characters of the id.
    pub fn short_id(&self) -> String {
        self.id.chars().take(8).collect()
    }

    pub fn trigger_kind_label(&self) -> &'static str {
        match self.trigger {
            ScheduleTrigger::Cron { .. } => "cron",
            ScheduleTrigger::Once { .. } => "once",
            ScheduleTrigger::Interval { .. } => "interval",
        }
    }

    pub fn is_once(&self) -> bool {
        matches!(self.trigger, ScheduleTrigger::Once { .. })
    }

    /// `jsonObject(...)` for the CLI and RPC answers. The trigger's display summary and the
    /// task's resolved runtime time zone come from the trigger rules (`cron.rs`).
    pub fn json_object(&self, trigger_summary: &str, runtime_time_zone_id: &str) -> Value {
        let mut map = Map::new();
        map.insert("id".into(), json!(self.id));
        map.insert("name".into(), json!(self.name));
        map.insert("state".into(), json!(self.state.raw()));
        map.insert("trigger_kind".into(), json!(self.trigger_kind_label()));
        map.insert("trigger".into(), json!(trigger_summary));
        map.insert("time_zone".into(), json!(runtime_time_zone_id));
        map.insert("calendar_day_type".into(), json!(self.calendar_day_type.raw()));
        map.insert("agent".into(), json!(self.agent.raw()));
        map.insert("working_directory".into(), json!(self.working_directory));
        map.insert("prompt".into(), json!(self.prompt));
        map.insert("target".into(), json!(self.target.json_value()));
        map.insert("delivery_mode".into(), json!(self.delivery_mode.raw()));
        map.insert("silent".into(), json!(self.silent));
        map.insert("missed_alert".into(), json!(self.missed_alert));
        map.insert("created_at".into(), json!(iso8601::format(&self.created_at)));
        map.insert("updated_at".into(), json!(iso8601::format(&self.updated_at)));
        if let Some(cal) = self.calendar_id.as_deref().filter(|c| !c.is_empty()) {
            map.insert("calendar".into(), json!(cal));
        }
        if let Some(command) = self.agent_command.as_deref().filter(|c| !c.is_empty()) {
            map.insert("agent_command".into(), json!(command));
        }
        if let Some(model) = self.model.as_deref().filter(|m| !m.is_empty()) {
            map.insert("model".into(), json!(model));
        }
        if let Some(effort) = self.effort.as_deref().filter(|e| !e.is_empty()) {
            map.insert("effort".into(), json!(effort));
        }
        if let Some(chat) = self.target_chat_id().filter(|c| !c.is_empty()) {
            map.insert("target_chat_id".into(), json!(chat));
        }
        if let Some(t) = self.title_template.as_deref().filter(|t| !t.is_empty()) {
            map.insert("title_template".into(), json!(t));
        }
        if let Some(p) = &self.precondition {
            map.insert("precondition".into(), json!({ "script": p.script, "enabled": p.enabled }));
        }
        if let Some(h) = self.tab_idle_close_hours {
            map.insert("tab_idle_close_hours".into(), json!(h));
        }
        if let Some(d) = &self.last_run_at {
            map.insert("last_run_at".into(), json!(iso8601::format(d)));
        }
        if let Some(o) = self.last_run_outcome {
            map.insert("last_run_outcome".into(), json!(o.raw()));
        }
        if let Some(s) = self.last_run_summary.as_deref().filter(|s| !s.is_empty()) {
            map.insert("last_run_summary".into(), json!(s));
        }
        if let Some(d) = &self.next_run_at {
            map.insert("next_run_at".into(), json!(iso8601::format(d)));
        }
        map.insert("stats".into(), self.stats.json_object());
        Value::Object(map)
    }
}

// MARK: - Run Record

/// Whether a run fired on its schedule or was started by hand.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum TriggerKind {
    #[default]
    Scheduled,
    Manual,
}

impl TriggerKind {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Scheduled => "scheduled",
            Self::Manual => "manual",
        }
    }
}

/// How a run ended (`FeishuScheduleRunRecord.Outcome`). An unknown value (a newer app's) reads
/// as `Failed`, so it never fails the file it is in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RunOutcome {
    Dispatched,
    Completed,
    Failed,
    TimedOut,
    Interrupted,
    SkippedCalendar,
    SkippedPrecondition,
    SkippedOverlap,
    Missed,
}

impl RunOutcome {
    pub const ALL: [RunOutcome; 9] = [
        Self::Dispatched,
        Self::Completed,
        Self::Failed,
        Self::TimedOut,
        Self::Interrupted,
        Self::SkippedCalendar,
        Self::SkippedPrecondition,
        Self::SkippedOverlap,
        Self::Missed,
    ];

    pub fn raw(self) -> &'static str {
        match self {
            Self::Dispatched => "dispatched",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::TimedOut => "timed_out",
            Self::Interrupted => "interrupted",
            Self::SkippedCalendar => "skipped_calendar",
            Self::SkippedPrecondition => "skipped_precondition",
            Self::SkippedOverlap => "skipped_overlap",
            Self::Missed => "missed",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|o| o.raw() == raw)
    }

    pub fn is_failure(self) -> bool {
        matches!(self, Self::Failed | Self::TimedOut | Self::Interrupted)
    }

    pub fn is_skipped(self) -> bool {
        matches!(self, Self::SkippedCalendar | Self::SkippedPrecondition | Self::SkippedOverlap)
    }

    /// Whether a run that settled this way may have its tab auto-closed (and reclaimed after a
    /// restart).
    pub fn is_tab_cleanup_eligible(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::TimedOut | Self::Interrupted)
    }
}

impl Serialize for RunOutcome {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(self.raw())
    }
}

impl<'de> Deserialize<'de> for RunOutcome {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(d)?;
        Ok(raw.as_str().and_then(Self::parse).unwrap_or(Self::Failed))
    }
}

/// `FeishuScheduleRunRecord`: one run in a task's history.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawRunRecord")]
pub struct ScheduleRunRecord {
    pub id: String,
    #[serde(rename = "taskID")]
    pub task_id: String,
    #[serde(rename = "taskName")]
    pub task_name: String,
    #[serde(rename = "startedAt", with = "iso8601")]
    pub started_at: DateTime<Utc>,
    #[serde(rename = "finishedAt", with = "iso8601")]
    pub finished_at: DateTime<Utc>,
    #[serde(rename = "scheduledFor", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub scheduled_for: Option<DateTime<Utc>>,
    #[serde(rename = "completedAt", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub completed_at: Option<DateTime<Utc>>,
    #[serde(rename = "runNumber", skip_serializing_if = "Option::is_none")]
    pub run_number: Option<i64>,
    #[serde(rename = "triggerKind")]
    pub trigger_kind: TriggerKind,
    pub outcome: RunOutcome,
    #[serde(rename = "calendarCheck", skip_serializing_if = "Option::is_none")]
    pub calendar_check: Option<CalendarCheck>,
    #[serde(rename = "messageID", skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
    /// The block the run started in.
    #[serde(rename = "paneID", skip_serializing_if = "Option::is_none")]
    pub pane_id: Option<String>,
    pub detail: String,
}

#[derive(Deserialize)]
struct RawRunRecord {
    #[serde(default)]
    id: Option<Value>,
    #[serde(rename = "taskID")]
    task_id: String,
    #[serde(default, rename = "taskName")]
    task_name: Option<Value>,
    #[serde(rename = "startedAt", with = "iso8601")]
    started_at: DateTime<Utc>,
    #[serde(default, rename = "finishedAt")]
    finished_at: Option<Value>,
    #[serde(default, rename = "scheduledFor")]
    scheduled_for: Option<Value>,
    #[serde(default, rename = "completedAt")]
    completed_at: Option<Value>,
    #[serde(default, rename = "runNumber")]
    run_number: Option<Value>,
    #[serde(default, rename = "triggerKind")]
    trigger_kind: Option<Value>,
    #[serde(default)]
    outcome: Option<Value>,
    #[serde(default, rename = "calendarCheck")]
    calendar_check: Option<Value>,
    #[serde(default, rename = "messageID")]
    message_id: Option<Value>,
    #[serde(default, rename = "paneID")]
    pane_id: Option<Value>,
    #[serde(default)]
    detail: Option<Value>,
}

impl From<RawRunRecord> for ScheduleRunRecord {
    fn from(raw: RawRunRecord) -> Self {
        Self {
            id: lossy::<String>(raw.id).unwrap_or_else(new_run_id),
            task_id: raw.task_id,
            task_name: lossy(raw.task_name).unwrap_or_default(),
            started_at: raw.started_at,
            finished_at: lossy_date(raw.finished_at).unwrap_or(raw.started_at),
            scheduled_for: lossy_date(raw.scheduled_for),
            completed_at: lossy_date(raw.completed_at),
            run_number: lossy_int(raw.run_number),
            trigger_kind: lossy(raw.trigger_kind).unwrap_or_default(),
            outcome: lossy(raw.outcome).unwrap_or(RunOutcome::Failed),
            calendar_check: lossy(raw.calendar_check),
            message_id: lossy(raw.message_id),
            pane_id: lossy(raw.pane_id),
            detail: lossy(raw.detail).unwrap_or_default(),
        }
    }
}

/// A new run id: a UUID in lower case, as the app makes them.
pub fn new_run_id() -> String {
    uuid::Uuid::new_v4().to_string().to_lowercase()
}

impl ScheduleRunRecord {
    /// A record with a new id and the given essentials; the rest empty.
    pub fn new(
        task_id: impl Into<String>,
        task_name: impl Into<String>,
        started_at: DateTime<Utc>,
        finished_at: DateTime<Utc>,
        trigger_kind: TriggerKind,
        outcome: RunOutcome,
    ) -> Self {
        Self {
            id: new_run_id(),
            task_id: task_id.into(),
            task_name: task_name.into(),
            started_at,
            finished_at,
            scheduled_for: None,
            completed_at: None,
            run_number: None,
            trigger_kind,
            outcome,
            calendar_check: None,
            message_id: None,
            pane_id: None,
            detail: String::new(),
        }
    }

    /// `jsonObject()` for the CLI and RPC answers.
    pub fn json_object(&self) -> Value {
        let mut map = Map::new();
        map.insert("id".into(), json!(self.id));
        map.insert("task_id".into(), json!(self.task_id));
        map.insert("task_name".into(), json!(self.task_name));
        map.insert("started_at".into(), json!(iso8601::format(&self.started_at)));
        map.insert("finished_at".into(), json!(iso8601::format(&self.finished_at)));
        map.insert("trigger_kind".into(), json!(self.trigger_kind.raw()));
        map.insert("outcome".into(), json!(self.outcome.raw()));
        map.insert("detail".into(), json!(self.detail));
        if let Some(d) = &self.scheduled_for {
            map.insert("scheduled_for".into(), json!(iso8601::format(d)));
        }
        if let Some(d) = &self.completed_at {
            map.insert("completed_at".into(), json!(iso8601::format(d)));
        }
        if let Some(n) = self.run_number {
            map.insert("run_number".into(), json!(n));
        }
        if let Some(m) = self.message_id.as_deref().filter(|m| !m.is_empty()) {
            map.insert("message_id".into(), json!(m));
        }
        if let Some(p) = self.pane_id.as_deref().filter(|p| !p.is_empty()) {
            map.insert("block_id".into(), json!(block_id_label(p)));
        }
        if let Some(c) = &self.calendar_check {
            let mut cal = Map::new();
            cal.insert("calendar".into(), json!(c.calendar));
            cal.insert("status".into(), json!(c.status.raw()));
            cal.insert("reason".into(), json!(c.reason.raw()));
            if let Some(d) = &c.date {
                cal.insert("date".into(), json!(d));
            }
            if let Some(m) = c.matches {
                cal.insert("matches".into(), json!(m));
            }
            map.insert("calendar_check".into(), Value::Object(cal));
        }
        Value::Object(map)
    }
}

// MARK: - Active Run

/// `FeishuScheduleActiveRun`: a `launchAgent` run still waiting to finish
/// (`feishu-schedule-active-runs.json`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawActiveRun")]
pub struct ScheduleActiveRun {
    #[serde(rename = "runID")]
    pub run_id: String,
    #[serde(rename = "taskID")]
    pub task_id: String,
    #[serde(rename = "taskName")]
    pub task_name: String,
    #[serde(rename = "paneID", skip_serializing_if = "Option::is_none")]
    pub pane_id: Option<String>,
    #[serde(rename = "messageID", skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
    #[serde(rename = "startedAt", with = "iso8601")]
    pub started_at: DateTime<Utc>,
    /// When the launch line was typed (after the shell was ready); `None` in older files.
    #[serde(rename = "dispatchedAt", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub dispatched_at: Option<DateTime<Utc>>,
    #[serde(rename = "scheduledFor", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub scheduled_for: Option<DateTime<Utc>>,
    #[serde(rename = "triggerKind")]
    pub trigger_kind: TriggerKind,
    #[serde(rename = "runNumber", skip_serializing_if = "Option::is_none")]
    pub run_number: Option<i64>,
    /// Set once the run's block was seen running the agent while working.
    #[serde(rename = "hasObservedWorking")]
    pub has_observed_working: bool,
    /// When the current continuous blocked state began.
    #[serde(rename = "blockedSince", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub blocked_since: Option<DateTime<Utc>>,
    /// The blocked reminder goes out at most once per run.
    #[serde(rename = "blockedReminderSent")]
    pub blocked_reminder_sent: bool,
}

impl ScheduleActiveRun {
    pub fn id(&self) -> &str {
        &self.run_id
    }
}

#[derive(Deserialize)]
struct RawActiveRun {
    #[serde(rename = "runID")]
    run_id: String,
    #[serde(rename = "taskID")]
    task_id: String,
    #[serde(default, rename = "taskName")]
    task_name: Option<Value>,
    #[serde(default, rename = "paneID")]
    pane_id: Option<Value>,
    #[serde(default, rename = "messageID")]
    message_id: Option<Value>,
    #[serde(rename = "startedAt", with = "iso8601")]
    started_at: DateTime<Utc>,
    #[serde(default, rename = "dispatchedAt")]
    dispatched_at: Option<Value>,
    #[serde(default, rename = "scheduledFor")]
    scheduled_for: Option<Value>,
    #[serde(default, rename = "triggerKind")]
    trigger_kind: Option<Value>,
    #[serde(default, rename = "runNumber")]
    run_number: Option<Value>,
    #[serde(default, rename = "hasObservedWorking")]
    has_observed_working: Option<Value>,
    #[serde(default, rename = "blockedSince")]
    blocked_since: Option<Value>,
    #[serde(default, rename = "blockedReminderSent")]
    blocked_reminder_sent: Option<Value>,
}

impl From<RawActiveRun> for ScheduleActiveRun {
    fn from(raw: RawActiveRun) -> Self {
        Self {
            run_id: raw.run_id,
            task_id: raw.task_id,
            task_name: lossy(raw.task_name).unwrap_or_default(),
            pane_id: lossy(raw.pane_id),
            message_id: lossy(raw.message_id),
            started_at: raw.started_at,
            dispatched_at: lossy_date(raw.dispatched_at),
            scheduled_for: lossy_date(raw.scheduled_for),
            trigger_kind: lossy(raw.trigger_kind).unwrap_or_default(),
            run_number: lossy_int(raw.run_number),
            has_observed_working: lossy(raw.has_observed_working).unwrap_or(false),
            blocked_since: lossy_date(raw.blocked_since),
            blocked_reminder_sent: lossy(raw.blocked_reminder_sent).unwrap_or(false),
        }
    }
}

// MARK: - Settled Tab

/// `FeishuScheduleSettledTab`: a tab the scheduler created whose run has settled, now a
/// candidate for idle auto-close (`feishu-schedule-settled-tabs.json`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "RawSettledTab")]
pub struct ScheduleSettledTab {
    #[serde(rename = "runID")]
    pub run_id: String,
    #[serde(rename = "taskID")]
    pub task_id: String,
    /// The run's Feishu topic root, if any; with `task_id` it survives restarts.
    #[serde(rename = "rootMessageID", skip_serializing_if = "Option::is_none")]
    pub root_message_id: Option<String>,
    #[serde(rename = "paneID")]
    pub pane_id: String,
    pub outcome: RunOutcome,
    #[serde(rename = "settledAt", with = "iso8601")]
    pub settled_at: DateTime<Utc>,
    /// Last qualifying activity (the persisted baseline for idle-close).
    #[serde(rename = "lastActivityAt", with = "iso8601")]
    pub last_activity_at: DateTime<Utc>,
    /// When the pane was first seen missing; such entries are pruned after the expiry window.
    #[serde(rename = "missingSince", with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub missing_since: Option<DateTime<Utc>>,
}

fn trimmed_non_empty(raw: Option<String>) -> Option<String> {
    raw.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

impl ScheduleSettledTab {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        run_id: impl Into<String>,
        task_id: impl Into<String>,
        root_message_id: Option<String>,
        pane_id: impl Into<String>,
        outcome: RunOutcome,
        settled_at: DateTime<Utc>,
        last_activity_at: Option<DateTime<Utc>>,
        missing_since: Option<DateTime<Utc>>,
    ) -> Self {
        Self {
            run_id: run_id.into(),
            task_id: task_id.into(),
            root_message_id: trimmed_non_empty(root_message_id),
            pane_id: pane_id.into(),
            outcome,
            settled_at,
            last_activity_at: last_activity_at.unwrap_or(settled_at),
            missing_since,
        }
    }

    pub fn id(&self) -> &str {
        &self.run_id
    }
}

#[derive(Deserialize)]
struct RawSettledTab {
    #[serde(rename = "runID")]
    run_id: String,
    #[serde(rename = "taskID")]
    task_id: String,
    #[serde(default, rename = "rootMessageID")]
    root_message_id: Option<Value>,
    #[serde(rename = "paneID")]
    pane_id: String,
    #[serde(default)]
    outcome: Option<Value>,
    #[serde(rename = "settledAt", with = "iso8601")]
    settled_at: DateTime<Utc>,
    #[serde(default, rename = "lastActivityAt")]
    last_activity_at: Option<Value>,
    #[serde(default, rename = "missingSince")]
    missing_since: Option<Value>,
}

impl TryFrom<RawSettledTab> for ScheduleSettledTab {
    type Error = String;

    fn try_from(raw: RawSettledTab) -> Result<Self, String> {
        if raw.pane_id.trim().is_empty() {
            return Err("settled tab without a pane".into());
        }
        Ok(Self::new(
            raw.run_id,
            raw.task_id,
            lossy(raw.root_message_id),
            raw.pane_id,
            lossy(raw.outcome).unwrap_or(RunOutcome::Completed),
            raw.settled_at,
            lossy_date(raw.last_activity_at),
            lossy_date(raw.missing_since),
        ))
    }
}

/// `FeishuScheduleLiveBoundPane`: a live block and its topic, scanned to reclaim settled tabs
/// after a restart.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ScheduleLiveBoundPane {
    pub pane_id: String,
    pub scheduled_task_id: Option<String>,
    pub root_message_id: String,
    pub all_root_message_ids: Vec<String>,
    pub restored_from_pane_id: Option<String>,
}

// MARK: - Probe & Alerts

/// `FeishuAgentActivityState`: what a topic's agent is doing, as its cards show it too.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentActivityState {
    Idle,
    Working,
    Blocked,
    Done,
    Error,
    Exited,
}

impl AgentActivityState {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::Working => "working",
            Self::Blocked => "blocked",
            Self::Done => "done",
            Self::Error => "error",
            Self::Exited => "exited",
        }
    }

    pub fn text_tag_color(self) -> &'static str {
        match self {
            Self::Working => "blue",
            Self::Blocked => "orange",
            Self::Done => "green",
            Self::Error => "red",
            Self::Idle | Self::Exited => "neutral",
        }
    }

    pub fn badge_emoji(self) -> &'static str {
        match self {
            Self::Working => "⚡",
            Self::Blocked => "⏳",
            Self::Done => "✅",
            Self::Error => "⚠️",
            Self::Idle => "💤",
            Self::Exited => "⏹",
        }
    }

    pub fn label(self) -> String {
        fugue_conversations::i18n::l(match self {
            Self::Working => "Working",
            Self::Blocked => "Waiting for you",
            Self::Done => "Done",
            Self::Error => "Failed",
            Self::Idle => "Idle",
            Self::Exited => "Exited",
        })
    }
}

/// `FeishuSchedulePaneActivityProbeResult`: what the engine sees of a run's block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaneActivityProbeResult {
    /// The block is live, but no agent (process or hook status) has been seen in it yet.
    AwaitingAgent,
    /// The block is live and bound (or a silent run) with an observed agent state.
    Activity(AgentActivityState),
    /// Its agent has worked and stopped, though no look may have seen it at work.
    Finished,
    /// The block is closed, exited, missing, or no longer bound.
    Unavailable { reason: String },
}

/// `FeishuScheduleFailureAlertContext`.
#[derive(Debug, Clone, PartialEq)]
pub struct ScheduleFailureAlertContext {
    pub task: ScheduledTask,
    pub consecutive_failures: i64,
    pub threshold: i64,
    pub recent_failures: Vec<ScheduleRunRecord>,
}

/// `FeishuScheduleBlockedReminderContext`. `blocked_duration` in seconds.
#[derive(Debug, Clone, PartialEq)]
pub struct ScheduleBlockedReminderContext {
    pub task: ScheduledTask,
    pub active_run: ScheduleActiveRun,
    pub blocked_duration: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CalendarAlertKind {
    ExpiringSoon,
    OutOfCoverage,
}

impl CalendarAlertKind {
    pub fn raw(self) -> &'static str {
        match self {
            Self::ExpiringSoon => "expiring_soon",
            Self::OutOfCoverage => "out_of_coverage",
        }
    }
}

/// `FeishuScheduleCalendarAlertContext`.
#[derive(Debug, Clone, PartialEq)]
pub struct ScheduleCalendarAlertContext {
    pub kind: CalendarAlertKind,
    pub calendar_id: String,
    pub calendar_display_name: String,
    pub coverage_end: Option<String>,
    pub days_remaining: Option<i64>,
    pub affected_tasks: Vec<ScheduledTask>,
    pub out_of_coverage_date: Option<String>,
    pub auto_update_enabled: bool,
    pub calendar_source: Option<CalendarSourceKind>,
}

/// `FeishuScheduleMissedAlertItem`.
#[derive(Debug, Clone, PartialEq)]
pub struct ScheduleMissedAlertItem {
    pub run_id: String,
    pub task: ScheduledTask,
    pub scheduled_for: DateTime<Utc>,
    pub next_run_at: Option<DateTime<Utc>>,
    pub recorded_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MissedAlertSource {
    Tick,
    StartupReconciliation,
}

impl MissedAlertSource {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Tick => "tick",
            Self::StartupReconciliation => "startup_reconciliation",
        }
    }
}

/// `FeishuScheduleMissedAlertContext`.
#[derive(Debug, Clone, PartialEq)]
pub struct ScheduleMissedAlertContext {
    pub source: MissedAlertSource,
    pub items: Vec<ScheduleMissedAlertItem>,
    pub destination_key: String,
}

/// `FeishuScheduleTaskCalendarStatus`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScheduleTaskCalendarStatus {
    pub calendar_id: String,
    pub is_expired: bool,
    pub coverage_end: Option<String>,
    pub reason: Option<super::types::CalendarReason>,
    pub summary: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{CalendarReason, CalendarStatus};
    use chrono::TimeZone;

    fn shanghai(y: i32, mo: u32, d: u32, h: u32, mi: u32) -> DateTime<Utc> {
        chrono::FixedOffset::east_opt(8 * 3600)
            .unwrap()
            .with_ymd_and_hms(y, mo, d, h, mi, 0)
            .unwrap()
            .with_timezone(&Utc)
    }

    fn utc(y: i32, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(y, mo, d, h, mi, s).unwrap()
    }

    fn decode_tasks(raw: &str) -> Vec<ScheduledTask> {
        serde_json::from_str(raw).unwrap()
    }

    // FeishuScheduleTests.testLegacyScheduleJSONDecodingAndTargetChatIDMigration
    #[test]
    fn legacy_schedule_json_decoding_and_target_chat_id_migration() {
        let tasks = decode_tasks(
            r#"[
          {"agent":"claude","calendarDayType":"workday","calendarID":"cn","createdAt":"2026-11-01T01:00:00Z",
           "deliveryMode":"launchAgent","id":"legacy-group-task","name":"Group Digest","prompt":"Summarize group",
           "state":"active","targetChatID":"oc_dedicated_group_42",
           "trigger":{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Shanghai"}},
           "updatedAt":"2026-11-01T01:00:00Z","workingDirectory":"~"},
          {"agent":"codex","calendarDayType":"workday","createdAt":"2026-11-01T01:00:00Z","deliveryMode":"notifyOnly",
           "id":"legacy-ou-task","name":"Owner Reminder","prompt":"Ping owner","state":"paused",
           "targetChatID":"ou_owner_abc123","trigger":{"interval":{"minutes":60}},
           "updatedAt":"2026-11-01T01:00:00Z","workingDirectory":"/tmp"},
          {"id":"legacy-minimal-task","name":"Minimal","prompt":"Minimal check","trigger":{"interval":{"minutes":30}}}
        ]"#,
        );
        assert_eq!(tasks.len(), 3);
        let group = &tasks[0];
        assert_eq!(group.target, ScheduleTarget::Group("oc_dedicated_group_42".into()));
        assert_eq!(group.target_chat_id(), Some("oc_dedicated_group_42"));
        assert_eq!(group.calendar_id.as_deref(), Some("cn"));
        assert!(group.title_template.is_none() && group.precondition.is_none());
        assert!(!group.silent);
        assert!(group.tab_idle_close_hours.is_none());
        let ou = &tasks[1];
        assert_eq!(ou.target, ScheduleTarget::Inherit);
        assert_eq!(ou.target_chat_id(), None);
        assert_eq!(ou.state, TaskState::Paused);
        assert_eq!(ou.delivery_mode, DeliveryMode::NotifyOnly);
        assert_eq!(ou.agent, LauncherAgent::Codex);
        let minimal = &tasks[2];
        assert_eq!(minimal.target, ScheduleTarget::Inherit);
        assert_eq!(minimal.state, TaskState::Active);
        assert_eq!(minimal.agent, LauncherAgent::Claude);
        assert_eq!(minimal.working_directory, "~");
        assert!(!minimal.silent);
        assert!(minimal.missed_alert);
        assert_eq!(minimal.updated_at, minimal.created_at);
    }

    // FeishuScheduleTests.testNewScheduleTaskFieldsAndPreferencesRoundTripAndLegacyPreferences (task part)
    #[test]
    fn new_schedule_task_fields_round_trip_and_json_object() {
        let fixed = shanghai(2026, 12, 1, 8, 0);
        let mut original = ScheduledTask::new(
            "roundtrip-1",
            "AI News",
            ScheduleTrigger::Cron { expression: "30 8 * * *".into(), time_zone_id: Some("Asia/Shanghai".into()) },
            "Fetch daily AI news",
        );
        original.calendar_id = Some("cn".into());
        original.model = Some("claude-sonnet-4-6".into());
        original.effort = Some("high".into());
        original.working_directory = "~/projects".into();
        original.target = ScheduleTarget::Group("oc_news_room".into());
        original.title_template = Some("📰 {{name}} {{date:-1d|M月d日}} ({{weekday}})".into());
        original.precondition = Some(SchedulePrecondition::new("#!/bin/sh\ntest -f /tmp/ready\n", false));
        original.silent = true;
        original.tab_idle_close_hours = Some(0.0);
        original.created_at = fixed;
        original.updated_at = fixed;

        let data = serde_json::to_string(&original).unwrap();
        let decoded: ScheduledTask = serde_json::from_str(&data).unwrap();
        assert_eq!(decoded, original);

        let json = decoded.json_object("30 8 * * * (Asia/Shanghai)", "Asia/Shanghai");
        assert_eq!(json["target"], "oc_news_room");
        assert_eq!(json["title_template"], "📰 {{name}} {{date:-1d|M月d日}} ({{weekday}})");
        assert_eq!(json["silent"], true);
        assert_eq!(json["tab_idle_close_hours"].as_f64(), Some(0.0));
        assert_eq!(json["precondition"]["script"], "#!/bin/sh\ntest -f /tmp/ready\n");
        assert_eq!(json["precondition"]["enabled"], false);
        assert_eq!(json["target_chat_id"], "oc_news_room");
        assert_eq!(json["calendar"], "cn");
        assert_eq!(json["time_zone"], "Asia/Shanghai");
        assert_eq!(json["trigger_kind"], "cron");
        assert_eq!(json["created_at"], "2026-12-01T00:00:00Z");
        assert_eq!(json["stats"]["consecutive_failures"], 0);
    }

    // FeishuScheduleMissedAlertTests.testLegacySchedulesJSONWithoutMissedAlertDecodesAsTrueAndRoundTripsFalse
    #[test]
    fn legacy_schedules_json_without_missed_alert_decodes_as_true_and_round_trips_false() {
        let mut tasks = decode_tasks(
            r#"[{"id":"legacy-task-1","name":"Legacy Daily","state":"active",
            "trigger":{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Shanghai"}},
            "calendarDayType":"workday","agent":"claude","workingDirectory":"~","prompt":"Check inbox",
            "target":"inherit","deliveryMode":"launchAgent","silent":false,
            "createdAt":"2026-11-01T09:00:00Z","updatedAt":"2026-11-01T09:00:00Z"}]"#,
        );
        assert!(tasks[0].missed_alert);
        tasks[0].missed_alert = false;
        let raw = serde_json::to_value(&tasks).unwrap();
        assert_eq!(raw[0]["missedAlert"], false);
        let reloaded: Vec<ScheduledTask> = serde_json::from_value(raw.clone()).unwrap();
        assert!(!reloaded[0].missed_alert);
        let mut stripped = raw;
        stripped[0].as_object_mut().unwrap().remove("missedAlert");
        let again: Vec<ScheduledTask> = serde_json::from_value(stripped).unwrap();
        assert!(again[0].missed_alert);
    }

    /// Tasks saved for an agent Fugue once started (OpenCode): the file still reads, and no other
    /// agent runs the prompt until the user picks one and resumes the task.
    #[test]
    fn a_task_for_an_agent_no_longer_supported_is_kept_and_paused() {
        let task = |id: &str, state: &str, agent: &str| {
            format!(
                r#"{{"id":"{id}","name":"N","state":"{state}","trigger":{{"interval":{{"minutes":30}}}},"agent":"{agent}",
                "agentCommand":"team-agent","model":"vendor/m","effort":"high","prompt":"p"}}"#
            )
        };
        let raw = [task("a", "active", "opencode"), task("b", "completed", "opencode"), task("c", "active", "codex")].join(",");
        let tasks = decode_tasks(&format!("[{raw}]"));
        assert_eq!(tasks.iter().map(|t| t.state).collect::<Vec<_>>(), [TaskState::Paused, TaskState::Completed, TaskState::Active]);
        assert_eq!((tasks[0].agent, &tasks[0].model, &tasks[0].effort), (LauncherAgent::Claude, &None, &None));
        assert_eq!(tasks[0].agent_command, None, "that agent's command, never typed as Claude Code's");
        assert_eq!((tasks[0].id.as_str(), tasks[0].prompt.as_str()), ("a", "p"));
        assert_eq!((tasks[2].agent, tasks[2].model.as_deref(), tasks[2].effort.as_deref()), (LauncherAgent::Codex, Some("vendor/m"), Some("high")));
        assert_eq!(tasks[2].agent_command.as_deref(), Some("team-agent"));
    }

    // FeishuScheduleLifecycleTests.testLegacyRunsJSONAndUnknownFutureOutcomeDecodeWithoutFailingFile
    #[test]
    fn legacy_runs_json_and_unknown_future_outcome_decode_without_failing_file() {
        let tasks = decode_tasks(
            r#"[{"id":"legacy-task-1","name":"Legacy Task","prompt":"Check",
            "trigger":{"interval":{"minutes":30}},"lastRunOutcome":"some_future_outcome_v9"}]"#,
        );
        assert_eq!(tasks[0].stats, ScheduleStats::default());
        assert_eq!(tasks[0].last_run_outcome, Some(RunOutcome::Failed));

        let runs_json: Value = serde_json::from_str(
            r#"[
          {"detail":"Old dispatched run","finishedAt":"2026-11-01T01:05:00Z","id":"run-legacy-1","outcome":"dispatched",
           "startedAt":"2026-11-01T01:00:00Z","taskID":"legacy-task-1","taskName":"Legacy Task","triggerKind":"scheduled"},
          {"detail":"From newer Fugue version","finishedAt":"2026-11-02T01:05:00Z","id":"run-future-2",
           "outcome":"cancelled_by_future_version","startedAt":"2026-11-02T01:00:00Z","taskID":"legacy-task-1",
           "taskName":"Legacy Task","triggerKind":"manual"},
          {"completedAt":"2026-11-03T01:10:00Z","detail":"Completed run","finishedAt":"2026-11-03T01:10:00Z",
           "id":"run-new-3","outcome":"completed","runNumber":7,"scheduledFor":"2026-11-03T01:00:00Z",
           "startedAt":"2026-11-03T01:00:05Z","taskID":"legacy-task-1","taskName":"Legacy Task","triggerKind":"scheduled"}
        ]"#,
        )
        .unwrap();
        let runs: Vec<ScheduleRunRecord> = decode_lossy_array(&runs_json).unwrap();
        assert_eq!(runs.len(), 3);
        assert_eq!(runs[0].outcome, RunOutcome::Dispatched);
        assert!(runs[0].scheduled_for.is_none() && runs[0].completed_at.is_none() && runs[0].run_number.is_none());
        assert_eq!(runs[1].outcome, RunOutcome::Failed);
        assert_eq!(runs[1].trigger_kind, TriggerKind::Manual);
        assert_eq!(runs[2].outcome, RunOutcome::Completed);
        assert_eq!(runs[2].run_number, Some(7));
        assert!(runs[2].scheduled_for.is_some() && runs[2].completed_at.is_some());
    }

    // FeishuScheduleLaunchReliabilityTests.testLegacyActiveRunsJSONWithoutDispatchedAtDecodesCleanly (decoding part)
    #[test]
    fn legacy_active_runs_json_without_dispatched_at_decodes_cleanly() {
        let raw: Value = serde_json::from_str(
            r#"[{"runID":"run-legacy-active-1","taskID":"task-legacy-1","taskName":"Legacy Active",
            "paneID":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","startedAt":"2027-01-17T04:00:00Z",
            "triggerKind":"scheduled","hasObservedWorking":false}]"#,
        )
        .unwrap();
        let runs: Vec<ScheduleActiveRun> = decode_lossy_array(&raw).unwrap();
        assert_eq!(runs.len(), 1);
        assert_eq!(runs[0].run_id, "run-legacy-active-1");
        assert!(runs[0].dispatched_at.is_none());
        assert!(!runs[0].has_observed_working);
        assert!(!runs[0].blocked_reminder_sent);
        assert_eq!(runs[0].pane_id.as_deref(), Some("E621E1F8-C36C-495A-93FC-0C247A3E6E5F"));
    }

    // FeishuSchedulePreconditionSilentCleanupTests.testLegacyJSONDecodingAndChineseLocalizationForP3bStrings
    #[test]
    fn legacy_json_decoding_and_chinese_localization_for_p3b_strings() {
        let tasks = decode_tasks(
            r#"[{"id":"legacy-p3b-1","name":"Old Task","prompt":"Check logs","trigger":{"interval":{"minutes":60}}}]"#,
        );
        assert!(tasks[0].precondition.is_none());
        assert!(!tasks[0].silent);
        assert!(tasks[0].tab_idle_close_hours.is_none());
        assert_eq!(tasks[0].stats, ScheduleStats::default());
        let runs: Vec<ScheduleRunRecord> = decode_lossy_array(
            &serde_json::from_str::<Value>(
                r#"[{"detail":"skip: already ran","finishedAt":"2026-11-30T08:00:00Z","id":"run-precond-1",
                "outcome":"skipped_precondition","startedAt":"2026-11-30T08:00:00Z","taskID":"legacy-p3b-1",
                "taskName":"Old Task","triggerKind":"scheduled"}]"#,
            )
            .unwrap(),
        )
        .unwrap();
        assert_eq!(runs[0].outcome, RunOutcome::SkippedPrecondition);
        assert_eq!(runs[0].detail, "skip: already ran");

        use fugue_conversations::i18n::{l_in, lf_in, Arg, Language};
        let zh = Language::SimplifiedChinese;
        assert_ne!(l_in(zh, "Precondition returned empty output."), "Precondition returned empty output.");
        assert!(lf_in(zh, "Precondition exited with status %d.", &[Arg::from(2)]).contains('2'));
        assert!(lf_in(zh, "Started %@ silently in %@", &[Arg::from("Claude Code"), Arg::from("WS")]).contains("静默"));
    }

    // FeishuScheduleTimeZoneTests.testPreferencesAndLegacyScheduleJSONBackwardCompatibility (task decoding part)
    #[test]
    fn legacy_schedule_json_backward_compatibility_for_triggers() {
        let tasks = decode_tasks(
            r#"[
          {"id":"legacy-cron-no-tz","name":"Legacy Cron","trigger":{"cron":{"expression":"0 9 * * *"}},"prompt":"morning check"},
          {"id":"legacy-interval-1","name":"Legacy Interval","trigger":{"interval":{"minutes":30}},"prompt":"ping"},
          {"id":"legacy-once-1","name":"Legacy Once","trigger":{"once":{"at":"2026-12-15T01:00:00Z"}},"prompt":"remind"}
        ]"#,
        );
        assert_eq!(tasks.len(), 3);
        assert_eq!(tasks[0].trigger, ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: None });
        assert!(tasks[2].is_once());
        assert_eq!(tasks[1].trigger_kind_label(), "interval");
    }

    #[test]
    fn a_task_without_its_required_keys_does_not_decode() {
        assert!(serde_json::from_str::<ScheduledTask>(r#"{"id":"x","name":"y","trigger":{"interval":{"minutes":5}}}"#).is_err());
        assert!(serde_json::from_str::<ScheduledTask>(r#"{"id":"x","name":"y","prompt":"p"}"#).is_err());
        // A negative or non-finite idle-close override is dropped, as the app drops it.
        let t: ScheduledTask = serde_json::from_str(
            r#"{"id":"x","name":"y","prompt":"p","trigger":{"interval":{"minutes":5}},"tabIdleCloseHours":-1}"#,
        )
        .unwrap();
        assert!(t.tab_idle_close_hours.is_none());
    }

    #[test]
    fn stats_read_leniently_and_write_the_apps_keys() {
        let stats: ScheduleStats = serde_json::from_str(
            r#"{"dispatched":3,"completed":"x","failed":-2,"consecutiveFailures":2.0,"lastMissedAt":"2026-12-01T00:00:00Z","failureAlertSentAt":"bad"}"#,
        )
        .unwrap();
        assert_eq!(stats.dispatched, 3);
        assert_eq!(stats.completed, 0);
        assert_eq!(stats.failed, 0);
        assert_eq!(stats.consecutive_failures, 2);
        assert_eq!(stats.last_missed_at, Some(utc(2026, 12, 1, 0, 0, 0)));
        assert!(stats.failure_alert_sent_at.is_none());
        let out = serde_json::to_value(&stats).unwrap();
        assert_eq!(out["consecutiveFailures"], 2);
        assert_eq!(out["lastMissedAt"], "2026-12-01T00:00:00Z");
        assert!(out.get("failureAlertSentAt").is_none());
        assert_eq!(stats.json_object()["last_missed_at"], "2026-12-01T00:00:00Z");
    }

    #[test]
    fn outcomes_classify_as_the_app_does() {
        let failures: Vec<_> = RunOutcome::ALL.into_iter().filter(|o| o.is_failure()).collect();
        assert_eq!(failures, vec![RunOutcome::Failed, RunOutcome::TimedOut, RunOutcome::Interrupted]);
        let skipped: Vec<_> = RunOutcome::ALL.into_iter().filter(|o| o.is_skipped()).collect();
        assert_eq!(skipped, vec![RunOutcome::SkippedCalendar, RunOutcome::SkippedPrecondition, RunOutcome::SkippedOverlap]);
        let eligible: Vec<_> = RunOutcome::ALL.into_iter().filter(|o| o.is_tab_cleanup_eligible()).collect();
        assert_eq!(
            eligible,
            vec![RunOutcome::Completed, RunOutcome::Failed, RunOutcome::TimedOut, RunOutcome::Interrupted]
        );
        for o in RunOutcome::ALL {
            assert_eq!(serde_json::from_value::<RunOutcome>(serde_json::to_value(o).unwrap()).unwrap(), o);
        }
        assert_eq!(serde_json::to_value(RunOutcome::TimedOut).unwrap(), "timed_out");
    }

    /// Every persisted type, as the app's JSONEncoder (`.iso8601`, sorted keys) writes it, reads
    /// and writes back the same keys.
    #[test]
    fn app_written_json_round_trips_for_every_persisted_type() {
        let task_json = r#"{"agent":"antigravity","calendarDayType":"restday","calendarID":"cn","createdAt":"2026-11-01T01:00:00Z","deliveryMode":"launchAgent","effort":"high","id":"t1","lastRunAt":"2026-12-01T01:00:00Z","lastRunOutcome":"timed_out","lastRunSummary":"Too long","missedAlert":false,"model":"gemini","name":"N","nextRunAt":"2026-12-02T01:00:00Z","precondition":{"enabled":true,"script":"echo 1"},"prompt":"P","silent":true,"state":"paused","stats":{"calendarOutOfCoverageAlertSentAt":"2026-12-01T02:00:00Z","completed":1,"consecutiveFailures":1,"dispatched":2,"failed":1,"failureAlertSentAt":"2026-12-01T03:00:00Z","lastMissedAt":"2026-12-01T04:00:00Z","missed":1,"skipped":0},"tabIdleCloseHours":6.5,"target":"direct","titleTemplate":"{{name}}","trigger":{"once":{"at":"2026-12-15T01:00:00Z"}},"updatedAt":"2026-11-02T01:00:00Z","workingDirectory":"/tmp"}"#;
        let task: ScheduledTask = serde_json::from_str(task_json).unwrap();
        assert_eq!(task.agent, LauncherAgent::Antigravity);
        assert_eq!(task.calendar_day_type, CalendarDayType::Restday);
        assert_eq!(task.last_run_outcome, Some(RunOutcome::TimedOut));
        assert_eq!(task.stats.dispatched, 2);
        assert_eq!(serde_json::to_value(&task).unwrap(), serde_json::from_str::<Value>(task_json).unwrap());

        let run_json = r#"{"calendarCheck":{"calendar":"cn","dayType":"workday","matches":false,"reason":"rest_date","status":"rest","date":"2026-10-01"},"completedAt":"2026-12-01T01:10:00Z","detail":"d","finishedAt":"2026-12-01T01:10:00Z","id":"r1","messageID":"om_1","outcome":"skipped_calendar","paneID":"block:ABC","runNumber":3,"scheduledFor":"2026-12-01T01:00:00Z","startedAt":"2026-12-01T01:00:00Z","taskID":"t1","taskName":"N","triggerKind":"scheduled"}"#;
        let run: ScheduleRunRecord = serde_json::from_str(run_json).unwrap();
        assert_eq!(run.calendar_check.as_ref().unwrap().status, CalendarStatus::Rest);
        assert_eq!(run.calendar_check.as_ref().unwrap().reason, CalendarReason::RestDate);
        assert_eq!(serde_json::to_value(&run).unwrap(), serde_json::from_str::<Value>(run_json).unwrap());
        let shown = run.json_object();
        assert_eq!(shown["block_id"], "block:ABC");
        assert_eq!(shown["calendar_check"]["matches"], false);
        assert_eq!(shown["run_number"], 3);

        let active_json = r#"{"blockedReminderSent":true,"blockedSince":"2026-12-01T01:20:00Z","dispatchedAt":"2026-12-01T01:00:05Z","hasObservedWorking":true,"messageID":"om_root","paneID":"block:ABC","runID":"r1","runNumber":3,"scheduledFor":"2026-12-01T01:00:00Z","startedAt":"2026-12-01T01:00:00Z","taskID":"t1","taskName":"N","triggerKind":"manual"}"#;
        let active: ScheduleActiveRun = serde_json::from_str(active_json).unwrap();
        assert_eq!(active.trigger_kind, TriggerKind::Manual);
        assert_eq!(serde_json::to_value(&active).unwrap(), serde_json::from_str::<Value>(active_json).unwrap());

        let settled_json = r#"{"lastActivityAt":"2026-12-01T08:15:00Z","missingSince":"2026-12-01T09:00:00Z","outcome":"interrupted","paneID":"block:ABC","rootMessageID":"om_root_a","runID":"run-a","settledAt":"2026-12-01T08:00:00Z","taskID":"task-a"}"#;
        let settled: ScheduleSettledTab = serde_json::from_str(settled_json).unwrap();
        assert_eq!(settled.outcome, RunOutcome::Interrupted);
        assert_eq!(serde_json::to_value(&settled).unwrap(), serde_json::from_str::<Value>(settled_json).unwrap());
    }

    #[test]
    fn a_swift_uuid_pane_shows_as_a_lower_case_block_id() {
        let mut run = ScheduleRunRecord::new("t", "n", utc(2026, 1, 1, 0, 0, 0), utc(2026, 1, 1, 0, 0, 0), TriggerKind::Manual, RunOutcome::Completed);
        run.pane_id = Some("E621E1F8-C36C-495A-93FC-0C247A3E6E5F".into());
        assert_eq!(run.json_object()["block_id"], "block:e621e1f8-c36c-495a-93fc-0c247a3e6e5f");
        assert_eq!(run.id, run.id.to_lowercase());
    }

    #[test]
    fn patches_know_when_they_are_empty() {
        assert!(ScheduledTaskPatch::default().is_empty());
        let patch = ScheduledTaskPatch { missed_alert: Some(false), ..Default::default() };
        assert!(!patch.is_empty());
    }
}
