//! The engine-level cases of the Mac app's schedule tests (`FeishuScheduleTests`,
//! `FeishuScheduleLifecycleTests`, `FeishuScheduleTabCleanupPersistenceTests`,
//! `FeishuSchedulePreconditionSilentCleanupTests`, `FeishuScheduleReviewFixesTests`,
//! `FeishuScheduleMissedAlertTests`, `FeishuScheduleTimeZoneTests`, `FeishuWorkCalendarTests`),
//! driving `ScheduleEngine` and `control::dispatch` through a fake host.

use super::calendar::{self, tests::TempDir};
use super::calendar_update::{self, CalendarFetcher, FetchResponse, WorkCalendarAutoFile};
use super::control;
use super::engine::{NewTaskInput, ScheduleEngine, ScheduleError};
use super::host::{DispatchRequest, DispatchResult, ScheduleHost};
use super::model::*;
use super::precondition::{self, PreconditionOptions, PreconditionResult};
use super::store::ScheduleStore;
use super::tab_cleanup::TabCleanupSnapshot;
use super::timezone::NamedTimeZone;
use super::types::*;
use chrono::{DateTime, Duration, TimeZone, Utc};
use chrono_tz::Tz;
use parking_lot::Mutex;
use serde_json::json;
use std::collections::{BTreeMap, HashMap};
use std::future::Future;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use tokio::sync::{Notify, Semaphore};

type Cb<A, R> = Mutex<Box<dyn FnMut(A) -> R + Send>>;

fn cb<A, R>(f: impl FnMut(A) -> R + Send + 'static) -> Cb<A, R> {
    Mutex::new(Box::new(f))
}

