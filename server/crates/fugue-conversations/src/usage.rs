//! The latest turn's token use and plan limits, read from the agent's own record: the model,
//! context use, output tokens, quota windows and turn duration the card footer shows. Ports of
//! the usage parts of `AgentTranscriptExtractor.summarizeClaude` / `summarizeCodex`
//! (Sources/FugueCodingAgents/FeishuDualTrackExtractor.swift) and
//! `AntigravityAgentAdapter.summarizeLatestTurn` (CodingAgentAdapters.swift). Cursor's record
//! carries no usage, as in the app.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::SystemTime;

use chrono::{DateTime, TimeZone, Utc};
use fugue_agents::logs::claude::is_claude_compaction_summary;
use parking_lot::Mutex;
use serde_json::Value;

use crate::dual_track::read_tail_lines_with_offsets;

/// A rate-limit window of the agent's plan (`AgentQuotaWindow`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuotaWindow {
    pub window_minutes: i64,
    pub used_percent: i64,
    pub resets_at: Option<DateTime<Utc>>,
}

/// Token use and limits of the latest turn (`AgentUsageSnapshot`).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct UsageSnapshot {
    pub model: Option<String>,
    pub input_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub cache_read_tokens: Option<i64>,
    pub cache_create_tokens: Option<i64>,
    pub context_used_tokens: Option<i64>,
    pub context_window_tokens: Option<i64>,
    /// The context use the agent itself reports on its status line, in percent
    /// (`reportedContextPercent`); shown instead of the share worked out from the record.
    pub reported_context_percent: Option<i64>,
    pub quota_windows: Vec<QuotaWindow>,
    pub turn_duration_seconds: Option<f64>,
}

impl UsageSnapshot {
    pub fn context_percent(&self) -> Option<i64> {
        if let Some(reported) = self.reported_context_percent {
            return Some(reported.clamp(0, 100));
        }
        let used = self.context_used_tokens?;
        let window = self.context_window_tokens.filter(|w| *w > 0)?;
        Some(((used as f64 / window as f64 * 100.0).round() as i64).clamp(0, 100))
    }

    pub fn is_empty(&self) -> bool {
        self.model.as_deref().is_none_or(str::is_empty)
            && self.input_tokens.is_none()
            && self.output_tokens.is_none()
            && self.context_used_tokens.is_none()
            && self.reported_context_percent.is_none()
            && self.quota_windows.is_empty()
            && self.turn_duration_seconds.is_none()
    }
}

/// Claude Code's context window (`DeckLocalTrackAReader.claudeContextWindow`, shared by Deck,
/// the Web Shell and Feishu cards): 1M for a `[1m]` model, a model from Opus / Sonnet / Fable 5
/// on, or usage already past 200K; else 200K. Its logs never name the window, and name a 1M
/// model without the `[1m]` its settings carry.
pub fn claude_context_window(model: Option<&str>, used: i64) -> i64 {
    if model.is_some_and(claude_has_big_context) || used > 200_000 {
        1_000_000
    } else {
        200_000
    }
}

/// Whether a Claude model's name alone says it has a 1M window.
pub fn claude_has_big_context(model: &str) -> bool {
    let m = model.to_ascii_lowercase();
    if m.contains("[1m]") {
        return true;
    }
    ["opus-", "sonnet-", "fable-"].iter().any(|family| {
        m.split(family)
            .nth(1)
            .and_then(|rest| rest.split(|c: char| !c.is_ascii_digit()).next())
            .and_then(|d| d.parse::<u32>().ok())
            .is_some_and(|major| (5..100).contains(&major))
    })
}

/// How much of the record's end is read: enough for the latest turn of a busy session.
const TAIL_LINES: usize = 600;
const TAIL_BYTES: u64 = 4 * 1024 * 1024;

/// The usage in the record at `path`, whose kind `source` names (`track_a_claude`,
/// `track_a_codex`, `track_a_antigravity`); `None` when it has none. Cached per file version.
pub fn read_usage(source: &str, path: &Path) -> Option<UsageSnapshot> {
    type Entry = (u64, Option<SystemTime>, Option<UsageSnapshot>);
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Entry>>> = OnceLock::new();
    let parse: fn(&[Value]) -> Option<UsageSnapshot> = match source {
        "track_a_claude" => claude_usage,
        "track_a_codex" => codex_usage,
        "track_a_antigravity" => antigravity_usage,
        _ => return None,
    };
    let meta = std::fs::metadata(path).ok()?;
    let stamp = (meta.len(), meta.modified().ok());
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some((len, modified, usage)) = cache.lock().get(path) {
        if (*len, *modified) == stamp {
            return usage.clone();
        }
    }
    let steps: Vec<Value> = read_tail_lines_with_offsets(path, TAIL_LINES, TAIL_BYTES)?
        .into_iter()
        .filter_map(|(_, line)| serde_json::from_str::<Value>(&line).ok())
        .collect();
    let usage = parse(&steps);
    let mut cache = cache.lock();
    if cache.len() >= 64 {
        cache.clear();
    }
    cache.insert(path.to_path_buf(), (stamp.0, stamp.1, usage.clone()));
    usage
}

