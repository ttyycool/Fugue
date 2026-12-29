//! The PTY reader, child watcher, server subscription and mirrored panes share
//! one terminal state. All signed 32-bit values are valid on the wire.
use std::sync::atomic::{AtomicI64, Ordering};

const RUNNING: i64 = i64::MIN;
const UNKNOWN: i32 = -1;

pub(crate) struct ExitState(AtomicI64);

impl Default for ExitState {
    fn default() -> Self {
        Self::new(None)
    }
}

impl ExitState {
    pub fn new(code: Option<i32>) -> Self {
        Self(AtomicI64::new(code.map_or(RUNNING, i64::from)))
    }

    pub fn code(&self) -> Option<i32> {
        i32::try_from(self.0.load(Ordering::Acquire)).ok()
    }

    pub fn finished(&self) -> bool {
        self.code().is_some()
    }

    /// EOF may arrive before or after the child watcher. Only a real exit
    /// code may replace an unknown status. Stale snapshots cannot reopen input.
    pub fn record(&self, code: i32) -> bool {
        let value = i64::from(code);
        match self.0.compare_exchange(RUNNING, value, Ordering::AcqRel, Ordering::Acquire) {
            Ok(_) => true,
            Err(old) if old == i64::from(UNKNOWN) && code != UNKNOWN => self
                .0
                .compare_exchange(old, value, Ordering::AcqRel, Ordering::Acquire)
                .is_ok(),
            Err(_) => false,
        }
    }

    pub fn eof(&self) -> bool {
        self.record(UNKNOWN)
    }
}

#[test]
fn snapshot_keeps_all_signed_exit_codes() {
    assert!(!ExitState::default().finished());
    for code in [0, 37, UNKNOWN, i32::MIN, i32::MAX] {
        let state = ExitState::new(Some(code));
        assert!(state.finished());
        assert_eq!(state.code(), Some(code));
        assert!(!state.eof());
    }
}

#[test]
fn eof_and_reap_in_either_order_only_publish_new_information() {
    for first in [true, false] {
        let state = ExitState::default();
        if first {
            assert!(state.eof());
            assert_eq!(state.code(), Some(UNKNOWN));
            assert!(!state.eof());
        }
        assert!(state.record(37));
        assert!(!state.eof());
        assert!(!state.record(37));
        assert_eq!(state.code(), Some(37));
    }
}
