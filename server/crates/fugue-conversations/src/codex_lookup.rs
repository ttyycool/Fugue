//! Finding a Codex / TRAE terminal's rollout log when no process of it is seen holding a thread
//! file open.
//!
//! The server finds a running Codex's thread through the lock file the process keeps open
//! (`thread-writer-locks/<thread id>.lock`). That needs the list of a process's open files, which
//! only the macOS and Linux builds read: on Windows a Codex terminal always fell back to its screen
//! text (banner, prompt, reply and status line as one reply). It also misses a TUI attached to an
//! app-server, where the server process, not the terminal's, holds the lock. Two records Codex
//! keeps in its data folder name the thread instead, as Fugue Agents' own lookup uses them
//! (`DeckCodexSessionLookup`):
//!
//! 1. the terminal title: Codex shows a thread's name (`session_index.jsonl`), or the thread id
//!    (often cut short) before the thread has a name;
//! 2. the lock files: a thread whose lock file exists is open in some Codex right now.
//!
//! A name is not unique ("Respond to greeting" is a common one), so a thread found by name must be
//! open right now or have been started in the terminal's folder.
//!
//! The title's items are the user's choice (`[tui] terminal_title`): the id or the name may be one
//! part of it, or absent. A TUI attached to the managed app-server daemon (Codex 0.178's default)
//! is then found by its process instead ([`located_rollout`]).

use fugue_protocol::BlockSnapshot;
use std::collections::HashSet;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const LOCK_DIRS: [&str; 2] = ["thread-writer-locks", "thread-lifecycle-locks"];

/// The agent ("codex" or "traex") a terminal runs, by its program name or the status it reports.
pub fn codex_agent(block: &BlockSnapshot) -> Option<&'static str> {
    let named = |text: &str| {
        let lower = text.to_lowercase();
        if lower.contains("trae") {
            Some("traex")
        } else if lower.contains("codex") {
            Some("codex")
        } else {
            None
        }
    };
    if let Some(agent) = named(&block.program_name) {
        return Some(agent);
    }
    // A shell back at its prompt may still carry the status the agent reported before it quit.
    if fugue_pty::is_known_shell(&block.program_name) {
        return None;
    }
    block.statuses.values().find_map(|s| named(&s.app))
}

/// Where the agent keeps its threads: `$CODEX_HOME` or `~/.codex` for Codex, `~/.trae/cli` for TRAE.
pub fn codex_data_dir(agent: &str, env: impl Fn(&str) -> Option<OsString>) -> Option<PathBuf> {
    let set = |name: &str| env(name).filter(|v| !v.is_empty());
    if agent == "codex" {
        if let Some(home) = set("CODEX_HOME") {
            return Some(PathBuf::from(home));
        }
    }
    let home = PathBuf::from(set("HOME").or_else(|| set("USERPROFILE"))?);
    Some(if agent == "traex" {
        home.join(".trae").join("cli")
    } else {
        home.join(".codex")
    })
}

/// The rollout log of the thread a Codex terminal titled `title`, in folder `cwd`, shows.
///
/// The id or the name may be one part of the title: Codex builds it from the items of
/// `[tui] terminal_title` joined with " | ", as in
/// "[ . ] Action Required | Fix the build | repo | 01a27ead-6014-7a5c-8761-ef427...". The whole
/// title is tried first, then each part.
pub fn codex_rollout_fallback(data_dir: &Path, title: &str, cwd: &str) -> Option<PathBuf> {
    let title = bare_title(title);
    if title.is_empty() {
        return None;
    }
    let mut parts = vec![title.to_string()];
    for segment in fugue_agents::titles::normalize::split_codex_segments(title) {
        let segment = bare_title(&segment).to_string();
        if !segment.is_empty() && !parts.contains(&segment) {
            parts.push(segment);
        }
    }
    let open = open_thread_ids(data_dir);
    let sessions = data_dir.join("sessions");

    if let Some(prefix) = parts.iter().find_map(|part| thread_id_prefix(part)) {
        let id = open
            .iter()
            .filter(|id| id.starts_with(&prefix))
            .min()
            .cloned()
            .unwrap_or(prefix);
        return find_rollout(&sessions, &id);
    }

    let mut named: Vec<String> = Vec::new();
    for part in &parts {
        for id in threads_named(data_dir, part) {
            if !named.contains(&id) {
                named.push(id);
            }
        }
    }
    if let Some(path) = named
        .iter()
        .filter(|id| open.contains(*id))
        .find_map(|id| find_rollout(&sessions, id))
    {
        return Some(path);
    }
    named.iter().find_map(|id| {
        find_rollout(&sessions, id).filter(|path| {
            rollout_cwd(path).is_some_and(|started_in| same_folder(&started_in, cwd))
        })
    })
}

