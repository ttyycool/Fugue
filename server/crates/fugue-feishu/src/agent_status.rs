//! What agy (the Antigravity CLI) runs in a terminal: its model, reasoning level and context,
//! as Fugue Agents and the Web Shell page show them (`agent.status`, `deckScreen`, `deckInfo`).
//!
//! Never from the terminal's screen: a status line is whatever the user's `statusLine` command
//! prints, and a new HUD changed its layout under a parser on 2026-12-21. The sources, in order:
//! - The payload agy hands its `statusLine` command, kept per terminal by
//!   `fugue __internal statusline` (`bridge::sync::statusline`): the model, the level, and the
//!   context as agy counts it (`used_percentage` against its auto-compaction ceiling). Only a
//!   report written since the agy now running started counts.
//! - agy's own transcript (`transcript_full.jsonl`): the newest step's model id, its level at the
//!   end (`gemini-4-neon-xhigh`), and the newest model response's input plus cache-read tokens.

use crate::bridge::sync::statusline::{self, StatuslineSnapshot};
use fugue_protocol::BlockSnapshot;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// How much of the transcript's end is read for the fallback.
const TAIL_BYTES: u64 = 512 * 1024;
/// A report this much older than the process's start (clock rounding) still counts.
const START_SLACK_MS: i64 = 2_000;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct AgyStatus {
    /// The model as agy titles it ("Gemini Neon"), else its id without the level.
    pub model: Option<String>,
    /// The level's id (`xhigh`).
    pub effort: Option<String>,
    /// 0...100, agy's own count.
    pub context_percent: Option<f64>,
    pub context_used: Option<i64>,
    /// The model's window, when agy reports it.
    pub context_window: Option<i64>,
    /// "statusline" or "transcript": where the model came from.
    pub source: Option<&'static str>,
}

impl AgyStatus {
    pub fn is_empty(&self) -> bool {
        self.model.is_none() && self.effort.is_none() && self.context_percent.is_none() && self.context_used.is_none()
    }

    /// `agent.status`'s answer.
    pub fn to_json(&self) -> Value {
        let mut out = json!({ "agent": "agy" });
        if let Some(model) = &self.model {
            out["model"] = json!(model);
        }
        if let Some(effort) = &self.effort {
            out["effort"] = json!(effort);
        }
        if let Some(source) = self.source {
            out["source"] = json!(source);
        }
        if let Some(context) = self.context_json() {
            out["context"] = context;
        }
        out
    }

    /// `{used, window, percent}` as the page's context ring takes it; None without a reading.
    pub fn context_json(&self) -> Option<Value> {
        if self.context_percent.is_none() && self.context_used.is_none() {
            return None;
        }
        let mut c = json!({ "used": self.context_used.unwrap_or(0) });
        if let Some(window) = self.context_window {
            c["window"] = json!(window);
        }
        if let Some(percent) = self.context_percent {
            c["percent"] = json!(percent);
        }
        Some(c)
    }
}

/// agy's transcript for a terminal: the conversation the agy in its foreground holds open, its
/// full log when there is one.
pub fn agy_log(block: &BlockSnapshot) -> Option<PathBuf> {
    let hint = fugue_pty::locate_agent_session_from_process(&block.program_name, block.pid, block.foreground_group)?;
    if hint.agent != "agy" {
        return None;
    }
    let logs = PathBuf::from(&hint.data_dir).join("brain").join(&hint.session_id).join(".system_generated").join("logs");
    let path = crate::deck_log::agy::log_path(&logs.join(fugue_agents::logs::agy::FULL_TRANSCRIPT));
    path.is_file().then_some(path)
}

/// What the agy in `block` runs. `dir`: where the terminals' status line reports are kept;
/// `log`: agy's transcript (`agy_log`).
pub fn agy_status(dir: Option<&Path>, block: &BlockSnapshot, log: Option<&Path>, now_ms: i64) -> AgyStatus {
    let started_ms = agy_started_ms(block);
    let report = dir.and_then(|dir| report(dir, &block.block_id, started_ms, now_ms));
    let logged = log.map(|log| from_transcript(&read_tail(log, TAIL_BYTES))).unwrap_or_default();
    merge(report.as_ref(), logged)
}

