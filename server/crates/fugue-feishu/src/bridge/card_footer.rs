//! The context band under a finished card's reply: model, context use, quota windows, reply time
//! and the segments of the user's footer extension command, as the Mac app builds it. A port of
//! `FeishuCardFooterProvider.swift` (config and output parser, footer context, command runner,
//! non-blocking extension cache, footer formatter).
//!
//! The extension command runs as `/bin/sh -c <command>` on Unix. On Windows it runs with the
//! first `sh.exe` on the server's `PATH` (Git for Windows ships one); without one the runner
//! reports [`FooterCommandError::NotAvailable`] and the footer simply has no extension segments.

use crate::schedule::precondition::{augmented_path, default_home_directory};
use chrono::{DateTime, Utc};
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::{Arc, Weak};
use std::time::Duration;
use tokio::io::AsyncReadExt;

// MARK: - Extension config and output parser

pub const DEFAULT_REFRESH_SECONDS: i64 = 60;
pub const MIN_REFRESH_SECONDS: i64 = 10;
pub const MAX_REFRESH_SECONDS: i64 = 3_600;
pub const MAX_COMMAND_LENGTH: usize = 1_024;
pub const MAX_SEGMENTS: usize = 4;
pub const MAX_SEGMENT_CHARS: usize = 40;
pub const COMMAND_TIMEOUT: Duration = Duration::from_secs(3);
pub const MAX_OUTPUT_BYTES: usize = 16 * 1024;
pub const STALE_TTL_SECONDS: f64 = 600.0;

/// The user's footer extension command and how often it refreshes
/// (`FeishuCardFooterExtensionConfig`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FooterExtensionConfig {
    pub command: String,
    pub refresh_seconds: i64,
}

impl FooterExtensionConfig {
    /// None for an empty command or one over 1,024 characters; the refresh interval is clamped to
    /// 10…3,600 seconds.
    pub fn new(raw_command: &str, refresh_seconds: i64) -> Option<Self> {
        let trimmed = raw_command.trim();
        if trimmed.is_empty() || trimmed.chars().count() > MAX_COMMAND_LENGTH {
            return None;
        }
        Some(Self {
            command: trimmed.to_string(),
            refresh_seconds: refresh_seconds.clamp(MIN_REFRESH_SECONDS, MAX_REFRESH_SECONDS),
        })
    }

    /// Footer segments from the command's stdout: `{"segments": [...]}` or one per line, control
    /// characters made spaces, whitespace collapsed, at most 4 segments of at most 40 characters.
    pub fn parse_output(stdout: &str) -> Vec<String> {
        let trimmed = stdout.trim();
        if trimmed.is_empty() {
            return Vec::new();
        }
        let mut raw_items: Option<Vec<String>> = None;
        if trimmed.starts_with('{') {
            if let Ok(serde_json::Value::Object(json)) = serde_json::from_str::<serde_json::Value>(trimmed) {
                if let Some(serde_json::Value::Array(segments)) = json.get("segments") {
                    raw_items = Some(segments.iter().filter_map(|s| s.as_str().map(String::from)).collect());
                }
            }
        }
        let candidates = raw_items.unwrap_or_else(|| split_newlines(trimmed));
        let mut out = Vec::new();
        for raw in candidates {
            if let Some(cleaned) = clean_segment(&raw) {
                out.push(cleaned);
                if out.len() >= MAX_SEGMENTS {
                    break;
                }
            }
        }
        out
    }
}

/// `components(separatedBy: .newlines)`.
fn split_newlines(text: &str) -> Vec<String> {
    text.split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}']).map(String::from).collect()
}

fn clean_segment(raw: &str) -> Option<String> {
    let spaced: String = raw
        .chars()
        .map(|c| {
            let v = c as u32;
            if v < 0x20 || v == 0x7F || v == 0x2028 || v == 0x2029 {
                ' '
            } else {
                c
            }
        })
        .collect();
    let collapsed = spaced.split_whitespace().collect::<Vec<_>>().join(" ");
    let collapsed = collapsed.trim();
    if collapsed.is_empty() {
        return None;
    }
    if collapsed.chars().count() > MAX_SEGMENT_CHARS {
        let mut out: String = collapsed.chars().take(MAX_SEGMENT_CHARS - 1).collect();
        out.push('…');
        return Some(out);
    }
    Some(collapsed.to_string())
}

// MARK: - Footer context

/// What the extension command is told about the card (`FeishuCardFooterContext`).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct FooterContext {
    pub app_id: String,
    pub agent_name: String,
    pub workspace_name: String,
    pub working_directory: String,
    pub session_id: String,
    pub model: String,
    pub context_percent: Option<i64>,
    pub elapsed_seconds: Option<f64>,
}

impl FooterContext {
    /// One cache entry per bot, agent and session.
    pub fn cache_key(&self) -> String {
        let app = if self.app_id.is_empty() { "_default" } else { self.app_id.as_str() };
        format!("{app}|{}|{}", self.agent_name.trim().to_lowercase(), self.session_id.trim())
    }

    /// Changes when a new turn's metadata arrives, so the command refreshes early.
    pub fn context_fingerprint(&self) -> String {
        let pct = self.context_percent.map(|p| p.to_string()).unwrap_or_default();
        let elapsed = self.formatted_elapsed().unwrap_or_default();
        format!("{}|{pct}|{elapsed}", self.model)
    }

    fn formatted_elapsed(&self) -> Option<String> {
        let e = self.elapsed_seconds?;
        (e.is_finite() && e >= 0.0).then(|| format!("{e:.1}"))
    }

