//! Cursor CLI's turn state from its screen probe (port of Fugue's `CursorActivityStateMachine`,
//! `Sources/FugueCodingAgents/CursorActivityMonitor.swift`). Cursor reports no status, so:
//!
//! - working and blocked start at once;
//! - idle after working/blocked waits [`IDLE_SETTLE_MS`] of continuous idle readings (transient
//!   redraws never flicker or end a turn);
//! - a settled turn is done only if it was working and was not cancelled (the screen said so, or
//!   Ctrl+C within [`INTERRUPT_GRACE_MS`]); otherwise idle;
//! - a foreground-group change starts over; a native report for the group takes over for good;
//! - Cursor's Stop hook finalises the turn at once.
//!
//! Time is in milliseconds since the epoch, passed in.

use crate::facts::CursorObservation;
use fugue_protocol::{BlockedKind, ProgramStatusRecord};

/// How long Cursor must look idle before a turn counts as over.
pub const IDLE_SETTLE_MS: i64 = 600;
/// A Ctrl+C this recent makes the turn's end a cancel, not a done.
pub const INTERRUPT_GRACE_MS: i64 = 2_000;
/// The `app` of the raw record synthesised for old clients (what Fugue's own synthesis used).
pub const CURSOR_APP: &str = "cursor-agent";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CursorState {
    None,
    Idle,
    Working,
    Done,
    Blocked { kind: BlockedKind, message: String },
}

