//! OSC 7501 records belong to the local PTY, independent of the visible grid.
//! Server panes have their own authoritative activity and never replay these effects.
use super::{alerts::Delivery, notices::Notice, TermEventProxy, TerminalPane};
use crate::{
    notifications::{Channel, Notifications, Status},
    remote::Reports,
};
use alacritty_terminal::event::{Event, EventListener};
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
    Engine,
};
use fugue_protocol::{
    BlockActivity, BlockedDetail, BlockedKind, Phase, ProgramStatusRecord as Record,
};
use std::{
    collections::BTreeMap,
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

fn name(c: u8) -> bool {
    c.is_ascii_alphanumeric() || b"_.+-".contains(&c)
}

fn text(encoded: &str, max: usize) -> Option<String> {
    let engine = if encoded.ends_with('=') {
        STANDARD
    } else {
        STANDARD_NO_PAD
    };
    let bytes = engine.decode(encoded).ok()?;
    if bytes.len() > max {
        return None;
    }
    let mut s = String::from_utf8(bytes).ok()?;
    if s.chars().any(char::is_control) {
        return None;
    }
    s.retain(|c|!matches!(c,'\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'));
    Some(s)
}

// Match the size and name rules of the Ghostty parser used by TerminalPane.
// In particular, a malformed clear must never fall back to clearing the root.
fn parse(body: &[u8]) -> Option<Record> {
    if body.len() > 4087 {
        return None;
    }
    let mut state = "";
    let mut id = "";
    let mut title = "";
    let mut app = "";
    let mut message = "";
    let mut progress = "";
    let mut kind = "";
    for field in std::str::from_utf8(body).ok()?.split(':') {
        let Some((k, v)) = field.split_once('=') else {
            continue;
        };
        let k = k.trim_ascii();
        let v = v.trim_ascii();
        if k.len() > 16 {
            return None;
        }
        match k {
            "id" if v.len() > 128
                || v.split('/').count() > 8
                || v.split('/')
                    .any(|part| part.is_empty() || part.len() > 32 || !part.bytes().all(name)) =>
            {
                return None
            }
            "app" if v.len() > 32 => return None,
            "title" if v.len() > 256 => return None,
            "msg" if v.len() > 2732 => return None,
            _ => (),
        }
        if !v.bytes().all(|c| name(c) || b",/=".contains(&c)) {
            continue;
        }
        match k {
            "state" => state = v,
            "id" => id = v,
            "app" => app = v,
            "progress" => progress = v,
            "kind" => kind = v,
            "msg" => message = v,
            "title" => title = v,
            _ => (),
        }
    }
    let state = match state {
        "idle" => 0,
        "working" => 1,
        "done" => 2,
        "blocked" => 3,
        "error" => 4,
        "clear" => 5,
        _ => return None,
    };
    let kind = match (state, kind) {
        (3, "permission") => 1,
        (3, "question") => 2,
        (3, "auth") => 3,
        _ => 0,
    };
    let progress = if matches!(state, 1 | 3) && progress.bytes().all(|c| c.is_ascii_digit()) {
        progress
            .parse::<i32>()
            .ok()
            .filter(|n| *n <= 100)
            .unwrap_or(-1)
    } else {
        -1
    };
    Some(Record {
        id: id.into(),
        state,
        kind,
        progress,
        app: if app.bytes().all(name) {
            app.into()
        } else {
            String::new()
        },
        message: text(message, 2048)?,
        title: text(title, 192)?,
        seen: false,
        updated_at_ms: 0,
    })
}

pub(crate) fn phase(state: i32) -> Option<Phase> {
    Some(match state {
        0 => Phase::Idle,
        1 => Phase::Working,
        2 => Phase::Done,
        3 => Phase::Blocked,
        4 => Phase::Error,
        _ => return None,
    })
}
pub(crate) fn priority(r: &Record) -> i32 {
    match r.state {
        3 => 0,
        4 => 1,
        2 => 2,
        1 => 3,
        _ => 4,
    }
}

// CloseConfirmation.swift checks *all* records for active work, even if
// an error or a completed task has priority in the tab's summary.
pub(crate) fn close_phase<'a>(
    records: impl Iterator<Item = &'a Record>,
    prefs: &Notifications,
) -> Option<Phase> {
    let mut working = false;
    let mut unread = None;
    for r in records {
        match phase(r.state) {
            Some(Phase::Blocked) => return Some(Phase::Blocked),
            Some(Phase::Working) => working = true,
            Some(p @ (Phase::Error | Phase::Done)) if !r.seen && prefs.shows(p, Channel::Tabs) => {
                if unread.is_none_or(|old| priority(r) < priority(old)) {
                    unread = Some(r);
                }
            }
            _ => {}
        }
    }
    if working {
        Some(Phase::Working)
    } else {
        unread.filter(|r| r.state == 2).map(|_| Phase::Done)
    }
}

