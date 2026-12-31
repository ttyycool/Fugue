//! Which Codex/TRAE thread a terminal's Codex runs. Ported from Fugue's `CodexTitleResolver`
//! (Swift), layer by layer:
//!
//! 1. the thread lock or rollout the TUI's own process group holds open (standalone Codex/TRAE);
//! 2. a managed `codex app-server` (`app-server-daemon/daemon.pid`) holds every thread of every
//!    TUI attached to it: its open threads are correlated with the TUI by folder, client kind,
//!    `codex resume <id>` in argv and the TUI's start time ([`select_daemon_thread`]);
//! 3. without a live daemon: the `resume` id from argv when its rollout exists, else the lock
//!    directory, strictly guarded by folder and activity since the TUI started.
//!
//! A correlated thread must also start with the id Codex shows in its title
//! ([`super::normalize::codex_title_admits_thread`]).

use super::normalize::is_uuid36;
use super::stores::{codex_state_db, codex_thread_rows};
use super::ProcessProbe;
use serde_json::Value;
use std::io::Read;
use std::path::{Path, PathBuf};

/// A thread found for a TUI.
#[derive(Debug, Clone, PartialEq)]
pub struct CodexThread {
    pub thread_id: String,
    /// The Codex/TRAE data directory the thread lives in.
    pub data_dir: Option<PathBuf>,
}

/// A path a Codex process holds open, matched.
#[derive(Debug, Clone, PartialEq)]
pub enum CodexPathMatch {
    /// `…/thread-writer-locks/<id>.lock` or `…/thread-lifecycle-locks/<id>.lock`.
    Lock {
        thread_id: String,
        data_dir: Option<PathBuf>,
    },
    /// `…/sessions/…/rollout-…-<id>.jsonl`.
    Rollout {
        thread_id: String,
        data_dir: Option<PathBuf>,
        path: PathBuf,
    },
}

fn dir_prefix(path: &str, end: usize) -> Option<PathBuf> {
    let prefix = &path[..end];
    (!prefix.is_empty()).then(|| PathBuf::from(prefix))
}

/// Matches a Codex/TRAE thread lock or rollout path (either separator).
pub fn match_codex_path(raw: &str) -> Option<CodexPathMatch> {
    let path = raw.replace('\\', "/");
    for marker in ["/thread-writer-locks/", "/thread-lifecycle-locks/"] {
        if let Some(pos) = path.find(marker) {
            let rest = &path[pos + marker.len()..];
            if rest.len() == 41 {
                if let Some(id) = rest.strip_suffix(".lock").filter(|id| is_uuid36(id)) {
                    return Some(CodexPathMatch::Lock {
                        thread_id: id.to_string(),
                        data_dir: dir_prefix(raw, pos),
                    });
                }
            }
        }
    }
    if let Some(pos) = path.find("/sessions/") {
        let after = &path[pos + "/sessions/".len()..];
        if after.len() >= 43 && after.ends_with(".jsonl") {
            let bytes = after.as_bytes();
            let start = bytes.len() - 6 - 36;
            if matches!(bytes[start - 1], b'-' | b'/' | b'_') {
                let id = &after[start..start + 36];
                if is_uuid36(id) {
                    return Some(CodexPathMatch::Rollout {
                        thread_id: id.to_string(),
                        data_dir: dir_prefix(raw, pos),
                        path: PathBuf::from(raw),
                    });
                }
            }
        }
    }
    None
}

