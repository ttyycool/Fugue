//! Which conversation to show when Agents opens or a row disappears.
//! Only explicit navigation writes the preference. A fallback while a host
//! is reconnecting must not displace the user's last choice.
use super::*;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, PartialEq, Eq, Debug, serde::Serialize, serde::Deserialize)]
struct Thread {
    key: Key,
    session: Uuid,
    tab: Uuid,
    split: bool,
}
impl Thread {
    fn from_row(row: &Row) -> Self {
        Self {
            key: row.key,
            session: row.session,
            tab: row.tab,
            split: row.split.is_some(),
        }
    }
    fn find(self, threads: impl Iterator<Item = Self>) -> Option<Key> {
        // A moved tab keeps its pane ID. A replacement of the terminal in
        // a single-agent tab keeps the tab ID. Never substitute a sibling
        // for a missing split or a matching ID on a different host.
        threads
            .filter(|t| {
                t.key.host == self.key.host
                    && (t.key.pane == self.key.pane || (!self.split && t.tab == self.tab))
            })
            .min_by_key(|t| (t.key.pane != self.key.pane, t.session != self.session))
            .map(|t| t.key)
    }
}
fn file() -> PathBuf {
    FuguePreferences::config_path().with_file_name("agents-selection.json")
}
fn read(path: &Path) -> Option<Thread> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}
fn write(path: &Path, thread: Thread) -> std::io::Result<()> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(dir)?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer(&mut temp, &thread)?;
    temp.persist(path).map_err(|e| e.error)?;
    Ok(())
}

#[derive(Default)]
pub(super) struct Memory {
    saved: Option<Thread>,
    opening: Option<Instant>,
    pub(super) reveal: bool,
}
impl Memory {
    pub(super) fn load() -> Self {
        let saved = read(&file());
        Self {
            saved,
            opening: saved.map(|_| Instant::now()),
            reveal: false,
        }
    }
    fn choose(&mut self, thread: Option<Thread>, path: &Path) {
        self.opening = None;
        self.reveal = false;
        let Some(thread) = thread.filter(|t| Some(*t) != self.saved) else {
            return;
        };
        match write(path, thread) {
            Ok(()) => self.saved = Some(thread),
            Err(e) => tracing::warn!("Could not save the Agents selection: {e}"),
        }
    }
    pub(super) fn waiting(&self) -> bool {
        self.opening.is_some()
    }
}

// Select the session before its active tab. Another session's active tab
// must not win just because the old session's active tab is a hidden shell.
fn fallback(
    threads: impl Iterator<Item = Thread> + Clone,
    previous: Option<Thread>,
    preferred: Option<Uuid>,
    active: impl FnOnce(Thread) -> Option<Uuid>,
) -> Option<Key> {
    let first = threads.clone().min_by_key(|t| {
        (
            t.key.host != preferred,
            !previous.is_some_and(|p| p.key.host == t.key.host && p.session == t.session),
        )
    })?;
    let tab = active(first);
    Some(
        threads
            .filter(|t| t.key.host == first.key.host && t.session == first.session)
            .find(|t| Some(t.tab) == tab)
            .unwrap_or(first)
            .key,
    )
}

impl Agents {
    pub(super) fn select(&mut self, key: Option<Key>, cx: &mut Context<Self>) {
        self.requested_thread = None;
        let thread = self
            .rows
            .iter()
            .find(|r| Some(r.key) == key && !self.pending.contains(r.key))
            .map(Thread::from_row);
        self.memory.choose(thread, &file());
        self.apply_selection(key, cx);
    }

