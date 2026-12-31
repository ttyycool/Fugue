//! The title of the conversation an agent runs in a terminal (`agent_title`, contract C1), as
//! Fugue's tab shows it. Ported from the Fugue Terminal's Swift resolvers
//! (`TerminalAgentTitleCoordinator`, `AgentTitleNormalizer`, `CodexTitleResolver`,
//! `AntigravityTitleResolver`, the Claude and Cursor adapters) so every client gets the same title
//! from the server:
//!
//! - Claude Code: its terminal title without the dingbat; else the session log's title
//!   (`custom-title` > `ai-title` > `summary`).
//! - Codex / TRAE: the thread's name in `state_<N>.sqlite`, the thread found by the id in the
//!   title, the lock its process holds, or by correlating it with a shared `codex app-server`
//!   ([`codex`]); else the name in its terminal title. A correlated thread must start with the id
//!   the title shows (Fugue 22cc2a6).
//! - Antigravity: its own terminal title when it names the conversation; else the summary of the
//!   conversation whose `presence/<id>.lock` it holds.
//! - Cursor: the chat's name in the `store.db` it holds open.
//!
//! A title that only names the agent (`Claude Code`, `Codex`) is none: clients show the agent's
//! name then. [`TitleResolver`] caches what it located per block (12 s, 2 s for a miss) and every
//! store read by the store's stamp, so calling it on each refresh costs a few `stat`s.

pub mod codex;
pub mod normalize;
pub mod stores;

use normalize::*;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use stores::StampCache;

/// What a title lookup reads about processes. The server implements it with `fugue-pty` (macOS and
/// Linux read open files and start times; Windows reports none, and titles then come from the
/// terminal title and the agents' stores only); tests with fixtures.
pub trait ProcessProbe {
    /// Paths `pid`, then the members of process group `group`, hold open; newest first per process.
    fn open_paths(&self, pid: i32, group: i32) -> Vec<String>;
    /// Paths one process holds open, newest first.
    fn open_paths_of(&self, pid: i32) -> Vec<String>;
    /// The working directory and start time (seconds since the Unix epoch) of `pid`, else of a
    /// member of `group`.
    fn cwd_and_start_time(&self, pid: i32, group: i32) -> (Option<String>, Option<f64>);
    /// A process's argv.
    fn argv(&self, pid: i32) -> Vec<String>;
    fn is_alive(&self, pid: i32) -> bool;
}

/// Where the agents keep their records.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TitleDirs {
    /// The user's home (`~`).
    pub home: Option<PathBuf>,
    /// `$CODEX_HOME` or `~/.codex`.
    pub codex: Option<PathBuf>,
    /// `$TRAECLI_HOME`, `$TRAE_HOME/cli` or `~/.trae/cli`.
    pub traex: Option<PathBuf>,
    /// `~/.gemini/antigravity-cli`.
    pub agy: Option<PathBuf>,
}

impl TitleDirs {
    /// From the environment: `HOME` (`USERPROFILE` on Windows), `CODEX_HOME`, `TRAECLI_HOME`,
    /// `TRAE_HOME`. `FUGUE_AGENT_HOME` replaces the home (tests, diagnosis), as for Claude Code's log.
    pub fn from_env(env: impl Fn(&str) -> Option<OsString>) -> Self {
        let set = |name: &str| env(name).filter(|v| !v.is_empty()).map(PathBuf::from);
        let home = set("FUGUE_AGENT_HOME")
            .or_else(|| set("HOME"))
            .or_else(|| set("USERPROFILE"));
        let codex = set("CODEX_HOME").or_else(|| home.as_ref().map(|h| h.join(".codex")));
        let traex = set("TRAECLI_HOME")
            .or_else(|| set("TRAE_HOME").map(|h| h.join("cli")))
            .or_else(|| home.as_ref().map(|h| h.join(".trae").join("cli")));
        let agy = home
            .as_ref()
            .map(|h| h.join(".gemini").join("antigravity-cli"));
        Self {
            home,
            codex,
            traex,
            agy,
        }
    }
}