/// The Codex data directory a path is a store of (`state_<N>.sqlite`, `logs_<N>.sqlite`, …,
/// their `-wal`/`-shm`), when the directory looks like Codex's: a TUI attached to an app-server
/// holds those open but no thread lock.
pub fn match_codex_data_dir(raw: &str) -> Option<PathBuf> {
    let path = raw.replace('\\', "/");
    let slash = path.rfind('/').filter(|s| *s > 0)?;
    let mut name = &path[slash + 1..];
    for suffix in ["-wal", "-shm"] {
        if let Some(stripped) = name.strip_suffix(suffix) {
            name = stripped;
            break;
        }
    }
    let stem = name.strip_suffix(".sqlite")?;
    let known = stem == "state"
        || stem == "logs"
        || [
            "state_",
            "logs_",
            "queue_",
            "memories_",
            "goals_",
            "thread_history_",
        ]
        .iter()
        .any(|p| {
            stem.strip_prefix(p)
                .is_some_and(|rest| !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit()))
        });
    if !known {
        return None;
    }
    let dir = PathBuf::from(&raw[..slash]);
    let looks_like_codex = [
        "sessions",
        "app-server-daemon",
        "thread-writer-locks",
        "thread-lifecycle-locks",
    ]
    .iter()
    .any(|d| dir.join(d).exists());
    looks_like_codex.then_some(dir)
}

/// One thread a daemon (or the lock directory) holds, as matched from its open files.
#[derive(Debug, Clone, PartialEq)]
pub struct OpenThread {
    pub thread_id: String,
    pub data_dir: Option<PathBuf>,
    pub rollout: Option<PathBuf>,
    pub has_lock: bool,
}

/// The threads in a list of open paths, in order, merged by id; only those in `expected_dir`
/// when given.
pub fn open_threads(paths: &[String], expected_dir: Option<&Path>) -> Vec<OpenThread> {
    let expected = expected_dir.map(canonical);
    let mut out: Vec<OpenThread> = Vec::new();
    for path in paths {
        let Some(m) = match_codex_path(path) else {
            continue;
        };
        let (id, dir, rollout, lock) = match m {
            CodexPathMatch::Lock {
                thread_id,
                data_dir,
            } => (thread_id, data_dir, None, true),
            CodexPathMatch::Rollout {
                thread_id,
                data_dir,
                path,
            } => (thread_id, data_dir, Some(path), false),
        };
        if let (Some(expected), Some(dir)) = (&expected, &dir) {
            if canonical(dir) != *expected {
                continue;
            }
        }
        if let Some(existing) = out.iter_mut().find(|t| t.thread_id == id) {
            existing.has_lock |= lock;
            if existing.rollout.is_none() {
                existing.rollout = rollout;
            }
            if existing.data_dir.is_none() {
                existing.data_dir = dir;
            }
        } else {
            out.push(OpenThread {
                thread_id: id,
                data_dir: dir.or_else(|| expected_dir.map(Path::to_path_buf)),
                rollout,
                has_lock: lock,
            });
        }
    }
    out
}

fn canonical(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn canonical_str(path: &str) -> String {
    if path.is_empty() {
        return String::new();
    }
    let p = canonical(Path::new(path));
    let s = p.to_string_lossy().into_owned();
    let trimmed = s.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() {
        s
    } else {
        trimmed.to_string()
    }
}

/// A thread a shared `codex app-server` holds, with what the correlation looks at.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct DaemonThreadCandidate {
    pub thread_id: String,
    pub cwd: String,
    pub rollout_path: Option<String>,
    pub originator: String,
    pub source: String,
    pub created_at: Option<f64>,
    pub updated_at: Option<f64>,
    pub lock_timestamp: Option<f64>,
    pub archived: bool,
    /// Held by a live, validated daemon (false: found in the lock directory only).
    pub verified_held_by_daemon: bool,
}

#[derive(Debug, PartialEq, Eq)]
enum ClientKind {
    Tui,
    Unknown,
    Excluded,
}

fn classify_client(originator: &str, source: &str) -> ClientKind {
    let orig = originator.trim().to_lowercase();
    let src = source.trim().to_lowercase();
    if src.starts_with('{') || src.contains("subagent") || src == "exec" {
        return ClientKind::Excluded;
    }
    if orig.contains("exec")
        || orig.contains("desktop")
        || orig == "amazingisland"
        || orig == "orca_swift"
    {
        return ClientKind::Excluded;
    }
    if orig.contains("tui") || orig == "codex-cli" || orig == "codex_cli" || orig.contains("trae") {
        return ClientKind::Tui;
    }
    if orig.is_empty() {
        return if src == "cli" {
            ClientKind::Tui
        } else {
            ClientKind::Unknown
        };
    }
    ClientKind::Excluded
}

