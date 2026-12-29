//! The agents' own records of a conversation's title: Claude Code's session log, Codex/TRAE's
//! `state_<N>.sqlite` threads, Antigravity's `conversation_summaries.db` and Cursor's chat
//! `store.db`. Every read is bounded and read-only, and each reader caches by the file's stamp
//! (modification time and size, the WAL's too) so an unchanged store is not opened again.
//! Ported from Fugue's `ClaudeAgentAdapter.readTranscriptSessionTitle`, `CodexTitleResolver`,
//! `AntigravityTitleResolver` and `CursorAgentAdapter.sessionTitle` (Swift).

use super::normalize::{normalized_preview_line, normalized_single_line_title};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// A file's modification time and size, with its `-wal`'s: an unchanged stamp means an unchanged
/// SQLite store.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileStamp {
    modified: Option<SystemTime>,
    len: u64,
    wal_modified: Option<SystemTime>,
    wal_len: u64,
}

impl FileStamp {
    /// The stamp of `path` and its `-wal`; None when `path` does not exist.
    pub fn of(path: &Path) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        let mut wal = path.as_os_str().to_owned();
        wal.push("-wal");
        let wal_meta = std::fs::metadata(PathBuf::from(wal)).ok();
        Some(Self {
            modified: meta.modified().ok(),
            len: meta.len(),
            wal_modified: wal_meta.as_ref().and_then(|m| m.modified().ok()),
            wal_len: wal_meta.map(|m| m.len()).unwrap_or(0),
        })
    }
}

/// Opens an agent's SQLite store without writing to it: read-write with `query_only` first (so
/// a WAL database can still map its shared memory), else read-only. A short busy timeout: a
/// store being written is read again on the next refresh.
pub fn open_query_only(path: &Path) -> Option<Connection> {
    if let Ok(conn) = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        let _ = conn.busy_timeout(Duration::from_millis(20));
        if conn.execute_batch("PRAGMA query_only = ON;").is_ok() {
            return Some(conn);
        }
    }
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let _ = conn.busy_timeout(Duration::from_millis(20));
    Some(conn)
}

// MARK: - Claude Code

const CLAUDE_TITLE_TAIL_BYTES: u64 = 65_536;
const CLAUDE_TITLE_HEAD_BYTES: u64 = 16_384;

/// The newest title in a Claude Code session log: a `custom-title` (the user's `/rename`) wins,
/// else the newest `ai-title`, else the newest `summary`. Reads at most the last 64 KB, then the
/// first 16 KB of a longer log.
pub fn claude_session_title(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len == 0 {
        return None;
    }
    let tail_start = len.saturating_sub(CLAUDE_TITLE_TAIL_BYTES);
    file.seek(SeekFrom::Start(tail_start)).ok()?;
    let mut tail = Vec::new();
    (&mut file)
        .take(len - tail_start)
        .read_to_end(&mut tail)
        .ok()?;
    if let Some(title) = claude_title_from_lines(&tail, tail_start > 0) {
        return Some(title);
    }
    if tail_start == 0 {
        return None;
    }
    file.seek(SeekFrom::Start(0)).ok()?;
    let mut head = Vec::new();
    file.take(CLAUDE_TITLE_HEAD_BYTES)
        .read_to_end(&mut head)
        .ok()?;
    claude_title_from_lines(&head, false)
}

