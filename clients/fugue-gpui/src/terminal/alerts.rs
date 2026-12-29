//! One pending activity transition per PTY, shared across mirrors and tab moves.
//! The terminal grid and unread dots update immediately. Only banners and
//! sounds wait for the same settle interval as Workspace.receiveActivity.
use super::notices::Notice;
use crate::notifications::{Channel, Notifications, Status, Tone};
use crate::remote::Reports;
use fugue_protocol::{BlockActivity, Phase};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex,
};
use std::time::{Duration, Instant};

#[derive(Default)]
pub(crate) struct Alerts {
    pub(super) restored: AtomicBool,
    armed: AtomicBool,
    pending: Mutex<Option<Pending>>,
}
struct Pending {
    due: Instant,
    phase: Phase,
    turn: u64,
}
pub(crate) struct Delivery {
    pub notice: Option<Notice>,
    pub tone: Option<Tone>,
}

pub(super) fn delay(restored: bool) -> Duration {
    Duration::from_millis(if restored { 2500 } else { 350 })
}

impl Alerts {
    pub fn user_input(&self) {
        self.restored.store(false, Ordering::Relaxed);
    }
    pub fn restored(&self) {
        self.restored.store(true, Ordering::Relaxed);
    }
    pub fn transition(
        &self,
        previous: Option<&BlockActivity>,
        next: &BlockActivity,
        enabled: bool,
        now: Instant,
    ) {
        if previous.is_some_and(|old| {
            next.rev <= old.rev || (old.turn == next.turn && old.phase == next.phase)
        }) {
            return;
        }
        let mut slot = self.pending.lock().unwrap();
        *slot = (previous.is_some() && enabled && next.phase != Phase::Idle).then(|| Pending {
            due: now + delay(self.restored.load(Ordering::Relaxed)),
            phase: next.phase,
            turn: next.turn,
        });
        self.armed.store(slot.is_some(), Ordering::Release);
    }
    // The UI checks this on every tick, including when the PTY goes quiet.
    pub fn take_due(&self, now: Instant) -> Option<(Phase, u64)> {
        if !self.armed.load(Ordering::Acquire) {
            return None;
        }
        let mut slot = self.pending.lock().unwrap();
        let item = slot.as_ref()?;
        if now < item.due {
            return None;
        }
        self.armed.store(false, Ordering::Release);
        slot.take().map(|a| (a.phase, a.turn))
    }
}

pub(crate) fn delivery(
    key: (Phase, u64),
    current: Option<&BlockActivity>,
    records: Option<&Reports>,
    prefs: &Notifications,
) -> Option<Delivery> {
    let a = current.filter(|a| (a.phase, a.turn) == key)?;
    let status = Status::from_phase(a.phase)?;
    let tone = prefs
        .shows(a.phase, Channel::Sound)
        .then(|| prefs.policy(status).tone);
    let notice = if prefs.shows(a.phase, Channel::Notifications) {
        message(a, records)
    } else {
        None
    };
    (tone.is_some() || notice.is_some()).then_some(Delivery { notice, tone })
}

