//! Codex's and TRAE's rollout logs as a to-do source: an incremental tail of the thread's
//! rollout (`sessions/YYYY/MM/DD/rollout-…-<thread id>.jsonl`) that folds its `update_plan` calls
//! (see `todos`). The server finds the rollout (the thread lock the process holds open, else
//! the title) and hands its path to [`CodexPlanTail::poll`] about once a second.
//!
//! The plan stands for the whole thread (Codex and TRAE show and remind the model of it on later
//! turns), so the tail reads the whole rollout when it attaches, up to
//! [`ROLLOUT_SCAN_BYTES`] back, but parses only lines that name the plan tool.

use crate::todos::{TodoFold, TodoSnapshot};
use serde_json::Value;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

/// At most this much of a rollout's end is read when the tail attaches.
pub const ROLLOUT_SCAN_BYTES: u64 = 64 * 1024 * 1024;
/// A line longer than this is skipped (a plan call is small; long lines are tool outputs).
const MAX_LINE_BYTES: usize = 8 * 1024 * 1024;
const MARKERS: [&str; 2] = ["update_plan", "plan_update"];

/// Reads complete lines appended to one file, from where it left off.
#[derive(Debug, Default)]
pub struct LineTail {
    path: Option<PathBuf>,
    file_id: Option<(u64, u64)>,
    offset: u64,
    partial: Vec<u8>,
    skipping_long_line: bool,
}

impl LineTail {
    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    /// Starts on `path` (or none). The next [`read`](Self::read) reads its last `window` bytes.
    pub fn attach(&mut self, path: Option<PathBuf>) {
        *self = Self {
            path,
            ..Self::default()
        };
    }

    /// Hands every complete line appended since the last call to `line`. The first call after
    /// [`attach`](Self::attach), a replaced or truncated file, or a burst over `window` reads only
    /// the last `window` bytes. A replaced or truncated file: nothing is read and it returns true;
    /// the next call reads it from its start (up to `window`).
    pub fn read(&mut self, window: u64, mut line: impl FnMut(&str)) -> bool {
        let Some(path) = self.path.clone() else {
            return false;
        };
        let Ok(mut file) = File::open(&path) else {
            return false;
        };
        let Ok(meta) = file.metadata() else {
            return false;
        };
        let id = file_identity(&meta);
        let len = meta.len();
        if self.file_id.is_some() && (self.file_id != Some(id) || len < self.offset) {
            // Replaced or truncated: the caller forgets what it read, then reads again.
            self.file_id = None;
            self.offset = 0;
            self.partial.clear();
            self.skipping_long_line = false;
            return true;
        }
        self.file_id = Some(id);
        if len == self.offset {
            return false;
        }
        let mut start = self.offset;
        if len - start > window {
            start = len - window;
            self.partial.clear();
            self.skipping_long_line = true;
        }
        if file.seek(SeekFrom::Start(start)).is_err() {
            return false;
        }
        let mut bytes = Vec::with_capacity((len - start) as usize);
        if file.take(len - start).read_to_end(&mut bytes).is_err() {
            return false;
        }
        self.offset = start + bytes.len() as u64;
        let mut rest = &bytes[..];
        while let Some(nl) = rest.iter().position(|b| *b == b'\n') {
            let (head, tail) = rest.split_at(nl);
            rest = &tail[1..];
            if self.skipping_long_line {
                self.skipping_long_line = false;
                self.partial.clear();
                continue;
            }
            let whole: &[u8] = if self.partial.is_empty() {
                head
            } else {
                self.partial.extend_from_slice(head);
                &self.partial
            };
            if let Ok(text) = std::str::from_utf8(whole) {
                line(text);
            }
            self.partial.clear();
        }
        if !self.skipping_long_line {
            if self.partial.len() + rest.len() > MAX_LINE_BYTES {
                self.partial.clear();
                self.skipping_long_line = true;
            } else {
                self.partial.extend_from_slice(rest);
            }
        }
        false
    }
}

/// The plan of the Codex/TRAE thread whose rollout it reads.
#[derive(Debug, Default)]
pub struct CodexPlanTail {
    tail: LineTail,
    fold: TodoFold,
    sent: Option<(String, u64)>,
    /// The async question (`codex_ask`) the rollout leaves unanswered, read in the same pass.
    asks: crate::codex_ask::AskFold,
}

impl CodexPlanTail {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn path(&self) -> Option<&Path> {
        self.tail.path()
    }

    /// Follows `rollout` (another one starts a new list) and reads what was appended.
    pub fn poll(&mut self, rollout: Option<PathBuf>) {
        if rollout.as_deref() != self.tail.path() {
            self.tail.attach(rollout);
            self.fold.clear();
            self.asks = Default::default();
        }
        let (fold, asks) = (&mut self.fold, &mut self.asks);
        let restarted = self.tail.read(ROLLOUT_SCAN_BYTES, |line| {
            feed_rollout_line(fold, line);
            feed_ask_line(asks, line);
        });
        if restarted {
            self.fold.clear();
            self.asks = Default::default();
            let (fold, asks) = (&mut self.fold, &mut self.asks);
            self.tail.read(ROLLOUT_SCAN_BYTES, |line| {
                feed_rollout_line(fold, line);
                feed_ask_line(asks, line);
            });
        }
    }

    /// The rollout's unanswered async question.
    pub fn async_question(&self) -> Option<&crate::codex_ask::Outstanding> {
        self.asks.outstanding.as_ref()
    }


    pub fn snapshot(&self) -> Option<&TodoSnapshot> {
        self.fold.snapshot()
    }