fn claude_title_from_lines(bytes: &[u8], drop_leading_partial_line: bool) -> Option<String> {
    let text = String::from_utf8_lossy(bytes);
    let mut text: &str = &text;
    if drop_leading_partial_line {
        text = text.split_once('\n').map(|(_, rest)| rest).unwrap_or("");
    }
    let mut latest_ai: Option<String> = None;
    let mut latest_summary: Option<String> = None;
    for raw in text.split('\n').rev() {
        let line = raw.trim();
        if line.is_empty()
            || !(line.contains("custom-title")
                || line.contains("ai-title")
                || line.contains("\"summary\""))
        {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let field = |name: &str| obj.get(name).and_then(|v| v.as_str());
        match field("type").unwrap_or("") {
            "custom-title" => {
                if let Some(clean) =
                    field("customTitle").and_then(|t| normalized_single_line_title(t, 120))
                {
                    return Some(clean);
                }
            }
            "ai-title" => {
                if latest_ai.is_none() {
                    latest_ai = field("aiTitle")
                        .or_else(|| field("title"))
                        .and_then(|t| normalized_single_line_title(t, 120));
                }
            }
            "summary" => {
                if latest_summary.is_none() {
                    latest_summary =
                        field("summary").and_then(|t| normalized_single_line_title(t, 120));
                }
            }
            _ => {}
        }
    }
    latest_ai.or(latest_summary)
}

// MARK: - Codex / TRAE

/// The thread store in a Codex/TRAE data directory: the highest `state_<N>.sqlite`, else a
/// legacy `state.sqlite`.
pub fn codex_state_db(dir: &Path) -> Option<PathBuf> {
    let entries = std::fs::read_dir(dir).ok()?;
    let mut best: Option<(i64, String)> = None;
    let mut legacy = false;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name == "state.sqlite" {
            legacy = true;
            continue;
        }
        let Some(version) = name
            .strip_prefix("state_")
            .and_then(|r| r.strip_suffix(".sqlite"))
            .and_then(|v| v.parse::<i64>().ok())
        else {
            continue;
        };
        if best.as_ref().map(|b| version >= b.0).unwrap_or(true) {
            best = Some((version, name));
        }
    }
    best.map(|(_, name)| dir.join(name))
        .or_else(|| legacy.then(|| dir.join("state.sqlite")))
}

/// A thread's title in Codex's store: `(found, title)`. Follows `attached_thread_parent_id` up
/// to four threads (a subagent's thread shows its parent's name), then the thread's `name`, else
/// the first line of its `title` or `first_user_message`. Schema-adaptive: older stores lack
/// `name` or the parent column.
pub fn codex_thread_title(db: &Path, thread_id: &str) -> (bool, Option<String>) {
    let Some(conn) = open_query_only(db) else {
        return (false, None);
    };
    let queries = [
        "SELECT COALESCE(name, ''), COALESCE(title, ''), COALESCE(first_user_message, ''), COALESCE(attached_thread_parent_id, '') FROM threads WHERE id = ?1 LIMIT 1",
        "SELECT COALESCE(name, ''), COALESCE(title, ''), COALESCE(first_user_message, ''), '' FROM threads WHERE id = ?1 LIMIT 1",
        "SELECT '', COALESCE(title, ''), COALESCE(first_user_message, ''), '' FROM threads WHERE id = ?1 LIMIT 1",
    ];
    let Some(mut stmt) = queries.iter().find_map(|q| conn.prepare(q).ok()) else {
        return (false, None);
    };
    let mut current = thread_id.to_string();
    let mut visited = Vec::new();
    let mut best: Option<(String, String, String)> = None;
    for _ in 0..4 {
        if current.is_empty() || visited.contains(&current) {
            break;
        }
        visited.push(current.clone());
        let row = stmt.query_row([&current], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
            ))
        });
        let Ok((name, title, first, parent)) = row else {
            break;
        };
        best = Some((name, title, first));
        let parent = parent.trim().to_string();
        if parent.is_empty() {
            break;
        }
        current = parent;
    }
    let Some((name, title, first)) = best else {
        return (false, None);
    };
    let title = normalized_single_line_title(&name, 80)
        .or_else(|| normalized_preview_line(&title, 48))
        .or_else(|| normalized_preview_line(&first, 48));
    (true, title)
}

