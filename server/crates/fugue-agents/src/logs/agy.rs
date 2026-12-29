//! Antigravity's (`agy`) transcripts as a to-do source: an incremental tail of the conversation's
//! transcript that folds its `update_steps` calls (see `todos`). The server finds the
//! conversation by the presence lock the process holds open (`presence/<id>.lock`, as for its
//! title) and hands its folder (`<dataDir>/brain/<id>`) to [`AgyStepsTail::poll`] about once a
//! second.
//!
//! The transcript is `.system_generated/logs/transcript_full.jsonl`, else its compact sibling
//! `transcript.jsonl` (which cuts long strings, so a long step list can be cut there;
//! [`transcript_in`]). A
//! new conversation has neither until its first prompt: the tail waits for one. The list stands
//! for the whole conversation, so the tail reads the whole transcript when it attaches, up to
//! [`TRANSCRIPT_SCAN_BYTES`] back, but parses only lines that name the tool.

use crate::logs::codex::LineTail;
use crate::todos::{TodoFold, TodoSnapshot};
use serde_json::Value;
use std::path::{Path, PathBuf};

/// At most this much of a transcript's end is read when the tail attaches.
pub const TRANSCRIPT_SCAN_BYTES: u64 = 64 * 1024 * 1024;
const MARKER: &str = "update_steps";

/// The folder of conversation `id` under agy's data directory (`~/.gemini/antigravity-cli`).
pub fn conversation_dir(data_dir: &Path, id: &str) -> PathBuf {
    data_dir.join("brain").join(id)
}

/// agy's full transcript of a conversation: every record whole, tool arguments as the model gave
/// them (strings, numbers, lists, objects).
pub const FULL_TRANSCRIPT: &str = "transcript_full.jsonl";
/// Its compact sibling: the same records in the same order, but every string longer than about
/// 4 KB cut to its head and tail around a `<truncated N bytes>` marker (replies, thoughts, tool
/// output and arguments alike), and every tool argument JSON-encoded into a string.
pub const COMPACT_TRANSCRIPT: &str = "transcript.jsonl";

/// Which of the two sibling transcripts in a conversation's `.system_generated/logs` folder is
/// read: the full one, else the compact one (an agy that writes no full one), else (neither exists
/// yet) the full one's path. Every reader of agy's transcripts in the server goes by this rule, as
/// Fugue Agents does by `antigravityLogURL` (`DeckLocalTrackAReader.swift`).
///
/// agy creates the compact one first, the full one a moment later (under a second apart in every
/// conversation checked): a conversation's first record can be read from the compact one before
/// the full one exists. That record starts both files, so it has the same id in either.
pub fn transcript_in(logs: &Path) -> PathBuf {
    let full = logs.join(FULL_TRANSCRIPT);
    if full.is_file() {
        return full;
    }
    let compact = logs.join(COMPACT_TRANSCRIPT);
    if compact.is_file() {
        return compact;
    }
    full
}

/// Whether `path` is agy's full transcript, whose tool arguments are plain JSON values rather than
/// JSON-encoded strings (see [`COMPACT_TRANSCRIPT`]).
pub fn is_full_transcript(path: &Path) -> bool {
    path.file_name().is_some_and(|n| n == FULL_TRANSCRIPT)
}

/// The transcript the tail reads for a conversation folder ([`transcript_in`] its logs folder).
pub fn transcript_path(conversation: &Path) -> PathBuf {
    transcript_in(&conversation.join(".system_generated").join("logs"))
}

/// Where the conversation's current answer began, from the transcript's records.
///
/// agy's own state stays `working` across answers while a scheduled or background command goes on,
/// so the phase does not tell them apart. The records do: a `PLANNER_RESPONSE` that calls no tool
/// ends an answer, and the next prompt or system message begins another.
#[derive(Debug, Default)]
pub struct AnswerFold {
    since_ms: Option<i64>,
    end: AnswerEnd,
}

#[derive(Debug, Default, Clone, Copy, PartialEq)]
enum AnswerEnd {
    /// An answer goes on (or none was seen).
    #[default]
    None,
    /// A model request failed: agy may try it again, and a prompt begins another answer.
    Failed,
    /// Just over, at this time.
    Over(i64),
    /// Over for a whole poll: agy's state did not leave `working` at the end of the answer.
    Settled,
}

impl AnswerFold {
    fn feed(&mut self, line: &str) {
        // In a record's raw line a quote inside a string is escaped, so these match keys only.
        if line.contains("\"type\":\"PLANNER_RESPONSE\"") {
            if line.contains("\"tool_calls\":[") {
                self.end = AnswerEnd::None;
            } else if line.contains("\"status\":\"ERROR\"") {
                self.end = AnswerEnd::Failed;
            } else if let Some(at) = created_at_ms(line) {
                self.end = AnswerEnd::Over(at);
            }
            return;
        }
        let prompt = line.contains("\"type\":\"USER_INPUT\"");
        let begins = match self.end {
            AnswerEnd::None => prompt && self.since_ms.is_none(),
            AnswerEnd::Failed => prompt,
            AnswerEnd::Over(_) | AnswerEnd::Settled => prompt || line.contains("\"type\":\"SYSTEM_MESSAGE\""),
        };
        if begins {
            if let Some(at) = created_at_ms(line) {
                self.since_ms = Some(at);
                self.end = AnswerEnd::None;
            }
        }
    }