/// The host as the Swift tests injected it: closures for every callback, a settable clock.
pub(crate) struct FakeHost {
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

pub(crate) fn fetcher_returning(status: u16, count: Arc<AtomicUsize>) -> CalendarFetcher {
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

// MARK: - Helpers

fn tz_date(tz: &str, y: i32, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> DateTime<Utc> {
    let tz: Tz = tz.parse().unwrap();
    tz.with_ymd_and_hms(y, mo, d, h, mi, s).single().unwrap().with_timezone(&Utc)
}

fn sh(y: i32, mo: u32, d: u32, h: u32, mi: u32) -> DateTime<Utc> {
    tz_date("Asia/Shanghai", y, mo, d, h, mi, 0)
}

fn utc(y: i32, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> DateTime<Utc> {
    Utc.with_ymd_and_hms(y, mo, d, h, mi, s).unwrap()
}

fn cron(expr: &str, tz: &str) -> ScheduleTrigger {
    ScheduleTrigger::Cron { expression: expr.into(), time_zone_id: Some(tz.into()) }
}

fn dispatched(pane: Option<&str>, message: Option<&str>, detail: &str) -> DispatchResult {
    DispatchResult {
        outcome: RunOutcome::Dispatched,
        message_id: message.map(String::from),
        pane_id: pane.map(String::from),
        detail: detail.into(),
    }
}

fn result(outcome: RunOutcome, detail: &str) -> DispatchResult {
    DispatchResult { outcome, message_id: None, pane_id: None, detail: detail.into() }
}

type Engine = Arc<ScheduleEngine<FakeHost>>;

fn engine_in(dir: &TempDir, host: FakeHost) -> Engine {
    ScheduleEngine::new(Arc::new(host), ScheduleStore::open(&dir.0), None, None)
}

fn notify_task(name: &str, trigger: ScheduleTrigger, prompt: &str) -> NewTaskInput {
    let mut input = NewTaskInput::new(name, trigger, prompt);
    input.delivery_mode = DeliveryMode::NotifyOnly;
    input
}

fn task_of(engine: &Engine, id: &str) -> ScheduledTask {
    engine.find_task(id).expect("task")
}

fn shared<T: Default>() -> Arc<Mutex<T>> {
    Arc::new(Mutex::new(T::default()))
}

fn snapshot(count: i64, state: Option<AgentActivityState>, last: DateTime<Utc>) -> TabCleanupSnapshot {
    TabCleanupSnapshot::new(count, state, last)
}

// MARK: - FeishuScheduleTests

#[tokio::test]
async fn schedule_engine_dispatches_due_task_deduplicates_and_manual_run_bypasses_calendar() {
    let dir = TempDir::new("engine-dispatch");
    let mut host = FakeHost::new(sh(2026, 5, 5, 23, 59));
    let calls: Arc<Mutex<Vec<(String, TriggerKind, Option<CalendarStatus>)>>> = shared();
    let c = calls.clone();
    host.dispatch = cb(move |req: DispatchRequest| {
        c.lock().push((req.task.name.clone(), req.trigger_kind, req.calendar_check.map(|k| k.status)));
        dispatched(None, Some("om_sched_1"), "ok")
    });
    let engine = engine_in(&dir, host);
    let mut input = notify_task("Morning Brief", cron("0 9 * * *", "Asia/Shanghai"), "Summarize morning work");
    input.calendar_id = Some("cn".into());
    let task = engine.add_task(input).unwrap();
    assert_eq!(task.next_run_at, Some(sh(2026, 5, 6, 9, 0)));

    let manual = engine.run_task_now(&task.short_id(), false).await.unwrap();
    assert_eq!(manual.outcome, RunOutcome::Dispatched);
    assert_eq!(manual.calendar_check.as_ref().map(|c| c.status), Some(CalendarStatus::Bypassed));
    assert_eq!(manual.calendar_check.as_ref().map(|c| c.reason), Some(CalendarReason::ManualBypass));
    assert_eq!(calls.lock().len(), 1);

    engine.host().set_now(sh(2026, 5, 6, 9, 0));
    engine.tick().await;
    engine.tick().await;
    assert_eq!(calls.lock().len(), 2);
    assert_eq!(calls.lock()[1].1, TriggerKind::Scheduled);
    assert_eq!(calls.lock()[1].2, Some(CalendarStatus::Working));
    assert_eq!(engine.tasks()[0].next_run_at, Some(sh(2026, 5, 7, 9, 0)));

    let reloaded = ScheduleStore::open(&dir.0);
    assert_eq!(reloaded.tasks().len(), 1);
    assert_eq!(reloaded.runs().len(), 2);
}

#[tokio::test]
async fn one_shot_schedule_completes_after_firing() {
    let dir = TempDir::new("engine-once");
    let mut host = FakeHost::new(sh(2026, 11, 27, 8, 55));
    let fires = Arc::new(AtomicUsize::new(0));
    let f = fires.clone();
    host.dispatch = cb(move |_| {
        f.fetch_add(1, Ordering::SeqCst);
        result(RunOutcome::Dispatched, "sent")
    });
    let engine = engine_in(&dir, host);
    let task = engine
        .add_task(notify_task("One-shot check", ScheduleTrigger::Once { at: sh(2026, 11, 27, 9, 0) }, "Verify deployment"))
        .unwrap();
    assert_eq!(task.state, TaskState::Active);
    engine.host().set_now(sh(2026, 11, 27, 9, 1));
    engine.tick().await;
    assert_eq!(fires.load(Ordering::SeqCst), 1);
    assert_eq!(engine.tasks()[0].state, TaskState::Completed);
    assert_eq!(engine.tasks()[0].next_run_at, None);
}

#[tokio::test]
async fn recent_runs_filters_by_id_prefix_and_task_name_including_deleted_tasks() {
    let dir = TempDir::new("engine-recent");
    let engine = engine_in(&dir, FakeHost::new(sh(2026, 5, 5, 8, 0)));
    let morning = engine
        .add_task(notify_task("Morning Briefing", cron("0 9 * * 1-5", "Asia/Shanghai"), "Brief"))
        .unwrap();
    let nightly = engine.add_task(notify_task("Nightly Backup", cron("0 23 * * *", "Asia/Shanghai"), "Backup")).unwrap();
    engine.run_task_now(&morning.id, false).await;
    engine.run_task_now(&nightly.id, false).await;
    let names = |q: Option<&str>| engine.recent_runs(q, 20).into_iter().map(|r| r.task_name).collect::<Vec<_>>();
    assert_eq!(engine.recent_runs(None, 20).len(), 2);
    assert_eq!(names(Some(&morning.id)), ["Morning Briefing"]);
    assert_eq!(names(Some(&morning.short_id())), ["Morning Briefing"]);
    assert_eq!(names(Some("morning briefing")), ["Morning Briefing"]);
    assert_eq!(names(Some("Backup")), ["Nightly Backup"]);
    engine.delete_task(&morning.id);
    assert_eq!(names(Some("Morning Briefing")), ["Morning Briefing"]);
    assert_eq!(names(Some(&morning.short_id())), ["Morning Briefing"]);
    assert!(names(Some("nonexistent-task")).is_empty());
}

#[tokio::test]
async fn update_task_preserves_identity_and_runs_recomputes_next_run_and_clears_fields() {
    let dir = TempDir::new("engine-update");
    let mut host = FakeHost::new(sh(2026, 5, 5, 10, 0));
    host.dispatch = cb(|_| result(RunOutcome::Dispatched, "ran ok"));
    let engine = engine_in(&dir, host);
    let mut input = NewTaskInput::new("Daily Digest", cron("0 9 * * *", "Asia/Shanghai"), "Initial prompt");
    input.calendar_id = Some("cn".into());
    input.model = Some("claude-sonnet-4-6".into());
    input.effort = Some("high".into());
    input.working_directory = "~/work".into();
    input.target = Some(ScheduleTarget::Direct);
    input.title_template = Some("⏰ {{name}} {{date}}".into());
    input.precondition = Some(SchedulePrecondition::new("test -f /tmp/a", true));
    input.tab_idle_close_hours = Some(4.0);
    let created = engine.add_task(input).unwrap();
    assert_eq!(created.next_run_at, Some(sh(2026, 5, 6, 9, 0)));

    engine.host().set_now(sh(2026, 5, 5, 11, 0));
    let run = engine.run_task_now(&created.id, true).await.unwrap();
    assert_eq!(run.outcome, RunOutcome::Dispatched);
    let before = task_of(&engine, &created.id);

    engine.host().set_now(sh(2026, 5, 5, 12, 0));
    let updated1 = engine
        .update_task(
            &created.id,
            ScheduledTaskPatch {
                name: Some("Renamed Digest".into()),
                model: Some(String::new()),
                effort: Some(String::new()),
                prompt: Some("Updated prompt".into()),
                target: Some(ScheduleTarget::Group("oc_digest_room".into())),
                title_template: Some(String::new()),
                precondition: Some(PreconditionPatch::SetEnabled(false)),
                silent: Some(true),
                tab_idle_close_hours: Some(OptionalDoublePatch::Clear),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(updated1.id, created.id);
    assert_eq!(updated1.created_at, created.created_at);
    assert_eq!(updated1.updated_at, sh(2026, 5, 5, 12, 0));
    assert_eq!(updated1.state, TaskState::Active);
    assert_eq!(updated1.last_run_at, before.last_run_at);
    assert_eq!(updated1.last_run_outcome, Some(RunOutcome::Dispatched));
    assert_eq!(updated1.last_run_summary.as_deref(), Some("ran ok"));
    assert_eq!(engine.recent_runs(Some(&created.id), 20).len(), 1);
    assert_eq!(updated1.next_run_at, before.next_run_at);
    assert_eq!(updated1.name, "Renamed Digest");
    assert_eq!(updated1.model, None);
    assert_eq!(updated1.effort, None);
    assert_eq!(updated1.prompt, "Updated prompt");
    assert_eq!(updated1.target, ScheduleTarget::Group("oc_digest_room".into()));
    assert_eq!(updated1.title_template, None);
    assert_eq!(updated1.precondition, Some(SchedulePrecondition::new("test -f /tmp/a", false)));
    assert!(updated1.silent);
    assert_eq!(updated1.tab_idle_close_hours, None);

    engine.host().set_now(sh(2026, 5, 5, 13, 0));
    let updated2 = engine
        .update_task(
            &created.id,
            ScheduledTaskPatch {
                trigger: Some(cron("30 14 * * *", "Asia/Shanghai")),
                calendar_id: Some("none".into()),
                precondition: Some(PreconditionPatch::Clear),
                ..Default::default()
            },
        )
        .unwrap();
    assert_eq!(updated2.calendar_id, None);
    assert_eq!(updated2.precondition, None);
    assert_eq!(updated2.next_run_at, Some(sh(2026, 5, 5, 14, 30)));

    engine.set_paused(true, &created.id);
    engine.host().set_now(sh(2026, 5, 5, 13, 30));
    let paused = engine
        .update_task(&created.id, ScheduledTaskPatch { trigger: Some(cron("0 18 * * *", "Asia/Shanghai")), ..Default::default() })
        .unwrap();
    assert_eq!(paused.state, TaskState::Paused);
    assert_eq!(paused.next_run_at, None);
    assert_eq!(paused.trigger, cron("0 18 * * *", "Asia/Shanghai"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn update_task_validation_errors_in_flight_guard_and_group_validator() {
    let dir = TempDir::new("engine-validate");
    let mut host = FakeHost::new(sh(2026, 5, 5, 10, 0));
    host.dispatch = cb(|_| result(RunOutcome::Dispatched, "done"));
    host.group_validator =
        cb(|chat: String| (chat == "oc_session_bound").then(|| "Cannot target a session-bound group".to_string()));
    let engine = engine_in(&dir, host);
    let rejected = "Cannot target a session-bound group".to_string();

    let mut bound = NewTaskInput::new("Bound Group", ScheduleTrigger::Interval { minutes: 60 }, "Run");
    bound.target = Some(ScheduleTarget::Group("oc_session_bound".into()));
    assert_eq!(engine.add_task(bound).unwrap_err(), ScheduleError::GroupTargetRejected(rejected.clone()));
    let mut bad_group = NewTaskInput::new("Bad Group", ScheduleTrigger::Interval { minutes: 60 }, "Run");
    bad_group.target = Some(ScheduleTarget::Group("ou_not_a_group".into()));
    assert!(engine.add_task(bad_group).is_err());
    let mut bad_template = NewTaskInput::new("Bad Template", ScheduleTrigger::Interval { minutes: 60 }, "Run");
    bad_template.title_template = Some("{{bogus}}".into());
    assert!(engine.add_task(bad_template).is_err());

    let task = engine.add_task(NewTaskInput::new("Guarded Task", ScheduleTrigger::Interval { minutes: 60 }, "Check status")).unwrap();
    assert_eq!(engine.update_task(&task.id, ScheduledTaskPatch::default()).unwrap_err(), ScheduleError::EmptyUpdate);
    assert_eq!(
        engine
            .update_task(&task.id, ScheduledTaskPatch { target: Some(ScheduleTarget::Group("oc_session_bound".into())), ..Default::default() })
            .unwrap_err(),
        ScheduleError::GroupTargetRejected(rejected)
    );
    assert!(engine
        .update_task(&task.id, ScheduledTaskPatch { title_template: Some("{{date:+999d}}".into()), ..Default::default() })
        .is_err());
    assert_eq!(
        engine
            .update_task(&task.id, ScheduledTaskPatch { tab_idle_close_hours: Some(OptionalDoublePatch::Set(-1.0)), ..Default::default() })
            .unwrap_err(),
        ScheduleError::InvalidTabIdleCloseHours
    );
    let huge = "a".repeat(SchedulePrecondition::MAX_SCRIPT_BYTES + 1);
    assert!(engine
        .update_task(
            &task.id,
            ScheduledTaskPatch { precondition: Some(PreconditionPatch::Set { script: huge, enabled: Some(true) }), ..Default::default() }
        )
        .is_err());
    assert_eq!(
        engine
            .update_task(&task.id, ScheduledTaskPatch { precondition: Some(PreconditionPatch::SetEnabled(false)), ..Default::default() })
            .unwrap_err(),
        ScheduleError::MissingPreconditionForToggle
    );

    // In flight: an update is refused while the dispatch waits, and taken once it finished.
    let entered = Arc::new(Notify::new());
    let release = Arc::new(Semaphore::new(0));
    *engine.host().dispatch_gate.lock() = Some((entered.clone(), release.clone()));
    let runner = engine.clone();
    let id = task.id.clone();
    let running = tokio::spawn(async move { runner.run_task_now(&id, false).await });
    entered.notified().await;
    assert_eq!(
        engine.update_task(&task.id, ScheduledTaskPatch { silent: Some(true), ..Default::default() }).unwrap_err(),
        ScheduleError::TaskInFlight("Guarded Task".into())
    );
    release.add_permits(1);
    running.await.unwrap();
    *engine.host().dispatch_gate.lock() = None;
    let after = engine.update_task(&task.id, ScheduledTaskPatch { silent: Some(true), ..Default::default() }).unwrap();
    assert!(after.silent);
}

// MARK: - FeishuScheduleLifecycleTests

#[tokio::test]
async fn ledger_counting_rules_across_all_outcomes() {
    let dir = TempDir::new("engine-ledger");
    let mut host = FakeHost::new(sh(2026, 5, 5, 9, 0));
    let next: Arc<Mutex<DispatchResult>> = Arc::new(Mutex::new(result(RunOutcome::Completed, "sent")));
    let n = next.clone();
    host.dispatch = cb(move |_| n.lock().clone());
    let engine = engine_in(&dir, host);
    let mut input = notify_task("Ledger Task", cron("0 9 * * *", "Asia/Shanghai"), "Run ledger check");
    input.calendar_id = Some("cn".into());
    let task = engine.add_task(input).unwrap();

    *next.lock() = result(RunOutcome::Failed, "network down");
    let fail1 = engine.run_task_now(&task.id, false).await.unwrap();
    assert_eq!(fail1.outcome, RunOutcome::Failed);
    assert_eq!(fail1.run_number, None);
    assert_eq!(fail1.completed_at, Some(sh(2026, 5, 5, 9, 0)));
    let t = task_of(&engine, &task.id);
    assert_eq!((t.stats.dispatched, t.stats.completed, t.stats.failed, t.stats.consecutive_failures), (0, 0, 1, 1));
    assert_eq!(engine.next_dispatched_run_number(&task.id), 1);

    // A calendar skip (Labor Day) leaves the failure streak alone.
    engine.with_store(|s| {
        let mut tasks = s.tasks().to_vec();
        tasks[0].next_run_at = Some(sh(2026, 5, 5, 9, 0));
        s.replace_tasks(tasks);
    });
    engine.tick().await;
    let t = task_of(&engine, &task.id);
    assert_eq!((t.stats.skipped, t.stats.consecutive_failures), (1, 1));
    let first = engine.runs()[0].clone();
    assert_eq!(first.outcome, RunOutcome::SkippedCalendar);
    assert_eq!(first.scheduled_for, Some(sh(2026, 5, 5, 9, 0)));
    assert_eq!((first.completed_at, first.run_number), (None, None));

    // Out of the calendar's coverage: a failure.
    let now = sh(2028, 1, 5, 9, 0);
    engine.host().set_now(now);
    engine.with_store(|s| {
        let mut tasks = s.tasks().to_vec();
        tasks[0].next_run_at = Some(now);
        s.replace_tasks(tasks);
    });
    engine.tick().await;
    let t = task_of(&engine, &task.id);
    assert_eq!((t.stats.failed, t.stats.consecutive_failures), (2, 2));
    assert_eq!(engine.runs()[0].outcome, RunOutcome::Failed);
    assert_eq!(engine.runs()[0].completed_at, Some(now));

    engine.with_store(|s| {
        let mut tasks = s.tasks().to_vec();
        tasks[0].stats.failure_alert_sent_at = Some(now);
        s.replace_tasks(tasks);
    });
    *next.lock() = DispatchResult { outcome: RunOutcome::Completed, message_id: Some("om_ok_1".into()), pane_id: None, detail: "sent".into() };
    let ok = engine.run_task_now(&task.id, false).await.unwrap();
    assert_eq!(ok.outcome, RunOutcome::Completed);
    assert_eq!(ok.run_number, Some(1));
    assert_eq!(ok.completed_at, Some(now));
    let t = task_of(&engine, &task.id);
    assert_eq!(
        (t.stats.dispatched, t.stats.completed, t.stats.failed, t.stats.skipped, t.stats.consecutive_failures),
        (1, 1, 2, 1, 0)
    );
    assert_eq!(t.stats.failure_alert_sent_at, None);
    assert_eq!(engine.next_dispatched_run_number(&task.id), 2);
}

#[tokio::test]
async fn launch_agent_probe_transitions_completed_failed_exited_unavailable_and_timeout() {
    let dir = TempDir::new("engine-probe");
    let mut host = FakeHost::new(sh(2026, 12, 1, 9, 0));
    let next_pane: Arc<Mutex<String>> = Arc::new(Mutex::new(String::new()));
    let probes: Arc<Mutex<HashMap<String, PaneActivityProbeResult>>> = shared();
    let np = next_pane.clone();
    host.dispatch = cb(move |_| {
        let pane = np.lock().clone();
        dispatched(Some(&pane), Some(&format!("om_root_{pane}")), "Started agent")
    });
    let p = probes.clone();
    host.probe = cb(move |pane: String| {
        p.lock().get(&pane).cloned().unwrap_or(PaneActivityProbeResult::Unavailable { reason: "Pane missing".into() })
    });
    let engine = engine_in(&dir, host);
    let task = engine.add_task(NewTaskInput::new("Agent Job", cron("0 9 * * *", "Asia/Shanghai"), "Do work")).unwrap();
    let mut now = sh(2026, 12, 1, 9, 0);
    let advance = |engine: &Engine, now: &mut DateTime<Utc>, secs: i64| {
        *now += Duration::seconds(secs);
        engine.host().set_now(*now);
    };
    let set = |pane: &str, state: PaneActivityProbeResult| {
        probes.lock().insert(pane.to_string(), state);
    };
    let start = |pane: &str| {
        *next_pane.lock() = pane.to_string();
    };
    use AgentActivityState as S;
    use PaneActivityProbeResult::Activity as A;

    // A: idle and done before working keep the run; working then done completes it.
    start("block:A");
    set("block:A", A(S::Idle));
    let run_a = engine.run_task_now(&task.id, false).await.unwrap();
    assert_eq!((run_a.outcome, run_a.run_number, run_a.completed_at), (RunOutcome::Dispatched, Some(1), None));
    assert_eq!(engine.active_runs().len(), 1);
    advance(&engine, &mut now, 30);
    engine.tick().await;
    assert_eq!(engine.active_runs().len(), 1, "idle before working must not complete the run");
    set("block:A", A(S::Done));
    advance(&engine, &mut now, 30);
    engine.tick().await;
    assert_eq!(engine.active_runs().len(), 1, "done before working must not complete the run");
    set("block:A", A(S::Working));
    advance(&engine, &mut now, 30);
    engine.tick().await;
    assert!(engine.active_runs()[0].has_observed_working);
    set("block:A", A(S::Done));
    advance(&engine, &mut now, 60);
    engine.tick().await;
    assert!(engine.active_runs().is_empty());
    let settled_a = engine.runs().into_iter().find(|r| r.id == run_a.id).unwrap();
    assert_eq!((settled_a.outcome, settled_a.completed_at, settled_a.run_number), (RunOutcome::Completed, Some(now), Some(1)));
    assert_eq!((task_of(&engine, &task.id).stats.dispatched, task_of(&engine, &task.id).stats.completed), (1, 1));

    // B: working then idle completes.
    start("block:B");
    set("block:B", A(S::Working));
    let run_b = engine.run_task_now(&task.id, false).await.unwrap();
    advance(&engine, &mut now, 30);
    engine.tick().await;
    set("block:B", A(S::Idle));
    advance(&engine, &mut now, 30);
    engine.tick().await;
    assert_eq!(engine.runs().into_iter().find(|r| r.id == run_b.id).unwrap().outcome, RunOutcome::Completed);
    assert_eq!(task_of(&engine, &task.id).stats.completed, 2);

    // C: error; D: exited; E: unavailable with its reason.
    for (pane, probe, failed) in [
        ("block:C", A(S::Error), 1),
        ("block:D", A(S::Exited), 2),
        ("block:E", PaneActivityProbeResult::Unavailable { reason: "Pane closed by user".into() }, 3),
    ] {
        start(pane);
        set(pane, probe);
        let run = engine.run_task_now(&task.id, false).await.unwrap();
        advance(&engine, &mut now, 30);
        engine.tick().await;
        let settled = engine.runs().into_iter().find(|r| r.id == run.id).unwrap();
        assert_eq!(settled.outcome, RunOutcome::Failed, "{pane}");
        if pane == "block:E" {
            assert_eq!(settled.detail, "Pane closed by user");
        }
        assert_eq!(task_of(&engine, &task.id).stats.failed, failed);
    }
    assert_eq!(task_of(&engine, &task.id).stats.consecutive_failures, 3);

    // F: times out after the max run hours (4 h).
    start("block:F");
    set("block:F", A(S::Working));
    let run_f = engine.run_task_now(&task.id, false).await.unwrap();
    advance(&engine, &mut now, 3 * 3600 + 59 * 60);
    engine.tick().await;
    assert_eq!(engine.active_runs().len(), 1, "still active just under 4 hours");
    advance(&engine, &mut now, 60);
    engine.tick().await;
    assert!(engine.active_runs().is_empty());
    let settled_f = engine.runs().into_iter().find(|r| r.id == run_f.id).unwrap();
    assert_eq!((settled_f.outcome, settled_f.completed_at), (RunOutcome::TimedOut, Some(now)));
    assert_eq!((task_of(&engine, &task.id).stats.failed, task_of(&engine, &task.id).stats.consecutive_failures), (4, 4));
}

#[tokio::test]
async fn blocked_reminder_sent_at_most_once_after_15_continuous_minutes() {
    let dir = TempDir::new("engine-blocked");
    let mut host = FakeHost::new(sh(2026, 12, 1, 9, 0));
    let state = Arc::new(Mutex::new(AgentActivityState::Working));
    let reminders = Arc::new(AtomicUsize::new(0));
    let allow = Arc::new(Mutex::new(false));
    host.dispatch = cb(|_| dispatched(Some("block:P"), None, "Started"));
    let s = state.clone();
    host.probe = cb(move |_| PaneActivityProbeResult::Activity(*s.lock()));
    let (r, a) = (reminders.clone(), allow.clone());
    host.blocked = cb(move |_| {
        r.fetch_add(1, Ordering::SeqCst);
        *a.lock()
    });
    let engine = engine_in(&dir, host);
    let task = engine.add_task(NewTaskInput::new("Interactive Task", cron("0 9 * * *", "Asia/Shanghai"), "Need approval")).unwrap();
    let run = engine.run_task_now(&task.id, false).await.unwrap();
    let mut now = sh(2026, 12, 1, 9, 0);
    let step = |engine: &Engine, now: &mut DateTime<Utc>, secs: i64, st: AgentActivityState| {
        *state.lock() = st;
        *now += Duration::seconds(secs);
        engine.host().set_now(*now);
    };
    use AgentActivityState as S;
    step(&engine, &mut now, 60, S::Blocked);
    engine.tick().await;
    step(&engine, &mut now, 600, S::Blocked);
    engine.tick().await;
    assert_eq!(reminders.load(Ordering::SeqCst), 0);
    step(&engine, &mut now, 60, S::Working);
    engine.tick().await;
    assert_eq!(engine.active_runs()[0].blocked_since, None);
    step(&engine, &mut now, 60, S::Blocked);
    engine.tick().await;
    step(&engine, &mut now, 14 * 60, S::Blocked);
    engine.tick().await;
    assert_eq!(reminders.load(Ordering::SeqCst), 0);
    step(&engine, &mut now, 60, S::Blocked);
    engine.tick().await;
    assert_eq!(reminders.load(Ordering::SeqCst), 1);
    assert!(!engine.active_runs()[0].blocked_reminder_sent);
    assert_eq!(engine.active_runs().len(), 1);
    *allow.lock() = true;
    step(&engine, &mut now, 60, S::Blocked);
    engine.tick().await;
    assert_eq!(reminders.load(Ordering::SeqCst), 2);
    assert!(engine.active_runs()[0].blocked_reminder_sent);
    step(&engine, &mut now, 20 * 60, S::Blocked);
    engine.tick().await;
    step(&engine, &mut now, 60, S::Working);
    engine.tick().await;
    step(&engine, &mut now, 60, S::Blocked);
    engine.tick().await;
    step(&engine, &mut now, 20 * 60, S::Blocked);
    engine.tick().await;
    assert_eq!(reminders.load(Ordering::SeqCst), 2, "at most once per run");
    step(&engine, &mut now, 60, S::Done);
    engine.tick().await;
    assert!(engine.active_runs().is_empty());
    assert_eq!(engine.runs().into_iter().find(|r| r.id == run.id).unwrap().outcome, RunOutcome::Completed);
}

#[tokio::test]
async fn startup_reconciliation_marks_missing_active_runs_interrupted_and_keeps_restored_bindings() {
    let dir = TempDir::new("engine-startup");
    let mut host1 = FakeHost::new(sh(2026, 12, 1, 9, 0));
    let pane: Arc<Mutex<String>> = Arc::new(Mutex::new("block:missing".into()));
    let p = pane.clone();
    host1.dispatch = cb(move |_| dispatched(Some(&p.lock().clone()), None, "Started"));
    let engine1 = engine_in(&dir, host1);
    let interrupted = engine1.add_task(NewTaskInput::new("Interrupted Job", cron("0 9 * * *", "Asia/Shanghai"), "Work 1")).unwrap();
    let restored = engine1.add_task(NewTaskInput::new("Restored Job", cron("0 9 * * *", "Asia/Shanghai"), "Work 2")).unwrap();
    engine1.with_store(|s| {
        let mut tasks = s.tasks().to_vec();
        let t = tasks.iter_mut().find(|t| t.id == interrupted.id).unwrap();
        t.stats.failed = 2;
        t.stats.consecutive_failures = 2;
        s.replace_tasks(tasks);
    });
    let run_interrupted = engine1.run_task_now(&interrupted.id, false).await.unwrap();
    *pane.lock() = "block:restored".into();
    let run_restored = engine1.run_task_now(&restored.id, false).await.unwrap();
    assert_eq!(engine1.active_runs().len(), 2);

    let now = sh(2026, 12, 1, 9, 20);
    assert_eq!(ScheduleStore::open(&dir.0).active_runs().len(), 2);
    let mut host2 = FakeHost::new(now);
    let restored_state = Arc::new(Mutex::new(AgentActivityState::Working));
    let rs = restored_state.clone();
    host2.probe = cb(move |pane: String| {
        if pane == "block:restored" {
            PaneActivityProbeResult::Activity(*rs.lock())
        } else {
            PaneActivityProbeResult::Unavailable { reason: "Pane gone after restart".into() }
        }
    });
    let alerts: Arc<Mutex<Vec<ScheduleFailureAlertContext>>> = shared();
    let a = alerts.clone();
    host2.failure = cb(move |ctx| {
        a.lock().push(ctx);
        true
    });
    let engine2 = engine_in(&dir, host2);
    engine2.reconcile_on_startup(None).await;
    let settled = engine2.runs().into_iter().find(|r| r.id == run_interrupted.id).unwrap();
    assert_eq!((settled.outcome, settled.completed_at), (RunOutcome::Interrupted, Some(now)));
    let t1 = task_of(&engine2, &interrupted.id);
    assert_eq!((t1.stats.failed, t1.stats.consecutive_failures), (3, 3));
    assert_eq!(t1.stats.failure_alert_sent_at, Some(now));
    assert_eq!(alerts.lock().len(), 1);
    assert_eq!(alerts.lock()[0].task.id, interrupted.id);
    assert_eq!(engine2.active_runs().iter().map(|r| r.run_id.clone()).collect::<Vec<_>>(), [run_restored.id.clone()]);
    assert!(engine2.active_runs()[0].has_observed_working);

    *restored_state.lock() = AgentActivityState::Done;
    engine2.host().set_now(sh(2026, 12, 1, 9, 25));
    engine2.tick().await;
    assert!(engine2.active_runs().is_empty());
    assert_eq!(engine2.runs().into_iter().find(|r| r.id == run_restored.id).unwrap().outcome, RunOutcome::Completed);
    assert_eq!(task_of(&engine2, &restored.id).stats.completed, 1);
}

#[test]
fn dynamic_catch_up_grace_window_calculation() {
    let base = sh(2026, 12, 1, 9, 0);
    let system = NamedTimeZone::named("Asia/Shanghai").unwrap();
    let grace = |t: ScheduleTrigger| t.catch_up_grace_window(base, None, &system).map(|d| d.num_seconds());
    assert_eq!(grace(ScheduleTrigger::Interval { minutes: 1 }), Some(120));
    assert_eq!(grace(ScheduleTrigger::Interval { minutes: 4 }), Some(120));
    assert_eq!(grace(ScheduleTrigger::Interval { minutes: 30 }), Some(900));
    assert_eq!(grace(ScheduleTrigger::Interval { minutes: 360 }), Some(7200));
    assert_eq!(grace(cron("*/2 * * * *", "Asia/Shanghai")), Some(120));
    assert_eq!(grace(cron("*/10 * * * *", "Asia/Shanghai")), Some(300));
    assert_eq!(grace(cron("0 * * * *", "Asia/Shanghai")), Some(1800));
    assert_eq!(grace(cron("0 9 * * *", "Asia/Shanghai")), Some(7200));
    assert_eq!(grace(ScheduleTrigger::Once { at: base }), None);
}

#[tokio::test]
async fn missed_execution_in_tick_on_startup_and_one_shot_never_misses() {
    let dir = TempDir::new("engine-missed");
    let mut host = FakeHost::new(sh(2026, 12, 1, 8, 50));
    let ids: Arc<Mutex<Vec<String>>> = shared();
    let i = ids.clone();
    host.dispatch = cb(move |req: DispatchRequest| {
        i.lock().push(req.task.id.clone());
        result(RunOutcome::Completed, "ok")
    });
    let engine = engine_in(&dir, host);
    let cron10 = engine.add_task(notify_task("Every 10m", cron("*/10 * * * *", "Asia/Shanghai"), "Tick")).unwrap();
    assert_eq!(cron10.next_run_at, Some(sh(2026, 12, 1, 9, 0)));
    let daily = engine.add_task(notify_task("Daily 9am", cron("0 9 * * *", "Asia/Shanghai"), "Daily")).unwrap();
    let one_shot = engine
        .add_task(notify_task("OneShot", ScheduleTrigger::Once { at: sh(2026, 12, 1, 9, 0) }, "Do once"))
        .unwrap();

    engine.host().set_now(sh(2026, 12, 1, 9, 4));
    engine.tick().await;
    let mut got = ids.lock().clone();
    got.sort();
    let mut want = vec![cron10.id.clone(), daily.id.clone(), one_shot.id.clone()];
    want.sort();
    assert_eq!(got, want);
    assert_eq!(task_of(&engine, &cron10.id).next_run_at, Some(sh(2026, 12, 1, 9, 10)));
    assert_eq!(task_of(&engine, &daily.id).next_run_at, Some(sh(2026, 12, 2, 9, 0)));
    assert_eq!(task_of(&engine, &one_shot.id).state, TaskState::Completed);

    ids.lock().clear();
    engine.host().set_now(sh(2026, 12, 1, 12, 5));
    engine.tick().await;
    assert!(ids.lock().is_empty());
    let after = task_of(&engine, &cron10.id);
    assert_eq!(after.next_run_at, Some(sh(2026, 12, 1, 12, 10)));
    assert_eq!((after.stats.missed, after.stats.consecutive_failures), (1, 0));
    assert_eq!(after.stats.last_missed_at, Some(sh(2026, 12, 1, 9, 10)));
    let missed = engine.runs().into_iter().find(|r| r.task_id == cron10.id && r.outcome == RunOutcome::Missed).unwrap();
    assert_eq!((missed.scheduled_for, missed.run_number), (Some(sh(2026, 12, 1, 9, 10)), None));

    let late = engine
        .add_task(notify_task("Late OneShot", ScheduleTrigger::Once { at: sh(2026, 12, 1, 13, 0) }, "Never skip me"))
        .unwrap();
    assert_eq!(late.next_run_at, Some(sh(2026, 12, 1, 13, 0)));

    let mut host2 = FakeHost::new(sh(2026, 12, 4, 15, 0));
    let restarted_ids: Arc<Mutex<Vec<String>>> = shared();
    let r = restarted_ids.clone();
    host2.dispatch = cb(move |req: DispatchRequest| {
        r.lock().push(req.task.id.clone());
        result(RunOutcome::Completed, "ok")
    });
    let restarted = engine_in(&dir, host2);
    restarted.reconcile_on_startup(None).await;
    let d = task_of(&restarted, &daily.id);
    assert_eq!(d.stats.missed, 1);
    assert_eq!(d.stats.last_missed_at, Some(sh(2026, 12, 2, 9, 0)));
    assert_eq!(d.next_run_at, Some(sh(2026, 12, 5, 9, 0)));
    let daily_missed = restarted.runs().into_iter().find(|r| r.task_id == daily.id && r.outcome == RunOutcome::Missed).unwrap();
    assert_eq!(daily_missed.scheduled_for, Some(sh(2026, 12, 2, 9, 0)));
    let c = task_of(&restarted, &cron10.id);
    assert_eq!((c.stats.missed, c.next_run_at), (2, Some(sh(2026, 12, 4, 15, 10))));
    let o = task_of(&restarted, &late.id);
    assert_eq!((o.state, o.stats.missed, o.next_run_at), (TaskState::Active, 0, Some(sh(2026, 12, 1, 13, 0))));
    restarted.tick().await;
    assert_eq!(*restarted_ids.lock(), vec![late.id.clone()]);
    assert_eq!(task_of(&restarted, &late.id).state, TaskState::Completed);
}

#[tokio::test]
async fn overlap_skips_without_dispatching_until_previous_run_finishes() {
    let dir = TempDir::new("engine-overlap");
    let mut host = FakeHost::new(sh(2026, 12, 1, 8, 55));
    let count = Arc::new(AtomicUsize::new(0));
    let states: Arc<Mutex<HashMap<String, AgentActivityState>>> = Arc::new(Mutex::new(HashMap::from([
        ("block:1".to_string(), AgentActivityState::Working),
        ("block:2".to_string(), AgentActivityState::Working),
    ])));
    let c = count.clone();
    host.dispatch = cb(move |_| {
        let n = c.fetch_add(1, Ordering::SeqCst) + 1;
        dispatched(Some(if n == 1 { "block:1" } else { "block:2" }), None, &format!("Started #{n}"))
    });
    let s = states.clone();
    host.probe = cb(move |pane: String| match s.lock().get(&pane) {
        Some(state) => PaneActivityProbeResult::Activity(*state),
        None => PaneActivityProbeResult::Unavailable { reason: "missing".into() },
    });
    let engine = engine_in(&dir, host);
    let task = engine.add_task(NewTaskInput::new("Overlap Job", cron("*/10 * * * *", "Asia/Shanghai"), "Run every 10m")).unwrap();
    engine.with_store(|st| {
        let mut tasks = st.tasks().to_vec();
        tasks[0].stats.consecutive_failures = 2;
        st.replace_tasks(tasks);
    });

    engine.host().set_now(sh(2026, 12, 1, 9, 0));
    engine.tick().await;
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(engine.active_runs().len(), 1);
    assert_eq!(task_of(&engine, &task.id).next_run_at, Some(sh(2026, 12, 1, 9, 10)));
    engine.host().set_now(sh(2026, 12, 1, 9, 5));
    engine.tick().await;
    assert!(engine.active_runs()[0].has_observed_working);

    engine.host().set_now(sh(2026, 12, 1, 9, 10));
    engine.tick().await;
    assert_eq!(count.load(Ordering::SeqCst), 1, "overlap must not launch a new agent");
    let overlap = engine.runs()[0].clone();
    assert_eq!((overlap.outcome, overlap.scheduled_for), (RunOutcome::SkippedOverlap, Some(sh(2026, 12, 1, 9, 10))));
    let mid = task_of(&engine, &task.id);
    assert_eq!((mid.stats.skipped, mid.stats.consecutive_failures), (1, 2));
    assert_eq!(mid.next_run_at, Some(sh(2026, 12, 1, 9, 20)));

    let manual = engine.run_task_now(&task.id, false).await.unwrap();
    assert_eq!(manual.outcome, RunOutcome::SkippedOverlap);
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(task_of(&engine, &task.id).stats.skipped, 2);

    states.lock().insert("block:1".into(), AgentActivityState::Done);
    engine.host().set_now(sh(2026, 12, 1, 9, 20));
    engine.tick().await;
    assert_eq!(count.load(Ordering::SeqCst), 2);
    assert_eq!(engine.active_runs().len(), 1);
    assert_eq!(engine.active_runs()[0].pane_id.as_deref(), Some("block:2"));
    let after = task_of(&engine, &task.id);
    assert_eq!((after.stats.dispatched, after.stats.completed, after.stats.consecutive_failures), (2, 1, 0));
}

#[tokio::test]
async fn consecutive_failure_alert_sends_once_resets_on_completion_and_retries_on_send_failure() {
    let dir = TempDir::new("engine-failalert");
    let mut host = FakeHost::new(sh(2026, 12, 1, 9, 0));
    let succeed = Arc::new(Mutex::new(false));
    let counter = Arc::new(AtomicUsize::new(0));
    let (s, c) = (succeed.clone(), counter.clone());
    host.dispatch = cb(move |_| {
        let n = c.fetch_add(1, Ordering::SeqCst) + 1;
        if *s.lock() {
            result(RunOutcome::Completed, &format!("ok #{n}"))
        } else {
            result(RunOutcome::Failed, &format!("boom #{n}"))
        }
    });
    let alerts: Arc<Mutex<Vec<ScheduleFailureAlertContext>>> = shared();
    let send_ok = Arc::new(Mutex::new(false));
    let (a, ok) = (alerts.clone(), send_ok.clone());
    host.failure = cb(move |ctx| {
        a.lock().push(ctx);
        *ok.lock()
    });
    host.edit_settings(|s| s.failure_alert_threshold = 3);
    let engine = engine_in(&dir, host);
    let task = engine.add_task(notify_task("Flaky Sync", cron("0 9 * * *", "Asia/Shanghai"), "Sync")).unwrap();
    let mut now = sh(2026, 12, 1, 9, 0);
    let mut run = |engine: &Engine| {
        now += Duration::seconds(60);
        engine.host().set_now(now);
    };
    let details = |ctx: &ScheduleFailureAlertContext| ctx.recent_failures.iter().map(|r| r.detail.clone()).collect::<Vec<_>>();

    engine.run_task_now(&task.id, false).await;
    run(&engine);
    engine.run_task_now(&task.id, false).await;
    assert!(alerts.lock().is_empty());
    run(&engine);
    engine.run_task_now(&task.id, false).await;
    assert_eq!(alerts.lock().len(), 1);
    assert_eq!(alerts.lock()[0].consecutive_failures, 3);
    assert_eq!(details(&alerts.lock()[0]), ["boom #3", "boom #2", "boom #1"]);
    assert_eq!(task_of(&engine, &task.id).stats.failure_alert_sent_at, None);

    *send_ok.lock() = true;
    run(&engine);
    engine.run_task_now(&task.id, false).await;
    assert_eq!(alerts.lock().len(), 2);
    assert_eq!(alerts.lock()[1].consecutive_failures, 4);
    assert_eq!(details(&alerts.lock()[1]), ["boom #4", "boom #3", "boom #2"]);
    assert_eq!(task_of(&engine, &task.id).stats.failure_alert_sent_at, Some(engine.host().now()));

    run(&engine);
    engine.run_task_now(&task.id, false).await;
    assert_eq!(alerts.lock().len(), 2);

    *succeed.lock() = true;
    run(&engine);
    engine.run_task_now(&task.id, false).await;
    let recovered = task_of(&engine, &task.id);
    assert_eq!((recovered.stats.consecutive_failures, recovered.stats.failure_alert_sent_at), (0, None));

    *succeed.lock() = false;
    for _ in 0..3 {
        run(&engine);
        engine.run_task_now(&task.id, false).await;
    }
    assert_eq!(alerts.lock().len(), 3);
    assert_eq!(alerts.lock()[2].consecutive_failures, 3);
    assert!(task_of(&engine, &task.id).stats.failure_alert_sent_at.is_some());
}

// MARK: - FeishuScheduleTabCleanupPersistenceTests

fn live(pane: &str, task: &str, root: &str) -> ScheduleLiveBoundPane {
    ScheduleLiveBoundPane {
        pane_id: pane.into(),
        scheduled_task_id: Some(task.into()),
        root_message_id: root.into(),
        all_root_message_ids: vec![root.into()],
        restored_from_pane_id: None,
    }
}

fn restored_snapshot(state: AgentActivityState, restored_at: DateTime<Utc>, output_at: Option<DateTime<Utc>>) -> TabCleanupSnapshot {
    let mut snap = snapshot(1, Some(state), output_at.unwrap_or(restored_at));
    snap.restored_at = Some(restored_at);
    snap.last_output_at = output_at;
    snap
}

#[tokio::test]
async fn reclaim_updates_pane_id_across_restarts_via_topic_binding_and_run_record_preserving_activity() {
    let dir = TempDir::new("engine-reclaim");
    let mut host1 = FakeHost::new(utc(2026, 12, 1, 8, 0, 0));
    host1.dispatch = cb(|_| dispatched(Some("block:1"), Some("om_sched_1"), "started"));
    let probe_state = Arc::new(Mutex::new(AgentActivityState::Working));
    let ps = probe_state.clone();
    host1.probe = cb(move |pane: String| {
        if pane == "block:1" {
            PaneActivityProbeResult::Activity(*ps.lock())
        } else {
            PaneActivityProbeResult::Unavailable { reason: "gone".into() }
        }
    });
    let interact_at: Arc<Mutex<Option<DateTime<Utc>>>> = shared();
    let ia = interact_at.clone();
    host1.inspector = cb(move |pane: String| {
        let at = (*ia.lock())?;
        (pane == "block:1").then(|| {
            let mut s = snapshot(1, Some(AgentActivityState::Done), at);
            s.last_user_input_at = Some(at);
            s
        })
    });
    let engine1 = engine_in(&dir, host1);
    let mut input = NewTaskInput::new("Daily Digest", cron("0 8 * * *", "UTC"), "Summarize");
    input.working_directory = dir.0.to_string_lossy().into_owned();
    input.tab_idle_close_hours = Some(2.0);
    let task = engine1.add_task(input).unwrap();
    let run = engine1.run_task_now(&task.id, false).await.unwrap();
    engine1.tick_at(utc(2026, 12, 1, 8, 1, 0)).await;
    *probe_state.lock() = AgentActivityState::Done;
    engine1.host().set_now(utc(2026, 12, 1, 8, 5, 0));
    engine1.tick_at(utc(2026, 12, 1, 8, 5, 0)).await;
    assert_eq!(engine1.settled_tabs().len(), 1);
    assert_eq!(engine1.settled_tabs()[0].root_message_id.as_deref(), Some("om_sched_1"));
    assert_eq!(engine1.settled_tabs()[0].last_activity_at, utc(2026, 12, 1, 8, 5, 0));
    // The user works in the tab at 08:30: the baseline moves (close planned at 10:30).
    let at = utc(2026, 12, 1, 8, 30, 0);
    engine1.host().set_now(at);
    *interact_at.lock() = Some(at);
    engine1.tick_at(at).await;
    engine1.stop();

    // Restart at 09:00: block 1 is gone; the topic binding revives on block 2.
    let live_panes: Arc<Mutex<Vec<ScheduleLiveBoundPane>>> = shared();
    let output_at: Arc<Mutex<Option<DateTime<Utc>>>> = shared();
    let restored_at = Arc::new(Mutex::new(utc(2026, 12, 1, 9, 0, 0)));
    let closed: Arc<Mutex<Vec<String>>> = shared();
    let make_host = |now: DateTime<Utc>| {
        let mut h = FakeHost::new(now);
        h.dispatch = cb(|_| result(RunOutcome::Completed, "unused"));
        let l = live_panes.clone();
        h.live = cb(move |_| l.lock().clone());
        let (l, o, r) = (live_panes.clone(), output_at.clone(), restored_at.clone());
        h.inspector = cb(move |pane: String| {
            l.lock().iter().any(|p| p.pane_id == pane).then(|| restored_snapshot(AgentActivityState::Done, *r.lock(), *o.lock()))
        });
        let (l, c) = (live_panes.clone(), closed.clone());
        h.closer = cb(move |pane: String| {
            c.lock().push(pane.clone());
            l.lock().retain(|p| p.pane_id != pane);
            true
        });
        h
    };
    let now = utc(2026, 12, 1, 9, 0, 0);
    let engine2 = engine_in(&dir, make_host(now));
    engine2.reconcile_on_startup(Some(now)).await;
    engine2.tick_at(now + Duration::seconds(5)).await;
    assert_eq!(engine2.settled_tabs().len(), 1);
    assert_eq!(engine2.settled_tabs()[0].pane_id, "block:1");
    assert!(engine2.settled_tabs()[0].missing_since.is_some());

    *live_panes.lock() = vec![live("block:2", &task.id, "om_sched_1")];
    *output_at.lock() = Some(now + Duration::seconds(20));
    let now = utc(2026, 12, 1, 9, 1, 0);
    engine2.host().set_now(now);
    engine2.tick_at(now).await;
    let tab = engine2.settled_tabs()[0].clone();
    assert_eq!((tab.run_id.as_str(), tab.pane_id.as_str(), tab.missing_since), (run.id.as_str(), "block:2", None));
    assert_eq!(tab.last_activity_at, utc(2026, 12, 1, 8, 30, 0), "the 08:30 baseline survives the restart");
    assert!(closed.lock().is_empty());
    engine2.stop();

    // Restart at 10:00 on block 3: it closes at exactly 10:30.
    let now = utc(2026, 12, 1, 10, 0, 0);
    *restored_at.lock() = now;
    *output_at.lock() = Some(now + Duration::seconds(30));
    *live_panes.lock() = vec![live("block:3", &task.id, "om_sched_1")];
    let engine3 = engine_in(&dir, make_host(now));
    engine3.reconcile_on_startup(Some(now)).await;
    assert_eq!(engine3.settled_tabs()[0].pane_id, "block:3");
    let now = utc(2026, 12, 1, 10, 29, 59);
    engine3.host().set_now(now);
    engine3.tick_at(now).await;
    assert!(closed.lock().is_empty());
    let now = utc(2026, 12, 1, 10, 30, 0);
    engine3.host().set_now(now);
    engine3.tick_at(now).await;
    assert_eq!(*closed.lock(), vec!["block:3".to_string()]);
    assert!(engine3.settled_tabs().is_empty());
    assert!(ScheduleStore::open(&dir.0).settled_tabs().is_empty());
}

fn legacy_run(id: &str, task: &ScheduledTask, start: DateTime<Utc>, finished: DateTime<Utc>, completed: Option<DateTime<Utc>>, outcome: RunOutcome, message: &str) -> ScheduleRunRecord {
    let mut r = ScheduleRunRecord::new(task.id.clone(), task.name.clone(), start, finished, TriggerKind::Scheduled, outcome);
    r.id = id.into();
    r.completed_at = completed;
    r.message_id = Some(message.into());
    r.pane_id = Some(format!("block:old-{id}"));
    r
}

#[tokio::test]
async fn reclaim_creates_entries_for_pre_p14_legacy_tabs_using_completed_at_or_finished_at_fallback() {
    let dir = TempDir::new("engine-legacy-reclaim");
    let (t_start, t_completed, t_finished) = (utc(2026, 12, 1, 7, 0, 0), utc(2026, 12, 1, 7, 10, 0), utc(2026, 12, 1, 7, 15, 0));
    let mut task = ScheduledTask::new("task-legacy", "Legacy Job", cron("0 7 * * *", "UTC"), "Run");
    task.tab_idle_close_hours = Some(2.0);
    let mut store = ScheduleStore::open(&dir.0);
    store.replace_tasks(vec![task.clone()]);
    store.append_run(legacy_run("run-legacy-a", &task, t_start, t_finished, Some(t_completed), RunOutcome::Completed, "om_legacy_a"));
    store.append_run(legacy_run("run-legacy-b", &task, t_start, t_finished, None, RunOutcome::Interrupted, "om_legacy_b"));
    assert!(store.settled_tabs().is_empty());

    let restored = utc(2026, 12, 1, 9, 9, 0);
    let mut host = FakeHost::new(utc(2026, 12, 1, 9, 10, 0));
    let closed: Arc<Mutex<Vec<String>>> = shared();
    let (c, tid) = (closed.clone(), task.id.clone());
    host.live = cb(move |_| {
        [live("block:A", &tid, "om_legacy_a"), live("block:B", &tid, "om_legacy_b")]
            .into_iter()
            .filter(|p| !c.lock().contains(&p.pane_id))
            .collect()
    });
    let c = closed.clone();
    host.inspector = cb(move |pane: String| {
        (!c.lock().contains(&pane)).then(|| restored_snapshot(AgentActivityState::Idle, restored, Some(restored + Duration::seconds(15))))
    });
    let c = closed.clone();
    host.closer = cb(move |pane: String| {
        c.lock().push(pane);
        true
    });
    let engine = ScheduleEngine::new(Arc::new(host), store, None, None);
    engine.tick_at(utc(2026, 12, 1, 9, 10, 0)).await;
    assert_eq!(*closed.lock(), vec!["block:A".to_string()]);
    let entry = engine.settled_tabs();
    assert_eq!(entry.len(), 1);
    assert_eq!((entry[0].run_id.as_str(), entry[0].pane_id.as_str()), ("run-legacy-b", "block:B"));
    assert_eq!((entry[0].last_activity_at, entry[0].outcome), (t_finished, RunOutcome::Interrupted));
    engine.host().set_now(utc(2026, 12, 1, 9, 15, 0));
    engine.tick_at(utc(2026, 12, 1, 9, 15, 0)).await;
    assert_eq!(*closed.lock(), vec!["block:A".to_string(), "block:B".to_string()]);
    assert!(engine.settled_tabs().is_empty());
}

#[tokio::test]
async fn missing_pane_entries_are_retained_until_expiry_window_then_pruned() {
    let dir = TempDir::new("engine-missing-pane");
    let t0 = utc(2026, 12, 1, 9, 0, 0);
    let mut task = ScheduledTask::new("task-missing", "Missing Job", cron("0 9 * * *", "UTC"), "Run");
    task.tab_idle_close_hours = Some(48.0);
    let mut store = ScheduleStore::open(&dir.0);
    store.replace_tasks(vec![task.clone()]);
    store.append_run(legacy_run("run-recovered", &task, t0, t0, Some(t0), RunOutcome::Completed, "om_recovered"));
    store.replace_settled_tabs(vec![
        ScheduleSettledTab::new("run-missing", task.id.clone(), Some("om_missing".into()), "block:missing", RunOutcome::Completed, t0, Some(t0), None),
        ScheduleSettledTab::new("run-recovered", task.id.clone(), Some("om_recovered".into()), "block:recovered-old", RunOutcome::Completed, t0, Some(t0), None),
    ]);
    let live_panes: Arc<Mutex<Vec<ScheduleLiveBoundPane>>> = shared();
    let mut host = FakeHost::new(t0);
    let l = live_panes.clone();
    host.live = cb(move |_| l.lock().clone());
    let l = live_panes.clone();
    host.inspector = cb(move |pane: String| {
        l.lock().iter().any(|p| p.pane_id == pane).then(|| restored_snapshot(AgentActivityState::Idle, t0, None))
    });
    let engine = ScheduleEngine::new(Arc::new(host), store, None, None);
    let mut config = engine.config();
    config.missing_settled_tab_expiry_interval = 24.0 * 3600.0;
    engine.set_config(config);

    let first_missing = t0 + Duration::seconds(60);
    engine.tick_at(first_missing).await;
    assert_eq!(engine.settled_tabs().len(), 2);
    assert_eq!(engine.settled_tabs().iter().find(|t| t.run_id == "run-missing").unwrap().missing_since, Some(first_missing));

    *live_panes.lock() = vec![ScheduleLiveBoundPane { all_root_message_ids: vec![], ..live("block:recovered-new", &task.id, "om_recovered") }];
    engine.tick_at(first_missing + Duration::hours(12)).await;
    assert_eq!(engine.settled_tabs().len(), 2);
    let recovered = engine.settled_tabs().into_iter().find(|t| t.run_id == "run-recovered").unwrap();
    assert_eq!((recovered.pane_id.as_str(), recovered.missing_since), ("block:recovered-new", None));

    engine.tick_at(first_missing + Duration::seconds(24 * 3600 - 1)).await;
    assert_eq!(engine.settled_tabs().len(), 2);
    engine.tick_at(first_missing + Duration::hours(24)).await;
    assert_eq!(engine.settled_tabs().iter().map(|t| t.run_id.clone()).collect::<Vec<_>>(), ["run-recovered"]);
    assert_eq!(ScheduleStore::open(&dir.0).settled_tabs().iter().map(|t| t.run_id.clone()).collect::<Vec<_>>(), ["run-recovered"]);
}

#[tokio::test]
async fn last_activity_at_persistence_is_throttled_and_flushed_on_window_or_stop() {
    let dir = TempDir::new("engine-throttle");
    let t0 = utc(2026, 12, 1, 9, 0, 0);
    let mut task = ScheduledTask::new("task-throttle", "Throttle Task", cron("0 9 * * *", "UTC"), "Run");
    task.tab_idle_close_hours = Some(12.0);
    let mut store = ScheduleStore::open(&dir.0);
    store.replace_tasks(vec![task.clone()]);
    let input_at: Arc<Mutex<Option<DateTime<Utc>>>> = shared();
    let mut host = FakeHost::new(t0);
    let i = input_at.clone();
    host.inspector = cb(move |pane: String| {
        (pane == "block:P").then(|| {
            let at = *i.lock();
            let mut s = snapshot(1, Some(AgentActivityState::Idle), at.unwrap_or(t0));
            s.last_user_input_at = at;
            s
        })
    });
    let engine = ScheduleEngine::new(Arc::new(host), store, None, None);
    engine.track_settled_tab(ScheduleSettledTab::new("run-throttle-1", task.id.clone(), Some("om_throttle_1".into()), "block:P", RunOutcome::Completed, t0, Some(t0), None));
    assert_eq!(engine.settled_tabs_save_count(), 1);

    let at = |secs: i64| t0 + Duration::seconds(secs);
    *input_at.lock() = Some(at(10));
    engine.host().set_now(at(10));
    engine.tick_at(at(10)).await;
    assert_eq!(engine.settled_tabs_save_count(), 2);
    assert_eq!(engine.persisted_settled_tabs()[0].last_activity_at, at(10));
    for offset in [20, 35, 50] {
        *input_at.lock() = Some(at(offset));
        engine.host().set_now(at(offset));
        engine.tick_at(at(offset)).await;
        assert_eq!(engine.settled_tabs_save_count(), 2, "throttled within 60 s");
        assert_eq!(engine.settled_tabs()[0].last_activity_at, at(offset));
    }
    engine.host().set_now(at(70));
    engine.tick_at(at(70)).await;
    assert_eq!(engine.settled_tabs_save_count(), 3);
    assert_eq!(engine.persisted_settled_tabs()[0].last_activity_at, at(50));
    engine.host().set_now(at(85));
    engine.tick_at(at(85)).await;
    assert_eq!(engine.settled_tabs_save_count(), 3);
    *input_at.lock() = Some(at(90));
    engine.host().set_now(at(90));
    engine.tick_at(at(90)).await;
    assert_eq!(engine.settled_tabs_save_count(), 3);
    assert_eq!(engine.settled_tabs()[0].last_activity_at, at(90));
    engine.stop();
    assert_eq!(engine.settled_tabs_save_count(), 4);
    assert_eq!(ScheduleStore::open(&dir.0).settled_tabs()[0].last_activity_at, at(90));
    engine.record_topic_root_message_id("om_lazy_root", "block:P");
    assert_eq!(engine.settled_tabs_save_count(), 5);
    assert_eq!(ScheduleStore::open(&dir.0).settled_tabs()[0].root_message_id.as_deref(), Some("om_lazy_root"));
}

#[tokio::test]
async fn interrupted_startup_run_is_reclaimed_after_binding_revives_and_active_run_is_never_claimed() {
    let dir = TempDir::new("engine-interrupt-reclaim");
    let (t_start, t_restart) = (utc(2026, 12, 1, 8, 0, 0), utc(2026, 12, 1, 9, 0, 0));
    let mut interrupted = ScheduledTask::new("task-interrupted", "Interrupted Job", cron("0 8 * * *", "UTC"), "Work");
    interrupted.tab_idle_close_hours = Some(1.0);
    let mut active = ScheduledTask::new("task-active", "Active Job", cron("0 8 * * *", "UTC"), "Work");
    active.tab_idle_close_hours = Some(1.0);
    let mut store = ScheduleStore::open(&dir.0);
    store.replace_tasks(vec![interrupted.clone(), active.clone()]);
    let mut run_i = ScheduleRunRecord::new(interrupted.id.clone(), interrupted.name.clone(), t_start, t_start, TriggerKind::Scheduled, RunOutcome::Dispatched);
    run_i.id = "run-interrupted".into();
    run_i.message_id = Some("om_interrupted".into());
    run_i.pane_id = Some("block:old".into());
    let mut run_a = ScheduleRunRecord::new(active.id.clone(), active.name.clone(), t_start, t_start, TriggerKind::Scheduled, RunOutcome::Dispatched);
    run_a.id = "run-still-active".into();
    run_a.message_id = Some("om_active".into());
    run_a.pane_id = Some("block:active".into());
    store.append_run(run_i);
    store.append_run(run_a);
    let active_run = |run: &str, task: &ScheduledTask, pane: &str, msg: &str, observed: bool| ScheduleActiveRun {
        run_id: run.into(),
        task_id: task.id.clone(),
        task_name: task.name.clone(),
        pane_id: Some(pane.into()),
        message_id: Some(msg.into()),
        started_at: t_start,
        dispatched_at: Some(t_start),
        scheduled_for: None,
        trigger_kind: TriggerKind::Scheduled,
        run_number: None,
        has_observed_working: observed,
        blocked_since: None,
        blocked_reminder_sent: false,
    };
    store.replace_active_runs(vec![
        active_run("run-interrupted", &interrupted, "block:old", "om_interrupted", false),
        active_run("run-still-active", &active, "block:active", "om_active", true),
    ]);

    let live_bound: Arc<Mutex<Vec<ScheduleLiveBoundPane>>> = Arc::new(Mutex::new(vec![live("block:active", &active.id, "om_active")]));
    let closed: Arc<Mutex<Vec<String>>> = shared();
    let mut host = FakeHost::new(t_restart);
    host.probe = cb(|pane: String| {
        if pane == "block:active" {
            PaneActivityProbeResult::Activity(AgentActivityState::Working)
        } else {
            PaneActivityProbeResult::Unavailable { reason: "not revived yet".into() }
        }
    });
    let l = live_bound.clone();
    host.live = cb(move |_| l.lock().clone());
    let l = live_bound.clone();
    host.inspector = cb(move |pane: String| {
        l.lock().iter().any(|p| p.pane_id == pane).then(|| {
            let state = if pane == "block:active" { AgentActivityState::Working } else { AgentActivityState::Idle };
            restored_snapshot(state, t_restart, None)
        })
    });
    let (l, c) = (live_bound.clone(), closed.clone());
    host.closer = cb(move |pane: String| {
        c.lock().push(pane.clone());
        l.lock().retain(|p| p.pane_id != pane);
        true
    });
    let engine = ScheduleEngine::new(Arc::new(host), store, None, None);
    engine.reconcile_on_startup(Some(t_restart)).await;
    let ids = |v: Vec<String>| v;
    assert_eq!(ids(engine.active_runs().into_iter().map(|r| r.run_id).collect()), ["run-still-active"]);
    assert_eq!(ids(engine.settled_tabs().into_iter().map(|t| t.run_id).collect()), ["run-interrupted"]);
    assert_eq!(engine.settled_tabs()[0].outcome, RunOutcome::Interrupted);

    live_bound.lock().push(live("block:new", &interrupted.id, "om_interrupted"));
    engine.host().set_now(t_restart + Duration::seconds(30));
    engine.tick_at(t_restart + Duration::seconds(30)).await;
    assert_eq!(ids(engine.settled_tabs().into_iter().map(|t| t.run_id).collect()), ["run-interrupted"]);
    assert_eq!(engine.settled_tabs()[0].pane_id, "block:new");
    assert!(closed.lock().is_empty());

    engine.host().set_now(t_restart + Duration::hours(1));
    engine.tick_at(t_restart + Duration::hours(1)).await;
    assert_eq!(*closed.lock(), vec!["block:new".to_string()]);
    assert!(engine.settled_tabs().is_empty());
    assert_eq!(ids(engine.active_runs().into_iter().map(|r| r.run_id).collect()), ["run-still-active"]);
}

// MARK: - FeishuSchedulePreconditionSilentCleanupTests

#[cfg(unix)]
#[tokio::test]
async fn precondition_integration_with_ledger_and_skip_precondition_flag() {
    let dir = TempDir::new("engine-precondition");
    let now = sh(2026, 12, 1, 9, 0);
    let mut host = FakeHost::new(now);
    let count = Arc::new(AtomicUsize::new(0));
    let c = count.clone();
    host.dispatch = cb(move |_| {
        c.fetch_add(1, Ordering::SeqCst);
        result(RunOutcome::Completed, "ok")
    });
    let alerts = Arc::new(AtomicUsize::new(0));
    let a = alerts.clone();
    host.failure = cb(move |_| {
        a.fetch_add(1, Ordering::SeqCst);
        true
    });
    host.edit_settings(|s| s.failure_alert_threshold = 2);
    let engine = engine_in(&dir, host);
    let mut input = notify_task("Gated Brief", cron("0 9 * * *", "Asia/Shanghai"), "Run gated brief");
    input.working_directory = dir.0.to_string_lossy().into_owned();
    input.precondition = Some(SchedulePrecondition::new(r#"echo "skip: nothing new today""#, true));
    let task = engine.add_task(input).unwrap();

    engine.with_store(|s| {
        let mut tasks = s.tasks().to_vec();
        tasks[0].next_run_at = Some(now);
        s.replace_tasks(tasks);
    });
    engine.tick().await;
    assert_eq!(count.load(Ordering::SeqCst), 0);
    let first = engine.runs()[0].clone();
    assert_eq!((first.outcome, first.detail.as_str(), first.completed_at), (RunOutcome::SkippedPrecondition, "skip: nothing new today", None));
    let t = task_of(&engine, &task.id);
    assert_eq!((t.stats.skipped, t.stats.failed, t.stats.consecutive_failures), (1, 0, 0));

    assert_eq!(engine.run_task_now(&task.id, false).await.unwrap().outcome, RunOutcome::SkippedPrecondition);
    assert_eq!(count.load(Ordering::SeqCst), 0);
    assert_eq!(task_of(&engine, &task.id).stats.skipped, 2);
    assert_eq!(engine.run_task_now(&task.id, true).await.unwrap().outcome, RunOutcome::Completed);
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(task_of(&engine, &task.id).stats.completed, 1);

    engine.update_task(&task.id, ScheduledTaskPatch { precondition: Some(PreconditionPatch::SetEnabled(false)), ..Default::default() }).unwrap();
    assert_eq!(engine.run_task_now(&task.id, false).await.unwrap().outcome, RunOutcome::Completed);
    assert_eq!(count.load(Ordering::SeqCst), 2);

    engine
        .update_task(&task.id, ScheduledTaskPatch { precondition: Some(PreconditionPatch::Set { script: "exit 3".into(), enabled: Some(true) }), ..Default::default() })
        .unwrap();
    assert_eq!(engine.run_task_now(&task.id, false).await.unwrap().outcome, RunOutcome::Failed);
    assert_eq!(alerts.load(Ordering::SeqCst), 0);
    assert_eq!(engine.run_task_now(&task.id, false).await.unwrap().outcome, RunOutcome::Failed);
    assert_eq!(count.load(Ordering::SeqCst), 2);
    assert_eq!(alerts.load(Ordering::SeqCst), 1);
    let t = task_of(&engine, &task.id);
    assert_eq!((t.stats.failed, t.stats.consecutive_failures), (2, 2));
}

// MARK: - FeishuScheduleReviewFixesTests

#[tokio::test]
async fn f4_deleting_running_task_settles_dispatched_run_as_interrupted_and_removes_active_run() {
    let dir = TempDir::new("engine-delete-running");
    let fixed = sh(2026, 12, 1, 9, 0);
    let mut host = FakeHost::new(fixed);
    host.dispatch = cb(|_| dispatched(Some("block:running"), Some("om_running_1"), "Started Claude Code"));
    let engine = engine_in(&dir, host);
    let task = engine.add_task(NewTaskInput::new("Long Running Job", cron("0 9 * * *", "Asia/Shanghai"), "Run long job")).unwrap();
    let run = engine.run_task_now(&task.id, false).await.unwrap();
    assert_eq!(run.outcome, RunOutcome::Dispatched);
    assert_eq!(engine.active_runs().len(), 1);
    let before = engine.host().runs_changed.load(Ordering::SeqCst);
    engine.host().set_now(fixed + Duration::seconds(120));
    assert_eq!(engine.delete_task(&task.id).map(|t| t.id), Some(task.id.clone()));
    assert!(engine.active_runs().is_empty());
    assert!(engine.find_task(&task.id).is_none());
    assert!(engine.host().runs_changed.load(Ordering::SeqCst) > before);
    let settled = engine.runs().into_iter().find(|r| r.id == run.id).unwrap();
    assert_eq!((settled.outcome, settled.completed_at), (RunOutcome::Interrupted, Some(fixed + Duration::seconds(120))));
    assert_eq!(settled.detail, fugue_conversations::i18n::l("Task deleted."));
    let reloaded = ScheduleStore::open(&dir.0);
    assert!(reloaded.active_runs().is_empty());
    assert_eq!(reloaded.runs().iter().find(|r| r.id == run.id).unwrap().outcome, RunOutcome::Interrupted);
    assert_eq!(fugue_conversations::i18n::l_in(fugue_conversations::i18n::Language::SimplifiedChinese, "Task deleted."), "任务已删除。");
}

#[tokio::test]
async fn f6_calendar_expiry_evaluation_throttled_to_once_per_hour_with_immediate_refresh() {
    let dir = TempDir::new("engine-expiry-throttle");
    let local = dir.path("feishu-work-calendars.json");
    let auto = dir.path("feishu-work-calendars.auto.json");
    std::fs::write(
        &local,
        r#"{"version":1,"calendars":{"cn":{"timeZone":"Asia/Shanghai","coverage":{"start":"2026-01-01","end":"2028-12-31"},"workWeek":[1,2,3,4,5],"restDates":[],"workDates":[]}}}"#,
    )
    .unwrap();
    let mut host = FakeHost::new(sh(2027, 12, 1, 9, 0));
    let alerts = Arc::new(AtomicUsize::new(0));
    let a = alerts.clone();
    host.calendar = cb(move |_| {
        a.fetch_add(1, Ordering::SeqCst);
        true
    });
    let engine = ScheduleEngine::new(Arc::new(host), ScheduleStore::open(&dir.0), Some(local.clone()), Some(auto));
    let mut input = notify_task("Expiry Throttle Task", cron("0 23 * * *", "Asia/Shanghai"), "Ping");
    input.calendar_id = Some("cn".into());
    engine.add_task(input).unwrap();

    engine.tick_at(sh(2027, 12, 1, 9, 0)).await;
    assert_eq!((engine.calendar_expiry_evaluation_count(), alerts.load(Ordering::SeqCst)), (1, 0));
    std::fs::remove_file(&local).unwrap();
    for minute in [10, 30, 59] {
        let at = sh(2027, 12, 1, 9, minute);
        engine.host().set_now(at);
        engine.tick_at(at).await;
        assert_eq!((engine.calendar_expiry_evaluation_count(), alerts.load(Ordering::SeqCst)), (1, 0));
    }
    let at = sh(2027, 12, 1, 10, 0);
    engine.host().set_now(at);
    engine.tick_at(at).await;
    assert_eq!((engine.calendar_expiry_evaluation_count(), alerts.load(Ordering::SeqCst)), (2, 1));

    let mut state = engine.calendar_state();
    state.last_expiry_reminder_at_by_calendar.clear();
    engine.with_store(|s| s.replace_calendar_state(serde_json::to_value(&state).unwrap()));
    let at = sh(2027, 12, 1, 10, 5);
    engine.host().set_now(at);
    engine.tick_at(at).await;
    assert_eq!((engine.calendar_expiry_evaluation_count(), alerts.load(Ordering::SeqCst)), (2, 1));
    engine.refresh_work_calendars(Some(at)).await;
    assert_eq!((engine.calendar_expiry_evaluation_count(), alerts.load(Ordering::SeqCst)), (3, 2));
}

// MARK: - FeishuScheduleMissedAlertTests

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tick_missed_alerts_send_per_task_respect_toggle_and_do_not_block_scheduling() {
    let dir = TempDir::new("engine-missed-tick");
    let mut host = FakeHost::new(sh(2026, 12, 1, 8, 50));
    let ids: Arc<Mutex<Vec<String>>> = shared();
    let i = ids.clone();
    host.dispatch = cb(move |req: DispatchRequest| {
        i.lock().push(req.task.id.clone());
        result(RunOutcome::Completed, "ok")
    });
    host.edit_settings(|s| s.default_target = ScheduleTarget::Group("oc_sched_main".into()));
    let contexts: Arc<Mutex<Vec<ScheduleMissedAlertContext>>> = shared();
    let c = contexts.clone();
    host.missed = cb(move |ctx| {
        c.lock().push(ctx);
        true
    });
    let gate = Arc::new(Semaphore::new(0));
    *host.missed_gate.lock() = Some(gate.clone());
    let engine = engine_in(&dir, host);
    let add = |name: &str, expr: &str, target: ScheduleTarget, missed: bool| {
        let mut input = notify_task(name, cron(expr, "Asia/Shanghai"), "Run");
        input.target = Some(target);
        input.missed_alert = missed;
        engine.add_task(input).unwrap()
    };
    let a = add("Alpha Sync", "*/10 * * * *", ScheduleTarget::Inherit, true);
    let b = add("Beta Sync", "*/10 * * * *", ScheduleTarget::Group("oc_sched_main".into()), true);
    let muted = add("Muted Sync", "*/10 * * * *", ScheduleTarget::Inherit, false);
    let due = add("Daily Within Grace", "0 9 * * *", ScheduleTarget::Inherit, true);

    engine.host().set_now(sh(2026, 12, 1, 10, 30));
    engine.tick().await;
    assert_eq!(*ids.lock(), vec![due.id.clone()], "a slow missed alert must not hold up the due task");
    for t in [&a, &b, &muted] {
        assert_eq!(task_of(&engine, &t.id).stats.missed, 1);
    }
    for _ in 0..100 {
        if contexts.lock().len() == 2 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(contexts.lock().len(), 2, "one alert per missed task, the muted one left out");
    assert!(contexts.lock().iter().all(|c| c.source == MissedAlertSource::Tick && c.items.len() == 1));
    let mut got: Vec<String> = contexts.lock().iter().map(|c| c.items[0].task.id.clone()).collect();
    got.sort();
    let mut want = vec![a.id.clone(), b.id.clone()];
    want.sort();
    assert_eq!(got, want);
    gate.add_permits(2);
    engine.wait_for_in_flight_missed_alerts().await;
    assert_eq!((engine.pending_missed_alert_count(), engine.abandoned_missed_alert_count()), (0, 0));
}

#[tokio::test]
async fn startup_reconciliation_merges_missed_alerts_per_destination_and_skips_disabled() {
    let dir = TempDir::new("engine-missed-startup");
    let seed = engine_in(&dir, FakeHost::new(sh(2026, 12, 1, 8, 50)));
    let add = |name: &str, expr: &str, target: ScheduleTarget, missed: bool| {
        let mut input = notify_task(name, cron(expr, "Asia/Shanghai"), "Run");
        input.target = Some(target);
        input.missed_alert = missed;
        seed.add_task(input).unwrap()
    };
    let inherit = add("Morning Brief", "0 9 * * *", ScheduleTarget::Inherit, true);
    let explicit = add("Status Digest", "30 9 * * *", ScheduleTarget::Group("oc_sched_team".into()), true);
    let dm = add("Private Check", "15 9 * * *", ScheduleTarget::Direct, true);
    let muted = add("Silent Missed", "45 9 * * *", ScheduleTarget::Inherit, false);

    let mut host = FakeHost::new(sh(2026, 12, 3, 15, 0));
    host.edit_settings(|s| s.default_target = ScheduleTarget::Group("oc_sched_team".into()));
    let contexts: Arc<Mutex<Vec<ScheduleMissedAlertContext>>> = shared();
    let c = contexts.clone();
    host.missed = cb(move |ctx| {
        c.lock().push(ctx);
        true
    });
    let engine = engine_in(&dir, host);
    engine.reconcile_on_startup(None).await;
    engine.wait_for_in_flight_missed_alerts().await;
    for t in [&inherit, &explicit, &dm, &muted] {
        assert_eq!(task_of(&engine, &t.id).stats.missed, 1);
    }
    let contexts = contexts.lock().clone();
    assert_eq!(contexts.len(), 2, "merged per destination");
    let group = contexts.iter().find(|c| c.destination_key == "oc_sched_team").unwrap();
    let names: Vec<String> = group.items.iter().map(|i| i.task.name.clone()).collect();
    assert!(names.contains(&"Morning Brief".to_string()) && names.contains(&"Status Digest".to_string()) && names.len() == 2);
    assert_eq!(group.source, MissedAlertSource::StartupReconciliation);
    let direct = contexts.iter().find(|c| c.destination_key == "direct").unwrap();
    assert_eq!(direct.items.iter().map(|i| i.task.name.clone()).collect::<Vec<_>>(), ["Private Check"]);
}

#[tokio::test]
async fn missed_alert_retries_on_next_tick_up_to_three_times_then_abandons() {
    let dir = TempDir::new("engine-missed-retry");
    let mut host = FakeHost::new(sh(2026, 12, 1, 8, 50));
    let attempts: Arc<Mutex<HashMap<String, usize>>> = shared();
    let succeed_on: Arc<Mutex<HashMap<String, usize>>> = shared();
    let (a, s) = (attempts.clone(), succeed_on.clone());
    host.dispatch = cb(|_| result(RunOutcome::Completed, "ok"));
    host.missed = cb(move |ctx: ScheduleMissedAlertContext| {
        let id = ctx.items.first().map(|i| i.task.id.clone()).unwrap_or_default();
        let mut a = a.lock();
        let n = a.entry(id.clone()).or_default();
        *n += 1;
        s.lock().get(&id) == Some(n)
    });
    let engine = engine_in(&dir, host);
    let recover = engine.add_task(notify_task("Recover On Attempt 2", cron("0 9 * * *", "Asia/Shanghai"), "Run 1")).unwrap();
    let fail = engine.add_task(notify_task("Always Failing Send", cron("0 9 * * *", "Asia/Shanghai"), "Run 2")).unwrap();
    succeed_on.lock().insert(recover.id.clone(), 2);
    let tick = |minute: u32| {
        let engine = engine.clone();
        async move {
            engine.host().set_now(sh(2026, 12, 1, 12, minute));
            engine.tick().await;
            engine.wait_for_in_flight_missed_alerts().await;
        }
    };
    let n = |id: &str| attempts.lock().get(id).copied().unwrap_or(0);
    tick(0).await;
    assert_eq!((n(&recover.id), n(&fail.id)), (1, 1));
    assert_eq!((engine.pending_missed_alert_count(), engine.abandoned_missed_alert_count()), (2, 0));
    tick(1).await;
    assert_eq!((n(&recover.id), n(&fail.id)), (2, 2));
    assert_eq!((engine.pending_missed_alert_count(), engine.abandoned_missed_alert_count()), (1, 0));
    tick(2).await;
    assert_eq!((n(&recover.id), n(&fail.id)), (2, 3));
    assert_eq!((engine.pending_missed_alert_count(), engine.abandoned_missed_alert_count()), (0, 1));
    tick(3).await;
    assert_eq!(n(&fail.id), 3);
    assert_eq!(engine.abandoned_missed_alert_count(), 1);

    // Startup alerts retry the same way.
    let mut host2 = FakeHost::new(sh(2026, 12, 4, 15, 0));
    let startup = Arc::new(AtomicUsize::new(0));
    let s2 = startup.clone();
    host2.missed = cb(move |ctx: ScheduleMissedAlertContext| {
        assert_eq!(ctx.source, MissedAlertSource::StartupReconciliation);
        assert_eq!(ctx.items.len(), 2);
        s2.fetch_add(1, Ordering::SeqCst);
        false
    });
    let restarted = engine_in(&dir, host2);
    restarted.reconcile_on_startup(None).await;
    restarted.wait_for_in_flight_missed_alerts().await;
    assert_eq!((startup.load(Ordering::SeqCst), restarted.pending_missed_alert_count()), (1, 1));
    for (minute, expected) in [(1, 2), (2, 3), (3, 3)] {
        restarted.host().set_now(sh(2026, 12, 4, 15, minute));
        restarted.tick().await;
        restarted.wait_for_in_flight_missed_alerts().await;
        assert_eq!(startup.load(Ordering::SeqCst), expected);
    }
    assert_eq!((restarted.pending_missed_alert_count(), restarted.abandoned_missed_alert_count()), (0, 1));
}

// MARK: - FeishuScheduleTimeZoneTests

#[tokio::test]
async fn add_and_update_time_zone_rules_preserve_original_recompute_next_run_and_reject_invalid() {
    let dir = TempDir::new("engine-tz-rules");
    let host = FakeHost::new(tz_date("UTC", 2026, 12, 1, 0, 30, 0));
    host.set_system("America/Los_Angeles");
    let engine = engine_in(&dir, host);
    let la = |y, mo, d, h, mi| tz_date("America/Los_Angeles", y, mo, d, h, mi, 0);
    let sg = |y, mo, d, h, mi| tz_date("Asia/Singapore", y, mo, d, h, mi, 0);
    let bare = |expr: &str| ScheduleTrigger::Cron { expression: expr.into(), time_zone_id: None };

    let sys = engine.add_task(NewTaskInput::new("System Fallback", bare("0 9 * * *"), "hi")).unwrap();
    assert_eq!(sys.trigger, cron("0 9 * * *", "America/Los_Angeles"));
    assert_eq!(sys.next_run_at, Some(la(2026, 12, 1, 9, 0)));

    engine.host().edit_settings(|s| s.default_time_zone = Some("Asia/Singapore".into()));
    let sg_task = engine.add_task(NewTaskInput::new("SG Default", bare("0 9 * * *"), "hi")).unwrap();
    assert_eq!(sg_task.trigger, cron("0 9 * * *", "Asia/Singapore"));
    assert_eq!(sg_task.next_run_at, Some(sg(2026, 12, 1, 9, 0)));

    let tokyo = engine.add_task(NewTaskInput::new("Tokyo Explicit", cron("0 10 * * *", "Asia/Tokyo"), "hi")).unwrap();
    assert_eq!(tokyo.trigger, cron("0 10 * * *", "Asia/Tokyo"));
    assert_eq!(
        engine.add_task(NewTaskInput::new("Bad TZ", cron("0 9 * * *", "Mars/Olympus"), "hi")).unwrap_err(),
        ScheduleError::InvalidTimeZone("Mars/Olympus".into())
    );

    engine.host().edit_settings(|s| s.default_time_zone = Some("Europe/London".into()));
    let cron_only = engine.update_task(&sg_task.id, ScheduledTaskPatch { trigger: Some(bare("30 9 * * *")), ..Default::default() }).unwrap();
    assert_eq!(cron_only.trigger, cron("30 9 * * *", "Asia/Singapore"));
    assert_eq!(cron_only.next_run_at, Some(sg(2026, 12, 1, 9, 30)));
    let tz_only = engine
        .update_task(&sg_task.id, ScheduledTaskPatch { time_zone_id: Some("America/New_York".into()), ..Default::default() })
        .unwrap();
    assert_eq!(tz_only.trigger, cron("30 9 * * *", "America/New_York"));
    assert_eq!(tz_only.next_run_at, Some(tz_date("America/New_York", 2026, 12, 1, 9, 30, 0)));
    let both = engine
        .update_task(
            &sg_task.id,
            ScheduledTaskPatch { trigger: Some(bare("15 8 * * *")), time_zone_id: Some("Asia/Singapore".into()), ..Default::default() },
        )
        .unwrap();
    assert_eq!(both.trigger, cron("15 8 * * *", "Asia/Singapore"));
    assert_eq!(both.next_run_at, Some(sg(2026, 12, 2, 8, 15)));
    assert_eq!(
        engine.update_task(&sg_task.id, ScheduledTaskPatch { time_zone_id: Some("GMT+8".into()), ..Default::default() }).unwrap_err(),
        ScheduleError::InvalidTimeZone("GMT+8".into())
    );
    let interval = engine.add_task(NewTaskInput::new("Every 30m", ScheduleTrigger::Interval { minutes: 30 }, "ping")).unwrap();
    assert_eq!(
        engine.update_task(&interval.id, ScheduledTaskPatch { time_zone_id: Some("Asia/Singapore".into()), ..Default::default() }).unwrap_err(),
        ScheduleError::TimeZoneUnsupportedForNonCron
    );
    let switched = engine.update_task(&interval.id, ScheduledTaskPatch { trigger: Some(bare("0 12 * * *")), ..Default::default() }).unwrap();
    assert_eq!(switched.trigger, cron("0 12 * * *", "Europe/London"));
}

#[tokio::test]
async fn task_still_fires_on_asia_singapore_time_when_system_time_zone_is_los_angeles() {
    let dir = TempDir::new("engine-tz-fire");
    let sg = |y, mo, d, h, mi, s| tz_date("Asia/Singapore", y, mo, d, h, mi, s);
    let mut host = FakeHost::new(sg(2026, 12, 1, 8, 55, 0));
    host.set_system("America/Los_Angeles");
    let fired: Arc<Mutex<Vec<DateTime<Utc>>>> = shared();
    let f = fired.clone();
    host.dispatch = cb(move |req: DispatchRequest| {
        f.lock().push(req.scheduled_at);
        result(RunOutcome::Completed, "ok")
    });
    let engine = engine_in(&dir, host);
    let task = engine.add_task(NewTaskInput::new("SG 9AM", cron("0 9 * * *", "Asia/Singapore"), "morning")).unwrap();
    assert_eq!(task.next_run_at, Some(sg(2026, 12, 1, 9, 0, 0)));
    engine.host().set_now(sg(2026, 12, 1, 8, 59, 0));
    engine.tick().await;
    assert!(fired.lock().is_empty());
    engine.host().set_now(sg(2026, 12, 1, 9, 0, 10));
    engine.tick().await;
    assert_eq!(*fired.lock(), vec![sg(2026, 12, 1, 9, 0, 0)]);
    assert_eq!(task_of(&engine, &task.id).next_run_at, Some(sg(2026, 12, 2, 9, 0, 0)));
    engine.host().set_now(tz_date("America/Los_Angeles", 2026, 12, 1, 9, 0, 0));
    engine.tick().await;
    assert_eq!(fired.lock().len(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn engine_passes_task_runtime_time_zone_to_real_bash_precondition_for_cron_and_interval() {
    let dir = TempDir::new("engine-tz-bash");
    let mut host = FakeHost::new(sh(2026, 12, 1, 9, 0));
    host.set_system("America/Los_Angeles");
    host.edit_settings(|s| s.default_time_zone = Some("Asia/Singapore".into()));
    host.dispatch = cb(|_| result(RunOutcome::Completed, "ran"));
    let engine = engine_in(&dir, host);
    let script = r#"if [ "$TZ" = "Asia/Singapore" ] && [ "$FUGUE_SCHEDULE_TIME_ZONE" = "Asia/Singapore" ]; then echo 1; else printf 'bad=%s|%s\n' "$TZ" "$FUGUE_SCHEDULE_TIME_ZONE"; fi"#;
    for (name, trigger) in [("Cron Pre", cron("0 9 * * *", "Asia/Singapore")), ("Interval Pre", ScheduleTrigger::Interval { minutes: 60 })] {
        let mut input = NewTaskInput::new(name, trigger, "go");
        input.working_directory = dir.0.to_string_lossy().into_owned();
        input.precondition = Some(SchedulePrecondition::new(script, true));
        let task = engine.add_task(input).unwrap();
        let run = engine.run_task_now(&task.id, false).await.unwrap();
        assert_eq!(run.outcome, RunOutcome::Completed, "{name}: {}", run.detail);
    }
}

// MARK: - FeishuWorkCalendarTests (engine parts)

fn write_cn_auto_file(path: &std::path::Path, rest: &[&str], at: DateTime<Utc>) {
    let rest: Vec<String> = rest.iter().map(|s| s.to_string()).collect();
    let merged = calendar_update::merge(2028, &rest, &[], &calendar::builtin_china()).unwrap();
    let file = WorkCalendarAutoFile {
        version: 1,
        updated_at: at,
        calendars: BTreeMap::from([("cn".to_string(), merged)]),
        sources: BTreeMap::new(),
    };
    calendar_update::write_auto_file(&file, path).unwrap();
}

#[tokio::test]
async fn expiry_reminder_frequency_and_persistence_across_restart() {
    let dir = TempDir::new("engine-expiry");
    let auto = dir.path("feishu-work-calendars.auto.json");
    let alerts: Arc<Mutex<Vec<ScheduleCalendarAlertContext>>> = shared();
    let make = |now: DateTime<Utc>| {
        let mut host = FakeHost::new(now);
        let a = alerts.clone();
        host.calendar = cb(move |ctx| {
            a.lock().push(ctx);
            true
        });
        ScheduleEngine::new(Arc::new(host), ScheduleStore::open(&dir.0), None, Some(auto.clone()))
    };
    let engine = make(sh(2027, 11, 30, 9, 0));
    let mut input = notify_task("Weekday Report", cron("0 9 * * *", "Asia/Shanghai"), "Send weekday report");
    input.calendar_id = Some("cn".into());
    let task = engine.add_task(input).unwrap();
    let count = || alerts.lock().len();
    let eval = |engine: &Engine, at: DateTime<Utc>| {
        engine.host().set_now(at);
        let engine = engine.clone();
        async move { engine.evaluate_calendar_expiry_reminders(None, false).await }
    };
    eval(&engine, sh(2027, 11, 30, 9, 0)).await;
    assert_eq!(count(), 0);
    eval(&engine, sh(2027, 12, 1, 9, 0)).await;
    assert_eq!(count(), 1);
    {
        let a = alerts.lock();
        assert_eq!((a[0].kind, a[0].calendar_id.as_str()), (CalendarAlertKind::ExpiringSoon, "cn"));
        assert_eq!((a[0].coverage_end.as_deref(), a[0].days_remaining), (Some("2027-12-31"), Some(30)));
        assert_eq!(a[0].affected_tasks.iter().map(|t| t.id.clone()).collect::<Vec<_>>(), [task.id.clone()]);
    }
    eval(&engine, sh(2027, 12, 6, 9, 0)).await;
    assert_eq!(count(), 1);
    eval(&engine, sh(2027, 12, 8, 9, 0)).await;
    assert_eq!((count(), alerts.lock()[1].days_remaining), (2, Some(23)));

    let restarted = make(sh(2027, 12, 11, 9, 0));
    eval(&restarted, sh(2027, 12, 11, 9, 0)).await;
    assert_eq!(count(), 2, "the reminder time survives a restart");
    eval(&restarted, sh(2027, 12, 24, 9, 0)).await;
    assert_eq!((count(), alerts.lock()[2].days_remaining), (3, Some(7)));
    eval(&restarted, sh(2027, 12, 24, 21, 0)).await;
    assert_eq!(count(), 3);
    eval(&restarted, sh(2027, 12, 25, 9, 0)).await;
    assert_eq!((count(), alerts.lock()[3].days_remaining), (4, Some(6)));
    restarted.set_paused(true, &task.id);
    eval(&restarted, sh(2027, 12, 26, 9, 0)).await;
    assert_eq!(count(), 4, "paused tasks do not remind");
    restarted.set_paused(false, &task.id);
    write_cn_auto_file(&auto, &["2028-01-01"], sh(2027, 12, 26, 9, 0));
    eval(&restarted, sh(2027, 12, 27, 9, 0)).await;
    assert_eq!(count(), 4, "next year's data stops the reminders");
}

#[tokio::test]
async fn out_of_coverage_keeps_next_run_non_nil_fails_visibly_alerts_once_immediately_and_auto_recovers() {
    let dir = TempDir::new("engine-out-of-coverage");
    let auto = dir.path("feishu-work-calendars.auto.json");
    let mut host = FakeHost::new(sh(2027, 12, 31, 10, 0));
    let dispatches = Arc::new(AtomicUsize::new(0));
    let d = dispatches.clone();
    host.dispatch = cb(move |_| {
        d.fetch_add(1, Ordering::SeqCst);
        DispatchResult { outcome: RunOutcome::Completed, message_id: Some("om_ok".into()), pane_id: None, detail: "sent".into() }
    });
    let calendar_alerts: Arc<Mutex<Vec<ScheduleCalendarAlertContext>>> = shared();
    let failure_alerts = Arc::new(AtomicUsize::new(0));
    let (c, f) = (calendar_alerts.clone(), failure_alerts.clone());
    host.calendar = cb(move |ctx| {
        c.lock().push(ctx);
        true
    });
    host.failure = cb(move |_| {
        f.fetch_add(1, Ordering::SeqCst);
        true
    });
    host.edit_settings(|s| s.failure_alert_threshold = 3);
    let engine = ScheduleEngine::new(Arc::new(host), ScheduleStore::open(&dir.0), None, Some(auto.clone()));
    let mut input = notify_task("Daily Digest", cron("0 9 * * *", "Asia/Shanghai"), "Generate digest");
    input.calendar_id = Some("cn".into());
    let task = engine.add_task(input).unwrap();
    assert_eq!(task.next_run_at, Some(sh(2028, 1, 1, 9, 0)));
    let (next, check) = engine.preview(&task, None);
    assert_eq!(next, Some(sh(2028, 1, 1, 9, 0)));
    assert_eq!(check.map(|c| c.reason), Some(CalendarReason::CalendarOutOfCoverage));
    assert_eq!(engine.calendar_status(&task, None).map(|s| s.is_expired), Some(true));

    for (day, failed) in [(1u32, 1i64), (2, 2), (3, 3)] {
        engine.host().set_now(sh(2028, 1, day, 9, 0));
        engine.tick().await;
        let t = task_of(&engine, &task.id);
        assert_eq!(t.next_run_at, Some(sh(2028, 1, day + 1, 9, 0)));
        assert_eq!((t.stats.failed, t.stats.consecutive_failures), (failed, failed));
        if day == 1 {
            assert!(t.stats.calendar_out_of_coverage_alert_sent_at.is_some());
            assert_eq!(engine.runs()[0].outcome, RunOutcome::Failed);
            assert_eq!(engine.runs()[0].calendar_check.as_ref().map(|c| c.reason), Some(CalendarReason::CalendarOutOfCoverage));
            assert_eq!(calendar_alerts.lock()[0].kind, CalendarAlertKind::OutOfCoverage);
            assert_eq!(calendar_alerts.lock()[0].out_of_coverage_date.as_deref(), Some("2028-01-01"));
        }
        assert_eq!(calendar_alerts.lock().len(), 1, "the out-of-coverage alert is sent once");
        assert_eq!(failure_alerts.load(Ordering::SeqCst), if day == 3 { 1 } else { 0 });
    }
    assert_eq!(dispatches.load(Ordering::SeqCst), 0);

    write_cn_auto_file(&auto, &["2028-01-01", "2028-01-02", "2028-01-03"], sh(2028, 1, 3, 9, 0));
    engine.host().set_now(sh(2028, 1, 4, 9, 0));
    engine.tick().await;
    assert_eq!(dispatches.load(Ordering::SeqCst), 1);
    let t = task_of(&engine, &task.id);
    assert_eq!((t.last_run_outcome, t.stats.completed, t.stats.consecutive_failures), (Some(RunOutcome::Completed), 1, 0));
    assert_eq!((t.stats.failure_alert_sent_at, t.stats.calendar_out_of_coverage_alert_sent_at), (None, None));
    assert_eq!(t.next_run_at, Some(sh(2028, 1, 5, 9, 0)));
    assert_eq!(engine.calendar_status(&t, None).map(|s| s.is_expired), Some(false));
}

#[tokio::test]
async fn engine_checks_auto_update_on_start_and_every_24_hours() {
    let dir = TempDir::new("engine-auto-update");
    let auto = dir.path("feishu-work-calendars.auto.json");
    let start = sh(2027, 10, 1, 9, 0);
    let host = FakeHost::new(start);
    let fetches = Arc::new(AtomicUsize::new(0));
    *host.fetcher.lock() = fetcher_returning(404, fetches.clone());
    let engine = ScheduleEngine::new(Arc::new(host), ScheduleStore::open(&dir.0), None, Some(auto));
    let mut config = engine.config();
    config.tick_interval = std::time::Duration::from_secs(3600);
    engine.set_config(config);
    engine.start();
    for _ in 0..200 {
        if fetches.load(Ordering::SeqCst) > 0 {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let after_start = fetches.load(Ordering::SeqCst);
    assert!(after_start >= 1);
    engine.host().set_now(start + Duration::hours(12));
    engine.tick().await;
    assert_eq!(fetches.load(Ordering::SeqCst), after_start);
    engine.host().set_now(start + Duration::hours(24));
    engine.tick().await;
    assert!(fetches.load(Ordering::SeqCst) > after_start);
    engine.stop();
}

// MARK: - LocalControl `schedule.*` (FeishuScheduleTests.testLocalControlScheduleAddShowUpdateDefaultsRoundTrip)

#[tokio::test]
async fn local_control_schedule_add_show_update_defaults_round_trip() {
    let dir = TempDir::new("engine-control");
    let host = FakeHost::new(sh(2026, 12, 1, 8, 0));
    let engine = engine_in(&dir, host);
    let defaults = control::dispatch(
        &engine,
        "schedule.defaults",
        &json!({ "target": "oc_sched_default", "title_template": "📅 {{name}} {{date}}", "tab_idle_close_hours": 8 }),
    )
    .await
    .unwrap();
    assert_eq!(defaults["defaults"]["target"], "oc_sched_default");
    assert_eq!(defaults["defaults"]["title_template"], "📅 {{name}} {{date}}");
    assert_eq!(defaults["defaults"]["tab_idle_close_hours"], 8.0);
    assert_eq!(defaults["defaults"]["effective_time_zone"], "Asia/Shanghai");
    let bad = control::validate_defaults_update(&json!({ "title_template": "bad {{nope}}" }), &engine.host().settings(), &|_| None).unwrap_err();
    assert_eq!(bad.code, control::ControlErrorCode::BadRequest);
    assert!(bad.message.contains("{{nope}}"), "{}", bad.message);

    let added = control::dispatch(
        &engine,
        "schedule.add",
        &json!({ "cron": "0 9 * * *", "name": "Morning Brief", "prompt": "Full morning brief prompt", "precondition_script": "test -f /tmp/go", "silent": true }),
    )
    .await
    .unwrap();
    let task = &added["task"];
    assert_eq!((task["target"].as_str(), task["silent"].as_bool()), (Some("inherit"), Some(true)));
    assert_eq!(task["time_zone"], "Asia/Shanghai");

    let show = control::dispatch(&engine, "schedule.show", &json!({ "id": "Morning Brief" })).await.unwrap();
    assert_eq!(show["resolved_target"], "oc_sched_default");
    assert_eq!(show["effective_title_template"], "📅 {{name}} {{date}}");
    assert!(show["next_run_at"].is_string());
    assert!(show["next_title_preview"].as_str().unwrap().starts_with("📅 Morning Brief "));

    let updated = control::dispatch(
        &engine,
        "schedule.update",
        &json!({ "id": "Morning Brief", "target": "dm", "title_template": "🔔 {{name}} #{{run}}", "precondition_enabled": false, "silent": false, "tab_idle_close_hours": 0 }),
    )
    .await
    .unwrap();
    let u = &updated["task"];
    assert_eq!(u["id"], task["id"]);
    assert_eq!((u["target"].as_str(), u["silent"].as_bool()), (Some("direct"), Some(false)));
    assert_eq!(u["tab_idle_close_hours"].as_f64(), Some(0.0));
    assert_eq!(u["precondition"]["enabled"], false);

    let list = control::dispatch(&engine, "schedule.list", &json!({})).await.unwrap();
    assert_eq!(list["tasks"].as_array().unwrap().len(), 1);
    assert_eq!(list["tasks"][0]["target"], "direct");

    // Refusals carry the Swift messages and codes.
    let missing = control::dispatch(&engine, "schedule.pause", &json!({ "id": "nope" })).await.unwrap_err();
    assert_eq!((missing.code, missing.message.as_str()), (control::ControlErrorCode::NotFound, "No scheduled task matched 'nope'"));
    let no_trigger = control::dispatch(&engine, "schedule.add", &json!({ "prompt": "x" })).await.unwrap_err();
    assert_eq!(no_trigger.message, "Specify one of --cron, --at, or --every");
    let two = control::dispatch(&engine, "schedule.add", &json!({ "cron": "0 9 * * *", "every": 5, "prompt": "x" })).await.unwrap_err();
    assert_eq!(two.message, "Specify at most one of --cron, --at, or --every");
    let paused = control::dispatch(&engine, "schedule.pause", &json!({ "id": "Morning Brief" })).await.unwrap();
    assert_eq!(paused["task"]["state"], "paused");
    let run = control::dispatch(&engine, "schedule.run", &json!({ "id": "Morning Brief", "skip_precondition": true })).await.unwrap();
    assert_eq!(run["run"]["outcome"], "dispatched");
    let runs = control::dispatch(&engine, "schedule.runs", &json!({ "id": "Morning Brief" })).await.unwrap();
    assert_eq!(runs["runs"].as_array().unwrap().len(), 1);
    let cals = control::dispatch(&engine, "schedule.calendars", &json!({ "date": "2026-10-01" })).await.unwrap();
    let cn = cals["calendars"].as_array().unwrap().iter().find(|c| c["id"] == "cn").unwrap().clone();
    assert_eq!((cn["status"].as_str(), cn["date"].as_str()), (Some("rest"), Some("2026-10-01")));
    let deleted = control::dispatch(&engine, "schedule.delete", &json!({ "id": "Morning Brief" })).await.unwrap();
    assert_eq!(deleted["task"]["name"], "Morning Brief");
    let unknown = control::dispatch(&engine, "schedule.nope", &json!({})).await.unwrap_err();
    assert_eq!(unknown.message, "Unknown Feishu subcommand: schedule.nope");
}

// MARK: - A task's own agent command

#[tokio::test]
async fn an_agent_command_is_kept_shown_and_cleared() {
    let dir = TempDir::new("engine-agent-command");
    let engine = engine_in(&dir, FakeHost::new(sh(2026, 12, 1, 8, 0)));
    let add = |command: serde_json::Value| json!({ "every": 60, "name": "Own", "prompt": "x", "agent": "claude", "agent_command": command });
    let added = control::dispatch(&engine, "schedule.add", &add(json!("  claude-work --profile team "))).await.unwrap();
    assert_eq!(added["task"]["agent_command"], "claude-work --profile team");
    assert_eq!(added["task"]["agent"], "claude");
    let update = |args: serde_json::Value| {
        let mut args = args;
        args["id"] = json!("Own");
        args
    };

    // Other changes keep it.
    let renamed = control::dispatch(&engine, "schedule.update", &update(json!({ "model": "team-model", "agent": "claude" }))).await.unwrap();
    assert_eq!(renamed["task"]["agent_command"], "claude-work --profile team");
    let show = control::dispatch(&engine, "schedule.show", &json!({ "id": "Own" })).await.unwrap();
    assert_eq!(show["task"]["agent_command"], "claude-work --profile team");

    // It started the agent it was given for: another agent goes without, unless it brings its own.
    let codex = control::dispatch(&engine, "schedule.update", &update(json!({ "agent": "codex" }))).await.unwrap();
    assert!(codex["task"].get("agent_command").is_none(), "{codex}");
    let own = control::dispatch(&engine, "schedule.update", &update(json!({ "agent": "claude", "agent_command": "claude-work" }))).await.unwrap();
    assert_eq!(own["task"]["agent_command"], "claude-work");

    let cleared = control::dispatch(&engine, "schedule.update", &update(json!({ "agent_command": "" }))).await.unwrap();
    assert!(cleared["task"].get("agent_command").is_none(), "{cleared}");

    use fugue_conversations::agent_command::AgentCommandError::*;
    for (bad, why) in [("claude-work\nrm x", ControlCharacters), ("claude-work | tee x", NotOneCommand), ("claude-work 'x", UnclosedQuote), ("--model x", NoCommand)] {
        let refused = control::dispatch(&engine, "schedule.add", &add(json!(bad))).await.unwrap_err();
        assert_eq!((refused.code, refused.message), (control::ControlErrorCode::BadRequest, why.to_string()), "{bad:?}");
        let refused = control::dispatch(&engine, "schedule.update", &update(json!({ "agent_command": bad }))).await.unwrap_err();
        assert_eq!(refused.message, why.to_string());
    }
    assert_eq!(engine.tasks().len(), 1);
}

#[test]
fn tasks_saved_before_agent_commands_read_as_they_did_and_older_versions_can_read_new_ones() {
    let old = r#"{"id":"t","name":"N","trigger":{"interval":{"minutes":5}},"prompt":"p","agent":"claude","model":"m"}"#;
    let mut task: ScheduledTask = serde_json::from_str(old).unwrap();
    assert_eq!(task.agent_command, None);
    let without = serde_json::to_value(&task).unwrap();
    assert!(without.get("agentCommand").is_none(), "nothing is written without one: {without}");
    task.agent_command = Some("claude-work".into());
    let with = serde_json::to_value(&task).unwrap();
    assert_eq!(with["agentCommand"], "claude-work");
    assert_eq!(serde_json::from_value::<ScheduledTask>(with.clone()).unwrap(), task);
    // Only the one key is new: a version that does not know it skips it, as this one skips others.
    let mut rest = with;
    rest.as_object_mut().unwrap().remove("agentCommand");
    assert_eq!(rest, without);
    rest["someLaterField"] = json!({ "a": 1 });
    assert!(serde_json::from_value::<ScheduledTask>(rest).is_ok());
}