/// One thread's row as the app-server correlation needs it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CodexThreadRow {
    pub cwd: String,
    pub rollout_path: Option<String>,
    pub originator: String,
    pub source: String,
    pub created_at: Option<f64>,
    pub updated_at: Option<f64>,
    pub archived: bool,
}

/// The rows of up to 64 threads, by id (schema-adaptive like [`codex_thread_title`]).
pub fn codex_thread_rows(db: &Path, ids: &[String]) -> HashMap<String, CodexThreadRow> {
    let mut out = HashMap::new();
    let ids: Vec<&String> = ids.iter().take(64).collect();
    if ids.is_empty() {
        return out;
    }
    let Some(conn) = open_query_only(db) else {
        return out;
    };
    let placeholders = vec!["?"; ids.len()].join(",");
    let queries = [
        format!("SELECT id, COALESCE(cwd, ''), COALESCE(rollout_path, ''), COALESCE(originator, ''), COALESCE(source, ''), COALESCE(created_at_ms, created_at * 1000), COALESCE(updated_at_ms, updated_at * 1000), COALESCE(archived, 0) FROM threads WHERE id IN ({placeholders})"),
        format!("SELECT id, COALESCE(cwd, ''), COALESCE(rollout_path, ''), '', COALESCE(source, ''), COALESCE(created_at_ms, created_at * 1000), COALESCE(updated_at_ms, updated_at * 1000), COALESCE(archived, 0) FROM threads WHERE id IN ({placeholders})"),
        format!("SELECT id, COALESCE(cwd, ''), COALESCE(rollout_path, ''), '', '', COALESCE(created_at, 0) * 1000, COALESCE(updated_at, 0) * 1000, 0 FROM threads WHERE id IN ({placeholders})"),
    ];
    let Some(mut stmt) = queries.iter().find_map(|q| conn.prepare(q).ok()) else {
        return out;
    };
    let rows = stmt.query_map(rusqlite::params_from_iter(ids.iter()), |r| {
        let ms = |i: usize| -> rusqlite::Result<Option<f64>> {
            let v: Option<f64> = r.get::<_, Option<f64>>(i).unwrap_or(None);
            Ok(v.filter(|v| *v > 0.0).map(|v| v / 1000.0))
        };
        Ok((
            r.get::<_, String>(0)?,
            CodexThreadRow {
                cwd: r.get(1)?,
                rollout_path: Some(r.get::<_, String>(2)?).filter(|p| !p.is_empty()),
                originator: r.get(3)?,
                source: r.get(4)?,
                created_at: ms(5)?,
                updated_at: ms(6)?,
                archived: r.get::<_, Option<i64>>(7).unwrap_or(None).unwrap_or(0) != 0,
            },
        ))
    });
    if let Ok(rows) = rows {
        for (id, row) in rows.flatten() {
            if !id.is_empty() {
                out.insert(id, row);
            }
        }
    }
    out
}

/// The side chats (`/btw`, `/side`) of the thread `parent`, the one used last first: id and rollout of
/// the latest few. Codex 0.180 keeps each one as a thread of its own, attached to the conversation it
/// was opened from, whether it was closed or not. None in an older store; archived ones are left out.
pub fn codex_side_chats(db: &Path, parent: &str) -> Vec<(String, PathBuf)> {
    let read = || {
        let conn = open_query_only(db)?;
        let mut stmt = conn
            .prepare(
                "SELECT id, rollout_path FROM threads WHERE attached_thread_parent_id = ?1 AND thread_source = 'tui_side_chat'
                 AND COALESCE(archived, 0) = 0 AND COALESCE(rollout_path, '') <> ''
                 ORDER BY COALESCE(updated_at_ms, updated_at * 1000) DESC, id DESC LIMIT 8",
            )
            .ok()?;
        let rows = stmt.query_map([parent], |r| Ok((r.get::<_, String>(0)?, PathBuf::from(r.get::<_, String>(1)?)))).ok()?;
        Some(rows.flatten().collect())
    };
    read().unwrap_or_default()
}