    /// Called before each poll. An answer's end counts one poll later: normally agy's state says
    /// `done` by then, and the time does not start again just before it goes away.
    fn settle(&mut self) {
        if let AnswerEnd::Over(at) = self.end {
            self.since_ms = Some(at);
            self.end = AnswerEnd::Settled;
        }
    }
}

fn created_at_ms(line: &str) -> Option<i64> {
    let record: Value = serde_json::from_str(line).ok()?;
    let at = chrono::DateTime::parse_from_rfc3339(record.get("created_at")?.as_str()?).ok()?;
    Some(at.timestamp_millis())
}

/// The step list of the Antigravity conversation whose transcript it reads, and when its current
/// answer began.
#[derive(Debug, Default)]
pub struct AgyStepsTail {
    conversation: Option<PathBuf>,
    tail: LineTail,
    fold: TodoFold,
    answer: AnswerFold,
    sent: Option<(String, u64)>,
}

impl AgyStepsTail {
    pub fn new() -> Self {
        Self::default()
    }

    /// The conversation folder it follows.
    pub fn conversation(&self) -> Option<&Path> {
        self.conversation.as_deref()
    }

    /// The transcript it reads.
    pub fn path(&self) -> Option<&Path> {
        self.tail.path()
    }

    /// Follows `conversation` (another one starts a new list) and reads what was appended to its
    /// transcript.
    pub fn poll(&mut self, conversation: Option<PathBuf>) {
        if conversation != self.conversation {
            self.conversation = conversation;
            self.tail.attach(None);
            self.fold.clear();
            self.answer = AnswerFold::default();
        }
        let Some(dir) = self.conversation.as_deref() else {
            return;
        };
        // The same conversation's other transcript (the full one appeared): read it from the
        // start, as the same session.
        let path = transcript_path(dir);
        if self.tail.path() != Some(path.as_path()) {
            self.tail.attach(Some(path));
            self.fold.clear();
            self.answer = AnswerFold::default();
        }
        self.answer.settle();
        let (fold, answer) = (&mut self.fold, &mut self.answer);
        let restarted = self.tail.read(TRANSCRIPT_SCAN_BYTES, |line| {
            feed_transcript_line(fold, line);
            answer.feed(line);
        });
        if restarted {
            self.fold.clear();
            self.answer = AnswerFold::default();
            let (fold, answer) = (&mut self.fold, &mut self.answer);
            self.tail.read(TRANSCRIPT_SCAN_BYTES, |line| {
                feed_transcript_line(fold, line);
                answer.feed(line);
            });
        }
    }

    pub fn snapshot(&self) -> Option<&TodoSnapshot> {
        self.fold.snapshot()
    }

    /// When the current answer began, or when the last one ended if none has begun since.
    pub fn answer_since_ms(&self) -> Option<i64> {
        self.answer.since_ms
    }

    /// The list when it changed since the last call (or the conversation did): `(session,
    /// list)`, the session being the conversation folder.
    pub fn todos_update(&mut self) -> Option<(String, Option<TodoSnapshot>)> {
        let session = self.conversation.as_ref()?.to_string_lossy().into_owned();
        let key = (session.clone(), self.fold.generation());
        if self.sent.as_ref() == Some(&key) {
            return None;
        }
        self.sent = Some(key);
        Some((session, self.fold.snapshot().cloned()))
    }
}

