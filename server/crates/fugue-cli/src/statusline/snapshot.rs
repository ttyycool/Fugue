//! `AgentStatuslineSnapshot`: what a status line payload says about one terminal's agent (model,
//! context window, 5-hour and 7-day quota), as kept in `latest.json`.
//!
//! The stored JSON is the Swift `Codable` form (camel-case keys, absent when nil), because the
//! Mac app's footer reader and the server's bridge both read the file this CLI writes.

use serde_json::{Map, Value};
use std::collections::BTreeMap;

/// A snapshot older than this is not shown (`staleTTLMs`).
pub const STALE_TTL_MS: i64 = 10 * 60 * 1000;
/// An unchanged snapshot is not rewritten within this time (`writeDedupeMs`).
pub const WRITE_DEDUPE_MS: i64 = 30 * 1000;
const RELATIVE_RESET_JITTER_MS: i64 = 1000;

const GEMINI_CODENAME_VARIANTS: [&str; 5] = ["argon", "neon", "helium", "hydrogen", "carbon"];
const GEMINI_TIER_VARIANTS: [&str; 2] = ["flash", "pro"];
const EFFORT_SUFFIX_TOKENS: [&str; 6] = ["low", "medium", "high", "xhigh", "max", "thinking"];
const FIVE_HOUR_TOKENS: [&str; 4] = ["5h", "fivehour", "five-hour", "five_hour"];
const WEEKLY_TOKENS: [&str; 5] = ["weekly", "7d", "sevenday", "seven-day", "seven_day"];

/// One quota window (Claude Code's `rate_limits.five_hour` / `seven_day`, or an Antigravity
/// `quota` bucket).
#[derive(Debug, Clone, PartialEq)]
pub struct QuotaWindow {
    /// 300 for 5 hours, 10080 for 7 days.
    pub window_minutes: i64,
    /// 0...100, unrounded.
    pub used_percent: f64,
    /// Unix milliseconds, when reported.
    pub resets_at_ms: Option<i64>,
    /// `resets_at_ms` came from a relative `reset_in_seconds`.
    pub reset_relative: bool,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Snapshot {
    /// "claude" or "agy" when known.
    pub agent: Option<String>,
    /// `context_window.used_percentage`, 0...100.
    pub context_percent: Option<f64>,
    /// `context_window.context_window_size`, above 0.
    pub context_window_tokens: Option<i64>,
    pub five_hour: Option<QuotaWindow>,
    pub seven_day: Option<QuotaWindow>,
    /// All non-disabled Antigravity quota buckets, keyed by normalized bucket id (e.g.
    /// `gemini-neon-5h`, `gemini-weekly`, `3p-5h`). Absent when the payload carried none.
    pub quota_buckets: Option<BTreeMap<String, QuotaWindow>>,
    /// `model.id`.
    pub model: Option<String>,
    /// `model.display_name`.
    pub model_display_name: Option<String>,
    /// The reasoning level, as an id (`xhigh`): the payload's own effort field, else the one in
    /// the display name ("Gemini Neon (XHigh)"), else the one at the end of the id
    /// (`gemini-4-neon-xhigh`).
    pub effort: Option<String>,
    /// Tokens in the context: `context_window.total_input_tokens`, else the current usage's
    /// input and cache-read tokens.
    pub context_used_tokens: Option<i64>,
    /// `session_id` (Claude Code; never Antigravity).
    pub session_id: Option<String>,
    pub transcript_path: Option<String>,
    /// The agent answered and still told no quota: this login has none (an API key), see
    /// `answered_without_quota`.
    pub no_plan_quota: bool,
    /// When this CLI read the payload, Unix milliseconds.
    pub timestamp_ms: i64,
}

#[derive(Clone, Copy, PartialEq)]
enum WindowKind {
    FiveHour,
    Weekly,
}

struct QuotaEntry {
    key: String,
    window_minutes: i64,
    used_percent: f64,
    resets_at_ms: Option<i64>,
    reset_relative: bool,
}

impl Snapshot {
    pub fn has_displayable_metrics(&self) -> bool {
        self.context_percent.is_some()
            || self.context_window_tokens.is_some()
            || self.has_quota()
    }

    pub fn has_quota(&self) -> bool {
        self.five_hour.is_some()
            || self.seven_day.is_some()
            || self.quota_buckets.as_ref().is_some_and(|b| !b.is_empty())
    }

    /// Reads a status line payload (Claude Code or Antigravity). A missing or mistyped field is
    /// left out; None only when the payload is not a JSON object.
    pub fn parse(data: &[u8], agent_hint: Option<&str>, now_ms: i64) -> Option<Snapshot> {
        let data = data.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(data);
        if data.is_empty() {
            return None;
        }
        let value: Value = serde_json::from_slice(data).ok()?;
        Some(Self::parse_object(value.as_object()?, agent_hint, now_ms))
    }

    pub fn parse_object(root: &Map<String, Value>, agent_hint: Option<&str>, now_ms: i64) -> Snapshot {
        let hint = normalize_agent_hint(agent_hint);
        let product = root.get("product").and_then(Value::as_str).map(|p| p.trim().to_lowercase());
        let is_antigravity = product.as_deref() == Some("antigravity") || hint.as_deref() == Some("agy");
        let agent = if is_antigravity { "agy".to_string() } else { hint.unwrap_or_else(|| "claude".to_string()) };

        let context = child(Some(root), "context_window");
        let limits = child(Some(root), "rate_limits");
        let five = child(limits, "five_hour");
        let seven = child(limits, "seven_day");
        let model = child(Some(root), "model");

        let window_tokens = finite_number(field(context, "context_window_size"))
            .filter(|n| *n > 0.0)
            .map(|n| n.round() as i64);

        // Antigravity reports a window of 0 and 0% used while it starts or resumes: not a
        // reading.
        let reading = !is_antigravity || window_tokens.is_some();
        let context_percent = if reading { clamped_percent(field(context, "used_percentage")) } else { None };
        let context_used_tokens = if reading { used_tokens(context) } else { None };

        let claude_window = |source: Option<&Map<String, Value>>, minutes: i64| {
            clamped_percent(field(source, "used_percentage")).map(|used| QuotaWindow {
                window_minutes: minutes,
                used_percent: used,
                resets_at_ms: parse_resets_at_ms(field(source, "resets_at")),
                reset_relative: false,
            })
        };
        let mut five_hour = claude_window(five, 300);
        let mut seven_day = claude_window(seven, 10_080);
        let mut quota_buckets = None;

        if five.is_none() && seven.is_none() {
            if let Some(quota) = child(Some(root), "quota") {
                (five_hour, seven_day, quota_buckets) = parse_antigravity_quota(quota, model, now_ms);
            }
        }

        Snapshot {
            agent: Some(agent),
            context_percent,
            context_window_tokens: window_tokens,
            five_hour,
            seven_day,
            quota_buckets,
            model: non_empty_string(field(model, "id")),
            model_display_name: non_empty_string(field(model, "display_name")),
            effort: payload_effort(root, model),
            context_used_tokens,
            session_id: if is_antigravity { None } else { non_empty_string(root.get("session_id")) },
            transcript_path: non_empty_string(root.get("transcript_path")),
            no_plan_quota: false,
            timestamp_ms: now_ms,
        }
    }

