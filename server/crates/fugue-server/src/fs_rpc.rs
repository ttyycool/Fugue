//! The `fs.*` requests (feature `fs.dirs`): folders on the machine this server runs on, for a
//! client choosing where to start a session here (Deck's new session on a remote host asks the
//! remote host's server, so `~` and every path are that machine's).
//!
//! - `fs.dir_info {path}` → `{path, exists, is_dir, readable}`: `path` absolute, `~` expanded with
//!   this machine's home, `.`/`..` folded (symlinks kept as typed). A relative path is under home.
//! - `fs.list_dirs {path, prefix?, limit?}` → `{path, dirs, truncated}`: the names of the folders
//!   directly in `path` that start with `prefix` (case-insensitive), for completion. Hidden ones
//!   only when `prefix` starts with `.`. No recursion; at most `limit` (default 50, at most 500).
//!   With `files: true` also `files`, the other entries (files, links not to a folder), alike.
//! - `fs.recent_dirs {limit?}` → `{dirs: [{path, used_at_ms, source}]}`: working folders used
//!   here lately, newest first, existing folders only: the server's live terminals, the folders
//!   its sessions were started in (`recent-dirs.json` in the state dir), and the folders of the
//!   latest Claude Code and Codex conversations (bounded reads, cached for a short while).
//! - `fs.make_dir {path}` → the `dir_info` of `path`, created with its parents.
//!
//! `require_cwd: true` on `session.create`, `window.new`, `block.split` and `agent.launch`
//! ([`required_cwd`]) refuses a folder that is not there instead of starting in home, so a client
//! that checked it first cannot race its removal. Without it nothing changes for other clients.

use crate::state::ServerState;
use anyhow::{anyhow, bail, Result};
use fugue_conversations::folder_wait::within;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const FEATURE: &str = "fs.dirs";
/// The folders this server's sessions were started in (and its terminals were seen in).
pub const RECENT_FILE: &str = "recent-dirs.json";
const RECENT_KEEP: usize = 50;
const LIST_DEFAULT: usize = 50;
const LIST_MAX: usize = 500;
/// Entries of one folder looked at for completion, at most.
const LIST_SCAN_MAX: usize = 20_000;
const RECENT_DEFAULT: usize = 20;
const RECENT_MAX: usize = 100;
/// Time the agent histories may take, and how long their result is reused.
const HISTORY_BUDGET: Duration = Duration::from_millis(400);
const HISTORY_TTL: Duration = Duration::from_secs(30);
/// Claude Code project folders and logs, Codex rollouts read, at most.
const CLAUDE_PROJECTS_MAX: usize = 500;
const HISTORY_HEADS_MAX: usize = 60;
const CODEX_VISITS_MAX: usize = 2_000;
const HEAD_BYTES: u64 = 64 * 1024;
/// How long listing a folder may take once it has opened (`folder_wait`).
const FOLDER_WAIT: Duration = Duration::from_secs(15);

