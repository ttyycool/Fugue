//! What the agent in a terminal runs: its model, reasoning level and context, as Fugue Agents and
//! the Web Shell page show them on any machine (`agent.status`, `deckInfo`, the `composer` of
//! `block.transcript`).
//!
//! Where it comes from, first what says it now, then what the last answer used:
//! - agy (the Antigravity CLI): the payload it hands its `statusLine` command, kept per terminal by
//!   `fugue __internal statusline` (`statusline`), with the context as agy counts it
//!   (`used_percentage` against its auto-compaction ceiling); then its own transcript
//!   (`transcript_full.jsonl`): the newest step's model id, its level at the end
//!   (`gemini-4-neon-xhigh`), and the newest model response's input plus cache-read tokens. Never
//!   the screen: a status line is whatever the user's command prints, and a new HUD changed its
//!   layout under a parser on 2026-12-21.
//! - Claude Code: the same kind of report, when it is newer than the log's last answer; then that
//!   answer's record.
//! - Codex and TRAE: the footer under the input box; then the log's last turn.

use crate::codex_speed;
use crate::statusline::{self, StatuslineSnapshot};
use fugue_protocol::BlockSnapshot;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// How much of the transcript's end is read for the fallback.
const TAIL_BYTES: u64 = 512 * 1024;
/// How much when that holds no answer of Claude Code's.
const FAR_TAIL_BYTES: u64 = 8 * 1024 * 1024;
/// A report this much older than the process's start (clock rounding) still counts.
const START_SLACK_MS: i64 = 2_000;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct AgentStatus {
    /// "agy", "claude", "codex" or "traex".
    pub agent: &'static str,
    /// The model as the agent names it: agy's title ("Gemini Neon") or its id without the level,
    /// Claude Code's id, Codex's footer ("GPT-6.2-Sol") or the id in its log.
    pub model: Option<String>,
    /// The model's name for people, where `model` is an id ("Opus 5.6").
    pub label: Option<String>,
    /// The level's id (`xhigh`).
    pub effort: Option<String>,
    /// 0...100, the agent's own count.
    pub context_percent: Option<f64>,
    pub context_used: Option<i64>,
    /// The model's window, when it is known.
    pub context_window: Option<i64>,
    /// "statusline", "screen" or "transcript": where the model came from.
    pub source: Option<&'static str>,
    /// The speed a Codex runs on (`codex_speed`).
    pub service_tier: Option<String>,
}

impl AgentStatus {
    pub fn is_empty(&self) -> bool {
        self.model.is_none() && self.effort.is_none() && self.context_percent.is_none() && self.context_used.is_none()
    }

