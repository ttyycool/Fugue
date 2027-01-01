//! The speed (service tier) the Codex in a terminal runs on, as Fugue Agents and the Web Shell page
//! show it (`agent.status`, `deckScreen`): "priority" is Fast, "default" the standard speed.
//!
//! A Codex on the hosted app-server reports it with its thread; any other one says it in two places:
//! - the footer under its input box, which names a speed other than the standard one after the
//!   effort ("GPT-6.2-Sol high fast · …");
//! - its thread's log: Codex writes all its settings (`thread_settings_applied`, with
//!   `service_tier`) when the thread starts and at once when one changes, `/fast` at rest included.
//!
//! The last such record can stand far from the log's end (a long turn writes megabytes after it), so
//! the log is searched backwards once and from then on only what was added is read.

use fugue_protocol::BlockSnapshot;
use parking_lot::Mutex;
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

/// The standard speed's id, as Codex writes it.
pub const STANDARD: &str = "default";

const RECORD: &str = "thread_settings_applied";
const CHUNK: usize = 1 << 20;
/// A record names its kind in its first bytes; a line that names it later is text about it.
const HEAD: usize = 300;
/// More than a settings record takes (about 3 KB); of a longer line only this much is kept.
const LINE: usize = 256 << 10;

/// The speed of the Codex in `block`; `screen` is its terminal's text. None for another agent, and
/// when neither its footer nor its log says.
pub fn block_service_tier(block: &BlockSnapshot, screen: &str) -> Option<String> {
    if crate::codex_lookup::codex_agent(block) != Some("codex") {
        return None;
    }
    if let Some(tier) = footer(screen).and_then(|f| f.speed) {
        return Some(tier);
    }
    log_service_tier(&crate::dual_track::codex_conversation_log(block)?)
}

/// What Codex's or TRAE's footer names.
#[derive(Debug, Clone, PartialEq)]
pub struct Footer {
    pub model: String,
    pub effort: String,
    /// The id of a speed other than the standard one, when it names one.
    pub speed: Option<String>,
}

/// The footer under the input line (`DeckRunningModel.codexFooter`): "gpt-5.5 medium · 62% left",
/// "gpt-5.5 medium fast · 62% left".
pub fn footer(text: &str) -> Option<Footer> {
    const EFFORTS: &[&str] = &["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"];
    let lines: Vec<&str> = text.split('\n').collect();
    let input = lines.iter().rposition(|l| {
        let t = l.trim();
        t.starts_with('›') || t.starts_with('❯')
    })?;
    let line = lines[input + 1..].iter().map(|l| l.trim()).find(|l| !l.is_empty() && !l.starts_with('─'))?;
    let first = line.split(" · ").next().unwrap_or(line).trim();
    let mut words: Vec<&str> = first.split(' ').filter(|w| !w.is_empty()).collect();
    let speed = words.last().and_then(|w| speed_id(&w.to_lowercase()));
    if speed.is_some() {
        words.pop();
    }
    let effort = words.pop()?.to_lowercase();
    if words.is_empty() || !EFFORTS.contains(&effort.as_str()) {
        return None;
    }
    Some(Footer { model: words.join(" "), effort, speed })
}

/// The tier a speed's name stands for (Codex's own names in `/fast` and its model list).
fn speed_id(word: &str) -> Option<String> {
    match word {
        "fast" => Some("priority".into()),
        "ultrafast" | "flex" => Some(word.into()),
        _ => None,
    }
}

/// How far a log was read, and the speed its last settings record named.
#[derive(Clone, Default)]
struct Seen {
    end: u64,
    tier: Option<String>,
}

/// The speed the thread of `log` runs on, as its last settings record says.
pub(crate) fn log_service_tier(log: &Path) -> Option<String> {
    static SEEN: OnceLock<Mutex<HashMap<PathBuf, Seen>>> = OnceLock::new();
    let seen = SEEN.get_or_init(Default::default);
    let before = seen.lock().get(log).cloned().unwrap_or_default();
    let now = read_on(log, before)?;
    let mut held = seen.lock();
    if held.len() >= 64 && !held.contains_key(log) {
        held.clear();
    }
    held.insert(log.to_path_buf(), now.clone());
    now.tier
}

/// `before` brought up to the log's present end. A log shorter than what was read is another one.
fn read_on(log: &Path, before: Seen) -> Option<Seen> {
    let mut file = File::open(log).ok()?;
    let len = file.metadata().ok()?.len();
    let before = if len < before.end { Seen::default() } else { before };
    if len == before.end {
        return Some(before);
    }
    let (end, found) = last_record(&mut file, before.end, len)?;
    Some(Seen { end, tier: found.or(before.tier) })
}

/// The speed in the last settings record between `from` (a line's start) and `to`, and where the
/// last whole line ends: a line still being written is read the next time.
fn last_record(file: &mut File, from: u64, to: u64) -> Option<(u64, Option<String>)> {
    let mut at = to;
    let mut end = None;
    // What was read so far of the line that goes on in the chunk before.
    let mut rest: Vec<u8> = Vec::new();
    while at > from {
        let size = (at - from).min(CHUNK as u64) as usize;
        at -= size as u64;
        let mut chunk = vec![0; size];
        file.seek(SeekFrom::Start(at)).ok()?;
        file.read_exact(&mut chunk).ok()?;
        let mut stop = size;
        while let Some(newline) = chunk[..stop].iter().rposition(|b| *b == b'\n') {
            if end.is_none() {
                end = Some(at + newline as u64 + 1);
            } else if let Some(tier) = settings_tier(&chunk[newline + 1..stop], &rest) {
                return Some((end?, Some(tier)));
            }
            rest.clear();
            stop = newline;
        }
        // The line goes on in the chunk before.
        if end.is_some() {
            chunk.truncate(stop);
            chunk.append(&mut rest);
            chunk.truncate(LINE);
            rest = chunk;
        }
    }
    let Some(end) = end else { return Some((from, None)) };
    Some((end, settings_tier(&rest, &[])))
}