pub fn handles(method: &str) -> bool {
    matches!(
        method,
        "fs.dir_info" | "fs.list_dirs" | "fs.recent_dirs" | "fs.make_dir"
    )
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> Result<Value> {
    let home = home_dir();
    let home = home.as_deref();
    match method {
        "fs.dir_info" => {
            let path = expand_path(path_arg(params)?, home)?;
            let place = path.clone();
            // One that does not answer is one that cannot be read, now.
            Ok(within(&place, FOLDER_WAIT, move || dir_info(&path)).unwrap_or_else(|_| {
                json!({ "path": path_string(&place), "exists": true, "is_dir": true, "readable": false })
            }))
        }
        "fs.list_dirs" => {
            let dir = expand_path(path_arg(params)?, home)?;
            let prefix = params.get("prefix").and_then(Value::as_str).unwrap_or("").to_string();
            let limit = limit_arg(params, LIST_DEFAULT, LIST_MAX);
            // `files: true` (Insert Path on a remote host's pane): the other entries too, with the
            // same rule and limit. Older servers ignore it and send no `files`.
            let with_files = params.get("files").and_then(Value::as_bool) == Some(true);
            within(&dir.clone(), FOLDER_WAIT, move || {
                let (dirs, truncated) = list_dirs(&dir, &prefix, limit)?;
                let mut reply = json!({ "path": path_string(&dir), "dirs": dirs, "truncated": truncated });
                if with_files {
                    let (files, more) = list_names(&dir, &prefix, limit, false)?;
                    reply["files"] = json!(files);
                    reply["truncated"] = json!(truncated || more);
                }
                Ok(reply)
            })?
        }
        "fs.recent_dirs" => {
            let limit = limit_arg(params, RECENT_DEFAULT, RECENT_MAX);
            let live = live_dirs(state);
            Ok(json!({ "dirs": recent_dirs(&state.state_dir, &live, home, limit) }))
        }
        "fs.make_dir" => Ok(make_dir(&expand_path(path_arg(params)?, home)?)?),
        other => Err(anyhow!("unknown method: {other}")),
    }
}

fn path_arg(params: &Value) -> Result<&str> {
    params
        .get("path")
        .and_then(Value::as_str)
        .filter(|p| !p.trim().is_empty())
        .ok_or_else(|| anyhow!("path required"))
}

fn limit_arg(params: &Value, default: usize, max: usize) -> usize {
    params
        .get("limit")
        .and_then(Value::as_u64)
        .map(|n| (n as usize).clamp(1, max))
        .unwrap_or(default)
}

/// This machine's home: `HOME`, else `USERPROFILE` (Windows).
pub fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
        .map(PathBuf::from)
}

/// `raw` as an absolute path on this machine: `~` and `~/…` under `home` (`~\…` too on
/// Windows), a relative path under `home`, `.` and `..` folded without touching the disk.
pub fn expand_path(raw: &str, home: Option<&Path>) -> Result<PathBuf> {
    let t = raw.trim();
    if t.is_empty() {
        bail!("path required");
    }
    let need_home = || home.map(Path::to_path_buf).ok_or_else(|| anyhow!("this machine has no home folder to resolve {t}"));
    let tilde_rest = t
        .strip_prefix("~/")
        .or_else(|| if cfg!(windows) { t.strip_prefix("~\\") } else { None });
    let path = if t == "~" {
        need_home()?
    } else if let Some(rest) = tilde_rest {
        need_home()?.join(rest)
    } else {
        let p = PathBuf::from(t);
        if p.is_absolute() || p.has_root() {
            p
        } else {
            need_home()?.join(p)
        }
    };
    Ok(normalize(&path))
}