/// What the server knows about a block when it resolves its title.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TitleInput {
    /// The canonical agent id (`claude`, `codex`, …).
    pub agent: String,
    /// The title the agent set (OSC 0/2) while in front; empty when it set none.
    pub osc_title: String,
    pub cwd: String,
    /// The foreground process and its group.
    pub pid: i32,
    pub group: i32,
    /// Claude Code's session log, when the server follows it.
    pub claude_log: Option<PathBuf>,
}

/// The fallback name a Codex-family title resolves to when it names no conversation.
fn codex_fallback(agent: &str) -> &'static str {
    if agent == "traex" {
        "TRAE"
    } else {
        "Codex"
    }
}

/// A located session, cached per (agent, pid, group).
#[derive(Debug, Clone)]
struct Located {
    key: (String, i32, i32, PathBuf),
    at_ms: i64,
    session: Option<Session>,
}

#[derive(Debug, Clone, PartialEq)]
enum Session {
    Codex(codex::CodexThread),
    Agy {
        conversation_id: String,
        dir: Option<PathBuf>,
    },
    Cursor(PathBuf),
}

/// How long a located session is trusted before the open files are scanned again.
pub const LOCATE_TTL_MS: i64 = 12_000;
/// How long a miss is trusted (a new agent opens its lock a moment after it starts).
pub const LOCATE_MISS_TTL_MS: i64 = 2_000;

/// One block's title lookups, with their caches.
#[derive(Debug, Default)]
pub struct TitleResolver {
    located: Option<Located>,
    codex_titles: StampCache<(bool, Option<String>)>,
    titles: StampCache<Option<String>>,
    scans: u64,
    resume_id: Option<String>,
}

impl TitleResolver {
    pub fn new() -> Self {
        Self::default()
    }

    /// How many open-file scans this resolver ran (tests, cost checks).
    pub fn scans(&self) -> u64 {
        self.scans
    }

    /// Identity from the most recent lookup, even for an unnamed conversation.
    pub fn resume_id(&self) -> Option<&str> {
        self.resume_id.as_deref()
    }

    /// The conversation title for `input`, or None when it names only the agent or is unknown.
    pub fn resolve(
        &mut self,
        input: &TitleInput,
        dirs: &TitleDirs,
        probe: &dyn ProcessProbe,
        now_ms: i64,
    ) -> Option<String> {
        self.resume_id = None;
        let agent = input.agent.as_str();
        let title = match agent {
            "claude" => self.claude(input),
            "codex" | "traex" => self.codex(input, dirs, probe, now_ms),
            "agy" => self.agy(input, dirs, probe, now_ms),
            "cursor" => self.cursor(input, dirs, probe, now_ms),
            _ => None,
        }?;
        let title = title.trim().to_string();
        (!is_generic_agent_title(&title, agent)).then_some(title)
    }

    fn claude(&mut self, input: &TitleInput) -> Option<String> {
        self.resume_id = input.claude_log.as_deref()
            .and_then(Path::file_stem).and_then(|s| s.to_str()).map(str::to_owned);
        if !input.osc_title.trim().is_empty() {
            let clean = sanitized_claude_title(&input.osc_title);
            if !is_generic_agent_title(&clean, "claude") {
                return Some(clean);
            }
        }
        let log = input.claude_log.as_deref()?;
        self.titles
            .get_or_read(log, "claude", || stores::claude_session_title(log))
            .flatten()
    }

    fn locate(
        &mut self,
        input: &TitleInput,
        default_dir: &Path,
        probe: &dyn ProcessProbe,
        now_ms: i64,
    ) -> Option<Session> {
        let key = (
            input.agent.clone(),
            input.pid,
            input.group,
            default_dir.to_path_buf(),
        );
        if let Some(l) = &self.located {
            let ttl = if l.session.is_some() {
                LOCATE_TTL_MS
            } else {
                LOCATE_MISS_TTL_MS
            };
            if l.key == key && now_ms - l.at_ms < ttl {
                return l.session.clone();
            }
        }
        self.scans += 1;
        let session = match input.agent.as_str() {
            "codex" | "traex" => {
                codex::locate_thread(probe, input.pid, input.group, default_dir).map(Session::Codex)
            }
            "agy" => probe
                .open_paths(input.pid, input.group)
                .iter()
                .find_map(|p| match_antigravity_presence(p))
                .map(|(conversation_id, dir)| Session::Agy {
                    conversation_id,
                    dir,
                }),
            "cursor" => probe
                .open_paths(input.pid, input.group)
                .iter()
                .find_map(|p| match_cursor_chat_store(p))
                .map(Session::Cursor),
            _ => None,
        };
        self.located = Some(Located {
            key,
            at_ms: now_ms,
            session: session.clone(),
        });
        session
    }

