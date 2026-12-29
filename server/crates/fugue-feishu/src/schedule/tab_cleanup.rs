//! Whether a settled scheduled run's tab may be closed for being idle: the pure rules of the Mac
//! app's `FeishuScheduleTabCleanup.swift` (the persisted `ScheduleSettledTab` is in `model.rs`).
//! Durations are seconds.

use super::model::{AgentActivityState, RunOutcome};
use chrono::{DateTime, Utc};

/// `FeishuScheduleTabCleanupInput`.
#[derive(Debug, Clone, PartialEq)]
pub struct TabCleanupInput {
    /// The settled run's outcome (`completed`, `failed`, `timed_out`, `interrupted` qualify).
    pub run_outcome: RunOutcome,
    /// Only a block the scheduler created for this run.
    pub is_scheduler_created_pane: bool,
    /// Blocks in the tab holding this one (must be exactly 1).
    pub pane_count_in_tab: i64,
    /// The topic's or block's live state (`working` and `blocked` keep it open).
    pub activity_state: Option<AgentActivityState>,
    /// The effective baseline of the last activity.
    pub last_activity_at: DateTime<Utc>,
    pub now: DateTime<Utc>,
    /// The task's override (`None` inherits `default_tab_idle_close_hours`; `0` disables).
    pub task_tab_idle_close_hours: Option<f64>,
    /// The global default (`0` disables).
    pub default_tab_idle_close_hours: f64,
    /// A restored block still waiting to type its resume command.
    pub is_awaiting_restore_stabilization: bool,
    /// True when the live foreground process is neither an idle interactive shell nor a
    /// recognized agent with an explicitly quiescent reported state (`idle`/`done`/`error`/`exited`).
    /// Keeps tabs running commands (`npm run dev`, `sleep`, `while ...`), editors (`vim`), or
    /// unreported agents open instead of killing them.
    pub has_busy_foreground_process: bool,
}

/// Why a tab stays open.
#[derive(Debug, Clone, PartialEq)]
pub enum KeepReason {
    IneligibleOutcome,
    NotSchedulerCreatedPane,
    TabHasMultiplePanes,
    Restoring,
    Disabled,
    Busy(AgentActivityState),
    BusyForegroundProcess,
    /// Seconds still to wait.
    NotIdleLongEnough { remaining: f64 },
}

/// `FeishuScheduleTabCleanupDecision`.
#[derive(Debug, Clone, PartialEq)]
pub enum TabCleanupDecision {
    Close,
    Keep(KeepReason),
}

impl TabCleanupDecision {
    pub fn should_close(&self) -> bool {
        matches!(self, Self::Close)
    }
}

/// `FeishuScheduleTabCleanupSnapshot`: a live block as the engine inspects it.
#[derive(Debug, Clone, PartialEq)]
pub struct TabCleanupSnapshot {
    pub pane_count_in_tab: i64,
    pub activity_state: Option<AgentActivityState>,
    pub last_activity_at: DateTime<Utc>,
    /// When session restore reopened the block (`None` for one created in this run of the server).
    pub restored_at: Option<DateTime<Utc>>,
    /// The last genuine user input (keyboard, paste, CLI send, or Feishu follow-up).
    pub last_user_input_at: Option<DateTime<Utc>>,
    /// The last genuine agent turn activity (working/blocked, or a new turn completing).
    pub last_agent_activity_at: Option<DateTime<Utc>>,
    /// The last raw PTY output (retained for diagnostics; does NOT reset idle timers by itself).
    pub last_output_at: Option<DateTime<Utc>>,
    pub is_awaiting_restore_stabilization: bool,
    /// True when the live foreground process is neither an idle interactive shell nor a
    /// recognized agent with an explicitly quiescent reported state.
    pub has_busy_foreground_process: bool,
}

impl TabCleanupSnapshot {
    pub fn new(pane_count_in_tab: i64, activity_state: Option<AgentActivityState>, last_activity_at: DateTime<Utc>) -> Self {
        Self {
            pane_count_in_tab,
            activity_state,
            last_activity_at,
            restored_at: None,
            last_user_input_at: None,
            last_agent_activity_at: None,
            last_output_at: None,
            is_awaiting_restore_stabilization: false,
            has_busy_foreground_process: false,
        }
    }
}

/// After a restore, output within this many seconds is the restore's noise, not activity.
pub const DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL: f64 = 3.0 * 60.0;

