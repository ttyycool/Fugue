//! Local-only account quota aggregation for Codex, Claude Code and Antigravity (`agent_quota.v1`).
//!
//! Zero network calls:
//! - Codex: reads the newest `~/.codex/sessions/**/rollout-*.jsonl` (or `$CODEX_HOME/sessions`)
//!   `token_count` `rate_limits` event, and merges passive `account/rateLimits/updated` pushes
//!   observed by the hosted Codex app-server proxy. Never sends `account/rateLimits/read`.
//!   The rollouts running Codex sessions write (`note_active_codex_rollout`) are read too, whatever
//!   their date folder: a resumed session appends under the day it started.
//! - Claude Code & Antigravity (`agy`): reads `<statusline_dir>/accounts/<agent>.json` and active
//!   `<statusline_dir>/<pane_uuid>/latest.json` snapshots written locally by
//!   `fugue __internal statusline`.
//! - Unsupported agents (TRAE, Cursor, etc.) are never returned here.
//!
//! A supported agent without a quota says why (`AgentQuotaSnapshot::unavailable`): Fugue does not
//! read its status line, the login in use has no plan, or it has told nothing yet. A login without
//! a plan takes the place of the numbers an earlier one left; the terminals of registered commands
//! and Codex's other providers say nothing about the usual login.
//!
//! Expired windows are preserved in snapshots with their original `resets_at_ms` so ADE can
//! distinguish "window reset — old number invalid (dimmed)" from "no local snapshot yet (dimmed)"
//! and update dimmed state locally every minute without re-querying the server.

use crate::agent_launch::status_line;
use crate::state::ServerState;
use chrono::Utc;
use fugue_agents::app_server::{parse_codex_rate_limits, CodexRateLimitsUpdate};
use fugue_cli::statusline::{self, Snapshot as StatuslineSnapshot};
use fugue_protocol::{
    AgentQuotaChangedPayload, AgentQuotaResponse, AgentQuotaSnapshot, QuotaWindowSnapshot,
    AGENT_QUOTA_CHANGED_EVENT, QUOTA_NOT_CONNECTED, QUOTA_NO_PLAN, QUOTA_NO_READING, SUPPORTED_QUOTA_AGENTS,
};
use parking_lot::Mutex;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Weak};
use std::time::{Duration, UNIX_EPOCH};

/// Tail window read from a Codex rollout JSONL file (2 MiB, matching DeckContextUsage).
const CODEX_TAIL_BYTES: u64 = 2 * 1024 * 1024;
/// Maximum recent day folders to inspect under `$CODEX_HOME/sessions/YYYY/MM/DD`.
const CODEX_MAX_DAY_DIRS: usize = 14;
/// Maximum recent rollout candidates to check before giving up.
const CODEX_MAX_FILES: usize = 12;
/// Maximum rollouts of running Codex sessions kept as candidates besides the recent ones.
const CODEX_MAX_ACTIVE_ROLLOUTS: usize = 16;
/// Minimum timestamp delta (1 minute) that triggers a change event when values are otherwise equal.
const TIMESTAMP_EMIT_DELTA_MS: i64 = 60_000;
/// How long a quota stands against a session that tells of none. Two sessions on two logins at
/// once would otherwise take turns: an idle Claude Code reports every minute.
const OTHER_LOGIN_GRACE_MS: i64 = 90_000;
/// Codex's own provider, the only one whose login has a quota.
const CODEX_PROVIDER: &str = "openai";

#[cfg(unix)]
type Fingerprint = (u64, i64, i64, u64);
#[cfg(not(unix))]
type Fingerprint = (u64, Option<std::time::SystemTime>);