    /// Whether the agent has answered since `previous`, this terminal's last report, and still
    /// tells no quota. Claude Code tells it with a session's first answer; before that (a session
    /// just started or resumed) a login with a quota tells none either, so it takes two reports
    /// of one session with more context in the later one.
    pub fn answered_without_quota(&self, previous: Option<&Snapshot>) -> bool {
        let Some(previous) = previous else { return false };
        self.agent.as_deref() == Some("claude")
            && !self.has_quota()
            && !previous.has_quota()
            && self.session_id.is_some()
            && self.session_id == previous.session_id
            && (previous.no_plan_quota || self.context_used_tokens.unwrap_or(0) > previous.context_used_tokens.unwrap_or(0))
    }

    /// Whether a snapshot's model can be the model the agent's own record names. True when
    /// either side names none.
    pub fn is_model_compatible(
        agent: &str,
        snapshot_model: Option<&str>,
        snapshot_display_name: Option<&str>,
        expected_model: Option<&str>,
    ) -> bool {
        let expected = expected_model.map(str::trim).unwrap_or("");
        if expected.is_empty() {
            return true;
        }
        let candidates: Vec<&str> = [snapshot_model, snapshot_display_name]
            .into_iter()
            .flatten()
            .map(str::trim)
            .filter(|c| !c.is_empty())
            .collect();
        if candidates.is_empty() {
            return true;
        }
        let agent = normalize_agent_hint(Some(agent)).unwrap_or_else(|| agent.to_lowercase());
        for candidate in candidates {
            if candidate.to_lowercase() == expected.to_lowercase() {
                return true;
            }
            if agent == "agy" {
                let a = normalize_antigravity_model_key(candidate);
                if !a.is_empty() && a == normalize_antigravity_model_key(expected) {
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

    /// A copy without the windows that have reset by `now_ms`. A relative window that was still
    /// running when written gets `WRITE_DEDUPE_MS` more, since an unchanged frame is not
    /// rewritten for that long.
    pub fn pruning_expired_windows(&self, now_ms: i64) -> Snapshot {
        let mut copy = self.clone();
        let effective_now = now_ms.max(self.timestamp_ms);
        let expired = |window: &QuotaWindow| {
            let Some(resets) = window.resets_at_ms else { return false };
            let grace = if window.reset_relative && resets > self.timestamp_ms { WRITE_DEDUPE_MS } else { 0 };
            resets <= effective_now - grace
        };
        if copy.five_hour.as_ref().is_some_and(expired) {
            copy.five_hour = None;
        }
        if copy.seven_day.as_ref().is_some_and(expired) {
            copy.seven_day = None;
        }
        if let Some(mut buckets) = copy.quota_buckets.take() {
            buckets.retain(|_, window| !expired(window));
            if !buckets.is_empty() {
                copy.quota_buckets = Some(buckets);
            }
        }
        copy
    }

    /// Whether `previous` (on disk) says the same as this one and is less than `dedupe_ms`
    /// older; a relative reset time may differ by a second and by the time between the two.
    pub fn is_duplicate_of(&self, previous: &Snapshot, dedupe_ms: i64) -> bool {
        let age = self.timestamp_ms - previous.timestamp_ms;
        if age < 0 || age >= dedupe_ms {
            return false;
        }
        self.agent == previous.agent
            && self.context_percent == previous.context_percent
            && self.context_window_tokens == previous.context_window_tokens
            && self.model == previous.model
            && self.model_display_name == previous.model_display_name
            && self.effort == previous.effort
            && self.context_used_tokens == previous.context_used_tokens
            && self.session_id == previous.session_id
            && self.transcript_path == previous.transcript_path
            && self.no_plan_quota == previous.no_plan_quota
            && windows_equivalent(previous.five_hour.as_ref(), self.five_hour.as_ref(), self.timestamp_ms, age)
            && windows_equivalent(previous.seven_day.as_ref(), self.seven_day.as_ref(), self.timestamp_ms, age)
            && buckets_equivalent(previous.quota_buckets.as_ref(), self.quota_buckets.as_ref(), self.timestamp_ms, age)
    }

    /// Whether the account-level quota fields match `previous` within `dedupe_ms` (ignoring
    /// per-pane context/session churn so multiple terminals do not thrash `accounts/<agent>.json`).
    pub fn is_account_quota_duplicate_of(&self, previous: &Snapshot, dedupe_ms: i64) -> bool {
        let age = self.timestamp_ms - previous.timestamp_ms;
        if age < 0 || age >= dedupe_ms {
            return false;
        }
        self.agent == previous.agent
            && self.model == previous.model
            && self.model_display_name == previous.model_display_name
            && windows_equivalent(previous.five_hour.as_ref(), self.five_hour.as_ref(), self.timestamp_ms, age)
            && windows_equivalent(previous.seven_day.as_ref(), self.seven_day.as_ref(), self.timestamp_ms, age)
            && buckets_equivalent(previous.quota_buckets.as_ref(), self.quota_buckets.as_ref(), self.timestamp_ms, age)
    }

    /// A copy stripped of per-pane context and session identifiers, suitable for persisting as an
    /// account-level snapshot under `statusline/accounts/<agent>.json`.
    pub fn for_account_store(&self) -> Snapshot {
        Snapshot {
            agent: self.agent.clone(),
            context_percent: None,
            context_window_tokens: None,
            five_hour: self.five_hour.clone(),
            seven_day: self.seven_day.clone(),
            quota_buckets: self.quota_buckets.clone(),
            model: self.model.clone(),
            model_display_name: self.model_display_name.clone(),
            // The pane's reasoning level and context usage are not account-level.
            effort: None,
            context_used_tokens: None,
            session_id: None,
            transcript_path: None,
            no_plan_quota: self.no_plan_quota,
            timestamp_ms: self.timestamp_ms,
        }
    }

    /// The stored form: `JSONEncoder`'s, with sorted keys and plain slashes.
    pub fn to_stored_json(&self) -> String {
        let mut map = Map::new();
        let mut put_string = |key: &str, value: &Option<String>| {
            if let Some(value) = value {
                map.insert(key.into(), Value::from(value.clone()));
            }
        };
        put_string("agent", &self.agent);
        put_string("model", &self.model);
        put_string("modelDisplayName", &self.model_display_name);
        put_string("effort", &self.effort);
        put_string("sessionID", &self.session_id);
        put_string("transcriptPath", &self.transcript_path);
        if let Some(percent) = self.context_percent {
            map.insert("contextPercent".into(), double(percent));
        }
        if let Some(tokens) = self.context_window_tokens {
            map.insert("contextWindowTokens".into(), Value::from(tokens));
        }
        if let Some(tokens) = self.context_used_tokens {
            map.insert("contextUsedTokens".into(), Value::from(tokens));
        }
        if let Some(window) = &self.five_hour {
            map.insert("fiveHour".into(), window.to_value());
        }
        if let Some(window) = &self.seven_day {
            map.insert("sevenDay".into(), window.to_value());
        }
        if let Some(buckets) = self.quota_buckets.as_ref().filter(|b| !b.is_empty()) {
            let mut obj = Map::new();
            for (k, w) in buckets {
                obj.insert(k.clone(), w.to_value());
            }
            map.insert("quotaBuckets".into(), Value::Object(obj));
        }
        if self.no_plan_quota {
            map.insert("noPlanQuota".into(), Value::Bool(true));
        }
        map.insert("timestampMs".into(), Value::from(self.timestamp_ms));
        crate::json::to_string(&Value::Object(map), false, crate::json::Style::Encoder)
    }

    /// Reads the stored form as `JSONDecoder` does: an absent or null field is none, a field of
    /// the wrong type makes the whole file unreadable.
    pub fn from_stored_json(data: &[u8]) -> Option<Snapshot> {
        let value: Value = serde_json::from_slice(data).ok()?;
        let map = value.as_object()?;
        Some(Snapshot {
            agent: stored_string(map, "agent")?,
            context_percent: stored_double(map, "contextPercent")?,
            context_window_tokens: stored_integer(map, "contextWindowTokens")?,
            five_hour: stored_window(map, "fiveHour")?,
            seven_day: stored_window(map, "sevenDay")?,
            quota_buckets: stored_buckets(map, "quotaBuckets")?,
            model: stored_string(map, "model")?,
            model_display_name: stored_string(map, "modelDisplayName")?,
            effort: stored_string(map, "effort")?,
            context_used_tokens: stored_integer(map, "contextUsedTokens")?,
            session_id: stored_string(map, "sessionID")?,
            transcript_path: stored_string(map, "transcriptPath")?,
            no_plan_quota: map.get("noPlanQuota") == Some(&Value::Bool(true)),
            timestamp_ms: stored_integer(map, "timestampMs")??,
        })
    }
}

impl QuotaWindow {
    fn to_value(&self) -> Value {
        let mut map = Map::new();
        map.insert("windowMinutes".into(), Value::from(self.window_minutes));
        map.insert("usedPercent".into(), double(self.used_percent));
        if let Some(resets) = self.resets_at_ms {
            map.insert("resetsAtMs".into(), Value::from(resets));
        }
        map.insert("resetRelative".into(), Value::from(self.reset_relative));
        Value::Object(map)
    }
}

fn double(value: f64) -> Value {
    serde_json::Number::from_f64(value).map(Value::Number).unwrap_or(Value::Null)
}

// MARK: - Stored JSON

/// `Some(None)`: absent or null. `None`: of another type.
fn stored<'a>(map: &'a Map<String, Value>, key: &str) -> Option<&'a Value> {
    map.get(key).filter(|v| !v.is_null())
}

fn stored_string(map: &Map<String, Value>, key: &str) -> Option<Option<String>> {
    match stored(map, key) {
        None => Some(None),
        Some(value) => value.as_str().map(|s| Some(s.to_string())),
    }
}

fn stored_double(map: &Map<String, Value>, key: &str) -> Option<Option<f64>> {
    match stored(map, key) {
        None => Some(None),
        Some(value) => value.as_f64().map(Some),
    }
}

fn stored_integer(map: &Map<String, Value>, key: &str) -> Option<Option<i64>> {
    match stored(map, key) {
        None => Some(None),
        Some(value) => integer(value).map(Some),
    }
}

/// An integer, or a double without a fraction (as `JSONDecoder` reads an `Int`).
fn integer(value: &Value) -> Option<i64> {
    if let Some(i) = value.as_i64() {
        return Some(i);
    }
    let f = value.as_f64()?;
    (f.is_finite() && f.fract() == 0.0 && f.abs() < 9.2e18).then_some(f as i64)
}

fn stored_window(map: &Map<String, Value>, key: &str) -> Option<Option<QuotaWindow>> {
    let Some(value) = stored(map, key) else { return Some(None) };
    let window = value.as_object()?;
    Some(Some(parse_stored_window_object(window)?))
}

fn parse_stored_window_object(window: &Map<String, Value>) -> Option<QuotaWindow> {
    Some(QuotaWindow {
        window_minutes: stored_integer(window, "windowMinutes")??,
        used_percent: stored_double(window, "usedPercent")??,
        resets_at_ms: stored_integer(window, "resetsAtMs")?,
        reset_relative: stored(window, "resetRelative")?.as_bool()?,
    })
}

fn stored_buckets(map: &Map<String, Value>, key: &str) -> Option<Option<BTreeMap<String, QuotaWindow>>> {
    let Some(value) = stored(map, key) else { return Some(None) };
    let obj = value.as_object()?;
    let mut out = BTreeMap::new();
    for (bucket_key, raw) in obj {
        let window_obj = raw.as_object()?;
        out.insert(bucket_key.clone(), parse_stored_window_object(window_obj)?);
    }
    Some((!out.is_empty()).then_some(out))
}

fn buckets_equivalent(
    previous: Option<&BTreeMap<String, QuotaWindow>>,
    next: Option<&BTreeMap<String, QuotaWindow>>,
    next_ts: i64,
    age: i64,
) -> bool {
    let prev_empty = previous.is_none_or(BTreeMap::is_empty);
    let next_empty = next.is_none_or(BTreeMap::is_empty);
    if prev_empty && next_empty {
        return true;
    }
    let (Some(lhs), Some(rhs)) = (previous, next) else { return false };
    if lhs.len() != rhs.len() {
        return false;
    }
    lhs.iter().all(|(k, prev_w)| {
        rhs.get(k).is_some_and(|next_w| windows_equivalent(Some(prev_w), Some(next_w), next_ts, age))
    })
}

// MARK: - Payload fields

/// The reasoning level a word names, as the launchers spell it: "XHigh", "Extra High" -> xhigh.
pub fn effort_id(word: &str) -> Option<&'static str> {
    let key: String = word.chars().filter(|c| c.is_ascii_alphanumeric()).collect::<String>().to_ascii_lowercase();
    Some(match key.as_str() {
        "none" => "none",
        "minimal" => "minimal",
        "low" => "low",
        "medium" | "med" => "medium",
        "high" => "high",
        "xhigh" | "extrahigh" => "xhigh",
        "max" | "maximum" => "max",
        "ultra" => "ultra",
        _ => return None,
    })
}

/// The payload's reasoning level: an effort field of its own (a word, or an object with a
/// `level`), else `(Effort)` / `[Effort]` at the end of the model's display name, else the level
/// at the end of its id.
fn payload_effort(root: &Map<String, Value>, model: Option<&Map<String, Value>>) -> Option<String> {
    let word = |value: Option<&Value>| -> Option<&'static str> {
        match value? {
            Value::String(s) => effort_id(s),
            Value::Object(o) => ["level", "id", "name"].iter().find_map(|k| o.get(*k).and_then(Value::as_str).and_then(effort_id)),
            _ => None,
        }
    };
    let own = ["effort", "effort_level", "effortLevel", "thinking_level", "thinkingLevel", "reasoning_effort"]
        .iter()
        .find_map(|key| word(root.get(*key)).or_else(|| word(field(model, key))));
    let in_name = || {
        let name = field(model, "display_name")?.as_str()?.trim();
        let inner = name.strip_suffix(')').and_then(|n| n.rsplit_once('(')).or_else(|| name.strip_suffix(']').and_then(|n| n.rsplit_once('[')))?.1;
        effort_id(inner)
    };
    let in_id = || {
        let (_, tail) = field(model, "id")?.as_str()?.trim().rsplit_once('-')?;
        effort_id(tail).filter(|_| tail.chars().all(|c| c.is_ascii_alphabetic()))
    };
    own.or_else(in_name).or_else(in_id).map(String::from)
}

/// Tokens in the context window: `total_input_tokens`, else `current_usage`'s input plus
/// cache-read tokens.
fn used_tokens(context: Option<&Map<String, Value>>) -> Option<i64> {
    let total = finite_number(field(context, "total_input_tokens")).or_else(|| finite_number(field(context, "totalInputTokens")));
    if let Some(total) = total.filter(|t| *t > 0.0) {
        return Some(total.round() as i64);
    }
    let usage = child(context, "current_usage")?;
    let input = finite_number(usage.get("input_tokens")).unwrap_or(0.0);
    let cached = finite_number(usage.get("cache_read_tokens")).or_else(|| finite_number(usage.get("cache_read_input_tokens"))).unwrap_or(0.0);
    let used = input + cached;
    (used > 0.0).then(|| used.round() as i64)
}

fn field<'a>(parent: Option<&'a Map<String, Value>>, key: &str) -> Option<&'a Value> {
    parent?.get(key)
}