fn int(v: Option<&Value>) -> Option<i64> {
    let v = v?;
    v.as_i64().or_else(|| v.as_f64().map(|f| f as i64))
}

fn non_empty(snapshot: UsageSnapshot) -> Option<UsageSnapshot> {
    (!snapshot.is_empty()).then_some(snapshot)
}

/// `extractClaudeUserPrompt`: whether the record is a prompt the user typed (not a tool result,
/// a meta or sidechain record, a slash command's echo, an interruption or a compaction summary).
fn is_claude_user_prompt(step: &Value) -> bool {
    if step.get("type").and_then(Value::as_str) != Some("user") {
        return false;
    }
    if step.get("isMeta").and_then(Value::as_bool) == Some(true)
        || step.get("isSidechain").and_then(Value::as_bool) == Some(true)
        || step.get("isVisibleInTranscriptOnly").and_then(Value::as_bool) == Some(true)
    {
        return false;
    }
    let clean = |raw: &str| {
        let t = raw.trim();
        !t.is_empty()
            && !t.starts_with("<command-name>")
            && !t.starts_with("<local-command-")
            && !t.starts_with("[Request interrupted")
            && !is_claude_compaction_summary(step, t)
    };
    match step.pointer("/message/content") {
        Some(Value::String(text)) => clean(text),
        Some(Value::Array(blocks)) => {
            if blocks.iter().any(|b| b.get("type").and_then(Value::as_str) == Some("tool_result")) {
                return false;
            }
            let texts: Vec<&str> = blocks
                .iter()
                .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
                .filter_map(|b| b.get("text").and_then(Value::as_str))
                .collect();
            // A compaction summary in any text block makes the whole record synthetic.
            if texts.iter().any(|t| is_claude_compaction_summary(step, t.trim())) {
                return false;
            }
            texts.iter().any(|t| clean(t))
        }
        _ => false,
    }
}

/// Claude Code: the latest turn's model and context (input plus cache reads and writes, of the
/// window `claude_context_window` gives), its summed output, and its duration.
pub fn claude_usage(steps: &[Value]) -> Option<UsageSnapshot> {
    let start = steps.iter().rposition(is_claude_user_prompt).map_or(0, |i| i + 1);
    let mut usage = UsageSnapshot::default();
    for step in &steps[start.min(steps.len())..] {
        match step.get("type").and_then(Value::as_str) {
            Some("assistant") => {
                let Some(message) = step.get("message") else { continue };
                if !message.get("content").is_some_and(Value::is_array) {
                    continue;
                }
                if let Some(model) = message.get("model").and_then(Value::as_str).filter(|m| !m.is_empty()) {
                    usage.model = Some(model.to_string());
                }
                if let Some(raw) = message.get("usage").filter(|u| u.is_object()) {
                    let input = int(raw.get("input_tokens")).unwrap_or(0);
                    let output = int(raw.get("output_tokens")).unwrap_or(0);
                    let cache_read = int(raw.get("cache_read_input_tokens")).unwrap_or(0);
                    let cache_create = int(raw.get("cache_creation_input_tokens")).unwrap_or(0);
                    let total = input + cache_read + cache_create;
                    if total > 0 {
                        usage.input_tokens = Some(input);
                        usage.cache_read_tokens = Some(cache_read);
                        usage.cache_create_tokens = Some(cache_create);
                        usage.context_used_tokens = Some(total);
                        usage.context_window_tokens = Some(claude_context_window(usage.model.as_deref(), total));
                    }
                    if output > 0 {
                        usage.output_tokens = Some(usage.output_tokens.unwrap_or(0) + output);
                    }
                }
            }
            Some("system") => {
                if step.get("subtype").and_then(Value::as_str) == Some("turn_duration") {
                    if let Some(ms) = step.get("durationMs").and_then(Value::as_f64).filter(|ms| *ms > 0.0) {
                        usage.turn_duration_seconds = Some(ms / 1000.0);
                    }
                }
            }
            _ => {}
        }
    }
    non_empty(usage)
}

