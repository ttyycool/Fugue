//! Cursor's chat store as a to-do source: `~/.cursor/chats/<workspace>/<chat id>/store.db`, a
//! SQLite file whose `blobs` table holds the chat's messages (JSON `{role, content:[…]}`) among
//! content-addressed binary blobs. Its `TodoWrite` calls and results are folded (see `todos`).
//!
//! Cost rules: the store is opened only when it or its WAL changed since the last read (size and
//! modification time); only blobs that contain `TodoWrite` (or a todo list result) and were added
//! since the last read (by rowid) are fetched, at most [`MAX_ROWS_PER_READ`] per read; the
//! connection is read-only and closed after each read.

use crate::todos::{TodoFold, TodoSnapshot};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// At most this many matching blobs are read in one poll (the rest in the next ones).
pub const MAX_ROWS_PER_READ: usize = 2_000;
/// What a TodoWrite result (the whole list after the call) says before the list.
const RESULT_MARKER: &[u8] = b"contents of your todo list";

type FileSig = (u64, Option<SystemTime>);

fn sig(path: &Path) -> Option<FileSig> {
    std::fs::metadata(path)
        .ok()
        .map(|m| (m.len(), m.modified().ok()))
}

/// The to-do list of the Cursor chat whose store it reads.
#[derive(Debug, Default)]
pub struct CursorTodoStore {
    path: Option<PathBuf>,
    last_rowid: i64,
    sigs: Option<(Option<FileSig>, Option<FileSig>)>,
    fold: TodoFold,
    sent: Option<(String, u64)>,
    reads: u64,
}