fn child<'a>(parent: Option<&'a Map<String, Value>>, key: &str) -> Option<&'a Map<String, Value>> {
    field(parent, key)?.as_object()
}

fn windows_equivalent(previous: Option<&QuotaWindow>, next: Option<&QuotaWindow>, next_ts: i64, age: i64) -> bool {
    match (previous, next) {
        (None, None) => true,
        (Some(lhs), Some(rhs)) => {
            if lhs.window_minutes != rhs.window_minutes
                || lhs.used_percent != rhs.used_percent
                || lhs.reset_relative != rhs.reset_relative
            {
                return false;
            }
            if lhs.reset_relative && rhs.reset_relative {
                let (Some(prev_reset), Some(next_reset)) =
                    (lhs.resets_at_ms.filter(|r| *r > 0), rhs.resets_at_ms.filter(|r| *r > 0))
                else {
                    return lhs.resets_at_ms == rhs.resets_at_ms;
                };
                let prev_expired = prev_reset <= next_ts;
                let next_expired = next_reset <= next_ts;
                if prev_expired != next_expired {
                    return false;
                }
                if prev_expired && next_expired {
                    return true;
                }
                return next_reset >= prev_reset - RELATIVE_RESET_JITTER_MS
                    && next_reset <= prev_reset + age + RELATIVE_RESET_JITTER_MS;
            }
            lhs.resets_at_ms == rhs.resets_at_ms
        }
        _ => false,
    }
}

