//! What Claude Code and Antigravity report on their status line, as the card footer uses it.
//!
//! `fugue __internal statusline` (the agent's `statusLine` command) writes each report to
//! `<dir>/<pane key>/latest.json`; this is the reader (`AgentStatuslineCache`,
//! `AgentStatuslineSnapshot` and `FeishuBridgeSyncEngine.mergeUsage` in the app). The agent
//! hands these numbers over itself, and nothing here is read off the terminal's screen.
//!
//! In the footer the agent's own record comes first for the model and the plan limits, and the
//! status line first for the context: its percentage and its window size are the agent's own
//! count, where the record only allows a guess at the window.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use chrono::{TimeZone, Utc};
use parking_lot::Mutex;
use serde::Deserialize;

use crate::usage::{QuotaWindow, UsageSnapshot};

/// A report older than this says nothing about the session now (`staleTTLMs`).
pub const STALE_TTL_MS: i64 = 10 * 60 * 1000;
/// The writer skips an unchanged report for this long (`writeDedupeMs`), so a window that ends
/// "in N seconds" is given as much grace.
pub const WRITE_DEDUPE_MS: i64 = 30 * 1000;

/// One plan limit (`AgentStatuslineQuotaWindow`).
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StatuslineWindow {
    pub window_minutes: i64,
    pub used_percent: f64,
    #[serde(default)]
    pub resets_at_ms: Option<i64>,
    pub reset_relative: bool,
}

/// One stored report (`AgentStatuslineSnapshot`, the JSON the CLI writes).
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StatuslineSnapshot {
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub context_percent: Option<f64>,
    #[serde(default)]
    pub context_window_tokens: Option<i64>,
    #[serde(default)]
    pub five_hour: Option<StatuslineWindow>,
    #[serde(default)]
    pub seven_day: Option<StatuslineWindow>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub model_display_name: Option<String>,
    #[serde(default, rename = "sessionID")]
    pub session_id: Option<String>,
    #[serde(default)]
    pub transcript_path: Option<String>,
    /// The reasoning level's id, as the CLI read it from the payload.
    #[serde(default)]
    pub effort: Option<String>,
    /// Tokens in the context, as the payload counts them.
    #[serde(default)]
    pub context_used_tokens: Option<i64>,
    pub timestamp_ms: i64,
}

impl StatuslineSnapshot {
    /// Without the limits whose window has ended (`pruningExpiredWindows`).
    pub fn pruning_expired_windows(mut self, now_ms: i64) -> Self {
        let now = now_ms.max(self.timestamp_ms);
        let expired = |window: &StatuslineWindow| {
            let Some(resets_at) = window.resets_at_ms else { return false };
            let grace = if window.reset_relative && resets_at > self.timestamp_ms { WRITE_DEDUPE_MS } else { 0 };
            resets_at <= now - grace
        };
        if self.five_hour.as_ref().is_some_and(expired) {
            self.five_hour = None;
        }
        if self.seven_day.as_ref().is_some_and(expired) {
            self.seven_day = None;
        }
        self
    }
}

/// The directory key of a terminal: its UUID in lower case (`normalizedPaneKey`).
pub fn pane_key(block_id: &str) -> Option<String> {
    let raw = block_id.trim();
    let raw = raw.strip_prefix("block:").unwrap_or(raw);
    // Foundation's UUID reads only the 8-4-4-4-12 form.
    let dashes = [8, 13, 18, 23];
    let well_formed = raw.len() == 36
        && raw.bytes().enumerate().all(|(i, b)| if dashes.contains(&i) { b == b'-' } else { b.is_ascii_hexdigit() });
    well_formed.then(|| raw.to_lowercase())
}

fn snapshot_path(dir: &Path, pane_key: &str) -> PathBuf {
    dir.join(pane_key).join("latest.json")
}

#[cfg(unix)]
type Fingerprint = (u64, i64, i64, u64);
#[cfg(not(unix))]
type Fingerprint = (u64, Option<std::time::SystemTime>);

fn fingerprint(meta: &std::fs::Metadata) -> Fingerprint {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (meta.ino(), meta.mtime(), meta.mtime_nsec(), meta.len())
    }
    #[cfg(not(unix))]
    {
        (meta.len(), meta.modified().ok())
    }
}