    fn codex(
        &mut self,
        input: &TitleInput,
        dirs: &TitleDirs,
        probe: &dyn ProcessProbe,
        now_ms: i64,
    ) -> Option<String> {
        let fallback = codex_fallback(&input.agent);
        let default_dir = if input.agent == "traex" {
            dirs.traex.clone()
        } else {
            dirs.codex.clone()
        }?;
        let home = dirs
            .home
            .as_ref()
            .map(|h| h.to_string_lossy().into_owned())
            .unwrap_or_default();
        let osc = input.osc_title.as_str();
        let sanitized = || {
            if osc.is_empty() {
                fallback.to_string()
            } else {
                sanitized_codex_osc_title(osc, &input.cwd, &home, fallback)
            }
        };

        let thread = if let Some(id) = extract_uuid36(osc) {
            Some(codex::CodexThread {
                thread_id: id,
                data_dir: None,
            })
        } else if input.pid > 0 || input.group > 0 {
            match self.locate(input, &default_dir, probe, now_ms) {
                Some(Session::Codex(t)) if codex_title_admits_thread(&t.thread_id, osc) => Some(t),
                Some(_) => {
                    // Another tab's thread: look again as soon as after a miss, so this tab's own
                    // thread is found once Codex stores it.
                    if let Some(l) = self.located.as_mut() {
                        l.session = None;
                    }
                    None
                }
                None => None,
            }
        } else {
            None
        };
        if let Some(thread) = thread.filter(|t| !t.thread_id.is_empty()) {
            let dir = thread.data_dir.clone().unwrap_or(default_dir);
            if let Some(db) = stores::codex_state_db(&dir) {
                let id = thread.thread_id.clone();
                let (found, title) = self
                    .codex_titles
                    .get_or_read(&db, &id, || stores::codex_thread_title(&db, &id))
                    .unwrap_or((false, None));
                if found {
                    self.resume_id = Some(id);
                }
                if let Some(title) = title.filter(|t| !t.is_empty()) {
                    return Some(title);
                }
                if found {
                    return Some(sanitized());
                }
            }
        }
        Some(sanitized())
    }

    fn agy(
        &mut self,
        input: &TitleInput,
        dirs: &TitleDirs,
        probe: &dyn ProcessProbe,
        now_ms: i64,
    ) -> Option<String> {
        if !is_generic_antigravity_title(&input.osc_title) {
            return Some(input.osc_title.clone());
        }
        let default_dir = dirs.agy.clone()?;
        let Session::Agy {
            conversation_id,
            dir,
        } = self.locate(input, &default_dir, probe, now_ms)?
        else {
            return None;
        };
        let dir = dir.unwrap_or(default_dir);
        self.resume_id = Some(conversation_id.clone());
        let db = dir.join("conversation_summaries.db");
        self.titles
            .get_or_read(&db, &conversation_id, || {
                stores::antigravity_title(&dir, &conversation_id)
            })
            .flatten()
    }

    fn cursor(
        &mut self,
        input: &TitleInput,
        dirs: &TitleDirs,
        probe: &dyn ProcessProbe,
        now_ms: i64,
    ) -> Option<String> {
        let key_dir = dirs.home.clone().unwrap_or_default();
        let Session::Cursor(store) = self.locate(input, &key_dir, probe, now_ms)? else {
            return None;
        };
        self.resume_id = store.parent().and_then(Path::file_name)
            .and_then(|s| s.to_str()).map(str::to_owned);
        self.titles
            .get_or_read(&store, "cursor", || stores::cursor_chat_title(&store))
            .flatten()
    }
}