/// The end of `path`, from its first whole line.
fn read_tail(path: &Path, max: u64) -> String {
    use std::io::{Read, Seek, SeekFrom};
    let Ok(mut f) = std::fs::File::open(path) else { return String::new() };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let _ = f.seek(SeekFrom::Start(len.saturating_sub(max)));
    let mut buf = Vec::new();
    let _ = f.take(max).read_to_end(&mut buf);
    let text = String::from_utf8_lossy(&buf).into_owned();
    if len > max {
        text.split_once('\n').map(|(_, rest)| rest.to_string()).unwrap_or_default()
    } else {
        text
    }
}

/// When the agy in the terminal's foreground started, Unix milliseconds.
fn agy_started_ms(block: &BlockSnapshot) -> Option<i64> {
    let group = block.foreground_group;
    if group <= 0 {
        return None;
    }
    fugue_pty::process::process_cwd_and_start_time(group, group).1.map(|s| (s * 1000.0) as i64)
}

/// The terminal's report, when agy wrote it since it started (a report of an earlier agy in the
/// same terminal says nothing about this one).
fn report(dir: &Path, block_id: &str, started_ms: Option<i64>, now_ms: i64) -> Option<StatuslineSnapshot> {
    let key = statusline::pane_key(block_id)?;
    let snap = statusline::read_fresh(dir, &key, now_ms)?;
    if snap.agent.as_deref().is_some_and(|a| a != "agy") {
        return None;
    }
    if started_ms.is_some_and(|started| snap.timestamp_ms + START_SLACK_MS < started) {
        return None;
    }
    Some(snap)
}

/// The report's model and level first, the transcript's where it has none; the report's context
/// when it has a reading (agy's own percentage), else the transcript's tokens.
fn merge(report: Option<&StatuslineSnapshot>, logged: AgyStatus) -> AgyStatus {
    let Some(r) = report else { return logged };
    let (named, named_effort) = report_model(r);
    let has_reading = r.context_percent.is_some() || r.context_used_tokens.is_some();
    AgyStatus {
        source: if named.is_some() { Some("statusline") } else { logged.source },
        model: named.or(logged.model),
        effort: r.effort.clone().or(named_effort).or(logged.effort),
        context_percent: if has_reading { r.context_percent } else { logged.context_percent },
        context_used: if has_reading { r.context_used_tokens.or(logged.context_used) } else { logged.context_used },
        context_window: if has_reading { r.context_window_tokens } else { logged.context_window },
    }
}

/// The report's model as agy titles it, without a level in brackets ("Gemini Neon (XHigh)"), else
/// its id without the level at its end; and that level.
fn report_model(r: &StatuslineSnapshot) -> (Option<String>, Option<String>) {
    if let Some(name) = r.model_display_name.as_deref().map(str::trim).filter(|n| !n.is_empty()) {
        let bracketed = name
            .strip_suffix(')')
            .and_then(|n| n.rsplit_once('('))
            .or_else(|| name.strip_suffix(']').and_then(|n| n.rsplit_once('[')));
        if let Some((base, inner)) = bracketed {
            if let Some(effort) = fugue_agents::screen::agy::effort_id(inner) {
                return (Some(base.trim().to_string()), Some(effort.to_string()));
            }
        }
        return (Some(name.to_string()), None);
    }
    match r.model.as_deref().map(str::trim).filter(|m| !m.is_empty()) {
        Some(id) => match fugue_agents::screen::agy::split_model_effort(id) {
            Some((base, effort)) => (Some(base), Some(effort)),
            None => (Some(id.to_string()), None),
        },
        None => (None, None),
    }
}