impl CursorState {
    /// The OSC 7501 state of the synthesised record.
    pub fn record_state(&self) -> Option<i32> {
        Some(match self {
            CursorState::None => return None,
            CursorState::Idle => 0,
            CursorState::Working => 1,
            CursorState::Done => 2,
            CursorState::Blocked { .. } => 3,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CursorAction {
    None,
    Publish(CursorState),
    Clear,
    /// Observe again after this many milliseconds (the idle settle).
    Recheck(i64),
}

#[derive(Debug, Clone, Default)]
pub struct CursorMachine {
    state: Option<CursorState>,
    has_published_record: bool,
    had_working_in_turn: bool,
    idle_pending_since: Option<i64>,
    last_interrupt_at: Option<i64>,
    active_group: i32,
    protocol_owned_group: Option<i32>,
}

impl CursorMachine {
    pub fn state(&self) -> &CursorState {
        self.state.as_ref().unwrap_or(&CursorState::None)
    }

    pub fn has_published_record(&self) -> bool {
        self.has_published_record
    }

    pub fn has_pending_idle_settle(&self) -> bool {
        self.idle_pending_since.is_some()
    }

    fn set(&mut self, state: CursorState) {
        self.state = Some(state);
    }

    fn is_blocked(&self) -> bool {
        matches!(self.state(), CursorState::Blocked { .. })
    }

    /// Feeds one screen/title observation for the Cursor foreground group `group`.
    pub fn observe(
        &mut self,
        observation: &CursorObservation,
        group: i32,
        now: i64,
    ) -> CursorAction {
        if self.protocol_owned_group == Some(group) {
            return CursorAction::None;
        }
        let mut group_changed = false;
        if self.active_group != group {
            group_changed = self.active_group != 0;
            self.active_group = group;
            self.idle_pending_since = None;
            self.last_interrupt_at = None;
            self.had_working_in_turn = false;
            self.state = None;
        }
        match observation {
            CursorObservation::Working => {
                self.idle_pending_since = None;
                self.had_working_in_turn = true;
                if *self.state() != CursorState::Working {
                    self.last_interrupt_at = None;
                    self.set(CursorState::Working);
                    self.has_published_record = true;
                    return CursorAction::Publish(CursorState::Working);
                }
                CursorAction::None
            }
            CursorObservation::Blocked { kind, message } => {
                self.idle_pending_since = None;
                let next = CursorState::Blocked {
                    kind: *kind,
                    message: message.clone(),
                };
                if *self.state() != next {
                    self.set(next.clone());
                    self.has_published_record = true;
                    return CursorAction::Publish(next);
                }
                CursorAction::None
            }
            CursorObservation::Idle { cancelled } => match self.state().clone() {
                CursorState::Working | CursorState::Blocked { .. } => {
                    let Some(since) = self.idle_pending_since else {
                        self.idle_pending_since = Some(now);
                        return CursorAction::Recheck(IDLE_SETTLE_MS);
                    };
                    let elapsed = now - since;
                    if elapsed < IDLE_SETTLE_MS {
                        return CursorAction::Recheck(IDLE_SETTLE_MS - elapsed);
                    }
                    self.finish_turn(*cancelled, now)
                }
                CursorState::None => {
                    self.idle_pending_since = None;
                    self.set(CursorState::Idle);
                    self.has_published_record = true;
                    CursorAction::Publish(CursorState::Idle)
                }
                CursorState::Idle | CursorState::Done => {
                    self.idle_pending_since = None;
                    CursorAction::None
                }
            },
            CursorObservation::Unknown => {
                // Hold the state across transient redraws; unknown does not count toward idle.
                self.idle_pending_since = None;
                if group_changed && self.has_published_record {
                    self.has_published_record = false;
                    return CursorAction::Clear;
                }
                CursorAction::None
            }
        }
    }

    fn finish_turn(&mut self, cancelled: bool, now: i64) -> CursorAction {
        self.idle_pending_since = None;
        let was_cancelled = cancelled || self.within_interrupt_grace(now);
        let done = self.had_working_in_turn && !was_cancelled;
        self.had_working_in_turn = false;
        self.last_interrupt_at = None;
        let next = if done {
            CursorState::Done
        } else {
            CursorState::Idle
        };
        self.set(next.clone());
        self.has_published_record = true;
        CursorAction::Publish(next)
    }

    /// Cursor's Stop hook (`fugue block call agent_hook`) settles a finished turn at once.
    pub fn note_stop_hook(&mut self, now: i64) -> CursorAction {
        if self.protocol_owned_group == Some(self.active_group) {
            return CursorAction::None;
        }
        if !(*self.state() == CursorState::Working || self.is_blocked()) {
            return CursorAction::None;
        }
        self.finish_turn(false, now)
    }

    /// Ctrl+C while Cursor works: the idle that follows is a cancel, not a done.
    pub fn note_user_interrupt(&mut self, now: i64) {
        if *self.state() == CursorState::Working || self.is_blocked() {
            self.last_interrupt_at = Some(now);
        }
    }

    /// The user typed or clicked in the terminal: a done becomes idle.
    pub fn note_acknowledged(&mut self) {
        if *self.state() == CursorState::Done {
            self.set(CursorState::Idle);
            self.has_published_record = false;
        }
    }

    /// The program reports natively for `group`: synthesis stops for that group. Whether a
    /// synthesised record was out.
    pub fn note_protocol_status_received(&mut self, group: i32) -> bool {
        self.protocol_owned_group = Some(group);
        self.idle_pending_since = None;
        self.last_interrupt_at = None;
        self.had_working_in_turn = false;
        self.state = None;
        std::mem::take(&mut self.has_published_record)
    }

    /// Cursor exited or another program took the foreground. Whether a record was out.
    pub fn note_left(&mut self) -> bool {
        self.idle_pending_since = None;
        self.last_interrupt_at = None;
        self.had_working_in_turn = false;
        self.active_group = 0;
        self.protocol_owned_group = None;
        self.state = None;
        std::mem::take(&mut self.has_published_record)
    }

    fn within_interrupt_grace(&self, now: i64) -> bool {
        self.last_interrupt_at.is_some_and(|sent| {
            let elapsed = now - sent;
            (0..=INTERRUPT_GRACE_MS).contains(&elapsed)
        })
    }
}

/// The raw `""` record old clients (Fugue and Deck builds before `activity.v1`) read Cursor's
/// state from. Old Fugue treats a live (working/blocked) server record of that id as native and
/// stops its own synthesis, so both show the same thing.
pub fn synthesized_record(
    state: &CursorState,
    since_ms: i64,
    seen: bool,
) -> Option<ProgramStatusRecord> {
    let record_state = state.record_state()?;
    let (kind, message) = match state {
        CursorState::Blocked { kind, message } => (
            match kind {
                BlockedKind::Permission => 1,
                BlockedKind::Question => 2,
                BlockedKind::Auth => 3,
                _ => 0,
            },
            message.clone(),
        ),
        _ => (0, String::new()),
    };
    Some(ProgramStatusRecord {
        id: String::new(),
        state: record_state,
        kind,
        progress: -1,
        app: CURSOR_APP.to_string(),
        message,
        title: String::new(),
        updated_at_ms: since_ms,
        seen: matches!(record_state, 2 | 3) && seen,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const T0: i64 = 1_000_000;

    fn idle() -> CursorObservation {
        CursorObservation::Idle { cancelled: false }
    }

    /// `CursorAgentTests.testActivityStateMachineSettlesTransitionsInterruptsAndProtocolTakeover`.
    #[test]
    fn settles_transitions_interrupts_and_protocol_takeover() {
        let mut m = CursorMachine::default();
        // Fresh idle does not emit done.
        assert_eq!(
            m.observe(&idle(), 10, T0),
            CursorAction::Publish(CursorState::Idle)
        );
        assert_eq!(m.observe(&idle(), 10, T0 + 1000), CursorAction::None);

        // A startup trust prompt (blocked without working) settles to idle, not done.
        let mut trust = CursorMachine::default();
        let trust_obs = CursorObservation::Blocked {
            kind: BlockedKind::Permission,
            message: "Trust workspace".into(),
        };
        assert!(matches!(
            trust.observe(&trust_obs, 11, T0),
            CursorAction::Publish(CursorState::Blocked { .. })
        ));
        assert_eq!(
            trust.observe(&idle(), 11, T0 + 200),
            CursorAction::Recheck(600)
        );
        assert_eq!(
            trust.observe(&idle(), 11, T0 + 900),
            CursorAction::Publish(CursorState::Idle)
        );

        // Working starts at once; unknown holds it.
        assert_eq!(
            m.observe(&CursorObservation::Working, 10, T0 + 2000),
            CursorAction::Publish(CursorState::Working)
        );
        assert_eq!(
            m.observe(&CursorObservation::Unknown, 10, T0 + 2100),
            CursorAction::None
        );
        assert_eq!(*m.state(), CursorState::Working);

        // A transient idle (< 0.6 s) then working never flickers or ends the turn.
        assert_eq!(
            m.observe(&idle(), 10, T0 + 3000),
            CursorAction::Recheck(600)
        );
        assert_eq!(
            m.observe(&CursorObservation::Working, 10, T0 + 3300),
            CursorAction::None
        );
        assert_eq!(*m.state(), CursorState::Working);

        // Sustained idle settles into done.
        assert_eq!(
            m.observe(&idle(), 10, T0 + 4000),
            CursorAction::Recheck(600)
        );
        assert_eq!(
            m.observe(&idle(), 10, T0 + 4650),
            CursorAction::Publish(CursorState::Done)
        );

        // Acknowledged: staying idle does not re-emit done.
        m.note_acknowledged();
        assert_eq!(m.observe(&idle(), 10, T0 + 5000), CursorAction::None);

        // Ctrl+C while working settles to idle, not done.
        assert_eq!(
            m.observe(&CursorObservation::Working, 10, T0 + 6000),
            CursorAction::Publish(CursorState::Working)
        );
        m.note_user_interrupt(T0 + 6500);
        assert_eq!(
            m.observe(&idle(), 10, T0 + 6600),
            CursorAction::Recheck(600)
        );
        assert_eq!(
            m.observe(&idle(), 10, T0 + 7300),
            CursorAction::Publish(CursorState::Idle)
        );

        // The Stop hook settles working into done at once.
        assert_eq!(
            m.observe(&CursorObservation::Working, 10, T0 + 8000),
            CursorAction::Publish(CursorState::Working)
        );
        assert_eq!(
            m.note_stop_hook(T0 + 8200),
            CursorAction::Publish(CursorState::Done)
        );

        // A native report for the group takes over and stops synthesis.
        assert!(m.note_protocol_status_received(10));
        assert_eq!(
            m.observe(&CursorObservation::Working, 10, T0 + 9000),
            CursorAction::None
        );
    }

    #[test]
    fn a_new_group_starts_over_and_clears_on_unknown() {
        let mut m = CursorMachine::default();
        m.observe(&CursorObservation::Working, 10, T0);
        assert_eq!(
            m.observe(&CursorObservation::Unknown, 12, T0 + 100),
            CursorAction::Clear
        );
        assert_eq!(*m.state(), CursorState::None);
        assert!(!m.has_published_record());
    }

    #[test]
    fn the_synthesised_record_matches_fugues() {
        let r = synthesized_record(&CursorState::Working, 5, true).unwrap();
        assert_eq!(
            (r.id.as_str(), r.state, r.app.as_str(), r.seen),
            ("", 1, "cursor-agent", false)
        );
        let b = synthesized_record(
            &CursorState::Blocked {
                kind: BlockedKind::Question,
                message: "Waiting for your answer".into(),
            },
            7,
            false,
        )
        .unwrap();
        assert_eq!(
            (b.state, b.kind, b.message.as_str()),
            (3, 2, "Waiting for your answer")
        );
        assert!(synthesized_record(&CursorState::None, 0, false).is_none());
        assert!(
            synthesized_record(&CursorState::Done, 0, true)
                .unwrap()
                .seen
        );
    }
}
