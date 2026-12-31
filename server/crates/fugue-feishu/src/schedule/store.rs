//! The scheduler's files: a port of the persistence part of the Mac app's
//! `FeishuScheduleStore.swift`, in the server's persistent directory.
//!
//! | File | Content |
//! | --- | --- |
//! | `feishu-schedules.json` | the tasks |
//! | `feishu-schedule-runs.json` | the last 200 runs, newest first |
//! | `feishu-schedule-active-runs.json` | `launchAgent` runs still going |
//! | `feishu-schedule-settled-tabs.json` | finished runs' tabs, for idle auto-close |
//! | `feishu-work-calendar-state.json` | the calendar updater's state (opaque here) |
//!
//! Each is replaced atomically and readable by its owner only (0600 on Unix). They read as the
//! app read them: run, active-run and settled-tab lists skip entries they cannot decode. A tasks
//! file that does not decode as a whole is moved aside (`feishu-schedules.json.unreadable-<time>`)
//! instead of being overwritten by the next save.

use super::model::{decode_lossy_array, ScheduleActiveRun, ScheduleRunRecord, ScheduleSettledTab, ScheduledTask};
use fugue_conversations::private_file::write_private_file;
use serde::Serialize;
use serde_json::Value;
use std::path::{Path, PathBuf};
use tracing::warn;

pub const TASKS_FILE: &str = "feishu-schedules.json";
pub const RUNS_FILE: &str = "feishu-schedule-runs.json";
pub const ACTIVE_RUNS_FILE: &str = "feishu-schedule-active-runs.json";
pub const SETTLED_TABS_FILE: &str = "feishu-schedule-settled-tabs.json";
pub const CALENDAR_STATE_FILE: &str = "feishu-work-calendar-state.json";

/// `FeishuScheduleStore`: the scheduler's state, in memory and (with a directory) on disk.
#[derive(Debug)]
pub struct ScheduleStore {
    dir: Option<PathBuf>,
    tasks: Vec<ScheduledTask>,
    runs: Vec<ScheduleRunRecord>,
    active_runs: Vec<ScheduleActiveRun>,
    settled_tabs: Vec<ScheduleSettledTab>,
    calendar_state: Value,
    settled_tabs_save_count: u64,
}

/// The app's own five schedule files, as it hands them over (`feishu.schedule.import`): each
/// the file's JSON, `Null` for a file it does not have.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AppScheduleFiles {
    pub tasks: Value,
    pub runs: Value,
    pub active_runs: Value,
    pub settled_tabs: Value,
    pub calendar_state: Value,
}