/// Picks the thread a TUI runs among those a shared app-server (or the lock directory) holds.
/// None whenever no thread is in the TUI's folder or several remain ambiguous, so a tab never
/// takes another tab's conversation.
pub fn select_daemon_thread(
    candidates: &[DaemonThreadCandidate],
    tui_cwd: Option<&str>,
    tui_start: Option<f64>,
    argv_thread_id: Option<&str>,
) -> Option<DaemonThreadCandidate> {
    if candidates.is_empty() {
        return None;
    }
    // 1. An explicit `codex resume <id>` wins when the daemon holds that thread.
    if let Some(id) = argv_thread_id.filter(|id| !id.is_empty()) {
        if let Some(exact) = candidates
            .iter()
            .find(|c| c.thread_id.eq_ignore_ascii_case(id))
        {
            return Some(exact.clone());
        }
    }
    let cwd = canonical_str(tui_cwd.filter(|c| !c.is_empty())?);
    if cwd.is_empty() {
        return None;
    }
    let in_cwd: Vec<&DaemonThreadCandidate> = candidates
        .iter()
        .filter(|c| !c.archived && !c.cwd.is_empty() && canonical_str(&c.cwd) == cwd)
        .collect();
    let tui: Vec<&DaemonThreadCandidate> = in_cwd
        .iter()
        .copied()
        .filter(|c| classify_client(&c.originator, &c.source) == ClientKind::Tui)
        .collect();
    let pool: Vec<&DaemonThreadCandidate> = if !tui.is_empty() {
        tui
    } else {
        in_cwd
            .iter()
            .copied()
            .filter(|c| classify_client(&c.originator, &c.source) == ClientKind::Unknown)
            .collect()
    };
    if pool.is_empty() {
        return None;
    }
    // The daemon holds every loaded thread, including ones other tabs resumed earlier in this
    // folder: without `resume <id>` a thread is this TUI's only when it saw activity (created,
    // locked or written) since the TUI started. Unverified candidates (lock directory) likewise,
    // so a stale lock from a crash never matches.
    let start = tui_start?;
    let fresh = start - 3.0;
    let verified: Vec<&DaemonThreadCandidate> = pool
        .iter()
        .copied()
        .filter(|c| c.verified_held_by_daemon)
        .collect();
    let base = if verified.is_empty() { pool } else { verified };
    let working: Vec<&DaemonThreadCandidate> = base
        .into_iter()
        .filter(|c| {
            [c.created_at, c.lock_timestamp, c.updated_at]
                .iter()
                .flatten()
                .any(|t| *t >= fresh)
        })
        .collect();
    match working.len() {
        0 => return None,
        1 => return Some(working[0].clone()),
        _ => {}
    }
    // Several active threads in the folder: only start-time proximity can tell them apart.
    let mut scored: Vec<(&DaemonThreadCandidate, f64)> = working
        .into_iter()
        .filter_map(|c| {
            [c.created_at, c.lock_timestamp]
                .iter()
                .flatten()
                .filter_map(|t| {
                    let d = t - start;
                    (-3.0..=30.0).contains(&d).then_some(d.abs())
                })
                .min_by(|a, b| a.total_cmp(b))
                .map(|d| (c, d))
        })
        .collect();
    scored.sort_by(|a, b| a.1.total_cmp(&b.1));
    if scored.len() == 1 {
        return Some(scored[0].0.clone());
    }
    if scored.len() >= 2 && scored[0].1 <= 10.0 && scored[1].1 - scored[0].1 >= 10.0 {
        return Some(scored[0].0.clone());
    }
    None
}

