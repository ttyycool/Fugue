//! A host for tests of the engine and of what drives it: every callback a closure, the clock set
//! by hand.

use super::calendar_update::{CalendarFetcher, FetchResponse};
use super::host::{DispatchRequest, DispatchResult, ScheduleHost};
use super::model::*;
use super::precondition::{self, PreconditionOptions, PreconditionResult};
use super::tab_cleanup::TabCleanupSnapshot;
use super::timezone::NamedTimeZone;
use super::types::*;
use chrono::{DateTime, Utc};
use parking_lot::Mutex;
use std::future::Future;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use tokio::sync::{Notify, Semaphore};

pub type Cb<A, R> = Mutex<Box<dyn FnMut(A) -> R + Send>>;

pub fn cb<A, R>(f: impl FnMut(A) -> R + Send + 'static) -> Cb<A, R> {
    Mutex::new(Box::new(f))
}

/// The host as the Swift tests injected it: closures for every callback, a settable clock.
pub struct FakeHost {
    pub now: Mutex<DateTime<Utc>>,
    pub settings: Mutex<ScheduleSettings>,
    pub system: Mutex<NamedTimeZone>,
    pub dispatch: Cb<DispatchRequest, DispatchResult>,
    /// Gate: `entered` is notified when a dispatch starts; it then waits for a `release` permit.
    pub dispatch_gate: Mutex<Option<(Arc<Notify>, Arc<Semaphore>)>>,
    pub probe: Cb<String, PaneActivityProbeResult>,
    pub failure: Cb<ScheduleFailureAlertContext, bool>,
    pub blocked: Cb<ScheduleBlockedReminderContext, bool>,
    pub calendar: Cb<ScheduleCalendarAlertContext, bool>,
    pub missed: Cb<ScheduleMissedAlertContext, bool>,
    /// A missed alert send waits for a permit (a slow send).
    pub missed_gate: Mutex<Option<Arc<Semaphore>>>,
    pub inspector: Cb<String, Option<TabCleanupSnapshot>>,
    pub closer: Cb<String, bool>,
    pub live: Cb<(), Vec<ScheduleLiveBoundPane>>,
    pub group_validator: Cb<String, Option<String>>,
    pub precondition: Mutex<Option<Box<dyn FnMut(&ScheduledTask) -> PreconditionResult + Send>>>,
    pub fetcher: Mutex<CalendarFetcher>,
    pub runs_changed: AtomicUsize,
    pub tasks_changed: AtomicUsize,
}

impl FakeHost {
    pub fn new(now: DateTime<Utc>) -> Self {
        Self {
            now: Mutex::new(now),
            settings: Mutex::new(ScheduleSettings::default()),
            system: Mutex::new(NamedTimeZone::named("Asia/Shanghai").unwrap()),
            dispatch: cb(|_| DispatchResult {
                outcome: RunOutcome::Dispatched,
                message_id: None,
                pane_id: None,
                detail: "ok".into(),
            }),
            dispatch_gate: Mutex::new(None),
            // A host without a probe in the Swift tests: the run is simply left running.
            probe: cb(|_| PaneActivityProbeResult::Activity(AgentActivityState::Working)),
            failure: cb(|_| true),
            blocked: cb(|_| true),
            calendar: cb(|_| true),
            missed: cb(|_| true),
            missed_gate: Mutex::new(None),
            inspector: cb(|_| None),
            closer: cb(|_| false),
            live: cb(|_| Vec::new()),
            group_validator: cb(|_| None),
            precondition: Mutex::new(None),
            fetcher: Mutex::new(fetcher_returning(404, Arc::new(AtomicUsize::new(0)))),
            runs_changed: AtomicUsize::new(0),
            tasks_changed: AtomicUsize::new(0),
        }
    }

    pub fn set_now(&self, now: DateTime<Utc>) {
        *self.now.lock() = now;
    }

    pub fn set_system(&self, id: &str) {
        *self.system.lock() = NamedTimeZone::named(id).unwrap();
    }