    /// `agent.status`'s answer.
    pub fn to_json(&self) -> Value {
        let mut out = json!({ "agent": self.agent });
        let named = [
            ("model", self.model.as_deref()),
            ("model_label", self.label.as_deref()),
            ("effort", self.effort.as_deref()),
            ("source", self.source),
            ("service_tier", self.service_tier.as_deref()),
        ];
        for (key, value) in named {
            if let Some(value) = value {
                out[key] = json!(value);
            }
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

/// What the agent in `block` runs; None for an agent this does not read. `dir`: where the
/// terminals' status line reports are kept; `screen`: the terminal's text; `log`: the agent's log
/// (`agent_log`).
pub fn status(dir: Option<&Path>, block: &BlockSnapshot, screen: &str, log: Option<&Path>, now_ms: i64) -> Option<AgentStatus> {
    Some(match agent_of(block)? {
        "agy" => agy_status(dir, block, log, now_ms),
        "claude" => {
            let logged = log.map(claude_log).unwrap_or_default();
            let report = dir.and_then(|dir| statusline::read_fresh(dir, &statusline::pane_key(&block.block_id)?, now_ms));
            let session = log.and_then(Path::file_stem).and_then(|s| s.to_str()).unwrap_or_default();
            claude_merge(report.as_ref(), session, logged)
        }
        agent => codex_status(agent, screen, log),
    })
}

/// The agent in `block`, of those this reads.
pub fn agent_of(block: &BlockSnapshot) -> Option<&'static str> {
    let named = block.agent.as_deref().unwrap_or(&block.program_name).to_ascii_lowercase();
    ["agy", "claude"].into_iter().find(|a| *a == named).or_else(|| crate::codex_lookup::codex_agent(block))
}

/// The log of the agent in `block`, for the agents whose log is found from the terminal alone; Claude
/// Code's is the one its conversation is read from (`StructuredTranscriptSnapshot::source_path`).
pub fn agent_log(block: &BlockSnapshot) -> Option<PathBuf> {
    match agent_of(block)? {
        "agy" => agy_log(block),
        "codex" | "traex" => crate::dual_track::codex_conversation_log(block),
        _ => None,
    }
}

/// The name of a Claude model for people, as Claude Code's `/model` shows it: `claude-opus-5-6` is
/// "Opus 5.6". None for an id that names no known family and version.
pub fn claude_title(id: &str) -> Option<String> {
    let family = statusline::claude_model_family(id)?;
    let (first, rest) = family.split_at(1);
    Some(format!("{}{rest} {}", first.to_uppercase(), claude_version(id)?))
}

/// The version in a Claude model's id: "5.6" of `claude-opus-5-6[1m]`, a date at the end left out.
pub fn claude_version(id: &str) -> Option<String> {
    let base = id.split('[').next().unwrap_or(id);
    let parts: Vec<&str> = base.split('-').collect();
    let is_num = |s: &str| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit());
    let start = parts.iter().position(|p| is_num(p))?;
    let nums: Vec<&str> = parts[start..].iter().take_while(|p| is_num(p) && p.len() <= 2).copied().collect();
    (!nums.is_empty()).then(|| nums.join("."))
}

/// A log's last answer, and when it was written (Unix milliseconds).
type Logged = (AgentStatus, Option<i64>);

fn claude_log(log: &Path) -> Logged {
    // A prompt with pictures after the last answer can be megabytes long.
    let near = claude_answer(&read_tail(log, TAIL_BYTES));
    near.or_else(|| claude_answer(&read_tail(log, FAR_TAIL_BYTES))).unwrap_or_default()
}

/// The newest assistant record of the main thread with `usage` (`DeckLocalTrackAReader.contextUsage`):
/// its model and level, and the context as input, cache and output summed; the window 1M for a
/// `[1m]` model, a model from Opus / Sonnet / Fable 5 on, or usage past 200K, else 200K.
fn claude_answer(tail: &str) -> Option<Logged> {
    for line in tail.lines().rev().filter(|l| l.contains("\"assistant\"")) {
        let Ok(rec) = serde_json::from_str::<Value>(line) else { continue };
        if rec["type"] != "assistant" || rec["isSidechain"] == true {
            continue;
        }
        let Some(usage) = rec.pointer("/message/usage") else { continue };
        // What Claude Code writes itself ("<synthetic>": an error, an interruption) is no answer.
        let Some(model) = rec.pointer("/message/model").and_then(Value::as_str).filter(|m| !m.starts_with('<')) else { continue };
        let count = |key: &str| usage.get(key).and_then(Value::as_i64).unwrap_or(0).max(0);
        let used = count("input_tokens") + count("cache_creation_input_tokens") + count("cache_read_input_tokens") + count("output_tokens");
        let at = rec["timestamp"].as_str().and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok()).map(|t| t.timestamp_millis());
        let status = AgentStatus {
            agent: "claude",
            model: Some(model.to_string()),
            label: claude_title(model),
            effort: rec["effort"].as_str().filter(|e| !e.is_empty()).map(String::from),
            context_used: (used > 0).then_some(used),
            context_window: (used > 0).then(|| crate::usage::claude_context_window(Some(model), used)),
            source: Some("transcript"),
            ..AgentStatus::default()
        };
        return Some((status, at));
    }
    None
}

/// The model and level Claude Code reported since its last answer (after a `/model` or `/effort`),
/// else that answer's.
fn claude_merge(report: Option<&StatuslineSnapshot>, session: &str, (logged, at): Logged) -> AgentStatus {
    let mut out = AgentStatus { agent: "claude", ..logged };
    let Some(r) = report else { return out };
    if r.agent.as_deref().is_some_and(|a| a != "claude")
        || r.session_id.as_deref().is_some_and(|id| !session.is_empty() && id != session)
        || at.is_some_and(|at| r.timestamp_ms < at)
    {
        return out;
    }
    let Some(model) = r.model.as_deref().map(str::trim).filter(|m| !m.is_empty()) else { return out };
    let same = out.model.as_deref().is_some_and(|m| bare_id(m) == bare_id(model));
    out.effort = r.effort.clone().or(out.effort.filter(|_| same));
    out.label = claude_title(model).or_else(|| r.model_display_name.clone());
    out.model = Some(model.to_string());
    out.source = Some("statusline");
    out
}

/// A model's id without the `[1m]` Claude Code's settings add to it, which its log leaves out.
pub fn bare_id(id: &str) -> String {
    id.split('[').next().unwrap_or(id).trim().to_ascii_lowercase()
}