/// Processes as `fugue-pty` reads them, for the `fugue_agents::titles` lookups: open files and
/// start times on macOS and Linux; on Windows only the working directory and whether a process
/// lives.
pub struct PtyProbe;

impl fugue_agents::titles::ProcessProbe for PtyProbe {
    fn open_paths(&self, pid: i32, group: i32) -> Vec<String> {
        fugue_pty::open_paths_of_group(pid, group)
    }
    fn open_paths_of(&self, pid: i32) -> Vec<String> {
        fugue_pty::open_paths_of_process(pid)
    }
    fn cwd_and_start_time(&self, pid: i32, group: i32) -> (Option<String>, Option<f64>) {
        fugue_pty::process_cwd_and_start_time(pid, group)
    }
    fn argv(&self, pid: i32) -> Vec<String> {
        fugue_pty::read_process_argv(pid)
    }
    fn is_alive(&self, pid: i32) -> bool {
        fugue_pty::process_is_alive(pid)
    }
}

/// How long a thread found for a Codex process by `located_rollout` is used again.
const LOCATED_TTL: Duration = Duration::from_secs(10);
/// How long a miss is (a new Codex has no thread until its first prompt).
const LOCATED_MISS_TTL: Duration = Duration::from_secs(3);

/// The rollout log of the thread the Codex / TRAE in `block` runs, found by its process: the lock
/// it holds, else the threads of the managed app-server daemon it is attached to, matched by
/// folder and start time (`fugue_agents::titles::codex::locate_thread`, which also names the tab).
///
/// Codex 0.178 attaches every TUI to that daemon by default: the daemon, not the TUI, holds the
/// thread's lock, so only the title could name the thread, and the title's items are the user's
/// choice (`[tui] terminal_title`). A thread whose id does not start as the title shows is another
/// tab's. Found again at most every few seconds per process: a transcript is read on every refresh.
pub fn located_rollout(block: &BlockSnapshot, data_dir: &Path) -> Option<PathBuf> {
    use fugue_agents::titles::codex::{locate_thread, CodexThread};
    use parking_lot::Mutex;
    use std::collections::HashMap;
    use std::sync::OnceLock;

    type Entry = (Instant, Option<CodexThread>);
    static CACHE: OnceLock<Mutex<HashMap<(i32, PathBuf), Entry>>> = OnceLock::new();

    // The TUI leads the terminal's foreground process group.
    let group = block.foreground_group;
    if group <= 0 {
        return None;
    }
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let key = (group, data_dir.to_path_buf());
    let cached = cache.lock().get(&key).cloned().filter(|(at, thread)| {
        at.elapsed() < if thread.is_some() { LOCATED_TTL } else { LOCATED_MISS_TTL }
    });
    let thread = match cached {
        Some((_, thread)) => thread,
        None => {
            let thread = locate_thread(&PtyProbe, group, group, data_dir);
            let mut guard = cache.lock();
            if guard.len() >= 64 {
                guard.clear();
            }
            guard.insert(key, (Instant::now(), thread.clone()));
            thread
        }
    }?;
    if !fugue_agents::titles::normalize::codex_title_admits_thread(&thread.thread_id, &block.title) {
        return None;
    }
    let dir = thread.data_dir.as_deref().unwrap_or(data_dir);
    find_rollout(&dir.join("sessions"), &thread.thread_id.to_lowercase())
}

/// The conversation a side chat (`/btw`, `/side`) belongs to: `rollout` itself unless its thread is
/// one. While Codex's side pane has the keys, the terminal's title names the side chat's thread, and
/// the tab showed that thread in the conversation's place.
pub fn main_rollout(rollout: PathBuf) -> PathBuf {
    let Some(parent) = side_chat_parent(&rollout) else { return rollout };
    let sessions = rollout.ancestors().find(|d| d.file_name().is_some_and(|n| n == "sessions")).map(Path::to_path_buf);
    sessions.and_then(|dir| find_rollout(&dir, &parent)).unwrap_or(rollout)
}