fn file_fingerprint(meta: &std::fs::Metadata) -> Fingerprint {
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

fn modified_ms(meta: &std::fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Resolves `$CODEX_HOME/sessions` (when absolute) else `$HOME/.codex/sessions`.
pub fn default_codex_sessions_dir() -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("CODEX_HOME") {
        let trimmed = raw.trim();
        let path = PathBuf::from(trimmed);
        if !trimmed.is_empty() && path.is_absolute() {
            return Some(path.join("sessions"));
        }
    }
    crate::agent_launch::locate::home_dir().map(|h| h.join(".codex").join("sessions"))
}

#[derive(Default)]
struct QuotaStoreInner {
    snapshots: BTreeMap<String, AgentQuotaSnapshot>,
    codex_cache: HashMap<PathBuf, (Fingerprint, Option<AgentQuotaSnapshot>)>,
    statusline_cache: HashMap<PathBuf, (Fingerprint, Option<StatuslineSnapshot>)>,
    /// Rollouts running Codex sessions write, least recently noted first.
    active_codex_rollouts: Vec<PathBuf>,
    /// The terminals with a Claude Code on its usual login, by their statusline folder.
    usual_claude_panes: HashSet<String>,
}

/// Per-server cache and reader of local account-level quota snapshots.
pub struct AgentQuotaStore {
    statusline_dir: PathBuf,
    codex_sessions_dir: Option<PathBuf>,
    /// The home with the agents' settings, to tell whether their status lines are read.
    home: Option<PathBuf>,
    inner: Mutex<QuotaStoreInner>,
    /// Held for a whole refresh, taken before `inner`: refreshes that overlap (queries from
    /// several clients, the watcher) read one after another, and the later ones find the files
    /// already parsed in the caches instead of reading them again.
    refresh_gate: Mutex<()>,
    #[cfg(test)]
    codex_parses: std::sync::atomic::AtomicUsize,
}

impl AgentQuotaStore {
    pub fn new(statusline_dir: PathBuf) -> Self {
        // Fugue connects no status line on Windows (`status_line`), so there is nothing to say.
        let home = crate::agent_launch::locate::home_dir().filter(|_| cfg!(not(windows)));
        Self { home, ..Self::with_dirs(statusline_dir, default_codex_sessions_dir()) }
    }

    pub fn with_dirs(statusline_dir: PathBuf, codex_sessions_dir: Option<PathBuf>) -> Self {
        Self {
            statusline_dir,
            codex_sessions_dir,
            home: None,
            inner: Mutex::new(QuotaStoreInner::default()),
            refresh_gate: Mutex::new(()),
            #[cfg(test)]
            codex_parses: std::sync::atomic::AtomicUsize::new(0),
        }
    }

    /// Normalizes a requested agent id if and only if it is one of the three supported agents.
    pub fn supported_agent(raw: &str) -> Option<&'static str> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "codex" => Some("codex"),
            "claude" | "claude-code" | "claudecode" => Some("claude"),
            "agy" | "antigravity" | "antigravity-cli" => Some("agy"),
            _ => None,
        }
    }

    /// Refreshes local sources for `agents` (all three supported agents when `None`) and returns
    /// snapshots that changed compared to the previously stored state.
    pub fn refresh(&self, agents: Option<&[&str]>) -> Vec<AgentQuotaSnapshot> {
        self.refresh_at(agents, Utc::now().timestamp_millis())
    }

    fn refresh_at(&self, agents: Option<&[&str]>, now_ms: i64) -> Vec<AgentQuotaSnapshot> {
        let targets: Vec<&'static str> = match agents {
            Some(list) => {
                let mut out = Vec::new();
                for raw in list {
                    if let Some(a) = Self::supported_agent(raw) {
                        if !out.contains(&a) {
                            out.push(a);
                        }
                    }
                }
                out
            }
            None => SUPPORTED_QUOTA_AGENTS.to_vec(),
        };
        let _gate = self.refresh_gate.lock();
        let mut changed = Vec::new();
        for agent in targets {
            let latest = match agent {
                "codex" => self.read_latest_codex_rollout(),
                _ => self.read_latest_statusline(agent),
            };
            let mut updated = latest.quota.and_then(|quota| self.merge_snapshot(quota));
            let told_at = self.stored(agent).filter(AgentQuotaSnapshot::has_quota).map_or(0, |s| s.updated_at_ms);
            if let Some(none) = latest.no_plan.filter(|_| now_ms - told_at >= OTHER_LOGIN_GRACE_MS) {
                if let Some(none) = self.merge_snapshot(none) {
                    self.keep_no_plan(&none);
                    updated = Some(none);
                }
            }
            if let Some(reason) = self.reason_without_reading(agent) {
                updated = self.merge_snapshot(reason).or(updated);
            }
            changed.extend(updated);
        }
        changed
    }

    fn stored(&self, agent: &str) -> Option<AgentQuotaSnapshot> {
        self.inner.lock().snapshots.get(agent).cloned()
    }

    /// Puts "no plan" in the place of the account's last numbers, which would be back after the
    /// terminal is closed and the server restarted.
    fn keep_no_plan(&self, none: &AgentQuotaSnapshot) {
        if none.agent == "claude" {
            let account = StatuslineSnapshot { agent: Some("claude".into()), no_plan_quota: true, timestamp_ms: none.updated_at_ms, ..Default::default() };
            let _ = statusline::write_account_atomic(&account, "claude", &self.statusline_dir);
        }
    }

    /// Why nothing was read of `agent` so far; None once something was, or when this store does
    /// not know where the agent keeps it.
    fn reason_without_reading(&self, agent: &str) -> Option<AgentQuotaSnapshot> {
        if self.stored(agent).is_some_and(|s| s.updated_at_ms > 0) {
            return None;
        }
        let (source, connected) = match agent {
            // Codex writes its records without Fugue's doing.
            "codex" => self.codex_sessions_dir.as_ref().map(|_| ("codex_rollout", true))?,
            _ => {
                let file = status_line::settings_file(crate::agent_launch::agents::Agent::parse(agent)?)?;
                let settings = std::fs::read(self.home.as_ref()?.join(file)).ok();
                ("statusline", status_line::document(settings.as_deref()).is_ok_and(|root| status_line::is_connected(&root)))
            }
        };
        let reason = if connected { QUOTA_NO_READING } else { QUOTA_NOT_CONNECTED };
        Some(AgentQuotaSnapshot::unavailable(agent, source, reason, 0))
    }

    /// The terminals whose Claude Code can tell that its usual login has no plan.
    pub fn note_usual_claude_panes(&self, panes: HashSet<String>) {
        self.inner.lock().usual_claude_panes = panes;
    }

    /// Records a passive `account/rateLimits/updated` notification from the hosted Codex
    /// app-server proxy whose app-server runs with data directory `home` (None: the server's own
    /// environment decides). Returns the updated snapshot when it changed. Only the default
    /// home's pushes count: another `CODEX_HOME` may be another account.
    pub fn record_codex_app_server(
        &self,
        update: CodexRateLimitsUpdate,
        home: Option<&Path>,
        now_ms: i64,
    ) -> Option<AgentQuotaSnapshot> {
        if update.windows.is_empty() || !self.is_default_codex_home(home) {
            return None;
        }
        let snap = AgentQuotaSnapshot {
            agent: "codex".to_string(),
            source: "codex_app_server".to_string(),
            updated_at_ms: now_ms,
            windows: update.windows,
            buckets: BTreeMap::new(),
            plan_type: update.plan_type,
            credits: update.credits,
            ..AgentQuotaSnapshot::default()
        };
        self.merge_snapshot(snap)
    }

    /// Notes the rollout a running Codex session writes (the block's session lookup,
    /// `activity_todos`), so it competes whatever its date folder: a resumed session appends to
    /// its rollout under the day it started, which the bounded scan of recent days can miss.
    /// Only rollouts under this store's sessions folder count (another `CODEX_HOME` is not the
    /// default quota). Keeps the [`CODEX_MAX_ACTIVE_ROLLOUTS`] most recently noted.
    pub fn note_active_codex_rollout(&self, path: &Path) {
        {
            let mut inner = self.inner.lock();
            let list = &mut inner.active_codex_rollouts;
            if let Some(pos) = list.iter().position(|p| p == path) {
                let known = list.remove(pos);
                list.push(known);
                return;
            }
        }
        if !is_rollout_file_name(path) || !self.in_codex_sessions_dir(path) {
            return;
        }
        let mut inner = self.inner.lock();
        let list = &mut inner.active_codex_rollouts;
        if !list.iter().any(|p| p == path) {
            list.push(path.to_path_buf());
            if list.len() > CODEX_MAX_ACTIVE_ROLLOUTS {
                list.remove(0);
            }
        }
    }

    /// Whether a Codex data directory is the one whose sessions this store reads: None (the
    /// server's environment decides, as for this store's folder) or `<home>/sessions` naming the
    /// same folder, also through symlinks.
    fn is_default_codex_home(&self, home: Option<&Path>) -> bool {
        let Some(home) = home else {
            return true;
        };
        let Some(dir) = self.codex_sessions_dir.as_deref() else {
            return false;
        };
        let sessions = home.join("sessions");
        if sessions == dir {
            return true;
        }
        match (std::fs::canonicalize(&sessions), std::fs::canonicalize(dir)) {
            (Ok(sessions), Ok(dir)) => sessions == dir,
            _ => false,
        }
    }

    /// Whether the file at `path` lies under the sessions folder this store reads, both resolved
    /// first: a process's open files name real paths while `$HOME/.codex` or the temp folder may
    /// be links, and neither `..` nor a link inside the folder leads out of it.
    fn in_codex_sessions_dir(&self, path: &Path) -> bool {
        let Some(dir) = self.codex_sessions_dir.as_deref() else {
            return false;
        };
        match (std::fs::canonicalize(path), std::fs::canonicalize(dir)) {
            (Ok(path), Ok(dir)) => path.starts_with(dir),
            _ => false,
        }
    }

    /// Returns the current snapshots (after a local refresh) for the requested supported agents.
    pub fn query(
        &self,
        agents: Option<&[String]>,
    ) -> (AgentQuotaResponse, Vec<AgentQuotaSnapshot>) {
        let filter: Option<Vec<&'static str>> = agents.map(|list| {
            let mut out = Vec::new();
            for raw in list {
                if let Some(a) = Self::supported_agent(raw) {
                    if !out.contains(&a) {
                        out.push(a);
                    }
                }
            }
            out
        });
        let changed = match filter.as_deref() {
            Some(list) => self.refresh(Some(list)),
            None => self.refresh(None),
        };
        let inner = self.inner.lock();
        let mut quotas = BTreeMap::new();
        for agent in SUPPORTED_QUOTA_AGENTS {
            if filter.as_ref().is_some_and(|f| !f.contains(&agent)) {
                continue;
            }
            if let Some(snap) = inner.snapshots.get(agent) {
                quotas.insert(agent.to_string(), snap.clone());
            }
        }
        let response = AgentQuotaResponse {
            supported_agents: SUPPORTED_QUOTA_AGENTS.iter().map(|s| (*s).to_string()).collect(),
            quotas,
        };
        (response, changed)
    }

    /// Merges `incoming` into the per-agent store if it is newer (or equal timestamp with richer
    /// data). Returns `Some(snapshot)` when the stored value meaningfully changed for subscribers.
    fn merge_snapshot(&self, incoming: AgentQuotaSnapshot) -> Option<AgentQuotaSnapshot> {
        let mut inner = self.inner.lock();
        if let Some(existing) = inner.snapshots.get(&incoming.agent) {
            if incoming.updated_at_ms < existing.updated_at_ms {
                return None;
            }
            // Do not overwrite an Antigravity snapshot that carries full buckets with a
            // same-timestamp legacy pane snapshot that lacks them.
            if incoming.updated_at_ms == existing.updated_at_ms
                && incoming.buckets.is_empty()
                && !existing.buckets.is_empty()
            {
                return None;
            }
            let meaningful = snapshot_meaningfully_changed(existing, &incoming);
            if !meaningful {
                return None;
            }
        }
        inner.snapshots.insert(incoming.agent.clone(), incoming.clone());
        Some(incoming)
    }

    // MARK: - Codex rollout reader

    fn read_latest_codex_rollout(&self) -> Latest {
        let Some(dir) = self.codex_sessions_dir.as_ref().filter(|dir| dir.is_dir()) else {
            return Latest::default();
        };
        let mut candidates = recent_codex_rollout_files(dir, CODEX_MAX_DAY_DIRS, CODEX_MAX_FILES);
        // Running sessions' rollouts compete too, wherever their date folder is and however many
        // recent rollouts there are; one that is gone is forgotten.
        let active = self.inner.lock().active_codex_rollouts.clone();
        for path in active {
            if candidates.iter().any(|(p, _)| *p == path) {
                continue;
            }
            match std::fs::metadata(&path) {
                Ok(meta) if meta.is_file() => candidates.push((path, meta)),
                _ => self.inner.lock().active_codex_rollouts.retain(|p| *p != path),
            }
        }
        sort_newest_first(&mut candidates);
        let mut best: Option<AgentQuotaSnapshot> = None;
        let mut no_plan: Option<AgentQuotaSnapshot> = None;
        for (path, meta) in candidates {
            let Some(snap) = self.read_codex_rollout_cached(&path, &meta) else {
                continue;
            };
            if !snap.has_quota() {
                if no_plan.as_ref().is_none_or(|prev| snap.updated_at_ms > prev.updated_at_ms) {
                    no_plan = Some(snap);
                }
                continue;
            }
            let take = match &best {
                None => true,
                Some(prev) => snap.updated_at_ms > prev.updated_at_ms,
            };
            if take {
                best = Some(snap);
            }
            // Candidates are ordered newest-mtime first; once we have a reading whose timestamp is
            // already newer than or equal to the file's own mtime, older files cannot beat it.
            if best.as_ref().is_some_and(|b| b.updated_at_ms >= modified_ms(&meta)) {
                break;
            }
        }
        Latest { quota: best, no_plan }
    }

    fn read_codex_rollout_cached(
        &self,
        path: &Path,
        meta: &std::fs::Metadata,
    ) -> Option<AgentQuotaSnapshot> {
        let stamp = file_fingerprint(meta);
        {
            let inner = self.inner.lock();
            if let Some((seen, cached)) = inner.codex_cache.get(path) {
                if *seen == stamp {
                    return cached.clone();
                }
            }
        }
        #[cfg(test)]
        self.codex_parses.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let parsed = parse_codex_rollout_file(path, modified_ms(meta));
        let mut inner = self.inner.lock();
        if inner.codex_cache.len() >= 128 {
            inner.codex_cache.clear();
        }
        inner.codex_cache.insert(path.to_path_buf(), (stamp, parsed.clone()));
        parsed
    }

    // MARK: - Statusline reader (Claude Code & Antigravity)

    fn read_latest_statusline(&self, agent: &str) -> Latest {
        if !self.statusline_dir.is_dir() {
            return Latest::default();
        }
        let usual = self.inner.lock().usual_claude_panes.clone();
        let mut paths = Vec::new();
        let account_path = statusline::account_snapshot_file(&self.statusline_dir, agent);
        if account_path.is_file() {
            paths.push((account_path, true));
        }
        if let Ok(entries) = std::fs::read_dir(&self.statusline_dir) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                if name == statusline::ACCOUNTS_DIRECTORY_NAME {
                    continue;
                }
                let candidate = entry.path().join(statusline::FILE_BASENAME);
                if candidate.is_file() {
                    paths.push((candidate, usual.contains(&*name.to_string_lossy())));
                }
            }
        }

        let mut best: Option<StatuslineSnapshot> = None;
        let mut best_with_buckets: Option<StatuslineSnapshot> = None;
        let mut no_plan_at: Option<i64> = None;
        for (path, usual_login) in paths {
            let Some(snap) = self.read_statusline_cached(&path) else {
                continue;
            };
            if statusline::normalized_account_agent(snap.agent.as_deref()) != Some(agent) {
                continue;
            }
            if !snap.has_quota() {
                if snap.no_plan_quota && usual_login {
                    no_plan_at = no_plan_at.max(Some(snap.timestamp_ms));
                }
                continue;
            }
            if snap.quota_buckets.as_ref().is_some_and(|b| !b.is_empty()) {
                if best_with_buckets.as_ref().is_none_or(|b| snap.timestamp_ms > b.timestamp_ms) {
                    best_with_buckets = Some(snap.clone());
                }
            }
            if best.as_ref().is_none_or(|b| snap.timestamp_ms > b.timestamp_ms) {
                best = Some(snap);
            }
        }

        let no_plan = no_plan_at.map(|at| AgentQuotaSnapshot::unavailable(agent, "statusline", QUOTA_NO_PLAN, at));
        let Some(mut chosen) = best else { return Latest { quota: None, no_plan } };
        // For Antigravity, if the newest snapshot came from a legacy per-pane writer without
        // `quotaBuckets`, retain the newest bucket map we have alongside it when available.
        if agent == "agy" && chosen.quota_buckets.as_ref().is_none_or(BTreeMap::is_empty) {
            if let Some(bucketed) = best_with_buckets {
                if bucketed.timestamp_ms >= chosen.timestamp_ms {
                    chosen = bucketed;
                } else {
                    chosen.quota_buckets = bucketed.quota_buckets;
                }
            }
        }
        Latest { quota: statusline_to_agent_quota(agent, &chosen), no_plan }
    }

    fn read_statusline_cached(&self, path: &Path) -> Option<StatuslineSnapshot> {
        let meta = std::fs::metadata(path).ok()?;
        let stamp = file_fingerprint(&meta);
        {
            let inner = self.inner.lock();
            if let Some((seen, cached)) = inner.statusline_cache.get(path) {
                if *seen == stamp {
                    return cached.clone();
                }
            }
        }
        let parsed = std::fs::read(path)
            .ok()
            .and_then(|bytes| StatuslineSnapshot::from_stored_json(&bytes));
        let mut inner = self.inner.lock();
        if inner.statusline_cache.len() >= 256 {
            inner.statusline_cache.clear();
        }
        inner.statusline_cache.insert(path.to_path_buf(), (stamp, parsed.clone()));
        parsed
    }
}