/// The agent a `--agent` value names: "claude", "agy", or the value itself in lower case.
pub fn normalize_agent_hint(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim().to_lowercase();
    if trimmed.is_empty() {
        return None;
    }
    Some(match trimmed.as_str() {
        "claude" | "claude-code" | "claudecode" => "claude".to_string(),
        "agy" | "antigravity" | "antigravity-cli" => "agy".to_string(),
        _ => trimmed,
    })
}

/// A JSON number (never a boolean) that is finite.
fn finite_number(value: Option<&Value>) -> Option<f64> {
    match value? {
        Value::Number(n) => n.as_f64().filter(|d| d.is_finite()),
        _ => None,
    }
}

fn non_empty_string(value: Option<&Value>) -> Option<String> {
    value?.as_str().filter(|s| !s.is_empty()).map(str::to_string)
}

fn clamped_percent(value: Option<&Value>) -> Option<f64> {
    finite_number(value).map(|n| n.clamp(0.0, 100.0))
}

fn used_percent_from_remaining_fraction(value: Option<&Value>) -> Option<f64> {
    let remaining = finite_number(value)?.clamp(0.0, 1.0);
    let percent = ((1.0 - remaining) * 1_000_000.0).round() / 10_000.0;
    Some(percent.clamp(0.0, 100.0))
}

/// `resets_at` / `reset_time`: Unix seconds (below 1e12), Unix milliseconds, or an ISO-8601
/// date and time.
fn parse_resets_at_ms(value: Option<&Value>) -> Option<i64> {
    if let Some(n) = finite_number(value) {
        if n <= 0.0 {
            return None;
        }
        let ms = if n < 1e12 { (n * 1000.0).round() } else { n.round() };
        return (ms.is_finite() && ms > 0.0 && ms < i64::MAX as f64).then_some(ms as i64);
    }
    let text = value?.as_str()?;
    if text.chars().count() < 11 || !text.contains('T') {
        return None;
    }
    let date = chrono::DateTime::parse_from_rfc3339(text).ok()?;
    let ms = date.timestamp() as f64 * 1000.0 + (date.timestamp_subsec_nanos() as f64 / 1_000_000.0);
    (ms > 0.0).then_some(ms.round() as i64)
}

fn alphanumeric_tokens(raw: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    for c in raw.to_lowercase().chars() {
        if c.is_ascii_digit() || c.is_ascii_lowercase() {
            current.push(c);
        } else if !current.is_empty() {
            tokens.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

fn key_segments(key: &str) -> Vec<&str> {
    key.split(['-', '_']).filter(|s| !s.is_empty()).collect()
}

fn has_adjacent<S: AsRef<str>>(tokens: &[S], first: &str, second: &str) -> bool {
    tokens.windows(2).any(|pair| pair[0].as_ref() == first && pair[1].as_ref() == second)
}

fn matches_window_key(key: &str, kind: WindowKind) -> bool {
    let segments = key_segments(key);
    match kind {
        WindowKind::FiveHour => {
            segments.contains(&"5h") || segments.contains(&"fivehour") || has_adjacent(&segments, "five", "hour")
        }
        WindowKind::Weekly => {
            segments.contains(&"weekly")
                || segments.contains(&"7d")
                || segments.contains(&"sevenday")
                || has_adjacent(&segments, "seven", "day")
        }
    }
}

fn window_tokens(kind: WindowKind) -> &'static [&'static str] {
    match kind {
        WindowKind::FiveHour => &FIVE_HOUR_TOKENS,
        WindowKind::Weekly => &WEEKLY_TOKENS,
    }
}

fn is_generic_window_key(key: &str, kind: WindowKind) -> bool {
    window_tokens(kind).contains(&key)
}

fn is_canonical_family_window_key(key: &str, families: &[&str], kind: WindowKind) -> bool {
    families.iter().any(|family| {
        ['-', '_'].iter().any(|separator| {
            key.strip_prefix(family)
                .and_then(|rest| rest.strip_prefix(*separator))
                .is_some_and(|rest| window_tokens(kind).contains(&rest))
        })
    })
}

fn normalize_antigravity_model_key(raw: &str) -> String {
    let mut tokens = alphanumeric_tokens(raw);
    while tokens.len() > 1 && tokens.last().is_some_and(|t| EFFORT_SUFFIX_TOKENS.contains(&t.as_str())) {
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

fn claude_model_family(raw: &str) -> Option<&'static str> {
    let mut cleaned = raw.trim();
    if cleaned.ends_with(']') {
        if let Some(open) = cleaned.rfind('[') {
            cleaned = cleaned[..open].trim();
        }
    }
    let lower = cleaned.to_lowercase();
    if lower.is_empty() || lower == "default" || lower == "auto" || lower == "opusplan" {
        return None;
    }
    let tokens = alphanumeric_tokens(&lower);
    let matches: Vec<&'static str> =
        ["fable", "opus", "sonnet", "haiku"].into_iter().filter(|f| tokens.iter().any(|t| t == f)).collect();
    (matches.len() == 1).then(|| matches[0])
}

/// The bucket closest to its limit: one still running before one that has reset, then the most
/// used, then by key.
fn pick_most_constrained<'a>(entries: &[&'a QuotaEntry], now_ms: i64) -> Option<&'a QuotaEntry> {
    let active = |e: &QuotaEntry| e.resets_at_ms.is_none_or(|r| r > now_ms);
    entries.iter().copied().min_by(|lhs, rhs| {
        active(rhs)
            .cmp(&active(lhs))
            .then(rhs.used_percent.partial_cmp(&lhs.used_percent).unwrap_or(std::cmp::Ordering::Equal))
            .then(lhs.key.cmp(&rhs.key))
    })
}