/// An Antigravity presence lock (`…/antigravity-cli/presence/<id>.lock`, or any `presence/<uuid>.lock`):
/// the conversation it runs and its data directory. Its `conversations/<id>.db` files are not
/// matched: `agy` opens many old ones while it lists conversations.
pub fn match_antigravity_presence(raw: &str) -> Option<(String, Option<PathBuf>)> {
    let path = raw.replace('\\', "/");
    let pos = path.find("/presence/")?;
    let rest = &path[pos + "/presence/".len()..];
    let id = rest.strip_suffix(".lock")?;
    if id.is_empty() || id.contains('/') {
        return None;
    }
    if !path.contains("/antigravity-cli/presence/") && !is_uuid36(id) {
        return None;
    }
    let dir = (pos > 0).then(|| PathBuf::from(&raw[..pos]));
    Some((id.to_string(), dir))
}

/// A Cursor chat store (`…/chats/<32 lowercase hex>/<uuid>/store.db`, its `-wal` or `-shm`), as
/// the store's own path.
pub fn match_cursor_chat_store(raw: &str) -> Option<PathBuf> {
    let path = raw.replace('\\', "/");
    let pos = path.find("/chats/")?;
    let after = &path[pos + "/chats/".len()..];
    let bytes = after.as_bytes();
    if bytes.len() < 32 + 1 + 36 + 9 {
        return None;
    }
    if !bytes[..32]
        .iter()
        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
    {
        return None;
    }
    if bytes[32] != b'/' || !is_uuid36(&after[33..69]) {
        return None;
    }
    let tail = &after[69..];
    if !matches!(tail, "/store.db" | "/store.db-wal" | "/store.db-shm") {
        return None;
    }
    Some(PathBuf::from(format!(
        "{}{}/store.db",
        &raw[..pos + "/chats/".len()],
        &after[..69]
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::Connection;
    use std::collections::HashMap;

    /// A process table in a test.
    #[derive(Default)]
    struct FakeProbe {
        open: HashMap<i32, Vec<String>>,
        group_members: HashMap<i32, Vec<i32>>,
        cwd: HashMap<i32, String>,
        start: HashMap<i32, f64>,
        argv: HashMap<i32, Vec<String>>,
        alive: Vec<i32>,
    }

    impl ProcessProbe for FakeProbe {
        fn open_paths(&self, pid: i32, group: i32) -> Vec<String> {
            let mut out = self.open_paths_of(pid);
            for m in self.group_members.get(&group).cloned().unwrap_or_default() {
                if m != pid {
                    out.extend(self.open_paths_of(m));
                }
            }
            out
        }
        fn open_paths_of(&self, pid: i32) -> Vec<String> {
            self.open.get(&pid).cloned().unwrap_or_default()
        }
        fn cwd_and_start_time(&self, pid: i32, _group: i32) -> (Option<String>, Option<f64>) {
            (self.cwd.get(&pid).cloned(), self.start.get(&pid).copied())
        }
        fn argv(&self, pid: i32) -> Vec<String> {
            self.argv.get(&pid).cloned().unwrap_or_default()
        }
        fn is_alive(&self, pid: i32) -> bool {
            self.alive.contains(&pid)
        }
    }

    fn dirs(root: &Path) -> TitleDirs {
        TitleDirs {
            home: Some(root.to_path_buf()),
            codex: Some(root.join(".codex")),
            traex: Some(root.join(".trae/cli")),
            agy: Some(root.join(".gemini/antigravity-cli")),
        }
    }

    fn input(agent: &str, osc: &str, cwd: &str, pid: i32) -> TitleInput {
        TitleInput {
            agent: agent.into(),
            osc_title: osc.into(),
            cwd: cwd.into(),
            pid,
            group: pid,
            claude_log: None,
        }
    }

    #[test]
    fn a_thread_codex_has_open_in_its_background_process() {
        let root = stores::tests::temp_dir("held-codex");
        let codex = root.join(".codex");
        std::fs::create_dir_all(codex.join("app-server-daemon")).unwrap();
        let pid_file = codex.join("app-server-daemon/daemon.pid");
        let locked = "01a25e98-f090-7c9c-bb16-d264e1234567";
        let read_only = "01a25e98-f090-7c9c-bb16-d264e1234568";
        let at = codex.to_string_lossy().into_owned();
        let mut probe = FakeProbe::default();
        probe.alive.push(900);
        probe.start.insert(900, 1000.0);
        probe.open.insert(
            900,
            vec![
                format!("{at}/thread-writer-locks/{locked}.lock"),
                format!("{at}/sessions/2026/12/10/rollout-2026-12-10T10-00-00-{read_only}.jsonl"),
            ],
        );
        let holds = |probe: &FakeProbe, id: &str| codex::daemon_holds_thread(probe, &codex, id);

        // No background process has ever run here.
        assert!(!holds(&probe, locked));
        std::fs::write(&pid_file, r#"{"pid": 900, "processIdentity": {"startSeconds": 1001}}"#).unwrap();
        assert!(holds(&probe, locked));
        assert!(holds(&probe, &locked.to_uppercase()));
        // Only the lock keeps another Codex out.
        assert!(!holds(&probe, read_only));
        assert!(!holds(&probe, "01a25e98-f090-7c9c-bb16-d264e1234569"));
        // Another program has its pid by now, or it is gone.
        std::fs::write(&pid_file, r#"{"pid": 900, "processIdentity": {"startSeconds": 5000}}"#).unwrap();
        assert!(!holds(&probe, locked));
        std::fs::write(&pid_file, r#"{"pid": 901}"#).unwrap();
        assert!(!holds(&probe, locked));
    }

    #[test]
    fn dirs_from_the_environment() {
        let env = |vars: &'static [(&'static str, &'static str)]| {
            move |k: &str| {
                vars.iter()
                    .find(|(n, _)| *n == k)
                    .map(|(_, v)| OsString::from(*v))
            }
        };
        let d = TitleDirs::from_env(env(&[("HOME", "/h")]));
        assert_eq!(d.codex, Some(PathBuf::from("/h/.codex")));
        assert_eq!(d.traex, Some(PathBuf::from("/h/.trae/cli")));
        assert_eq!(d.agy, Some(PathBuf::from("/h/.gemini/antigravity-cli")));
        let d = TitleDirs::from_env(env(&[
            ("USERPROFILE", r"C:\Users\u"),
            ("CODEX_HOME", "/c"),
            ("TRAE_HOME", "/t"),
        ]));
        assert_eq!(d.home, Some(PathBuf::from(r"C:\Users\u")));
        assert_eq!(d.codex, Some(PathBuf::from("/c")));
        assert_eq!(d.traex, Some(PathBuf::from("/t/cli")));
        assert_eq!(TitleDirs::from_env(|_| None), TitleDirs::default());
    }

    #[test]
    fn claude_titles_from_the_terminal_title_then_the_session_log() {
        let root = stores::tests::temp_dir("res-claude");
        let probe = FakeProbe::default();
        let mut r = TitleResolver::new();
        let mut i = input("claude", "✳ Fix the flaky tests", "/w", 10);
        assert_eq!(
            r.resolve(&i, &dirs(&root), &probe, 0).as_deref(),
            Some("Fix the flaky tests")
        );
        i.osc_title = "✳ Claude Code".into();
        assert_eq!(
            r.resolve(&i, &dirs(&root), &probe, 0),
            None,
            "only the product name"
        );
        let log = root.join("s.jsonl");
        std::fs::write(
            &log,
            "{\"type\":\"ai-title\",\"aiTitle\":\"Port titles\"}\n",
        )
        .unwrap();
        i.claude_log = Some(log);
        assert_eq!(
            r.resolve(&i, &dirs(&root), &probe, 0).as_deref(),
            Some("Port titles")
        );
    }

    fn insert_thread(db: &Path, id: &str, name: &str, cwd: &str, created_s: f64, updated_s: f64) {
        let conn = Connection::open(db).unwrap();
        conn.execute(
            "INSERT INTO threads (id, name, title, first_user_message, attached_thread_parent_id, cwd, rollout_path, originator, source, created_at_ms, updated_at_ms, archived)
             VALUES (?1, ?2, '', '', '', ?3, '', 'codex-tui', 'cli', ?4, ?5, 0)",
            rusqlite::params![id, name, cwd, (created_s * 1000.0) as i64, (updated_s * 1000.0) as i64],
        )
        .unwrap();
    }

    /// Fugue 22cc2a6 end to end: two Codex tabs in one folder share an app-server. The busy tab's
    /// thread is the one active thread there; the new tab's title shows its own (not yet stored)
    /// thread's id, so it gets no borrowed name; the busy tab gets its thread's name.
    #[test]
    fn codex_tabs_sharing_an_app_server_keep_their_own_titles() {
        let root = stores::tests::temp_dir("res-codex");
        let codex = root.join(".codex");
        std::fs::create_dir_all(codex.join("app-server-daemon")).unwrap();
        std::fs::create_dir_all(codex.join("sessions")).unwrap();
        let db = stores::tests::codex_db(&codex, 5);
        let folder = root.join("build-tools-platform");
        std::fs::create_dir_all(&folder).unwrap();
        let folder_s = folder.to_string_lossy().into_owned();
        let busy = "01a25e90-e1ef-76d4-a517-06ba8aaaaaaa";
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs_f64();
        insert_thread(
            &db,
            busy,
            "分析 build 脚本并配置默认模型",
            &folder_s,
            now - 3600.0,
            now,
        );
        std::fs::write(
            codex.join("app-server-daemon/daemon.pid"),
            r#"{"pid": 900}"#,
        )
        .unwrap();
        let mut probe = FakeProbe::default();
        probe.alive.push(900);
        probe.open.insert(
            900,
            vec![format!(
                "{}/thread-writer-locks/{busy}.lock",
                codex.to_string_lossy()
            )],
        );
        // The two TUIs: attached to the daemon, they hold only the state store open.
        for pid in [100, 200] {
            probe
                .open
                .insert(pid, vec![db.to_string_lossy().into_owned()]);
            probe.cwd.insert(pid, folder_s.clone());
            probe.start.insert(pid, now - 60.0);
            probe.argv.insert(pid, vec!["codex".into()]);
        }

        let new_tab = input(
            "codex",
            "build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e...",
            &folder_s,
            200,
        );
        let mut r = TitleResolver::new();
        assert_eq!(
            r.resolve(&new_tab, &dirs(&root), &probe, 0),
            None,
            "no borrowed name"
        );

        let busy_tab = input(
            "codex",
            "⠼ 分析 build | build-tools-platform | 01a25e90-e1ef-76d4-a517-06ba8...",
            &folder_s,
            100,
        );
        let mut r2 = TitleResolver::new();
        assert_eq!(
            r2.resolve(&busy_tab, &dirs(&root), &probe, 0).as_deref(),
            Some("分析 build 脚本并配置默认模型")
        );

        // Once the new thread is stored and named, the new tab shows its own name.
        let new_id = "01a25e98-f090-7c9c-bb16-d264ebbbbbbb";
        insert_thread(&db, new_id, "Fix the parser", &folder_s, now - 50.0, now);
        probe.open.get_mut(&900).unwrap().push(format!(
            "{}/thread-writer-locks/{new_id}.lock",
            codex.to_string_lossy()
        ));
        // Still inside the miss TTL: no rescan yet.
        assert_eq!(r.resolve(&new_tab, &dirs(&root), &probe, 1_000), None);
        assert_eq!(
            r.resolve(&new_tab, &dirs(&root), &probe, 3_000).as_deref(),
            Some("Fix the parser")
        );
        assert_eq!(r.scans(), 2);
    }

    #[test]
    fn codex_titles_by_the_whole_id_in_the_title_or_a_lock_and_else_the_terminal_title() {
        let root = stores::tests::temp_dir("res-codex2");
        let codex = root.join(".codex");
        let db = stores::tests::codex_db(&codex, 5);
        let id = "01a25e98-f090-7c9c-bb16-d264e1234567";
        insert_thread(&db, id, "Named thread", "/w", 1.0, 2.0);
        let mut probe = FakeProbe::default();
        let mut r = TitleResolver::new();
        assert_eq!(
            r.resolve(
                &input("codex", &format!("Codex | {id}"), "/w", 0),
                &dirs(&root),
                &probe,
                0
            )
            .as_deref(),
            Some("Named thread")
        );
        probe.open.insert(
            7,
            vec![format!(
                "{}/thread-writer-locks/{id}.lock",
                codex.to_string_lossy()
            )],
        );
        assert_eq!(
            r.resolve(&input("codex", "", "/w", 7), &dirs(&root), &probe, 0)
                .as_deref(),
            Some("Named thread")
        );
        assert_eq!(r.resume_id(), Some(id));
        let unknown = "01a25e98-f090-7c9c-bb16-d264e1234568";
        r.resolve(&input("codex", unknown, "/w", 0), &dirs(&root), &probe, 0);
        assert_eq!(r.resume_id(), None);
        // Unknown thread: the name in the title; the product name alone is none.
        let mut r = TitleResolver::new();
        let probe = FakeProbe::default();
        assert_eq!(
            r.resolve(
                &input("codex", "Working · Refactor CI · w", "/x/w", 8),
                &dirs(&root),
                &probe,
                0
            )
            .as_deref(),
            Some("Refactor CI")
        );
        assert_eq!(
            r.resolve(
                &input("traex", "TRAE CLI", "/x/w", 8),
                &dirs(&root),
                &probe,
                0
            ),
            None
        );
    }

    #[test]
    fn antigravity_titles_from_its_title_or_its_presence_lock() {
        let root = stores::tests::temp_dir("res-agy");
        let agy = root.join(".gemini/antigravity-cli");
        std::fs::create_dir_all(agy.join("presence")).unwrap();
        let conn = Connection::open(agy.join("conversation_summaries.db")).unwrap();
        conn.execute_batch(
            "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, preview TEXT, parent_conversation_id TEXT);
             INSERT INTO conversation_summaries VALUES ('c1', 'Startup timing', '', '');",
        )
        .unwrap();
        let mut probe = FakeProbe::default();
        probe.open.insert(
            5,
            vec![
                format!("{}/conversations/old.db", agy.to_string_lossy()),
                format!("{}/presence/c1.lock", agy.to_string_lossy()),
            ],
        );
        let mut r = TitleResolver::new();
        assert_eq!(
            r.resolve(&input("agy", "agy", "/w", 5), &dirs(&root), &probe, 0)
                .as_deref(),
            Some("Startup timing")
        );
        assert_eq!(
            r.resolve(
                &input("agy", "My own title", "/w", 5),
                &dirs(&root),
                &probe,
                0
            )
            .as_deref(),
            Some("My own title")
        );
    }

    #[test]
    fn cursor_titles_from_the_chat_store_it_holds() {
        let root = stores::tests::temp_dir("res-cursor");
        let chat = root.join(
            ".cursor/chats/0123456789abcdef0123456789abcdef/01a25e98-f090-7c9c-bb16-d264e1234567",
        );
        std::fs::create_dir_all(&chat).unwrap();
        let store = chat.join("store.db");
        let conn = Connection::open(&store).unwrap();
        conn.execute_batch(
            "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
             INSERT INTO meta VALUES ('0', '{\"name\":\"Refactor parser\"}');",
        )
        .unwrap();
        let mut probe = FakeProbe::default();
        probe
            .open
            .insert(3, vec![format!("{}-wal", store.to_string_lossy())]);
        let mut r = TitleResolver::new();
        assert_eq!(
            r.resolve(
                &input("cursor", "Cursor Agent", "/w", 3),
                &dirs(&root),
                &probe,
                0
            )
            .as_deref(),
            Some("Refactor parser")
        );
        assert_eq!(
            r.resolve(&input("grok", "x", "/w", 3), &dirs(&root), &probe, 0),
            None
        );
    }

    #[test]
    fn presence_and_chat_store_paths() {
        assert_eq!(
            match_antigravity_presence("/h/.gemini/antigravity-cli/presence/abc.lock"),
            Some((
                "abc".into(),
                Some(PathBuf::from("/h/.gemini/antigravity-cli"))
            ))
        );
        assert_eq!(match_antigravity_presence("/x/presence/abc.lock"), None);
        assert_eq!(match_antigravity_presence("/x/conversations/abc.db"), None);
        assert_eq!(
            match_cursor_chat_store("/h/.cursor/chats/xyz/store.db"),
            None
        );
    }
}