/// One transcript line into the fold, parsed only when it names the step tool.
pub fn feed_transcript_line(fold: &mut TodoFold, line: &str) {
    if !line.contains(MARKER) {
        return;
    }
    if let Ok(record) = serde_json::from_str::<Value>(line) {
        fold.feed_agy(&record);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::{TodoSource, TodoStatus};
    use serde_json::json;
    use std::io::Write;

    fn steps_call(steps: Value) -> String {
        json!({"step_index": 7, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
               "tool_calls": [{"name": "run_command", "args": {"CommandLine": "true"}},
                              {"name": "update_steps", "args": {"steps": steps}}]})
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
    fn the_answer_begins_at_the_first_record_after_the_last_one_ended() {
        let record = |kind: &str, status: &str, second: i64, tools: bool| {
            let at = chrono::DateTime::from_timestamp(second, 0).unwrap();
            let mut r = json!({"source": "MODEL", "type": kind, "status": status,
                "created_at": at.to_rfc3339(), "content": "says \"type\":\"USER_INPUT\""});
            if tools {
                r["tool_calls"] = json!([{"name": "run_command", "args": {}}]);
            }
            r.to_string()
        };
        let mut a = AnswerFold::default();
        a.feed(&record("USER_INPUT", "DONE", 10, false));
        a.feed(&record("PLANNER_RESPONSE", "DONE", 12, true));
        a.feed(&record("GENERIC", "DONE", 13, false));
        // A message added while it works, and a request that failed and was tried again.
        a.feed(&record("USER_INPUT", "DONE", 20, false));
        a.feed(&record("PLANNER_RESPONSE", "ERROR", 21, false));
        a.feed(&record("ERROR_MESSAGE", "DONE", 22, false));
        a.settle();
        a.feed(&record("PLANNER_RESPONSE", "DONE", 23, true));
        assert_eq!(a.since_ms, Some(10_000), "one answer");
        a.feed(&record("PLANNER_RESPONSE", "DONE", 30, false));
        assert_eq!(a.since_ms, Some(10_000), "agy's state may still say done");
        a.settle();
        assert_eq!(a.since_ms, Some(30_000), "over, and agy still says working");
        a.settle();
        a.feed(&record("CHECKPOINT", "DONE", 40, false));
        assert_eq!(a.since_ms, Some(30_000));
        // A scheduled command's result begins the next answer.
        a.feed(&record("SYSTEM_MESSAGE", "DONE", 50, false));
        a.feed(&record("PLANNER_RESPONSE", "DONE", 51, true));
        a.feed(&record("SYSTEM_MESSAGE", "DONE", 52, false));
        assert_eq!(a.since_ms, Some(50_000));
        // Over and begun again between two polls.
        a.feed(&record("PLANNER_RESPONSE", "DONE", 60, false));
        a.feed(&record("USER_INPUT", "DONE", 61, false));
        a.settle();
        assert_eq!(a.since_ms, Some(61_000));
        a.feed(&record("PLANNER_RESPONSE", "ERROR", 62, false));
        a.feed(&record("USER_INPUT", "DONE", 70, false));
        assert_eq!(a.since_ms, Some(70_000), "a prompt after a failure");
    }

    #[test]
    fn the_tail_waits_for_the_transcript_follows_it_and_prefers_the_full_one() {
        let data = std::env::temp_dir().join(format!(
            "fugue-agents-agy-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let conv = conversation_dir(&data, "c1");
        let logs = conv.join(".system_generated/logs");
        let mut tail = AgyStepsTail::new();

        // A new conversation: no transcript yet, no list, but the session is known.
        tail.poll(Some(conv.clone()));
        assert!(tail.snapshot().is_none());
        let (session, list) = tail.todos_update().unwrap();
        assert_eq!(session, conv.to_string_lossy());
        assert!(list.is_none());

        // The compact transcript (steps as a JSON string).
        std::fs::create_dir_all(&logs).unwrap();
        append(
            &logs.join("transcript.jsonl"),
            &format!(
                "{}\n",
                steps_call(json!(
                    "[{\"status\":\"in_progress\",\"title\":\"One\"},{\"title\":\"Two\"}]"
                ))
            ),
        );
        tail.poll(Some(conv.clone()));
        let snap = tail.snapshot().unwrap();
        assert_eq!(snap.source, TodoSource::AgySteps);
        assert_eq!(snap.items.len(), 2);
        assert_eq!(snap.items[1].status, TodoStatus::Pending);
        assert!(tail.todos_update().is_some());
        assert!(tail.todos_update().is_none(), "unchanged");

        // The full transcript appears: it is read instead, as the same session.
        append(
            &logs.join("transcript_full.jsonl"),
            &format!(
                "{}\n",
                steps_call(json!([{"status": "done", "title": "One"},
                                  {"status": "in_progress", "title": "Two"}]))
            ),
        );
        tail.poll(Some(conv.clone()));
        assert!(tail.path().unwrap().ends_with("transcript_full.jsonl"));
        let snap = tail.snapshot().unwrap();
        assert_eq!(snap.items[0].status, TodoStatus::Completed);
        let (session, _) = tail.todos_update().unwrap();
        assert_eq!(session, conv.to_string_lossy());

        // Half a line, then the rest.
        let line = steps_call(json!([{"status": "done", "title": "One"},
                                     {"status": "done", "title": "Two"}]));
        let (a, b) = line.split_at(40);
        append(&logs.join("transcript_full.jsonl"), a);
        tail.poll(Some(conv.clone()));
        assert_eq!(
            tail.snapshot().unwrap().items[1].status,
            TodoStatus::InProgress
        );
        append(&logs.join("transcript_full.jsonl"), &format!("{b}\n"));
        tail.poll(Some(conv.clone()));
        assert_eq!(
            tail.snapshot().unwrap().items[1].status,
            TodoStatus::Completed
        );

        // Another conversation (`/clear`): a new list, none yet.
        tail.poll(Some(conversation_dir(&data, "c2")));
        assert!(tail.snapshot().is_none());
        assert_eq!(tail.todos_update().unwrap().1, None);
        let _ = std::fs::remove_dir_all(&data);
    }
}
