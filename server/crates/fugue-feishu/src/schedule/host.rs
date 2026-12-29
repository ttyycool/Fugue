//! What the schedule engine needs from the server around it: the closures the Mac app injected
//! into `FeishuScheduleEngine` (`scheduledDispatcher`, `paneActivityProbe`, the alert senders,
//! the providers, `tabCleanupInspector`, `tabCloser`, `liveScheduledPaneProvider`,
//! `preconditionEvaluator`), as one trait. fugue-server implements it in `service.rs` (agent
//! launch, Feishu topics and cards); tests implement it with fakes.

use super::calendar_update::{default_fetcher, CalendarFetcher};
use super::model::{
    PaneActivityProbeResult, RunOutcome, ScheduleBlockedReminderContext, ScheduleCalendarAlertContext,
    ScheduleFailureAlertContext, ScheduleLiveBoundPane, ScheduleMissedAlertContext, ScheduledTask, TriggerKind,
};
use super::precondition::{self, PreconditionOptions, PreconditionResult};
use super::tab_cleanup::TabCleanupSnapshot;
use super::timezone::NamedTimeZone;
use super::types::{CalendarCheck, LauncherAgent, ScheduleSettings};
use chrono::{DateTime, Utc};
use std::future::Future;

/// One occurrence to start (`scheduledDispatcher`'s arguments, plus what the Swift dispatcher
/// asked the engine for: the run number and the task's time zone).
#[derive(Debug, Clone)]
pub struct DispatchRequest {
    pub task: ScheduledTask,
    pub trigger_kind: TriggerKind,
    pub calendar_check: Option<CalendarCheck>,
    /// When the occurrence was due (now for a manual run).
    pub scheduled_at: DateTime<Utc>,
    /// `nextDispatchedRunNumber`: the number this run gets if it is dispatched.
    pub run_number: i64,
    /// `runtimeTimeZoneIdentifier(for:)`: the task's time zone (the agent's `TZ`).
    pub time_zone_id: String,
}

/// What became of a dispatch (`FeishuScheduleEngine.DispatchResult`).
#[derive(Debug, Clone, PartialEq)]
pub struct DispatchResult {
    pub outcome: RunOutcome,
    /// The Feishu message of the run (its topic root, or the reminder card).
    pub message_id: Option<String>,
    /// The block the agent runs in (`launchAgent`).
    pub pane_id: Option<String>,
    pub detail: String,
}

impl DispatchResult {
    pub fn failed(detail: impl Into<String>) -> Self {
        Self { outcome: RunOutcome::Failed, message_id: None, pane_id: None, detail: detail.into() }
    }
}

/// `FeishuScheduleDedicatedWorkspaceStatus`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DedicatedWorkspaceStatus {
    pub session_id: Option<String>,
    pub is_open: bool,
}

pub trait ScheduleHost: Send + Sync + 'static {
    /// The bridge's scheduler settings now (default target and time zone, idle-close hours, max
    /// run hours, failure alert threshold, calendar auto update...).
    fn settings(&self) -> ScheduleSettings;

    /// Whether the Feishu bridge is on and configured (the Swift `isFeishuScheduleActive`).
    fn bridge_active(&self) -> bool {
        true
    }

    fn now(&self) -> DateTime<Utc> {
        Utc::now()
    }

    /// The machine's time zone (`systemTimeZoneProvider`).
    fn system_time_zone(&self) -> NamedTimeZone {
        NamedTimeZone::system()
    }

    /// Starts one occurrence (`scheduledDispatcher`).
    fn dispatch(&self, request: DispatchRequest) -> impl Future<Output = DispatchResult> + Send;

    /// What a run's block is doing (`paneActivityProbe`).
    fn probe_pane(&self, pane_id: &str) -> PaneActivityProbeResult;

    fn send_failure_alert(&self, context: ScheduleFailureAlertContext) -> impl Future<Output = bool> + Send;
    fn send_blocked_reminder(&self, context: ScheduleBlockedReminderContext) -> impl Future<Output = bool> + Send;
    fn send_calendar_alert(&self, context: ScheduleCalendarAlertContext) -> impl Future<Output = bool> + Send;
    fn send_missed_alert(&self, context: ScheduleMissedAlertContext) -> impl Future<Output = bool> + Send;

    /// Groups startup missed alerts by where they go (`missedAlertDestinationKeyProvider`;
    /// the Swift default is the task's target resolved against the default target).
    fn missed_alert_destination_key(&self, task: &ScheduledTask) -> String {
        task.target.resolved(&self.settings().default_target).json_value()
    }

    /// Refuses a group target (`groupTargetValidator`): a message, or None to allow it.
    fn validate_group_target(&self, _chat_id: &str) -> Option<String> {
        None
    }

    /// The tab of a finished run's block, for idle close (`tabCleanupInspector`); None when the
    /// block is gone.
    fn inspect_tab(&self, pane_id: &str) -> Option<TabCleanupSnapshot>;

    /// Closes the tab the scheduler opened for `pane_id` (`tabCloser`); true when closed.
    fn close_tab(&self, pane_id: &str) -> impl Future<Output = bool> + Send;

    /// Live blocks bound to Feishu topics, to find settled tabs again after a restart
    /// (`liveScheduledPaneProvider`).
    fn live_scheduled_panes(&self) -> Vec<ScheduleLiveBoundPane> {
        Vec::new()
    }

    /// Runs a task's precondition script (`preconditionEvaluator`; by default
    /// `precondition::run` in the task's working directory).
    fn evaluate_precondition(
        &self,
        task: &ScheduledTask,
        script: &str,
        trigger_kind: TriggerKind,
        fire_at: DateTime<Utc>,
        time_zone_id: &str,
        options: &PreconditionOptions,
    ) -> impl Future<Output = PreconditionResult> + Send {
        let script = script.to_string();
        let working_directory = task.working_directory.clone();
        let task_id = task.id.clone();
        let task_name = task.name.clone();
        let time_zone_id = time_zone_id.to_string();
        let options = options.clone();
        async move {
            precondition::run(
                &script,
                &working_directory,
                &task_id,
                &task_name,
                fire_at,
                trigger_kind,
                Some(time_zone_id.as_str()),
                &options,
            )
            .await
        }
    }

    /// Fetches holiday calendars for the auto-updater.
    fn calendar_fetcher(&self) -> CalendarFetcher {
        default_fetcher()
    }

    /// The agent a new task gets when none is named (`defaultLauncherAgent`).
    fn default_launcher_agent(&self) -> LauncherAgent {
        LauncherAgent::Claude
    }

    /// Takes new scheduler settings (`fugue feishu schedule.defaults`): the server keeps them.
    fn apply_settings(&self, _settings: ScheduleSettings) {}

    /// The dedicated schedule workspace: its session id, if one was made, and whether it is open.
    fn dedicated_workspace_status(&self) -> DedicatedWorkspaceStatus {
        DedicatedWorkspaceStatus::default()
    }

    /// The tasks changed (`onTasksChanged`).
    fn on_tasks_changed(&self) {}

    /// The run records changed (`onRunsChanged`).
    fn on_runs_changed(&self) {}
}