/// `app-server-daemon/daemon.pid`: the daemon's pid and, when recorded, its start time.
pub fn parse_daemon_pid_file(path: &Path) -> Option<(i32, Option<f64>)> {
    let meta = std::fs::metadata(path).ok()?;
    if meta.len() > 64 * 1024 {
        return None;
    }
    let value: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    let pid = value
        .get("pid")
        .and_then(|v| v.as_i64())
        .filter(|p| *p > 0 && *p <= i32::MAX as i64)? as i32;
    let start = value
        .pointer("/processIdentity/startSeconds")
        .and_then(|v| v.as_f64())
        .filter(|s| *s > 0.0);
    Some((pid, start))
}

/// What a rollout's first record (`session_meta`) says about its thread.
#[derive(Debug, Clone, PartialEq)]
pub struct RolloutMeta {
    pub thread_id: Option<String>,
    pub cwd: String,
    pub originator: String,
    pub source: String,
    pub created_at: Option<f64>,
}

fn parse_timestamp(raw: Option<&str>) -> Option<f64> {
    let raw = raw?;
    chrono::DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|d| d.timestamp_millis() as f64 / 1000.0)
}

/// Reads a rollout's `session_meta` from at most the first 64 KB; when its first line is longer
/// (the instructions it carries), takes the fields that come before them.
pub fn parse_rollout_meta(path: &Path) -> Option<RolloutMeta> {
    let mut chunk = Vec::new();
    std::fs::File::open(path)
        .ok()?
        .take(64 * 1024)
        .read_to_end(&mut chunk)
        .ok()?;
    if chunk.is_empty() {
        return None;
    }
    let line = match chunk.iter().position(|b| *b == b'\n') {
        Some(n) => &chunk[..n],
        None => &chunk[..],
    };
    if let Ok(obj) = serde_json::from_slice::<Value>(line) {
        if obj.get("type").and_then(|v| v.as_str()) == Some("session_meta") {
            let payload = obj.get("payload")?;
            let s = |k: &str| {
                payload
                    .get(k)
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string()
            };
            let cwd = s("cwd");
            if cwd.is_empty() {
                return None;
            }
            let thread_id = payload
                .get("id")
                .or_else(|| payload.get("session_id"))
                .and_then(|v| v.as_str())
                .map(String::from);
            return Some(RolloutMeta {
                thread_id,
                cwd,
                originator: s("originator"),
                source: s("source"),
                created_at: parse_timestamp(payload.get("timestamp").and_then(|v| v.as_str()))
                    .or_else(|| parse_timestamp(obj.get("timestamp").and_then(|v| v.as_str()))),
            });
        }
    }
    let text = String::from_utf8_lossy(line);
    if !text.contains("\"session_meta\"") {
        return None;
    }
    let cwd = json_string_field(&text, "cwd").filter(|c| !c.is_empty())?;
    Some(RolloutMeta {
        thread_id: json_string_field(&text, "id")
            .or_else(|| json_string_field(&text, "session_id")),
        cwd,
        originator: json_string_field(&text, "originator").unwrap_or_default(),
        source: json_string_field(&text, "source").unwrap_or_default(),
        created_at: parse_timestamp(json_string_field(&text, "timestamp").as_deref()),
    })
}

/// The first `"key":"…"` string in a cut JSON text, unescaped.
fn json_string_field(text: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\":\"");
    let start = text.find(&needle)? + needle.len() - 1;
    let mut escaped = false;
    for (i, c) in text[start + 1..].char_indices() {
        if escaped {
            escaped = false;
        } else if c == '\\' {
            escaped = true;
        } else if c == '"' {
            let raw = &text[start..start + 1 + i + 1];
            return serde_json::from_str::<String>(raw).ok();
        }
    }
    None
}

fn mtime_secs(path: &Path) -> Option<f64> {
    let modified = std::fs::symlink_metadata(path).ok()?.modified().ok()?;
    Some(
        modified
            .duration_since(std::time::UNIX_EPOCH)
            .ok()?
            .as_secs_f64(),
    )
}