/// What an agent's local files tell last: a quota, and a login without one.
#[derive(Default)]
struct Latest {
    quota: Option<AgentQuotaSnapshot>,
    no_plan: Option<AgentQuotaSnapshot>,
}

fn snapshot_meaningfully_changed(old: &AgentQuotaSnapshot, new: &AgentQuotaSnapshot) -> bool {
    if old.source != new.source
        || old.unavailable != new.unavailable
        || old.plan_type != new.plan_type
        || old.credits != new.credits
        || old.model != new.model
        || old.model_display_name != new.model_display_name
        || old.windows.len() != new.windows.len()
        || old.buckets.len() != new.buckets.len()
    {
        return true;
    }
    let delta = (new.updated_at_ms - old.updated_at_ms).abs();
    let windows_same = old.windows.iter().zip(new.windows.iter()).all(|(a, b)| window_near_eq(a, b, delta));
    let buckets_same = old
        .buckets
        .iter()
        .all(|(k, a)| new.buckets.get(k).is_some_and(|b| window_near_eq(a, b, delta)));
    if !windows_same || !buckets_same {
        return true;
    }
    new.updated_at_ms - old.updated_at_ms >= TIMESTAMP_EMIT_DELTA_MS
}

fn window_near_eq(a: &QuotaWindowSnapshot, b: &QuotaWindowSnapshot, delta_ms: i64) -> bool {
    if a.id != b.id
        || a.window_minutes != b.window_minutes
        || (a.used_percent - b.used_percent).abs() > 1e-6
        || a.reset_relative != b.reset_relative
    {
        return false;
    }
    if a.reset_relative && b.reset_relative {
        match (a.resets_at_ms, b.resets_at_ms) {
            (Some(lhs), Some(rhs)) => (rhs - lhs).abs() <= delta_ms + 2_000,
            (None, None) => true,
            _ => false,
        }
    } else {
        a.resets_at_ms == b.resets_at_ms
    }
}

