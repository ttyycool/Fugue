//! The exit cache: a port of the app's `FeishuExitCacheStore`. The streaming sync keeps each
//! topic's last segment text (16 KB at most) in a small file per block, written a few seconds
//! after it changes, so when the agent exits after a server restart (and the in-memory card
//! payloads are gone) the last segment card can still be marked exited with its text, instead
//! of an empty card.
//!
//! Files: `<state>/feishu-exit-cache/<block>.txt` (the block id with `:` made `_`; directory 0700
//! on Unix). A write that a later delete or clear overtook is dropped (per-block generations).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use parking_lot::Mutex;
use tracing::warn;

/// `maxExitCacheBytes`.
pub const MAX_EXIT_CACHE_BYTES: usize = 16 * 1024;
/// The debounce of the writes (`flushInterval`).
pub const FLUSH_INTERVAL: Duration = Duration::from_secs(5);

/// `cappedText`: at most `max_bytes` UTF-8 bytes, cut at a character boundary.
pub fn capped_text(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

#[derive(Default)]
struct State {
    pending: HashMap<String, (String, u64)>,
    last_written: HashMap<String, String>,
    generations: HashMap<String, u64>,
    flush_scheduled: bool,
}

pub struct ExitCacheStore {
    dir: Option<PathBuf>,
    state: Mutex<State>,
    io: Mutex<()>,
}

impl ExitCacheStore {
    /// In `<state_dir>/feishu-exit-cache`; `None`: memory only (tests).
    pub fn new(state_dir: Option<&Path>) -> Self {
        Self { dir: state_dir.map(|d| d.join("feishu-exit-cache")), state: Mutex::new(State::default()), io: Mutex::new(()) }
    }

    pub fn directory(&self) -> Option<&Path> {
        self.dir.as_deref()
    }

    /// The file of `block_id`.
    pub fn file_path(&self, block_id: &str) -> Option<PathBuf> {
        let safe: String = block_id
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' { c } else { '_' })
            .collect();
        self.dir.as_ref().map(|d| d.join(format!("{safe}.txt")))
    }

    /// Records the block's latest text; true when a flush must be scheduled (the caller flushes
    /// after `FLUSH_INTERVAL`).
    pub fn record(&self, block_id: &str, text: &str) -> bool {
        let capped = capped_text(text, MAX_EXIT_CACHE_BYTES).to_string();
        let mut st = self.state.lock();
        if let Some((pending, _)) = st.pending.get(block_id) {
            if *pending == capped {
                return false;
            }
        } else if st.last_written.get(block_id) == Some(&capped) {
            return false;
        }
        let generation = st.generations.get(block_id).copied().unwrap_or(0).wrapping_add(1);
        st.generations.insert(block_id.to_string(), generation);
        st.pending.insert(block_id.to_string(), (capped, generation));
        if st.flush_scheduled {
            return false;
        }
        st.flush_scheduled = true;
        true
    }

    /// Writes the pending texts (an empty text removes the file).
    pub fn flush(&self) {
        let batch: Vec<(String, String, u64)> = {
            let mut st = self.state.lock();
            st.flush_scheduled = false;
            let drained: Vec<(String, (String, u64))> = st.pending.drain().collect();
            for (block, (text, _)) in &drained {
                st.last_written.insert(block.clone(), text.clone());
            }
            drained.into_iter().map(|(b, (t, g))| (b, t, g)).collect()
        };
        if batch.is_empty() || self.dir.is_none() {
            return;
        }
        let _io = self.io.lock();
        let mut made_dir = false;
        for (block, text, generation) in batch {
            if self.state.lock().generations.get(&block) != Some(&generation) {
                continue;
            }
            let Some(path) = self.file_path(&block) else { continue };
            if text.is_empty() {
                let _ = std::fs::remove_file(&path);
                continue;
            }
            if !made_dir {
                if let Some(dir) = &self.dir {
                    let _ = std::fs::create_dir_all(dir);
                    #[cfg(unix)]
                    {
                        use std::os::unix::fs::PermissionsExt;
                        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
                    }
                }
                made_dir = true;
            }
            if let Err(err) = fugue_conversations::private_file::write_private_file(&path, text.as_bytes()) {
                warn!(block, error = %err, "failed to write the Feishu exit cache");
            }
        }
    }

    /// The block's text: in memory, else its file.
    pub fn read(&self, block_id: &str) -> Option<String> {
        {
            let st = self.state.lock();
            if let Some((text, _)) = st.pending.get(block_id) {
                return (!text.is_empty()).then(|| text.clone());
            }
            if let Some(text) = st.last_written.get(block_id) {
                return (!text.is_empty()).then(|| text.clone());
            }
        }
        self.read_file(block_id)
    }

    fn read_file(&self, block_id: &str) -> Option<String> {
        let path = self.file_path(block_id)?;
        let _io = self.io.lock();
        std::fs::read_to_string(path).ok().filter(|t| !t.is_empty())
    }

    /// `takeAndDelete`: the block's text (from disk only with `need_read`), and the file gone;
    /// an in-flight write cannot bring it back.
    pub fn take_and_delete(&self, block_id: &str, need_read: bool) -> Option<String> {
        let (pending, last) = {
            let mut st = self.state.lock();
            let p = st.pending.remove(block_id).map(|(t, _)| t);
            let l = st.last_written.remove(block_id);
            let g = st.generations.get(block_id).copied().unwrap_or(0).wrapping_add(1);
            st.generations.insert(block_id.to_string(), g);
            if st.pending.is_empty() {
                st.flush_scheduled = false;
            }
            (p, l)
        };
        let disk = match self.file_path(block_id) {
            Some(path) => {
                let _io = self.io.lock();
                let read = (need_read && pending.is_none() && last.is_none())
                    .then(|| std::fs::read_to_string(&path).ok())
                    .flatten()
                    .filter(|t| !t.is_empty());
                let _ = std::fs::remove_file(&path);
                read
            }
            None => None,
        };
        if let Some(p) = pending {
            return (!p.is_empty()).then_some(p);
        }
        if let Some(l) = last {
            return (!l.is_empty()).then_some(l);
        }
        disk
    }

    /// The app's exit cache, once: `{block_id: text}` written as the server's files.
    pub fn import(&self, entries: &HashMap<String, String>) -> usize {
        let mut count = 0;
        for (block, text) in entries {
            if block.trim().is_empty() || text.is_empty() || self.read(block).is_some() {
                continue;
            }
            self.record(block, text);
            count += 1;
        }
        self.flush();
        count
    }
}

impl crate::FeishuService {
    /// `recordExitCacheText`: the block's last segment text, written `FLUSH_INTERVAL` later.
    pub(crate) fn record_exit_cache(&self, block_id: &str, text: &str) {
        if !self.exit_cache.record(block_id, text) {
            return;
        }
        let store = std::sync::Arc::clone(&self.exit_cache);
        match tokio::runtime::Handle::try_current() {
            Ok(handle) => {
                handle.spawn(async move {
                    tokio::time::sleep(FLUSH_INTERVAL).await;
                    store.flush();
                });
            }
            Err(_) => store.flush(),
        }
    }

    /// `feishu.exit_cache.import {entries: {block_id: text}}`: the app's exit cache, for the
    /// topics it handed over (only blocks the server has no text for).
    pub fn exit_cache_import(&self, params: &serde_json::Value) -> anyhow::Result<serde_json::Value> {
        let entries: HashMap<String, String> = params
            .get("entries")
            .and_then(serde_json::Value::as_object)
            .map(|m| m.iter().filter_map(|(k, v)| v.as_str().map(|t| (k.clone(), t.to_string()))).collect())
            .unwrap_or_default();
        Ok(serde_json::json!({ "imported": self.exit_cache.import(&entries) }))
    }
}

/// The feature string: the server keeps the exit cache (`feishu.exit_cache.import`).
pub const FEATURE: &str = "feishu_exit_cache.v1";

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (ExitCacheStore, PathBuf) {
        let dir = std::env::temp_dir().join(format!("fugue-exit-cache-{}", uuid::Uuid::new_v4().simple()));
        (ExitCacheStore::new(Some(&dir)), dir)
    }

    #[test]
    fn texts_are_capped_at_a_character_boundary() {
        let text = "好".repeat(6000);
        let capped = capped_text(&text, MAX_EXIT_CACHE_BYTES);
        assert!(capped.len() <= MAX_EXIT_CACHE_BYTES && capped.len() > MAX_EXIT_CACHE_BYTES - 3);
        assert_eq!(capped_text("abc", 16), "abc");
    }

    #[test]
    fn a_recorded_text_is_written_once_flushed_and_read_back_after_a_restart() {
        let (s, dir) = store();
        assert!(s.record("block:A", "turn one"), "the first write schedules a flush");
        assert!(!s.record("block:A", "turn two"), "one flush is enough");
        assert_eq!(s.read("block:A").as_deref(), Some("turn two"));
        let path = s.file_path("block:A").unwrap();
        assert!(!path.exists(), "nothing on disk before the flush");
        s.flush();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "turn two");
        assert_eq!(path.file_name().unwrap(), "block_A.txt");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
            assert_eq!(std::fs::metadata(&dir.join("feishu-exit-cache")).unwrap().permissions().mode() & 0o777, 0o700);
        }
        assert!(!s.record("block:A", "turn two"), "an unchanged text is not written again");
        let reopened = ExitCacheStore::new(Some(&dir));
        assert_eq!(reopened.read("block:A").as_deref(), Some("turn two"));
        assert_eq!(reopened.take_and_delete("block:A", true).as_deref(), Some("turn two"));
        assert!(!path.exists());
        assert_eq!(reopened.take_and_delete("block:A", true), None);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_delete_overtakes_a_pending_write_and_empty_text_removes_the_file() {
        let (s, dir) = store();
        s.record("block:B", "text");
        assert_eq!(s.take_and_delete("block:B", false).as_deref(), Some("text"));
        s.flush();
        assert!(!s.file_path("block:B").unwrap().exists(), "the dropped write never lands");
        s.record("block:C", "x");
        s.flush();
        s.record("block:C", "");
        s.flush();
        assert!(!s.file_path("block:C").unwrap().exists());
        assert_eq!(s.read("block:C"), None);
        let imported = s.import(&HashMap::from([("block:D".to_string(), "from the app".to_string()), ("block:E".to_string(), String::new())]));
        assert_eq!(imported, 1);
        assert_eq!(ExitCacheStore::new(Some(&dir)).read("block:D").as_deref(), Some("from the app"));
        let _ = std::fs::remove_dir_all(dir);
    }
}