// MARK: - Antigravity

/// An Antigravity conversation's title from `conversation_summaries.db`: the summary's title,
/// else the first line of its preview, following `parent_conversation_id` up to four levels (a
/// subagent's conversation shows its root's title).
pub fn antigravity_title(dir: &Path, conversation_id: &str) -> Option<String> {
    let db = dir.join("conversation_summaries.db");
    let conn = open_query_only(&db)?;
    let mut stmt = conn
        .prepare("SELECT COALESCE(title, ''), COALESCE(preview, ''), COALESCE(parent_conversation_id, '') FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1")
        .ok()?;
    let mut current = conversation_id.to_string();
    let mut visited = Vec::new();
    let mut best: Option<(String, String)> = None;
    for _ in 0..4 {
        if current.is_empty() || visited.contains(&current) {
            break;
        }
        visited.push(current.clone());
        let Ok((title, preview, parent)) = stmt.query_row([&current], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        }) else {
            break;
        };
        best = Some((title, preview));
        let parent = parent.trim().to_string();
        if parent.is_empty() {
            break;
        }
        current = parent;
    }
    let (title, preview) = best?;
    normalized_single_line_title(&title, 80).or_else(|| normalized_preview_line(&preview, 48))
}

// MARK: - Cursor

/// A Cursor chat's name from its `store.db` (`meta` row `0`, JSON or hex-encoded JSON). None for
/// an unnamed chat (`New Agent`).
pub fn cursor_chat_title(store: &Path) -> Option<String> {
    let conn = open_query_only(store)?;
    let raw: String = conn
        .query_row("SELECT value FROM meta WHERE key = '0'", [], |r| {
            r.get::<_, String>(0)
        })
        .ok()?;
    let meta = decode_cursor_meta(&raw)?;
    let name = meta.get("name").and_then(|v| v.as_str())?;
    let clean = normalized_single_line_title(name.trim(), 120)?;
    if clean.eq_ignore_ascii_case("New Agent") {
        return None;
    }
    Some(clean)
}

fn decode_cursor_meta(value: &str) -> Option<Value> {
    let trimmed = value.trim();
    if trimmed.starts_with('{') {
        return serde_json::from_str(trimmed).ok();
    }
    if trimmed.len() % 2 != 0 {
        return None;
    }
    let bytes: Option<Vec<u8>> = (0..trimmed.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(trimmed.get(i..i + 2)?, 16).ok())
        .collect();
    serde_json::from_slice(&bytes?).ok()
}

/// A stamp-keyed cache of title reads: a store is read again only when it changed.
#[derive(Debug, Default)]
pub struct StampCache<T: Clone> {
    entries: HashMap<(PathBuf, String), (FileStamp, T)>,
}

impl<T: Clone> StampCache<T> {
    /// The cached value for `(path, key)` when `path` is unchanged, else `read()` (cached).
    /// None when `path` does not exist.
    pub fn get_or_read(&mut self, path: &Path, key: &str, read: impl FnOnce() -> T) -> Option<T> {
        let stamp = FileStamp::of(path)?;
        let k = (path.to_path_buf(), key.to_string());
        if let Some((s, v)) = self.entries.get(&k) {
            if *s == stamp {
                return Some(v.clone());
            }
        }
        let value = read();
        if self.entries.len() >= 64 {
            self.entries.clear();
        }
        self.entries.insert(k, (stamp, value.clone()));
        Some(value)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use serde_json::json;

    pub(crate) fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "fugue-titles-{name}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn jsonl(values: &[Value]) -> String {
        values.iter().map(|v| format!("{v}\n")).collect()
    }