    /// The variables the command sees (also botmux's names).
    pub fn environment_overrides(&self) -> HashMap<String, String> {
        let mut env: HashMap<String, String> = [
            ("FUGUE_FEISHU_APP_ID", self.app_id.clone()),
            ("FUGUE_FEISHU_AGENT", self.agent_name.clone()),
            ("BOTMUX_LARK_APP_ID", self.app_id.clone()),
            ("BOTMUX_CLI_ID", self.agent_name.to_lowercase()),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_string(), v))
        .collect();
        if !self.workspace_name.is_empty() {
            env.insert("FUGUE_FEISHU_WORKSPACE".into(), self.workspace_name.clone());
        }
        if !self.working_directory.is_empty() {
            env.insert("FUGUE_FEISHU_CWD".into(), self.working_directory.clone());
        }
        if !self.session_id.is_empty() {
            env.insert("FUGUE_FEISHU_SESSION_ID".into(), self.session_id.clone());
        }
        if !self.model.is_empty() {
            env.insert("FUGUE_FEISHU_MODEL".into(), self.model.clone());
        }
        if let Some(pct) = self.context_percent {
            env.insert("FUGUE_FEISHU_CTX_PCT".into(), pct.to_string());
        }
        if let Some(elapsed) = self.formatted_elapsed() {
            env.insert("FUGUE_FEISHU_ELAPSED_SEC".into(), elapsed);
        }
        env
    }
}

// MARK: - Command runner

/// Why the extension command gave no output.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FooterCommandError {
    /// No POSIX shell to run it with on this platform (Windows without `sh.exe` on `PATH`).
    NotAvailable,
    SpawnFailed(String),
    TimedOut,
    /// Exited unsuccessfully (exit code when there was one).
    Failed(Option<i32>),
    /// Wrote more than 16 KB to stdout.
    OutputTooLarge,
}

impl std::fmt::Display for FooterCommandError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotAvailable => write!(f, "footer extension commands need a POSIX shell (sh), which is not available on this server"),
            Self::SpawnFailed(e) => write!(f, "footer extension command failed to start: {e}"),
            Self::TimedOut => write!(f, "footer extension command timed out"),
            Self::Failed(Some(code)) => write!(f, "footer extension command exited with status {code}"),
            Self::Failed(None) => write!(f, "footer extension command failed"),
            Self::OutputTooLarge => write!(f, "footer extension command wrote more than {MAX_OUTPUT_BYTES} bytes"),
        }
    }
}

impl std::error::Error for FooterCommandError {}

/// The shell that runs extension commands: `/bin/sh` on Unix, the first `sh.exe` on `PATH` on
/// Windows, None elsewhere.
pub fn footer_shell(path_var: Option<&str>) -> Option<PathBuf> {
    #[cfg(unix)]
    {
        let _ = path_var;
        Some(PathBuf::from("/bin/sh"))
    }
    #[cfg(windows)]
    {
        path_var
            .unwrap_or("")
            .split(';')
            .filter(|d| !d.is_empty())
            .map(|d| std::path::Path::new(d).join("sh.exe"))
            .find(|p| p.is_file())
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path_var;
        None
    }
}

/// Runs `sh -c <command>` with stdin closed, stderr discarded, the server's environment plus
/// `environment_overrides` (and the usual tool directories added to `PATH`), at most 16 KB of
/// stdout and a `timeout`. Only a successful exit counts.
pub async fn run_command(
    command: &str,
    environment_overrides: &HashMap<String, String>,
    timeout: Duration,
) -> Result<String, FooterCommandError> {
    let path_var = std::env::var("PATH").ok();
    let Some(shell) = footer_shell(path_var.as_deref()) else {
        return Err(FooterCommandError::NotAvailable);
    };
    let mut cmd = tokio::process::Command::new(&shell);
    cmd.arg("-c")
        .arg(command)
        .env("PATH", augmented_path(path_var.as_deref(), &default_home_directory()))
        .envs(environment_overrides)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let mut child = cmd.spawn().map_err(|e| FooterCommandError::SpawnFailed(e.to_string()))?;
    let mut stdout = child.stdout.take();
    let work = async {
        let mut captured = Vec::new();
        if let Some(out) = stdout.as_mut() {
            let mut limited = out.take(MAX_OUTPUT_BYTES as u64 + 1);
            limited.read_to_end(&mut captured).await.map_err(|e| FooterCommandError::SpawnFailed(e.to_string()))?;
        }
        if captured.len() > MAX_OUTPUT_BYTES {
            return Err(FooterCommandError::OutputTooLarge);
        }
        let status = child.wait().await.map_err(|e| FooterCommandError::SpawnFailed(e.to_string()))?;
        if !status.success() {
            return Err(FooterCommandError::Failed(status.code()));
        }
        Ok(String::from_utf8_lossy(&captured).into_owned())
    };
    match tokio::time::timeout(timeout, work).await {
        Ok(result) => result,
        Err(_) => Err(FooterCommandError::TimedOut),
    }
}

/// Runs an extension command and gives its stdout, or None when it failed (`Runner`). Inject a
/// fake one in tests.
pub type FooterRunner =
    Arc<dyn Fn(String, HashMap<String, String>) -> BoxFuture<'static, Option<String>> + Send + Sync>;

/// The real runner: [`run_command`] with the 3 s timeout, failures as None.
pub fn default_runner() -> FooterRunner {
    Arc::new(|command, env| {
        Box::pin(async move {
            match run_command(&command, &env, COMMAND_TIMEOUT).await {
                Ok(output) => Some(output),
                Err(err) => {
                    tracing::debug!("{err}");
                    None
                }
            }
        })
    })
}