fn lock_timestamp(thread_id: &str, dir: &Path) -> Option<f64> {
    ["thread-writer-locks", "thread-lifecycle-locks"]
        .iter()
        .find_map(|sub| mtime_secs(&dir.join(sub).join(format!("{thread_id}.lock"))))
}

/// The thread's rollout under `sessions/YYYY/MM/DD/`, newest folders first (bounded walk).
pub fn find_rollout(dir: &Path, thread_id: &str) -> Option<PathBuf> {
    let id = thread_id.to_lowercase();
    let mut stack = vec![dir.join("sessions")];
    let mut visited = 0;
    while let Some(d) = stack.pop() {
        visited += 1;
        if visited > 2000 {
            break;
        }
        let Ok(entries) = std::fs::read_dir(&d) else {
            continue;
        };
        let mut children = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                children.push(path);
            } else if path
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.ends_with(".jsonl") && n.to_lowercase().contains(&id))
            {
                return Some(path);
            }
        }
        children.sort();
        stack.extend(children);
    }
    None
}

/// The thread id a TUI was resumed with: the first whole id after `resume` (`codex resume
/// [flags] <id>`, `traex resume <id>`) or `--resume`/`--resume=<id>`.
pub fn argv_resume_id(argv: &[String]) -> Option<String> {
    let mut after_resume = false;
    for arg in argv.iter().skip(1) {
        let a = arg.trim();
        if let Some(v) = a.strip_prefix("--resume=") {
            if is_uuid36(v) {
                return Some(v.to_lowercase());
            }
        }
        if a == "resume" || a == "--resume" {
            after_resume = true;
            continue;
        }
        if after_resume && is_uuid36(a) {
            return Some(a.to_lowercase());
        }
    }
    None
}

fn candidates(entries: &[OpenThread], dir: &Path, verified: bool) -> Vec<DaemonThreadCandidate> {
    let ids: Vec<String> = entries.iter().map(|e| e.thread_id.clone()).collect();
    let rows = codex_state_db(dir)
        .map(|db| codex_thread_rows(&db, &ids))
        .unwrap_or_default();
    let mut out = Vec::new();
    for entry in entries {
        let lock_ts = lock_timestamp(&entry.thread_id, dir);
        if let Some(row) = rows.get(&entry.thread_id).filter(|r| !r.cwd.is_empty()) {
            out.push(DaemonThreadCandidate {
                thread_id: entry.thread_id.clone(),
                cwd: row.cwd.clone(),
                rollout_path: entry
                    .rollout
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned())
                    .or_else(|| row.rollout_path.clone()),
                originator: row.originator.clone(),
                source: row.source.clone(),
                created_at: row.created_at,
                updated_at: row.updated_at,
                lock_timestamp: lock_ts,
                archived: row.archived,
                verified_held_by_daemon: verified,
            });
        } else if let Some(rollout) = entry
            .rollout
            .clone()
            .or_else(|| find_rollout(dir, &entry.thread_id))
        {
            if let Some(meta) = parse_rollout_meta(&rollout) {
                out.push(DaemonThreadCandidate {
                    thread_id: entry.thread_id.clone(),
                    cwd: meta.cwd,
                    rollout_path: Some(rollout.to_string_lossy().into_owned()),
                    originator: meta.originator,
                    source: meta.source,
                    created_at: meta.created_at,
                    updated_at: mtime_secs(&rollout),
                    lock_timestamp: lock_ts,
                    archived: false,
                    verified_held_by_daemon: verified,
                });
            }
        }
    }
    out
}

fn lock_directory_threads(dir: &Path) -> Vec<OpenThread> {
    let mut out: Vec<OpenThread> = Vec::new();
    for sub in ["thread-writer-locks", "thread-lifecycle-locks"] {
        let Ok(entries) = std::fs::read_dir(dir.join(sub)) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') || name.len() != 41 {
                continue;
            }
            let Some(id) = name.strip_suffix(".lock").filter(|id| is_uuid36(id)) else {
                continue;
            };
            if out.iter().any(|t| t.thread_id == id) {
                continue;
            }
            out.push(OpenThread {
                thread_id: id.to_string(),
                data_dir: Some(dir.to_path_buf()),
                rollout: None,
                has_lock: true,
            });
        }
    }
    out
}