/// `parseCodexRateLimitWindow`.
fn codex_quota_window(raw: Option<&Value>) -> Option<QuotaWindow> {
    let raw = raw?;
    let used = raw.get("used_percent").and_then(Value::as_f64)?;
    let minutes = int(raw.get("window_minutes")).filter(|m| *m > 0)?;
    let resets_at = raw
        .get("resets_at")
        .and_then(Value::as_f64)
        .filter(|ts| *ts > 0.0)
        .and_then(|ts| Utc.timestamp_millis_opt((ts * 1000.0) as i64).single());
    Some(QuotaWindow { window_minutes: minutes, used_percent: (used.round() as i64).clamp(0, 100), resets_at })
}

/// Codex and TRAE CLI rollouts: the model of the turn context, the last `token_count`'s token
/// use and context window, and its plan windows (primary, secondary).
pub fn codex_usage(steps: &[Value]) -> Option<UsageSnapshot> {
    let mut usage = UsageSnapshot::default();
    for step in steps {
        let Some(kind) = step.get("type").and_then(Value::as_str) else { continue };
        let payload = step.get("payload").unwrap_or(step);
        match kind {
            "event_msg" if payload.get("type").and_then(Value::as_str) == Some("token_count") => {
                if let Some(info) = payload.get("info").filter(|i| i.is_object()) {
                    if let Some(last) = info.get("last_token_usage").filter(|l| l.is_object()) {
                        let input = int(last.get("input_tokens")).unwrap_or(0);
                        let cached = int(last.get("cached_input_tokens")).unwrap_or(0);
                        let output = int(last.get("output_tokens")).unwrap_or(0);
                        let total = int(last.get("total_tokens")).unwrap_or(input + output);
                        if input > 0 || output > 0 {
                            usage.input_tokens = Some(input);
                            usage.cache_read_tokens = Some(cached);
                            usage.output_tokens = Some(output);
                            usage.context_used_tokens = Some(total);
                        }
                    }
                    if let Some(window) = int(info.get("model_context_window")).filter(|w| *w > 0) {
                        usage.context_window_tokens = Some(window);
                    }
                }
                if let Some(limits) = payload.get("rate_limits").filter(|l| l.is_object()) {
                    let windows: Vec<QuotaWindow> = [limits.get("primary"), limits.get("secondary")]
                        .into_iter()
                        .filter_map(codex_quota_window)
                        .collect();
                    if !windows.is_empty() {
                        usage.quota_windows = windows;
                    }
                }
            }
            "turn_context" | "session_meta" => {
                if let Some(model) = payload.get("model").and_then(Value::as_str).filter(|m| !m.is_empty()) {
                    usage.model = Some(model.to_string());
                }
            }
            _ => {}
        }
    }
    non_empty(usage)
}

/// A Codex / TRAE thread on the hosted app-server: the model the thread runs on and its latest
/// model call's tokens as the app-server reports them (`thread/tokenUsage/updated`:
/// `{last: {totalTokens, inputTokens, cachedInputTokens, outputTokens}, modelContextWindow}`),
/// which is what Fugue Agents shows for the thread. `record` is what the thread's own rollout says
/// (`codex_usage`): it supplies what the app-server has not reported, the plan limits above all.
pub fn hosted_thread_usage(model: Option<&str>, token_usage: Option<&Value>, record: Option<UsageSnapshot>) -> Option<UsageSnapshot> {
    let mut usage = record.unwrap_or_default();
    if let Some(model) = model.map(str::trim).filter(|m| !m.is_empty()) {
        usage.model = Some(model.to_string());
    }
    if let Some(reported) = token_usage {
        if let Some(last) = reported.get("last").filter(|l| l.is_object()) {
            let input = int(last.get("inputTokens")).unwrap_or(0);
            let output = int(last.get("outputTokens")).unwrap_or(0);
            if input > 0 || output > 0 {
                usage.input_tokens = Some(input);
                usage.cache_read_tokens = Some(int(last.get("cachedInputTokens")).unwrap_or(0));
                usage.output_tokens = Some(output);
                usage.context_used_tokens = Some(int(last.get("totalTokens")).unwrap_or(input + output));
            }
        }
        if let Some(window) = int(reported.get("modelContextWindow")).filter(|w| *w > 0) {
            usage.context_window_tokens = Some(window);
        }
    }
    non_empty(usage)
}