// MARK: - Non-blocking extension cache

pub type Clock = Arc<dyn Fn() -> DateTime<Utc> + Send + Sync>;

struct Entry {
    command: String,
    segments: Option<Vec<String>>,
    succeeded_at: Option<DateTime<Utc>>,
    last_attempt_at: Option<DateTime<Utc>>,
    last_context_fingerprint: Option<String>,
    in_flight: Option<tokio::task::JoinHandle<()>>,
}

impl Entry {
    fn new(command: &str) -> Self {
        Self {
            command: command.to_string(),
            segments: None,
            succeeded_at: None,
            last_attempt_at: None,
            last_context_fingerprint: None,
            in_flight: None,
        }
    }

    fn cancel(&mut self) {
        if let Some(task) = self.in_flight.take() {
            task.abort();
        }
    }
}

struct CacheState {
    entries: HashMap<String, Entry>,
    runner: FooterRunner,
    now: Clock,
    stale_ttl_seconds: f64,
    min_context_change_refresh_seconds: f64,
}

/// Footer extension output per bot, agent and session (`FeishuCardFooterExtensionCache`).
/// Reading never waits for the command: a due refresh runs in the background (on the current
/// Tokio runtime; outside one no refresh starts), a failed refresh keeps the last good segments,
/// and segments older than the stale TTL (600 s) are dropped.
#[derive(Clone)]
pub struct FooterExtensionCache {
    state: Arc<Mutex<CacheState>>,
}

fn seconds_between(later: DateTime<Utc>, earlier: DateTime<Utc>) -> f64 {
    (later - earlier).num_milliseconds() as f64 / 1000.0
}

impl Default for FooterExtensionCache {
    fn default() -> Self {
        Self::new(default_runner())
    }
}

impl FooterExtensionCache {
    pub fn new(runner: FooterRunner) -> Self {
        Self {
            state: Arc::new(Mutex::new(CacheState {
                entries: HashMap::new(),
                runner,
                now: Arc::new(Utc::now),
                stale_ttl_seconds: STALE_TTL_SECONDS,
                min_context_change_refresh_seconds: 1.0,
            })),
        }
    }

    pub fn set_runner(&self, runner: FooterRunner) {
        self.state.lock().runner = runner;
    }

    pub fn set_clock(&self, now: Clock) {
        self.state.lock().now = now;
    }

    pub fn set_stale_ttl_seconds(&self, seconds: f64) {
        self.state.lock().stale_ttl_seconds = seconds;
    }

    pub fn set_min_context_change_refresh_seconds(&self, seconds: f64) {
        self.state.lock().min_context_change_refresh_seconds = seconds;
    }

    /// The cached segments for `context`, at once; schedules a background refresh when the
    /// refresh interval passed or the turn metadata changed. `on_refreshed` runs after a refresh
    /// that changed the segments. Without a config the entry is dropped and nothing is shown.
    pub fn cached_segments(
        &self,
        config: Option<&FooterExtensionConfig>,
        context: &FooterContext,
        on_refreshed: Option<Box<dyn FnOnce() + Send>>,
    ) -> Vec<String> {
        let key = context.cache_key();
        let mut state = self.state.lock();
        let Some(config) = config else {
            if let Some(mut existing) = state.entries.remove(&key) {
                existing.cancel();
            }
            return Vec::new();
        };
        let current = (state.now)();
        if state.entries.get(&key).map(|e| e.command.as_str()) != Some(config.command.as_str()) {
            if let Some(existing) = state.entries.get_mut(&key) {
                existing.cancel();
            }
            state.entries.insert(key.clone(), Entry::new(&config.command));
        }
        let refresh_interval = config.refresh_seconds as f64;
        let fingerprint = context.context_fingerprint();
        let min_change = state.min_context_change_refresh_seconds;
        let should_refresh = match state.entries.get(&key) {
            None => true,
            Some(entry) if entry.in_flight.is_some() => false,
            Some(entry) => match entry.last_attempt_at {
                None => true,
                Some(last) => {
                    let elapsed = seconds_between(current, last);
                    elapsed >= refresh_interval
                        || (entry.last_context_fingerprint.as_deref() != Some(fingerprint.as_str()) && elapsed >= min_change)
                }
            },
        };
        if should_refresh {
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                let runner = state.runner.clone();
                let weak: Weak<Mutex<CacheState>> = Arc::downgrade(&self.state);
                let command = config.command.clone();
                let env = context.environment_overrides();
                let task_key = key.clone();
                if let Some(entry) = state.entries.get_mut(&key) {
                    entry.last_attempt_at = Some(current);
                    entry.last_context_fingerprint = Some(fingerprint);
                }
                let task = handle.spawn(async move {
                    let raw = runner(command.clone(), env).await;
                    let Some(state) = weak.upgrade() else { return };
                    let changed = {
                        let mut state = state.lock();
                        let now = (state.now)();
                        let Some(entry) = state.entries.get_mut(&task_key).filter(|e| e.command == command) else {
                            return;
                        };
                        entry.in_flight = None;
                        match raw {
                            Some(raw) => {
                                let parsed = FooterExtensionConfig::parse_output(&raw);
                                let changed = entry.segments.as_ref() != Some(&parsed);
                                entry.segments = Some(parsed);
                                entry.succeeded_at = Some(now);
                                changed
                            }
                            None => false,
                        }
                    };
                    if changed {
                        if let Some(callback) = on_refreshed {
                            callback();
                        }
                    }
                });
                if let Some(entry) = state.entries.get_mut(&key) {
                    entry.in_flight = Some(task);
                }
            }
        }
        let ttl = state.stale_ttl_seconds;
        match state.entries.get(&key) {
            Some(Entry { succeeded_at: Some(ok_at), segments: Some(segments), .. })
                if seconds_between(current, *ok_at) <= ttl =>
            {
                segments.clone()
            }
            _ => Vec::new(),
        }
    }

    /// Runs the command now and caches its segments (the Settings "Test" button). None when the
    /// command failed.
    pub async fn refresh_now(&self, config: &FooterExtensionConfig, context: &FooterContext) -> Option<Vec<String>> {
        let key = context.cache_key();
        let runner = {
            let mut state = self.state.lock();
            if let Some(existing) = state.entries.get_mut(&key) {
                existing.cancel();
            }
            let mut entry = Entry::new(&config.command);
            entry.last_attempt_at = Some((state.now)());
            entry.last_context_fingerprint = Some(context.context_fingerprint());
            state.entries.insert(key.clone(), entry);
            state.runner.clone()
        };
        let raw = runner(config.command.clone(), context.environment_overrides()).await?;
        let parsed = FooterExtensionConfig::parse_output(&raw);
        let mut state = self.state.lock();
        let now = (state.now)();
        if let Some(entry) = state.entries.get_mut(&key) {
            entry.segments = Some(parsed.clone());
            entry.succeeded_at = Some(now);
        }
        Some(parsed)
    }

    pub fn reset(&self) {
        let mut state = self.state.lock();
        for entry in state.entries.values_mut() {
            entry.cancel();
        }
        state.entries.clear();
    }
}