impl CursorTodoStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    /// Store reads so far (for tests and diagnosis).
    pub fn reads(&self) -> u64 {
        self.reads
    }

    pub fn snapshot(&self) -> Option<&TodoSnapshot> {
        self.fold.snapshot()
    }

    /// Follows `store` (another chat starts a new list) and reads what was added if it changed.
    pub fn poll(&mut self, store: Option<PathBuf>) {
        if store != self.path {
            self.path = store;
            self.last_rowid = 0;
            self.sigs = None;
            self.fold.clear();
        }
        let Some(path) = self.path.clone() else {
            return;
        };
        let mut wal = path.clone().into_os_string();
        wal.push("-wal");
        // An empty WAL holds nothing: the same as none (a read-only open creates one).
        let now = (sig(&path), sig(Path::new(&wal)).filter(|(len, _)| *len > 0));
        if now.0.is_none() || self.sigs.as_ref() == Some(&now) {
            return;
        }
        if self.read_new(&path).is_ok() {
            self.sigs = Some(now);
        }
    }

    fn read_new(&mut self, path: &Path) -> rusqlite::Result<()> {
        use rusqlite::{Connection, OpenFlags};
        self.reads += 1;
        let conn = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        conn.busy_timeout(std::time::Duration::from_millis(100))?;
        let max: i64 =
            conn.query_row("SELECT IFNULL(MAX(rowid), 0) FROM blobs", [], |r| r.get(0))?;
        if max < self.last_rowid {
            // Rebuilt: read it again from the start.
            self.last_rowid = 0;
            self.fold.clear();
        }
        if self.last_rowid == 0 {
            // First read: the newest TodoWrite result lists the whole list, so only what follows
            // it matters (a search from the end that stops at the first match).
            let newest: Option<(i64, Vec<u8>)> = conn
                .query_row(
                    "SELECT rowid, data FROM blobs WHERE rowid <= ?1 AND instr(data, ?2) > 0 \
                     ORDER BY rowid DESC LIMIT 1",
                    rusqlite::params![max, RESULT_MARKER],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .ok();
            if let Some((rowid, data)) = newest {
                if let Ok(blob) = serde_json::from_slice::<Value>(&data) {
                    self.fold.feed_cursor(&blob);
                }
                self.last_rowid = rowid;
            }
        }
        let mut stmt = conn.prepare(
            "SELECT rowid, data FROM blobs WHERE rowid > ?1 AND rowid <= ?2 \
             AND (instr(data, ?3) > 0 OR instr(data, ?4) > 0) ORDER BY rowid LIMIT ?5",
        )?;
        let rows = stmt.query_map(
            rusqlite::params![
                self.last_rowid,
                max,
                &b"TodoWrite"[..],
                // A `CallDynamicTool` result does not name the tool, only lists the todos.
                RESULT_MARKER,
                MAX_ROWS_PER_READ as i64
            ],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, Vec<u8>>(1)?)),
        )?;
        let mut count = 0;
        let mut last = self.last_rowid;
        for row in rows {
            let (rowid, data) = row?;
            count += 1;
            last = rowid;
            if let Ok(blob) = serde_json::from_slice::<Value>(&data) {
                self.fold.feed_cursor(&blob);
            }
        }
        self.last_rowid = if count >= MAX_ROWS_PER_READ {
            last
        } else {
            max
        };
        if count >= MAX_ROWS_PER_READ {
            // More to read: read again next time whatever the files say.
            self.sigs = None;
            return Err(rusqlite::Error::QueryReturnedNoRows);
        }
        Ok(())
    }

    /// The list when it changed since the last call (or the chat did): `(session, list)`.
    pub fn todos_update(&mut self) -> Option<(String, Option<TodoSnapshot>)> {
        let session = self.path.as_ref()?.to_string_lossy().into_owned();
        let key = (session.clone(), self.fold.generation());
        if self.sent.as_ref() == Some(&key) {
            return None;
        }
        self.sent = Some(key);
        Some((session, self.fold.snapshot().cloned()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::TodoStatus;
    use rusqlite::Connection;
    use serde_json::json;

    fn temp_store(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "fugue-agents-cursor-{}-{}-{name}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("store.db");
        let conn = Connection::open(&path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode=WAL; CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); \
             CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);",
        )
        .unwrap();
        path
    }

    fn insert(path: &Path, id: &str, data: &[u8]) {
        let conn = Connection::open(path).unwrap();
        conn.execute(
            "INSERT INTO blobs (id, data) VALUES (?1, ?2)",
            rusqlite::params![id, data],
        )
        .unwrap();
    }

    fn call(id: &str, merge: bool, todos: Value) -> Vec<u8> {
        serde_json::to_vec(&json!({"role": "assistant", "content": [
            {"type": "tool-call", "toolCallId": id, "toolName": "TodoWrite",
             "args": {"merge": merge, "todos": todos}}]}))
        .unwrap()
    }

    #[test]
    fn reads_only_new_todo_blobs_and_only_when_the_store_changed() {
        let path = temp_store("a");
        // A binary (protobuf) blob that names the tool, and an unrelated message.
        insert(&path, "b0", b"\x0a\x91\x02J\tTodoWriteJ\tWebSearch");
        insert(
            &path,
            "m0",
            br#"{"role":"user","content":[{"type":"text","text":"hi"}]}"#,
        );
        insert(
            &path,
            "c1",
            &call(
                "t1",
                false,
                json!([{"id": "a", "content": "First", "status": "in_progress"},
                       {"id": "b", "content": "Second", "status": "pending"}]),
            ),
        );
        let mut store = CursorTodoStore::new();
        store.poll(Some(path.clone()));
        let snap = store.snapshot().unwrap();
        assert_eq!(snap.items.len(), 2);
        assert_eq!(store.reads(), 1);
        let (session, list) = store.todos_update().unwrap();
        assert_eq!(session, path.to_string_lossy());
        assert_eq!(list.unwrap().items[0].text, "First");
        assert!(store.todos_update().is_none(), "unchanged");

        store.poll(Some(path.clone()));
        assert_eq!(store.reads(), 1, "an unchanged store is not opened");

        insert(
            &path,
            "c2",
            &call("t2", true, json!([{"id": "a", "status": "completed"}])),
        );
        store.poll(Some(path.clone()));
        assert_eq!(store.reads(), 2);
        let snap = store.snapshot().unwrap();
        assert_eq!(snap.items[0].status, TodoStatus::Completed);
        assert_eq!(snap.items[0].text, "First", "merge keeps the content");
        assert!(store.todos_update().is_some());

        // Another chat: a new list.
        let other = temp_store("b");
        store.poll(Some(other.clone()));
        assert!(store.snapshot().is_none());
        assert_eq!(store.todos_update().unwrap().1, None);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
        let _ = std::fs::remove_dir_all(other.parent().unwrap());
    }
}