fn message(a: &BlockActivity, records: Option<&Reports>) -> Option<Notice> {
    // TerminalPane.activityStatus prefers the root, then the smallest
    // matching record ID. Reports is ordered by ID with the root ("") first.
    let (code, fallback, detail) = match a.phase {
        Phase::Working => (1, "Running", a.working.as_ref().map(|v| v.message.as_str())),
        Phase::Blocked => (
            3,
            "Waiting for you",
            a.blocked.as_ref().map(|v| v.message.as_str()),
        ),
        Phase::Done => (2, "Done", None),
        Phase::Error => (4, "Failed", a.error.as_deref()),
        Phase::Idle => return None,
    };
    let source = records.and_then(|map| map.values().find(|r| r.state == code));
    let title = source
        .and_then(|r| {
            [r.title.as_str(), r.app.as_str()]
                .into_iter()
                .find(|s| !s.is_empty())
        })
        .or_else(|| a.agent.as_ref().map(|agent| agent.as_str()))
        .unwrap_or_default();
    let body = detail
        .filter(|s| !s.is_empty())
        .or_else(|| source.map(|r| r.message.as_str()).filter(|s| !s.is_empty()))
        .unwrap_or(fallback);
    Notice::new(title.as_bytes(), body.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn state(rev: u64, phase: Phase, turn: u64) -> BlockActivity {
        let mut a = BlockActivity::idle(0);
        a.rev = rev;
        a.phase = phase;
        a.turn = turn;
        a
    }
    #[test]
    fn initial_and_transient_states_are_silent() {
        let q = Alerts::default();
        let t = Instant::now();
        let a = state(1, Phase::Done, 1);
        let b = state(2, Phase::Blocked, 2);
        let c = state(3, Phase::Idle, 2);
        q.transition(None, &a, true, t);
        assert!(q.take_due(t + Duration::from_secs(1)).is_none());
        q.transition(Some(&a), &b, true, t);
        q.transition(Some(&b), &c, true, t + Duration::from_millis(20));
        assert!(q.take_due(t + Duration::from_secs(1)).is_none());
        q.transition(Some(&c), &state(4, Phase::Error, 3), false, t);
        assert!(q.take_due(t + Duration::from_secs(1)).is_none());
    }
    #[test]
    fn newer_details_do_not_postpone_delivery_and_late_events_cannot_cancel() {
        let q = Alerts::default();
        let t = Instant::now();
        let at = |ms| t + Duration::from_millis(ms);
        let a = state(1, Phase::Idle, 0);
        let b = state(2, Phase::Blocked, 1);
        let c = state(3, Phase::Blocked, 1);
        q.transition(Some(&a), &b, true, t);
        q.transition(Some(&b), &c, true, at(270));
        q.transition(Some(&c), &a, true, at(340));
        assert_eq!(q.take_due(at(349)), None);
        assert_eq!(q.take_due(at(350)), Some((Phase::Blocked, 1)));
        assert_eq!(q.take_due(at(360)), None);
        q.transition(Some(&c), &state(4, Phase::Blocked, 2), true, at(400));
        assert_eq!(q.take_due(at(750)), Some((Phase::Blocked, 2)));
    }
    #[test]
    fn mirrored_pane_shares_deadline_and_user_input_ends_restore_delay() {
        let (p, _wire) = crate::terminal::TerminalPane::fixture_focus();
        let mirror = p.mirror();
        let t = Instant::now();
        let at = |ms| t + Duration::from_millis(ms);
        let a = state(1, Phase::Idle, 0);
        let b = state(2, Phase::Done, 1);
        p.alerts.restored();
        p.alerts.transition(Some(&a), &b, true, t);
        assert_eq!(mirror.alerts.take_due(at(2499)), None);
        assert_eq!(mirror.alerts.take_due(at(2500)), Some((Phase::Done, 1)));
        assert_eq!(p.alerts.take_due(at(2500)), None);
        mirror.write_input(b"k");
        p.alerts
            .transition(Some(&b), &state(3, Phase::Error, 2), true, at(2600));
        assert_eq!(p.alerts.take_due(at(2950)), Some((Phase::Error, 2)));
    }
    #[test]
    fn rechecks_policy_and_current_turn_without_suppressing_seen_updates() {
        let mut prefs = Notifications::default();
        prefs.terminal_notifications = false;
        let mut a = state(10, Phase::Error, 4);
        a.agent = Some(fugue_protocol::AgentId::Codex);
        assert!(a.seen);
        let key = (a.phase, a.turn);
        let send = |prefs: &Notifications| delivery(key, Some(&a), None, prefs);
        let d = send(&prefs).unwrap();
        assert_eq!(d.tone, Some(Tone::Error));
        let n = d.notice.unwrap();
        assert_eq!((n.title.as_str(), n.body.as_str()), ("codex", "Failed"));
        assert!(delivery((a.phase, 5), Some(&a), None, &prefs).is_none());
        prefs.toggle(None, Some(Channel::Sound));
        assert!(send(&prefs).unwrap().tone.is_none());
        prefs.toggle(Some(Status::Error), Some(Channel::Notifications));
        assert!(send(&prefs).is_none());
        prefs.toggle(None, Some(Channel::Sound));
        assert!(send(&prefs).unwrap().notice.is_none());
        prefs.toggle(Some(Status::Error), None);
        assert!(send(&prefs).is_none());
    }
    #[test]
    fn title_and_body_use_latest_matching_program_record_and_live_detail() {
        let mut a = state(3, Phase::Error, 1);
        let record = |id: &str, code| {
            (
                id.to_string(),
                fugue_protocol::ProgramStatusRecord {
                    id: id.into(),
                    state: code,
                    kind: 0,
                    progress: -1,
                    app: "app".into(),
                    message: format!("message {id}"),
                    title: id.into(),
                    updated_at_ms: 0,
                    seen: false,
                },
            )
        };
        let mut records = Reports::from([record("", 1), record("z", 4), record("a", 4)]);
        let n = message(&a, Some(&records)).unwrap();
        assert_eq!(n.title, "a");
        assert_eq!(n.body, "message a");
        records.get_mut("").unwrap().state = 4;
        a.error = Some("编译出错".into());
        let n = message(&a, Some(&records)).unwrap();
        assert_eq!(n.title, "app");
        assert_eq!(n.body, "编译出错");
        assert_eq!(
            message(&state(2, Phase::Blocked, 1), None).unwrap().body,
            "Waiting for you"
        );
        assert_eq!(
            message(&state(2, Phase::Working, 1), None).unwrap().body,
            "Running"
        );
    }
}