fn statusline_to_agent_quota(agent: &str, snap: &StatuslineSnapshot) -> Option<AgentQuotaSnapshot> {
    let mut windows = Vec::new();
    if let Some(w) = &snap.five_hour {
        windows.push(QuotaWindowSnapshot {
            id: "five_hour".to_string(),
            window_minutes: w.window_minutes,
            used_percent: w.used_percent,
            resets_at_ms: w.resets_at_ms,
            reset_relative: w.reset_relative,
        });
    }
    if let Some(w) = &snap.seven_day {
        windows.push(QuotaWindowSnapshot {
            id: "seven_day".to_string(),
            window_minutes: w.window_minutes,
            used_percent: w.used_percent,
            resets_at_ms: w.resets_at_ms,
            reset_relative: w.reset_relative,
        });
    }
    let mut buckets = BTreeMap::new();
    if let Some(raw_buckets) = &snap.quota_buckets {
        for (key, w) in raw_buckets {
            buckets.insert(
                key.clone(),
                QuotaWindowSnapshot {
                    id: key.clone(),
                    window_minutes: w.window_minutes,
                    used_percent: w.used_percent,
                    resets_at_ms: w.resets_at_ms,
                    reset_relative: w.reset_relative,
                },
            );
        }
    }
    if windows.is_empty() && buckets.is_empty() {
        return None;
    }
    Some(AgentQuotaSnapshot {
        agent: agent.to_string(),
        source: "statusline".to_string(),
        updated_at_ms: snap.timestamp_ms,
        windows,
        buckets,
        plan_type: None,
        credits: None,
        model: snap.model.clone(),
        model_display_name: snap.model_display_name.clone(),
        unavailable: None,
    })
}

/// Lists recent `rollout-*.jsonl` files under `sessions_dir` (`YYYY/MM/DD/rollout-*.jsonl` or
/// direct children), ordered newest `mtime` first.
fn recent_codex_rollout_files(
    sessions_dir: &Path,
    max_day_dirs: usize,
    max_files: usize,
) -> Vec<(PathBuf, std::fs::Metadata)> {
    let mut files: Vec<(PathBuf, std::fs::Metadata)> = Vec::new();

    // Direct rollout files (flat layout used in some older Codex versions and tests).
    collect_rollouts_in_dir(sessions_dir, &mut files);

    // Nested `YYYY/MM/DD` layout, newest date folders first.
    let mut day_dirs = Vec::new();
    let mut years = sorted_subdirs_desc(sessions_dir);
    'outer: for year in years.drain(..) {
        for month in sorted_subdirs_desc(&year) {
            for day in sorted_subdirs_desc(&month) {
                day_dirs.push(day);
                if day_dirs.len() >= max_day_dirs {
                    break 'outer;
                }
            }
        }
    }
    for dir in day_dirs {
        collect_rollouts_in_dir(&dir, &mut files);
    }

    sort_newest_first(&mut files);
    files.truncate(max_files);
    files
}

/// Newest `mtime` first (then by path, for a stable order).
fn sort_newest_first(files: &mut [(PathBuf, std::fs::Metadata)]) {
    files.sort_by(|a, b| modified_ms(&b.1).cmp(&modified_ms(&a.1)).then_with(|| b.0.cmp(&a.0)));
}

fn is_rollout_file_name(path: &Path) -> bool {
    path.file_name()
        .map(|n| n.to_string_lossy())
        .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(".jsonl"))
}

fn sorted_subdirs_desc(parent: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(parent) else {
        return Vec::new();
    };
    let mut dirs: Vec<PathBuf> = entries
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .map(|e| e.path())
        .collect();
    dirs.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
    dirs
}

fn collect_rollouts_in_dir(dir: &Path, out: &mut Vec<(PathBuf, std::fs::Metadata)>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with("rollout-") || !name.ends_with(".jsonl") {
            continue;
        }
        if let Ok(meta) = entry.metadata() {
            if meta.is_file() {
                out.push((entry.path(), meta));
            }
        }
    }
}

/// Scans the tail of a Codex rollout JSONL file in reverse for the newest `token_count` event with
/// valid `rate_limits`. A session of Codex's own provider that was answered and has none in any of
/// them runs on a login without a plan (`QUOTA_NO_PLAN`).
pub fn parse_codex_rollout_file(path: &Path, fallback_ms: i64) -> Option<AgentQuotaSnapshot> {
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len == 0 {
        return None;
    }
    let start = len.saturating_sub(CODEX_TAIL_BYTES);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::with_capacity((len - start) as usize);
    file.read_to_end(&mut buf).ok()?;
    let slice = if start > 0 {
        // Drop the potentially truncated leading line.
        match buf.iter().position(|b| *b == b'\n') {
            Some(pos) => &buf[pos + 1..],
            None => &buf[..],
        }
    } else {
        &buf[..]
    };
    let text = String::from_utf8_lossy(slice);
    parse_codex_rollout_lines(&text, fallback_ms).filter(|snap| {
        snap.has_quota() || fugue_conversations::codex_lookup::rollout_provider(path).is_none_or(|provider| provider == CODEX_PROVIDER)
    })
}