/// `AntigravityTranscriptRenderer.unwrapUserRequest` is empty: the text inside
/// `<USER_REQUEST>…</USER_REQUEST>`, else the whole content.
fn antigravity_prompt_is_empty(content: &str) -> bool {
    if let Some(start) = content.find("<USER_REQUEST>") {
        let rest = &content[start + "<USER_REQUEST>".len()..];
        if let Some(end) = rest.find("</USER_REQUEST>") {
            return rest[..end].trim().is_empty();
        }
    }
    content.trim().is_empty()
}

/// Antigravity: the planner's model, its input (with cache reads) and the turn's summed output.
pub fn antigravity_usage(steps: &[Value]) -> Option<UsageSnapshot> {
    let mut usage = UsageSnapshot::default();
    for step in steps {
        match step.get("type").and_then(Value::as_str) {
            Some("USER_INPUT") => {
                let content = step.get("content").and_then(Value::as_str).unwrap_or("");
                if !antigravity_prompt_is_empty(content) {
                    usage.output_tokens = None;
                }
            }
            Some("PLANNER_RESPONSE") => {
                if let Some(model) = step.get("model").and_then(Value::as_str).filter(|m| !m.is_empty()) {
                    usage.model = Some(model.to_string());
                }
                let input = int(step.get("input_tokens")).unwrap_or(0);
                let cache_read = int(step.get("cache_read_tokens")).unwrap_or(0);
                let output = int(step.get("output_tokens")).unwrap_or(0);
                if input > 0 || cache_read > 0 {
                    usage.input_tokens = Some(input + cache_read);
                    usage.cache_read_tokens = Some(cache_read);
                }
                if output > 0 {
                    usage.output_tokens = Some(usage.output_tokens.unwrap_or(0) + output);
                }
            }
            _ => {}
        }
    }
    non_empty(usage)
}

#[cfg(test)]
mod tests {

    /// The window Deck shows (`claudeContextWindow`): Claude's log names a 1M model without the
    /// `[1m]` of its settings, so Opus / Sonnet / Fable 5 on count as 1M, as does usage past 200K.
    #[test]
    fn a_claude_5_model_has_a_1m_window_like_deck_shows() {
        let record = |model: &str, input: i64| {
            json!({"type": "assistant", "message": {"model": model, "content": [{"type": "text", "text": "ok"}],
                   "usage": {"input_tokens": input, "output_tokens": 10}}})
        };
        let window = |model: &str, input: i64| claude_usage(&[record(model, input)]).unwrap().context_window_tokens;
        assert_eq!(window("claude-opus-5-5", 120_000), Some(1_000_000));
        assert_eq!(window("claude-fable-5-2", 1_000), Some(1_000_000));
        assert_eq!(window("claude-sonnet-4-6", 120_000), Some(200_000));
        assert_eq!(window("claude-sonnet-4-6[1m]", 1_000), Some(1_000_000));
        assert_eq!(window("claude-sonnet-4-6", 250_000), Some(1_000_000), "past 200K it cannot be a 200K window");
    }

    use super::*;
    use serde_json::json;

    #[test]
    fn claude_reads_model_context_and_turn_duration() {
        let steps = vec![
            json!({"type": "user", "message": {"role": "user", "content": "Summarize the build error"}}),
            json!({"type": "assistant", "message": {
                "role": "assistant", "model": "claude-sonnet-4-6-20260201", "stop_reason": "end_turn",
                "usage": {"input_tokens": 1200, "cache_read_input_tokens": 42000, "cache_creation_input_tokens": 1800, "output_tokens": 640},
                "content": [{"type": "text", "text": "The compiler missed an import."}]
            }}),
            json!({"type": "system", "subtype": "turn_duration", "durationMs": 4250}),
        ];
        let usage = claude_usage(&steps).unwrap();
        assert_eq!(usage.model.as_deref(), Some("claude-sonnet-4-6-20260201"));
        assert_eq!(usage.input_tokens, Some(1200));
        assert_eq!(usage.cache_read_tokens, Some(42_000));
        assert_eq!(usage.cache_create_tokens, Some(1800));
        assert_eq!(usage.output_tokens, Some(640));
        assert_eq!(usage.context_used_tokens, Some(45_000));
        assert_eq!(usage.context_window_tokens, Some(200_000));
        assert_eq!(usage.context_percent(), Some(23));
        assert!((usage.turn_duration_seconds.unwrap() - 4.25).abs() < 0.01);
    }