    pub(super) fn next_selection(&mut self, next: &[Row], cx: &App) -> Option<Key> {
        let live = next
            .iter()
            .filter(|r| !self.pending.contains(r.key))
            .map(Thread::from_row);
        if let (Some(start), Some(saved)) = (self.memory.opening, self.memory.saved) {
            if let Some(key) = saved.find(live.clone()) {
                self.memory.opening = None;
                self.memory.reveal = true;
                return Some(key);
            }
            // Let the initial listing arrive without briefly showing (and
            // marking read) an unrelated conversation. A click cancels this.
            if start.elapsed() < Duration::from_secs(3)
                && (next.is_empty() || self.side.waiting_for(saved.key.host))
            {
                return None;
            }
            self.memory.opening = None;
        }
        if let Some(key) = self
            .selection
            .filter(|key| next.iter().any(|r| r.key == *key))
        {
            return Some(key);
        }
        let prior = self.current().map(Thread::from_row);
        let previous_host = prior
            .map(|p| p.key.host)
            .or_else(|| self.selection.map(|k| k.host));
        let preferred = previous_host
            .filter(|id| live.clone().any(|t| t.key.host == *id))
            .unwrap_or_else(|| self.side.first_live_host(next));
        fallback(live, prior, preferred, |first| {
            let row = next.iter().find(|r| r.key == first.key)?;
            let owner = row.window.read(cx).ok()?;
            owner
                .sessions
                .iter()
                .find(|s| s.id == first.session && s.remote_host_id == first.key.host)
                .map(|s| s.selected_tab)
        })
        .or_else(|| next.first().map(|r| r.key))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn thread() -> Thread {
        Thread {
            key: Key {
                host: None,
                pane: Uuid::new_v4(),
            },
            session: Uuid::new_v4(),
            tab: Uuid::new_v4(),
            split: false,
        }
    }
    #[test]
    fn remembers_the_exact_split_even_after_a_move() {
        let saved = Thread {
            split: true,
            ..thread()
        };
        let sibling = Thread {
            key: thread().key,
            ..saved
        };
        let moved = Thread {
            session: Uuid::new_v4(),
            ..saved
        };
        let peer = Thread {
            key: Key {
                host: Some(Uuid::new_v4()),
                ..saved.key
            },
            ..saved
        };
        assert_eq!(saved.find([peer, sibling].into_iter()), None);
        assert_eq!(
            saved.find([peer, sibling, moved].into_iter()),
            Some(saved.key)
        );
        let whole = Thread {
            split: false,
            ..saved
        };
        assert_eq!(whole.find([sibling, moved].into_iter()), Some(moved.key));
        assert_eq!(whole.find([sibling].into_iter()), Some(sibling.key));
    }
    #[test]
    fn session_then_active_tab_then_first_visible() {
        let previous = thread();
        let other = thread();
        let first = Thread {
            session: previous.session,
            ..thread()
        };
        let active = Thread {
            session: previous.session,
            ..thread()
        };
        let rows = [other, first, active];
        assert_eq!(
            fallback(rows.into_iter(), Some(previous), None, |_| Some(active.tab)),
            Some(active.key)
        );
        assert_eq!(
            fallback(rows.into_iter(), Some(previous), None, |_| Some(other.tab)),
            Some(first.key)
        );
        assert_eq!(
            fallback([other].into_iter(), Some(previous), None, |_| None),
            Some(other.key)
        );
    }
    #[test]
    fn host_scopes_session_and_active_window() {
        let local = thread();
        let remote = Thread {
            key: Key {
                host: Some(Uuid::new_v4()),
                ..local.key
            },
            ..local
        };
        assert_eq!(
            fallback(
                [local, remote].into_iter(),
                Some(remote),
                remote.key.host,
                |_| Some(local.tab)
            ),
            Some(remote.key)
        );
    }
    #[test]
    fn an_explicit_draft_cancels_restore_without_overwriting_the_last_live_tab() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("selection.json");
        std::fs::write(&file, b"{broken").unwrap();
        assert!(read(&file).is_none());
        let one = thread();
        let two = thread();
        let mut memory = Memory::default();
        memory.choose(Some(one), &file);
        assert_eq!(read(&file), Some(one));
        memory.opening = Some(Instant::now());
        memory.choose(None, &file);
        assert!(!memory.waiting());
        assert_eq!(read(&file), Some(one));
        memory.choose(Some(two), &file);
        assert_eq!(read(&file), Some(two));
    }
}