struct Entry {
    raw: Record,
    order: u64,
    // Unarmed reports wait for the UI's mute and policy check.
    changed_at: Option<Instant>,
    due: Option<Instant>,
}

#[derive(Default)]
struct Book {
    entries: BTreeMap<String, Entry>,
    order: u64,
    working_since: Option<Instant>,
    changed: bool,
}
impl Book {
    fn put(&mut self, mut raw: Record, now: Instant, ms: i64, restored: &AtomicBool) {
        let id = raw.id.clone();
        self.changed = true;
        if raw.state == 5 {
            let prefix = format!("{id}/");
            self.entries
                .retain(|key, _| !id.is_empty() && key != &id && !key.starts_with(&prefix));
        } else {
            if raw.state == 2 && restored.load(Ordering::Relaxed) {
                if self
                    .working_since
                    .is_some_and(|t| now.duration_since(t) >= Duration::from_secs(2))
                {
                    restored.store(false, Ordering::Relaxed);
                } else {
                    raw.state = 0;
                    raw.kind = 0;
                    raw.progress = -1;
                    raw.message.clear();
                }
            }
            if self.entries.len() >= 256 && !self.entries.contains_key(&id) {
                let oldest = self
                    .entries
                    .values()
                    .min_by_key(|e| e.order)
                    .unwrap()
                    .raw
                    .id
                    .clone();
                self.entries.remove(&oldest);
            }
            self.order += 1;
            raw.updated_at_ms = ms;
            let mut changed_at = (raw.state != 0).then_some(now);
            let mut due = None;
            if let Some(old) = self.entries.get(&id).filter(|r| r.raw.state == raw.state) {
                raw.updated_at_ms = old.raw.updated_at_ms;
                raw.seen = old.raw.seen;
                changed_at = old.changed_at;
                due = old.due;
            }
            self.entries.insert(
                id,
                Entry {
                    raw,
                    order: self.order,
                    changed_at,
                    due,
                },
            );
        }
        if restored.load(Ordering::Relaxed) && self.entries.values().any(|e| e.raw.state == 1) {
            self.working_since.get_or_insert(now);
        } else {
            self.working_since = None
        }
    }
    fn resolved(&self, entry: &Entry) -> Record {
        let mut r = entry.raw.clone();
        let mut id = r.id.as_str();
        while r.app.is_empty() && !id.is_empty() {
            id = id.rsplit_once('/').map_or("", |(parent, _)| parent);
            if let Some(parent) = self.entries.get(id) {
                r.app.clone_from(&parent.raw.app);
            }
        }
        r
    }
    fn snapshot(&self) -> Reports {
        self.entries
            .iter()
            .map(|(id, entry)| (id.clone(), self.resolved(entry)))
            .collect()
    }
    fn tick(
        &mut self,
        now: Instant,
        restored: bool,
        muted: bool,
        prefs: &Notifications,
    ) -> (Vec<Delivery>, bool) {
        let mut ready = Vec::new();
        let mut pending = false;
        for (id, entry) in &mut self.entries {
            let phase = phase(entry.raw.state).unwrap();
            if let Some(t) = entry.changed_at.take() {
                if !muted && prefs.enabled(phase) {
                    entry.due = Some(t + super::alerts::delay(restored));
                }
            }
            if let Some(deadline) = entry.due {
                if deadline > now {
                    pending = true;
                    continue;
                }
                entry.due = None;
                if !muted && prefs.enabled(phase) {
                    ready.push(id.clone());
                }
            }
        }
        let mut out = Vec::new();
        for id in ready {
            let r = self.resolved(&self.entries[&id]);
            let p = phase(r.state).unwrap();
            let tone = prefs
                .shows(p, Channel::Sound)
                .then(|| prefs.policy(Status::from_phase(p).unwrap()).tone);
            let notice = if prefs.shows(p, Channel::Notifications) {
                let label = if r.title.is_empty() { &r.app } else { &r.title };
                let body = if r.message.is_empty() {
                    ["Idle", "Running", "Done", "Waiting for you", "Failed"][r.state as usize]
                } else {
                    &r.message
                };
                Notice::new(label.as_bytes(), body.as_bytes())
            } else {
                None
            };
            if notice.is_some() || tone.is_some() {
                out.push(Delivery { notice, tone })
            }
        }
        (out, pending)
    }
}

