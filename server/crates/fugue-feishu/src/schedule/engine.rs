//! The scheduler itself: a port of the Mac app's `FeishuScheduleEngine` (the second half of
//! `FeishuScheduleStore.swift`). It keeps the tasks' next runs, fires due tasks through its
//! host (`ScheduleHost::dispatch`), follows the runs it started until they settle (probing their
//! blocks), records missed, skipped and overlapping occurrences, sends failure, blocked,
//! missed and calendar alerts, refreshes the holiday calendars and closes the idle tabs of
//! finished runs.
//!
//! The Swift engine ran on the main actor: an `await` (a dispatch, an alert) let other calls in
//! between. Here the store and the engine's own state sit behind mutexes that are never held
//! across an `.await`, which keeps the same interleaving (the in-flight guard included).

use super::calendar::{self, CHINA_CALENDAR_ID};
use super::calendar_update::{AutoUpdateStatus, WorkCalendarState, WorkCalendarUpdater};
use super::cron::{TriggerValidationError, DEFAULT_MAX_CANDIDATES};
use super::host::{DispatchRequest, DispatchResult, ScheduleHost};
use super::model::{
    AgentActivityState, CalendarAlertKind, DeliveryMode, MissedAlertSource, OptionalDoublePatch,
    PaneActivityProbeResult, PreconditionPatch, RunOutcome, ScheduleActiveRun, ScheduleBlockedReminderContext,
    ScheduleCalendarAlertContext, ScheduleFailureAlertContext, ScheduleMissedAlertContext, ScheduleMissedAlertItem,
    ScheduleRunRecord, ScheduleSettledTab, ScheduleTaskCalendarStatus, ScheduledTask, ScheduledTaskPatch,
    SchedulePrecondition, TaskState, TriggerKind,
};
use super::precondition::{PreconditionOptions, PreconditionResult};
use super::store::{AppScheduleFiles, ImportOutcome, ScheduleStore};
use super::tab_cleanup::{self, TabCleanupInput, DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL};
use super::timezone;
use super::title;
use super::types::{CalendarCheck, CalendarDayType, CalendarReason, CalendarStatus, LauncherAgent, ScheduleTarget};
use chrono::{DateTime, Duration, Utc};
use fugue_conversations::agent_command::{self, AgentCommandError};
use parking_lot::Mutex;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Weak};
use tokio::task::JoinHandle;
use tracing::warn;

pub const MAX_PROMPT_BYTES: usize = 256 * 1024;
pub const MAX_PERSISTED_SETTLED_TABS: usize = 256;
pub const MAX_MISSED_ALERT_SEND_ATTEMPTS: u32 = 3;
pub const CALENDAR_EXPIRY_WARNING_DAYS: i64 = 30;
pub const CALENDAR_EXPIRY_DAILY_THRESHOLD_DAYS: i64 = 7;
/// The prompt prefix of a silent run (`FeishuScheduleEngine.silentPromptPrefix`, the same words).
/// English whatever the UI language (user decision 2026-12-19); it was Chinese before
/// (本次为静默执行：…), and nothing reads it back.
pub const SILENT_PROMPT_PREFIX: &str =
    "This is a silent run: do not send progress messages. Use `fugue feishu send` to send a message only when the notification condition stated in the task is met.";

/// The prompt a run of `task` starts its agent with (`effectiveLaunchPrompt(for:)`).
pub fn effective_launch_prompt(task: &ScheduledTask) -> String {
    if task.silent {
        format!("{SILENT_PROMPT_PREFIX}\n\n{}", task.prompt)
    } else {
        task.prompt.clone()
    }
}

/// The engine's tunables, with the Swift defaults (tests shorten them).
#[derive(Debug, Clone)]
pub struct EngineConfig {
    pub tick_interval: std::time::Duration,
    /// Minimum seconds between writes caused only by settled tabs' `lastActivityAt`.
    pub settled_tabs_activity_persist_interval: f64,
    /// Seconds a settled tab whose block is gone is kept before it is pruned.
    pub missing_settled_tab_expiry_interval: f64,
    /// Seconds after a restore during which output is not activity.
    pub restored_pane_output_grace_interval: f64,
    /// Seconds a run must stay blocked before the one-time reminder.
    pub blocked_reminder_threshold: f64,
    /// Seconds after dispatch a run may wait for its agent before it fails.
    pub agent_startup_timeout: f64,
    pub calendar_expiry_weekly_cooldown: f64,
    pub calendar_expiry_daily_cooldown: f64,
    pub calendar_expiry_evaluation_interval: f64,
    /// Seconds between automatic holiday calendar checks.
    pub calendar_auto_update_check_interval: f64,
    pub precondition: PreconditionOptions,
}

impl Default for EngineConfig {
    fn default() -> Self {
        Self {
            tick_interval: std::time::Duration::from_secs(15),
            settled_tabs_activity_persist_interval: 60.0,
            missing_settled_tab_expiry_interval: 24.0 * 60.0 * 60.0,
            restored_pane_output_grace_interval: DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL,
            blocked_reminder_threshold: 15.0 * 60.0,
            agent_startup_timeout: 45.0,
            calendar_expiry_weekly_cooldown: 7.0 * 24.0 * 60.0 * 60.0,
            calendar_expiry_daily_cooldown: 24.0 * 60.0 * 60.0,
            calendar_expiry_evaluation_interval: 60.0 * 60.0,
            calendar_auto_update_check_interval: super::calendar_update::CHECK_INTERVAL.as_secs_f64(),
            precondition: PreconditionOptions::default(),
        }
    }
}

/// `FeishuScheduleEngine.LocalScheduleError`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScheduleError {
    EmptyPrompt,
    PromptTooLarge { bytes: usize, max_bytes: usize },
    EmptyName,
    InvalidTimeZone(String),
    TimeZoneUnsupportedForNonCron,
    CalendarUnsupportedForOnce,
    InvalidCalendar(String),
    InvalidGroupTarget(String),
    GroupTargetRejected(String),
    InvalidDefaultTarget,
    EmptyTitleTemplate,
    EmptyPreconditionScript,
    PreconditionTooLarge { bytes: usize, max_bytes: usize },
    MissingPreconditionForToggle,
    InvalidTabIdleCloseHours,
    InvalidMaxRunHours,
    InvalidFailureAlertThreshold,
    TaskNotFound(String),
    EmptyUpdate,
    TaskInFlight(String),
    /// A trigger that does not validate (bad cron, bad zone).
    InvalidTrigger(String),
    /// A title template that does not validate.
    InvalidTitleTemplate(String),
    InvalidAgentCommand(AgentCommandError),
}

impl fmt::Display for ScheduleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        use fugue_conversations::i18n::l;
        let text = match self {
            Self::EmptyPrompt => l("Schedule prompt cannot be empty."),
            Self::PromptTooLarge { max_bytes, .. } => {
                fugue_conversations::lf!("Schedule prompt exceeds the %d KiB size limit.", (*max_bytes / 1024) as i64)
            }
            Self::EmptyName => l("Schedule name cannot be empty."),
            Self::InvalidTimeZone(tz) => {
                fugue_conversations::lf!("Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", tz)
            }
            Self::TimeZoneUnsupportedForNonCron => l("--tz can only be set on cron schedules."),
            Self::CalendarUnsupportedForOnce => l("Work calendars cannot be combined with one-shot schedules."),
            Self::InvalidCalendar(id) => fugue_conversations::lf!("Unknown or invalid work calendar: %@", id),
            Self::InvalidGroupTarget(raw) => fugue_conversations::lf!("Group target chat ID must start with oc_: %@", raw),
            Self::GroupTargetRejected(reason) => reason.clone(),
            Self::InvalidDefaultTarget => {
                l("Global default schedule target must be direct (dm) or a group chat ID (oc_…).")
            }
            Self::EmptyTitleTemplate => l("Global default title template cannot be empty."),
            Self::EmptyPreconditionScript => l("Precondition script cannot be empty."),
            Self::PreconditionTooLarge { max_bytes, .. } => {
                fugue_conversations::lf!("Precondition script exceeds the %d KiB size limit.", (*max_bytes / 1024) as i64)
            }
            Self::MissingPreconditionForToggle => {
                l("Cannot toggle precondition enabled state because this task has no precondition script.")
            }
            Self::InvalidTabIdleCloseHours => {
                l("Tab idle close hours must be a non-negative number (0 disables auto-close).")
            }
            Self::InvalidMaxRunHours => l("Max run hours must be a positive number."),
            Self::InvalidFailureAlertThreshold => {
                l("Failure alert threshold must be an integer greater than or equal to 1.")
            }
            Self::TaskNotFound(query) => fugue_conversations::lf!("No scheduled task matched '%@'.", query),
            Self::EmptyUpdate => l("Specify at least one field to update."),
            Self::TaskInFlight(name) => {
                fugue_conversations::lf!("Cannot update scheduled task '%@' while it is currently running.", name)
            }
            Self::InvalidTrigger(text) | Self::InvalidTitleTemplate(text) => text.clone(),
            Self::InvalidAgentCommand(error) => error.to_string(),
        };
        f.write_str(&text)
    }
}

impl std::error::Error for ScheduleError {}

impl From<TriggerValidationError> for ScheduleError {
    fn from(e: TriggerValidationError) -> Self {
        match e {
            TriggerValidationError::InvalidTimeZone(tz) => Self::InvalidTimeZone(tz),
            other => Self::InvalidTrigger(other.to_string()),
        }
    }
}

/// `addTask`'s parameters.
#[derive(Debug, Clone)]
pub struct NewTaskInput {
    pub name: String,
    pub trigger: super::types::ScheduleTrigger,
    pub calendar_id: Option<String>,
    pub calendar_day_type: CalendarDayType,
    pub agent: LauncherAgent,
    pub agent_command: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub working_directory: String,
    pub prompt: String,
    /// Legacy: `oc_…` is that group, `ou_…` inherits (used when `target` is None).
    pub target_chat_id: Option<String>,
    pub target: Option<ScheduleTarget>,
    pub delivery_mode: DeliveryMode,
    pub title_template: Option<String>,
    pub precondition: Option<SchedulePrecondition>,
    pub silent: bool,
    pub missed_alert: bool,
    pub tab_idle_close_hours: Option<f64>,
}

impl NewTaskInput {
    /// The Swift defaults for everything but the name, trigger and prompt.
    pub fn new(name: impl Into<String>, trigger: super::types::ScheduleTrigger, prompt: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            trigger,
            calendar_id: None,
            calendar_day_type: CalendarDayType::Workday,
            agent: LauncherAgent::Claude,
            agent_command: None,
            model: None,
            effort: None,
            working_directory: "~".into(),
            prompt: prompt.into(),
            target_chat_id: None,
            target: None,
            delivery_mode: DeliveryMode::LaunchAgent,
            title_template: None,
            precondition: None,
            silent: false,
            missed_alert: true,
            tab_idle_close_hours: None,
        }
    }
}

#[derive(Debug, Clone)]
struct PendingMissedAlert {
    id: String,
    context: ScheduleMissedAlertContext,
    attempts: u32,
    in_flight: bool,
    awaiting_next_tick_retry: bool,
}

#[derive(Default)]
struct EngineState {
    settled_tabs: Vec<ScheduleSettledTab>,
    has_pending_settled_tabs_persist: bool,
    last_settled_tabs_activity_persist_at: Option<DateTime<Utc>>,
    calendar_expiry_evaluation_count: u64,
    abandoned_missed_alert_count: u64,
    pending_missed_alerts: Vec<PendingMissedAlert>,
    missed_alert_tasks: HashMap<String, JoinHandle<()>>,
    is_started: bool,
    last_scheduled_auto_update_check_at: Option<DateTime<Utc>>,
    last_calendar_expiry_evaluation_at: Option<DateTime<Utc>>,
    dispatched_slots: HashSet<String>,
    in_flight_task_ids: HashSet<String>,
}

/// Removes a task from the in-flight set when its execution ends (the Swift `defer`).
struct InFlightGuard<'a> {
    state: &'a Mutex<EngineState>,
    task_id: String,
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.state.lock().in_flight_task_ids.remove(&self.task_id);
    }
}

struct ValidatedTaskConfiguration {
    clean_prompt: String,
    normalized_calendar_id: Option<String>,
    normalized_target: ScheduleTarget,
    normalized_title_template: Option<String>,
    normalized_precondition: Option<SchedulePrecondition>,
    tab_idle_close_hours: Option<f64>,
}

fn seconds_between(later: DateTime<Utc>, earlier: DateTime<Utc>) -> f64 {
    (later - earlier).num_milliseconds() as f64 / 1000.0
}

fn non_empty_trimmed(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim).filter(|s| !s.is_empty()).map(String::from)
}

/// `formatHours`: whole hours without a fraction.
pub fn format_hours(hours: f64) -> String {
    if hours.round() == hours && hours.abs() < 1e15 {
        format!("{}", hours as i64)
    } else {
        format!("{hours}")
    }
}