pub fn parse_codex_rollout_lines(text: &str, fallback_ms: i64) -> Option<AgentQuotaSnapshot> {
    let mut answered_ms = None;
    for line in text.lines().rev() {
        if !line.contains("\"token_count\"") {
            continue;
        }
        let Ok(step) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if step.get("type").and_then(Value::as_str) != Some("event_msg") {
            continue;
        }
        let Some(payload) = step.get("payload").filter(|p| p.is_object()) else {
            continue;
        };
        if payload.get("type").and_then(Value::as_str) != Some("token_count") {
            continue;
        }
        let updated_at_ms = step
            .get("timestamp")
            .and_then(Value::as_str)
            .and_then(|ts| chrono::DateTime::parse_from_rfc3339(ts).ok())
            .map(|dt| dt.timestamp_millis())
            .filter(|ms| *ms > 0)
            .unwrap_or(fallback_ms);
        let limits = payload.get("rate_limits").filter(|l| l.is_object());
        let Some(parsed) = limits.and_then(parse_codex_rate_limits) else {
            let used = payload.pointer("/info/last_token_usage/total_tokens").and_then(Value::as_i64);
            if used.is_some_and(|tokens| tokens > 0) {
                answered_ms = answered_ms.or(Some(updated_at_ms));
            }
            continue;
        };
        return Some(AgentQuotaSnapshot {
            agent: "codex".to_string(),
            source: "codex_rollout".to_string(),
            updated_at_ms,
            windows: parsed.windows,
            buckets: BTreeMap::new(),
            plan_type: parsed.plan_type,
            credits: parsed.credits,
            ..AgentQuotaSnapshot::default()
        });
    }
    answered_ms.map(|at| AgentQuotaSnapshot::unavailable("codex", "codex_rollout", QUOTA_NO_PLAN, at))
}

// MARK: - ServerState integration & watcher

impl ServerState {
    /// Emits `agent.quota_changed` for each snapshot in `changed`.
    pub(crate) fn emit_agent_quota_changes(&self, changed: Vec<AgentQuotaSnapshot>) {
        for quota in changed {
            let payload = AgentQuotaChangedPayload {
                agent: quota.agent.clone(),
                quota,
            };
            if let Ok(value) = serde_json::to_value(payload) {
                self.emit_event(AGENT_QUOTA_CHANGED_EVENT, None, None, None, value);
            }
        }
    }

    /// Reads local account quota snapshots (refreshing via stat cache) and broadcasts any changes.
    pub fn query_agent_quota(&self, agents: Option<&[String]>) -> AgentQuotaResponse {
        self.agent_quota().note_usual_claude_panes(self.usual_claude_panes());
        let (response, changed) = self.agent_quota().query(agents);
        self.emit_agent_quota_changes(changed);
        response
    }

    /// Refreshes local account quota files for `agents` (all supported agents when `None`) and
    /// broadcasts `agent.quota_changed` for any updated agent.
    pub fn refresh_agent_quotas(&self, agents: Option<&[&str]>) -> Vec<AgentQuotaSnapshot> {
        self.agent_quota().note_usual_claude_panes(self.usual_claude_panes());
        let changed = self.agent_quota().refresh(agents);
        self.emit_agent_quota_changes(changed.clone());
        changed
    }

    /// Records a passive Codex `account/rateLimits/updated` notification from the hosted
    /// app-server running with data directory `home` (its endpoint's `CODEX_HOME`; None: the
    /// server's environment decides) and broadcasts `agent.quota_changed` if it changed.
    pub fn record_codex_rate_limits(&self, update: CodexRateLimitsUpdate, home: Option<&Path>) {
        let now_ms = Utc::now().timestamp_millis();
        if let Some(updated) = self.agent_quota().record_codex_app_server(update, home, now_ms) {
            self.emit_agent_quota_changes(vec![updated]);
        }
    }
}