/// `.` dropped and `..` folded into its parent, lexically (a symlinked folder keeps its name).
fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if matches!(out.components().next_back(), Some(Component::Normal(_))) {
                    out.pop();
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// A path as clients see it (Windows' verbatim `\\?\` prefix dropped).
pub fn path_string(p: &Path) -> String {
    let s = p.to_string_lossy().into_owned();
    s.strip_prefix(r"\\?\").map(String::from).unwrap_or(s)
}

pub fn dir_info(path: &Path) -> Value {
    let meta = std::fs::metadata(path).ok();
    let exists = meta.is_some();
    let is_dir = meta.as_ref().is_some_and(|m| m.is_dir());
    let readable = if is_dir {
        std::fs::read_dir(path).is_ok()
    } else {
        exists && std::fs::File::open(path).is_ok()
    };
    json!({
        "path": path_string(path),
        "exists": exists,
        "is_dir": is_dir,
        "readable": readable,
    })
}

/// The folders in `dir` whose names start with `prefix` (case-insensitive; exact-case matches
/// first, then by name), at most `limit`, and whether there were more.
pub fn list_dirs(dir: &Path, prefix: &str, limit: usize) -> Result<(Vec<String>, bool)> {
    list_names(dir, prefix, limit, true)
}

/// [`list_dirs`] for folders (`folders`) or for everything else in `dir` (files, and links that
/// do not lead to a folder).
fn list_names(dir: &Path, prefix: &str, limit: usize, folders: bool) -> Result<(Vec<String>, bool)> {
    let entries = std::fs::read_dir(dir).map_err(|e| anyhow!("cannot list {}: {e}", path_string(dir)))?;
    let show_hidden = prefix.starts_with('.');
    let lower_prefix = prefix.to_lowercase();
    let mut names: Vec<String> = Vec::new();
    for entry in entries.flatten().take(LIST_SCAN_MAX) {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') && !show_hidden {
            continue;
        }
        if !prefix.is_empty() && !name.to_lowercase().starts_with(&lower_prefix) {
            continue;
        }
        let is_dir = match entry.file_type() {
            Ok(t) if t.is_dir() => true,
            Ok(t) if t.is_symlink() => std::fs::metadata(entry.path()).is_ok_and(|m| m.is_dir()),
            _ => false,
        };
        if is_dir == folders {
            names.push(name);
        }
    }
    names.sort_by(|a, b| {
        let exact = |n: &String| !n.starts_with(prefix);
        exact(a)
            .cmp(&exact(b))
            .then_with(|| a.to_lowercase().cmp(&b.to_lowercase()))
            .then_with(|| a.cmp(b))
    });
    let truncated = names.len() > limit;
    names.truncate(limit);
    Ok((names, truncated))
}

/// The Web Shell page's Go to Directory (its nav `listDirs`): the folders in `raw` (`~` is home,
/// empty is home) starting with `prefix`, at most [`LIST_MAX`], sorted as Finder sorts names
/// ([`natural_cmp`]). `{path, home, exists, is_dir, dirs, files}`: `files` are the other entries
/// there with the same rule, for Insert Path; a folder that is not there (or cannot be read)
/// lists nothing instead of failing.
pub fn web_shell_dirs(raw: &str, prefix: &str) -> Result<Value> {
    let home = home_dir();
    let raw = if raw.trim().is_empty() { "~" } else { raw };
    let dir = expand_path(raw, home.as_deref())?;
    let prefix = prefix.to_string();
    Ok(within(&dir.clone(), FOLDER_WAIT, move || web_shell_dirs_in(&dir, &prefix, home.as_deref()))?)
}

fn web_shell_dirs_in(dir: &Path, prefix: &str, home: Option<&Path>) -> Value {
    let info = dir_info(dir);
    let is_dir = info["is_dir"].as_bool().unwrap_or(false);
    let mut dirs = if is_dir {
        list_dirs(dir, prefix, usize::MAX).map(|(names, _)| names).unwrap_or_default()
    } else {
        Vec::new()
    };
    let mut files = if is_dir {
        list_names(dir, prefix, usize::MAX, false).map(|(names, _)| names).unwrap_or_default()
    } else {
        Vec::new()
    };
    for names in [&mut dirs, &mut files] {
        names.sort_by(|a, b| natural_cmp(a, b));
        names.truncate(LIST_MAX);
    }
    json!({
        "path": path_string(dir),
        "home": home.map(path_string).unwrap_or_default(),
        "exists": info["exists"],
        "is_dir": is_dir,
        "dirs": dirs,
        "files": files,
    })
}

/// Names in the order macOS' `localizedStandardCompare` gives them: case-insensitive, with runs
/// of digits compared as numbers (`v2` before `v10`).
pub fn natural_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let (a_low, b_low) = (a.to_lowercase(), b.to_lowercase());
    let (mut x, mut y) = (a_low.chars().peekable(), b_low.chars().peekable());
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(p), Some(q)) if p.is_ascii_digit() && q.is_ascii_digit() => {
                let run = |it: &mut std::iter::Peekable<std::str::Chars<'_>>| {
                    let mut digits = String::new();
                    while let Some(c) = it.peek().copied().filter(char::is_ascii_digit) {
                        digits.push(c);
                        it.next();
                    }
                    digits
                };
                let (m, n) = (run(&mut x), run(&mut y));
                let (m_trim, n_trim) = (m.trim_start_matches('0'), n.trim_start_matches('0'));
                let order = m_trim.len().cmp(&n_trim.len()).then_with(|| m_trim.cmp(n_trim));
                if order != Ordering::Equal {
                    return order;
                }
            }
            (Some(p), Some(q)) => {
                if p != q {
                    return p.cmp(&q);
                }
                x.next();
                y.next();
            }
        }
    }
}