pub struct ScheduleEngine<H: ScheduleHost> {
    host: Arc<H>,
    store: Mutex<ScheduleStore>,
    state: Mutex<EngineState>,
    config: Mutex<EngineConfig>,
    calendar_local_file: Option<PathBuf>,
    calendar_auto_file: Option<PathBuf>,
    tick_task: Mutex<Option<JoinHandle<()>>>,
    weak_self: Weak<Self>,
}

impl<H: ScheduleHost> ScheduleEngine<H> {
    pub fn new(
        host: Arc<H>,
        store: ScheduleStore,
        calendar_local_file: Option<PathBuf>,
        calendar_auto_file: Option<PathBuf>,
    ) -> Arc<Self> {
        let settled = store.settled_tabs().to_vec();
        let engine = Arc::new_cyclic(|weak| Self {
            host,
            store: Mutex::new(store),
            state: Mutex::new(EngineState { settled_tabs: settled, ..Default::default() }),
            config: Mutex::new(EngineConfig::default()),
            calendar_local_file,
            calendar_auto_file,
            tick_task: Mutex::new(None),
            weak_self: weak.clone(),
        });
        let now = engine.now();
        engine.fill_missing_next_runs(now);
        engine
    }

    pub fn host(&self) -> &Arc<H> {
        &self.host
    }

    /// Direct access to the store (imports, tests): the tasks and runs as they are kept.
    pub fn with_store<R>(&self, f: impl FnOnce(&mut ScheduleStore) -> R) -> R {
        f(&mut self.store.lock())
    }

    pub fn config(&self) -> EngineConfig {
        self.config.lock().clone()
    }

    pub fn set_config(&self, config: EngineConfig) {
        *self.config.lock() = config;
    }

    pub fn calendar_local_file(&self) -> Option<&Path> {
        self.calendar_local_file.as_deref()
    }

    pub fn calendar_auto_file(&self) -> Option<&Path> {
        self.calendar_auto_file.as_deref()
    }

    fn now(&self) -> DateTime<Utc> {
        self.host.now()
    }

    // MARK: - Reads

    pub fn tasks(&self) -> Vec<ScheduledTask> {
        self.store.lock().tasks().to_vec()
    }

    pub fn runs(&self) -> Vec<ScheduleRunRecord> {
        self.store.lock().runs().to_vec()
    }

    pub fn active_runs(&self) -> Vec<ScheduleActiveRun> {
        self.store.lock().active_runs().to_vec()
    }

    pub fn settled_tabs(&self) -> Vec<ScheduleSettledTab> {
        self.state.lock().settled_tabs.clone()
    }

    /// The settled tabs as last written to the store.
    pub fn persisted_settled_tabs(&self) -> Vec<ScheduleSettledTab> {
        self.store.lock().settled_tabs().to_vec()
    }

    pub fn settled_tabs_save_count(&self) -> u64 {
        self.store.lock().settled_tabs_save_count()
    }

    pub fn calendar_expiry_evaluation_count(&self) -> u64 {
        self.state.lock().calendar_expiry_evaluation_count
    }

    pub fn abandoned_missed_alert_count(&self) -> u64 {
        self.state.lock().abandoned_missed_alert_count
    }

    pub fn pending_missed_alert_count(&self) -> usize {
        self.state.lock().pending_missed_alerts.len()
    }

    pub fn calendar_state(&self) -> WorkCalendarState {
        serde_json::from_value(self.store.lock().calendar_state().clone()).unwrap_or_default()
    }

    fn replace_calendar_state(&self, state: &WorkCalendarState) {
        if let Ok(value) = serde_json::to_value(state) {
            self.store.lock().replace_calendar_state(value);
        }
    }

    pub fn has_active_run(&self, task_id: &str) -> bool {
        self.store.lock().active_runs().iter().any(|r| r.task_id == task_id)
    }

    pub fn has_active_run_for_pane(&self, pane_id: &str) -> bool {
        self.store.lock().active_runs().iter().any(|r| r.pane_id.as_deref() == Some(pane_id))
    }

    pub fn is_started(&self) -> bool {
        self.state.lock().is_started
    }

    pub fn find_task(&self, query: &str) -> Option<ScheduledTask> {
        find_task_in(self.store.lock().tasks(), query)
    }

    fn default_tz(&self) -> Option<String> {
        self.host.settings().default_time_zone
    }

    pub fn runtime_time_zone_identifier(&self, task: &ScheduledTask) -> String {
        task.trigger
            .runtime_time_zone_identifier(self.default_tz().as_deref(), &self.host.system_time_zone())
    }

