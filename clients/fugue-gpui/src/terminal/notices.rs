//! Local VT notifications and server events share a bounded inbox per PTY.
use super::*;
use std::time::{Duration, Instant};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Notice {
    pub title: String,
    pub body: String,
}

fn text(bytes: &[u8], limit: usize) -> String {
    String::from_utf8_lossy(&bytes[..bytes.len().min(limit * 4)])
        .chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(limit)
        .collect::<String>()
        .trim()
        .to_owned()
}
impl Notice {
    pub fn new(title: &[u8], body: &[u8]) -> Option<Self> {
        let title = text(title, 256);
        let body = text(body, 2048);
        (!title.is_empty() || !body.is_empty()).then_some(Self { title, body })
    }
    pub fn from_event(event: &fugue_protocol::ServerEvent) -> Option<Self> {
        let title = event
            .payload
            .get("title")
            .and_then(|s| s.as_str())
            .unwrap_or_default();
        let body = event.payload.get("body")?.as_str()?;
        Self::new(title.as_bytes(), body.as_bytes())
    }
    pub(super) fn parse(params: &[&[u8]]) -> Option<Self> {
        let (title, body) = match params {
            // ConEmu uses OSC 9;4;state;percentage for progress.
            [b"9", b"4", _, ..] => return None,
            [b"9", body @ ..] => (b"".as_slice(), body),
            [b"777", b"notify", title, body @ ..] => (*title, body),
            _ => return None,
        };
        match body {
            [one] => Self::new(title, one),
            _ => Self::new(title, &body.join(&b';')),
        }
    }
}

#[derive(Default)]
struct Batch {
    start: Option<Instant>,
    count: u8,
    pending: Vec<Notice>,
}
impl Batch {
    fn push(&mut self, notice: Notice, now: Instant) -> bool {
        if self
            .start
            .is_none_or(|t| now.duration_since(t) >= Duration::from_secs(1))
        {
            self.start = Some(now);
            self.count = 0;
        }
        if self.count >= 8 || self.pending.len() >= 8 {
            return false;
        }
        self.count += 1;
        self.pending.push(notice);
        true
    }
}
#[derive(Default)]
pub(crate) struct Inbox {
    ready: AtomicBool,
    batch: Mutex<Batch>,
}
impl Inbox {
    pub fn push(&self, notice: Notice) {
        if self.batch.lock().unwrap().push(notice, Instant::now()) {
            self.ready.store(true, Ordering::Release);
        }
    }
    pub fn take(&self) -> Vec<Notice> {
        if !self.ready.swap(false, Ordering::AcqRel) {
            return vec![];
        }
        std::mem::take(&mut self.batch.lock().unwrap().pending)
    }
}

#[test]
fn cap_survives_a_drain_and_pending_messages_stay_bounded() {
    let mut batch = Batch::default();
    let now = Instant::now();
    let n = Notice::new(b"", b"probe").unwrap();
    for _ in 0..8 {
        assert!(batch.push(n.clone(), now));
    }
    assert!(!batch.push(n.clone(), now + Duration::from_secs(1)));
    batch.pending.clear();
    for _ in 0..8 {
        assert!(batch.push(n.clone(), now + Duration::from_secs(1)));
    }
    batch.pending.clear();
    assert!(!batch.push(n.clone(), now + Duration::from_millis(1999)));
    assert!(batch.push(n, now + Duration::from_secs(2)));
}

#[test]
fn osc_forms_keep_semicolons_and_discard_empty_and_progress() {
    assert_eq!(Notice::parse(&[b"9", b"a", b"b"]).unwrap().body, "a;b");
    assert!(Notice::parse(&[b"9", b"4", b"1", b"42"]).is_none());
    assert!(Notice::parse(&[b"777", b"other", b"x", b"y"]).is_none());
    assert!(Notice::parse(&[b"777", b"notify", b"", b" "]).is_none());
    let n = Notice::parse(&[b"777", b"notify", "编译".as_bytes(), b"done", b"2"]).unwrap();
    assert_eq!(n.title, "编译");
    assert_eq!(n.body, "done;2");
}

#[test]
fn split_osc_and_unicode_arrive_once_per_mirrored_terminal() {
    let (p, _wire) = TerminalPane::fixture_focus();
    let other = p.mirror();
    // A snapshot rebuild has no side effects.
    p.fixture_output(b"\x1b]9;history\x07");
    assert!(p.notices.take().is_empty());
    p.inner.lock().unwrap().processor.inbox = Some(p.notices.clone());
    let output = "before\x1b]777;notify;编译;完成;2\x1b\\after\x1b]9;ready\x07";
    for b in output.as_bytes() {
        p.fixture_output(&[*b]);
    }
    let received = other.notices.take();
    assert_eq!(received.len(), 2);
    assert_eq!(received[0].title, "编译");
    assert_eq!(received[0].body, "完成;2");
    assert_eq!(received[1].body, "ready");
    assert!(p.notices.take().is_empty());
    assert_eq!(p.search("beforeafter").total(), 1);
    p.reset_terminal();
    p.fixture_output(b"\x1b]9;after reset\x07");
    assert_eq!(p.notices.take()[0].body, "after reset");
}

#[test]
fn rejects_invalid_server_payloads_and_limits_title_and_body() {
    let mut event = fugue_protocol::ServerEvent {
        seq: 1,
        event: "terminal.notification".into(),
        session_id: None,
        window_id: None,
        block_id: Some("block:x".into()),
        payload: serde_json::json!({"body":false}),
    };
    assert!(Notice::from_event(&event).is_none());
    event.payload = serde_json::json!({"title":"a".repeat(300),"body":"中".repeat(4000)});
    let n = Notice::from_event(&event).unwrap();
    assert_eq!(n.title.len(), 256);
    assert_eq!(n.body.chars().count(), 2048);
}