// MARK: - Usage snapshot and footer formatter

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

fn segment_matches_key(segment: &str, lower_key: &str) -> bool {
    let trimmed = segment.trim().to_ascii_lowercase();
    trimmed
        .strip_prefix(lower_key)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with(char::is_whitespace))
}

/// The footer line (`FeishuCardFooterFormatter.buildFooter`): model, context or token use, live
/// quota windows, reply time and extension segments joined by ` · `; None when empty.
///
/// Usage is always shown, and so is the reply time of a finished turn (`show_reply_timing`: the
/// turn finished). Both were settings (`show_card_usage`, `show_reply_timing`); neither is read.
///
/// When built-in usage already emits `ctx` or an active quota window (e.g. `5h`, `7d`), matching
/// segments from `extension_segments` are skipped so the fresher built-in reading is shown once;
/// non-overlapping extension segments (and fallback windows when built-in has none) are kept.
pub fn build_footer(
    usage: Option<&UsageSnapshot>,
    elapsed_seconds: Option<f64>,
    show_reply_timing: bool,
    extension_segments: &[String],
    now: DateTime<Utc>,
) -> Option<String> {
    let mut parts: Vec<String> = Vec::new();
    let extension_has_context = extension_segments.iter().any(|s| segment_matches_key(s, "ctx"));
    let mut emitted_context = false;
    let mut emitted_quota_windows: Vec<String> = Vec::new();

    if let Some(usage) = usage {
        if let Some(model) = usage.model.as_deref().map(str::trim).filter(|m| !m.is_empty()) {
            parts.push(compact_model_name(model));
        }
        if let Some(pct) = usage.context_percent() {
            match (usage.context_used_tokens, usage.context_window_tokens) {
                (Some(used), Some(window)) => {
                    parts.push(format!("ctx {pct}% ({}/{})", format_token_count(used), format_token_count(window)))
                }
                _ => parts.push(format!("ctx {pct}%")),
            }
            emitted_context = true;
        } else if !extension_has_context {
            if let (Some(input), Some(output)) = (usage.input_tokens, usage.output_tokens) {
                if input > 0 || output > 0 {
                    parts.push(format!("in {} · out {}", format_token_count(input), format_token_count(output)));
                }
            }
        }
        let mut active_by_name: HashMap<String, &QuotaWindow> = HashMap::new();
        for window in usage.quota_windows.iter().filter(|w| w.resets_at.is_none_or(|r| r > now)) {
            let lower_name = format_quota_window_name(window.window_minutes).to_ascii_lowercase();
            active_by_name.insert(lower_name, window);
        }
        let mut active: Vec<&QuotaWindow> = active_by_name.values().copied().collect();
        active.sort_by_key(|w| w.window_minutes);
        for window in active {
            let name = format_quota_window_name(window.window_minutes);
            emitted_quota_windows.push(name.to_ascii_lowercase());
            let pct = window.used_percent.clamp(0, 100);
            match window.resets_at {
                Some(resets_at) if seconds_between(resets_at, now) > 0.0 => {
                    parts.push(format!("{name} {pct}% ({})", format_countdown(seconds_between(resets_at, now))))
                }
                _ => parts.push(format!("{name} {pct}%")),
            }
        }
    }

    if show_reply_timing {
        if let Some(raw) = elapsed_seconds.or_else(|| usage.and_then(|u| u.turn_duration_seconds)) {
            if raw.is_finite() && raw >= 0.1 {
                parts.push(format!("⏱ {}", format_elapsed(raw)));
            }
        }
    }
    for segment in extension_segments {
        if segment.trim().is_empty() {
            continue;
        }
        if emitted_context && segment_matches_key(segment, "ctx") {
            continue;
        }
        if emitted_quota_windows.iter().any(|win| segment_matches_key(segment, win)) {
            continue;
        }
        parts.push(segment.clone());
    }
    (!parts.is_empty()).then(|| parts.join(" · "))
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

/// A model name without a trailing `-YYYYMMDD` date.
pub fn compact_model_name(raw: &str) -> String {
    let trimmed = raw.trim();
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() > 10 {
        let suffix = &chars[chars.len() - 9..];
        if suffix[0] == '-' && suffix[1..].iter().all(|c| c.is_numeric()) {
            return chars[..chars.len() - 9].iter().collect();
        }
    }
    trimmed.to_string()
}

/// `1.2M`, `45.0k`, `272k`, `640`.
pub fn format_token_count(count: i64) -> String {
    if count >= 1_000_000 {
        return format!("{:.1}M", count as f64 / 1_000_000.0);
    }
    if count >= 1_000 {
        let k = count as f64 / 1_000.0;
        return if k >= 100.0 { format!("{k:.0}k") } else { format!("{k:.1}k") };
    }
    count.to_string()
}

/// `7d`, `5h`, `30m`.
pub fn format_quota_window_name(minutes: i64) -> String {
    if minutes > 0 && minutes % 1440 == 0 {
        return format!("{}d", minutes / 1440);
    }
    if minutes > 0 && minutes % 60 == 0 {
        return format!("{}h", minutes / 60);
    }
    format!("{}m", minutes.max(1))
}

/// `2d4h`, `3h25m`, `12m` (at least a minute).
pub fn format_countdown(seconds: f64) -> String {
    let total = 60.max(seconds as i64);
    let days = total / 86_400;
    let hours = (total % 86_400) / 3_600;
    let mins = (total % 3_600) / 60;
    if days > 0 {
        return format!("{days}d{hours}h");
    }
    if hours > 0 {
        return format!("{hours}h{mins}m");
    }
    format!("{mins}m")
}

/// `4.2s`, `18s`, `2m 5s`, `1h 3m`.
pub fn format_elapsed(seconds: f64) -> String {
    if seconds < 10.0 {
        return format!("{seconds:.1}s");
    }
    let whole = seconds.round() as i64;
    if whole < 60 {
        return format!("{whole}s");
    }
    let mins = whole / 60;
    let rem = whole % 60;
    if mins < 60 {
        return if rem == 0 { format!("{mins}m") } else { format!("{mins}m {rem}s") };
    }
    let hrs = mins / 60;
    let rem_mins = mins % 60;
    if rem_mins == 0 { format!("{hrs}h") } else { format!("{hrs}h {rem_mins}m") }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn fixed_clock(start: DateTime<Utc>) -> (Arc<Mutex<DateTime<Utc>>>, Clock) {
        let now = Arc::new(Mutex::new(start));
        let reader = now.clone();
        (now, Arc::new(move || *reader.lock()))
    }

    fn t0() -> DateTime<Utc> {
        DateTime::from_timestamp(1_800_000_000, 0).unwrap()
    }

    fn advance(now: &Arc<Mutex<DateTime<Utc>>>, seconds: i64) {
        let mut guard = now.lock();
        *guard += chrono::Duration::seconds(seconds);
    }

    #[test]
    fn the_parser_reads_json_and_lines_within_limits_and_drops_control_characters() {
        let json_out = r#"{"segments": ["  5h 20%\n\t ", "7d 65% (2d4h)", "", "three", "four", "five-dropped"]}"#;
        assert_eq!(FooterExtensionConfig::parse_output(json_out), ["5h 20%", "7d 65% (2d4h)", "three", "four"]);

        let long_line = "a".repeat(60);
        let plain = format!("line one\u{07}\n\n{long_line}\n");
        let parsed = FooterExtensionConfig::parse_output(&plain);
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0], "line one");
        assert_eq!(parsed[1].chars().count(), MAX_SEGMENT_CHARS);
        assert!(parsed[1].ends_with('…'));

        assert_eq!(FooterExtensionConfig::new("   ", DEFAULT_REFRESH_SECONDS), None);
        assert_eq!(FooterExtensionConfig::new("echo hi", 1).unwrap().refresh_seconds, MIN_REFRESH_SECONDS);
        assert_eq!(FooterExtensionConfig::new("echo hi", 99_999).unwrap().refresh_seconds, MAX_REFRESH_SECONDS);
    }

    #[tokio::test]
    async fn the_cache_refreshes_in_the_background_keeps_the_last_value_on_error_and_expires_it() {
        let next_output: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(Some(r#"{"segments":["7d 12%"]}"#.into())));
        let calls = Arc::new(AtomicUsize::new(0));
        let (out, count) = (next_output.clone(), calls.clone());
        let cache = FooterExtensionCache::new(Arc::new(move |_, _| {
            count.fetch_add(1, Ordering::SeqCst);
            let value = out.lock().clone();
            Box::pin(async move { value })
        }));
        let (now, clock) = fixed_clock(t0());
        cache.set_clock(clock);
        cache.set_stale_ttl_seconds(600.0);
        let config = FooterExtensionConfig::new("fake-script", 60).unwrap();
        let context = FooterContext { app_id: "cli_test".into(), agent_name: "Claude".into(), ..Default::default() };

        // The first read returns at once, empty, and refreshes in the background.
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        let initial = cache.cached_segments(Some(&config), &context, Some(Box::new(move || {
            let _ = tx.send(());
        })));
        assert!(initial.is_empty());
        tokio::time::timeout(Duration::from_secs(2), rx).await.expect("refresh finished").unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // Within the refresh interval: the cached value, no new run.
        advance(&now, 30);
        assert_eq!(cache.cached_segments(Some(&config), &context, None), ["7d 12%"]);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // The interval passed and the command fails: the last good value stays.
        advance(&now, 40);
        *next_output.lock() = None;
        assert_eq!(cache.cached_segments(Some(&config), &context, None), ["7d 12%"]);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert_eq!(cache.cached_segments(Some(&config), &context, None), ["7d 12%"]);

        // Past the stale TTL the value is dropped.
        advance(&now, 650);
        assert!(cache.cached_segments(Some(&config), &context, None).is_empty());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_runner_runs_the_shell_with_the_compatibility_variables() {
        let cache = FooterExtensionCache::default();
        let config = FooterExtensionConfig::new(
            r#"printf '{"segments":["%s","%s"]}' "$BOTMUX_CLI_ID" "$FUGUE_FEISHU_APP_ID""#,
            60,
        )
        .unwrap();
        let context = FooterContext {
            app_id: "cli_env_check".into(),
            agent_name: "Codex".into(),
            workspace_name: "Demo".into(),
            working_directory: "/tmp".into(),
            ..Default::default()
        };
        assert_eq!(cache.refresh_now(&config, &context).await, Some(vec!["codex".to_string(), "cli_env_check".to_string()]));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_failing_slow_or_noisy_command_gives_no_output() {
        let env = HashMap::new();
        assert_eq!(run_command("exit 3", &env, COMMAND_TIMEOUT).await, Err(FooterCommandError::Failed(Some(3))));
        assert_eq!(run_command("sleep 5", &env, Duration::from_millis(200)).await, Err(FooterCommandError::TimedOut));
        assert_eq!(
            run_command("head -c 20000 /dev/zero | tr '\\0' a", &env, COMMAND_TIMEOUT).await,
            Err(FooterCommandError::OutputTooLarge)
        );
    }

    #[test]
    fn without_a_shell_the_runner_says_it_is_not_available() {
        #[cfg(windows)]
        assert_eq!(footer_shell(Some("")), None);
        #[cfg(unix)]
        assert_eq!(footer_shell(Some("")), Some(PathBuf::from("/bin/sh")));
        assert!(FooterCommandError::NotAvailable.to_string().contains("not available"));
    }

    #[tokio::test]
    async fn the_cache_keeps_agents_and_sessions_of_one_bot_apart() {
        let cache = FooterExtensionCache::new(Arc::new(|_, env: HashMap<String, String>| {
            let agent = env.get("FUGUE_FEISHU_AGENT").cloned().unwrap_or_default();
            let sid = env.get("FUGUE_FEISHU_SESSION_ID").cloned().unwrap_or_default();
            Box::pin(async move { Some(format!("{agent}|{sid}")) })
        }));
        let config = FooterExtensionConfig::new("quota-script", 60).unwrap();
        let claude = FooterContext {
            app_id: "cli_shared".into(),
            agent_name: "Claude Code".into(),
            session_id: "sess-a".into(),
            ..Default::default()
        };
        let agy = FooterContext {
            app_id: "cli_shared".into(),
            agent_name: "Antigravity".into(),
            session_id: "conv-b".into(),
            ..Default::default()
        };
        assert_eq!(cache.refresh_now(&config, &claude).await, Some(vec!["Claude Code|sess-a".to_string()]));
        assert_eq!(cache.refresh_now(&config, &agy).await, Some(vec!["Antigravity|conv-b".to_string()]));
        assert_eq!(cache.cached_segments(Some(&config), &claude, None), ["Claude Code|sess-a"]);
        assert_eq!(cache.cached_segments(Some(&config), &agy, None), ["Antigravity|conv-b"]);
    }

    #[tokio::test]
    async fn turn_metadata_reaches_the_command_and_a_new_turn_refreshes_early() {
        let calls = Arc::new(AtomicUsize::new(0));
        let count = calls.clone();
        let cache = FooterExtensionCache::new(Arc::new(move |_, env: HashMap<String, String>| {
            count.fetch_add(1, Ordering::SeqCst);
            let get = |k: &str| env.get(k).cloned().unwrap_or_default();
            let out = format!("{} {}% {}s", get("FUGUE_FEISHU_MODEL"), get("FUGUE_FEISHU_CTX_PCT"), get("FUGUE_FEISHU_ELAPSED_SEC"));
            Box::pin(async move { Some(out) })
        }));
        let (now, clock) = fixed_clock(t0());
        cache.set_clock(clock);
        let config = FooterExtensionConfig::new("custom-footer", 60).unwrap();
        let turn = |pct: i64, elapsed: f64| FooterContext {
            app_id: "cli_ext".into(),
            agent_name: "Claude Code".into(),
            session_id: "sess-1".into(),
            model: "claude-opus-5-5".into(),
            context_percent: Some(pct),
            elapsed_seconds: Some(elapsed),
            ..Default::default()
        };
        let turn1 = turn(22, 4.5);
        assert_eq!(cache.refresh_now(&config, &turn1).await, Some(vec!["claude-opus-5-5 22% 4.5s".to_string()]));
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        advance(&now, 5);
        assert_eq!(cache.cached_segments(Some(&config), &turn1, None), ["claude-opus-5-5 22% 4.5s"]);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        let turn2 = turn(28, 9.2);
        advance(&now, 5);
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        cache.cached_segments(Some(&config), &turn2, Some(Box::new(move || {
            let _ = tx.send(());
        })));
        tokio::time::timeout(Duration::from_secs(2), rx).await.expect("refresh finished").unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert_eq!(cache.cached_segments(Some(&config), &turn2, None), ["claude-opus-5-5 28% 9.2s"]);
    }

    /// The agent's own count of its context (its status line) is the percentage shown.
    #[test]
    fn the_context_the_agent_reports_is_shown_over_the_one_worked_out() {
        let mut usage = UsageSnapshot {
            model: Some("claude-opus-4-8".into()),
            context_used_tokens: Some(150_000),
            context_window_tokens: Some(1_000_000),
            reported_context_percent: Some(17),
            ..UsageSnapshot::default()
        };
        assert_eq!(usage.context_percent(), Some(17));
        let footer = build_footer(Some(&usage), None, false, &[], Utc::now()).unwrap();
        assert_eq!(footer, "claude-opus-4-8 · ctx 17% (150k/1.0M)");
        // The report alone is enough for a footer.
        usage = UsageSnapshot { reported_context_percent: Some(140), ..UsageSnapshot::default() };
        assert!(!usage.is_empty());
        assert_eq!(build_footer(Some(&usage), None, false, &[], Utc::now()).as_deref(), Some("ctx 100%"));
    }

    /// The footer half of `testSummarizeClaudeExtractsModelContextAndTurnDuration`, on the usage
    /// the Claude summarizer yields (the summarizer is not ported here).
    #[test]
    fn a_claude_footer_shows_the_compact_model_context_and_reply_time() {
        let usage = UsageSnapshot {
            model: Some("claude-sonnet-4-6-20260201".into()),
            input_tokens: Some(1_200),
            output_tokens: Some(640),
            cache_read_tokens: Some(42_000),
            cache_create_tokens: Some(1_800),
            context_used_tokens: Some(45_000),
            context_window_tokens: Some(200_000),
            reported_context_percent: None,
            quota_windows: Vec::new(),
            turn_duration_seconds: Some(4.25),
        };
        assert_eq!(usage.context_percent(), Some(23));
        let footer = build_footer(Some(&usage), None, true, &[], Utc::now()).unwrap();
        assert!(footer.contains("claude-sonnet-4-6"), "{footer}");
        assert!(!footer.contains("20260201"), "{footer}");
        assert!(footer.contains("ctx 23% (45.0k/200k)"), "{footer}");
        assert!(footer.contains("⏱ 4.2s") || footer.contains("⏱ 4.3s"), "{footer}");
    }

    /// The footer half of `testSummarizeCodexExtractsTokenCountAndQuotaWindows`.
    #[test]
    fn a_codex_footer_shows_live_quota_windows_and_drops_expired_ones() {
        let now = t0();
        let usage = UsageSnapshot {
            model: Some("gpt-5.4".into()),
            context_used_tokens: Some(31_500),
            context_window_tokens: Some(272_000),
            quota_windows: vec![
                QuotaWindow {
                    window_minutes: 300,
                    used_percent: 35,
                    resets_at: Some(now + chrono::Duration::seconds(3 * 3600 + 25 * 60)),
                },
                QuotaWindow { window_minutes: 10_080, used_percent: 82, resets_at: Some(now - chrono::Duration::seconds(300)) },
            ],
            ..Default::default()
        };
        let footer = build_footer(Some(&usage), Some(18.4), true, &["7d 41%".to_string()], now).unwrap();
        assert!(footer.contains("gpt-5.4"), "{footer}");
        assert!(footer.contains("ctx 12% (31.5k/272k)"), "{footer}");
        assert!(footer.contains("5h 35% (3h25m)"), "{footer}");
        assert!(!footer.contains("82%"), "{footer}");
        assert!(footer.contains("⏱ 18s"), "{footer}");
        assert!(footer.contains("7d 41%"), "{footer}");
    }

    /// The footer assertion of `testReduceStepPreservesUsageAndQuotaAcrossClaudeCodexAndAntigravity`.
    #[test]
    fn an_extension_context_segment_replaces_the_in_out_fallback() {
        let usage = UsageSnapshot {
            model: Some("gemini-4-neon-xhigh".into()),
            input_tokens: Some(162_500),
            output_tokens: Some(1_200),
            cache_read_tokens: Some(160_000),
            ..Default::default()
        };
        let with_ctx = build_footer(
            Some(&usage),
            Some(5.5),
            true,
            &["ctx 17%".to_string(), "5h 4% (3h10m)".to_string()],
            Utc::now(),
        );
        assert_eq!(with_ctx.as_deref(), Some("gemini-4-neon-xhigh · ⏱ 5.5s · ctx 17% · 5h 4% (3h10m)"));
        let without = build_footer(Some(&usage), None, false, &[], Utc::now());
        assert_eq!(without.as_deref(), Some("gemini-4-neon-xhigh · in 162k · out 1.2k"));
    }

    #[test]
    fn formatting_helpers_match_the_app() {
        assert_eq!(format_token_count(640), "640");
        assert_eq!(format_token_count(45_000), "45.0k");
        assert_eq!(format_token_count(272_000), "272k");
        assert_eq!(format_token_count(1_250_000), "1.2M");
        assert_eq!(format_quota_window_name(300), "5h");
        assert_eq!(format_quota_window_name(10_080), "7d");
        assert_eq!(format_quota_window_name(0), "1m");
        assert_eq!(format_countdown(10.0), "1m");
        assert_eq!(format_countdown(2.0 * 86_400.0 + 4.0 * 3600.0 + 59.0), "2d4h");
        assert_eq!(format_elapsed(4.25), "4.2s");
        assert_eq!(format_elapsed(18.4), "18s");
        assert_eq!(format_elapsed(125.0), "2m 5s");
        assert_eq!(format_elapsed(3_780.0), "1h 3m");
        assert_eq!(format_elapsed(7_200.0), "2h");
        assert_eq!(compact_model_name(" claude-opus-4-6-20260101 "), "claude-opus-4-6");
        assert_eq!(compact_model_name("gpt-5.4"), "gpt-5.4");
        assert!(build_footer(None, None, true, &[], Utc::now()).is_none());
    }

    #[test]
    fn the_context_names_its_cache_key_fingerprint_and_environment() {
        let context = FooterContext {
            app_id: String::new(),
            agent_name: " Codex ".into(),
            session_id: " s1 ".into(),
            model: "gpt".into(),
            context_percent: Some(12),
            elapsed_seconds: Some(3.25),
            ..Default::default()
        };
        assert_eq!(context.cache_key(), "_default|codex|s1");
        assert_eq!(context.context_fingerprint(), "gpt|12|3.2");
        let env = context.environment_overrides();
        assert_eq!(env.get("BOTMUX_CLI_ID").map(String::as_str), Some(" codex "));
        assert_eq!(env.get("FUGUE_FEISHU_CTX_PCT").map(String::as_str), Some("12"));
        assert!(!env.contains_key("FUGUE_FEISHU_WORKSPACE"));
    }

    #[test]
    fn deduplicates_quota_windows_and_ctx_preferring_live_builtin_over_extension() {
        let now = t0();
        let usage = UsageSnapshot {
            model: Some("claude-opus-5-5".into()),
            context_used_tokens: Some(597_000),
            context_window_tokens: Some(1_000_000),
            reported_context_percent: Some(60),
            quota_windows: vec![
                QuotaWindow {
                    window_minutes: 300,
                    used_percent: 4,
                    resets_at: Some(now + chrono::Duration::seconds(3 * 3600 + 3 * 60)),
                },
                QuotaWindow {
                    window_minutes: 10_080,
                    used_percent: 21,
                    resets_at: Some(now + chrono::Duration::seconds(23 * 3600 + 3 * 60)),
                },
            ],
            ..Default::default()
        };
        let ext = vec![
            "5h 4% (3h4m)".to_string(),
            "7d 21% (23h4m)".to_string(),
            "ctx 59%".to_string(),
            "⎇ main".to_string(),
        ];

        // Built-in live 5h/7d and ctx win over cached extension segments; custom segments stay.
        let footer = build_footer(Some(&usage), Some(87.0), true, &ext, now).unwrap();
        assert_eq!(
            footer,
            "claude-opus-5-5 · ctx 60% (597k/1.0M) · 5h 4% (3h3m) · 7d 21% (23h3m) · ⏱ 1m 27s · ⎇ main"
        );
        assert_eq!(footer.matches("5h ").count(), 1);
        assert_eq!(footer.matches("7d ").count(), 1);
        assert_eq!(footer.matches("ctx ").count(), 1);

        // Case-insensitive and trimmed matching, while non-quota lookalike labels are untouched.
        let mixed_ext = vec![
            " 5H 4% (3h4m) ".to_string(),
            "7D".to_string(),
            "CTX 59%".to_string(),
            "5h-sprint".to_string(),
            "7days".to_string(),
            "ctx-ok".to_string(),
        ];
        let mixed = build_footer(Some(&usage), None, false, &mixed_ext, now).unwrap();
        assert_eq!(
            mixed,
            "claude-opus-5-5 · ctx 60% (597k/1.0M) · 5h 4% (3h3m) · 7d 21% (23h3m) · 5h-sprint · 7days · ctx-ok"
        );

        // Partial overlap: expired built-in 7d is dropped so extension's 7d is kept as fallback.
        let partial_usage = UsageSnapshot {
            quota_windows: vec![
                QuotaWindow {
                    window_minutes: 300,
                    used_percent: 4,
                    resets_at: Some(now + chrono::Duration::seconds(3 * 3600 + 3 * 60)),
                },
                QuotaWindow {
                    window_minutes: 10_080,
                    used_percent: 99,
                    resets_at: Some(now - chrono::Duration::seconds(60)),
                },
            ],
            ..usage.clone()
        };
        let partial = build_footer(Some(&partial_usage), None, false, &ext[..2], now).unwrap();
        assert_eq!(partial, "claude-opus-5-5 · ctx 60% (597k/1.0M) · 5h 4% (3h3m) · 7d 21% (23h4m)");

        // No built-in quota windows: extension's 5h/7d act as fallback.
        let no_builtin_quota = UsageSnapshot { quota_windows: Vec::new(), ..usage.clone() };
        let fallback = build_footer(Some(&no_builtin_quota), Some(87.0), true, &ext[..2], now).unwrap();
        assert_eq!(fallback, "claude-opus-5-5 · ctx 60% (597k/1.0M) · ⏱ 1m 27s · 5h 4% (3h4m) · 7d 21% (23h4m)");

        // Neither source has quota windows: no quota appears in the footer.
        let none_quota = build_footer(Some(&no_builtin_quota), Some(87.0), true, &[], now).unwrap();
        assert_eq!(none_quota, "claude-opus-5-5 · ctx 60% (597k/1.0M) · ⏱ 1m 27s");

        // Duplicate entries within usage.quota_windows keep only the latest active entry per window.
        let dup_builtin = UsageSnapshot {
            quota_windows: vec![
                QuotaWindow {
                    window_minutes: 300,
                    used_percent: 2,
                    resets_at: Some(now + chrono::Duration::seconds(3 * 3600 + 5 * 60)),
                },
                QuotaWindow {
                    window_minutes: 300,
                    used_percent: 4,
                    resets_at: Some(now + chrono::Duration::seconds(3 * 3600 + 3 * 60)),
                },
            ],
            ..no_builtin_quota
        };
        let deduped = build_footer(Some(&dup_builtin), None, false, &[], now).unwrap();
        assert_eq!(deduped, "claude-opus-5-5 · ctx 60% (597k/1.0M) · 5h 4% (3h3m)");
    }
}