    /// The plan when it changed since the last call (or the rollout did): `(session, plan)`.
    pub fn todos_update(&mut self) -> Option<(String, Option<TodoSnapshot>)> {
        let session = self.tail.path()?.to_string_lossy().into_owned();
        let key = (session.clone(), self.fold.generation());
        if self.sent.as_ref() == Some(&key) {
            return None;
        }
        self.sent = Some(key);
        Some((session, self.fold.snapshot().cloned()))
    }
}

/// One rollout line into the fold, parsed only when it names the plan tool.
pub fn feed_rollout_line(fold: &mut TodoFold, line: &str) {
    if !MARKERS.iter().any(|m| line.contains(m)) {
        return;
    }
    if let Ok(record) = serde_json::from_str::<Value>(line) {
        fold.feed_codex(&record);
    }
}

/// One rollout line into the async-question fold, parsed only when it can matter (the asking
/// tool's call, a user message).
pub fn feed_ask_line(asks: &mut crate::codex_ask::AskFold, line: &str) {
    if !(line.contains(crate::codex_ask::ASK_TOOL) || line.contains("UserMessage") || line.contains("\"user_message\"")) {
        return;
    }
    if let Ok(record) = serde_json::from_str::<Value>(line) {
        asks.rollout_record(&record);
    }
}

#[cfg(unix)]
fn file_identity(meta: &std::fs::Metadata) -> (u64, u64) {
    use std::os::unix::fs::MetadataExt;
    (meta.dev(), meta.ino())
}

#[cfg(not(unix))]
fn file_identity(meta: &std::fs::Metadata) -> (u64, u64) {
    let created = meta
        .created()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    (0, created)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::TodoStatus;
    use serde_json::json;
    use std::io::Write;

    fn plan(steps: &[(&str, &str)]) -> String {
        let args = json!({"plan": steps.iter().map(|(s, st)| json!({"step": s, "status": st})).collect::<Vec<_>>()});
        json!({"timestamp": "2026-12-09T03:00:00.000Z", "type": "response_item",
               "payload": {"type": "function_call", "name": "update_plan",
                           "arguments": args.to_string(), "call_id": "call_1"}})
        .to_string()
    }

    fn append(path: &Path, text: &str) {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        f.write_all(text.as_bytes()).unwrap();
    }

    #[test]
    fn the_tail_reads_the_whole_rollout_then_appends_and_restarts_on_replace() {
        let dir = std::env::temp_dir().join(format!(
            "fugue-agents-codex-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rollout-2026-12-09T03-00-00-x.jsonl");
        append(
            &path,
            &format!(
                "{}\n{}\n",
                json!({"type": "session_meta", "payload": {"id": "x"}}),
                plan(&[("One", "in_progress"), ("Two", "pending")])
            ),
        );
        // Bulk after the plan does not hide it.
        let filler = json!({"type": "response_item", "payload": {"type": "message", "content": "x".repeat(4096)}}).to_string();
        for _ in 0..64 {
            append(&path, &format!("{filler}\n"));
        }
        let mut tail = CodexPlanTail::new();
        tail.poll(Some(path.clone()));
        assert_eq!(tail.snapshot().unwrap().items.len(), 2);
        assert!(tail.todos_update().is_some());
        assert!(tail.todos_update().is_none());

        // Half a line, then the rest.
        let line = plan(&[("One", "completed"), ("Two", "in_progress")]);
        let (a, b) = line.split_at(20);
        append(&path, a);
        tail.poll(Some(path.clone()));
        assert_eq!(
            tail.snapshot().unwrap().items[0].status,
            TodoStatus::InProgress
        );
        append(&path, &format!("{b}\n"));
        tail.poll(Some(path.clone()));
        assert_eq!(
            tail.snapshot().unwrap().items[0].status,
            TodoStatus::Completed
        );

        // Rewritten from scratch (shorter): what it holds now.
        std::fs::write(&path, format!("{}\n", plan(&[("Only", "pending")]))).unwrap();
        tail.poll(Some(path.clone()));
        let snap = tail.snapshot().unwrap();
        assert_eq!(snap.items.len(), 1);
        assert_eq!(snap.items[0].text, "Only");

        // Another thread's rollout: a new list (none yet).
        tail.poll(Some(dir.join("other.jsonl")));
        assert!(tail.snapshot().is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The tail follows Codex's async questions too: asked, then answered by the user's reply.
    #[test]
    fn the_tail_follows_an_async_question_until_its_reply() {
        let dir = std::env::temp_dir().join(format!("fugue-agents-codex-ask-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rollout-2026-12-19T10-00-00-y.jsonl");
        let ask = json!({"type": "response_item", "payload": {"type": "function_call", "name": "request_user_input_async", "call_id": "call_q",
            "arguments": json!({"questions": [{"title": "Rebase or merge?", "options": ["Rebase", "Merge"]}]}).to_string()}});
        append(&path, &format!("{ask}\n{}\n", plan(&[("One", "in_progress")])));
        let mut tail = CodexPlanTail::new();
        tail.poll(Some(path.clone()));
        assert_eq!(tail.async_question().map(|q| q.message()), Some("Rebase or merge?".into()));
        let reply = crate::codex_ask::reply_text("call_q", &[(0, "Rebase or merge?", "Rebase")]);
        let user = json!({"type": "event_msg", "payload": {"type": "item_completed", "item": {"type": "UserMessage", "id": "u1", "content": [{"type": "text", "text": reply}]}}});
        append(&path, &format!("{user}\n"));
        tail.poll(Some(path.clone()));
        assert!(tail.async_question().is_none());
        assert_eq!(tail.snapshot().unwrap().items.len(), 1, "the plan is still read");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