/// The speed a log line names when it is a settings record; `head` and `tail` are its two parts.
fn settings_tier(head: &[u8], tail: &[u8]) -> Option<String> {
    let mut start = head[..head.len().min(HEAD)].to_vec();
    start.extend(&tail[..tail.len().min(HEAD - start.len())]);
    if !start.windows(RECORD.len()).any(|w| w == RECORD.as_bytes()) {
        return None;
    }
    let record: Value = serde_json::from_slice(&[head, tail].concat()).ok()?;
    let payload = record.get("payload")?;
    if record.get("type")? != "event_msg" || payload.get("type")? != RECORD {
        return None;
    }
    let tier = payload.get("thread_settings")?.get("service_tier").and_then(Value::as_str).unwrap_or(STANDARD);
    Some(if tier.is_empty() { STANDARD } else { tier }.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn settings(tier: Value) -> String {
        serde_json::json!({ "timestamp": "2026-01-01T00:00:00Z", "type": "event_msg",
            "payload": { "type": RECORD, "thread_settings": { "model": "stub-gpt", "service_tier": tier } } })
        .to_string()
    }

    fn answer(size: usize) -> String {
        serde_json::json!({ "type": "response_item", "payload": { "type": "message", "text": "x".repeat(size) } }).to_string()
    }

    fn scratch() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-codex-speed-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn append(path: &Path, text: &str) {
        std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap().write_all(text.as_bytes()).unwrap();
    }

    #[test]
    fn the_last_settings_record_names_the_speed_wherever_it_stands() {
        let dir = scratch();
        let log = dir.join("rollout.jsonl");
        assert_eq!(log_service_tier(&log), None, "no log yet");
        append(&log, &format!("{}\n", answer(10)));
        assert_eq!(log_service_tier(&log), None);
        append(&log, &format!("{}\n{}\n", settings("default".into()), settings("priority".into())));
        assert_eq!(log_service_tier(&log).as_deref(), Some("priority"));
        // A long turn after it, read on from there and from the beginning.
        append(&log, &format!("{}\n{}\n", answer(CHUNK * 2 + 77), answer(20)));
        assert_eq!(log_service_tier(&log).as_deref(), Some("priority"));
        assert_eq!(read_on(&log, Seen::default()).unwrap().tier.as_deref(), Some("priority"));
        // A change while a line is still being written counts once the line is whole.
        let line = format!("{}\n", settings("default".into()));
        append(&log, &line[..40]);
        assert_eq!(log_service_tier(&log).as_deref(), Some("priority"));
        append(&log, &line[40..]);
        assert_eq!(log_service_tier(&log).as_deref(), Some("default"));
        append(&log, &format!("{}\n{}\n", settings("priority".into()), settings(Value::Null)));
        assert_eq!(log_service_tier(&log).as_deref(), Some("default"), "none named is the standard one");
        // Another log under the same name.
        std::fs::write(&log, format!("{}\n", settings("priority".into()))).unwrap();
        assert_eq!(log_service_tier(&log).as_deref(), Some("priority"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_record_across_two_chunks_is_whole() {
        let dir = scratch();
        let record = settings("priority".into());
        for cut in [1, 20, 120, record.len() - 1, record.len(), record.len() + 1] {
            let log = dir.join(format!("{cut}.jsonl"));
            // The last chunk starts `cut` bytes into the record (or just after it).
            let after = CHUNK - (record.len() + 1).saturating_sub(cut);
            let filler = answer(0).len() + 1;
            append(&log, &format!("{}\n{record}\n{}\n", answer(9), answer(after - filler)));
            assert_eq!(read_on(&log, Seen::default()).unwrap().tier.as_deref(), Some("priority"), "{cut}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn text_about_a_settings_record_is_not_one() {
        let dir = scratch();
        let log = dir.join("rollout.jsonl");
        let quoted = serde_json::json!({ "type": "response_item", "payload": { "text": settings("priority".into()) } });
        append(&log, &format!("{}\n{quoted}\n", settings("default".into())));
        assert_eq!(log_service_tier(&log).as_deref(), Some("default"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_footer_names_the_model_the_effort_and_a_faster_speed() {
        let read = |line: &str| footer(&format!("› Ask Codex to do anything\n\n  {line}\n"));
        let plain = Footer { model: "GPT-6.2-Sol".into(), effort: "high".into(), speed: None };
        assert_eq!(read("GPT-6.2-Sol high · 62% context left"), Some(plain.clone()));
        assert_eq!(read("GPT-6.2-Sol high fast · ~/repo"), Some(Footer { speed: Some("priority".into()), ..plain }));
        assert_eq!(read("Esc to interrupt"), None);
        assert_eq!(read("stub fast · ~/repo"), None, "no effort");
        assert_eq!(footer("GPT-6.2-Sol high fast · x"), None, "only under the input box");
    }
}
