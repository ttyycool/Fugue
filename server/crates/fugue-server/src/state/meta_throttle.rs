//! Title-only meta broadcasts, coalesced per block (`block.meta_changed` and the `BlockMeta`
//! frame).
//!
//! An agent that animates a spinner in its terminal title (Codex: "⠹ <thread> | <folder> | <id>",
//! about ten frames a second) changes only `title` on every frame, and every change went to every
//! client (the Terminal app, Fugue Agents, Web Shell pages, the Feishu bridge's watchers), which
//! processed it again. Now a change of the title alone goes out at once when the block's last
//! broadcast is at least the interval old ([`TITLE_META_INTERVAL_MS`]); otherwise it is held
//! until then and the activity pump (which looks every 100 ms) sends the title the block has by
//! that time: at most a few broadcasts a second, always ending on the latest title. Every other
//! change (folder, program, activity, status records, exit) goes out at once as before, and
//! carries the latest title, which settles a held one.

use parking_lot::Mutex;
use std::sync::OnceLock;
use std::time::Instant;

/// How long after a block's last meta broadcast a change of its title alone may go out.
pub const TITLE_META_INTERVAL_MS: i64 = 250;

/// Milliseconds on a monotonic clock (a wall-clock jump must not hold a title for long).
pub fn now_ms() -> i64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as i64
}

/// One block's meta broadcasts: when the last went out, and when a held title is due.
#[derive(Debug, Default)]
pub struct MetaThrottle {
    inner: Mutex<Inner>,
}

#[derive(Debug, Default)]
struct Inner {
    last_sent_ms: Option<i64>,
    due_ms: Option<i64>,
}

impl MetaThrottle {
    /// A broadcast goes out now. Call it before reading the meta it sends: that read carries
    /// every change so far, a held title included.
    pub fn sent(&self, now_ms: i64) {
        let mut inner = self.inner.lock();
        inner.last_sent_ms = Some(now_ms);
        inner.due_ms = None;
    }

    /// Only the title changed: true when it goes out now; else it is held (or one is held
    /// already) until `interval_ms` after the last broadcast.
    pub fn title_changed(&self, now_ms: i64, interval_ms: i64) -> bool {
        let mut inner = self.inner.lock();
        if inner.due_ms.is_some() {
            return false;
        }
        match inner.last_sent_ms {
            Some(last) if now_ms - last < interval_ms => {
                inner.due_ms = Some(last + interval_ms);
                false
            }
            _ => true,
        }
    }

    /// Whether a held title is due by `now_ms` (the caller broadcasts it then).
    pub fn take_due(&self, now_ms: i64) -> bool {
        let mut inner = self.inner.lock();
        if inner.due_ms.is_some_and(|due| due <= now_ms) {
            inner.due_ms = None;
            true
        } else {
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A block's broadcasts for a stream of title-only changes, the pump looking every 100 ms.
    fn simulate(changes: &[(i64, bool)], until_ms: i64, interval: i64) -> Vec<(i64, usize)> {
        // (time, index of the newest change sent then)
        let t = MetaThrottle::default();
        let mut sent = Vec::new();
        let mut newest = None;
        let mut next = changes.iter().enumerate().peekable();
        for now in 0..=until_ms {
            while let Some((i, &(at, title_only))) = next.peek().copied() {
                if at != now {
                    break;
                }
                next.next();
                newest = Some(i);
                if !title_only || t.title_changed(now, interval) {
                    t.sent(now);
                    sent.push((now, i));
                }
            }
            if now % 100 == 0 && t.take_due(now) {
                t.sent(now);
                sent.push((now, newest.unwrap()));
            }
        }
        sent
    }

    #[test]
    fn a_spinner_stream_is_bounded_and_ends_on_the_last_title() {
        // Ten spinner frames a second for three seconds, starting at 1 s.
        let changes: Vec<(i64, bool)> = (0..30).map(|i| (1_000 + i * 100, true)).collect();
        let sent = simulate(&changes, 6_000, TITLE_META_INTERVAL_MS);
        assert!(
            sent.len() <= 3_000 / TITLE_META_INTERVAL_MS as usize + 2,
            "{sent:?}"
        );
        assert!(
            sent.len() >= 3_000 / (TITLE_META_INTERVAL_MS as usize + 100),
            "{sent:?}"
        );
        assert_eq!(sent[0], (1_000, 0), "the first change goes out at once");
        assert_eq!(sent.last().unwrap().1, 29, "the last title goes out");
        assert!(sent.last().unwrap().0 <= 3_900 + TITLE_META_INTERVAL_MS + 100);
        for pair in sent.windows(2) {
            assert!(pair[1].0 - pair[0].0 >= TITLE_META_INTERVAL_MS, "{sent:?}");
        }
    }

    #[test]
    fn another_change_goes_out_at_once_and_carries_the_held_title() {
        // Frames at 0, 50, 120 ms; the folder changes at 130 ms; a frame at 140 ms.
        let changes = [
            (0, true),
            (50, true),
            (120, true),
            (130, false),
            (140, true),
        ];
        let sent = simulate(&changes, 1_000, TITLE_META_INTERVAL_MS);
        assert_eq!(sent[0], (0, 0));
        assert_eq!(sent[1], (130, 3), "the folder change is not held");
        // The frame after it is held until 130 + interval, then goes out (on a pump pass).
        assert_eq!(sent.len(), 3, "{sent:?}");
        assert_eq!(sent[2].1, 4);
        assert!(
            sent[2].0 >= 130 + TITLE_META_INTERVAL_MS
                && sent[2].0 <= 130 + TITLE_META_INTERVAL_MS + 100
        );
    }

    #[test]
    fn a_held_title_is_dropped_when_a_broadcast_carries_it() {
        let t = MetaThrottle::default();
        t.sent(0);
        assert!(!t.title_changed(10, 250), "held");
        assert!(!t.title_changed(20, 250), "held already");
        t.sent(30); // e.g. the folder changed: this broadcast carries the title
        assert!(!t.take_due(1_000), "nothing left to send");
        assert!(t.title_changed(400, 250), "a quiet block sends at once");
    }
}