    #[test]
    fn claude_log_titles_prefer_custom_then_newest_ai_title_then_summary() {
        let dir = temp_dir("claude");
        let log = dir.join("s.jsonl");
        std::fs::write(
            &log,
            jsonl(&[
                json!({"type": "summary", "summary": "Old summary"}),
                json!({"type": "user", "message": {"content": "hi"}}),
                json!({"type": "ai-title", "aiTitle": "First AI title"}),
                json!({"type": "ai-title", "aiTitle": "Fix the\nflaky   tests"}),
            ]),
        )
        .unwrap();
        assert_eq!(
            claude_session_title(&log).as_deref(),
            Some("Fix the flaky tests")
        );

        let mut text = std::fs::read_to_string(&log).unwrap();
        text.push_str(&jsonl(&[
            json!({"type": "custom-title", "customTitle": "My rename"}),
            json!({"type": "ai-title", "aiTitle": "Later AI title"}),
        ]));
        std::fs::write(&log, text).unwrap();
        assert_eq!(claude_session_title(&log).as_deref(), Some("My rename"));

        std::fs::write(
            &log,
            jsonl(&[json!({"type": "summary", "summary": "Only a summary"})]),
        )
        .unwrap();
        assert_eq!(
            claude_session_title(&log).as_deref(),
            Some("Only a summary")
        );
        std::fs::write(&log, "").unwrap();
        assert_eq!(claude_session_title(&log), None);
    }

    #[test]
    fn claude_log_title_in_the_head_of_a_long_log() {
        let dir = temp_dir("claude-long");
        let log = dir.join("s.jsonl");
        let mut text = jsonl(&[json!({"type": "ai-title", "aiTitle": "Early title"})]);
        let filler = json!({"type": "assistant", "message": {"content": "x".repeat(1000)}});
        for _ in 0..100 {
            text.push_str(&format!("{filler}\n"));
        }
        std::fs::write(&log, text).unwrap();
        assert_eq!(claude_session_title(&log).as_deref(), Some("Early title"));
    }