fn seconds_between(later: DateTime<Utc>, earlier: DateTime<Utc>) -> f64 {
    (later - earlier).num_milliseconds() as f64 / 1000.0
}

/// The task's override, else the default; 0 when that is not a positive number.
pub fn effective_idle_close_hours(task_override: Option<f64>, global_default: f64) -> f64 {
    let chosen = task_override.unwrap_or(global_default);
    if chosen.is_finite() && chosen > 0.0 {
        chosen
    } else {
        0.0
    }
}

/// The baseline of a settled tab's last qualifying activity.
/// Only genuine usage advances the idle baseline:
/// - active agent work (`Working` / `Blocked` -> `now`),
/// - genuine user input (`last_user_input_at`, including terminal typing/paste and Feishu replies),
/// - genuine new agent turn activity (`last_agent_activity_at`).
/// Raw PTY output (`last_output_at`, such as TUI status-bar refreshes, clocks, or resize redraws)
/// NEVER resets the idle timer.
pub fn effective_last_activity_at(
    persisted_last_activity_at: DateTime<Utc>,
    snapshot: &TabCleanupSnapshot,
    now: DateTime<Utc>,
    _restore_grace_interval: f64,
) -> DateTime<Utc> {
    let mut baseline = persisted_last_activity_at;
    if snapshot.has_busy_foreground_process
        || matches!(snapshot.activity_state, Some(AgentActivityState::Working | AgentActivityState::Blocked))
    {
        baseline = baseline.max(now);
    }
    if let Some(restored_at) = snapshot.restored_at {
        if let Some(input_at) = snapshot.last_user_input_at.filter(|i| *i >= restored_at && *i <= now) {
            baseline = baseline.max(input_at);
        }
        if let Some(agent_at) = snapshot.last_agent_activity_at.filter(|a| *a >= restored_at && *a <= now) {
            baseline = baseline.max(agent_at);
        }
        return baseline;
    }
    if let Some(input_at) = snapshot.last_user_input_at.filter(|i| *i <= now) {
        baseline = baseline.max(input_at);
    }
    if let Some(agent_at) = snapshot.last_agent_activity_at.filter(|a| *a <= now) {
        baseline = baseline.max(agent_at);
    }
    baseline
}