    #[test]
    fn claude_counts_only_the_latest_turn_and_sums_its_output() {
        let assistant = |model: &str, input: i64, output: i64| {
            json!({"type": "assistant", "message": {"model": model, "usage": {"input_tokens": input, "output_tokens": output}, "content": []}})
        };
        let steps = vec![
            json!({"type": "user", "message": {"content": "first"}}),
            assistant("claude-opus-4-6[1m]", 900_000, 5_000),
            json!({"type": "user", "message": {"content": "second"}}),
            assistant("claude-opus-4-6[1m]", 100_000, 300),
            json!({"type": "user", "message": {"content": [{"type": "tool_result", "content": "ok"}]}}),
            json!({"type": "user", "isMeta": true, "message": {"content": "meta"}}),
            json!({"type": "user", "message": {"content": "<command-name>/model</command-name>"}}),
            assistant("claude-opus-4-6[1m]", 120_000, 200),
        ];
        let usage = claude_usage(&steps).unwrap();
        assert_eq!(usage.output_tokens, Some(500), "the latest turn's outputs, after tool results and echoes");
        assert_eq!(usage.context_used_tokens, Some(120_000));
        assert_eq!(usage.context_window_tokens, Some(1_000_000));
        assert_eq!(usage.context_percent(), Some(12));
        assert_eq!(claude_usage(&[json!({"type": "user", "message": {"content": "hi"}})]), None);
    }