pub fn make_dir(path: &Path) -> Result<Value> {
    if let Ok(meta) = std::fs::metadata(path) {
        if !meta.is_dir() {
            bail!("{} exists and is not a folder", path_string(path));
        }
    } else {
        std::fs::create_dir_all(path).map_err(|e| anyhow!("cannot create {}: {e}", path_string(path)))?;
    }
    Ok(dir_info(path))
}

/// The folder a `require_cwd` request starts in: the `cwd` given, expanded, when it is a
/// readable folder; an error naming why not (`cwd_missing:`, `cwd_not_dir:`, `cwd_unreadable:`
/// and the path) otherwise. Without `require_cwd: true` the `cwd` exactly as given (an empty one
/// too), so nothing changes for the clients that do not ask.
pub fn required_cwd(params: &Value) -> Result<Option<String>> {
    let cwd = params.get("cwd").and_then(Value::as_str).map(String::from);
    let required = params.get("require_cwd").and_then(Value::as_bool).unwrap_or(false);
    let Some(raw) = cwd.as_deref().filter(|c| required && !c.is_empty()) else {
        return Ok(cwd);
    };
    let path = expand_path(raw, home_dir().as_deref())?;
    let shown = path_string(&path);
    match std::fs::metadata(&path) {
        Err(_) => bail!("cwd_missing: {shown}"),
        Ok(m) if !m.is_dir() => bail!("cwd_not_dir: {shown}"),
        Ok(_) if std::fs::read_dir(&path).is_err() => bail!("cwd_unreadable: {shown}"),
        Ok(_) => Ok(Some(shown)),
    }
}

// MARK: Recent folders