/// The transcript's newest model and context: the newest record naming its model (`gemini-4-neon-
/// xhigh`, split into the model and the level), and the newest one with token counts, its input
/// and cache-read tokens (what the model was given: the context).
pub fn from_transcript(tail: &str) -> AgyStatus {
    let mut out = AgyStatus::default();
    for line in tail.lines().rev() {
        if out.model.is_some() && out.context_used.is_some() {
            break;
        }
        if !line.contains("\"model\"") && !line.contains("\"input_tokens\"") {
            continue;
        }
        let Ok(rec) = serde_json::from_str::<Value>(line) else { continue };
        if out.model.is_none() {
            if let Some(id) = rec.get("model").and_then(Value::as_str).map(str::trim).filter(|m| !m.is_empty()) {
                let (model, effort) = match fugue_agents::screen::agy::split_model_effort(id) {
                    Some((base, effort)) => (base, Some(effort)),
                    None => (id.to_string(), None),
                };
                out.model = Some(model);
                out.effort = effort;
                out.source = Some("transcript");
            }
        }
        if out.context_used.is_none() {
            let count = |key: &str| rec.get(key).and_then(Value::as_i64).unwrap_or(0).max(0);
            let used = count("input_tokens") + count("cache_read_tokens");
            if rec.get("input_tokens").is_some() && used > 0 {
                out.context_used = Some(used);
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report(display: Option<&str>, id: Option<&str>, effort: Option<&str>) -> StatuslineSnapshot {
        StatuslineSnapshot {
            agent: Some("agy".into()),
            context_percent: Some(71.0),
            context_window_tokens: Some(1_048_576),
            five_hour: None,
            seven_day: None,
            model: id.map(String::from),
            model_display_name: display.map(String::from),
            session_id: None,
            transcript_path: None,
            effort: effort.map(String::from),
            context_used_tokens: Some(363_300),
            timestamp_ms: 10_000,
        }
    }

    const LOG: &str = concat!(
        r#"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-stub-low","input_tokens":900,"cache_read_tokens":100,"output_tokens":5}"#,
        "\n",
        r#"{"step_index":2,"type":"USER_INPUT"}"#,
        "\n",
        r#"{"step_index":3,"type":"PLANNER_RESPONSE","model":"gemini-stub-xhigh","input_tokens":3500,"cache_read_tokens":355000,"output_tokens":275}"#,
        "\n",
        r#"{"step_index":4,"type":"CHECKPOINT"}"#,
        "\n",
    );

    /// The transcript alone: the newest model split into model and level, and the context as the
    /// input and cache-read tokens (output tokens and older responses left out).
    #[test]
    fn the_transcript_gives_the_newest_model_level_and_context() {
        let s = from_transcript(LOG);
        assert_eq!(s.model.as_deref(), Some("gemini-stub"));
        assert_eq!(s.effort.as_deref(), Some("xhigh"));
        assert_eq!(s.context_used, Some(358_500));
        assert_eq!((s.context_percent, s.context_window), (None, None));
        assert_eq!(s.source, Some("transcript"));
        assert!(from_transcript("").is_empty());
    }

    /// The status line report wins: its display name without the level, its level, agy's own
    /// percentage; the transcript fills only what it lacks.
    #[test]
    fn the_status_line_report_comes_before_the_transcript() {
        let logged = from_transcript(LOG);
        let s = merge(Some(&report(Some("Gemini Stub (High)"), Some("gemini-stub-high"), None)), logged.clone());
        assert_eq!(s.model.as_deref(), Some("Gemini Stub"));
        assert_eq!(s.effort.as_deref(), Some("high"));
        assert_eq!((s.context_percent, s.context_used, s.context_window), (Some(71.0), Some(363_300), Some(1_048_576)));
        assert_eq!(s.source, Some("statusline"));
        // A level of its own beats the one in the name; an id alone is split.
        let own = merge(Some(&report(Some("Gemini Stub (High)"), None, Some("max"))), logged.clone());
        assert_eq!(own.effort.as_deref(), Some("max"));
        let id = merge(Some(&report(None, Some("gemini-stub-medium"), None)), logged.clone());
        assert_eq!((id.model.as_deref(), id.effort.as_deref()), (Some("gemini-stub"), Some("medium")));
        // A report without a model or a reading leaves those to the transcript.
        let mut bare = report(None, None, None);
        bare.context_percent = None;
        bare.context_used_tokens = None;
        let s = merge(Some(&bare), logged);
        assert_eq!((s.model.as_deref(), s.effort.as_deref(), s.context_used), (Some("gemini-stub"), Some("xhigh"), Some(358_500)));
        assert_eq!(s.source, Some("transcript"));
    }

    /// A report an earlier agy wrote in the same terminal is not this agy's.
    #[test]
    fn a_report_from_before_this_agy_started_is_left_out() {
        let dir = std::env::temp_dir().join(format!("agy-status-{}", std::process::id()));
        let key = "0f0f0f0f-1111-2222-3333-444444444444";
        std::fs::create_dir_all(dir.join(key)).unwrap();
        let written = serde_json::json!({ "agent": "agy", "model": "gemini-stub-high", "timestampMs": 100_000 });
        std::fs::write(dir.join(key).join("latest.json"), written.to_string()).unwrap();
        let block = format!("block:{}", key.to_uppercase());
        assert!(super::report(&dir, &block, Some(90_000), 200_000).is_some());
        assert!(super::report(&dir, &block, Some(150_000), 200_000).is_none());
        assert!(super::report(&dir, &block, None, 200_000).is_some());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