    pub fn edit_settings(&self, f: impl FnOnce(&mut ScheduleSettings)) {
        f(&mut self.settings.lock());
    }
}

pub fn fetcher_returning(status: u16, count: Arc<AtomicUsize>) -> CalendarFetcher {
    Arc::new(move |_url: String| {
        count.fetch_add(1, Ordering::SeqCst);
        Box::pin(async move { Ok(FetchResponse { status_code: status, data: Vec::new() }) })
    })
}

impl ScheduleHost for FakeHost {
    fn settings(&self) -> ScheduleSettings {
        self.settings.lock().clone()
    }

    fn now(&self) -> DateTime<Utc> {
        *self.now.lock()
    }

    fn system_time_zone(&self) -> NamedTimeZone {
        self.system.lock().clone()
    }

    fn dispatch(&self, request: DispatchRequest) -> impl Future<Output = DispatchResult> + Send {
        let result = (self.dispatch.lock())(request);
        let gate = self.dispatch_gate.lock().clone();
        async move {
            if let Some((entered, release)) = gate {
                entered.notify_one();
                release.acquire().await.unwrap().forget();
            }
            result
        }
    }

    fn probe_pane(&self, pane_id: &str) -> PaneActivityProbeResult {
        (self.probe.lock())(pane_id.to_string())
    }

    fn send_failure_alert(&self, context: ScheduleFailureAlertContext) -> impl Future<Output = bool> + Send {
        let r = (self.failure.lock())(context);
        async move { r }
    }

    fn send_blocked_reminder(&self, context: ScheduleBlockedReminderContext) -> impl Future<Output = bool> + Send {
        let r = (self.blocked.lock())(context);
        async move { r }
    }

    fn send_calendar_alert(&self, context: ScheduleCalendarAlertContext) -> impl Future<Output = bool> + Send {
        let r = (self.calendar.lock())(context);
        async move { r }
    }

    fn send_missed_alert(&self, context: ScheduleMissedAlertContext) -> impl Future<Output = bool> + Send {
        let r = (self.missed.lock())(context);
        let gate = self.missed_gate.lock().clone();
        async move {
            if let Some(gate) = gate {
                gate.acquire().await.unwrap().forget();
            }
            r
        }
    }

    fn validate_group_target(&self, chat_id: &str) -> Option<String> {
        (self.group_validator.lock())(chat_id.to_string())
    }

    fn inspect_tab(&self, pane_id: &str) -> Option<TabCleanupSnapshot> {
        (self.inspector.lock())(pane_id.to_string())
    }

    fn close_tab(&self, pane_id: &str) -> impl Future<Output = bool> + Send {
        let r = (self.closer.lock())(pane_id.to_string());
        async move { r }
    }

    fn live_scheduled_panes(&self) -> Vec<ScheduleLiveBoundPane> {
        (self.live.lock())(())
    }

    fn evaluate_precondition(
        &self,
        task: &ScheduledTask,
        script: &str,
        trigger_kind: TriggerKind,
        fire_at: DateTime<Utc>,
        time_zone_id: &str,
        options: &PreconditionOptions,
    ) -> impl Future<Output = PreconditionResult> + Send {
        let scripted = self.precondition.lock().as_mut().map(|f| f(task));
        let script = script.to_string();
        let cwd = task.working_directory.clone();
        let (id, name) = (task.id.clone(), task.name.clone());
        let tz = time_zone_id.to_string();
        let options = options.clone();
        async move {
            match scripted {
                Some(r) => r,
                None => precondition::run(&script, &cwd, &id, &name, fire_at, trigger_kind, Some(&tz), &options).await,
            }
        }
    }

    fn calendar_fetcher(&self) -> CalendarFetcher {
        self.fetcher.lock().clone()
    }

    fn apply_settings(&self, settings: ScheduleSettings) {
        *self.settings.lock() = settings;
    }

    fn on_tasks_changed(&self) {
        self.tasks_changed.fetch_add(1, Ordering::SeqCst);
    }

    fn on_runs_changed(&self) {
        self.runs_changed.fetch_add(1, Ordering::SeqCst);
    }
}