#[derive(Debug, Clone, PartialEq)]
pub struct RecentDir {
    pub path: String,
    pub used_at_ms: i64,
    pub source: &'static str,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn mtime_ms(meta: &std::fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// The folders of the server's live terminals.
fn live_dirs(state: &Arc<ServerState>) -> Vec<String> {
    let snap = state.snapshot();
    let mut out = Vec::new();
    for sess in &snap.sessions {
        for win in &sess.windows {
            for block in &win.blocks {
                if !block.cwd.is_empty() && !out.contains(&block.cwd) {
                    out.push(block.cwd.clone());
                }
            }
        }
    }
    out
}

/// `live` (now), the folders kept in the state dir, and the agents' latest folders under `home`,
/// merged by path (newest use wins), existing folders only, newest first. The live folders are
/// kept in the state dir from here on, so a folder a terminal was in is offered after it closes.
pub fn recent_dirs(state_dir: &Path, live: &[String], home: Option<&Path>, limit: usize) -> Vec<Value> {
    let now = now_ms();
    if !live.is_empty() {
        note_recent_dirs(state_dir, live, now);
    }
    let mut all: Vec<RecentDir> = live
        .iter()
        .map(|p| RecentDir { path: p.clone(), used_at_ms: now, source: "session" })
        .collect();
    all.extend(load_recent(state_dir).into_iter().map(|(path, at)| RecentDir { path, used_at_ms: at, source: "server" }));
    if let Some(home) = home {
        all.extend(history_dirs(home));
    }
    merge_recent(all, limit).into_iter().map(|d| json!({
        "path": d.path,
        "used_at_ms": d.used_at_ms,
        "source": d.source,
    })).collect()
}

/// One entry per folder (its newest use; on a tie the earlier source), existing folders only,
/// newest first, at most `limit`.
pub fn merge_recent(all: Vec<RecentDir>, limit: usize) -> Vec<RecentDir> {
    let mut by_path: HashMap<PathBuf, usize> = HashMap::new();
    let mut out: Vec<RecentDir> = Vec::new();
    for mut d in all {
        let key = normalize(Path::new(d.path.trim()));
        if key.as_os_str().is_empty() || !key.is_absolute() {
            continue;
        }
        d.path = path_string(&key);
        match by_path.get(&key) {
            Some(&i) => {
                if d.used_at_ms > out[i].used_at_ms {
                    out[i] = d;
                }
            }
            None => {
                by_path.insert(key, out.len());
                out.push(d);
            }
        }
    }
    out.retain(|d| Path::new(&d.path).is_dir());
    // Stable: on equal times the order they came in (live terminals first).
    out.sort_by(|a, b| b.used_at_ms.cmp(&a.used_at_ms));
    out.truncate(limit);
    out
}

static RECENT_LOCK: Mutex<()> = Mutex::new(());

fn load_recent(state_dir: &Path) -> Vec<(String, i64)> {
    let Ok(raw) = std::fs::read_to_string(state_dir.join(RECENT_FILE)) else {
        return Vec::new();
    };
    let Ok(value) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    value
        .get("dirs")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|e| {
                    let path = e.get("path")?.as_str()?.to_string();
                    let at = e.get("used_at_ms").and_then(Value::as_i64).unwrap_or(0);
                    Some((path, at))
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Keeps `paths` as used at `at_ms` in the state dir (newest first, at most 50).
pub fn note_recent_dirs(state_dir: &Path, paths: &[String], at_ms: i64) {
    let _guard = RECENT_LOCK.lock();
    let mut list = load_recent(state_dir);
    for p in paths.iter().rev() {
        let p = p.trim();
        if p.is_empty() {
            continue;
        }
        list.retain(|(q, _)| q != p);
        list.insert(0, (p.to_string(), at_ms));
    }
    list.sort_by(|a, b| b.1.cmp(&a.1));
    list.truncate(RECENT_KEEP);
    let body = json!({
        "version": 1,
        "dirs": list.iter().map(|(p, at)| json!({ "path": p, "used_at_ms": at })).collect::<Vec<_>>(),
    });
    let path = state_dir.join(RECENT_FILE);
    let tmp = state_dir.join(format!("{RECENT_FILE}.tmp"));
    if std::fs::write(&tmp, body.to_string()).is_ok() && std::fs::rename(&tmp, &path).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

/// A session, tab or split started in `requested`: kept when it started there (not in home
/// because `requested` was missing).
pub fn note_started_dir(state_dir: &Path, requested: Option<&str>, resolved: &Path) {
    let Some(requested) = requested.filter(|r| !r.is_empty()) else {
        return;
    };
    if normalize(Path::new(requested)) == normalize(resolved) {
        note_recent_dirs(state_dir, &[path_string(resolved)], now_ms());
    }
}

// MARK: Agent histories

static HISTORY_CACHE: Mutex<Option<(Instant, PathBuf, Vec<RecentDir>)>> = Mutex::new(None);

/// The folders of the latest Claude Code and Codex conversations under `home`, within
/// [`HISTORY_BUDGET`], reused for [`HISTORY_TTL`].
fn history_dirs(home: &Path) -> Vec<RecentDir> {
    if let Some((at, cached_home, dirs)) = HISTORY_CACHE.lock().as_ref() {
        if cached_home == home && at.elapsed() < HISTORY_TTL {
            return dirs.clone();
        }
    }
    let deadline = Instant::now() + HISTORY_BUDGET;
    let mut dirs = claude_history_dirs(home, deadline);
    let codex_home = std::env::var_os("CODEX_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".codex"));
    dirs.extend(codex_history_dirs(&codex_home, deadline));
    *HISTORY_CACHE.lock() = Some((Instant::now(), home.to_path_buf(), dirs.clone()));
    dirs
}

/// `~/.claude/projects/*/`: each project's newest log, newest first; the `cwd` its records name.
pub fn claude_history_dirs(home: &Path, deadline: Instant) -> Vec<RecentDir> {
    let Ok(projects) = std::fs::read_dir(home.join(".claude").join("projects")) else {
        return Vec::new();
    };
    let mut logs: Vec<(i64, PathBuf)> = Vec::new();
    for entry in projects.flatten().take(CLAUDE_PROJECTS_MAX) {
        if Instant::now() > deadline {
            break;
        }
        let dir = entry.path();
        if !dir.is_dir() {
            continue;
        }
        if let Some(log) = fugue_agents::logs::claude::newest_jsonl(&dir) {
            if let Ok(meta) = std::fs::metadata(&log) {
                logs.push((mtime_ms(&meta), log));
            }
        }
    }
    logs.sort_by(|a, b| b.0.cmp(&a.0));
    let mut out = Vec::new();
    for (at, log) in logs.into_iter().take(HISTORY_HEADS_MAX) {
        if Instant::now() > deadline {
            break;
        }
        if let Some(cwd) = first_cwd_in_head(&log) {
            out.push(RecentDir { path: cwd, used_at_ms: at, source: "claude" });
        }
    }
    out
}

/// The first `cwd` string field of a JSON-lines log's first 64 KB.
fn first_cwd_in_head(path: &Path) -> Option<String> {
    let mut head = Vec::new();
    std::fs::File::open(path).ok()?.take(HEAD_BYTES).read_to_end(&mut head).ok()?;
    for line in head.split(|b| *b == b'\n') {
        let Ok(record) = serde_json::from_slice::<Value>(line) else { continue };
        if let Some(cwd) = record.get("cwd").and_then(Value::as_str).filter(|c| !c.is_empty()) {
            return Some(cwd.to_string());
        }
    }
    None
}

/// `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl`, newest folders and files first: each
/// rollout's `session_meta.cwd`.
pub fn codex_history_dirs(codex_home: &Path, deadline: Instant) -> Vec<RecentDir> {
    let root = codex_home.join("sessions");
    if !root.is_dir() {
        return Vec::new();
    }
    // Depth-first, newest name first: year, month, day folders, then files.
    let mut stack: Vec<PathBuf> = vec![root];
    let mut visits = 0usize;
    let mut read = 0usize;
    let mut out = Vec::new();
    while let Some(dir) = stack.pop() {
        visits += 1;
        if visits > CODEX_VISITS_MAX || read >= HISTORY_HEADS_MAX || Instant::now() > deadline {
            break;
        }
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        let mut subdirs = Vec::new();
        let mut files = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            match entry.file_type() {
                Ok(t) if t.is_dir() => subdirs.push(path),
                Ok(t) if t.is_file() && path.extension().and_then(|e| e.to_str()) == Some("jsonl") => files.push(path),
                _ => {}
            }
        }
        files.sort();
        for file in files.into_iter().rev() {
            if read >= HISTORY_HEADS_MAX || Instant::now() > deadline {
                break;
            }
            read += 1;
            let at = std::fs::metadata(&file).map(|m| mtime_ms(&m)).unwrap_or(0);
            if let Some(meta) = fugue_agents::titles::codex::parse_rollout_meta(&file) {
                out.push(RecentDir { path: meta.cwd, used_at_ms: at, source: "codex" });
            }
        }
        // Popped from the end: the newest name goes on last.
        subdirs.sort();
        stack.extend(subdirs);
    }
    out
}

#[cfg(test)]
mod tests;