type Cache = Mutex<HashMap<PathBuf, (Fingerprint, Option<StatuslineSnapshot>)>>;

fn cache() -> &'static Cache {
    static CACHE: OnceLock<Cache> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The terminal's latest report when it is under ten minutes old, its ended limits removed
/// (`readFresh`). The file is parsed again only when it changed.
pub fn read_fresh(dir: &Path, pane_key: &str, now_ms: i64) -> Option<StatuslineSnapshot> {
    let path = snapshot_path(dir, pane_key);
    let Ok(meta) = std::fs::metadata(&path) else {
        cache().lock().remove(&path);
        return None;
    };
    let stamp = fingerprint(&meta);
    let cached = cache().lock().get(&path).filter(|(seen, _)| *seen == stamp).map(|(_, snapshot)| snapshot.clone());
    let snapshot = match cached {
        Some(snapshot) => snapshot,
        None => {
            let decoded = std::fs::read(&path).ok().and_then(|data| serde_json::from_slice::<StatuslineSnapshot>(&data).ok());
            let mut cache = cache().lock();
            if cache.len() >= 256 {
                cache.clear();
            }
            cache.insert(path, (stamp, decoded.clone()));
            decoded
        }
    }?;
    (snapshot.timestamp_ms >= now_ms - STALE_TTL_MS).then(|| snapshot.pruning_expired_windows(now_ms))
}

/// Forgets a terminal's report: the file, or its whole folder when the terminal is gone.
pub fn remove(dir: &Path, pane_key: &str, remove_directory: bool) {
    let path = snapshot_path(dir, pane_key);
    cache().lock().remove(&path);
    if remove_directory {
        let _ = std::fs::remove_dir_all(dir.join(pane_key));
    } else {
        let _ = std::fs::remove_file(path);
    }
}

fn alphanumeric_tokens(raw: &str) -> Vec<String> {
    raw.to_lowercase()
        .split(|c: char| !(c.is_ascii_digit() || c.is_ascii_lowercase()))
        .filter(|token| !token.is_empty())
        .map(str::to_string)
        .collect()
}

fn normalize_antigravity_model_key(raw: &str) -> String {
    const EFFORT_SUFFIXES: [&str; 6] = ["low", "medium", "high", "xhigh", "max", "thinking"];
    let mut tokens = alphanumeric_tokens(raw);
    while tokens.len() > 1 && tokens.last().is_some_and(|last| EFFORT_SUFFIXES.contains(&last.as_str())) {
        tokens.pop();
    }
    if tokens.len() >= 3 && tokens[0] == "gemini" && tokens[1] == "pro" && tokens[2] == "orchestrator" {
        tokens.drain(..2);
    } else if tokens.len() >= 2 && tokens[0] == "gemini" && tokens[1] == "orchestrator" {
        tokens.remove(0);
    }
    if tokens == ["orchestrator", "g1", "pro"] {
        return "orchestrator argon".to_string();
    }
    tokens.join(" ")
}

/// The family a Claude model's id or title names (`opus`), when it names one.
pub(crate) fn claude_model_family(raw: &str) -> Option<&'static str> {
    let mut cleaned = raw.trim();
    if cleaned.ends_with(']') {
        if let Some(open) = cleaned.rfind('[') {
            cleaned = cleaned[..open].trim();
        }
    }
    let lower = cleaned.to_lowercase();
    if lower.is_empty() || ["default", "auto", "opusplan"].contains(&lower.as_str()) {
        return None;
    }
    let tokens = alphanumeric_tokens(&lower);
    let mut matches = ["fable", "opus", "sonnet", "haiku"].into_iter().filter(|family| tokens.iter().any(|t| t == family));
    match (matches.next(), matches.next()) {
        (Some(family), None) => Some(family),
        _ => None,
    }
}