/// The threads the managed app-server daemon of data directory `dir` holds open; None without a
/// live one (`app-server-daemon/daemon.pid`), or when it is `own_pid` itself.
fn daemon_open_threads(
    probe: &dyn ProcessProbe,
    dir: &Path,
    own_pid: i32,
) -> Option<Vec<OpenThread>> {
    let (pid, recorded) =
        parse_daemon_pid_file(&dir.join("app-server-daemon").join("daemon.pid"))?;
    if pid == own_pid || !probe.is_alive(pid) {
        return None;
    }
    // The pid may be another process's by now.
    let started = probe.cwd_and_start_time(pid, 0).1;
    if let (Some(expected), Some(actual)) = (recorded, started) {
        if (actual - expected).abs() > 3.0 {
            return None;
        }
    }
    Some(open_threads(&probe.open_paths_of(pid), Some(dir)))
}

/// Whether Codex's own background process (the managed app-server daemon of `dir`) has thread
/// `thread_id` open and locked. The daemon outlives the terminal its TUI ran in, so such a thread
/// opens only in a TUI that attaches to the daemon. One that runs its own server is told "This
/// conversation is open in another app".
pub fn daemon_holds_thread(probe: &dyn ProcessProbe, dir: &Path, thread_id: &str) -> bool {
    daemon_open_threads(probe, dir, 0).is_some_and(|open| {
        open.iter()
            .any(|t| t.has_lock && t.thread_id.eq_ignore_ascii_case(thread_id))
    })
}