pub(crate) struct Local {
    book: Mutex<Book>,
    active: AtomicBool,
    reply: TermEventProxy,
    alerts: std::sync::Arc<super::alerts::Alerts>,
}
impl Local {
    pub(super) fn new(
        reply: TermEventProxy,
        alerts: std::sync::Arc<super::alerts::Alerts>,
    ) -> Self {
        Self {
            book: Default::default(),
            active: AtomicBool::new(false),
            reply,
            alerts,
        }
    }
    pub(super) fn report(&self, body: &[u8], bel: bool) {
        if body == b"?" {
            let end = if bel { "\x07" } else { "\x1b\\" };
            self.reply.send_event(Event::PtyWrite(format!("\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth{end}")));
            return;
        }
        let Some(raw) = parse(body) else { return };
        let ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64;
        let mut book = self.book.lock().unwrap();
        book.put(raw, Instant::now(), ms, &self.alerts.restored);
        self.active.store(true, Ordering::Release);
    }
    fn edit(&self, mut keep: impl FnMut(&mut Record) -> bool) {
        let mut book = self.book.lock().unwrap();
        if book.entries.is_empty() {
            return;
        }
        book.entries.retain(|_, e| keep(&mut e.raw));
        if !book.entries.values().any(|e| e.raw.state == 1) {
            book.working_since = None
        }
        book.changed = true;
        self.active.store(true, Ordering::Release);
    }
    pub fn mark_seen(&self) {
        self.edit(|r| {
            if matches!(r.state, 2..=4) {
                r.seen = true
            }
            true
        });
    }
    pub fn acknowledge(&self) {
        self.edit(|r| {
            r.seen = true;
            !matches!(r.state, 2 | 4)
        });
    }
    pub(super) fn prompt(&self) {
        self.edit(|r| matches!(r.state, 2 | 4));
    }
    pub(super) fn reset(&self) {
        self.edit(|_| false);
    }
    pub fn active(&self) -> bool {
        self.active.load(Ordering::Acquire)
    }
    pub(crate) fn close_phase(&self, prefs: &Notifications) -> Option<Phase> {
        // A report or a mark-seen may have arrived since the last UI tick.
        // Read the live records without consuming pending notifications.
        let book = self.book.lock().unwrap();
        close_phase(book.entries.values().map(|e| &e.raw), prefs)
    }
    pub fn drain(
        &self,
        pane: &TerminalPane,
        now: Instant,
        muted: bool,
        prefs: &Notifications,
    ) -> Vec<Delivery> {
        let Ok(mut book) = self.book.try_lock() else {
            return Vec::new();
        };
        let (out, waiting) = book.tick(
            now,
            self.alerts.restored.load(Ordering::Relaxed),
            muted,
            prefs,
        );
        self.active.store(waiting, Ordering::Release);
        if std::mem::take(&mut book.changed) {
            let reports = book.snapshot();
            drop(book);
            let activity = reports.values().min_by_key(|r| priority(r)).map(summary);
            *pane.reports.lock().unwrap() = Some(reports);
            *pane.activity.lock().unwrap() = activity;
            pane.dirty_rev.fetch_add(1, Ordering::Relaxed);
        }
        out
    }
}
pub(crate) fn summary(r: &Record) -> BlockActivity {
    let mut a = BlockActivity::idle(r.updated_at_ms);
    a.phase = phase(r.state).unwrap();
    a.seen = r.seen;
    if !r.app.is_empty() {
        a.agent = Some(fugue_protocol::AgentId::Other(r.app.clone()))
    }
    if a.phase == Phase::Blocked {
        a.blocked = Some(BlockedDetail {
            kind: match r.kind {
                1 => BlockedKind::Permission,
                2 => BlockedKind::Question,
                3 => BlockedKind::Auth,
                _ => BlockedKind::Other,
            },
            message: r.message.clone(),
            detail: None,
        });
    }
    if a.phase == Phase::Error {
        a.error = Some(r.message.clone())
    }
    a
}