/// Codex's and TRAE's: the model, the level and the speed of the footer, else of the log; the context
/// from the log's last count.
fn codex_status(agent: &'static str, screen: &str, log: Option<&Path>) -> AgentStatus {
    let mut out = log.map(|log| codex_answer(&read_tail(log, TAIL_BYTES))).unwrap_or_default();
    out.agent = agent;
    let footer = codex_speed::footer(screen);
    if agent == "codex" {
        let shown = footer.as_ref().and_then(|f| f.speed.clone());
        out.service_tier = shown.or_else(|| codex_speed::log_service_tier(log?));
    }
    if let Some(footer) = footer {
        (out.model, out.effort, out.source) = (Some(footer.model), Some(footer.effort), Some("screen"));
    }
    out
}

/// A rollout's last `token_count` (`last_token_usage.total_tokens` of `model_context_window`) and
/// its last `turn_context`'s model and effort.
fn codex_answer(tail: &str) -> AgentStatus {
    let mut out = AgentStatus::default();
    for line in tail.lines().rev() {
        if out.model.is_some() && out.context_used.is_some() {
            break;
        }
        if !line.contains("\"turn_context\"") && !line.contains("\"token_count\"") {
            continue;
        }
        let Ok(rec) = serde_json::from_str::<Value>(line) else { continue };
        let payload = &rec["payload"];
        if out.context_used.is_none() && payload["type"] == "token_count" {
            out.context_used = payload.pointer("/info/last_token_usage/total_tokens").and_then(Value::as_i64).filter(|n| *n > 0);
            out.context_window = payload.pointer("/info/model_context_window").and_then(Value::as_i64).filter(|n| *n > 0);
        }
        if out.model.is_none() && rec["type"] == "turn_context" {
            let text = |key: &str| payload[key].as_str().map(str::trim).filter(|t| !t.is_empty()).map(String::from);
            out.model = text("model");
            out.effort = text("effort").or_else(|| text("reasoning_effort"));
            out.source = out.model.is_some().then_some("transcript");
        }
    }
    out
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
pub fn agy_status(dir: Option<&Path>, block: &BlockSnapshot, log: Option<&Path>, now_ms: i64) -> AgentStatus {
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
fn merge(report: Option<&StatuslineSnapshot>, logged: AgentStatus) -> AgentStatus {
    let Some(r) = report else { return AgentStatus { agent: "agy", ..logged } };
    let (named, named_effort) = report_model(r);
    let has_reading = r.context_percent.is_some() || r.context_used_tokens.is_some();
    AgentStatus {
        agent: "agy",
        label: None,
        service_tier: None,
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
pub fn from_transcript(tail: &str) -> AgentStatus {
    let mut out = AgentStatus::default();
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

    fn lines(records: &[Value]) -> String {
        records.iter().map(Value::to_string).collect::<Vec<_>>().join("\n")
    }

    fn claude_record(model: &str, effort: Option<&str>, at: &str) -> Value {
        let usage = json!({ "input_tokens": 1000, "cache_read_input_tokens": 50_000, "cache_creation_input_tokens": 2000, "output_tokens": 300 });
        let mut rec = json!({ "type": "assistant", "timestamp": at, "message": { "model": model, "usage": usage } });
        if let Some(effort) = effort {
            rec["effort"] = json!(effort);
        }
        rec
    }

    #[test]
    fn claude_codes_last_answer_names_its_model_level_and_context() {
        let mut aside = claude_record("claude-haiku-4-5", None, "2026-12-01T10:00:02Z");
        aside["isSidechain"] = json!(true);
        let log = lines(&[
            claude_record("claude-sonnet-4-5", Some("low"), "2026-12-01T10:00:00Z"),
            claude_record("claude-opus-5-5", Some("xhigh"), "2026-12-01T10:00:01Z"),
            aside,
            claude_record("<synthetic>", None, "2026-12-01T10:00:03Z"),
            json!({ "type": "user", "message": { "content": "about \"assistant\" records" } }),
        ]);
        let (s, at) = claude_answer(&log).unwrap();
        assert_eq!((s.model.as_deref(), s.label.as_deref(), s.effort.as_deref()), (Some("claude-opus-5-5"), Some("Opus 5.5"), Some("xhigh")));
        assert_eq!((s.context_used, s.context_window), (Some(53_300), Some(1_000_000)));
        assert_eq!(at, Some(1_796_119_201_000));
        let small = claude_answer(&lines(&[claude_record("claude-sonnet-4-5", None, "")])).unwrap();
        assert_eq!((small.0.context_window, small.0.effort, small.1), (Some(200_000), None, None));
        assert!(claude_answer("").is_none());
    }

    /// A `/model` typed after the last answer shows at once; an older report, another session's or
    /// another agent's does not count.
    #[test]
    fn claude_codes_newer_report_comes_before_its_last_answer() {
        let logged = || claude_answer(&lines(&[claude_record("claude-opus-5-5", Some("high"), "2026-12-01T10:00:00Z")])).unwrap();
        let answered = logged().1.unwrap();
        let switched = |at: i64| StatuslineSnapshot {
            agent: Some("claude".into()),
            session_id: Some("s-1".into()),
            timestamp_ms: at,
            ..report(Some("Sonnet 5.6"), Some("claude-sonnet-5-6[1m]"), Some("medium"))
        };
        let now = claude_merge(Some(&switched(answered + 1)), "s-1", logged());
        assert_eq!((now.model.as_deref(), now.label.as_deref(), now.effort.as_deref()), (Some("claude-sonnet-5-6[1m]"), Some("Sonnet 5.6"), Some("medium")));
        assert_eq!((now.source, now.context_used), (Some("statusline"), Some(53_300)));
        let other = StatuslineSnapshot { agent: Some("agy".into()), ..switched(answered + 1) };
        for (r, session) in [(switched(answered - 1), "s-1"), (switched(answered + 1), "s-2"), (other, "s-1")] {
            assert_eq!(claude_merge(Some(&r), session, logged()).label.as_deref(), Some("Opus 5.5"));
        }
        // A report without a level: the log's, while the model is the same one.
        let bare = |model: &str| StatuslineSnapshot { model: Some(model.into()), effort: None, ..switched(answered + 1) };
        assert_eq!(claude_merge(Some(&bare("claude-opus-5-5[1m]")), "s-1", logged()).effort.as_deref(), Some("high"));
        assert_eq!(claude_merge(Some(&bare("claude-haiku-5-5")), "s-1", logged()).effort, None);
        // Before the first answer there is only the report.
        assert_eq!(claude_merge(Some(&switched(1)), "", Default::default()).label.as_deref(), Some("Sonnet 5.6"));
    }

    #[test]
    fn claude_models_are_named_as_its_own_menu_names_them() {
        for (id, title) in [
            ("claude-opus-5-6", Some("Opus 5.6")),
            ("claude-opus-5-6[1m]", Some("Opus 5.6")),
            ("claude-sonnet-5", Some("Sonnet 5")),
            ("claude-haiku-4-5-20251001", Some("Haiku 4.5")),
            ("claude-3-5-sonnet-20241022", Some("Sonnet 3.5")),
            ("opus", None),
            ("gate-large-2", None),
        ] {
            assert_eq!(claude_title(id).as_deref(), title, "{id}");
        }
    }

    #[test]
    fn codexs_footer_comes_before_its_logs_last_turn() {
        let log = lines(&[
            json!({ "type": "turn_context", "payload": { "model": "gpt-5.1-codex", "effort": "medium" } }),
            json!({ "type": "event_msg", "payload": { "type": "token_count", "info": { "last_token_usage": { "total_tokens": 42_000 }, "model_context_window": 272_000 } } }),
            json!({ "type": "event_msg", "payload": { "type": "token_count", "info": null } }),
        ]);
        let s = codex_answer(&log);
        assert_eq!((s.model.as_deref(), s.effort.as_deref(), s.source), (Some("gpt-5.1-codex"), Some("medium"), Some("transcript")));
        assert_eq!((s.context_used, s.context_window), (Some(42_000), Some(272_000)));

        let path = std::env::temp_dir().join(format!("codex-status-{}.jsonl", std::process::id()));
        std::fs::write(&path, log).unwrap();
        let shown = codex_status("codex", "› \n\n  GPT-6.2-Sol high fast · 62% left", Some(&path));
        assert_eq!((shown.model.as_deref(), shown.effort.as_deref(), shown.service_tier.as_deref()), (Some("GPT-6.2-Sol"), Some("high"), Some("priority")));
        assert_eq!((shown.context_used, shown.source), (Some(42_000), Some("screen")));
        // A menu covers the footer; TRAE names no speed of Codex's.
        let covered = codex_status("traex", "  Select a model", Some(&path));
        assert_eq!((covered.model.as_deref(), covered.service_tier), (Some("gpt-5.1-codex"), None));
        let _ = std::fs::remove_file(&path);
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