    pub fn time_zone_source(&self, task: &ScheduledTask) -> &'static str {
        task.trigger.resolved_time_zone_source(self.default_tz().as_deref())
    }

    fn resolved_default_time_zone_identifier(&self) -> String {
        self.default_tz()
            .and_then(|tz| timezone::validated_identifier(&tz))
            .unwrap_or_else(|| self.host.system_time_zone().identifier)
    }

    pub fn catch_up_grace_window(
        &self,
        trigger: &super::types::ScheduleTrigger,
        scheduled_at: DateTime<Utc>,
    ) -> Option<Duration> {
        trigger.catch_up_grace_window(scheduled_at, self.default_tz().as_deref(), &self.host.system_time_zone())
    }

    fn next_eligible(
        &self,
        trigger: &super::types::ScheduleTrigger,
        after: DateTime<Utc>,
        calendar_id: Option<&str>,
        day_type: CalendarDayType,
    ) -> (Option<DateTime<Utc>>, Option<CalendarCheck>) {
        trigger.next_eligible_run(
            after,
            calendar_id,
            day_type,
            self.calendar_local_file(),
            self.calendar_auto_file(),
            DEFAULT_MAX_CANDIDATES,
            self.default_tz().as_deref(),
            &self.host.system_time_zone(),
        )
    }

    pub fn preview(
        &self,
        task: &ScheduledTask,
        reference: Option<DateTime<Utc>>,
    ) -> (Option<DateTime<Utc>>, Option<CalendarCheck>) {
        let at = reference.unwrap_or_else(|| self.now());
        self.next_eligible(&task.trigger, at, task.calendar_id.as_deref(), task.calendar_day_type)
    }

    pub fn recent_runs(&self, task_id: Option<&str>, limit: usize) -> Vec<ScheduleRunRecord> {
        let store = self.store.lock();
        let filtered: Vec<ScheduleRunRecord> = match non_empty_trimmed(task_id) {
            Some(raw) => {
                let needle = raw.to_lowercase();
                let resolved = find_task_in(store.tasks(), &raw).map(|t| t.id.to_lowercase());
                store
                    .runs()
                    .iter()
                    .filter(|run| {
                        let run_task = run.task_id.to_lowercase();
                        if resolved.as_deref() == Some(run_task.as_str()) {
                            return true;
                        }
                        if run_task == needle || run_task.starts_with(&needle) {
                            return true;
                        }
                        let name = run.task_name.to_lowercase();
                        name == needle || name.contains(&needle)
                    })
                    .cloned()
                    .collect()
            }
            None => store.runs().to_vec(),
        };
        let cap = limit.clamp(1, ScheduleStore::MAX_PERSISTED_RUNS);
        filtered.into_iter().take(cap).collect()
    }

    /// The 1-based number of `task_id`'s next dispatched run.
    pub fn next_dispatched_run_number(&self, task_id: &str) -> i64 {
        self.store
            .lock()
            .tasks()
            .iter()
            .find(|t| t.id == task_id)
            .map(|t| t.stats.dispatched + 1)
            .unwrap_or(1)
    }

    pub fn calendar_status(
        &self,
        task: &ScheduledTask,
        reference: Option<DateTime<Utc>>,
    ) -> Option<ScheduleTaskCalendarStatus> {
        let cal_id = calendar::normalize_calendar_id(task.calendar_id.as_deref())?;
        let current = reference.unwrap_or_else(|| self.now());
        let def = calendar::resolve(&cal_id, self.calendar_local_file(), self.calendar_auto_file()).ok();
        let now_check = calendar::check_for_task(
            Some(&cal_id),
            task.calendar_day_type,
            task.trigger.is_once(),
            current,
            self.calendar_local_file(),
            self.calendar_auto_file(),
        );
        let preview_check = if task.state == TaskState::Active && !task.trigger.is_once() {
            self.preview(task, Some(current)).1
        } else {
            None
        };
        let is_expired = now_check.as_ref().is_some_and(|c| c.reason == CalendarReason::CalendarOutOfCoverage)
            || preview_check.as_ref().is_some_and(|c| c.reason == CalendarReason::CalendarOutOfCoverage);
        let effective = if preview_check.as_ref().is_some_and(|c| c.status == CalendarStatus::Error) {
            preview_check
        } else {
            now_check
        };
        Some(ScheduleTaskCalendarStatus {
            calendar_id: cal_id,
            is_expired,
            coverage_end: def.map(|d| d.coverage.end),
            reason: effective.as_ref().map(|c| c.reason),
            summary: effective.as_ref().map(CalendarCheck::localized_summary),
        })
    }

    // MARK: - Lifecycle

    /// Starts the 15 s tick and the startup work (reconciliation, missed and failure alerts,
    /// a calendar check, expiry reminders). Needs a tokio runtime.
    pub fn start(self: &Arc<Self>) {
        if self.tick_task.lock().is_some() {
            return;
        }
        let start_time = self.now();
        {
            let mut state = self.state.lock();
            state.is_started = true;
            state.last_scheduled_auto_update_check_at = Some(start_time);
        }
        let pending = self.reconcile_startup_state(start_time);
        let weak = Arc::downgrade(self);
        let interval = self.config.lock().tick_interval;
        let handle = tokio::spawn(async move {
            if let Some(engine) = weak.upgrade() {
                engine.launch_eligible_missed_alert_sends();
                for alert in pending {
                    let at = engine.now();
                    engine.deliver_failure_alert_if_needed(alert, at).await;
                }
                if engine.calendar_auto_file.is_some() {
                    let at = engine.now();
                    engine.run_scheduled_calendar_auto_update_if_needed(at, true).await;
                }
                let at = engine.now();
                engine.evaluate_calendar_expiry_reminders(Some(at), true).await;
            }
            let mut ticker = tokio::time::interval_at(tokio::time::Instant::now() + interval, interval);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                ticker.tick().await;
                let Some(engine) = weak.upgrade() else { return };
                if !engine.is_started() {
                    return;
                }
                engine.tick().await;
            }
        });
        *self.tick_task.lock() = Some(handle);
    }

    pub fn stop(&self) {
        if let Some(handle) = self.tick_task.lock().take() {
            handle.abort();
        }
        self.flush_pending_settled_tabs_persistence();
        let mut state = self.state.lock();
        state.is_started = false;
        for (_, task) in state.missed_alert_tasks.drain() {
            task.abort();
        }
        for alert in state.pending_missed_alerts.iter_mut() {
            alert.in_flight = false;
        }
    }

    // MARK: - Calendars

    fn updater(&self) -> WorkCalendarUpdater {
        WorkCalendarUpdater::new(
            self.calendar_local_file.clone(),
            self.calendar_auto_file.clone(),
            self.host.calendar_fetcher(),
            self.calendar_state().last_auto_update_status,
        )
    }

    pub fn work_calendar_auto_update_status(&self) -> AutoUpdateStatus {
        self.updater().current_status(self.host.settings().calendar_auto_update)
    }

    /// Runs the holiday calendar updater, records its status and moves the next runs of tasks
    /// on the China calendar when it learned new years.
    async fn check_calendars(&self, at: DateTime<Utc>) -> AutoUpdateStatus {
        let mut updater = self.updater();
        let enabled = self.host.settings().calendar_auto_update;
        let status = updater.check_for_updates(at, enabled).await;
        let mut state = self.calendar_state();
        state.last_auto_update_status = Some(status.clone());
        self.replace_calendar_state(&state);
        if !status.updated_years.is_empty() {
            self.refresh_next_runs_after_calendar_update(CHINA_CALENDAR_ID);
        }
        status
    }

    pub async fn refresh_work_calendars(&self, at: Option<DateTime<Utc>>) -> AutoUpdateStatus {
        let check_time = at.unwrap_or_else(|| self.now());
        self.state.lock().last_scheduled_auto_update_check_at = Some(check_time);
        let status = self.check_calendars(check_time).await;
        self.evaluate_calendar_expiry_reminders(Some(check_time), true).await;
        status
    }

    async fn run_scheduled_calendar_auto_update_if_needed(&self, current: DateTime<Utc>, force: bool) {
        if self.calendar_auto_file.is_none() || !self.host.settings().calendar_auto_update {
            return;
        }
        let interval = self.config.lock().calendar_auto_update_check_interval;
        {
            let mut state = self.state.lock();
            if !force {
                if let Some(last) = state.last_scheduled_auto_update_check_at {
                    if seconds_between(current, last) < interval {
                        return;
                    }
                }
            }
            state.last_scheduled_auto_update_check_at = Some(current);
        }
        self.check_calendars(current).await;
    }

    /// Reminds the owner of calendars whose coverage ends within 30 days (weekly, then daily
    /// in the last 7 days). Periodic evaluations run at most hourly; `force` skips that.
    pub async fn evaluate_calendar_expiry_reminders(&self, at: Option<DateTime<Utc>>, force: bool) {
        let current = at.unwrap_or_else(|| self.now());
        let mut tasks_by_calendar: BTreeMap<String, Vec<ScheduledTask>> = BTreeMap::new();
        for task in self.store.lock().tasks().iter().filter(|t| t.state == TaskState::Active) {
            if let Some(cal) = calendar::normalize_calendar_id(task.calendar_id.as_deref()) {
                tasks_by_calendar.entry(cal).or_default().push(task.clone());
            }
        }
        if tasks_by_calendar.is_empty() {
            return;
        }
        let config = self.config.lock().clone();
        {
            let mut state = self.state.lock();
            if !force {
                if let Some(last) = state.last_calendar_expiry_evaluation_at {
                    if seconds_between(current, last) < config.calendar_expiry_evaluation_interval {
                        return;
                    }
                }
            }
            state.last_calendar_expiry_evaluation_at = Some(current);
            state.calendar_expiry_evaluation_count += 1;
        }

        let mut cal_state = self.calendar_state();
        let mut state_changed = false;
        let mut pending: Vec<(String, String, ScheduleCalendarAlertContext)> = Vec::new();
        let auto_enabled = self.host.settings().calendar_auto_update;

        for (calendar_id, affected) in &tasks_by_calendar {
            let Ok(resolution) =
                calendar::resolve_detailed(calendar_id, self.calendar_local_file(), self.calendar_auto_file())
            else {
                continue;
            };
            let def = &resolution.definition;
            let Some(days_remaining) = calendar::days_until_coverage_end(def, current) else { continue };
            if days_remaining > CALENDAR_EXPIRY_WARNING_DAYS {
                let remembered = cal_state.last_expiry_reminder_coverage_end_by_calendar.get(calendar_id);
                if remembered.is_some_and(|end| *end != def.coverage.end) {
                    cal_state.last_expiry_reminder_at_by_calendar.remove(calendar_id);
                    cal_state.last_expiry_reminder_coverage_end_by_calendar.remove(calendar_id);
                    state_changed = true;
                }
                continue;
            }
            if days_remaining < 0 {
                continue;
            }
            let cooldown = if days_remaining > CALENDAR_EXPIRY_DAILY_THRESHOLD_DAYS {
                config.calendar_expiry_weekly_cooldown
            } else {
                config.calendar_expiry_daily_cooldown
            };
            if let Some(last) = cal_state.last_expiry_reminder_at_by_calendar.get(calendar_id) {
                if seconds_between(current, *last) < cooldown {
                    continue;
                }
            }
            let localized = def.display_names.as_ref().map(|n| n.localized()).unwrap_or_default();
            let display_name = if localized.is_empty() { calendar_id.clone() } else { localized };
            pending.push((
                calendar_id.clone(),
                def.coverage.end.clone(),
                ScheduleCalendarAlertContext {
                    kind: CalendarAlertKind::ExpiringSoon,
                    calendar_id: calendar_id.clone(),
                    calendar_display_name: display_name,
                    coverage_end: Some(def.coverage.end.clone()),
                    days_remaining: Some(days_remaining),
                    affected_tasks: affected.clone(),
                    out_of_coverage_date: None,
                    auto_update_enabled: auto_enabled,
                    calendar_source: Some(resolution.source),
                },
            ));
        }
        if state_changed {
            self.replace_calendar_state(&cal_state);
        }
        for (calendar_id, coverage_end, context) in pending {
            if self.host.send_calendar_alert(context).await {
                let mut latest = self.calendar_state();
                latest.last_expiry_reminder_at_by_calendar.insert(calendar_id.clone(), current);
                latest.last_expiry_reminder_coverage_end_by_calendar.insert(calendar_id, coverage_end);
                self.replace_calendar_state(&latest);
            }
        }
    }

    fn refresh_next_runs_after_calendar_update(&self, calendar_id: &str) {
        let current = self.now();
        let mut all = self.tasks();
        let mut changed = false;
        for task in all.iter_mut() {
            if task.state != TaskState::Active
                || task.calendar_id.as_deref() != Some(calendar_id)
                || task.trigger.is_once()
            {
                continue;
            }
            if task.next_run_at.is_some_and(|n| n <= current) {
                continue;
            }
            let (next, check) =
                self.next_eligible(&task.trigger, current, task.calendar_id.as_deref(), task.calendar_day_type);
            if check.as_ref().map(|c| c.reason) != Some(CalendarReason::CalendarOutOfCoverage)
                && task.stats.calendar_out_of_coverage_alert_sent_at.is_some()
            {
                task.stats.calendar_out_of_coverage_alert_sent_at = None;
                changed = true;
            }
            if next != task.next_run_at {
                task.next_run_at = next;
                task.updated_at = current;
                changed = true;
            }
        }
        if changed {
            self.persist_tasks(all);
        }
    }

    // MARK: - Active runs

    /// Marks unreachable persisted runs interrupted, fast-forwards recurring tasks past their
    /// catch-up window (one `missed` each) and sends the alerts that follows.
    pub async fn reconcile_on_startup(&self, at: Option<DateTime<Utc>>) {
        let current = at.unwrap_or_else(|| self.now());
        let pending = self.reconcile_startup_state(current);
        let launched = self.launch_eligible_missed_alert_sends();
        for alert in pending {
            let at_time = at.unwrap_or_else(|| self.now());
            self.deliver_failure_alert_if_needed(alert, at_time).await;
        }
        if launched {
            tokio::task::yield_now().await;
        }
    }

    /// A run's block was seen working between ticks.
    pub fn mark_active_run_observed_working(&self, pane_id: &str) {
        let mut store = self.store.lock();
        if store.active_runs().is_empty() {
            return;
        }
        let mut updated = store.active_runs().to_vec();
        let mut changed = false;
        for run in updated.iter_mut().filter(|r| r.pane_id.as_deref() == Some(pane_id)) {
            if !run.has_observed_working {
                run.has_observed_working = true;
                changed = true;
            }
            if run.blocked_since.is_some() {
                run.blocked_since = None;
                changed = true;
            }
        }
        if changed {
            store.replace_active_runs(updated);
        }
    }

    /// Fails the runs on `pane_id` never seen working (the agent did not start).
    pub async fn fail_active_run(&self, pane_id: &str, detail: &str, at: Option<DateTime<Utc>>) {
        if self.store.lock().active_runs().is_empty() {
            return;
        }
        let current = at.unwrap_or_else(|| self.now());
        let threshold = self.failure_threshold();
        let mut all_tasks = self.tasks();
        let mut remaining = Vec::new();
        let mut active_changed = false;
        let mut tasks_changed = false;
        let mut pending_alert_ids: Vec<String> = Vec::new();
        for run in self.active_runs() {
            if run.pane_id.as_deref() != Some(pane_id) || run.has_observed_working {
                remaining.push(run);
                continue;
            }
            active_changed = true;
            self.settle_run_record(&run, RunOutcome::Failed, detail, current);
            let root = self.root_message_for(&run);
            self.track_settled_tab(ScheduleSettledTab::new(
                run.run_id.clone(),
                run.task_id.clone(),
                root,
                pane_id,
                RunOutcome::Failed,
                current,
                Some(current),
                None,
            ));
            if let Some(task) = all_tasks.iter_mut().find(|t| t.id == run.task_id) {
                apply_settlement_to_task(task, RunOutcome::Failed, detail, current);
                tasks_changed = true;
                if task.stats.consecutive_failures >= threshold
                    && task.stats.failure_alert_sent_at.is_none()
                    && !pending_alert_ids.contains(&task.id)
                {
                    pending_alert_ids.push(task.id.clone());
                }
            }
        }
        if active_changed {
            self.store.lock().replace_active_runs(remaining);
            self.host.on_runs_changed();
        }
        if tasks_changed {
            self.persist_tasks(all_tasks);
        }
        self.deliver_pending_failure_alerts(pending_alert_ids, threshold, at).await;
    }

    fn root_message_for(&self, run: &ScheduleActiveRun) -> Option<String> {
        run.message_id.clone().or_else(|| {
            self.store
                .lock()
                .runs()
                .iter()
                .find(|r| r.id == run.run_id)
                .and_then(|r| r.message_id.clone())
        })
    }

    async fn deliver_pending_failure_alerts(&self, task_ids: Vec<String>, threshold: i64, at: Option<DateTime<Utc>>) {
        for task_id in task_ids {
            let fresh = self.store.lock().tasks().iter().find(|t| t.id == task_id).cloned();
            if let Some(task) = fresh {
                if task.stats.consecutive_failures >= threshold && task.stats.failure_alert_sent_at.is_none() {
                    let context = self.make_failure_alert_context(&task);
                    let alert_time = at.unwrap_or_else(|| self.now());
                    self.deliver_failure_alert_if_needed(context, alert_time).await;
                }
            }
        }
    }

    /// Associates a topic root made later (a silent run's first `fugue feishu send`) with the
    /// run on `pane_id`, its record and its settled tab.
    pub fn record_topic_root_message_id(&self, root_message_id: &str, pane_id: &str) {
        let trimmed = root_message_id.trim();
        if trimmed.is_empty() {
            return;
        }
        let mut matched: HashSet<String> = HashSet::new();
        let mut runs_changed = false;
        {
            let mut store = self.store.lock();
            let mut active = store.active_runs().to_vec();
            let mut active_changed = false;
            for run in active.iter_mut().filter(|r| r.pane_id.as_deref() == Some(pane_id)) {
                matched.insert(run.run_id.clone());
                if run.message_id.as_deref() != Some(trimmed) {
                    run.message_id = Some(trimmed.to_string());
                    active_changed = true;
                }
            }
            if active_changed {
                store.replace_active_runs(active);
            }
            if matched.is_empty() {
                if let Some(latest) = store.runs().iter().find(|r| r.pane_id.as_deref() == Some(pane_id)) {
                    matched.insert(latest.id.clone());
                }
            }
            for run_id in &matched {
                if store
                    .update_run(run_id, |record| {
                        if record.message_id.as_deref() != Some(trimmed) {
                            record.message_id = Some(trimmed.to_string());
                        }
                    })
                    .is_some()
                {
                    runs_changed = true;
                }
            }
        }
        if runs_changed {
            self.host.on_runs_changed();
        }
        let mut settled_changed = false;
        {
            let mut state = self.state.lock();
            for tab in state.settled_tabs.iter_mut() {
                if tab.pane_id == pane_id || matched.contains(&tab.run_id) {
                    if tab.root_message_id.as_deref() != Some(trimmed) {
                        tab.root_message_id = Some(trimmed.to_string());
                        settled_changed = true;
                    }
                }
            }
        }
        if settled_changed {
            self.persist_settled_tabs_immediately(self.now(), false);
        }
    }

    /// True while `pane_id` has an active scheduled run whose agent has not been observed working yet.
    pub fn has_active_run_awaiting_agent(&self, pane_id: &str) -> bool {
        self.store
            .lock()
            .active_runs()
            .iter()
            .any(|r| r.pane_id.as_deref().is_some_and(|p| p.eq_ignore_ascii_case(pane_id)) && !r.has_observed_working)
    }

    /// Rebinds any persisted settled tab (and active run, if still present) from a pre-restart
    /// block id (`old_pane_id`) to its restored replacement (`new_pane_id`), preserving its
    /// recorded `last_activity_at` and clearing `missing_since`.
    pub fn migrate_restored_pane(&self, old_pane_id: &str, new_pane_id: &str, at: DateTime<Utc>) -> bool {
        let old = old_pane_id.trim();
        let new = new_pane_id.trim();
        if old.is_empty() || new.is_empty() || old.eq_ignore_ascii_case(new) {
            return false;
        }
        let mut active_changed = false;
        {
            let mut store = self.store.lock();
            let mut active = store.active_runs().to_vec();
            for run in active.iter_mut() {
                if run.pane_id.as_deref().is_some_and(|p| p.eq_ignore_ascii_case(old)) {
                    run.pane_id = Some(new.to_string());
                    active_changed = true;
                }
            }
            if active_changed {
                store.replace_active_runs(active);
            }
        }
        let mut settled_changed = false;
        {
            let mut state = self.state.lock();
            let tabs = &mut state.settled_tabs;
            if let Some(idx) = tabs.iter().position(|e| e.pane_id.eq_ignore_ascii_case(old)) {
                let kept_run_id = tabs[idx].run_id.clone();
                if tabs[idx].pane_id != new || tabs[idx].missing_since.is_some() {
                    tabs[idx].pane_id = new.to_string();
                    tabs[idx].missing_since = None;
                    settled_changed = true;
                }
                let before = tabs.len();
                tabs.retain(|other| !(other.run_id != kept_run_id && other.pane_id.eq_ignore_ascii_case(new)));
                if tabs.len() != before {
                    settled_changed = true;
                }
            }
        }
        if settled_changed {
            self.persist_settled_tabs_immediately(at, false);
        }
        if active_changed {
            self.host.on_runs_changed();
        }
        active_changed || settled_changed
    }

    pub fn track_settled_tab(&self, entry: ScheduleSettledTab) {
        {
            let mut state = self.state.lock();
            state
                .settled_tabs
                .retain(|existing| existing.run_id != entry.run_id && existing.pane_id != entry.pane_id);
            state.settled_tabs.push(entry);
            let len = state.settled_tabs.len();
            if len > MAX_PERSISTED_SETTLED_TABS {
                state.settled_tabs.drain(0..len - MAX_PERSISTED_SETTLED_TABS);
            }
        }
        self.persist_settled_tabs_immediately(self.now(), false);
    }

    pub fn flush_pending_settled_tabs_persistence(&self) {
        let now = self.now();
        let tabs = {
            let mut state = self.state.lock();
            if !state.has_pending_settled_tabs_persist {
                return;
            }
            state.has_pending_settled_tabs_persist = false;
            state.last_settled_tabs_activity_persist_at = Some(now);
            state.settled_tabs.clone()
        };
        self.store.lock().replace_settled_tabs(tabs);
    }

    /// Before shutdown: takes the live tabs' latest activity and writes what is pending.
    pub fn sync_settled_tabs_activity_for_shutdown(&self, at: Option<DateTime<Utc>>) {
        let current = at.unwrap_or_else(|| self.now());
        let grace = self.config.lock().restored_pane_output_grace_interval.max(0.0);
        let entries = self.settled_tabs();
        for entry in entries {
            if self.has_active_run_for_pane(&entry.pane_id) {
                continue;
            }
            let Some(snapshot) = self.host.inspect_tab(&entry.pane_id) else { continue };
            let effective = tab_cleanup::effective_last_activity_at(entry.last_activity_at, &snapshot, current, grace);
            if effective > entry.last_activity_at {
                let mut state = self.state.lock();
                if let Some(tab) = state.settled_tabs.iter_mut().find(|t| t.run_id == entry.run_id) {
                    tab.last_activity_at = effective;
                    state.has_pending_settled_tabs_persist = true;
                }
            }
        }
        let tabs = {
            let mut state = self.state.lock();
            if !state.has_pending_settled_tabs_persist {
                return;
            }
            state.has_pending_settled_tabs_persist = false;
            state.last_settled_tabs_activity_persist_at = Some(current);
            state.settled_tabs.clone()
        };
        self.store.lock().replace_settled_tabs(tabs);
    }

    fn persist_settled_tabs_immediately(&self, current: DateTime<Utc>, includes_activity_flush: bool) {
        let tabs = {
            let mut state = self.state.lock();
            let flushed = includes_activity_flush || state.has_pending_settled_tabs_persist;
            state.has_pending_settled_tabs_persist = false;
            if flushed {
                state.last_settled_tabs_activity_persist_at = Some(current);
            }
            state.settled_tabs.clone()
        };
        self.store.lock().replace_settled_tabs(tabs);
    }

    fn failure_threshold(&self) -> i64 {
        self.host.settings().failure_alert_threshold.max(1)
    }

    /// Settles runs whose block reached an end (done after working, an error, exited, gone, the
    /// agent never starting, the max run time) and reminds the owner of a long-blocked run.
    pub async fn evaluate_active_runs(&self, at: Option<DateTime<Utc>>) {
        let current = at.unwrap_or_else(|| self.now());
        if self.store.lock().active_runs().is_empty() {
            return;
        }
        let settings = self.host.settings();
        let config = self.config.lock().clone();
        let configured_max_hours = settings.max_run_hours;
        let max_run_seconds = (configured_max_hours.is_finite() && configured_max_hours > 0.0)
            .then(|| configured_max_hours * 3600.0);
        let threshold = self.failure_threshold();

        let mut all_tasks = self.tasks();
        let mut remaining: Vec<ScheduleActiveRun> = Vec::new();
        let mut active_changed = false;
        let mut runs_changed = false;
        let mut tasks_changed = false;
        let mut pending_reminders: Vec<ScheduleBlockedReminderContext> = Vec::new();
        let mut pending_alert_ids: Vec<String> = Vec::new();

        for mut run in self.active_runs() {
            let mut settled: Option<RunOutcome> = None;
            let mut detail = String::new();
            let mut blocked = false;

            let probe = match run.pane_id.as_deref() {
                Some(pane) => self.host.probe_pane(pane),
                None => PaneActivityProbeResult::Unavailable {
                    reason: fugue_conversations::i18n::l("Scheduled agent pane no longer exists."),
                },
            };
            match probe {
                PaneActivityProbeResult::AwaitingAgent => {
                    let timeout = config.agent_startup_timeout;
                    if !run.has_observed_working && timeout.is_finite() && timeout >= 0.0 {
                        let reference = run.dispatched_at.unwrap_or(run.started_at);
                        if seconds_between(current, reference) >= timeout {
                            settled = Some(RunOutcome::Failed);
                            detail = fugue_conversations::i18n::l("Agent did not start.");
                        }
                    }
                }
                PaneActivityProbeResult::Unavailable { reason } => {
                    settled = Some(RunOutcome::Failed);
                    detail = if reason.is_empty() {
                        fugue_conversations::i18n::l("Scheduled agent pane no longer exists.")
                    } else {
                        reason
                    };
                }
                PaneActivityProbeResult::Finished => {
                    settled = Some(RunOutcome::Completed);
                    detail = fugue_conversations::i18n::l("Scheduled agent completed.");
                }
                PaneActivityProbeResult::Activity(state) => match state {
                    AgentActivityState::Working => {
                        if !run.has_observed_working {
                            run.has_observed_working = true;
                            active_changed = true;
                        }
                        if run.blocked_since.is_some() {
                            run.blocked_since = None;
                            active_changed = true;
                        }
                    }
                    AgentActivityState::Done | AgentActivityState::Idle => {
                        if run.blocked_since.is_some() {
                            run.blocked_since = None;
                            active_changed = true;
                        }
                        if run.has_observed_working {
                            settled = Some(RunOutcome::Completed);
                            detail = fugue_conversations::i18n::l("Scheduled agent completed.");
                        }
                    }
                    AgentActivityState::Error => {
                        settled = Some(RunOutcome::Failed);
                        detail = fugue_conversations::i18n::l("Scheduled agent reported an error.");
                    }
                    AgentActivityState::Exited => {
                        settled = Some(RunOutcome::Failed);
                        detail = fugue_conversations::i18n::l("Scheduled agent exited before completing the task.");
                    }
                    AgentActivityState::Blocked => {
                        blocked = true;
                        if run.blocked_since.is_none() {
                            run.blocked_since = Some(current);
                            active_changed = true;
                        }
                    }
                },
            }

            if settled.is_none() {
                if let Some(max) = max_run_seconds {
                    if seconds_between(current, run.started_at) >= max {
                        settled = Some(RunOutcome::TimedOut);
                        detail = fugue_conversations::lf!("Scheduled run timed out after %@ hours.", format_hours(configured_max_hours));
                    }
                }
            }

            if let Some(outcome) = settled {
                active_changed = true;
                runs_changed = true;
                self.settle_run_record(&run, outcome, &detail, current);
                if let Some(pane) = run.pane_id.clone() {
                    if outcome.is_tab_cleanup_eligible() {
                        let root = self.root_message_for(&run);
                        self.track_settled_tab(ScheduleSettledTab::new(
                            run.run_id.clone(),
                            run.task_id.clone(),
                            root,
                            pane,
                            outcome,
                            current,
                            Some(current),
                            None,
                        ));
                    }
                }
                if let Some(task) = all_tasks.iter_mut().find(|t| t.id == run.task_id) {
                    apply_settlement_to_task(task, outcome, &detail, current);
                    tasks_changed = true;
                    if outcome.is_failure()
                        && task.stats.consecutive_failures >= threshold
                        && task.stats.failure_alert_sent_at.is_none()
                        && !pending_alert_ids.contains(&task.id)
                    {
                        pending_alert_ids.push(task.id.clone());
                    }
                }
                continue;
            }

            if blocked && !run.blocked_reminder_sent {
                if let Some(since) = run.blocked_since {
                    let blocked_for = seconds_between(current, since);
                    if blocked_for >= config.blocked_reminder_threshold {
                        if let Some(task) = all_tasks.iter().find(|t| t.id == run.task_id) {
                            pending_reminders.push(ScheduleBlockedReminderContext {
                                task: task.clone(),
                                active_run: run.clone(),
                                blocked_duration: blocked_for,
                            });
                        }
                    }
                }
            }
            remaining.push(run);
        }

        if active_changed {
            self.store.lock().replace_active_runs(remaining);
        }
        if runs_changed {
            self.host.on_runs_changed();
        }
        if tasks_changed {
            self.persist_tasks(all_tasks);
        }
        for reminder in pending_reminders {
            self.deliver_blocked_reminder_if_needed(reminder).await;
        }
        self.deliver_pending_failure_alerts(pending_alert_ids, threshold, at).await;
    }

    // MARK: - CRUD

    fn validate_task_configuration(
        &self,
        trigger: &super::types::ScheduleTrigger,
        prompt: &str,
        calendar_id: Option<&str>,
        target: &ScheduleTarget,
        title_template: Option<&str>,
        precondition: Option<&SchedulePrecondition>,
        tab_idle_close_hours: Option<f64>,
        validate_group_target_exclusivity: bool,
    ) -> Result<ValidatedTaskConfiguration, ScheduleError> {
        trigger.validate()?;
        let clean_prompt = prompt.trim().to_string();
        if clean_prompt.is_empty() {
            return Err(ScheduleError::EmptyPrompt);
        }
        if clean_prompt.len() > MAX_PROMPT_BYTES {
            return Err(ScheduleError::PromptTooLarge { bytes: clean_prompt.len(), max_bytes: MAX_PROMPT_BYTES });
        }
        let normalized_calendar_id = match calendar_id.map(str::trim).filter(|c| !c.is_empty() && c.to_lowercase() != "none")
        {
            Some(raw) => {
                if trigger.is_once() {
                    return Err(ScheduleError::CalendarUnsupportedForOnce);
                }
                let Some(valid) = calendar::normalize_calendar_id(Some(raw)) else {
                    return Err(ScheduleError::InvalidCalendar(raw.to_string()));
                };
                if calendar::resolve(&valid, self.calendar_local_file(), self.calendar_auto_file()).is_err() {
                    return Err(ScheduleError::InvalidCalendar(valid));
                }
                Some(valid)
            }
            None => None,
        };
        let normalized_target = match target {
            ScheduleTarget::Inherit | ScheduleTarget::Direct => target.clone(),
            ScheduleTarget::Group(raw) => {
                let trimmed = raw.trim();
                if !ScheduleTarget::is_valid_group_chat_id(trimmed) {
                    return Err(ScheduleError::InvalidGroupTarget(raw.clone()));
                }
                if validate_group_target_exclusivity {
                    if let Some(rejection) = self.host.validate_group_target(trimmed).filter(|r| !r.is_empty()) {
                        return Err(ScheduleError::GroupTargetRejected(rejection));
                    }
                }
                ScheduleTarget::Group(trimmed.to_string())
            }
        };
        let normalized_title_template = match title_template.map(str::trim).filter(|t| !t.is_empty()) {
            Some(raw) => {
                title::validate(raw).map_err(|e| ScheduleError::InvalidTitleTemplate(e.to_string()))?;
                Some(raw.to_string())
            }
            None => None,
        };
        let normalized_precondition = match precondition {
            Some(pre) => {
                if pre.script.trim().is_empty() {
                    return Err(ScheduleError::EmptyPreconditionScript);
                }
                if pre.script.len() > SchedulePrecondition::MAX_SCRIPT_BYTES {
                    return Err(ScheduleError::PreconditionTooLarge {
                        bytes: pre.script.len(),
                        max_bytes: SchedulePrecondition::MAX_SCRIPT_BYTES,
                    });
                }
                Some(pre.clone())
            }
            None => None,
        };
        if let Some(hours) = tab_idle_close_hours {
            if !(hours.is_finite() && hours >= 0.0) {
                return Err(ScheduleError::InvalidTabIdleCloseHours);
            }
        }
        Ok(ValidatedTaskConfiguration {
            clean_prompt,
            normalized_calendar_id,
            normalized_target,
            normalized_title_template,
            normalized_precondition,
            tab_idle_close_hours,
        })
    }

    pub fn add_task(&self, input: NewTaskInput) -> Result<ScheduledTask, ScheduleError> {
        use super::types::ScheduleTrigger;
        let resolved_target = match (&input.target, non_empty_trimmed(input.target_chat_id.as_deref())) {
            (Some(target), _) => target.clone(),
            (None, Some(chat)) if chat.starts_with("ou_") => ScheduleTarget::Inherit,
            (None, Some(chat)) => ScheduleTarget::Group(chat),
            (None, None) => ScheduleTarget::Inherit,
        };
        let resolved_trigger = match &input.trigger {
            ScheduleTrigger::Cron { expression, time_zone_id } => {
                match time_zone_id.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
                    Some(raw) => {
                        let valid = timezone::validated_identifier(raw)
                            .ok_or_else(|| ScheduleError::InvalidTimeZone(time_zone_id.clone().unwrap_or_default()))?;
                        ScheduleTrigger::Cron { expression: expression.clone(), time_zone_id: Some(valid) }
                    }
                    None => ScheduleTrigger::Cron {
                        expression: expression.clone(),
                        time_zone_id: Some(self.resolved_default_time_zone_identifier()),
                    },
                }
            }
            other => other.clone(),
        };
        let validated = self.validate_task_configuration(
            &resolved_trigger,
            &input.prompt,
            input.calendar_id.as_deref(),
            &resolved_target,
            input.title_template.as_deref(),
            input.precondition.as_ref(),
            input.tab_idle_close_hours,
            true,
        )?;
        let agent_command = agent_command::normalized(input.agent_command.as_deref().unwrap_or("")).map_err(ScheduleError::InvalidAgentCommand)?;
        let current = self.now();
        let trimmed_name = input.name.trim();
        let name = if trimmed_name.is_empty() {
            validated.clean_prompt.chars().take(36).collect()
        } else {
            trimmed_name.to_string()
        };
        let cwd = input.working_directory.trim();
        let (next, _) = self.next_eligible(
            &resolved_trigger,
            current,
            validated.normalized_calendar_id.as_deref(),
            input.calendar_day_type,
        );
        let mut task = ScheduledTask::new(uuid::Uuid::new_v4().to_string().to_lowercase(), name, resolved_trigger, validated.clean_prompt);
        task.calendar_id = validated.normalized_calendar_id;
        task.calendar_day_type = input.calendar_day_type;
        task.agent = input.agent;
        task.agent_command = agent_command;
        task.model = non_empty_trimmed(input.model.as_deref());
        task.effort = non_empty_trimmed(input.effort.as_deref());
        task.working_directory = if cwd.is_empty() { "~".into() } else { cwd.to_string() };
        task.target = validated.normalized_target;
        task.delivery_mode = input.delivery_mode;
        task.title_template = validated.normalized_title_template;
        task.precondition = validated.normalized_precondition;
        task.silent = input.silent;
        task.missed_alert = input.missed_alert;
        task.tab_idle_close_hours = validated.tab_idle_close_hours;
        task.created_at = current;
        task.updated_at = current;
        task.next_run_at = next;
        let mut all = self.tasks();
        all.insert(0, task.clone());
        self.persist_tasks(all);
        Ok(task)
    }

    pub fn update_task(&self, id_or_name: &str, patch: ScheduledTaskPatch) -> Result<ScheduledTask, ScheduleError> {
        use super::types::ScheduleTrigger;
        let Some(existing) = self.find_task(id_or_name) else {
            return Err(ScheduleError::TaskNotFound(id_or_name.to_string()));
        };
        if patch.is_empty() {
            return Err(ScheduleError::EmptyUpdate);
        }
        if self.state.lock().in_flight_task_ids.contains(&existing.id) {
            return Err(ScheduleError::TaskInFlight(existing.name.clone()));
        }
        let mut updated = existing.clone();
        if let Some(raw) = &patch.name {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Err(ScheduleError::EmptyName);
            }
            updated.name = trimmed.to_string();
        }
        let patch_tz = match &patch.time_zone_id {
            Some(raw) => Some(timezone::validated_identifier(raw).ok_or_else(|| ScheduleError::InvalidTimeZone(raw.clone()))?),
            None => None,
        };
        if let Some(trigger) = &patch.trigger {
            match trigger {
                ScheduleTrigger::Cron { expression, time_zone_id } => {
                    let resolved = if let Some(tz) = &patch_tz {
                        tz.clone()
                    } else if let Some(raw) = time_zone_id.as_deref().filter(|t| !t.trim().is_empty()) {
                        timezone::validated_identifier(raw).ok_or_else(|| ScheduleError::InvalidTimeZone(raw.to_string()))?
                    } else if let Some(existing_tz) = match &existing.trigger {
                        ScheduleTrigger::Cron { time_zone_id: Some(tz), .. } => timezone::validated_identifier(tz),
                        _ => None,
                    } {
                        existing_tz
                    } else {
                        self.resolved_default_time_zone_identifier()
                    };
                    updated.trigger = ScheduleTrigger::Cron { expression: expression.clone(), time_zone_id: Some(resolved) };
                }
                _ => {
                    if patch_tz.is_some() {
                        return Err(ScheduleError::TimeZoneUnsupportedForNonCron);
                    }
                    updated.trigger = trigger.clone();
                }
            }
        } else if let Some(tz) = &patch_tz {
            let ScheduleTrigger::Cron { expression, .. } = &existing.trigger else {
                return Err(ScheduleError::TimeZoneUnsupportedForNonCron);
            };
            updated.trigger = ScheduleTrigger::Cron { expression: expression.clone(), time_zone_id: Some(tz.clone()) };
        }
        if let Some(raw) = &patch.calendar_id {
            let trimmed = raw.trim();
            updated.calendar_id =
                if trimmed.is_empty() || trimmed.to_lowercase() == "none" { None } else { Some(trimmed.to_string()) };
        }
        if let Some(day) = patch.calendar_day_type {
            updated.calendar_day_type = day;
        }
        if let Some(agent) = patch.agent {
            // The command started the agent it had.
            if agent != updated.agent {
                updated.agent_command = None;
            }
            updated.agent = agent;
        }
        if let Some(raw) = &patch.agent_command {
            updated.agent_command = agent_command::normalized(raw).map_err(ScheduleError::InvalidAgentCommand)?;
        }
        if let Some(raw) = &patch.model {
            updated.model = non_empty_trimmed(Some(raw));
        }
        if let Some(raw) = &patch.effort {
            updated.effort = non_empty_trimmed(Some(raw));
        }
        if let Some(raw) = &patch.working_directory {
            let cwd = raw.trim();
            updated.working_directory = if cwd.is_empty() { "~".into() } else { cwd.to_string() };
        }
        if let Some(prompt) = &patch.prompt {
            updated.prompt = prompt.clone();
        }
        if let Some(mode) = patch.delivery_mode {
            updated.delivery_mode = mode;
        }
        if let Some(target) = &patch.target {
            updated.target = target.clone();
        }
        if let Some(raw) = &patch.title_template {
            updated.title_template = non_empty_trimmed(Some(raw));
        }
        if let Some(pre) = &patch.precondition {
            match pre {
                PreconditionPatch::Set { script, enabled } => {
                    updated.precondition = Some(SchedulePrecondition::new(script.clone(), enabled.unwrap_or(true)));
                }
                PreconditionPatch::Clear => updated.precondition = None,
                PreconditionPatch::SetEnabled(enabled) => {
                    let Some(current) = updated.precondition.as_mut() else {
                        return Err(ScheduleError::MissingPreconditionForToggle);
                    };
                    current.enabled = *enabled;
                }
            }
        }
        if let Some(silent) = patch.silent {
            updated.silent = silent;
        }
        if let Some(missed) = patch.missed_alert {
            updated.missed_alert = missed;
        }
        if let Some(idle) = patch.tab_idle_close_hours {
            updated.tab_idle_close_hours = match idle {
                OptionalDoublePatch::Set(hours) => Some(hours),
                OptionalDoublePatch::Clear => None,
            };
        }
        let normalized = |t: &ScheduleTarget| match t {
            ScheduleTarget::Group(id) => ScheduleTarget::Group(id.trim().to_string()),
            other => other.clone(),
        };
        let target_changed = patch.target.as_ref().is_some_and(|t| normalized(t) != normalized(&existing.target));
        let validated = self.validate_task_configuration(
            &updated.trigger,
            &updated.prompt,
            updated.calendar_id.as_deref(),
            &updated.target,
            updated.title_template.as_deref(),
            updated.precondition.as_ref(),
            updated.tab_idle_close_hours,
            target_changed,
        )?;
        updated.prompt = validated.clean_prompt;
        updated.calendar_id = validated.normalized_calendar_id;
        updated.target = validated.normalized_target;
        updated.title_template = validated.normalized_title_template;
        updated.precondition = validated.normalized_precondition;
        updated.tab_idle_close_hours = validated.tab_idle_close_hours;
        let current = self.now();
        updated.updated_at = current;
        let schedule_changed = updated.trigger != existing.trigger
            || updated.calendar_id != existing.calendar_id
            || updated.calendar_day_type != existing.calendar_day_type;
        if updated.calendar_id != existing.calendar_id {
            updated.stats.calendar_out_of_coverage_alert_sent_at = None;
        }
        if schedule_changed {
            updated.next_run_at = if updated.state == TaskState::Active {
                self.next_eligible(&updated.trigger, current, updated.calendar_id.as_deref(), updated.calendar_day_type).0
            } else {
                None
            };
        }
        let mut all = self.tasks();
        if let Some(slot) = all.iter_mut().find(|t| t.id == existing.id) {
            *slot = updated.clone();
        }
        self.persist_tasks(all);
        Ok(updated)
    }

    pub fn set_paused(&self, paused: bool, id_or_name: &str) -> Option<ScheduledTask> {
        let target = self.find_task(id_or_name)?;
        let current = self.now();
        let mut all = self.tasks();
        let idx = all.iter().position(|t| t.id == target.id)?;
        let mut task = all[idx].clone();
        if paused {
            task.state = TaskState::Paused;
            task.next_run_at = None;
        } else {
            task.state = TaskState::Active;
            task.next_run_at =
                self.next_eligible(&task.trigger, current, task.calendar_id.as_deref(), task.calendar_day_type).0;
        }
        task.updated_at = current;
        all[idx] = task.clone();
        self.persist_tasks(all);
        Some(task)
    }

    pub fn delete_task(&self, id_or_name: &str) -> Option<ScheduledTask> {
        let target = self.find_task(id_or_name)?;
        let current = self.now();
        let mut all = self.tasks();
        let idx = all.iter().position(|t| t.id == target.id)?;
        let removed = all.remove(idx);
        let matching: Vec<ScheduleActiveRun> =
            self.active_runs().into_iter().filter(|r| r.task_id == removed.id).collect();
        if !matching.is_empty() {
            let detail = fugue_conversations::i18n::l("Task deleted.");
            for run in &matching {
                self.settle_run_record(run, RunOutcome::Interrupted, &detail, current);
            }
            let remaining: Vec<ScheduleActiveRun> =
                self.active_runs().into_iter().filter(|r| r.task_id != removed.id).collect();
            self.store.lock().replace_active_runs(remaining);
            self.host.on_runs_changed();
        }
        self.persist_tasks(all);
        Some(removed)
    }

    /// The app's files, taken once into an empty store; then the next runs are filled in.
    pub fn import_app_files(&self, files: &AppScheduleFiles, map_pane: impl Fn(&str) -> Option<String>) -> ImportOutcome {
        let outcome = self.store.lock().import_app_files(files, map_pane);
        if outcome.imported {
            let settled = self.store.lock().settled_tabs().to_vec();
            self.state.lock().settled_tabs = settled;
            let now = self.now();
            self.fill_missing_next_runs(now);
            self.host.on_tasks_changed();
            self.host.on_runs_changed();
        }
        outcome
    }

    // MARK: - Execution & tick

    /// Runs a task now (manual); an overlapping run is recorded as skipped.
    pub async fn run_task_now(&self, id_or_name: &str, skip_precondition: bool) -> Option<ScheduleRunRecord> {
        let current = self.now();
        self.evaluate_active_runs(Some(current)).await;
        let task = self.find_task(id_or_name)?;
        let overlapping = self.has_active_run(&task.id) || self.state.lock().in_flight_task_ids.contains(&task.id);
        if overlapping {
            return Some(self.record_manual_overlap_skip(&task, self.now()));
        }
        let at = self.now();
        Some(self.execute(task, TriggerKind::Manual, at, None, skip_precondition).await)
    }

    pub async fn tick(&self) {
        self.tick_inner(None).await;
    }

    pub async fn tick_at(&self, at: DateTime<Utc>) {
        self.tick_inner(Some(at)).await;
    }

    async fn tick_inner(&self, override_now: Option<DateTime<Utc>>) {
        let current = override_now.unwrap_or_else(|| self.now());
        self.mark_retryable_missed_alerts_ready();
        self.evaluate_active_runs(Some(current)).await;
        self.evaluate_idle_tab_cleanup(Some(current)).await;
        if self.is_started() && self.calendar_auto_file.is_some() {
            self.run_scheduled_calendar_auto_update_if_needed(current, false).await;
        }
        self.evaluate_calendar_expiry_reminders(Some(current), false).await;

        let mut all = self.tasks();
        let mut due: Vec<(ScheduledTask, DateTime<Utc>)> = Vec::new();
        let mut mutated = false;
        let mut runs_mutated = false;
        for idx in 0..all.len() {
            let mut task = all[idx].clone();
            if task.state != TaskState::Active || self.state.lock().in_flight_task_ids.contains(&task.id) {
                continue;
            }
            let Some(scheduled_at) = task.next_run_at else {
                if self.fill_missing_next_run(&mut task, current) {
                    all[idx] = task;
                    mutated = true;
                }
                continue;
            };
            if scheduled_at > current {
                continue;
            }
            let slot_key = format!("{}:{}", task.id, scheduled_at.timestamp().div_euclid(60));
            if self.state.lock().dispatched_slots.contains(&slot_key) {
                continue;
            }
            if self.has_active_run(&task.id) {
                self.insert_dispatched_slot(slot_key);
                self.record_scheduled_overlap_skip(&mut task, scheduled_at, current);
                all[idx] = task;
                mutated = true;
                runs_mutated = true;
                continue;
            }
            if !task.trigger.is_once() {
                if let Some(grace) = self.catch_up_grace_window(&task.trigger, scheduled_at) {
                    if current - scheduled_at > grace {
                        let record = self.record_missed_occurrence(&mut task, scheduled_at, current);
                        if task.missed_alert {
                            self.enqueue_tick_missed_alert(&task, &record, scheduled_at, current);
                        }
                        all[idx] = task;
                        mutated = true;
                        runs_mutated = true;
                        continue;
                    }
                }
            }
            self.insert_dispatched_slot(slot_key);
            due.push((task, scheduled_at));
        }
        if runs_mutated {
            self.host.on_runs_changed();
        }
        if mutated {
            self.persist_tasks(all);
        }
        for (task, fire_at) in due {
            self.execute(task, TriggerKind::Scheduled, fire_at, override_now, false).await;
        }
        if self.launch_eligible_missed_alert_sends() {
            tokio::task::yield_now().await;
        }
    }

    fn insert_dispatched_slot(&self, slot_key: String) {
        let mut state = self.state.lock();
        state.dispatched_slots.insert(slot_key.clone());
        if state.dispatched_slots.len() > 1024 {
            state.dispatched_slots.clear();
            state.dispatched_slots.insert(slot_key);
        }
    }

    async fn execute(
        &self,
        task: ScheduledTask,
        trigger_kind: TriggerKind,
        scheduled_instant: DateTime<Utc>,
        now_override: Option<DateTime<Utc>>,
        skip_precondition: bool,
    ) -> ScheduleRunRecord {
        self.state.lock().in_flight_task_ids.insert(task.id.clone());
        let _guard = InFlightGuard { state: &self.state, task_id: task.id.clone() };
        let started_at = now_override.unwrap_or_else(|| self.now());
        let cal_check = if trigger_kind == TriggerKind::Manual {
            calendar::manual_bypass_check(
                task.calendar_id.as_deref(),
                task.calendar_day_type,
                self.calendar_local_file(),
                self.calendar_auto_file(),
            )
        } else {
            calendar::check_for_task(
                task.calendar_id.as_deref(),
                task.calendar_day_type,
                task.trigger.is_once(),
                scheduled_instant,
                self.calendar_local_file(),
                self.calendar_auto_file(),
            )
        };
        let is_out_of_coverage_failure = trigger_kind == TriggerKind::Scheduled
            && cal_check.as_ref().is_some_and(|c| {
                c.status == CalendarStatus::Error && c.reason == CalendarReason::CalendarOutOfCoverage
            });

        let result = if trigger_kind == TriggerKind::Scheduled
            && cal_check.as_ref().is_some_and(|c| c.status == CalendarStatus::Error)
        {
            DispatchResult::failed(cal_check.as_ref().map(CalendarCheck::localized_summary).unwrap_or_default())
        } else if trigger_kind == TriggerKind::Scheduled && cal_check.as_ref().is_some_and(|c| c.matches == Some(false)) {
            DispatchResult {
                outcome: RunOutcome::SkippedCalendar,
                message_id: None,
                pane_id: None,
                detail: cal_check.as_ref().map(CalendarCheck::localized_summary).unwrap_or_default(),
            }
        } else if let Some(pre) = task.precondition.as_ref().filter(|p| p.enabled && !skip_precondition) {
            let tz = self.runtime_time_zone_identifier(&task);
            let options = self.config.lock().precondition.clone();
            match self
                .host
                .evaluate_precondition(&task, &pre.script, trigger_kind, scheduled_instant, &tz, &options)
                .await
            {
                PreconditionResult::Pass => self.dispatch(&task, trigger_kind, cal_check.clone(), scheduled_instant).await,
                PreconditionResult::Skip { detail } => DispatchResult {
                    outcome: RunOutcome::SkippedPrecondition,
                    message_id: None,
                    pane_id: None,
                    detail,
                },
                PreconditionResult::Failed { detail } => DispatchResult::failed(detail),
            }
        } else {
            self.dispatch(&task, trigger_kind, cal_check.clone(), scheduled_instant).await
        };

        let finished_at = now_override.unwrap_or_else(|| self.now());
        let scheduled_for = (trigger_kind == TriggerKind::Scheduled).then_some(scheduled_instant);
        let completed_at =
            (result.outcome == RunOutcome::Completed || result.outcome.is_failure()).then_some(finished_at);

        let mut all = self.tasks();
        let task_idx = all.iter().position(|t| t.id == task.id);
        let mut assigned_run_number: Option<i64> = None;
        let mut failure_alert_task: Option<ScheduledTask> = None;
        let mut out_of_coverage_context: Option<ScheduleCalendarAlertContext> = None;
        if let Some(idx) = task_idx {
            let updated = &mut all[idx];
            match result.outcome {
                RunOutcome::Dispatched => {
                    updated.stats.dispatched += 1;
                    assigned_run_number = Some(updated.stats.dispatched);
                }
                RunOutcome::Completed => {
                    updated.stats.dispatched += 1;
                    updated.stats.completed += 1;
                    updated.stats.consecutive_failures = 0;
                    updated.stats.failure_alert_sent_at = None;
                    assigned_run_number = Some(updated.stats.dispatched);
                }
                RunOutcome::Failed | RunOutcome::TimedOut | RunOutcome::Interrupted => {
                    updated.stats.failed += 1;
                    updated.stats.consecutive_failures += 1;
                }
                RunOutcome::SkippedCalendar | RunOutcome::SkippedPrecondition | RunOutcome::SkippedOverlap => {
                    updated.stats.skipped += 1;
                }
                RunOutcome::Missed => {
                    updated.stats.missed += 1;
                    updated.stats.last_missed_at = Some(scheduled_for.unwrap_or(finished_at));
                }
            }
            if trigger_kind == TriggerKind::Scheduled {
                if let Some(check) = &cal_check {
                    if is_out_of_coverage_failure {
                        if updated.stats.calendar_out_of_coverage_alert_sent_at.is_none() {
                            let resolved = calendar::resolve_detailed(
                                &check.calendar,
                                self.calendar_local_file(),
                                self.calendar_auto_file(),
                            )
                            .ok();
                            let localized = check.display_names.as_ref().map(|n| n.localized()).unwrap_or_default();
                            let display = if localized.is_empty() { check.calendar.clone() } else { localized };
                            out_of_coverage_context = Some(ScheduleCalendarAlertContext {
                                kind: CalendarAlertKind::OutOfCoverage,
                                calendar_id: check.calendar.clone(),
                                calendar_display_name: display,
                                coverage_end: resolved.as_ref().map(|r| r.definition.coverage.end.clone()),
                                days_remaining: None,
                                affected_tasks: vec![updated.clone()],
                                out_of_coverage_date: check.date.clone(),
                                auto_update_enabled: self.host.settings().calendar_auto_update,
                                calendar_source: resolved.map(|r| r.source),
                            });
                        }
                    } else if matches!(check.status, CalendarStatus::Working | CalendarStatus::Rest) {
                        updated.stats.calendar_out_of_coverage_alert_sent_at = None;
                    }
                }
            }
            updated.last_run_at = Some(finished_at);
            updated.last_run_outcome = Some(result.outcome);
            updated.last_run_summary = Some(result.detail.clone());
            updated.updated_at = finished_at;
            if trigger_kind == TriggerKind::Scheduled {
                let reference = finished_at.max(scheduled_instant);
                self.advance_schedule(updated, reference);
            }
            let threshold = self.failure_threshold();
            if result.outcome.is_failure()
                && updated.stats.consecutive_failures >= threshold
                && updated.stats.failure_alert_sent_at.is_none()
            {
                failure_alert_task = Some(updated.clone());
            }
        }

        let mut record =
            ScheduleRunRecord::new(task.id.clone(), task.name.clone(), started_at, finished_at, trigger_kind, result.outcome);
        record.scheduled_for = scheduled_for;
        record.completed_at = completed_at;
        record.run_number = assigned_run_number;
        record.calendar_check = cal_check;
        record.message_id = result.message_id.clone();
        record.pane_id = result.pane_id.clone();
        record.detail = result.detail.clone();
        self.store.lock().append_run(record.clone());
        self.host.on_runs_changed();

        if result.outcome == RunOutcome::Dispatched && task.delivery_mode == DeliveryMode::LaunchAgent {
            let mut store = self.store.lock();
            let mut active = store.active_runs().to_vec();
            active.push(ScheduleActiveRun {
                run_id: record.id.clone(),
                task_id: task.id.clone(),
                task_name: task.name.clone(),
                pane_id: result.pane_id.clone(),
                message_id: result.message_id.clone(),
                started_at,
                dispatched_at: Some(finished_at),
                scheduled_for,
                trigger_kind,
                run_number: assigned_run_number,
                has_observed_working: false,
                blocked_since: None,
                blocked_reminder_sent: false,
            });
            store.replace_active_runs(active);
        } else if task.delivery_mode == DeliveryMode::LaunchAgent && result.outcome.is_tab_cleanup_eligible() {
            // If dispatch failed after creating a tab that had to stay open (e.g. an agent already
            // started before the topic card failed), track it so it enters idle auto-close.
            if let Some(pane_id) = result.pane_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                self.track_settled_tab(ScheduleSettledTab::new(
                    record.id.clone(),
                    task.id.clone(),
                    result.message_id.clone(),
                    pane_id,
                    result.outcome,
                    finished_at,
                    Some(finished_at),
                    None,
                ));
            }
        }
        if task_idx.is_some() {
            self.persist_tasks(all);
        }
        if let Some(context) = out_of_coverage_context {
            let at = now_override.unwrap_or_else(|| self.now());
            self.deliver_out_of_coverage_alert_if_needed(context, &task.id, at).await;
        }
        if let Some(alert_task) = failure_alert_task {
            let context = self.make_failure_alert_context(&alert_task);
            let at = now_override.unwrap_or_else(|| self.now());
            self.deliver_failure_alert_if_needed(context, at).await;
        }
        record
    }

    async fn dispatch(
        &self,
        task: &ScheduledTask,
        trigger_kind: TriggerKind,
        calendar_check: Option<CalendarCheck>,
        scheduled_at: DateTime<Utc>,
    ) -> DispatchResult {
        let request = DispatchRequest {
            task: task.clone(),
            trigger_kind,
            calendar_check,
            scheduled_at,
            run_number: self.next_dispatched_run_number(&task.id),
            time_zone_id: self.runtime_time_zone_identifier(task),
        };
        self.host.dispatch(request).await
    }

    // MARK: - Settled tabs

    /// Finds the tabs of settled runs among the live blocks (after a restart, the blocks the
    /// sessions restored) and records them for idle close. True when something changed.
    pub fn reclaim_settled_tabs(&self, at: Option<DateTime<Utc>>, persist: bool) -> bool {
        let candidates = self.host.live_scheduled_panes();
        if candidates.is_empty() {
            return false;
        }
        let runs = self.runs();
        let active = self.active_runs();
        let active_run_ids: HashSet<String> = active.iter().map(|r| r.run_id.clone()).collect();
        let active_panes: HashSet<String> = active.iter().filter_map(|r| r.pane_id.clone()).collect();
        let mut changed = false;
        {
            let mut state = self.state.lock();
            let tabs = &mut state.settled_tabs;
            for candidate in candidates {
                if active_panes.contains(&candidate.pane_id) {
                    continue;
                }
                let task_id = candidate.scheduled_task_id.as_deref().map(str::trim).unwrap_or("").to_string();
                let mut matched_by_topic = false;
                if !task_id.is_empty() {
                    let mut root_ids: Vec<String> = Vec::new();
                    let primary = candidate.root_message_id.trim().to_string();
                    if !primary.is_empty() {
                        root_ids.push(primary.clone());
                    }
                    for extra in &candidate.all_root_message_ids {
                        let t = extra.trim().to_string();
                        if !t.is_empty() && !root_ids.contains(&t) {
                            root_ids.push(t);
                        }
                    }
                    if !root_ids.is_empty() {
                        let in_roots = |root: &Option<String>| root.as_ref().is_some_and(|r| root_ids.contains(r));
                        let matching = runs.iter().find(|run| {
                            run.task_id == task_id
                                && run
                                    .message_id
                                    .as_deref()
                                    .map(str::trim)
                                    .is_some_and(|m| !m.is_empty() && root_ids.iter().any(|r| r == m))
                        });
                        if let Some(matching) = matching {
                            matched_by_topic = true;
                            if !matching.outcome.is_tab_cleanup_eligible() || active_run_ids.contains(&matching.id) {
                                continue;
                            }
                            let resolved_root = matching.message_id.as_deref().map(str::trim).filter(|s| !s.is_empty());
                            let canonical_root =
                                resolved_root.map(String::from).or_else(|| (!primary.is_empty()).then(|| primary.clone()));
                            let existing_idx = tabs
                                .iter()
                                .position(|e| e.run_id == matching.id || (e.task_id == task_id && in_roots(&e.root_message_id)))
                                .or_else(|| tabs.iter().position(|e| e.pane_id == candidate.pane_id && e.task_id == task_id));
                            if let Some(idx) = existing_idx {
                                let before = tabs[idx].clone();
                                let mut updated = before.clone();
                                updated.pane_id = candidate.pane_id.clone();
                                if updated.root_message_id.as_deref().is_none_or(str::is_empty) {
                                    updated.root_message_id = canonical_root.clone();
                                }
                                updated.outcome = matching.outcome;
                                updated.missing_since = None;
                                if updated != before {
                                    tabs[idx] = updated.clone();
                                    changed = true;
                                }
                                let kept = updated.run_id.clone();
                                let count = tabs.len();
                                tabs.retain(|other| {
                                    !(other.run_id != kept
                                        && (other.pane_id == candidate.pane_id
                                            || other.run_id == matching.id
                                            || (other.task_id == task_id && in_roots(&other.root_message_id))))
                                });
                                if tabs.len() != count {
                                    changed = true;
                                }
                            } else {
                                let baseline = matching.completed_at.unwrap_or(matching.finished_at);
                                let created = ScheduleSettledTab::new(
                                    matching.id.clone(),
                                    matching.task_id.clone(),
                                    canonical_root,
                                    candidate.pane_id.clone(),
                                    matching.outcome,
                                    baseline,
                                    Some(baseline),
                                    None,
                                );
                                tabs.retain(|e| e.pane_id != candidate.pane_id && e.run_id != created.run_id);
                                tabs.push(created);
                                let len = tabs.len();
                                if len > MAX_PERSISTED_SETTLED_TABS {
                                    tabs.drain(0..len - MAX_PERSISTED_SETTLED_TABS);
                                }
                                changed = true;
                            }
                        } else if let Some(idx) = tabs.iter().position(|e| {
                            e.task_id == task_id
                                && e.outcome.is_tab_cleanup_eligible()
                                && in_roots(&e.root_message_id)
                                && !active_run_ids.contains(&e.run_id)
                        }) {
                            matched_by_topic = true;
                            let before = tabs[idx].clone();
                            let mut updated = before.clone();
                            updated.pane_id = candidate.pane_id.clone();
                            updated.missing_since = None;
                            if updated != before {
                                tabs[idx] = updated.clone();
                                changed = true;
                            }
                            let kept = updated.run_id.clone();
                            let count = tabs.len();
                            tabs.retain(|o| !(o.run_id != kept && o.pane_id == candidate.pane_id));
                            if tabs.len() != count {
                                changed = true;
                            }
                        }
                    }
                }
                if !matched_by_topic {
                    if let Some(prev) = candidate.restored_from_pane_id.as_deref() {
                        if let Some(idx) = tabs.iter().position(|e| {
                            e.pane_id.eq_ignore_ascii_case(prev)
                                && e.outcome.is_tab_cleanup_eligible()
                                && !active_run_ids.contains(&e.run_id)
                        }) {
                            let before = tabs[idx].clone();
                            let mut updated = before.clone();
                            updated.pane_id = candidate.pane_id.clone();
                            updated.missing_since = None;
                            if updated != before {
                                tabs[idx] = updated.clone();
                                changed = true;
                            }
                            let kept = updated.run_id.clone();
                            let count = tabs.len();
                            tabs.retain(|o| !(o.run_id != kept && o.pane_id.eq_ignore_ascii_case(&candidate.pane_id)));
                            if tabs.len() != count {
                                changed = true;
                            }
                        }
                    }
                }
            }
        }
        if changed && persist {
            let at = at.unwrap_or_else(|| self.now());
            self.persist_settled_tabs_immediately(at, false);
        }
        changed
    }

    /// Closes the single-pane, idle tabs of settled runs once they were idle for the task's (or
    /// the default) idle hours; prunes entries whose block stayed gone past the expiry window.
    pub async fn evaluate_idle_tab_cleanup(&self, at: Option<DateTime<Utc>>) {
        let current = at.unwrap_or_else(|| self.now());
        let mut structural_change = self.reclaim_settled_tabs(Some(current), false);
        if self.state.lock().settled_tabs.is_empty() {
            if structural_change {
                self.persist_settled_tabs_immediately(current, false);
            }
            return;
        }
        let settings = self.host.settings();
        let config = self.config.lock().clone();
        let default_hours = settings.tab_idle_close_hours;
        let missing_expiry = config.missing_settled_tab_expiry_interval.max(0.0);
        let grace = config.restored_pane_output_grace_interval.max(0.0);
        let candidate_ids: Vec<String> = self.state.lock().settled_tabs.iter().map(|t| t.run_id.clone()).collect();
        let mut activity_changed = false;

        for run_id in candidate_ids {
            let Some(mut entry) = self.state.lock().settled_tabs.iter().find(|t| t.run_id == run_id).cloned() else {
                continue;
            };
            if self.has_active_run_for_pane(&entry.pane_id)
                || self.store.lock().active_runs().iter().any(|r| r.run_id == entry.run_id)
            {
                continue;
            }
            let Some(snapshot) = self.host.inspect_tab(&entry.pane_id) else {
                let mut state = self.state.lock();
                if let Some(idx) = state.settled_tabs.iter().position(|t| t.run_id == run_id) {
                    match state.settled_tabs[idx].missing_since {
                        Some(since) => {
                            if seconds_between(current, since) >= missing_expiry {
                                state.settled_tabs.remove(idx);
                                structural_change = true;
                            }
                        }
                        None => {
                            state.settled_tabs[idx].missing_since = Some(current);
                            structural_change = true;
                        }
                    }
                }
                continue;
            };
            if entry.missing_since.is_some() {
                entry.missing_since = None;
                if let Some(tab) = self.state.lock().settled_tabs.iter_mut().find(|t| t.run_id == run_id) {
                    tab.missing_since = None;
                }
                structural_change = true;
            }
            let effective = tab_cleanup::effective_last_activity_at(entry.last_activity_at, &snapshot, current, grace);
            if effective > entry.last_activity_at {
                if let Some(tab) = self.state.lock().settled_tabs.iter_mut().find(|t| t.run_id == run_id) {
                    tab.last_activity_at = effective;
                }
                entry.last_activity_at = effective;
                activity_changed = true;
            }
            let task_override = self
                .store
                .lock()
                .tasks()
                .iter()
                .find(|t| t.id == entry.task_id)
                .and_then(|t| t.tab_idle_close_hours);
            let decision = tab_cleanup::evaluate(&TabCleanupInput {
                run_outcome: entry.outcome,
                is_scheduler_created_pane: true,
                pane_count_in_tab: snapshot.pane_count_in_tab,
                activity_state: snapshot.activity_state,
                last_activity_at: effective,
                now: current,
                task_tab_idle_close_hours: task_override,
                default_tab_idle_close_hours: default_hours,
                is_awaiting_restore_stabilization: snapshot.is_awaiting_restore_stabilization,
                has_busy_foreground_process: snapshot.has_busy_foreground_process,
            });
            if decision.should_close() && self.host.close_tab(&entry.pane_id).await {
                self.state.lock().settled_tabs.retain(|t| t.run_id != run_id && t.pane_id != entry.pane_id);
                structural_change = true;
            }
        }

        let pending = self.state.lock().has_pending_settled_tabs_persist;
        if structural_change {
            self.persist_settled_tabs_immediately(current, activity_changed || pending);
        } else if activity_changed || pending {
            let due = {
                let mut state = self.state.lock();
                if activity_changed {
                    state.has_pending_settled_tabs_persist = true;
                }
                let interval = config.settled_tabs_activity_persist_interval.max(0.0);
                match state.last_settled_tabs_activity_persist_at {
                    Some(last) => seconds_between(current, last) >= interval,
                    None => true,
                }
            };
            if due {
                self.persist_settled_tabs_immediately(current, true);
            }
        }
    }

    // MARK: - Startup reconciliation

    fn reconcile_startup_state(&self, current: DateTime<Utc>) -> Vec<ScheduleFailureAlertContext> {
        let mut all_tasks = self.tasks();
        let mut tasks_changed = false;
        let mut runs_changed = false;
        let mut pending_alert_ids: Vec<String> = Vec::new();
        let threshold = self.failure_threshold();
        let startup_timeout = self.config.lock().agent_startup_timeout;

        let active = self.active_runs();
        if !active.is_empty() {
            let mut remaining = Vec::new();
            let mut active_changed = false;
            for mut run in active {
                let mut keep = false;
                if let Some(pane) = run.pane_id.as_deref() {
                    match self.host.probe_pane(pane) {
                        PaneActivityProbeResult::Activity(state) if state != AgentActivityState::Exited => {
                            keep = true;
                            if state == AgentActivityState::Working && !run.has_observed_working {
                                run.has_observed_working = true;
                                active_changed = true;
                            }
                        }
                        // The next look completes it.
                        PaneActivityProbeResult::Finished => keep = true,
                        PaneActivityProbeResult::AwaitingAgent => {
                            let reference = run.dispatched_at.unwrap_or(run.started_at);
                            if seconds_between(current, reference) < startup_timeout {
                                keep = true;
                            }
                        }
                        _ => {}
                    }
                }
                if keep {
                    remaining.push(run);
                    continue;
                }
                active_changed = true;
                runs_changed = true;
                let detail = fugue_conversations::i18n::l("Interrupted when Fugue restarted.");
                self.settle_run_record(&run, RunOutcome::Interrupted, &detail, current);
                if let Some(pane) = run.pane_id.clone() {
                    let root = self.root_message_for(&run);
                    self.track_settled_tab(ScheduleSettledTab::new(
                        run.run_id.clone(),
                        run.task_id.clone(),
                        root,
                        pane,
                        RunOutcome::Interrupted,
                        current,
                        Some(current),
                        None,
                    ));
                }
                if let Some(task) = all_tasks.iter_mut().find(|t| t.id == run.task_id) {
                    apply_settlement_to_task(task, RunOutcome::Interrupted, &detail, current);
                    tasks_changed = true;
                    if task.stats.consecutive_failures >= threshold
                        && task.stats.failure_alert_sent_at.is_none()
                        && !pending_alert_ids.contains(&task.id)
                    {
                        pending_alert_ids.push(task.id.clone());
                    }
                }
            }
            if active_changed {
                self.store.lock().replace_active_runs(remaining);
            }
        }

        self.reclaim_settled_tabs(Some(current), true);

        let mut startup_missed: Vec<(String, ScheduleMissedAlertItem)> = Vec::new();
        for idx in 0..all_tasks.len() {
            if all_tasks[idx].state != TaskState::Active {
                continue;
            }
            let mut task = all_tasks[idx].clone();
            let Some(scheduled_at) = task.next_run_at else {
                if self.fill_missing_next_run(&mut task, current) {
                    all_tasks[idx] = task;
                    tasks_changed = true;
                }
                continue;
            };
            if scheduled_at > current || task.trigger.is_once() || self.has_active_run(&task.id) {
                continue;
            }
            if let Some(grace) = self.catch_up_grace_window(&task.trigger, scheduled_at) {
                if current - scheduled_at > grace {
                    let record = self.record_missed_occurrence(&mut task, scheduled_at, current);
                    if task.missed_alert {
                        let key = self.host.missed_alert_destination_key(&task);
                        startup_missed.push((
                            key,
                            ScheduleMissedAlertItem {
                                run_id: record.id.clone(),
                                task: task.clone(),
                                scheduled_for: scheduled_at,
                                next_run_at: task.next_run_at,
                                recorded_at: current,
                            },
                        ));
                    }
                    all_tasks[idx] = task;
                    tasks_changed = true;
                    runs_changed = true;
                }
            }
        }
        if !startup_missed.is_empty() {
            self.enqueue_startup_missed_alerts(startup_missed);
        }
        if runs_changed {
            self.host.on_runs_changed();
        }
        if tasks_changed {
            self.persist_tasks(all_tasks);
        }
        let tasks = self.tasks();
        pending_alert_ids
            .iter()
            .filter_map(|id| tasks.iter().find(|t| &t.id == id))
            .map(|t| self.make_failure_alert_context(t))
            .collect()
    }

    fn fill_missing_next_runs(&self, reference: DateTime<Utc>) {
        let mut all = self.tasks();
        let mut changed = false;
        for task in all.iter_mut() {
            if task.state == TaskState::Active && task.next_run_at.is_none() && self.fill_missing_next_run(task, reference) {
                changed = true;
            }
        }
        if changed {
            self.persist_tasks(all);
        }
    }

    fn fill_missing_next_run(&self, task: &mut ScheduledTask, reference: DateTime<Utc>) -> bool {
        if let super::types::ScheduleTrigger::Once { at } = &task.trigger {
            if task.next_run_at != Some(*at) {
                task.next_run_at = Some(*at);
                return true;
            }
            return false;
        }
        let next = self.next_eligible(&task.trigger, reference, task.calendar_id.as_deref(), task.calendar_day_type).0;
        if next != task.next_run_at {
            task.next_run_at = next;
            return true;
        }
        false
    }

    fn advance_schedule(&self, task: &mut ScheduledTask, reference: DateTime<Utc>) {
        if task.trigger.is_once() {
            task.state = TaskState::Completed;
            task.next_run_at = None;
        } else {
            task.next_run_at =
                self.next_eligible(&task.trigger, reference, task.calendar_id.as_deref(), task.calendar_day_type).0;
        }
    }

    fn record_scheduled_overlap_skip(&self, task: &mut ScheduledTask, scheduled_at: DateTime<Utc>, current: DateTime<Utc>) {
        let detail = fugue_conversations::i18n::l("Skipped because the previous run is still in progress.");
        let mut record = ScheduleRunRecord::new(
            task.id.clone(),
            task.name.clone(),
            current,
            current,
            TriggerKind::Scheduled,
            RunOutcome::SkippedOverlap,
        );
        record.scheduled_for = Some(scheduled_at);
        record.detail = detail.clone();
        self.store.lock().append_run(record);
        task.stats.skipped += 1;
        task.last_run_at = Some(current);
        task.last_run_outcome = Some(RunOutcome::SkippedOverlap);
        task.last_run_summary = Some(detail);
        task.updated_at = current;
        self.advance_schedule(task, current.max(scheduled_at));
    }

    fn record_manual_overlap_skip(&self, task: &ScheduledTask, current: DateTime<Utc>) -> ScheduleRunRecord {
        let detail = fugue_conversations::i18n::l("Skipped because the previous run is still in progress.");
        let mut record = ScheduleRunRecord::new(
            task.id.clone(),
            task.name.clone(),
            current,
            current,
            TriggerKind::Manual,
            RunOutcome::SkippedOverlap,
        );
        record.detail = detail.clone();
        self.store.lock().append_run(record.clone());
        self.host.on_runs_changed();
        let mut all = self.tasks();
        if let Some(t) = all.iter_mut().find(|t| t.id == task.id) {
            t.stats.skipped += 1;
            t.last_run_at = Some(current);
            t.last_run_outcome = Some(RunOutcome::SkippedOverlap);
            t.last_run_summary = Some(detail);
            t.updated_at = current;
            self.persist_tasks(all);
        }
        record
    }

    fn record_missed_occurrence(
        &self,
        task: &mut ScheduledTask,
        scheduled_at: DateTime<Utc>,
        current: DateTime<Utc>,
    ) -> ScheduleRunRecord {
        let tz = self.host.system_time_zone().tz;
        let formatted = super::cron::format_local_timestamp(scheduled_at, tz);
        let detail = fugue_conversations::lf!("Missed scheduled fire time %@ (exceeded catch-up window).", formatted);
        let mut record =
            ScheduleRunRecord::new(task.id.clone(), task.name.clone(), current, current, TriggerKind::Scheduled, RunOutcome::Missed);
        record.scheduled_for = Some(scheduled_at);
        record.detail = detail;
        self.store.lock().append_run(record.clone());
        task.stats.missed += 1;
        task.stats.last_missed_at = Some(scheduled_at);
        task.next_run_at = self.next_eligible(&task.trigger, current, task.calendar_id.as_deref(), task.calendar_day_type).0;
        task.updated_at = current;
        record
    }

    fn settle_run_record(&self, run: &ScheduleActiveRun, outcome: RunOutcome, detail: &str, settled_at: DateTime<Utc>) {
        let mut store = self.store.lock();
        let updated = store.update_run(&run.run_id, |record| {
            record.outcome = outcome;
            record.completed_at = Some(settled_at);
            record.finished_at = settled_at;
            record.detail = detail.to_string();
        });
        if updated.is_none() {
            let mut record = ScheduleRunRecord::new(
                run.task_id.clone(),
                run.task_name.clone(),
                run.started_at,
                settled_at,
                run.trigger_kind,
                outcome,
            );
            record.id = run.run_id.clone();
            record.scheduled_for = run.scheduled_for;
            record.completed_at = Some(settled_at);
            record.run_number = run.run_number;
            record.message_id = run.message_id.clone();
            record.pane_id = run.pane_id.clone();
            record.detail = detail.to_string();
            store.append_run(record);
        }
    }

    fn make_failure_alert_context(&self, task: &ScheduledTask) -> ScheduleFailureAlertContext {
        let threshold = self.failure_threshold();
        let recent: Vec<ScheduleRunRecord> = self
            .store
            .lock()
            .runs()
            .iter()
            .filter(|r| r.task_id == task.id && r.outcome.is_failure())
            .take(3)
            .cloned()
            .collect();
        ScheduleFailureAlertContext {
            task: task.clone(),
            consecutive_failures: task.stats.consecutive_failures,
            threshold,
            recent_failures: recent,
        }
    }

    async fn deliver_failure_alert_if_needed(&self, context: ScheduleFailureAlertContext, alert_time: DateTime<Utc>) {
        let task_id = context.task.id.clone();
        if !self.host.send_failure_alert(context).await {
            return;
        }
        let threshold = self.failure_threshold();
        let mut all = self.tasks();
        let Some(task) = all.iter_mut().find(|t| t.id == task_id) else { return };
        if task.stats.consecutive_failures < threshold {
            return;
        }
        task.stats.failure_alert_sent_at = Some(alert_time);
        task.updated_at = alert_time;
        self.persist_tasks(all);
    }

    async fn deliver_out_of_coverage_alert_if_needed(
        &self,
        context: ScheduleCalendarAlertContext,
        task_id: &str,
        alert_time: DateTime<Utc>,
    ) {
        if !self.host.send_calendar_alert(context).await {
            return;
        }
        let mut all = self.tasks();
        let Some(task) = all.iter_mut().find(|t| t.id == task_id) else { return };
        task.stats.calendar_out_of_coverage_alert_sent_at = Some(alert_time);
        task.updated_at = alert_time;
        self.persist_tasks(all);
    }

    async fn deliver_blocked_reminder_if_needed(&self, context: ScheduleBlockedReminderContext) {
        let run_id = context.active_run.run_id.clone();
        if !self.host.send_blocked_reminder(context).await {
            return;
        }
        let mut store = self.store.lock();
        let mut active = store.active_runs().to_vec();
        if let Some(run) = active.iter_mut().find(|r| r.run_id == run_id) {
            run.blocked_reminder_sent = true;
            store.replace_active_runs(active);
        }
    }

    // MARK: - Missed alerts

    fn enqueue_tick_missed_alert(
        &self,
        task: &ScheduledTask,
        record: &ScheduleRunRecord,
        scheduled_at: DateTime<Utc>,
        recorded_at: DateTime<Utc>,
    ) {
        let key = self.host.missed_alert_destination_key(task);
        let context = ScheduleMissedAlertContext {
            source: MissedAlertSource::Tick,
            items: vec![ScheduleMissedAlertItem {
                run_id: record.id.clone(),
                task: task.clone(),
                scheduled_for: scheduled_at,
                next_run_at: task.next_run_at,
                recorded_at,
            }],
            destination_key: key,
        };
        self.state.lock().pending_missed_alerts.push(PendingMissedAlert {
            id: record.id.clone(),
            context,
            attempts: 0,
            in_flight: false,
            awaiting_next_tick_retry: false,
        });
    }

    fn enqueue_startup_missed_alerts(&self, entries: Vec<(String, ScheduleMissedAlertItem)>) {
        let mut ordered: Vec<String> = Vec::new();
        let mut grouped: HashMap<String, Vec<ScheduleMissedAlertItem>> = HashMap::new();
        for (key, item) in entries {
            if !grouped.contains_key(&key) {
                ordered.push(key.clone());
            }
            grouped.entry(key).or_default().push(item);
        }
        let mut state = self.state.lock();
        for key in ordered {
            let Some(items) = grouped.remove(&key).filter(|i| !i.is_empty()) else { continue };
            state.pending_missed_alerts.push(PendingMissedAlert {
                id: format!("startup-{}", uuid::Uuid::new_v4().to_string().to_lowercase()),
                context: ScheduleMissedAlertContext {
                    source: MissedAlertSource::StartupReconciliation,
                    items,
                    destination_key: key,
                },
                attempts: 0,
                in_flight: false,
                awaiting_next_tick_retry: false,
            });
        }
    }

    fn mark_retryable_missed_alerts_ready(&self) {
        for alert in self.state.lock().pending_missed_alerts.iter_mut() {
            if !alert.in_flight && alert.awaiting_next_tick_retry {
                alert.awaiting_next_tick_retry = false;
            }
        }
    }

    /// Sends the queued missed alerts in the background (a slow send never holds up a tick).
    fn launch_eligible_missed_alert_sends(&self) -> bool {
        let mut launched = false;
        let mut to_send: Vec<(String, ScheduleMissedAlertContext)> = Vec::new();
        {
            let mut state = self.state.lock();
            for alert in state.pending_missed_alerts.iter_mut() {
                if alert.in_flight || alert.awaiting_next_tick_retry || alert.attempts >= MAX_MISSED_ALERT_SEND_ATTEMPTS {
                    continue;
                }
                alert.in_flight = true;
                alert.attempts += 1;
                to_send.push((alert.id.clone(), alert.context.clone()));
                launched = true;
            }
        }
        for (id, context) in to_send {
            let host = Arc::clone(&self.host);
            let weak = self.weak_self.clone();
            let entry_id = id.clone();
            let handle = tokio::spawn(async move {
                let sent = host.send_missed_alert(context).await;
                if let Some(engine) = weak.upgrade() {
                    engine.handle_missed_alert_send_result(&entry_id, sent);
                }
            });
            self.state.lock().missed_alert_tasks.insert(id, handle);
        }
        launched
    }

    fn handle_missed_alert_send_result(&self, id: &str, sent: bool) {
        let mut state = self.state.lock();
        state.missed_alert_tasks.remove(id);
        let Some(idx) = state.pending_missed_alerts.iter().position(|a| a.id == id) else { return };
        if sent {
            state.pending_missed_alerts.remove(idx);
            return;
        }
        if state.pending_missed_alerts[idx].attempts >= MAX_MISSED_ALERT_SEND_ATTEMPTS {
            let abandoned = state.pending_missed_alerts.remove(idx);
            state.abandoned_missed_alert_count += 1;
            warn!(
                attempts = abandoned.attempts,
                source = abandoned.context.source.raw(),
                tasks = abandoned.context.items.len(),
                "giving up a missed-execution alert"
            );
        } else {
            state.pending_missed_alerts[idx].in_flight = false;
            state.pending_missed_alerts[idx].awaiting_next_tick_retry = true;
        }
    }

    /// Waits for the missed alerts being sent now (tests).
    pub async fn wait_for_in_flight_missed_alerts(&self) {
        loop {
            let handles: Vec<JoinHandle<()>> = {
                let mut state = self.state.lock();
                if state.missed_alert_tasks.is_empty() {
                    return;
                }
                // Keep the ids registered until each task reports back.
                state.missed_alert_tasks.drain().map(|(_, h)| h).collect()
            };
            for handle in handles {
                let _ = handle.await;
            }
        }
    }

    fn persist_tasks(&self, updated: Vec<ScheduledTask>) {
        self.store.lock().replace_tasks(updated);
        self.host.on_tasks_changed();
    }
}