/// Spawns a lightweight local-only watcher that checks statusline & Codex rollout file metadata
/// (`stat` only unless a file changed) every `interval` and emits `agent.quota_changed`.
/// Stops automatically when `ServerState` is dropped or the returned handle is aborted.
pub fn spawn_watcher(state: &Arc<ServerState>, interval: Duration) -> tokio::task::JoinHandle<()> {
    let weak: Weak<ServerState> = Arc::downgrade(state);
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(interval);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tick.tick().await;
            let Some(s) = weak.upgrade() else { break };
            let _ = tokio::task::spawn_blocking(move || {
                let _ = s.refresh_agent_quotas(None);
            })
            .await;
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-quota-{tag}-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn parses_codex_rollout_promax_and_pro_and_skips_null_limits() {
        let dir = temp_dir("codex");
        let day = dir.join("2026/12/21");
        std::fs::create_dir_all(&day).unwrap();

        // Older Pro rollout with 5h + 7d windows.
        let older = day.join("rollout-2026-12-21T09-00-00-11111111-1111-4111-8111-111111111111.jsonl");
        std::fs::write(
            &older,
            [
                json!({"timestamp": "2026-12-21T09:00:00Z", "type": "session_meta", "payload": {"model": "gpt-5.4"}}).to_string(),
                json!({
                    "timestamp": "2026-12-21T09:05:00Z",
                    "type": "event_msg",
                    "payload": {
                        "type": "token_count",
                        "info": {"model_context_window": 475000},
                        "rate_limits": {
                            "limit_id": "codex",
                            "primary": {"used_percent": 22.0, "window_minutes": 300, "resets_at": 1798350000},
                            "secondary": {"used_percent": 41.5, "window_minutes": 10080, "resets_at": 1798800000},
                            "plan_type": "pro"
                        }
                    }
                })
                .to_string(),
            ]
            .join("\n"),
        )
        .unwrap();

        // Newer ProMax rollout: primary is 7d (10080 min), secondary is null; trailing event has null rate_limits.
        let newer = day.join("rollout-2026-12-21T11-04-48-22222222-2222-4222-8222-222222222222.jsonl");
        std::fs::write(
            &newer,
            [
                json!({
                    "timestamp": "2026-12-21T11:10:00Z",
                    "type": "event_msg",
                    "payload": {
                        "type": "token_count",
                        "info": {"model_context_window": 475000},
                        "rate_limits": {
                            "limit_id": "codex",
                            "limit_name": null,
                            "primary": {"used_percent": 3.5, "window_minutes": 10080, "resets_at": 1798367886},
                            "secondary": null,
                            "credits": {"has_credits": false, "unlimited": false, "balance": "0"},
                            "plan_type": "promax"
                        }
                    }
                })
                .to_string(),
                json!({
                    "timestamp": "2026-12-21T11:11:00Z",
                    "type": "event_msg",
                    "payload": {
                        "type": "token_count",
                        "info": {"model_context_window": 475000},
                        "rate_limits": {"primary": null, "secondary": null}
                    }
                })
                .to_string(),
            ]
            .join("\n"),
        )
        .unwrap();

        let store = AgentQuotaStore::with_dirs(dir.join("statusline"), Some(dir.clone()));
        let (resp, changed) = store.query(None);
        assert_eq!(changed.len(), 1);
        assert_eq!(resp.supported_agents, vec!["codex", "claude", "agy"]);
        let codex = resp.quotas.get("codex").expect("codex quota found");
        assert_eq!(codex.source, "codex_rollout");
        assert_eq!(codex.plan_type.as_deref(), Some("promax"));
        assert_eq!(codex.windows.len(), 1);
        assert_eq!(codex.windows[0].window_minutes, 10_080);
        assert_eq!(codex.windows[0].used_percent, 3.5);
        assert_eq!(codex.windows[0].resets_at_ms, Some(1_798_367_886_000));
        assert!(!resp.quotas.contains_key("claude"));
        assert!(!resp.quotas.contains_key("agy"));

        // Second query with unchanged files produces no duplicate change events.
        let (_, changed_again) = store.query(None);
        assert!(changed_again.is_empty());

        // App-server push newer than rollout takes precedence.
        let push_ts = codex.updated_at_ms + 5_000;
        let pushed = store
            .record_codex_app_server(
                CodexRateLimitsUpdate {
                    windows: vec![QuotaWindowSnapshot {
                        id: "primary".into(),
                        window_minutes: 10_080,
                        used_percent: 4.0,
                        resets_at_ms: Some(1_798_367_886_000),
                        reset_relative: false,
                    }],
                    plan_type: Some("promax".into()),
                    credits: None,
                },
                None,
                push_ts,
            )
            .expect("app-server push accepted");
        assert_eq!(pushed.source, "codex_app_server");
        assert_eq!(pushed.windows[0].used_percent, 4.0);
        // Refreshing rollouts does not regress back to older rollout.
        assert!(store.refresh(Some(&["codex"])).is_empty());
        let (after, _) = store.query(Some(&["codex".to_string()]));
        assert_eq!(after.quotas["codex"].source, "codex_app_server");

        let _ = std::fs::remove_dir_all(dir);
    }

    /// A `token_count` record with a 5h window at `percent`, recorded at `ts`.
    fn rate_limit_line(ts: &str, percent: f64) -> String {
        json!({
            "timestamp": ts,
            "type": "event_msg",
            "payload": {
                "type": "token_count",
                "rate_limits": {"primary": {"used_percent": percent, "window_minutes": 300, "resets_at": 1798350000}}
            }
        })
        .to_string()
    }

    fn write_rollout(path: &Path, lines: &[String]) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, lines.join("\n") + "\n").unwrap();
    }

    fn set_mtime(path: &Path, rfc3339: &str) {
        let ms = chrono::DateTime::parse_from_rfc3339(rfc3339).unwrap().timestamp_millis() as u64;
        let file = std::fs::File::options().write(true).open(path).unwrap();
        file.set_modified(UNIX_EPOCH + Duration::from_millis(ms)).unwrap();
    }

    fn codex_percent(store: &AgentQuotaStore) -> Option<f64> {
        let (resp, _) = store.query(Some(&["codex".to_string()]));
        resp.quotas.get("codex").map(|q| q.windows[0].used_percent)
    }

    #[test]
    fn a_resumed_session_in_an_old_date_folder_wins_once_noted_active() {
        let dir = temp_dir("active-old");
        let sessions = dir.join("sessions");
        // 15 date folders: the bounded scan reads the 14 newest.
        for day in 1..=15 {
            std::fs::create_dir_all(sessions.join(format!("2026/12/{day:02}"))).unwrap();
        }
        write_rollout(
            &sessions.join("2026/12/15/rollout-2026-12-15T00-30-00-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl"),
            &[rate_limit_line("2026-12-15T01:00:00Z", 11.0)],
        );
        // A session started on the oldest day, resumed: it just wrote the newest record.
        let resumed = sessions.join("2026/12/01/rollout-2026-12-01T09-00-00-bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.jsonl");
        write_rollout(
            &resumed,
            &[rate_limit_line("2026-12-01T09:05:00Z", 5.0), rate_limit_line("2026-12-15T02:00:00Z", 77.0)],
        );
        let store = AgentQuotaStore::with_dirs(dir.join("statusline"), Some(sessions.clone()));
        assert_eq!(codex_percent(&store), Some(11.0), "the bounded scan alone misses the old folder");

        store.note_active_codex_rollout(&resumed);
        assert_eq!(codex_percent(&store), Some(77.0));

        // Another CODEX_HOME's running session is not the default quota.
        let other = dir.join("other-home/sessions/2026/12/15/rollout-2026-12-15T03-00-00-cccccccc-cccc-4ccc-8ccc-cccccccccccc.jsonl");
        write_rollout(&other, &[rate_limit_line("2026-12-15T03:00:00Z", 99.0)]);
        store.note_active_codex_rollout(&other);
        assert_eq!(codex_percent(&store), Some(77.0));

        // A noted rollout that is gone is forgotten.
        std::fs::remove_file(&resumed).unwrap();
        assert_eq!(codex_percent(&store), Some(77.0), "the stored snapshot stays");
        assert!(store.inner.lock().active_codex_rollouts.is_empty());

        let _ = std::fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn a_noted_rollout_counts_only_when_it_really_is_in_the_sessions_folder() {
        let dir = temp_dir("active-outside");
        let sessions = dir.join("sessions");
        let day = sessions.join("2026/12/15");
        write_rollout(
            &day.join("rollout-2026-12-15T00-30-00-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl"),
            &[rate_limit_line("2026-12-15T01:00:00Z", 11.0)],
        );
        let outside = dir.join("outside/rollout-2026-12-15T02-00-00-bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.jsonl");
        write_rollout(&outside, &[rate_limit_line("2026-12-15T02:00:00Z", 88.0)]);
        let store = AgentQuotaStore::with_dirs(dir.join("statusline"), Some(sessions.clone()));
        assert_eq!(codex_percent(&store), Some(11.0));

        // `..` leads out of the folder.
        store.note_active_codex_rollout(&sessions.join("../outside").join(outside.file_name().unwrap()));
        // So does a link inside it to a file outside.
        let link = day.join("rollout-2026-12-15T02-00-00-cccccccc-cccc-4ccc-8ccc-cccccccccccc.jsonl");
        std::os::unix::fs::symlink(&outside, &link).unwrap();
        store.note_active_codex_rollout(&link);
        assert!(store.inner.lock().active_codex_rollouts.is_empty());
        assert_eq!(codex_percent(&store), Some(11.0));

        // The folder reached through a link (a linked `$HOME/.codex`) is the same folder.
        let active = day.join("rollout-2026-12-15T03-00-00-dddddddd-dddd-4ddd-8ddd-dddddddddddd.jsonl");
        write_rollout(&active, &[rate_limit_line("2026-12-15T03:00:00Z", 77.0)]);
        let alias = dir.join("alias");
        std::os::unix::fs::symlink(&sessions, &alias).unwrap();
        store.note_active_codex_rollout(&alias.join("2026/12/15").join(active.file_name().unwrap()));
        assert_eq!(store.inner.lock().active_codex_rollouts.len(), 1);
        assert_eq!(codex_percent(&store), Some(77.0));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn an_active_rollout_competes_beyond_twelve_recent_rollouts() {
        let dir = temp_dir("active-many");
        let sessions = dir.join("sessions");
        let day = sessions.join("2026/12/15");
        // The running session's rollout, last written at 02:00:30 ...
        let active = day.join("rollout-2026-12-15T00-10-00-dddddddd-dddd-4ddd-8ddd-dddddddddddd.jsonl");
        write_rollout(&active, &[rate_limit_line("2026-12-15T02:00:00Z", 77.0)]);
        set_mtime(&active, "2026-12-15T02:00:30Z");
        // ... and 13 other rollouts touched after it, whose newest quota records are older.
        for i in 0..13 {
            let path = day.join(format!("rollout-2026-12-15T00-{i:02}-00-eeeeeeee-eeee-4eee-8eee-{i:012}.jsonl"));
            write_rollout(&path, &[rate_limit_line(&format!("2026-12-15T01:{i:02}:00Z"), 11.0)]);
            set_mtime(&path, &format!("2026-12-15T02:{:02}:00Z", i + 1));
        }
        let store = AgentQuotaStore::with_dirs(dir.join("statusline"), Some(sessions));
        assert_eq!(codex_percent(&store), Some(11.0), "12 newer files push the active one out of the scan");

        store.note_active_codex_rollout(&active);
        assert_eq!(codex_percent(&store), Some(77.0));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn overlapping_refreshes_read_each_rollout_once() {
        let dir = temp_dir("overlap");
        let day = dir.join("sessions/2026/12/15");
        // Big rollouts without rate limits: every refresh scans all of them.
        let line = json!({
            "timestamp": "2026-12-15T01:00:00Z",
            "type": "event_msg",
            "payload": {"type": "token_count", "info": null, "rate_limits": null},
        })
        .to_string();
        let lines = vec![line; 4096];
        for i in 0..8 {
            write_rollout(
                &day.join(format!("rollout-2026-12-15T00-{i:02}-00-ffffffff-ffff-4fff-8fff-{i:012}.jsonl")),
                &lines,
            );
        }
        let store = Arc::new(AgentQuotaStore::with_dirs(dir.join("statusline"), Some(dir.join("sessions"))));
        let start = Arc::new(std::sync::Barrier::new(4));
        let threads: Vec<_> = (0..4)
            .map(|_| {
                let (store, start) = (Arc::clone(&store), Arc::clone(&start));
                std::thread::spawn(move || {
                    start.wait();
                    store.refresh(Some(&["codex"]));
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        assert_eq!(store.codex_parses.load(std::sync::atomic::Ordering::Relaxed), 8);

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn pushes_from_another_codex_home_stay_out_of_the_default_quota() {
        let dir = temp_dir("homes");
        let home = dir.join("home/.codex");
        std::fs::create_dir_all(home.join("sessions")).unwrap();
        let store = AgentQuotaStore::with_dirs(dir.join("statusline"), Some(home.join("sessions")));
        let push = |percent: f64, from: Option<&Path>, at: i64| {
            let windows = vec![QuotaWindowSnapshot {
                id: "primary".into(),
                window_minutes: 300,
                used_percent: percent,
                resets_at_ms: Some(1_798_350_000_000),
                reset_relative: false,
            }];
            store.record_codex_app_server(CodexRateLimitsUpdate { windows, plan_type: None, credits: None }, from, at)
        };
        let t = 1_798_000_000_000i64;
        let other = dir.join("other-codex");
        assert!(push(12.0, None, t).is_some(), "the server's own home");
        assert!(push(91.0, Some(&other), t + 1_000).is_none());
        assert_eq!(codex_percent(&store), Some(12.0));
        assert!(push(91.0, Some(&other), t + 2_000).is_none());
        assert_eq!(codex_percent(&store), Some(12.0));
        // The default home named explicitly, also through a link, is the default quota.
        assert_eq!(push(13.0, Some(&home), t + 3_000).map(|s| s.windows[0].used_percent), Some(13.0));
        #[cfg(unix)]
        {
            let link = dir.join("codex-link");
            std::os::unix::fs::symlink(&home, &link).unwrap();
            assert_eq!(push(14.0, Some(&link), t + 4_000).map(|s| s.windows[0].used_percent), Some(14.0));
            assert_eq!(codex_percent(&store), Some(14.0));
        }
        // Without a default sessions folder only the server's own home counts.
        let bare = AgentQuotaStore::with_dirs(dir.join("statusline"), None);
        let windows = vec![QuotaWindowSnapshot {
            id: "primary".into(),
            window_minutes: 300,
            used_percent: 5.0,
            resets_at_ms: None,
            reset_relative: false,
        }];
        let update = CodexRateLimitsUpdate { windows, plan_type: None, credits: None };
        assert!(bare.record_codex_app_server(update.clone(), Some(&other), t).is_none());
        assert!(bare.record_codex_app_server(update, None, t).is_some());

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn reads_claude_and_agy_account_and_pane_snapshots_and_excludes_unsupported_agents() {
        let dir = temp_dir("statusline");
        let sl = dir.join("statusline");
        let now_ms = 1_797_836_500_000i64;

        // Claude persisted account snapshot (survives after pane closes).
        let claude = StatuslineSnapshot::parse(
            json!({
                "model": {"id": "claude-opus-5-5", "display_name": "Opus 5.5"},
                "context_window": {"used_percentage": 47, "context_window_size": 1_000_000},
                "rate_limits": {
                    "five_hour": {"used_percentage": 6, "resets_at": 1_797_840_000},
                    "seven_day": {"used_percentage": 18, "resets_at": 1_797_948_000}
                }
            })
            .to_string()
            .as_bytes(),
            Some("claude"),
            now_ms,
        )
        .unwrap();
        statusline::write_account_if_changed(&claude, &sl, statusline::WRITE_DEDUPE_MS).unwrap();

        // Antigravity with multiple buckets persisted under accounts/agy.json.
        let agy = StatuslineSnapshot::parse(
            json!({
                "product": "antigravity",
                "model": {"id": "gemini-4-neon-xhigh", "display_name": "Gemini 4 Neon (XHigh)"},
                "context_window": {"used_percentage": 34, "context_window_size": 1_048_576},
                "quota": {
                    "gemini-neon-5h": {"remaining_fraction": 0.95, "reset_in_seconds": 7_200},
                    "gemini-argon-5h": {"remaining_fraction": 0.70, "reset_in_seconds": 3_600},
                    "gemini-weekly": {"remaining_fraction": 0.90, "reset_time": "2027-01-20T00:00:00Z"},
                    "3p-5h": {"remaining_fraction": 0.55, "reset_in_seconds": 1_800},
                    "3p-weekly": {"remaining_fraction": 0.80, "reset_time": "2027-01-21T00:00:00Z"}
                }
            })
            .to_string()
            .as_bytes(),
            Some("agy"),
            now_ms + 1_000,
        )
        .unwrap();
        statusline::write_account_if_changed(&agy, &sl, statusline::WRITE_DEDUPE_MS).unwrap();

        let store = AgentQuotaStore::with_dirs(sl.clone(), None);
        let (resp, _) = store.query(None);
        assert_eq!(resp.quotas.len(), 2);

        let c = &resp.quotas["claude"];
        assert_eq!(c.source, "statusline");
        assert_eq!(c.windows.len(), 2);
        assert_eq!((c.windows[0].id.as_str(), c.windows[0].window_minutes, c.windows[0].used_percent), ("five_hour", 300, 6.0));
        assert_eq!((c.windows[1].id.as_str(), c.windows[1].window_minutes, c.windows[1].used_percent), ("seven_day", 10_080, 18.0));

        let a = &resp.quotas["agy"];
        assert_eq!(a.source, "statusline");
        assert_eq!(a.buckets.len(), 5);
        assert_eq!(a.buckets["gemini-neon-5h"].used_percent, 5.0);
        assert_eq!(a.buckets["gemini-argon-5h"].used_percent, 30.0);
        assert_eq!(a.buckets["3p-5h"].used_percent, 45.0);

        // Unsupported agents are ignored and never returned.
        let (filtered, _) = store.query(Some(&["cursor".into(), "traex".into()]));
        assert!(filtered.quotas.is_empty());

        // Canonical Antigravity bucket shape (`gemini-5h`, `gemini-weekly`, `3p-5h`, `3p-weekly`)
        // with display-name model string preserves both 5h and 7d windows and all 4 buckets.
        let agy_canonical = StatuslineSnapshot::parse(
            json!({
                "product": "antigravity",
                "model": {"id": "Gemini Neon (XHigh)", "display_name": "Gemini Neon (XHigh)"},
                "quota": {
                    "gemini-5h": {"remaining_fraction": 0.817517, "reset_time": "2026-12-21T15:04:17Z"},
                    "gemini-weekly": {"remaining_fraction": 0.85735, "reset_time": "2026-12-27T07:19:14Z"},
                    "3p-5h": {"remaining_fraction": 1.0},
                    "3p-weekly": {"remaining_fraction": 1.0}
                }
            })
            .to_string()
            .as_bytes(),
            Some("agy"),
            now_ms + 65_000,
        )
        .unwrap();
        statusline::write_account_if_changed(&agy_canonical, &sl, statusline::WRITE_DEDUPE_MS).unwrap();
        let (resp2, _) = store.query(Some(&["agy".into()]));
        let a2 = &resp2.quotas["agy"];
        assert_eq!(a2.windows.len(), 2);
        assert_eq!((a2.windows[0].id.as_str(), a2.windows[0].window_minutes), ("five_hour", 300));
        assert_eq!((a2.windows[1].id.as_str(), a2.windows[1].window_minutes), ("seven_day", 10_080));
        assert_eq!(a2.buckets.len(), 4);
        assert!(a2.buckets.contains_key("gemini-5h"));
        assert!(a2.buckets.contains_key("gemini-weekly"));
        assert!(a2.buckets.contains_key("3p-5h"));
        assert!(a2.buckets.contains_key("3p-weekly"));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn preserves_expired_windows_so_clients_can_dim_them_instead_of_claiming_no_data() {
        let dir = temp_dir("expired");
        let sl = dir.join("statusline");
        let recorded_ms = 1_700_000_000_000i64;
        let past_reset_s = 1_700_003_600i64;
        let claude = StatuslineSnapshot::parse(
            json!({
                "rate_limits": {
                    "five_hour": {"used_percentage": 42, "resets_at": past_reset_s}
                }
            })
            .to_string()
            .as_bytes(),
            Some("claude"),
            recorded_ms,
        )
        .unwrap();
        statusline::write_account_if_changed(&claude, &sl, statusline::WRITE_DEDUPE_MS).unwrap();

        let store = AgentQuotaStore::with_dirs(sl, None);
        let (resp, _) = store.query(Some(&["claude".into()]));
        let c = resp.quotas.get("claude").expect("expired snapshot is kept for dimmed display");
        assert_eq!(c.windows.len(), 1);
        assert_eq!(c.windows[0].resets_at_ms, Some(past_reset_s * 1000));
        assert!(c.windows[0].is_expired_at(past_reset_s * 1000 + 60_000, c.updated_at_ms, 30_000));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn two_logins_at_once_do_not_take_turns() {
        let dir = temp_dir("logins");
        let (sl, now) = (dir.join("statusline"), 1_797_836_500_000i64);
        let pane = |n: u32| format!("0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c{n:02}");
        let store = AgentQuotaStore::with_dirs(sl.clone(), None);
        store.note_usual_claude_panes([pane(1), pane(2)].into());
        let told = |store: &AgentQuotaStore, at: i64| {
            store.refresh_at(Some(&["claude"]), at);
            let snap = store.stored("claude").unwrap();
            snap.unavailable.unwrap_or_else(|| snap.windows[0].used_percent.to_string())
        };
        let report = |n: u32, at: i64, used: Option<f64>| {
            let snap = StatuslineSnapshot {
                agent: Some("claude".into()),
                seven_day: used.map(|used_percent| statusline::QuotaWindow { window_minutes: 10_080, used_percent, resets_at_ms: None, reset_relative: false }),
                no_plan_quota: used.is_none(),
                timestamp_ms: at,
                ..Default::default()
            };
            // Windows' file times move every 16 ms or so, and tell an old record from a new one.
            #[cfg(windows)]
            std::thread::sleep(std::time::Duration::from_millis(40));
            statusline::write_atomic(&snap, &pane(n), &sl).unwrap();
        };
        for minute in 0..5 {
            let at = now + minute * 60_000;
            report(1, at, Some(7.0 + minute as f64));
            report(2, at + 20_000, None);
            assert_eq!(told(&store, at + 25_000), (7 + minute).to_string());
        }
        // The one with a plan is over: the other is the login in use.
        let last = now + 4 * 60_000;
        assert_eq!(told(&store, last + OTHER_LOGIN_GRACE_MS), QUOTA_NO_PLAN);
        // And back.
        report(1, last + 200_000, Some(3.0));
        assert_eq!(told(&store, last + 200_000), "3");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_codex_login_without_a_plan_ends_the_old_numbers() {
        let dir = temp_dir("codex-key");
        let write = |name: &str, provider: &str, events: &[Value]| {
            let meta = json!({"type": "session_meta", "payload": {"id": name, "model_provider": provider}});
            let lines: Vec<String> = std::iter::once(&meta).chain(events).map(Value::to_string).collect();
            std::fs::write(dir.join(format!("rollout-{name}.jsonl")), lines.join("\n") + "\n").unwrap();
        };
        let event = |at: &str, tokens: i64, limits: Value| {
            json!({"timestamp": at, "type": "event_msg", "payload": {"type": "token_count", "info": {"last_token_usage": {"total_tokens": tokens}}, "rate_limits": limits}})
        };
        let limits = json!({"primary": {"used_percent": 61.0, "window_minutes": 10_080, "resets_at": 1_798_367_886}});
        let told = || {
            // A store of its own each time, as after the server's start.
            let store = AgentQuotaStore::with_dirs(dir.join("statusline"), Some(dir.clone()));
            store.refresh(Some(&["codex"]));
            let snap = store.stored("codex").unwrap();
            snap.unavailable.unwrap_or_else(|| snap.windows[0].used_percent.to_string())
        };
        assert_eq!(told(), QUOTA_NO_READING);
        write("a-plan", "openai", &[event("2026-12-21T09:00:00Z", 10, limits.clone()), event("2026-12-21T09:01:00Z", 10, Value::Null)]);
        assert_eq!(told(), "61");
        // Not answered yet, and another provider's session: nothing about this login.
        write("b-started", "openai", &[event("2026-12-21T10:00:00Z", 0, Value::Null)]);
        write("c-gateway", "gateway", &[event("2026-12-21T10:30:00Z", 10, Value::Null)]);
        assert_eq!(told(), "61");
        write("d-key", "openai", &[event("2026-12-21T11:00:00Z", 10, json!({"primary": null, "secondary": null}))]);
        assert_eq!(told(), QUOTA_NO_PLAN);
        write("e-plan", "openai", &[event("2026-12-21T12:00:00Z", 10, limits.clone())]);
        assert_eq!(told(), "61");
        let _ = std::fs::remove_dir_all(dir);
    }
}