/// The conversation of thread `id` in the agent's folder: the thread a side chat was opened from,
/// `id` itself for any other. With a side chat open, Codex holds the locks of both threads.
pub fn main_thread(data_dir: &Path, id: String) -> String {
    find_rollout(&data_dir.join("sessions"), &id.to_lowercase()).and_then(|log| side_chat_parent(&log)).unwrap_or(id)
}

/// The thread a side chat was opened from (its first record's `forked_from_id`); None for any other
/// thread. The record is written once, so each file is read once.
pub fn side_chat_parent(rollout: &Path) -> Option<String> {
    use parking_lot::Mutex;
    use std::collections::HashMap;
    use std::io::Read;
    use std::sync::OnceLock;

    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Option<String>>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(known) = cache.lock().get(rollout) {
        return known.clone();
    }
    // The ids stand before the instructions, which may be long.
    let mut head = Vec::new();
    std::fs::File::open(rollout).ok()?.take(8 * 1024).read_to_end(&mut head).ok()?;
    if head.is_empty() {
        return None;
    }
    let head = String::from_utf8_lossy(&head);
    let line = head.lines().next().unwrap_or("");
    let line = line.split("\"base_instructions\"").next().unwrap_or(line);
    let field = |name: &str| {
        let after = line.split(&format!("\"{name}\"")).nth(1)?.trim_start().strip_prefix(':')?.trim_start();
        Some(after.strip_prefix('"')?.split('"').next()?.to_lowercase())
    };
    let parent = field("forked_from_id").filter(|id| is_thread_id(id) && field("thread_source").as_deref() == Some("tui_side_chat"));
    let mut guard = cache.lock();
    if guard.len() >= 512 {
        guard.clear();
    }
    guard.insert(rollout.to_path_buf(), parent.clone());
    parent
}

/// The title without a working spinner or mark Codex may put before the name.
fn bare_title(title: &str) -> &str {
    title
        .trim()
        .trim_start_matches(|c: char| {
            ('\u{2800}'..='\u{28FF}').contains(&c) || "✳✻✶✢·•●○◦*".contains(c) || c.is_whitespace()
        })
        .trim_end()
}

/// The thread id a title starts with (Codex titles a thread with no name yet by its id, often cut
/// short with "…"): at least its first three groups, lowercased.
fn thread_id_prefix(title: &str) -> Option<String> {
    let lower = title.to_lowercase();
    let groups: Vec<&str> = lower
        .split(|c: char| !(c.is_ascii_hexdigit() || c == '-'))
        .next()?
        .split('-')
        .collect();
    let widths = [8, 4, 4, 4, 12];
    if groups.len() < 3 || groups.len() > 5 {
        return None;
    }
    for (i, group) in groups.iter().enumerate() {
        let full = group.len() == widths[i];
        let last = i == groups.len() - 1;
        // Only the last group may be cut short, and only after the first three.
        if !(full || (last && i >= 3 && group.len() < widths[i])) {
            return None;
        }
    }
    let prefix = groups.join("-");
    Some(prefix.trim_end_matches('-').to_string())
}

fn is_thread_id(text: &str) -> bool {
    text.len() == 36 && thread_id_prefix(text).as_deref() == Some(text)
}

/// Threads some Codex has open now: those with a lock file.
fn open_thread_ids(data_dir: &Path) -> HashSet<String> {
    let mut ids = HashSet::new();
    for dir in LOCK_DIRS {
        let Ok(entries) = std::fs::read_dir(data_dir.join(dir)) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_lowercase();
            if let Some(id) = name.strip_suffix(".lock").filter(|id| is_thread_id(id)) {
                ids.insert(id.to_string());
            }
        }
    }
    ids
}