#[cfg(test)]
mod tests {
    use super::*;
    fn rec(s: &str) -> Record {
        parse(s.as_bytes()).unwrap()
    }
    #[test]
    fn validates_all_ids_and_bounds_before_applying_a_clear() {
        for invalid in [
            "state=clear:id=",
            "state=clear:id=foo//bar",
            "state=clear:id=/",
            "state=clear:id=../a?:id=valid",
            "state=clear:id=a/b/c/d/e/f/g/h/i",
            "state=clear:id=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "state=unknown",
            "app=codex",
            "state=done:msg=AA==",
            "state=idle:msg=/w==",
            "state=idle:msg=a",
            "state=idle:longerthan16bytes=1",
        ] {
            assert!(parse(invalid.as_bytes()).is_none(), "{invalid}");
        }
        assert!(
            parse(format!("state=done:msg={}", STANDARD.encode(vec![b'x'; 2049])).as_bytes())
                .is_none()
        );
        assert!(
            parse(format!("state=done:title={}", STANDARD.encode(vec![b'x'; 193])).as_bytes())
                .is_none()
        );
        assert!(parse(format!("state=done:{}", "x".repeat(4080)).as_bytes()).is_none());
        assert!(parse(format!("state=done:app={}:app=ok", "x".repeat(33)).as_bytes()).is_none());
        assert_eq!(
            rec("state=working:future=x:oops:state=blocked:kind=auth").kind,
            3
        );
    }
    #[test]
    fn unicode_percentage_and_kind_are_state_specific() {
        let r = rec(&format!(
            "state=blocked:kind=permission:title={}:msg={}:progress=81",
            STANDARD.encode("编译"),
            STANDARD_NO_PAD.encode("确认\u{202e}操作？")
        ));
        assert_eq!(
            (r.title.as_str(), r.message.as_str()),
            ("编译", "确认操作？")
        );
        assert_eq!((r.kind, r.progress), (1, 81));
        assert_eq!(rec("state=done:progress=33:kind=permission").progress, -1);
        assert_eq!(rec("state=working:progress=101:kind=permission").kind, 0);
        assert_eq!(rec("state=working:progress=101").progress, -1);
        assert_eq!(rec("state=working:progress=00075").progress, 75);
    }
    fn put(b: &mut Book, s: &str, ms: i64) {
        b.put(rec(s), Instant::now(), ms, &AtomicBool::new(false));
    }
    #[test]
    fn closing_checks_each_task_even_when_another_record_wins_the_tab() {
        let mut b = Book::default();
        let mut prefs = Notifications::default();
        let ask = |book: &Book, prefs: &Notifications| {
            close_phase(book.entries.values().map(|e| &e.raw), prefs)
        };
        put(&mut b, "state=done:id=review", 1);
        assert_eq!(ask(&b, &prefs), Some(Phase::Done));
        put(&mut b, "state=error:id=tests", 2);
        assert_eq!(ask(&b, &prefs), None);
        prefs.toggle(Some(Status::Error), Some(Channel::Tabs));
        assert_eq!(ask(&b, &prefs), Some(Phase::Done));
        b.entries.get_mut("review").unwrap().raw.seen = true;
        assert_eq!(ask(&b, &prefs), None);
        put(&mut b, "state=working:id=build", 3);
        assert_eq!(ask(&b, &prefs), Some(Phase::Working));
        prefs.toggle(None, Some(Channel::Tabs));
        assert_eq!(ask(&b, &prefs), Some(Phase::Working));
        put(&mut b, "state=blocked:id=permission", 4);
        assert_eq!(ask(&b, &prefs), Some(Phase::Blocked));
        put(&mut b, "state=clear:id=permission", 5);
        assert_eq!(ask(&b, &prefs), Some(Phase::Working));
        put(&mut b, "state=clear:id=build", 6);
        assert_eq!(ask(&b, &prefs), None);
    }
    #[test]
    fn resolved_apps_follow_ancestry_replacement_and_subtree_removal() {
        let mut b = Book::default();
        put(&mut b, "state=working:app=root", 1);
        put(&mut b, "state=blocked:id=build/a:msg=SGk=", 2);
        put(&mut b, "state=working:id=build:app=cargo", 3);
        put(&mut b, "state=done:id=builder", 4);
        assert_eq!(b.snapshot()["build/a"].app, "cargo");
        put(&mut b, "state=working:id=build", 5);
        put(&mut b, "state=blocked:id=build/a", 6);
        let r = b.snapshot();
        assert_eq!(r["build/a"].app, "root");
        assert_eq!(r["build/a"].updated_at_ms, 2);
        assert!(r["build/a"].message.is_empty());
        put(&mut b, "state=clear:id=build", 7);
        assert_eq!(
            b.snapshot().keys().cloned().collect::<Vec<_>>(),
            ["", "builder"]
        );
        put(&mut b, "state=clear", 8);
        assert!(b.entries.is_empty());
    }
    #[test]
    fn evicts_least_recently_reported_record_at_256() {
        let mut b = Book::default();
        for i in 0..256 {
            put(&mut b, &format!("state=working:id=task{i}"), i);
        }
        put(&mut b, "state=working:id=task0", 300);
        put(&mut b, "state=done:id=extra", 301);
        assert_eq!(b.entries.len(), 256);
        assert!(b.entries.contains_key("task0") && !b.entries.contains_key("task1"));
    }
    #[test]
    fn independent_alerts_coalesce_messages_and_cancel_on_clear() {
        let mut b = Book::default();
        let prefs = Notifications::default();
        let t = Instant::now();
        let at = |n| t + Duration::from_millis(n);
        let flag = AtomicBool::new(false);
        for id in ["a", "b", "c"] {
            b.put(rec(&format!("state=error:id={id}")), t, 1, &flag);
        }
        assert!(b.tick(at(80), false, false, &prefs).0.is_empty());
        b.put(rec("state=clear:id=c"), at(100), 2, &flag);
        b.put(rec("state=error:id=b:msg=SGk"), at(190), 3, &flag);
        let (out, waiting) = b.tick(at(350), false, false, &prefs);
        assert!(!waiting);
        assert_eq!(out.len(), 2);
        assert_eq!(out[1].notice.as_ref().unwrap().body, "Hi");
        assert!(b.tick(at(700), false, false, &prefs).0.is_empty());
    }
    #[test]
    fn restore_suppresses_historical_done_until_two_seconds_of_work() {
        let mut b = Book::default();
        let flag = AtomicBool::new(true);
        let t = Instant::now();
        b.put(rec("state=done"), t, 0, &flag);
        assert_eq!(b.entries[""].raw.state, 0);
        b.put(rec("state=working"), t, 1, &flag);
        b.put(rec("state=done"), t + Duration::from_secs(2), 2, &flag);
        assert!(!flag.load(Ordering::Relaxed));
        assert_eq!(b.entries[""].raw.state, 2);
    }