    #[test]
    fn codex_reads_token_count_and_quota_windows() {
        let future5h = 1_800_000_000 + 3 * 3600 + 25 * 60;
        let past = 1_800_000_000 - 300;
        let steps = vec![
            json!({"type": "session_meta", "payload": {"id": "s-codex-1", "model": "gpt-5.4"}}),
            json!({"type": "event_msg", "payload": {"type": "user_message", "message": "Check tests"}}),
            json!({"type": "event_msg", "payload": {"type": "agent_message", "message": "All 12 tests passed."}}),
            json!({"type": "event_msg", "payload": {"type": "token_count",
                "info": {"last_token_usage": {"input_tokens": 30000, "cached_input_tokens": 12000, "output_tokens": 1500, "total_tokens": 31500}, "model_context_window": 272000},
                "rate_limits": {"primary": {"used_percent": 34.6, "window_minutes": 300, "resets_at": future5h},
                                "secondary": {"used_percent": 82, "window_minutes": 10080, "resets_at": past}}}}),
            json!({"type": "event_msg", "payload": {"type": "task_complete"}}),
        ];
        let usage = codex_usage(&steps).unwrap();
        assert_eq!(usage.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(usage.context_used_tokens, Some(31_500));
        assert_eq!(usage.context_window_tokens, Some(272_000));
        assert_eq!(usage.quota_windows.len(), 2);
        let window = |window_minutes, used_percent, at| QuotaWindow { window_minutes, used_percent, resets_at: DateTime::from_timestamp(at, 0) };
        assert_eq!(usage.quota_windows, [window(300, 35, future5h), window(10_080, 82, past)]);
    }

    #[test]
    fn codex_turn_context_and_a_missing_total_count() {
        let steps = vec![
            json!({"type": "turn_context", "payload": {"model": "gpt-5.4"}}),
            json!({"type": "event_msg", "payload": {"type": "token_count",
                "info": {"last_token_usage": {"input_tokens": 20000, "cached_input_tokens": 10000, "output_tokens": 1000}, "model_context_window": 200000},
                "rate_limits": {"primary": {"used_percent": 15.0, "window_minutes": 300}, "secondary": {"used_percent": 22.0, "window_minutes": 0}}}}),
        ];
        let usage = codex_usage(&steps).unwrap();
        assert_eq!(usage.context_used_tokens, Some(21_000), "input + output without total_tokens");
        assert_eq!(usage.context_percent(), Some(11));
        assert_eq!(usage.quota_windows.len(), 1, "a window without minutes is dropped");
        assert_eq!(usage.quota_windows[0].used_percent, 15);
        assert_eq!(usage.quota_windows[0].resets_at, None);
        assert_eq!(codex_usage(&[json!({"type": "event_msg", "payload": {"type": "agent_message", "message": "x"}})]), None);
    }

    #[test]
    fn antigravity_reads_planner_tokens_and_resets_output_per_turn() {
        let steps = vec![
            json!({"step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>explain</USER_REQUEST>"}),
            json!({"step_index": 2, "type": "PLANNER_RESPONSE", "model": "gemini-4-neon-xhigh", "input_tokens": 2500, "cache_read_tokens": 160000, "output_tokens": 1200, "content": "Here is the explanation."}),
        ];
        let usage = antigravity_usage(&steps).unwrap();
        assert_eq!(usage.model.as_deref(), Some("gemini-4-neon-xhigh"));
        assert_eq!(usage.input_tokens, Some(162_500));
        assert_eq!(usage.cache_read_tokens, Some(160_000));
        assert_eq!(usage.output_tokens, Some(1200));
        assert_eq!((usage.context_used_tokens, usage.quota_windows.len(), usage.turn_duration_seconds), (None, 0, None));

        let mut more = steps.clone();
        more.push(json!({"type": "USER_INPUT", "content": "<USER_REQUEST>again</USER_REQUEST>"}));
        more.push(json!({"type": "PLANNER_RESPONSE", "output_tokens": 30}));
        assert_eq!(antigravity_usage(&more).unwrap().output_tokens, Some(30));
    }

    #[test]
    fn a_hosted_thread_shows_the_app_servers_model_and_tokens_with_its_records_limits() {
        let reported = json!({
            "total": {"totalTokens": 900_000, "inputTokens": 880_000, "outputTokens": 20_000},
            "last": {"totalTokens": 120_000, "inputTokens": 118_000, "cachedInputTokens": 100_000, "outputTokens": 2_000, "reasoningOutputTokens": 500},
            "modelContextWindow": 400_000,
        });
        // The app-server alone: the model the thread runs on and its latest call.
        let live = hosted_thread_usage(Some("gemini-4-neon"), Some(&reported), None).unwrap();
        assert_eq!(live.model.as_deref(), Some("gemini-4-neon"));
        assert_eq!((live.input_tokens, live.cache_read_tokens, live.output_tokens), (Some(118_000), Some(100_000), Some(2_000)));
        assert_eq!(live.context_percent(), Some(30));
        assert!(live.quota_windows.is_empty());

        // With the thread's rollout: its plan limits, under the app-server's model and tokens
        // (the rollout still names the model of the turn before a `/model`).
        let record = codex_usage(&[
            json!({"type": "turn_context", "payload": {"model": "gpt-6.3-astra"}}),
            json!({"type": "event_msg", "payload": {"type": "token_count",
                "info": {"last_token_usage": {"input_tokens": 1000, "output_tokens": 10, "total_tokens": 1010}, "model_context_window": 10_000},
                "rate_limits": {"primary": {"used_percent": 4.0, "window_minutes": 300, "resets_in_seconds": 600}}}}),
        ]);
        assert_eq!(record.as_ref().and_then(|r| r.model.as_deref()), Some("gpt-6.3-astra"));
        let both = hosted_thread_usage(Some("gemini-4-neon"), Some(&reported), record.clone()).unwrap();
        assert_eq!(both.model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(both.context_percent(), Some(30));
        assert_eq!(both.quota_windows.len(), 1);

        // Before the app-server reports tokens (a thread just resumed), the record's stand.
        let resumed = hosted_thread_usage(Some("gemini-4-neon"), None, record).unwrap();
        assert_eq!(resumed.model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(resumed.context_percent(), Some(10));
        // A thread the app-server has said nothing of yet has no footer line.
        assert_eq!(hosted_thread_usage(None, None, None), None);
        assert_eq!(hosted_thread_usage(Some("  "), Some(&json!({"last": {"inputTokens": 0, "outputTokens": 0}})), None), None);
    }

    #[test]
    fn records_are_read_from_their_file_and_unknown_sources_have_none() {
        let dir = std::env::temp_dir().join(format!("fugue-usage-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rollout.jsonl");
        let lines = [
            json!({"type": "turn_context", "payload": {"model": "gpt-5.4"}}).to_string(),
            "not json".to_string(),
            json!({"type": "event_msg", "payload": {"type": "token_count", "info": {"last_token_usage": {"input_tokens": 1000, "output_tokens": 10, "total_tokens": 1010}, "model_context_window": 10000}}}).to_string(),
        ];
        std::fs::write(&path, lines.join("\n")).unwrap();
        let usage = read_usage("track_a_codex", &path).unwrap();
        assert_eq!(usage.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(usage.context_percent(), Some(10));
        assert_eq!(read_usage("track_a_cursor", &path), None);
        assert_eq!(read_usage("track_a_codex", &dir.join("missing.jsonl")), None);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