/// Whether a report can be about the model the record names (`isModelCompatible`): yes when
/// either side names none, so a session whose record has no model keeps its numbers.
pub fn is_model_compatible(agent: &str, snapshot_model: Option<&str>, snapshot_display_name: Option<&str>, expected_model: Option<&str>) -> bool {
    let expected = expected_model.map(str::trim).unwrap_or("");
    if expected.is_empty() {
        return true;
    }
    let candidates: Vec<&str> =
        [snapshot_model, snapshot_display_name].into_iter().flatten().map(str::trim).filter(|s| !s.is_empty()).collect();
    if candidates.is_empty() {
        return true;
    }
    for candidate in candidates {
        if candidate.to_lowercase() == expected.to_lowercase() {
            return true;
        }
        if agent == "agy" {
            let (a, b) = (normalize_antigravity_model_key(candidate), normalize_antigravity_model_key(expected));
            if !a.is_empty() && a == b {
                return true;
            }
        } else {
            match (claude_model_family(candidate), claude_model_family(expected)) {
                (Some(a), Some(b)) => {
                    if a == b {
                        return true;
                    }
                }
                _ => return true,
            }
        }
    }
    false
}

/// The record's usage with a fresh status line report laid over it (`mergeUsage`). The report is
/// left out when it is another agent's, another session's, about another model, or stale.
///
/// What wins: the record's model (the report fills it in only when the record has none) and the
/// record's plan limits (the report's 5-hour and 7-day limits only when the record has none);
/// the report's context percentage and context window size.
pub fn merge_usage(
    base: Option<UsageSnapshot>,
    snapshot: Option<&StatuslineSnapshot>,
    agent: Option<&str>,
    active_session_id: &str,
    now_ms: i64,
) -> Option<UsageSnapshot> {
    let (Some(snapshot), Some(agent)) = (snapshot, agent.filter(|a| matches!(*a, "claude" | "agy"))) else {
        return base;
    };
    if snapshot.agent.as_deref().map(|a| a.trim().to_lowercase()).is_some_and(|a| !a.is_empty() && a != agent) {
        return base;
    }
    if snapshot.session_id.as_deref().map(str::trim).is_some_and(|id| !id.is_empty() && !active_session_id.is_empty() && id != active_session_id) {
        return base;
    }
    let expected = base.as_ref().and_then(|u| u.model.as_deref());
    if !is_model_compatible(agent, snapshot.model.as_deref(), snapshot.model_display_name.as_deref(), expected) {
        return base;
    }
    if snapshot.timestamp_ms < now_ms - STALE_TTL_MS {
        return base;
    }
    let fresh = snapshot.clone().pruning_expired_windows(now_ms);
    let mut merged = base.unwrap_or_default();
    if merged.model.as_deref().map(str::trim).is_none_or(str::is_empty) {
        merged.model = fresh.model.clone().or(fresh.model_display_name.clone());
    }
    if let Some(percent) = fresh.context_percent {
        merged.reported_context_percent = Some((percent.round() as i64).clamp(0, 100));
    }
    if let Some(window) = fresh.context_window_tokens.filter(|w| *w > 0) {
        merged.context_window_tokens = Some(window);
    }
    if merged.quota_windows.is_empty() {
        for window in [fresh.five_hour.as_ref(), fresh.seven_day.as_ref()].into_iter().flatten() {
            merged.quota_windows.push(QuotaWindow {
                window_minutes: window.window_minutes,
                used_percent: (window.used_percent.round() as i64).clamp(0, 100),
                resets_at: window.resets_at_ms.filter(|ms| *ms > 0).and_then(|ms| Utc.timestamp_millis_opt(ms).single()),
            });
        }
    }
    (!merged.is_empty()).then_some(merged)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const NOW: i64 = 1_800_000_000_000;

    fn snapshot(value: serde_json::Value) -> StatuslineSnapshot {
        serde_json::from_value(value).unwrap()
    }

    fn claude_report() -> StatuslineSnapshot {
        snapshot(json!({
            "agent": "claude", "contextPercent": 41.6, "contextWindowTokens": 1000000,
            "fiveHour": {"windowMinutes": 300, "usedPercent": 12.4, "resetsAtMs": NOW + 3_600_000, "resetRelative": false},
            "sevenDay": {"windowMinutes": 10080, "usedPercent": 55.5, "resetRelative": false},
            "model": "claude-opus-4-8", "modelDisplayName": "Opus 4.8", "sessionID": "s-1", "timestampMs": NOW - 5_000
        }))
    }

    #[test]
    fn the_pane_key_is_the_terminals_uuid_in_lower_case() {
        assert_eq!(pane_key("block:6F1E7B0A-2C3D-4E5F-8A9B-0C1D2E3F4A5B").as_deref(), Some("6f1e7b0a-2c3d-4e5f-8a9b-0c1d2e3f4a5b"));
        assert_eq!(pane_key(" 6f1e7b0a-2c3d-4e5f-8a9b-0c1d2e3f4a5b ").as_deref(), Some("6f1e7b0a-2c3d-4e5f-8a9b-0c1d2e3f4a5b"));
        assert_eq!(pane_key("block:agent-1"), None);
        assert_eq!(pane_key("block:6f1e7b0a2c3d4e5f8a9b0c1d2e3f4a5b"), None);
        assert_eq!(pane_key("../../etc"), None);
    }

    #[test]
    fn the_report_wins_for_the_context_and_the_record_for_the_model_and_limits() {
        let record = UsageSnapshot {
            model: Some("claude-opus-4-8".into()),
            context_used_tokens: Some(150_000),
            context_window_tokens: Some(200_000),
            quota_windows: vec![QuotaWindow { window_minutes: 300, used_percent: 80, resets_at: None }],
            ..UsageSnapshot::default()
        };
        let merged = merge_usage(Some(record.clone()), Some(&claude_report()), Some("claude"), "s-1", NOW).unwrap();
        assert_eq!(merged.model.as_deref(), Some("claude-opus-4-8"));
        assert_eq!(merged.reported_context_percent, Some(42));
        assert_eq!(merged.context_percent(), Some(42), "not the 75% the record's guess gives");
        assert_eq!(merged.context_window_tokens, Some(1_000_000));
        assert_eq!(merged.quota_windows, record.quota_windows, "the record's limits stay");
    }

    #[test]
    fn a_record_without_a_model_or_limits_takes_the_reports() {
        let merged = merge_usage(None, Some(&claude_report()), Some("claude"), "", NOW).unwrap();
        assert_eq!(merged.model.as_deref(), Some("claude-opus-4-8"));
        assert_eq!(merged.reported_context_percent, Some(42));
        assert_eq!(merged.quota_windows.len(), 2);
        assert_eq!((merged.quota_windows[0].window_minutes, merged.quota_windows[0].used_percent), (300, 12));
        assert_eq!(merged.quota_windows[0].resets_at, Utc.timestamp_millis_opt(NOW + 3_600_000).single());
        assert_eq!((merged.quota_windows[1].window_minutes, merged.quota_windows[1].used_percent), (10080, 56));
        assert_eq!(merged.quota_windows[1].resets_at, None);
        // Only a display name: that is the model shown.
        let mut named = claude_report();
        named.model = None;
        assert_eq!(merge_usage(None, Some(&named), Some("claude"), "", NOW).unwrap().model.as_deref(), Some("Opus 4.8"));
    }

    #[test]
    fn a_report_of_another_agent_session_or_model_or_an_old_one_is_left_out() {
        let record = Some(UsageSnapshot { model: Some("claude-opus-4-8".into()), ..UsageSnapshot::default() });
        let report = claude_report();
        let unchanged = |merged: Option<UsageSnapshot>| assert_eq!(merged, record);
        unchanged(merge_usage(record.clone(), Some(&report), Some("agy"), "s-1", NOW));
        unchanged(merge_usage(record.clone(), Some(&report), Some("codex"), "s-1", NOW));
        unchanged(merge_usage(record.clone(), Some(&report), None, "s-1", NOW));
        unchanged(merge_usage(record.clone(), Some(&report), Some("claude"), "s-2", NOW));
        unchanged(merge_usage(record.clone(), Some(&report), Some("claude"), "s-1", NOW + STALE_TTL_MS));
        unchanged(merge_usage(record.clone(), None, Some("claude"), "s-1", NOW));
        let mut sonnet = report.clone();
        sonnet.model = Some("claude-sonnet-5".into());
        sonnet.model_display_name = Some("Sonnet 5".into());
        unchanged(merge_usage(record.clone(), Some(&sonnet), Some("claude"), "s-1", NOW));
        // No session known on either side: the report counts.
        assert!(merge_usage(record.clone(), Some(&report), Some("claude"), "", NOW).unwrap().reported_context_percent.is_some());
    }

    #[test]
    fn models_are_compared_by_family() {
        assert!(is_model_compatible("claude", Some("claude-opus-4-8[1m]"), None, Some("claude-opus-4-8")));
        assert!(is_model_compatible("claude", Some("claude-opus-4-7"), Some("Opus"), Some("claude-opus-4-8")));
        assert!(!is_model_compatible("claude", Some("claude-haiku-4-5"), Some("Haiku 4.5"), Some("claude-opus-4-8")));
        assert!(is_model_compatible("claude", Some("default"), None, Some("claude-opus-4-8")), "an unknown family is not a mismatch");
        assert!(is_model_compatible("claude", None, None, Some("claude-opus-4-8")));
        assert!(is_model_compatible("claude", Some("claude-haiku-4-5"), None, None));
        assert!(is_model_compatible("agy", Some("Gemini 3 Pro (High)"), None, Some("gemini-3-pro")));
        assert!(!is_model_compatible("agy", Some("gemini-3-flash"), None, Some("gemini-3-pro")));
    }

    #[test]
    fn limits_whose_window_ended_are_dropped() {
        let mut report = claude_report();
        report.five_hour.as_mut().unwrap().resets_at_ms = Some(NOW - 1);
        let pruned = report.clone().pruning_expired_windows(NOW);
        assert!(pruned.five_hour.is_none());
        assert!(pruned.seven_day.is_some(), "no deadline: kept");
        // "Resets in N seconds" was still ahead when written: thirty seconds of grace.
        let mut relative = claude_report();
        relative.five_hour = Some(StatuslineWindow { window_minutes: 300, used_percent: 1.0, resets_at_ms: Some(NOW - 10_000), reset_relative: true });
        relative.timestamp_ms = NOW - 20_000;
        assert!(relative.clone().pruning_expired_windows(NOW).five_hour.is_some());
        assert!(relative.pruning_expired_windows(NOW + 30_000).five_hour.is_none());
    }

    #[test]
    fn the_latest_report_is_read_from_the_terminals_folder_until_it_is_stale() {
        let dir = std::env::temp_dir().join(format!("fugue-statusline-read-{}", uuid::Uuid::new_v4()));
        let key = "6f1e7b0a-2c3d-4e5f-8a9b-0c1d2e3f4a5b";
        assert_eq!(read_fresh(&dir, key, NOW), None);
        std::fs::create_dir_all(dir.join(key)).unwrap();
        let file = dir.join(key).join("latest.json");
        std::fs::write(&file, r#"{"agent":"claude","contextPercent":12.5,"contextWindowTokens":200000,"model":"claude-opus-4-8","timestampMs":1799999990000}"#).unwrap();
        let report = read_fresh(&dir, key, NOW).unwrap();
        assert_eq!(report.context_percent, Some(12.5));
        assert_eq!(report.context_window_tokens, Some(200_000));
        assert_eq!(read_fresh(&dir, key, NOW), Some(report), "the cached reading");
        assert_eq!(read_fresh(&dir, key, NOW + STALE_TTL_MS), None, "ten minutes on it says nothing");
        // A report that cannot be read is no report.
        std::fs::write(&file, r#"{"agent":"claude"}"#).unwrap();
        assert_eq!(read_fresh(&dir, key, NOW), None);
        std::fs::write(&file, r#"{"timestampMs":1799999999000,"fiveHour":{"windowMinutes":300,"usedPercent":3,"resetRelative":false}}"#).unwrap();
        assert_eq!(read_fresh(&dir, key, NOW).unwrap().five_hour.unwrap().used_percent, 3.0);
        remove(&dir, key, false);
        assert_eq!(read_fresh(&dir, key, NOW), None);
        assert!(dir.join(key).exists());
        remove(&dir, key, true);
        assert!(!dir.join(key).exists());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