    pub(crate) fn codex_db(dir: &Path, version: u32) -> PathBuf {
        std::fs::create_dir_all(dir).unwrap();
        let db = dir.join(format!("state_{version}.sqlite"));
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT,
             attached_thread_parent_id TEXT, thread_source TEXT, cwd TEXT, rollout_path TEXT, originator TEXT, source TEXT,
             created_at INTEGER, updated_at INTEGER, created_at_ms INTEGER, updated_at_ms INTEGER,
             archived INTEGER);",
        )
        .unwrap();
        db
    }

    #[test]
    fn codex_side_chats_are_found_by_the_thread_they_were_opened_from() {
        let db = codex_db(&temp_dir("codex-side"), 5);
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "INSERT INTO threads (id, attached_thread_parent_id, thread_source, rollout_path, updated_at_ms, archived) VALUES
             ('main', '', 'user', '/s/main.jsonl', 9, 0), ('old', 'main', 'tui_side_chat', '/s/old.jsonl', 1, 0),
             ('new', 'main', 'tui_side_chat', '/s/new.jsonl', 2, 0), ('gone', 'main', 'tui_side_chat', '/s/gone.jsonl', 3, 1),
             ('sub', 'main', 'subagent', '/s/sub.jsonl', 4, 0);",
        )
        .unwrap();
        let logs = |parent: &str| codex_side_chats(&db, parent).into_iter().map(|(id, log)| (id, log.display().to_string())).collect::<Vec<_>>();
        assert_eq!(logs("main"), [("new".to_string(), "/s/new.jsonl".to_string()), ("old".into(), "/s/old.jsonl".into())]);
        assert!(logs("new").is_empty());
    }

    #[test]
    fn codex_thread_titles_follow_parents_and_fall_back_to_the_first_message() {
        let dir = temp_dir("codex");
        std::fs::write(dir.join("state_3.sqlite"), "").unwrap();
        let db = codex_db(&dir, 5);
        assert_eq!(codex_state_db(&dir), Some(db.clone()));
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "INSERT INTO threads (id, name, title, first_user_message, attached_thread_parent_id) VALUES
             ('parent', '分析 build 脚本并配置默认模型', '', '', ''),
             ('child', '', 'child title', '', 'parent'),
             ('unnamed', '', '', '<context>\n Fix the login page', ''),
             ('blank', '', '', '', '');",
        )
        .unwrap();
        assert_eq!(
            codex_thread_title(&db, "child"),
            (true, Some("分析 build 脚本并配置默认模型".to_string()))
        );
        assert_eq!(
            codex_thread_title(&db, "unnamed"),
            (true, Some("Fix the login page".to_string()))
        );
        assert_eq!(codex_thread_title(&db, "blank"), (true, None));
        assert_eq!(codex_thread_title(&db, "missing"), (false, None));
    }

    #[test]
    fn codex_thread_titles_on_an_older_schema() {
        let dir = temp_dir("codex-old");
        let db = dir.join("state.sqlite");
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE threads (id TEXT, title TEXT, first_user_message TEXT, cwd TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER);
             INSERT INTO threads VALUES ('t1', 'Old title', '', '/w', '', 100, 200);",
        )
        .unwrap();
        assert_eq!(codex_state_db(&dir), Some(db.clone()));
        assert_eq!(
            codex_thread_title(&db, "t1"),
            (true, Some("Old title".to_string()))
        );
        let rows = codex_thread_rows(&db, &["t1".to_string()]);
        assert_eq!(rows["t1"].cwd, "/w");
        assert_eq!(rows["t1"].created_at, Some(100.0));
        assert_eq!(rows["t1"].updated_at, Some(200.0));
    }

    #[test]
    fn antigravity_titles_follow_the_parent_and_fall_back_to_the_preview() {
        let dir = temp_dir("agy");
        let conn = Connection::open(dir.join("conversation_summaries.db")).unwrap();
        conn.execute_batch(
            "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, preview TEXT, parent_conversation_id TEXT);
             INSERT INTO conversation_summaries VALUES
               ('root', 'Root title', '', ''),
               ('sub', '', 'sub preview', 'root'),
               ('p', '', '/clear\nPreview line', '');",
        )
        .unwrap();
        assert_eq!(
            antigravity_title(&dir, "sub").as_deref(),
            Some("Root title")
        );
        assert_eq!(
            antigravity_title(&dir, "p").as_deref(),
            Some("Preview line")
        );
        assert_eq!(antigravity_title(&dir, "none"), None);
    }

    #[test]
    fn cursor_chat_names_in_json_or_hex_and_new_agent_is_none() {
        let dir = temp_dir("cursor");
        let store = dir.join("store.db");
        let conn = Connection::open(&store).unwrap();
        conn.execute_batch("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);")
            .unwrap();
        let hex: String = br#"{"name":"Refactor parser","latestRootBlobId":"ab"}"#
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        conn.execute("INSERT INTO meta VALUES ('0', ?1)", [&hex])
            .unwrap();
        assert_eq!(
            cursor_chat_title(&store).as_deref(),
            Some("Refactor parser")
        );
        conn.execute("UPDATE meta SET value = ?1", [r#"{"name":"New Agent"}"#])
            .unwrap();
        assert_eq!(cursor_chat_title(&store), None);
    }

    #[test]
    fn stamp_cache_reads_again_only_after_a_change() {
        let dir = temp_dir("stamp");
        let file = dir.join("f.db");
        std::fs::write(&file, "a").unwrap();
        let mut cache = StampCache::<u32>::default();
        let mut reads = 0;
        for _ in 0..3 {
            cache.get_or_read(&file, "k", || {
                reads += 1;
                reads
            });
        }
        assert_eq!(reads, 1);
        std::fs::write(&file, "ab").unwrap();
        assert_eq!(cache.get_or_read(&file, "k", || 9), Some(9));
        assert_eq!(cache.get_or_read(&dir.join("missing"), "k", || 1), None);
    }
}