    #[test]
    fn split_vt_queries_prompt_acknowledgement_and_reset() {
        use std::sync::Arc;
        let (p, _wire) = TerminalPane::fixture_focus();
        let output = Arc::new(Mutex::new(Vec::new()));
        let reply = output.clone();
        let proxy = TermEventProxy {
            title: Default::default(),
            dirty_rev: Default::default(),
            reply_tx: Arc::new(Mutex::new(Some(crate::terminal::queries::Replies::recording(move |bytes| {
                reply.lock().unwrap().extend_from_slice(bytes)
            })))),
        };
        let local = Arc::new(Local::new(proxy, p.alerts.clone()));
        p.inner.lock().unwrap().processor.local = Some(local.clone());
        for byte in b"\x1b]7501;?\x1b\\\x1b]7501;?\x07\x1b]7501;state=blocked:id=task\x1b\\\x1b]7501;state=done\x07"{
            p.fixture_output(&[*byte]);
        }
        let response = String::from_utf8(output.lock().unwrap().clone()).unwrap();
        assert_eq!(
            response
                .matches("?:states=idle,working,done,blocked,error:kinds=permission,question,auth")
                .count(),
            2
        );
        assert!(response.contains("auth\x1b\\") && response.ends_with("auth\x07"));
        let snapshot = || local.book.lock().unwrap().snapshot();
        assert_eq!(snapshot().len(), 2);
        local.mark_seen();
        assert!(snapshot().values().all(|r| r.seen));
        p.fixture_output(b"\x1b]133;A\x07");
        assert_eq!(snapshot().len(), 1);
        assert_eq!(snapshot()[""].state, 2);
        local.acknowledge();
        assert!(snapshot().is_empty());
        p.fixture_output(b"\x1b]7501;state=working\x07\x1bc");
        assert!(snapshot().is_empty());
    }
}
