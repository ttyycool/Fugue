//! A conversation (`deck_log::deck_view`) sent to a client that follows it: whole once, then by
//! what changed. The Web Shell pages (`deckTranscript`) and the native windows of another computer
//! (`block.deck_transcript` with `have`) get the same answers.
//!
//! - `{transcript, hash}`: the whole conversation.
//! - `{same: true, hash}`: nothing changed since the reading the client named (`have`).
//! - `{patch, base, hash}`: what changed against that reading: each turn it has unchanged is its
//!   id; a turn whose steps only grew keeps its first `keep` steps and sends the rest.

use parking_lot::Mutex;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::sync::Arc;

/// `block.deck_transcript` takes `have` and `viewport`.
pub const FEATURE: &str = "deck_transcript.v2";

/// The readings clients were sent last, by hash, to say what changed since.
pub struct Readings {
    limit: usize,
    kept: Mutex<VecDeque<(String, Arc<Value>)>>,
}

impl Readings {
    pub const fn new(limit: usize) -> Self {
        Self { limit, kept: Mutex::new(VecDeque::new()) }
    }

    /// `read` for a client that has the reading `have`: `{same}`, a patch against it while it is
    /// still kept, else the whole.
    pub fn answer(&self, read: Value, have: Option<&str>) -> Value {
        let digest = Sha256::digest(read.to_string().as_bytes());
        let hash: String = digest[..8].iter().map(|b| format!("{b:02x}")).collect();
        let read = Arc::new(read);
        let old = {
            let mut kept = self.kept.lock();
            let old = have.and_then(|h| kept.iter().find(|(k, _)| k == h).map(|(_, v)| v.clone()));
            // The one in use goes last: the first is dropped.
            kept.retain(|(k, _)| *k != hash);
            while kept.len() >= self.limit {
                kept.pop_front();
            }
            kept.push_back((hash.clone(), read.clone()));
            old
        };
        if have == Some(hash.as_str()) {
            return json!({ "same": true, "hash": hash });
        }
        match old {
            Some(old) => json!({ "patch": patch(&old, &read), "base": have, "hash": hash }),
            None => json!({ "transcript": *read, "hash": hash }),
        }
    }
}

/// `new` against `old`: its fields, with each turn `old` has unchanged as its id, and a turn
/// whose steps only grew as `{…, keep: n, steps: [the steps after n]}`.
fn patch(old: &Value, new: &Value) -> Value {
    let mut out = new.as_object().cloned().unwrap_or_default();
    let before: HashMap<&str, &Value> = old
        .get("turns")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|t| Some((t.get("id")?.as_str()?, t)))
        .collect();
    let turns: Vec<Value> = new
        .get("turns")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|turn| {
            let Some(id) = turn.get("id").and_then(Value::as_str) else { return turn.clone() };
            let Some(was) = before.get(id) else { return turn.clone() };
            if *was == turn {
                return json!(id);
            }
            grown(was, turn).unwrap_or_else(|| turn.clone())
        })
        .collect();
    out.insert("turns".into(), Value::Array(turns));
    Value::Object(out)
}

/// The turn as its steps after the ones `was` has the same: when it has at least one in common.
fn grown(was: &Value, turn: &Value) -> Option<Value> {
    let old = was.get("steps")?.as_array()?;
    let new = turn.get("steps")?.as_array()?;
    let keep = old.iter().zip(new.iter()).take_while(|(a, b)| a == b).count();
    if keep == 0 {
        return None;
    }
    let mut out = turn.as_object()?.clone();
    out.insert("keep".into(), json!(keep));
    out.insert("steps".into(), Value::Array(new[keep..].to_vec()));
    Some(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn conv(turns: Value) -> Value {
        json!({ "agent_name": "Claude Code", "activity": "working", "source": "track_a_claude", "turns": turns })
    }

    #[test]
    fn unchanged_answers_are_skipped_and_changed_ones_patched() {
        let readings = Readings::new(4);
        let first = conv(json!([
            { "id": "u1", "kind": "user", "text": "hi", "steps": [] },
            { "id": "a1", "kind": "assistant", "text": "", "steps": [{ "id": "s1", "kind": "tool" }, { "id": "s2", "kind": "tool", "tool": { "name": "Bash" } }] }
        ]));
        let whole = readings.answer(first.clone(), None);
        let hash = whole["hash"].as_str().unwrap().to_string();
        assert_eq!(whole["transcript"], first);
        assert_eq!(readings.answer(first.clone(), Some(&hash)), json!({ "same": true, "hash": hash }));
        // The working turn's last step got its output and a step came after it.
        let second = conv(json!([
            { "id": "u1", "kind": "user", "text": "hi", "steps": [] },
            { "id": "a1", "kind": "assistant", "text": "", "steps": [{ "id": "s1", "kind": "tool" }, { "id": "s2", "kind": "tool", "tool": { "name": "Bash", "output": "ok" } }, { "id": "s3", "kind": "text", "text": "Done" }] },
            { "id": "u2", "kind": "user", "text": "next", "steps": [] }
        ]));
        let patched = readings.answer(second.clone(), Some(&hash));
        assert_eq!(patched["base"], json!(hash));
        let turns = patched["patch"]["turns"].as_array().unwrap();
        assert_eq!(turns[0], json!("u1"));
        assert_eq!(turns[1]["keep"], json!(1));
        assert_eq!(turns[1]["steps"].as_array().unwrap().len(), 2);
        assert_eq!(turns[2]["text"], json!("next"));
        assert_eq!(patched["patch"]["activity"], json!("working"));
        // An answer the server no longer has (or never had): whole.
        assert!(readings.answer(second, Some("0123456789abcdef")).get("transcript").is_some());
    }

    /// The reading a client still asks with outlives the ones another client went through.
    #[test]
    fn the_reading_in_use_stays() {
        let readings = Readings::new(2);
        let quiet = |text: &str| conv(json!([{ "id": "u1", "text": text }]));
        let hash = readings.answer(quiet("a"), None)["hash"].as_str().unwrap().to_string();
        for n in 0..5 {
            readings.answer(quiet(&format!("other {n}")), None);
            assert_eq!(readings.answer(quiet("a"), Some(&hash))["same"], json!(true));
        }
        assert_eq!(readings.answer(quiet("b"), Some(&hash))["base"], json!(hash));
        assert_eq!(readings.kept.lock().len(), 2);
    }

    /// How long a long conversation takes to hash and compare (run with `--ignored --nocapture`,
    /// best in release); reading it is timed in `deck_log`.
    #[test]
    #[ignore]
    fn time_answering_a_long_conversation() {
        let turns = (0..80).map(|i| json!({ "id": format!("a{i}"), "kind": "assistant", "text": "x".repeat(9000), "steps": [] })).collect();
        let view = conv(Value::Array(turns));
        let readings = Readings::new(4);
        let started = std::time::Instant::now();
        let whole = readings.answer(view.clone(), None);
        let first = started.elapsed();
        let hash = whole["hash"].as_str().unwrap().to_string();
        let started = std::time::Instant::now();
        assert_eq!(readings.answer(view, Some(&hash))["same"], json!(true));
        eprintln!("first answer {first:?}, the same again {:?}", started.elapsed());
    }
}