/// `FeishuScheduleTabCleanup.evaluate`.
pub fn evaluate(input: &TabCleanupInput) -> TabCleanupDecision {
    if !input.run_outcome.is_tab_cleanup_eligible() {
        return TabCleanupDecision::Keep(KeepReason::IneligibleOutcome);
    }
    if !input.is_scheduler_created_pane {
        return TabCleanupDecision::Keep(KeepReason::NotSchedulerCreatedPane);
    }
    if input.pane_count_in_tab != 1 {
        return TabCleanupDecision::Keep(KeepReason::TabHasMultiplePanes);
    }
    if input.is_awaiting_restore_stabilization {
        return TabCleanupDecision::Keep(KeepReason::Restoring);
    }
    if let Some(state) = input.activity_state {
        if matches!(state, AgentActivityState::Working | AgentActivityState::Blocked) {
            return TabCleanupDecision::Keep(KeepReason::Busy(state));
        }
    }
    if input.has_busy_foreground_process {
        return TabCleanupDecision::Keep(KeepReason::BusyForegroundProcess);
    }
    let hours = effective_idle_close_hours(input.task_tab_idle_close_hours, input.default_tab_idle_close_hours);
    if hours <= 0.0 {
        return TabCleanupDecision::Keep(KeepReason::Disabled);
    }
    let required = hours * 3600.0;
    let idle = seconds_between(input.now, input.last_activity_at);
    if idle >= required {
        TabCleanupDecision::Close
    } else {
        TabCleanupDecision::Keep(KeepReason::NotIdleLongEnough { remaining: required - idle })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::{Duration, TimeZone};

    fn utc(y: i32, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(y, mo, d, h, mi, s).unwrap()
    }

    // FeishuSchedulePreconditionSilentCleanupTests.testTabCleanupPureDecisionCoversAllRulesAndBoundaries
    #[test]
    fn tab_cleanup_pure_decision_covers_all_rules_and_boundaries() {
        let base = utc(2026, 12, 1, 2, 0, 0); // 10:00 in Shanghai
        let after12h = base + Duration::hours(12);
        let after11h59m59 = after12h - Duration::seconds(1);
        let input = |outcome: RunOutcome,
                     created: bool,
                     panes: i64,
                     state: Option<AgentActivityState>,
                     now: DateTime<Utc>,
                     task_hours: Option<f64>,
                     default_hours: f64| TabCleanupInput {
            run_outcome: outcome,
            is_scheduler_created_pane: created,
            pane_count_in_tab: panes,
            activity_state: state,
            last_activity_at: base,
            now,
            task_tab_idle_close_hours: task_hours,
            default_tab_idle_close_hours: default_hours,
            is_awaiting_restore_stabilization: false,
            has_busy_foreground_process: false,
        };
        let plain = |outcome| input(outcome, true, 1, Some(AgentActivityState::Done), after12h, None, 12.0);
        for outcome in [RunOutcome::Completed, RunOutcome::Failed, RunOutcome::TimedOut, RunOutcome::Interrupted] {
            assert_eq!(evaluate(&plain(outcome)), TabCleanupDecision::Close);
        }
        for outcome in [
            RunOutcome::Dispatched,
            RunOutcome::SkippedCalendar,
            RunOutcome::SkippedPrecondition,
            RunOutcome::SkippedOverlap,
            RunOutcome::Missed,
        ] {
            assert_eq!(evaluate(&plain(outcome)), TabCleanupDecision::Keep(KeepReason::IneligibleOutcome));
        }
        let done = Some(AgentActivityState::Done);
        assert_eq!(
            evaluate(&input(RunOutcome::Completed, false, 1, done, after12h, None, 12.0)),
            TabCleanupDecision::Keep(KeepReason::NotSchedulerCreatedPane)
        );
        for panes in [2, 0] {
            assert_eq!(
                evaluate(&input(RunOutcome::Completed, true, panes, done, after12h, None, 12.0)),
                TabCleanupDecision::Keep(KeepReason::TabHasMultiplePanes)
            );
        }
        for busy in [AgentActivityState::Working, AgentActivityState::Blocked] {
            assert_eq!(
                evaluate(&input(RunOutcome::Completed, true, 1, Some(busy), after12h, None, 12.0)),
                TabCleanupDecision::Keep(KeepReason::Busy(busy))
            );
        }
        for state in [
            Some(AgentActivityState::Idle),
            Some(AgentActivityState::Done),
            Some(AgentActivityState::Error),
            Some(AgentActivityState::Exited),
            None,
        ] {
            assert_eq!(evaluate(&input(RunOutcome::Completed, true, 1, state, after12h, None, 12.0)), TabCleanupDecision::Close);
        }
        assert_eq!(
            evaluate(&input(RunOutcome::Completed, true, 1, done, after12h, Some(0.0), 12.0)),
            TabCleanupDecision::Keep(KeepReason::Disabled)
        );
        assert_eq!(
            evaluate(&input(RunOutcome::Completed, true, 1, done, after12h, None, 0.0)),
            TabCleanupDecision::Keep(KeepReason::Disabled)
        );
        assert_eq!(
            evaluate(&input(RunOutcome::Completed, true, 1, done, base + Duration::hours(2), Some(2.0), 12.0)),
            TabCleanupDecision::Close
        );
        assert_eq!(
            evaluate(&input(RunOutcome::Completed, true, 1, done, after11h59m59, None, 12.0)),
            TabCleanupDecision::Keep(KeepReason::NotIdleLongEnough { remaining: 1.0 })
        );
        let mut busy_fg = input(RunOutcome::Completed, true, 1, None, after12h, None, 12.0);
        busy_fg.has_busy_foreground_process = true;
        assert_eq!(evaluate(&busy_fg), TabCleanupDecision::Keep(KeepReason::BusyForegroundProcess));
        // Working/Blocked remains the more specific reason when both are set.
        busy_fg.activity_state = Some(AgentActivityState::Working);
        assert_eq!(evaluate(&busy_fg), TabCleanupDecision::Keep(KeepReason::Busy(AgentActivityState::Working)));
    }

    // FeishuScheduleTabCleanupPersistenceTests.testEffectiveLastActivityAtRestoreGracePeriodAndUserInputRules
    #[test]
    fn effective_last_activity_at_restore_grace_period_and_user_input_rules() {
        let persisted = utc(2026, 12, 1, 8, 0, 0);
        let restored_at = utc(2026, 12, 1, 9, 0, 0);
        let grace = 180.0;
        let snap = |last_activity: DateTime<Utc>, input: Option<DateTime<Utc>>, output: Option<DateTime<Utc>>| TabCleanupSnapshot {
            pane_count_in_tab: 1,
            activity_state: Some(AgentActivityState::Idle),
            last_activity_at: last_activity,
            restored_at: Some(restored_at),
            last_user_input_at: input,
            last_agent_activity_at: None,
            last_output_at: output,
            is_awaiting_restore_stabilization: false,
            has_busy_foreground_process: false,
        };
        let inside = restored_at + Duration::seconds(179);
        assert_eq!(
            effective_last_activity_at(persisted, &snap(inside, None, Some(inside)), restored_at + Duration::seconds(180), grace),
            persisted
        );
        // Raw PTY output (e.g. status-bar refresh) even well outside the old grace window does NOT reset idle timing.
        let outside = restored_at + Duration::seconds(180);
        assert_eq!(
            effective_last_activity_at(persisted, &snap(outside, None, Some(outside)), restored_at + Duration::seconds(200), grace),
            persisted
        );
        let user_input = restored_at + Duration::seconds(30);
        assert_eq!(
            effective_last_activity_at(
                persisted,
                &snap(user_input, Some(user_input), Some(restored_at + Duration::seconds(240))),
                restored_at + Duration::seconds(300),
                grace
            ),
            user_input
        );
        // Active working/blocked agent or a completed new agent turn resets baseline.
        let mut new_turn = snap(outside, None, Some(outside));
        new_turn.last_agent_activity_at = Some(outside);
        assert_eq!(
            effective_last_activity_at(persisted, &new_turn, restored_at + Duration::seconds(200), grace),
            outside
        );
        let mut working = snap(persisted, None, None);
        working.activity_state = Some(AgentActivityState::Working);
        let now_working = restored_at + Duration::seconds(200);
        assert_eq!(effective_last_activity_at(persisted, &working, now_working, grace), now_working);
        let mut busy_fg = snap(persisted, None, None);
        busy_fg.has_busy_foreground_process = true;
        assert_eq!(effective_last_activity_at(persisted, &busy_fg, now_working, grace), now_working);
        let restoring = TabCleanupInput {
            run_outcome: RunOutcome::Completed,
            is_scheduler_created_pane: true,
            pane_count_in_tab: 1,
            activity_state: Some(AgentActivityState::Idle),
            last_activity_at: persisted,
            now: utc(2026, 12, 1, 15, 0, 0),
            task_tab_idle_close_hours: Some(1.0),
            default_tab_idle_close_hours: 12.0,
            is_awaiting_restore_stabilization: true,
            has_busy_foreground_process: false,
        };
        assert_eq!(evaluate(&restoring), TabCleanupDecision::Keep(KeepReason::Restoring));
    }

    #[test]
    fn a_block_never_restored_counts_user_input_and_agent_turns_but_ignores_raw_output() {
        let persisted = utc(2026, 12, 1, 8, 0, 0);
        let now = utc(2026, 12, 1, 10, 0, 0);
        let mut snap = TabCleanupSnapshot::new(1, None, utc(2026, 12, 1, 9, 45, 0));
        snap.last_output_at = Some(utc(2026, 12, 1, 9, 45, 0));
        assert_eq!(effective_last_activity_at(persisted, &snap, now, DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL), persisted);
        snap.last_user_input_at = Some(utc(2026, 12, 1, 9, 30, 0));
        assert_eq!(effective_last_activity_at(persisted, &snap, now, DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL), utc(2026, 12, 1, 9, 30, 0));
        snap.last_agent_activity_at = Some(utc(2026, 12, 1, 9, 40, 0));
        assert_eq!(effective_last_activity_at(persisted, &snap, now, DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL), utc(2026, 12, 1, 9, 40, 0));
        snap.last_user_input_at = Some(utc(2026, 12, 1, 11, 0, 0)); // in the future: ignored
        assert_eq!(effective_last_activity_at(persisted, &snap, now, DEFAULT_RESTORE_OUTPUT_GRACE_INTERVAL), utc(2026, 12, 1, 9, 40, 0));
        assert_eq!(effective_idle_close_hours(Some(f64::NAN), 12.0), 0.0);
        assert_eq!(effective_idle_close_hours(None, 6.5), 6.5);
    }
}