fn pick_antigravity_bucket(entries: &[QuotaEntry], kind: WindowKind, model_hint: &str, now_ms: i64) -> Option<QuotaWindow> {
    let window_entries: Vec<&QuotaEntry> = entries.iter().filter(|e| matches_window_key(&e.key, kind)).collect();
    if window_entries.is_empty() {
        return None;
    }
    let hint_tokens = alphanumeric_tokens(model_hint);
    let has = |names: &[&str]| hint_tokens.iter().any(|t| names.contains(&t.as_str()));
    let is_claude = has(&["claude", "opus", "sonnet", "haiku", "anthropic"]);
    let is_openai = has(&["gpt", "openai"]);
    let is_third_party = is_claude || is_openai;
    let is_gemini = !is_third_party && has(&["gemini", "orchestrator"]);

    let select = |keep: &dyn Fn(&QuotaEntry) -> bool| -> Vec<&QuotaEntry> {
        window_entries.iter().copied().filter(|e| keep(e)).collect()
    };
    let generic = select(&|e| is_generic_window_key(&e.key, kind));
    let canonical = |families: &[&str]| select(&|e| is_canonical_family_window_key(&e.key, families, kind));
    let to_window = |chosen: &[&QuotaEntry]| {
        pick_most_constrained(chosen, now_ms).map(|entry| QuotaWindow {
            window_minutes: entry.window_minutes,
            used_percent: entry.used_percent,
            resets_at_ms: entry.resets_at_ms,
            reset_relative: entry.reset_relative,
        })
    };

    if is_third_party {
        if is_claude && !is_openai {
            let own = canonical(&["claude", "anthropic"]);
            if !own.is_empty() {
                return to_window(&own);
            }
        } else if is_openai && !is_claude {
            let own = canonical(&["gpt", "openai"]);
            if !own.is_empty() {
                return to_window(&own);
            }
        }
        let third_party = canonical(&["3p"]);
        if !third_party.is_empty() {
            return to_window(&third_party);
        }
        return to_window(&generic);
    }

    if is_gemini {
        let mut codenames: Vec<&str> =
            GEMINI_CODENAME_VARIANTS.into_iter().filter(|v| hint_tokens.iter().any(|t| t == v)).collect();
        if codenames.is_empty()
            && has(&["orchestrator"])
            && (has(&["g1pro"]) || has_adjacent(&hint_tokens, "g1", "pro"))
        {
            codenames.push("argon");
        }
        let variants: Vec<&str> = if codenames.is_empty() {
            GEMINI_TIER_VARIANTS.into_iter().filter(|v| hint_tokens.iter().any(|t| t == v)).collect()
        } else {
            codenames
        };
        for variant in variants {
            let matches = select(&|e| {
                (e.key == "gemini" || e.key.starts_with("gemini-") || e.key.starts_with("gemini_"))
                    && key_segments(&e.key).contains(&variant)
            });
            if !matches.is_empty() {
                return to_window(&matches);
            }
        }
        let own = canonical(&["gemini"]);
        if !own.is_empty() {
            return to_window(&own);
        }
        return to_window(&generic);
    }

    to_window(&generic)
}

fn antigravity_bucket_window_minutes(key: &str, bucket: &Map<String, Value>) -> Option<i64> {
    for field_name in ["window_minutes", "windowMinutes", "windowDurationMins"] {
        if let Some(m) = finite_number(bucket.get(field_name)).map(|n| n.round() as i64).filter(|m| *m > 0) {
            return Some(m);
        }
    }
    if matches_window_key(key, WindowKind::FiveHour) {
        return Some(300);
    }
    if matches_window_key(key, WindowKind::Weekly) {
        return Some(10_080);
    }
    None
}