/// What `import_app_files` took.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct ImportOutcome {
    /// False when the server already had scheduled tasks or runs (its data wins) or the app had
    /// none: nothing was changed.
    pub imported: bool,
    pub tasks: usize,
    pub runs: usize,
    pub active_runs: usize,
    pub settled_tabs: usize,
    pub calendar_state: bool,
    /// Active runs and settled tabs dropped because their pane is not one of the server's blocks.
    pub dropped_unmapped: usize,
    /// Why nothing was imported, when nothing was.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl ScheduleStore {
    pub const MAX_PERSISTED_RUNS: usize = 200;

    /// The store kept in `dir` (created on the first save), loaded now.
    pub fn open(dir: impl Into<PathBuf>) -> Self {
        let mut store = Self::empty(Some(dir.into()));
        store.load();
        store
    }

    /// A store that keeps nothing on disk (tests).
    pub fn in_memory() -> Self {
        Self::empty(None)
    }

    fn empty(dir: Option<PathBuf>) -> Self {
        Self {
            dir,
            tasks: Vec::new(),
            runs: Vec::new(),
            active_runs: Vec::new(),
            settled_tabs: Vec::new(),
            calendar_state: Value::Null,
            settled_tabs_save_count: 0,
        }
    }

    pub fn directory(&self) -> Option<&Path> {
        self.dir.as_deref()
    }

    pub fn tasks(&self) -> &[ScheduledTask] {
        &self.tasks
    }

    pub fn runs(&self) -> &[ScheduleRunRecord] {
        &self.runs
    }

    pub fn active_runs(&self) -> &[ScheduleActiveRun] {
        &self.active_runs
    }

    pub fn settled_tabs(&self) -> &[ScheduleSettledTab] {
        &self.settled_tabs
    }

    /// The calendar updater's state (`FeishuWorkCalendarState` JSON); `Null` when there is none.
    pub fn calendar_state(&self) -> &Value {
        &self.calendar_state
    }

    /// How many times the settled tabs were saved (tests check saves are throttled).
    pub fn settled_tabs_save_count(&self) -> u64 {
        self.settled_tabs_save_count
    }

    pub fn replace_tasks(&mut self, updated: Vec<ScheduledTask>) {
        self.tasks = updated;
        self.save_tasks();
    }

    /// Adds `record` as the newest run, keeping the last `MAX_PERSISTED_RUNS`.
    pub fn append_run(&mut self, record: ScheduleRunRecord) {
        self.runs.insert(0, record);
        self.runs.truncate(Self::MAX_PERSISTED_RUNS);
        self.save_runs();
    }

    /// Changes the run `id` and saves; `None` when there is no such run.
    pub fn update_run(&mut self, id: &str, mutate: impl FnOnce(&mut ScheduleRunRecord)) -> Option<ScheduleRunRecord> {
        let idx = self.runs.iter().position(|r| r.id == id)?;
        mutate(&mut self.runs[idx]);
        self.save_runs();
        Some(self.runs[idx].clone())
    }

    pub fn replace_active_runs(&mut self, updated: Vec<ScheduleActiveRun>) {
        self.active_runs = updated;
        self.save_active_runs();
    }

    pub fn replace_settled_tabs(&mut self, updated: Vec<ScheduleSettledTab>) {
        self.settled_tabs = updated;
        self.save_settled_tabs();
    }

    pub fn replace_calendar_state(&mut self, updated: Value) {
        self.calendar_state = updated;
        self.save_calendar_state();
    }

    /// Reads the five files again (missing or unreadable ones read as empty).
    pub fn load(&mut self) {
        let Some(dir) = self.dir.clone() else { return };
        self.tasks = match read_json(&dir.join(TASKS_FILE)) {
            None => Vec::new(),
            Some(value) => match serde_json::from_value::<Vec<ScheduledTask>>(value) {
                Ok(tasks) => tasks,
                Err(err) => {
                    warn!(error = %err, "the scheduled tasks file does not read; it is kept aside");
                    set_aside(&dir.join(TASKS_FILE));
                    Vec::new()
                }
            },
        };
        self.runs = read_json(&dir.join(RUNS_FILE)).and_then(|v| decode_lossy_array(&v)).unwrap_or_default();
        self.active_runs = read_json(&dir.join(ACTIVE_RUNS_FILE)).and_then(|v| decode_lossy_array(&v)).unwrap_or_default();
        self.settled_tabs = read_json(&dir.join(SETTLED_TABS_FILE)).and_then(|v| decode_lossy_array(&v)).unwrap_or_default();
        self.calendar_state = read_json(&dir.join(CALENDAR_STATE_FILE)).filter(Value::is_object).unwrap_or(Value::Null);
    }

    /// Takes the app's schedule files into this store, once: only while the store has no tasks
    /// and no runs (otherwise the server's data wins and nothing changes).
    ///
    /// The app names panes by its own UUIDs; `map_pane` turns one into the server's block id
    /// (`None` when the pane is not one of the server's blocks). A run record whose pane does not
    /// map keeps no pane; an active run or settled tab whose pane does not map is dropped (no
    /// block of the server's will ever finish it or close its tab).
    pub fn import_app_files(&mut self, files: &AppScheduleFiles, map_pane: impl Fn(&str) -> Option<String>) -> ImportOutcome {
        if !self.tasks.is_empty() || !self.runs.is_empty() {
            return ImportOutcome {
                reason: Some("the server already has scheduled tasks".into()),
                ..Default::default()
            };
        }
        let tasks: Vec<ScheduledTask> = match &files.tasks {
            Value::Null => Vec::new(),
            value => match serde_json::from_value(value.clone()) {
                Ok(tasks) => tasks,
                Err(err) => {
                    return ImportOutcome {
                        reason: Some(format!("the app's scheduled tasks do not read: {err}")),
                        ..Default::default()
                    }
                }
            },
        };
        let mut runs: Vec<ScheduleRunRecord> = decode_lossy_array(&files.runs).unwrap_or_default();
        let mut active_runs: Vec<ScheduleActiveRun> = decode_lossy_array(&files.active_runs).unwrap_or_default();
        let mut settled_tabs: Vec<ScheduleSettledTab> = decode_lossy_array(&files.settled_tabs).unwrap_or_default();
        let calendar_state = files.calendar_state.is_object();
        if tasks.is_empty() && runs.is_empty() && active_runs.is_empty() && settled_tabs.is_empty() && !calendar_state {
            return ImportOutcome { reason: Some("the app has no scheduled tasks".into()), ..Default::default() };
        }

        for run in &mut runs {
            run.pane_id = run.pane_id.as_deref().and_then(&map_pane);
        }
        runs.truncate(Self::MAX_PERSISTED_RUNS);
        let before = active_runs.len() + settled_tabs.len();
        active_runs.retain_mut(|run| match run.pane_id.as_deref().map(&map_pane) {
            Some(Some(block)) => {
                run.pane_id = Some(block);
                true
            }
            // An active run that never got a pane (it failed before one opened) stays: the
            // engine settles it.
            None => true,
            Some(None) => false,
        });
        settled_tabs.retain_mut(|tab| match map_pane(&tab.pane_id) {
            Some(block) => {
                tab.pane_id = block;
                true
            }
            None => false,
        });
        let dropped_unmapped = before - active_runs.len() - settled_tabs.len();

        let outcome = ImportOutcome {
            imported: true,
            tasks: tasks.len(),
            runs: runs.len(),
            active_runs: active_runs.len(),
            settled_tabs: settled_tabs.len(),
            calendar_state,
            dropped_unmapped,
            reason: None,
        };
        self.replace_tasks(tasks);
        self.runs = runs;
        self.save_runs();
        self.replace_active_runs(active_runs);
        self.replace_settled_tabs(settled_tabs);
        if calendar_state && !self.calendar_state.is_object() {
            self.replace_calendar_state(files.calendar_state.clone());
        }
        outcome
    }

    fn save_tasks(&self) {
        self.write(TASKS_FILE, &self.tasks, true);
    }

    fn save_runs(&self) {
        self.write(RUNS_FILE, &self.runs, false);
    }

    fn save_active_runs(&self) {
        self.write(ACTIVE_RUNS_FILE, &self.active_runs, false);
    }

    fn save_settled_tabs(&mut self) {
        self.settled_tabs_save_count += 1;
        self.write(SETTLED_TABS_FILE, &self.settled_tabs, false);
    }

    fn save_calendar_state(&self) {
        self.write(CALENDAR_STATE_FILE, &self.calendar_state, true);
    }

    fn write<T: Serialize + ?Sized>(&self, name: &str, value: &T, pretty: bool) {
        let Some(dir) = &self.dir else { return };
        let encoded = if pretty { serde_json::to_vec_pretty(value) } else { serde_json::to_vec(value) };
        let bytes = match encoded {
            Ok(bytes) => bytes,
            Err(err) => {
                warn!(file = name, error = %err, "could not encode the schedule file");
                return;
            }
        };
        if let Err(err) = write_private_file(&dir.join(name), &bytes) {
            warn!(file = name, error = %err, "could not save the schedule file");
        }
    }
}