/// Ids of the threads whose current name is `title`, most recently named first
/// (`session_index.jsonl`, one `{"id", "thread_name"}` per rename, appended).
fn threads_named(data_dir: &Path, title: &str) -> Vec<String> {
    use parking_lot::Mutex;
    use std::collections::HashMap;
    use std::sync::OnceLock;
    use std::time::UNIX_EPOCH;

    struct IndexEntry {
        stamp: (u64, u128),
        /// Maps thread_name -> thread ids in most-recently-renamed-first order.
        by_name: HashMap<String, Vec<String>>,
    }

    static CACHE: OnceLock<Mutex<HashMap<PathBuf, IndexEntry>>> = OnceLock::new();
    let index_path = data_dir.join("session_index.jsonl");
    let Ok(meta) = std::fs::metadata(&index_path) else {
        return Vec::new();
    };
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let stamp = (meta.len(), mtime);

    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    {
        let guard = cache.lock();
        if let Some(entry) = guard.get(&index_path) {
            if entry.stamp == stamp {
                return entry.by_name.get(title).cloned().unwrap_or_default();
            }
        }
    }

    let Ok(text) = std::fs::read_to_string(&index_path) else {
        return Vec::new();
    };
    // O(N) pass: record each thread's latest sequence index and name.
    let mut latest: HashMap<String, (usize, String)> = HashMap::new();
    for (seq, line) in text.lines().enumerate() {
        let Ok(record) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        let (Some(id), Some(name)) = (
            record.get("id").and_then(|v| v.as_str()),
            record.get("thread_name").and_then(|v| v.as_str()),
        ) else {
            continue;
        };
        latest.insert(id.to_lowercase(), (seq, name.trim().to_string()));
    }
    let mut ordered: Vec<(usize, String, String)> = latest
        .into_iter()
        .map(|(id, (seq, name))| (seq, id, name))
        .collect();
    ordered.sort_unstable_by(|a, b| b.0.cmp(&a.0));
    let mut by_name: HashMap<String, Vec<String>> = HashMap::new();
    for (_, id, name) in ordered {
        by_name.entry(name).or_default().push(id);
    }
    let result = by_name.get(title).cloned().unwrap_or_default();
    let mut guard = cache.lock();
    if guard.len() >= 16 {
        guard.clear();
    }
    guard.insert(index_path, IndexEntry { stamp, by_name });
    result
}

/// The thread's rollout under `sessions/YYYY/MM/DD/`, newest folders first.
pub fn find_rollout(sessions: &Path, id_or_prefix: &str) -> Option<PathBuf> {
    use parking_lot::Mutex;
    use std::collections::HashMap;
    use std::sync::OnceLock;

    static ROLLOUT_CACHE: OnceLock<Mutex<HashMap<(PathBuf, String), PathBuf>>> = OnceLock::new();
    let cache = ROLLOUT_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let key = (sessions.to_path_buf(), id_or_prefix.to_string());
    if let Some(hit) = cache.lock().get(&key).cloned() {
        if hit.exists() {
            return Some(hit);
        }
    }

    let mut dirs = vec![sessions.to_path_buf()];
    let mut visited = 0;
    while let Some(dir) = dirs.pop() {
        visited += 1;
        if visited > 2000 {
            break;
        }
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        let mut children: Vec<PathBuf> = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                children.push(path);
            } else if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                if name.ends_with(".jsonl") && name.to_lowercase().contains(id_or_prefix) {
                    let mut guard = cache.lock();
                    if guard.len() >= 256 {
                        guard.clear();
                    }
                    guard.insert(key, path.clone());
                    return Some(path);
                }
            }
        }
        // The stack pops the last pushed: push oldest first so the newest day is read first.
        children.sort();
        dirs.extend(children);
    }
    None
}

/// The folder a rollout's thread was started in (its first record, `session_meta`).
pub fn rollout_cwd(path: &Path) -> Option<String> {
    use std::io::{BufRead, BufReader};
    let mut first = String::new();
    BufReader::new(std::fs::File::open(path).ok()?)
        .read_line(&mut first)
        .ok()?;
    let record: serde_json::Value = serde_json::from_str(first.trim_end()).ok()?;
    record
        .pointer("/payload/cwd")
        .and_then(|v| v.as_str())
        .map(String::from)
}

/// The model provider a rollout's thread runs on (`session_meta.model_provider`). Codex keeps a
/// thread on it when the thread is resumed, whatever its config names by then.
pub fn rollout_provider(path: &Path) -> Option<String> {
    use std::io::{BufRead, BufReader};
    let mut first = String::new();
    BufReader::new(std::fs::File::open(path).ok()?).read_line(&mut first).ok()?;
    let record: serde_json::Value = serde_json::from_str(first.trim_end()).ok()?;
    record.pointer("/payload/model_provider").and_then(|v| v.as_str()).filter(|p| !p.is_empty()).map(String::from)
}