fn parse_antigravity_quota(
    quota: &Map<String, Value>,
    model: Option<&Map<String, Value>>,
    now_ms: i64,
) -> (Option<QuotaWindow>, Option<QuotaWindow>, Option<BTreeMap<String, QuotaWindow>>) {
    let mut entries = Vec::new();
    let mut buckets = BTreeMap::new();
    for (raw_key, raw_value) in quota {
        let Some(bucket) = raw_value.as_object() else { continue };
        if bucket.get("disabled") == Some(&Value::Bool(true)) {
            continue;
        }
        let Some(used_percent) = used_percent_from_remaining_fraction(bucket.get("remaining_fraction")) else { continue };
        let mut reset_ms = parse_resets_at_ms(bucket.get("reset_time"));
        let mut reset_relative = false;
        if reset_ms.is_none() {
            if let Some(seconds) = finite_number(bucket.get("reset_in_seconds")) {
                let now = now_ms as f64;
                let raw = now + seconds * 1000.0;
                if seconds <= 0.0 {
                    // Already reset: a time that is not after now, so the window is dropped.
                    if now_ms >= 1 {
                        reset_ms = Some(if raw.is_finite() && raw >= 1.0 && raw <= now {
                            raw.round() as i64
                        } else if raw.is_finite() && raw > now {
                            now_ms
                        } else {
                            1
                        });
                    }
                } else if raw.is_finite() && raw > 0.0 && raw < i64::MAX as f64 {
                    reset_ms = Some(raw.round() as i64);
                }
                reset_relative = reset_ms.is_some();
            }
        }
        let key = raw_key.trim().to_lowercase();
        if key.is_empty() {
            continue;
        }
        if let Some(window_minutes) = antigravity_bucket_window_minutes(&key, bucket) {
            buckets.insert(
                key.clone(),
                QuotaWindow {
                    window_minutes,
                    used_percent,
                    resets_at_ms: reset_ms,
                    reset_relative,
                },
            );
            entries.push(QuotaEntry {
                key,
                window_minutes,
                used_percent,
                resets_at_ms: reset_ms,
                reset_relative,
            });
        }
    }
    if entries.is_empty() {
        return (None, None, None);
    }
    let name = |key: &str| non_empty_string(model.and_then(|m| m.get(key))).unwrap_or_default();
    let model_hint = format!("{} {}", name("id"), name("display_name")).to_lowercase();
    (
        pick_antigravity_bucket(&entries, WindowKind::FiveHour, &model_hint, now_ms),
        pick_antigravity_bucket(&entries, WindowKind::Weekly, &model_hint, now_ms),
        (!buckets.is_empty()).then_some(buckets),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const NOW_MS: i64 = 1_800_000_000_000;

    fn parse(payload: Value, hint: &str) -> Snapshot {
        Snapshot::parse(payload.to_string().as_bytes(), Some(hint), NOW_MS).expect("an object parses")
    }

    #[test]
    fn statusline_snapshot_parses_a_claude_payload_and_prunes_expired_windows() {
        let future_5h = (NOW_MS / 1000 + 3 * 3600 + 28 * 60) as f64;
        let past_7d = (NOW_MS / 1000 - 120) as f64;
        let snap = parse(
            json!({
                "session_id": "claude-sess-42",
                "transcript_path": "/tmp/claude.jsonl",
                "model": {"id": "claude-opus-5-5", "display_name": "Opus 5.5"},
                "context_window": {"used_percentage": 18.7, "context_window_size": 1_000_000},
                "rate_limits": {
                    "five_hour": {"used_percentage": 1.2, "resets_at": future_5h},
                    "seven_day": {"used_percentage": 95.0, "resets_at": past_7d}
                }
            }),
            "claude",
        );
        assert_eq!(snap.agent.as_deref(), Some("claude"));
        assert_eq!(snap.model.as_deref(), Some("claude-opus-5-5"));
        assert_eq!(snap.model_display_name.as_deref(), Some("Opus 5.5"));
        assert_eq!(snap.session_id.as_deref(), Some("claude-sess-42"));
        assert_eq!(snap.transcript_path.as_deref(), Some("/tmp/claude.jsonl"));
        assert_eq!(snap.context_percent, Some(18.7));
        assert_eq!(snap.context_window_tokens, Some(1_000_000));
        let five = snap.five_hour.clone().unwrap();
        assert_eq!((five.window_minutes, five.used_percent, five.reset_relative), (300, 1.2, false));
        assert_eq!(five.resets_at_ms, Some(NOW_MS + (3 * 3600 + 28 * 60) * 1000));
        assert_eq!(snap.seven_day.as_ref().unwrap().window_minutes, 10_080);
        assert!(snap.has_displayable_metrics());

        let pruned = snap.pruning_expired_windows(NOW_MS);
        assert!(pruned.five_hour.is_some());
        assert!(pruned.seven_day.is_none(), "a 7-day window that has reset is dropped");
    }

    #[test]
    fn statusline_snapshot_parses_antigravity_payloads_with_the_zero_window_guard_and_quota_routing() {
        // Starting or resuming: a window of 0 with 0% used is not a reading.
        let startup = parse(
            json!({
                "product": "antigravity",
                "model": {"id": "gemini-4-neon-xhigh", "display_name": "Gemini 4 Neon (XHigh)"},
                "context_window": {"used_percentage": 0, "context_window_size": 0}
            }),
            "agy",
        );
        assert_eq!(startup.agent.as_deref(), Some("agy"));
        assert_eq!(startup.context_percent, None);
        assert_eq!(startup.context_window_tokens, None);
        assert_eq!(startup.session_id, None);
        assert!(!startup.has_displayable_metrics());

        // Orchestrator (Argon) takes gemini-argon-5h; not a disabled bucket, not another variant.
        let argon = parse(
            json!({
                "product": "antigravity",
                "session_id": "never kept for Antigravity",
                "model": {"id": "gemini-pro-orchestrator-g1-pro", "display_name": "Orchestrator (Argon)"},
                "context_window": {"used_percentage": 24.4, "context_window_size": 1_000_000},
                "quota": {
                    "gemini-argon-5h": {"remaining_fraction": 0.79, "reset_in_seconds": 3_600},
                    "gemini-neon-5h": {"remaining_fraction": 0.10, "reset_in_seconds": 3_600},
                    "gemini-weekly": {"remaining_fraction": 0.85, "reset_time": "2027-01-20T00:00:00Z"},
                    "3p-5h": {"remaining_fraction": 0.05, "disabled": true}
                }
            }),
            "agy",
        );
        assert_eq!(argon.session_id, None);
        assert_eq!(argon.context_percent, Some(24.4));
        assert_eq!(argon.context_window_tokens, Some(1_000_000));
        let five = argon.five_hour.clone().unwrap();
        assert_eq!((five.used_percent, five.reset_relative, five.resets_at_ms), (21.0, true, Some(NOW_MS + 3_600_000)));
        let seven = argon.seven_day.clone().unwrap();
        assert_eq!((seven.used_percent, seven.reset_relative, seven.resets_at_ms), (15.0, false, Some(1_800_403_200_000)));

        // A Claude model in Antigravity takes the 3p bucket, never a Gemini one.
        let third_party = parse(
            json!({
                "product": "antigravity",
                "model": {"id": "claude-opus-5-5", "display_name": "Claude Opus 5.5"},
                "context_window": {"used_percentage": 31, "context_window_size": 1_000_000},
                "quota": {
                    "gemini-5h": {"remaining_fraction": 0.1},
                    "3p-5h": {"remaining_fraction": 0.92, "reset_in_seconds": 7_200},
                    "3p-weekly": {"remaining_fraction": 0.0, "reset_in_seconds": 0}
                }
            }),
            "agy",
        );
        assert_eq!(third_party.five_hour.as_ref().unwrap().used_percent, 8.0);
        let pruned = third_party.pruning_expired_windows(NOW_MS);
        assert!(pruned.five_hour.is_some());
        assert!(pruned.seven_day.is_none(), "reset_in_seconds <= 0 has reset already");

        // Neon never takes Argon's bucket.
        let neon = parse(
            json!({
                "product": "antigravity",
                "model": {"id": "gemini-4-neon-xhigh"},
                "quota": {"gemini-argon-5h": {"remaining_fraction": 0.5, "reset_in_seconds": 3_600}}
            }),
            "agy",
        );
        assert_eq!(neon.five_hour, None);
    }

    #[test]
    fn statusline_snapshot_reads_only_a_json_object_and_tolerates_wrong_fields() {
        assert_eq!(Snapshot::parse(b"", None, NOW_MS), None);
        assert_eq!(Snapshot::parse(b"[1]", None, NOW_MS), None);
        assert_eq!(Snapshot::parse(b"not json", None, NOW_MS), None);
        let bare = Snapshot::parse(b"{}", None, NOW_MS).unwrap();
        assert_eq!(bare, Snapshot { agent: Some("claude".into()), timestamp_ms: NOW_MS, ..Default::default() });
        // A hint that is neither agent is kept as written, in lower case.
        assert_eq!(Snapshot::parse(b"{}", Some(" Codex "), NOW_MS).unwrap().agent.as_deref(), Some("codex"));
        assert_eq!(Snapshot::parse(b"{}", Some("antigravity-cli"), NOW_MS).unwrap().agent.as_deref(), Some("agy"));
        assert_eq!(Snapshot::parse(br#"{"product":" Antigravity "}"#, Some("claude"), NOW_MS).unwrap().agent.as_deref(), Some("agy"));

        let odd = parse(
            json!({
                "session_id": "",
                "model": {"id": 7, "display_name": ""},
                "context_window": {"used_percentage": 140, "context_window_size": true},
                "rate_limits": {
                    "five_hour": {"used_percentage": -3, "resets_at": "2027-01-20T00:00:00.250+08:00"},
                    "seven_day": {"used_percentage": "12", "resets_at": 1_800_000_500_000i64}
                }
            }),
            "claude",
        );
        assert_eq!((odd.session_id, odd.model, odd.model_display_name), (None, None, None));
        // Above 100 is 100; a boolean is not a number.
        assert_eq!((odd.context_percent, odd.context_window_tokens), (Some(100.0), None));
        let five = odd.five_hour.unwrap();
        assert_eq!((five.used_percent, five.resets_at_ms), (0.0, Some(1_800_374_400_250)));
        assert_eq!(odd.seven_day, None);
        // Milliseconds are kept, seconds are scaled, a time that is not positive is none.
        assert_eq!(parse_resets_at_ms(Some(&json!(1_800_000_500_000i64))), Some(1_800_000_500_000));
        assert_eq!(parse_resets_at_ms(Some(&json!(1_800_000_500.4))), Some(1_800_000_500_400));
        assert_eq!(parse_resets_at_ms(Some(&json!(0))), None);
        assert_eq!(parse_resets_at_ms(Some(&json!("2027-01-20"))), None);
    }

    #[test]
    fn statusline_snapshot_model_compatibility_follows_the_agent() {
        let ok = |agent, model, display, expected| Snapshot::is_model_compatible(agent, model, display, expected);
        // Nothing to compare.
        assert!(ok("claude", Some("claude-opus-5-5"), None, None));
        assert!(ok("claude", None, Some("  "), Some("claude-opus-5-5")));
        // Claude: the same name, or the same family; an unknown family passes.
        assert!(ok("claude", Some("Claude-Opus-5-5"), None, Some("claude-opus-5-5")));
        assert!(ok("claude", Some("claude-opus-5-5[1m]"), None, Some("opus")));
        assert!(!ok("claude", Some("claude-sonnet-5"), Some("Sonnet 5"), Some("claude-opus-5-5")));
        assert!(ok("claude", Some("claude-sonnet-5"), Some("Opus"), Some("claude-opus-5-5")));
        assert!(ok("claude", Some("default"), None, Some("claude-opus-5-5")));
        assert!(ok("claude-code", Some("opusplan"), None, Some("claude-haiku-5")));
        // Antigravity: the name without effort and "Gemini Pro" prefixes; a display name counts.
        assert!(ok("agy", Some("gemini-4-neon-xhigh"), None, Some("Gemini 4 Neon")));
        assert!(ok("antigravity", Some("x"), Some("Orchestrator (Argon)"), Some("gemini-pro-orchestrator-g1-pro")));
        assert!(!ok("agy", Some("gemini-4-neon-xhigh"), Some("Gemini 4 Neon (XHigh)"), Some("gemini-4-argon")));
    }

    #[test]
    fn statusline_snapshot_relative_windows_keep_a_grace_and_dedupe_within_jitter() {
        let window = |resets: i64, relative: bool| QuotaWindow {
            window_minutes: 300,
            used_percent: 10.0,
            resets_at_ms: Some(resets),
            reset_relative: relative,
        };
        let snap = |ts: i64, five: QuotaWindow| Snapshot {
            agent: Some("agy".into()),
            context_percent: Some(20.0),
            five_hour: Some(five),
            timestamp_ms: ts,
            ..Default::default()
        };
        // A relative window that ran when written lasts WRITE_DEDUPE_MS past its reset.
        let relative = snap(NOW_MS, window(NOW_MS + 5_000, true));
        assert!(relative.pruning_expired_windows(NOW_MS + 5_000 + WRITE_DEDUPE_MS - 1).five_hour.is_some());
        assert!(relative.pruning_expired_windows(NOW_MS + 5_000 + WRITE_DEDUPE_MS).five_hour.is_none());
        let absolute = snap(NOW_MS, window(NOW_MS + 5_000, false));
        assert!(absolute.pruning_expired_windows(NOW_MS + 4_999).five_hour.is_some());
        assert!(absolute.pruning_expired_windows(NOW_MS + 5_000).five_hour.is_none());
        // A clock that went back reads as the snapshot's own time.
        assert!(absolute.pruning_expired_windows(NOW_MS - 60_000).five_hour.is_some());

        let first = snap(NOW_MS, window(NOW_MS + 3_600_000, true));
        let later = |age: i64, reset: i64| snap(NOW_MS + age, window(reset, true));
        assert!(later(10_000, NOW_MS + 3_600_500).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        assert!(later(10_000, NOW_MS + 3_599_000).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        assert!(later(10_000, NOW_MS + 3_611_000).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        assert!(!later(10_000, NOW_MS + 3_611_001).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        assert!(!later(10_000, NOW_MS + 3_598_999).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        // Too old, or written before the one on disk.
        assert!(!later(WRITE_DEDUPE_MS, NOW_MS + 3_600_000).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        assert!(!later(-1, NOW_MS + 3_600_000).is_duplicate_of(&first, WRITE_DEDUPE_MS));
        // An absolute reset time must be the same; a window that appears is a change.
        let fixed = snap(NOW_MS, window(NOW_MS + 3_600_000, false));
        assert!(snap(NOW_MS + 1, window(NOW_MS + 3_600_000, false)).is_duplicate_of(&fixed, WRITE_DEDUPE_MS));
        assert!(!snap(NOW_MS + 1, window(NOW_MS + 3_600_001, false)).is_duplicate_of(&fixed, WRITE_DEDUPE_MS));
        let mut without = fixed.clone();
        without.five_hour = None;
        assert!(!fixed.is_duplicate_of(&without, WRITE_DEDUPE_MS));
        let mut other_context = snap(NOW_MS + 1, window(NOW_MS + 3_600_000, false));
        other_context.context_percent = Some(20.5);
        assert!(!other_context.is_duplicate_of(&fixed, WRITE_DEDUPE_MS));
    }

    /// What Fugue shows for agy comes from the payload agy hands its status line, whatever the
    /// status line command prints: the level from an effort field, else the display name, else
    /// the id; the tokens from `total_input_tokens`, else the current usage.
    #[test]
    fn statusline_snapshot_reads_agys_effort_and_context_tokens() {
        let snap = parse(
            json!({
                "product": "antigravity",
                "model": { "id": "gemini-stub-xhigh", "display_name": "Gemini Stub (XHigh)" },
                "context_window": { "context_window_size": 1_048_576, "used_percentage": 71.0,
                                    "current_usage": { "input_tokens": 3500, "cache_read_tokens": 355_000 } }
            }),
            "agy",
        );
        assert_eq!(snap.effort.as_deref(), Some("xhigh"));
        assert_eq!(snap.context_used_tokens, Some(358_500));
        assert_eq!(snap.context_percent, Some(71.0));
        let field_first = parse(
            json!({ "model": { "id": "gemini-stub-low", "display_name": "Gemini Stub (Low)" }, "effort": { "level": "high" },
                    "context_window": { "context_window_size": 1000, "total_input_tokens": 420 } }),
            "agy",
        );
        assert_eq!(field_first.effort.as_deref(), Some("high"));
        assert_eq!(field_first.context_used_tokens, Some(420));
        let id_only = parse(json!({ "model": { "id": "gemini-stub-medium", "display_name": "Gemini Stub" } }), "agy");
        assert_eq!(id_only.effort.as_deref(), Some("medium"));
        let none = parse(json!({ "model": { "id": "gemini-4", "display_name": "Gemini 4" } }), "agy");
        assert_eq!(none.effort, None);
        // Starting up (window 0): no reading, tokens included.
        let starting = parse(json!({ "context_window": { "context_window_size": 0, "used_percentage": 0, "total_input_tokens": 0 } }), "agy");
        assert_eq!((starting.context_percent, starting.context_used_tokens), (None, None));
        // Kept and read back.
        let back = Snapshot::from_stored_json(snap.to_stored_json().as_bytes()).expect("reads back");
        assert_eq!((back.effort.as_deref(), back.context_used_tokens), (Some("xhigh"), Some(358_500)));
    }

    #[test]
    fn statusline_snapshot_is_stored_as_the_swift_encoder_writes_it() {
        let snap = Snapshot {
            agent: Some("claude".into()),
            context_percent: Some(18.7),
            context_window_tokens: Some(1_000_000),
            five_hour: Some(QuotaWindow { window_minutes: 300, used_percent: 1.0, resets_at_ms: Some(NOW_MS + 1), reset_relative: false }),
            seven_day: Some(QuotaWindow { window_minutes: 10_080, used_percent: 95.25, resets_at_ms: None, reset_relative: true }),
            quota_buckets: None,
            model: Some("claude-opus-5-5".into()),
            model_display_name: Some("Opus 5.5".into()),
            session_id: Some("s-1".into()),
            transcript_path: Some("/tmp/a b/claude.jsonl".into()),
            timestamp_ms: NOW_MS,
            ..Default::default()
        };
        let stored = snap.to_stored_json();
        assert_eq!(
            stored,
            concat!(
                r#"{"agent":"claude","contextPercent":18.7,"contextWindowTokens":1000000,"#,
                r#""fiveHour":{"resetRelative":false,"resetsAtMs":1800000000001,"usedPercent":1,"windowMinutes":300},"#,
                r#""model":"claude-opus-5-5","modelDisplayName":"Opus 5.5","sessionID":"s-1","#,
                r#""sevenDay":{"resetRelative":true,"usedPercent":95.25,"windowMinutes":10080},"#,
                r#""timestampMs":1800000000000,"transcriptPath":"/tmp/a b/claude.jsonl"}"#
            )
        );
        assert_eq!(Snapshot::from_stored_json(stored.as_bytes()), Some(snap));
        // Only the time is required; null reads as absent; a wrong type spoils the file.
        let bare = Snapshot { timestamp_ms: 5, ..Default::default() };
        assert_eq!(bare.to_stored_json(), r#"{"timestampMs":5}"#);
        assert_eq!(Snapshot::from_stored_json(br#"{"timestampMs":5,"agent":null}"#), Some(bare));
        assert_eq!(Snapshot::from_stored_json(br#"{"agent":"claude"}"#), None);
        assert_eq!(Snapshot::from_stored_json(br#"{"timestampMs":5,"model":7}"#), None);
        assert_eq!(Snapshot::from_stored_json(br#"{"timestampMs":5,"fiveHour":{"usedPercent":1}}"#), None);
        assert_eq!(Snapshot::from_stored_json(b"[]"), None);
    }

    #[test]
    fn statusline_snapshot_preserves_all_antigravity_quota_buckets_and_round_trips() {
        let agy = parse(
            json!({
                "product": "antigravity",
                "model": {"id": "gemini-4-neon-xhigh", "display_name": "Gemini 4 Neon (XHigh)"},
                "context_window": {"used_percentage": 34.0, "context_window_size": 1_048_576},
                "quota": {
                    "gemini-neon-5h": {"remaining_fraction": 0.95, "reset_in_seconds": 7_200},
                    "gemini-argon-5h": {"remaining_fraction": 0.60, "reset_in_seconds": 3_600},
                    "gemini-weekly": {"remaining_fraction": 0.88, "reset_time": "2027-01-20T00:00:00Z"},
                    "3p-5h": {"remaining_fraction": 0.40, "reset_in_seconds": 1_800},
                    "3p-weekly": {"remaining_fraction": 0.25, "reset_time": "2027-01-21T00:00:00Z"},
                    "disabled-5h": {"remaining_fraction": 0.0, "disabled": true}
                }
            }),
            "agy",
        );
        let buckets = agy.quota_buckets.as_ref().expect("all non-disabled buckets preserved");
        assert_eq!(buckets.len(), 5);
        assert_eq!(buckets["gemini-neon-5h"].used_percent, 5.0);
        assert_eq!(buckets["gemini-argon-5h"].used_percent, 40.0);
        assert_eq!(buckets["gemini-weekly"].window_minutes, 10_080);
        assert_eq!(buckets["3p-5h"].used_percent, 60.0);
        assert_eq!(buckets["3p-weekly"].used_percent, 75.0);
        assert!(!buckets.contains_key("disabled-5h"));

        // Routed fiveHour/sevenDay still match the active model (Neon).
        assert_eq!(agy.five_hour.as_ref().unwrap().used_percent, 5.0);
        assert_eq!(agy.seven_day.as_ref().unwrap().used_percent, 12.0);

        // Stored JSON round-trips buckets cleanly.
        let stored = agy.to_stored_json();
        assert!(stored.contains("\"quotaBuckets\""));
        assert_eq!(Snapshot::from_stored_json(stored.as_bytes()), Some(agy.clone()));

        // Dedupe detects a change in an inactive model's bucket.
        let mut changed_3p = agy.clone();
        changed_3p.timestamp_ms += 5_000;
        changed_3p.quota_buckets.as_mut().unwrap().get_mut("3p-5h").unwrap().used_percent = 65.0;
        assert!(!changed_3p.is_duplicate_of(&agy, WRITE_DEDUPE_MS));
        assert!(!changed_3p.is_account_quota_duplicate_of(&agy, WRITE_DEDUPE_MS));
    }
}