fn find_task_in(tasks: &[ScheduledTask], query: &str) -> Option<ScheduledTask> {
    let needle = query.trim().to_lowercase();
    if needle.is_empty() {
        return None;
    }
    tasks
        .iter()
        .find(|t| t.id.to_lowercase() == needle)
        .or_else(|| tasks.iter().find(|t| t.id.to_lowercase().starts_with(&needle)))
        .or_else(|| tasks.iter().find(|t| t.name.to_lowercase() == needle))
        .or_else(|| tasks.iter().find(|t| t.name.to_lowercase().contains(&needle)))
        .cloned()
}

fn apply_settlement_to_task(task: &mut ScheduledTask, outcome: RunOutcome, detail: &str, settled_at: DateTime<Utc>) {
    match outcome {
        RunOutcome::Completed => {
            task.stats.completed += 1;
            task.stats.consecutive_failures = 0;
            task.stats.failure_alert_sent_at = None;
        }
        RunOutcome::Failed | RunOutcome::TimedOut | RunOutcome::Interrupted => {
            task.stats.failed += 1;
            task.stats.consecutive_failures += 1;
        }
        RunOutcome::SkippedCalendar | RunOutcome::SkippedPrecondition | RunOutcome::SkippedOverlap => {
            task.stats.skipped += 1;
        }
        RunOutcome::Missed => {
            task.stats.missed += 1;
            task.stats.last_missed_at = Some(settled_at);
        }
        RunOutcome::Dispatched => {}
    }
    task.last_run_at = Some(settled_at);
    task.last_run_outcome = Some(outcome);
    task.last_run_summary = Some(detail.to_string());
    task.updated_at = settled_at;
}