/// Resolves the actual working folder of a Codex/TRAE block from its rollout's `session_meta.cwd`
/// when available (especially on Windows where PowerShell's `cd` or `codex -C` may not match the
/// process's initial PEB directory).
pub fn effective_codex_cwd(block: &BlockSnapshot) -> Option<String> {
    let agent = codex_agent(block)?;
    let data_dir = codex_data_dir(agent, |name| std::env::var_os(name))?;
    effective_codex_cwd_in(&data_dir, &block.title, &block.cwd, |p| Path::new(p).is_dir())
}

pub fn effective_codex_cwd_in(
    data_dir: &Path,
    title: &str,
    fallback_cwd: &str,
    dir_exists: impl Fn(&str) -> bool,
) -> Option<String> {
    let rollout = codex_rollout_fallback(data_dir, title, fallback_cwd)?;
    let cwd = rollout_cwd(&rollout)?;
    if dir_exists(&cwd) {
        Some(cwd)
    } else {
        None
    }
}

/// Whether two folder paths name the same folder: separators and a trailing one do not count,
/// nor does case in a Windows drive path.
fn same_folder(a: &str, b: &str) -> bool {
    let norm = |p: &str| {
        let unified = p.trim().replace('\\', "/");
        let trimmed = unified.trim_end_matches('/').to_string();
        let windows = trimmed.as_bytes().get(1) == Some(&b':');
        if windows {
            trimmed.to_lowercase()
        } else {
            trimmed
        }
    };
    let (a, b) = (norm(a), norm(b));
    !a.is_empty() && a == b
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    const LIVE: &str = "01a24ff1-7b39-78d3-8d31-4765e1795d5c";
    const OLD: &str = "01a16297-12a0-77e0-b857-ad79ef809b41";

    /// A Codex data folder as the Windows host had it: two threads named "Respond to greeting",
    /// the newer one open (its lock file present), started in D:\repos.
    fn data_dir(tag: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("fugue-codex-lookup-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let day = |d: &str| dir.join("sessions").join("2026").join(d);
        std::fs::create_dir_all(day("10/22")).unwrap();
        std::fs::create_dir_all(day("12/07")).unwrap();
        std::fs::create_dir_all(dir.join("thread-writer-locks")).unwrap();
        let meta = |id: &str, cwd: &str| {
            format!(
                "{{\"timestamp\":\"2026-12-07T09:59:15.000Z\",\"type\":\"session_meta\",\"payload\":{{\"id\":\"{id}\",\"cwd\":{}}}}}\n",
                serde_json::to_string(cwd).unwrap()
            )
        };
        std::fs::write(
            day("10/22").join(format!("rollout-2026-10-22T15-50-00-{OLD}.jsonl")),
            meta(OLD, r"C:\Users\Admin"),
        )
        .unwrap();
        std::fs::write(
            day("12/07").join(format!("rollout-2026-12-07T17-59-15-{LIVE}.jsonl")),
            meta(LIVE, r"D:\repos"),
        )
        .unwrap();
        std::fs::write(
            dir.join("thread-writer-locks").join(".coordination.lock"),
            "",
        )
        .unwrap();
        std::fs::write(
            dir.join("thread-writer-locks").join(format!("{LIVE}.lock")),
            "",
        )
        .unwrap();
        std::fs::write(
            dir.join("session_index.jsonl"),
            format!(
                "{{\"id\":\"{OLD}\",\"thread_name\":\"Respond to greeting\",\"updated_at\":\"2026-10-22T07:51:06Z\"}}\n\
                 {{\"id\":\"01a1636a-e06f-7c03-af6f-e03952b1a4c5\",\"thread_name\":\"查看评测已运行用例\"}}\n\
                 {{\"id\":\"{LIVE}\",\"thread_name\":\"Respond to greeting\",\"updated_at\":\"2026-12-07T10:31:45Z\"}}\n"
            ),
        )
        .unwrap();
        dir
    }

    fn file_name(path: Option<PathBuf>) -> String {
        path.and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .unwrap_or_default()
    }

    #[test]
    fn finds_the_open_thread_a_windows_codex_title_names() {
        let dir = data_dir("open");
        // The terminal's folder is the shell's (PowerShell's), not the one Codex works in.
        let found = codex_rollout_fallback(&dir, "Respond to greeting", r"C:\Users\Admin");
        assert!(file_name(found).contains(LIVE));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_closed_thread_found_by_name_must_have_started_in_the_terminals_folder() {
        let dir = data_dir("closed");
        std::fs::remove_file(dir.join("thread-writer-locks").join(format!("{LIVE}.lock"))).unwrap();
        assert!(file_name(codex_rollout_fallback(
            &dir,
            "Respond to greeting",
            "d:/repos/"
        ))
        .contains(LIVE));
        assert!(file_name(codex_rollout_fallback(
            &dir,
            "Respond to greeting",
            r"C:\Users\Admin"
        ))
        .contains(OLD));
        assert_eq!(
            codex_rollout_fallback(&dir, "Respond to greeting", r"E:\elsewhere"),
            None
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn finds_a_thread_with_no_name_by_the_id_in_its_title() {
        let dir = data_dir("id");
        assert!(file_name(codex_rollout_fallback(
            &dir,
            "01a24ff1-7b39-78d3-8d31-47…",
            ""
        ))
        .contains(LIVE));
        assert!(file_name(codex_rollout_fallback(&dir, "⠋ 01a16297-12a0-77e0", "")).contains(OLD));
        assert_eq!(codex_rollout_fallback(&dir, "Codex", r"D:\repos"), None);
        assert_eq!(codex_rollout_fallback(&dir, "", r"D:\repos"), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `[tui] terminal_title = ["activity", "thread-name", "project-name", "session-id"]`: the id
    /// and the name are parts of the title, after the activity. Such a title found nothing, and
    /// the transcript was the terminal's screen.
    #[test]
    fn finds_the_thread_one_part_of_a_configured_codex_title_names() {
        let dir = data_dir("parts");
        // The id, cut short, as the last part; the name is another thread's.
        assert!(file_name(codex_rollout_fallback(
            &dir,
            "[ . ] Action Required | 查看评测已运行用例 | repos | 01a24ff1-7b39-78d3-8d31-47...",
            r"D:\repos"
        ))
        .contains(LIVE));
        assert!(file_name(codex_rollout_fallback(&dir, "⠴ Codex | 01a16297-12a0-77e0-b857-ad7...", "")).contains(OLD));
        // No id: the name part (the open thread of that name).
        assert!(file_name(codex_rollout_fallback(&dir, "⠴ Respond to greeting | repos", r"C:\Users\Admin")).contains(LIVE));
        // Neither id nor name: nothing, not some thread of that folder.
        assert_eq!(codex_rollout_fallback(&dir, "[ . ] Action Required | repos", r"D:\repos"), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_thread_found_reads_as_the_conversation_not_the_screen() {
        let dir = data_dir("turns");
        let rollout =
            codex_rollout_fallback(&dir, "Respond to greeting", r"C:\Users\Admin").unwrap();
        let mut log = std::fs::read_to_string(&rollout).unwrap();
        log.push_str(
            "{\"timestamp\":\"2026-12-07T10:31:39.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"hi\",\"images\":[]}}\n\
             {\"timestamp\":\"2026-12-07T10:31:42.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\",\"message\":\"Hi! What can I help you with?\"}}\n",
        );
        std::fs::write(&rollout, log).unwrap();
        let turns = crate::dual_track::log_turns_for_test("codex", &rollout).unwrap();
        let shown: Vec<(String, String)> = turns
            .iter()
            .map(|t| (format!("{:?}", t.kind), t.text.clone()))
            .collect();
        assert_eq!(
            shown,
            vec![
                ("User".to_string(), "hi".to_string()),
                (
                    "Assistant".to_string(),
                    "Hi! What can I help you with?".to_string()
                ),
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn reads_thread_id_prefixes_only() {
        assert_eq!(
            thread_id_prefix("01a24ff1-7b39-78d3").as_deref(),
            Some("01a24ff1-7b39-78d3")
        );
        assert_eq!(
            thread_id_prefix("01A24FF1-7b39-78d3-8d"),
            Some("01a24ff1-7b39-78d3-8d".to_string())
        );
        assert_eq!(thread_id_prefix("01a24ff1-7b39"), None);
        assert_eq!(thread_id_prefix("Respond to greeting"), None);
        assert_eq!(thread_id_prefix("cafe-babe-dead"), None);
        assert!(is_thread_id(LIVE));
        assert!(!is_thread_id(".coordination"));
    }

    #[test]
    fn names_the_agent_and_its_data_folder() {
        let mut block = BlockSnapshot {
            block_id: "block:1".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: "Respond to greeting".into(),
            label: None,
            program_name: "codex".into(),
            cwd: r"C:\Users\Admin".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: None,
            output_seq: 0,
            statuses: BTreeMap::new(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        assert_eq!(codex_agent(&block), Some("codex"));
        block.program_name = "node".into();
        assert_eq!(codex_agent(&block), None);
        block.statuses.insert(
            String::new(),
            serde_json::from_value(serde_json::json!({
                "id": "", "state": 0, "kind": 0, "progress": 0, "app": "codex",
                "message": "", "title": "", "updated_at_ms": 0
            }))
            .unwrap(),
        );
        assert_eq!(codex_agent(&block), Some("codex"));
        block.program_name = "pwsh".into();
        assert_eq!(codex_agent(&block), None);

        let env = |vars: &'static [(&'static str, &'static str)]| {
            move |name: &str| {
                vars.iter()
                    .find(|(k, _)| *k == name)
                    .map(|(_, v)| OsString::from(*v))
            }
        };
        assert_eq!(
            codex_data_dir("codex", env(&[("USERPROFILE", r"C:\Users\Admin")])),
            Some(PathBuf::from(r"C:\Users\Admin").join(".codex"))
        );
        assert_eq!(
            codex_data_dir(
                "codex",
                env(&[("HOME", "/home/me"), ("CODEX_HOME", "/data/codex")])
            ),
            Some(PathBuf::from("/data/codex"))
        );
        assert_eq!(
            codex_data_dir(
                "traex",
                env(&[("HOME", "/home/me"), ("CODEX_HOME", "/data/codex")])
            ),
            Some(PathBuf::from("/home/me/.trae/cli"))
        );
        assert_eq!(codex_data_dir("codex", env(&[("HOME", "")])), None);
    }

    #[test]
    fn a_rollouts_provider_is_in_its_first_record() {
        let dir = std::env::temp_dir().join(format!("fugue-provider-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rollout.jsonl");
        std::fs::write(&path, "{\"type\":\"session_meta\",\"payload\":{\"id\":\"t\",\"model_provider\":\"gate\"}}\n{}\n").unwrap();
        assert_eq!(rollout_provider(&path).as_deref(), Some("gate"));
        std::fs::write(&path, "{\"type\":\"session_meta\",\"payload\":{\"id\":\"t\"}}\n").unwrap();
        assert_eq!(rollout_provider(&path), None);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn effective_codex_cwd_resolves_windows_session_meta_cwd_over_stale_home_dir() {
        let dir = std::env::temp_dir().join(format!(
            "fugue-codex-cwd-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        const LIVE: &str = "019d94f3-21aa-7111-8888-1234567890ab";
        let sessions = dir.join("sessions/2026/12/08");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::create_dir_all(dir.join("thread-writer-locks")).unwrap();
        std::fs::write(
            dir.join("session_index.jsonl"),
            format!("{{\"id\":\"{LIVE}\",\"thread_name\":\"Fix Windows parser\"}}\n"),
        )
        .unwrap();
        std::fs::write(
            sessions.join(format!("rollout-2026-12-08T10-00-00-{LIVE}.jsonl")),
            format!("{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"{LIVE}\",\"cwd\":\"D:\\\\repos\\\\demo\"}}}}\n"),
        )
        .unwrap();
        std::fs::write(dir.join("thread-writer-locks").join(format!("{LIVE}.lock")), "").unwrap();

        let resolved = effective_codex_cwd_in(
            &dir,
            "Fix Windows parser",
            r"C:\Users\Admin",
            |p| p == r"D:\repos\demo",
        );
        assert_eq!(resolved.as_deref(), Some(r"D:\repos\demo"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