fn read_json(path: &Path) -> Option<Value> {
    let data = std::fs::read(path).ok()?;
    serde_json::from_slice(&data).ok()
}

fn set_aside(path: &Path) {
    let stamp = chrono::Utc::now().format("%Y%m%dT%H%M%SZ");
    let mut aside = path.as_os_str().to_owned();
    aside.push(format!(".unreadable-{stamp}"));
    let _ = std::fs::rename(path, PathBuf::from(aside));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::schedule::model::{RunOutcome, TriggerKind};
    use crate::schedule::types::{ScheduleTrigger, utc_from_unix};
    use chrono::{DateTime, TimeZone, Utc};
    use serde_json::json;

    fn temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-schedule-store-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn utc(y: i32, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(y, mo, d, h, mi, s).unwrap()
    }

    fn task(id: &str) -> ScheduledTask {
        let mut t = ScheduledTask::new(id, format!("Task {id}"), ScheduleTrigger::Interval { minutes: 30 }, "do it");
        t.created_at = utc(2026, 12, 1, 0, 0, 0);
        t.updated_at = t.created_at;
        t
    }

    fn run(id: &str, task_id: &str) -> ScheduleRunRecord {
        let mut r = ScheduleRunRecord::new(task_id, "n", utc(2026, 12, 1, 1, 0, 0), utc(2026, 12, 1, 1, 0, 5), TriggerKind::Scheduled, RunOutcome::Completed);
        r.id = id.into();
        r
    }

    #[test]
    fn tasks_runs_and_active_runs_persist_privately_and_reload() {
        let dir = temp_dir();
        let mut store = ScheduleStore::open(&dir);
        assert!(store.tasks().is_empty() && store.runs().is_empty() && store.active_runs().is_empty());
        assert_eq!(store.calendar_state(), &Value::Null);
        store.replace_tasks(vec![task("a"), task("b")]);
        store.append_run(run("r1", "a"));
        store.append_run(run("r2", "a"));
        let active = ScheduleActiveRun {
            run_id: "r2".into(),
            task_id: "a".into(),
            task_name: "n".into(),
            pane_id: Some("block:ABC".into()),
            message_id: None,
            started_at: utc(2026, 12, 1, 1, 0, 0),
            dispatched_at: Some(utc(2026, 12, 1, 1, 0, 1)),
            scheduled_for: None,
            trigger_kind: TriggerKind::Manual,
            run_number: Some(2),
            has_observed_working: true,
            blocked_since: None,
            blocked_reminder_sent: false,
        };
        store.replace_active_runs(vec![active.clone()]);
        store.replace_calendar_state(json!({"cn": {"lastCheckedAt": "2026-12-01T00:00:00Z"}}));
        let updated = store.update_run("r1", |r| r.detail = "changed".into()).unwrap();
        assert_eq!(updated.detail, "changed");
        assert!(store.update_run("missing", |_| {}).is_none());

        let reloaded = ScheduleStore::open(&dir);
        assert_eq!(reloaded.tasks(), store.tasks());
        assert_eq!(reloaded.runs().iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), vec!["r2", "r1"]);
        assert_eq!(reloaded.runs()[1].detail, "changed");
        assert_eq!(reloaded.active_runs(), &[active]);
        assert_eq!(reloaded.calendar_state()["cn"]["lastCheckedAt"], "2026-12-01T00:00:00Z");

        #[cfg(unix)]
        for name in [TASKS_FILE, RUNS_FILE, ACTIVE_RUNS_FILE, CALENDAR_STATE_FILE] {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.join(name)).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "{name}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn only_the_last_200_runs_are_kept() {
        let mut store = ScheduleStore::in_memory();
        for i in 0..205 {
            store.append_run(run(&format!("r{i}"), "a"));
        }
        assert_eq!(store.runs().len(), ScheduleStore::MAX_PERSISTED_RUNS);
        assert_eq!(store.runs()[0].id, "r204");
        assert_eq!(store.runs().last().unwrap().id, "r5");
    }

    // FeishuScheduleTabCleanupPersistenceTests.testSettledTabsPersistenceRoundTripCorruptAndLegacyTolerance
    #[test]
    fn settled_tabs_persistence_round_trip_corrupt_and_legacy_tolerance() {
        let dir = temp_dir();
        let file = dir.join(SETTLED_TABS_FILE);
        let mut empty = ScheduleStore::open(&dir);
        assert!(empty.settled_tabs().is_empty());
        let t0 = utc(2026, 12, 1, 8, 0, 0);
        let t1 = utc(2026, 12, 1, 8, 15, 0);
        let entries = vec![
            ScheduleSettledTab::new("run-a", "task-a", Some("om_root_a".into()), "block:A", RunOutcome::Completed, t0, Some(t1), None),
            ScheduleSettledTab::new("run-b", "task-b", None, "block:B", RunOutcome::Interrupted, t0, Some(t0), Some(utc(2026, 12, 1, 9, 0, 0))),
        ];
        empty.replace_settled_tabs(entries.clone());
        assert!(file.exists());
        assert_eq!(empty.settled_tabs_save_count(), 1);
        assert_eq!(ScheduleStore::open(&dir).settled_tabs(), entries.as_slice());

        std::fs::write(&file, "{not-valid-json").unwrap();
        assert!(ScheduleStore::open(&dir).settled_tabs().is_empty());
        std::fs::write(&file, "{\"unexpected\": true}").unwrap();
        assert!(ScheduleStore::open(&dir).settled_tabs().is_empty());

        std::fs::write(
            &file,
            r#"[{"runID":"run-minimal","taskID":"task-minimal","paneID":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","settledAt":"2026-12-01T08:00:00Z"},{"broken":123}]"#,
        )
        .unwrap();
        let partial = ScheduleStore::open(&dir);
        assert_eq!(partial.settled_tabs().len(), 1);
        let minimal = &partial.settled_tabs()[0];
        assert_eq!(minimal.run_id, "run-minimal");
        assert_eq!(minimal.task_id, "task-minimal");
        assert!(minimal.root_message_id.is_none());
        assert_eq!(minimal.outcome, RunOutcome::Completed);
        assert_eq!(minimal.settled_at, t0);
        assert_eq!(minimal.last_activity_at, t0);
        assert!(minimal.missing_since.is_none());

        let mut memory = ScheduleStore::in_memory();
        memory.replace_settled_tabs(entries.clone());
        assert_eq!(memory.settled_tabs(), entries.as_slice());
        let _ = std::fs::remove_dir_all(&dir);
    }

    // FeishuScheduleMissedAlertTests / FeishuSchedulePreconditionSilentCleanupTests legacy files through the store
    #[test]
    fn legacy_files_load_through_the_store() {
        let dir = temp_dir();
        std::fs::write(
            dir.join(TASKS_FILE),
            r#"[{"id":"legacy-p3b-1","name":"Old Task","prompt":"Check logs","trigger":{"interval":{"minutes":60}}}]"#,
        )
        .unwrap();
        std::fs::write(
            dir.join(RUNS_FILE),
            r#"[{"detail":"skip: already ran","finishedAt":"2026-11-30T08:00:00Z","id":"run-precond-1","outcome":"skipped_precondition","startedAt":"2026-11-30T08:00:00Z","taskID":"legacy-p3b-1","taskName":"Old Task","triggerKind":"scheduled"},{"taskID":"no-start"}]"#,
        )
        .unwrap();
        let store = ScheduleStore::open(&dir);
        assert_eq!(store.tasks().len(), 1);
        assert_eq!(store.runs().len(), 1);
        assert_eq!(store.runs()[0].outcome, RunOutcome::SkippedPrecondition);
        assert!(store.active_runs().is_empty(), "a missing active-runs file loads as empty");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unreadable_tasks_file_is_kept_aside_not_overwritten() {
        let dir = temp_dir();
        std::fs::write(dir.join(TASKS_FILE), r#"[{"id":"broken"}]"#).unwrap();
        let mut store = ScheduleStore::open(&dir);
        assert!(store.tasks().is_empty());
        let aside: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().starts_with("feishu-schedules.json.unreadable-"))
            .collect();
        assert_eq!(aside.len(), 1);
        assert_eq!(std::fs::read_to_string(aside[0].path()).unwrap(), r#"[{"id":"broken"}]"#);
        store.replace_tasks(vec![task("new")]);
        assert_eq!(ScheduleStore::open(&dir).tasks().len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn app_files() -> AppScheduleFiles {
        AppScheduleFiles {
            tasks: json!([
                {"id":"t1","name":"Brief","prompt":"p","trigger":{"cron":{"expression":"0 9 * * *","timeZoneID":"Asia/Shanghai"}},
                 "targetChatID":"oc_group_1","createdAt":"2026-11-01T01:00:00Z"}
            ]),
            runs: json!([
                {"id":"r2","taskID":"t1","taskName":"Brief","startedAt":"2026-12-01T01:00:00Z","outcome":"dispatched",
                 "paneID":"AAAAAAAA-0000-0000-0000-000000000001","triggerKind":"scheduled"},
                {"id":"r1","taskID":"t1","taskName":"Brief","startedAt":"2026-11-30T01:00:00Z","outcome":"completed",
                 "paneID":"BBBBBBBB-0000-0000-0000-000000000002","triggerKind":"scheduled"},
                {"broken": true}
            ]),
            active_runs: json!([
                {"runID":"r2","taskID":"t1","taskName":"Brief","paneID":"AAAAAAAA-0000-0000-0000-000000000001","startedAt":"2026-12-01T01:00:00Z"},
                {"runID":"r0","taskID":"t1","taskName":"Brief","paneID":"CCCCCCCC-0000-0000-0000-000000000003","startedAt":"2026-12-01T00:00:00Z"},
                {"runID":"r-no-pane","taskID":"t1","startedAt":"2026-12-01T00:30:00Z"}
            ]),
            settled_tabs: json!([
                {"runID":"r1","taskID":"t1","paneID":"BBBBBBBB-0000-0000-0000-000000000002","settledAt":"2026-11-30T02:00:00Z"},
                {"runID":"rx","taskID":"t1","paneID":"DDDDDDDD-0000-0000-0000-000000000004","settledAt":"2026-11-30T02:00:00Z"}
            ]),
            calendar_state: json!({"autoUpdate": {"cn": {}}}),
        }
    }

    fn map_pane(pane: &str) -> Option<String> {
        match pane {
            "AAAAAAAA-0000-0000-0000-000000000001" => Some("block:AAAA".into()),
            "BBBBBBBB-0000-0000-0000-000000000002" => Some("block:BBBB".into()),
            _ => None,
        }
    }

    #[test]
    fn the_apps_files_import_once_into_an_empty_store_with_panes_mapped_to_blocks() {
        let dir = temp_dir();
        let mut store = ScheduleStore::open(&dir);
        let outcome = store.import_app_files(&app_files(), map_pane);
        assert!(outcome.imported);
        assert_eq!(
            (outcome.tasks, outcome.runs, outcome.active_runs, outcome.settled_tabs, outcome.calendar_state, outcome.dropped_unmapped),
            (1, 2, 2, 1, true, 2)
        );
        assert_eq!(store.tasks()[0].target, crate::schedule::types::ScheduleTarget::Group("oc_group_1".into()));
        assert_eq!(store.runs()[0].pane_id.as_deref(), Some("block:AAAA"));
        assert_eq!(store.runs()[1].pane_id.as_deref(), Some("block:BBBB"));
        let active: Vec<_> = store.active_runs().iter().map(|r| (r.run_id.as_str(), r.pane_id.as_deref())).collect();
        assert_eq!(active, vec![("r2", Some("block:AAAA")), ("r-no-pane", None)]);
        assert_eq!(store.settled_tabs()[0].pane_id, "block:BBBB");
        assert!(store.calendar_state().is_object());

        // On disk, and a second import changes nothing.
        let mut reloaded = ScheduleStore::open(&dir);
        assert_eq!(reloaded.tasks().len(), 1);
        assert_eq!(reloaded.runs().len(), 2);
        let mut other = app_files();
        other.tasks = json!([]);
        let again = reloaded.import_app_files(&other, map_pane);
        assert!(!again.imported);
        assert!(again.reason.is_some());
        assert_eq!(reloaded.tasks().len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_import_with_nothing_or_unreadable_tasks_changes_nothing() {
        let mut store = ScheduleStore::in_memory();
        let nothing = store.import_app_files(&AppScheduleFiles::default(), map_pane);
        assert!(!nothing.imported);
        let mut bad = app_files();
        bad.tasks = json!([{"id": "no-name"}]);
        let refused = store.import_app_files(&bad, map_pane);
        assert!(!refused.imported);
        assert!(refused.reason.unwrap().contains("do not read"));
        assert!(store.runs().is_empty());
        // Unused helper kept honest.
        assert_eq!(utc_from_unix(0).timestamp(), 0);
    }
}