/// Finds the thread the Codex/TRAE TUI `pid` (in foreground group `group`) runs; `default_dir`
/// is the agent's data directory when its open files name none.
pub fn locate_thread(
    probe: &dyn ProcessProbe,
    pid: i32,
    group: i32,
    default_dir: &Path,
) -> Option<CodexThread> {
    if pid <= 0 && group <= 0 {
        return None;
    }
    // Layer 1: a lock or rollout the TUI's own process group holds.
    let paths = probe.open_paths(pid, group);
    let mut fallback: Option<CodexThread> = None;
    let mut inferred_dir: Option<PathBuf> = None;
    for path in &paths {
        match match_codex_path(path) {
            Some(CodexPathMatch::Lock {
                thread_id,
                data_dir,
            }) => {
                return Some(CodexThread {
                    thread_id,
                    data_dir,
                });
            }
            Some(CodexPathMatch::Rollout {
                thread_id,
                data_dir,
                ..
            }) => {
                if fallback.is_none() {
                    fallback = Some(CodexThread {
                        thread_id,
                        data_dir,
                    });
                }
            }
            None => {
                if inferred_dir.is_none() {
                    inferred_dir = match_codex_data_dir(path);
                }
            }
        }
    }
    if fallback.is_some() {
        return fallback;
    }
    let dir = inferred_dir.unwrap_or_else(|| default_dir.to_path_buf());
    let (cwd, start) = probe.cwd_and_start_time(pid, group);
    let argv_id = argv_resume_id(&probe.argv(if pid > 0 { pid } else { group }));
    let found = |c: DaemonThreadCandidate| CodexThread {
        thread_id: c.thread_id,
        data_dir: Some(dir.clone()),
    };

    // Layer 2: a validated, live `codex app-server` daemon's open threads.
    let daemon_threads = daemon_open_threads(probe, &dir, pid);
    let scanned_daemon = daemon_threads.is_some();
    if let Some(open) = daemon_threads {
        let locked: Vec<OpenThread> = open.iter().filter(|t| t.has_lock).cloned().collect();
        let active = if locked.is_empty() { open } else { locked };
        if !active.is_empty() {
            let pool = candidates(&active, &dir, true);
            if let Some(c) = select_daemon_thread(&pool, cwd.as_deref(), start, argv_id.as_deref())
            {
                return Some(found(c));
            }
        }
    }

    // Layer 3a: `codex resume <id>` whose rollout exists.
    if let Some(id) = argv_id.as_deref() {
        let known_rollout = codex_state_db(&dir)
            .map(|db| codex_thread_rows(&db, &[id.to_string()]))
            .and_then(|rows| rows.get(id).and_then(|r| r.rollout_path.clone()))
            .is_some_and(|p| Path::new(&p).exists());
        if known_rollout || find_rollout(&dir, id).is_some() {
            return Some(CodexThread {
                thread_id: id.to_string(),
                data_dir: Some(dir.clone()),
            });
        }
    }

    // Layer 3b: no live daemon: the lock directory, strictly guarded.
    if !scanned_daemon {
        let locks = lock_directory_threads(&dir);
        if !locks.is_empty() {
            let pool = candidates(&locks, &dir, false);
            if let Some(c) = select_daemon_thread(&pool, cwd.as_deref(), start, argv_id.as_deref())
            {
                return Some(found(c));
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cand(id: &str, cwd: &str) -> DaemonThreadCandidate {
        DaemonThreadCandidate {
            thread_id: id.into(),
            cwd: cwd.into(),
            originator: "codex-tui".into(),
            source: "cli".into(),
            verified_held_by_daemon: true,
            ..Default::default()
        }
    }

    #[test]
    fn matches_locks_rollouts_and_data_dirs() {
        let id = "01a25e98-f090-7c9c-bb16-d264e1234567";
        assert_eq!(
            match_codex_path(&format!("/Users/u/.codex/thread-writer-locks/{id}.lock")),
            Some(CodexPathMatch::Lock {
                thread_id: id.into(),
                data_dir: Some(PathBuf::from("/Users/u/.codex")),
            })
        );
        let rollout =
            format!("/Users/u/.codex/sessions/2026/12/10/rollout-2026-12-10T10-00-00-{id}.jsonl");
        assert!(matches!(
            match_codex_path(&rollout),
            Some(CodexPathMatch::Rollout { ref thread_id, .. }) if thread_id == id
        ));
        assert_eq!(
            match_codex_path("/Users/u/.codex/thread-writer-locks/x.lock"),
            None
        );
        let win = format!(r"C:\Users\u\.codex\thread-lifecycle-locks\{id}.lock");
        assert!(matches!(
            match_codex_path(&win),
            Some(CodexPathMatch::Lock { .. })
        ));
        assert_eq!(match_codex_data_dir("/nowhere/state_5.sqlite-wal"), None);
    }

    #[test]
    fn argv_resume_ids() {
        let id = "01a25e98-f090-7c9c-bb16-d264e1234567";
        let argv = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            argv_resume_id(&argv(&["codex", "resume", id])).as_deref(),
            Some(id)
        );
        assert_eq!(
            argv_resume_id(&argv(&["codex", "--resume", id])).as_deref(),
            Some(id)
        );
        assert_eq!(argv_resume_id(&argv(&["codex", "resume"])), None);
        assert_eq!(
            argv_resume_id(&argv(&["codex", "resume", "--model", "gpt-5", id])).as_deref(),
            Some(id)
        );
        assert_eq!(
            argv_resume_id(&argv(&["codex", id])),
            None,
            "an id alone is no resume"
        );
    }

    #[test]
    fn a_new_tab_in_a_folder_with_a_busy_thread_takes_only_a_thread_started_after_it() {
        let start = 1_000_000.0;
        let mut busy = cand("busy", "/tmp");
        busy.created_at = Some(start - 3600.0);
        busy.updated_at = Some(start - 600.0);
        // Nothing since the TUI started: no thread.
        assert_eq!(
            select_daemon_thread(&[busy.clone()], Some("/tmp"), Some(start), None),
            None
        );
        // The other tab keeps writing: then it is the one active thread in the folder. (The title's
        // id prefix rejects it, see `codex_title_admits_thread`.)
        busy.updated_at = Some(start + 5.0);
        assert_eq!(
            select_daemon_thread(&[busy.clone()], Some("/tmp"), Some(start), None)
                .map(|c| c.thread_id),
            Some("busy".into())
        );
        let mut new = cand("new", "/tmp");
        new.created_at = Some(start + 1.0);
        // Two active: start-time proximity picks the new one (busy was created an hour earlier).
        assert_eq!(
            select_daemon_thread(
                &[busy.clone(), new.clone()],
                Some("/tmp"),
                Some(start),
                None
            )
            .map(|c| c.thread_id),
            Some("new".into())
        );
        // `resume <id>` wins outright.
        assert_eq!(
            select_daemon_thread(
                &[busy.clone(), new.clone()],
                Some("/tmp"),
                Some(start),
                Some("BUSY")
            )
            .map(|c| c.thread_id),
            Some("busy".into())
        );
        // Another folder, or no folder or start time known: none.
        assert_eq!(
            select_daemon_thread(&[new.clone()], Some("/elsewhere"), Some(start), None),
            None
        );
        assert_eq!(
            select_daemon_thread(&[new.clone()], None, Some(start), None),
            None
        );
        assert_eq!(
            select_daemon_thread(&[new.clone()], Some("/tmp"), None, None),
            None
        );
    }

    #[test]
    fn excluded_clients_and_ambiguous_threads_are_none() {
        let start = 2_000_000.0;
        let mut exec = cand("exec", "/tmp");
        exec.originator = "codex_exec".into();
        exec.created_at = Some(start + 1.0);
        assert_eq!(
            select_daemon_thread(&[exec], Some("/tmp"), Some(start), None),
            None
        );
        let mut a = cand("a", "/tmp");
        a.created_at = Some(start + 2.0);
        let mut b = cand("b", "/tmp");
        b.created_at = Some(start + 4.0);
        assert_eq!(
            select_daemon_thread(&[a, b], Some("/tmp"), Some(start), None),
            None
        );
    }

    #[test]
    fn rollout_meta_whole_and_cut() {
        let dir = super::super::stores::tests::temp_dir("rollout");
        let path = dir.join("rollout.jsonl");
        std::fs::write(
            &path,
            "{\"timestamp\":\"2026-12-10T03:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"t1\",\"cwd\":\"/w\",\"originator\":\"codex-tui\",\"source\":\"cli\",\"timestamp\":\"2026-12-10T03:00:00.500Z\"}}\n{}\n",
        )
        .unwrap();
        let meta = parse_rollout_meta(&path).unwrap();
        assert_eq!(meta.thread_id.as_deref(), Some("t1"));
        assert_eq!(meta.cwd, "/w");
        assert!(meta.created_at.unwrap() > 1.7e9);
        let long = format!(
            "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"t2\",\"cwd\":\"/w\\\\x\",\"originator\":\"o\",\"base_instructions\":\"{}\"}}}}\n",
            "y".repeat(70_000)
        );
        std::fs::write(&path, long).unwrap();
        let meta = parse_rollout_meta(&path).unwrap();
        assert_eq!(meta.thread_id.as_deref(), Some("t2"));
        assert_eq!(meta.cwd, "/w\\x");
    }

    #[test]
    fn daemon_pid_files() {
        let dir = super::super::stores::tests::temp_dir("daemon");
        let f = dir.join("daemon.pid");
        std::fs::write(
            &f,
            r#"{"pid": 4242, "processIdentity": {"startSeconds": 1700000000.5}}"#,
        )
        .unwrap();
        assert_eq!(
            parse_daemon_pid_file(&f),
            Some((4242, Some(1_700_000_000.5)))
        );
        std::fs::write(&f, r#"{"pid": 0}"#).unwrap();
        assert_eq!(parse_daemon_pid_file(&f), None);
    }
}
