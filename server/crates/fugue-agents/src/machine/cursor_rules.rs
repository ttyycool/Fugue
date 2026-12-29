//! Cursor in the machine, rollout step 4 (design 1.3, 1.6): Cursor's CLI reports no status, so its
//! turns come from the screen probe through [`CursorMachine`] (0.6 s idle settle, done only for a
//! turn that worked and was not cancelled, Ctrl+C grace, Stop hook), while Cursor does not report
//! natively (`native_owned`).
//!
//! - 2e the Cursor machine blocked → blocked (permission / question);
//! - 4d the Cursor machine working → working (turn);
//! - 5 the Cursor machine done → done.
//!
//! Old clients (Fugue/Deck before `activity.v1`) read the synthesised raw `""` record
//! ([`ActivityMachine::cursor_status_record`]) the server adds to the block's statuses.

use super::{ActivityMachine, Resolution};
use crate::cursor::{self as cm, CursorAction, CursorMachine, CursorState};
use crate::facts::CursorObservation;
use crate::records::ReportId;
use fugue_protocol::{
    AgentId, BlockedDetail, Confidence, Phase, ProgramStatusRecord, Source, WorkingDetail,
    WorkingSub,
};
use serde_json::{json, Value};

/// The Cursor machine and what it needs between readings.
#[derive(Debug, Clone, Default)]
pub(super) struct CursorTrack {
    machine: CursorMachine,
    /// The last probe reading, observed again when the idle settle is due.
    last: Option<CursorObservation>,
    recheck_at: Option<i64>,
    /// When the Cursor machine's state began.
    since: i64,
}

impl CursorTrack {
    pub(super) fn deadline(&self) -> Option<i64> {
        self.recheck_at
    }

    pub(super) fn debug(&self) -> Value {
        json!({
            "state": format!("{:?}", self.machine.state()),
            "published": self.machine.has_published_record(),
            "last_reading": self.last,
            "recheck_at_ms": self.recheck_at,
            "since_ms": self.since,
        })
    }
}

impl ActivityMachine {
    fn is_cursor(&self) -> bool {
        self.agent == Some(AgentId::Cursor)
    }

    /// The Cursor machine decides: the block runs Cursor, which has not reported natively.
    fn cursor_in_charge(&self) -> bool {
        self.is_cursor() && !self.native_owned
    }

    pub(super) fn take_cursor(&mut self, observation: CursorObservation, now: i64) {
        self.cursor.last = Some(observation.clone());
        if !self.cursor_in_charge() {
            return;
        }
        let group = self.process.foreground_group;
        let action = self.cursor.machine.observe(&observation, group, now);
        self.cursor_apply(action, now);
    }

    fn cursor_apply(&mut self, action: CursorAction, now: i64) {
        match action {
            CursorAction::Publish(state) => {
                self.cursor.recheck_at = None;
                self.cursor.since = now;
                // Cursor took the prompt (or asks about it).
                if matches!(state, CursorState::Working | CursorState::Blocked { .. }) {
                    self.prompt_pending = None;
                }
            }
            CursorAction::Recheck(ms) => self.cursor.recheck_at = Some(now + ms),
            CursorAction::Clear => self.cursor.recheck_at = None,
            CursorAction::None => {
                if !self.cursor.machine.has_pending_idle_settle() {
                    self.cursor.recheck_at = None;
                }
            }
        }
    }

    /// The idle settle is due: observe the last reading again.
    pub(super) fn cursor_tick(&mut self, now: i64) {
        if self.cursor.recheck_at.is_some_and(|at| now >= at) {
            self.cursor.recheck_at = None;
            if let Some(last) = self.cursor.last.clone() {
                self.take_cursor(last, now);
            }
        }
    }

    /// Cursor left the foreground (exit, another program, a new group): start over.
    pub(super) fn cursor_left(&mut self) {
        self.cursor.machine.note_left();
        self.cursor.last = None;
        self.cursor.recheck_at = None;
    }

    /// Cursor reports natively after all: its own records decide from now on.
    pub(super) fn cursor_native_took_over(&mut self) {
        let group = self.process.foreground_group;
        self.cursor.machine.note_protocol_status_received(group);
        self.cursor.recheck_at = None;
    }

    /// Ctrl+C: the idle that follows is a cancel, not a done.
    pub(super) fn cursor_interrupted(&mut self, now: i64) {
        if self.cursor_in_charge() {
            self.cursor.machine.note_user_interrupt(now);
        }
    }

    /// The user typed or clicked: a Cursor done becomes idle.
    pub(super) fn cursor_acknowledged(&mut self) {
        self.cursor.machine.note_acknowledged();
    }

    /// An agent's Stop hook (`fugue block call agent_hook`, `event` "stop"/"Stop"): a Cursor turn
    /// is over at once.
    pub(super) fn cursor_hook(&mut self, event: &str, now: i64) {
        let normalized = event.to_lowercase().replace('_', "");
        if normalized != "stop" || !self.cursor_in_charge() {
            return;
        }
        let action = self.cursor.machine.note_stop_hook(now);
        self.cursor_apply(action, now);
    }

    fn cursor_resolution(&self, phase: Phase, rule: &'static str) -> Resolution {
        Resolution {
            phase,
            source: Source::Screen,
            confidence: Confidence::Derived,
            working: None,
            blocked: None,
            error: None,
            since_hint: Some(self.cursor.since),
            report: Some(ReportId {
                id: "cursor".into(),
                since_ms: self.cursor.since,
            }),
            rule,
        }
    }

    /// 2e: the Cursor machine is blocked.
    pub(super) fn cursor_blocked_rule(&self) -> Option<Resolution> {
        if !self.cursor_in_charge() {
            return None;
        }
        let CursorState::Blocked { kind, message } = self.cursor.machine.state() else {
            return None;
        };
        let mut r = self.cursor_resolution(Phase::Blocked, "2e cursor blocked");
        r.blocked = Some(BlockedDetail {
            kind: *kind,
            detail: None,
            message: message.clone(),
        });
        Some(r)
    }

    /// 4d: the Cursor machine is working.
    pub(super) fn cursor_working_rule(&self) -> Option<Resolution> {
        if !self.cursor_in_charge() || *self.cursor.machine.state() != CursorState::Working {
            return None;
        }
        let mut r = self.cursor_resolution(Phase::Working, "4d cursor working");
        r.working = Some(WorkingDetail {
            sub: WorkingSub::Turn,
            retry: None,
            message: String::new(),
        });
        Some(r)
    }

    /// 5: the Cursor machine finished a turn.
    pub(super) fn cursor_done_rule(&self) -> Option<Resolution> {
        (self.cursor_in_charge() && *self.cursor.machine.state() == CursorState::Done)
            .then(|| self.cursor_resolution(Phase::Done, "5 cursor done"))
    }

    /// The raw `""` record (app `cursor-agent`) that tells old clients Cursor's state, as Fugue's
    /// own synthesis did; None when Cursor reports natively or nothing was published.
    pub fn cursor_status_record(&self) -> Option<ProgramStatusRecord> {
        if !self.cursor_in_charge() || !self.cursor.machine.has_published_record() {
            return None;
        }
        cm::synthesized_record(
            self.cursor.machine.state(),
            self.cursor.since,
            self.current.seen,
        )
    }
}
