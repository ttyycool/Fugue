//! Agents' to-do lists (`activity.todos`): where the server reads them for a block and how they
//! reach its activity. A child module of `state`, beside `activity_hints`.
//!
//! - Claude Code: the log tail `activity_hints` already keeps (`ClaudeLogTail::todos_update`).
//! - Codex / TRAE: the thread's rollout, found through the lock file the process holds open
//!   (`fugue_pty::locate_agent_session_from_process`), else by the terminal title
//!   (`codex_lookup`); tailed by `CodexPlanTail`.
//! - Cursor: the chat's `store.db` the process holds open, read by `CursorTodoStore` only when it
//!   or its WAL changed.
//! - Antigravity (`agy`): the conversation whose `presence/<id>.lock` the process holds open (as
//!   for its title); its transcript (`brain/<id>/…/transcript_full.jsonl`) tailed by
//!   `AgyStepsTail`.
//!
//! The poll task calls [`BlockActor::refresh_agent_todos`] once a second. Locating the session
//! (open files of the foreground group) runs at most every [`LOCATE_INTERVAL_MS`], or at once
//! when the foreground group changes.

use super::{BlockActor, ServerState};
use chrono::Utc;
use fugue_agents::logs::agy::{conversation_dir, AgyStepsTail};
use fugue_agents::logs::codex::CodexPlanTail;
use fugue_agents::logs::cursor::CursorTodoStore;
use fugue_agents::titles::{match_antigravity_presence, TitleDirs};
use fugue_agents::todos::TodoSnapshot;
use fugue_agents::Signal;
use fugue_protocol::{AgentId, TodosResult};
use std::path::PathBuf;

/// How often the session a Codex/TRAE/Cursor/Antigravity block writes is looked for again.
pub const LOCATE_INTERVAL_MS: i64 = 3_000;
/// Without a lock file, how often a Codex/TRAE thread is looked for by the terminal title.
pub const TITLE_LOOKUP_INTERVAL_MS: i64 = 10_000;

/// Whether the server reads a to-do list for an agent.
pub fn todos_supported(agent: Option<&AgentId>) -> bool {
    matches!(
        agent,
        Some(AgentId::Claude | AgentId::Codex | AgentId::Traex | AgentId::Cursor | AgentId::Agy)
    )
}

#[derive(Debug)]
enum Reader {
    Rollout(CodexPlanTail),
    Cursor(CursorTodoStore),
    Agy(AgyStepsTail),
}

/// The to-do reader of a Codex/TRAE/Cursor/Antigravity block (Claude Code's lives in its log
/// tail); a Codex/TRAE rollout's also follows its async questions.
#[derive(Debug)]
pub struct TodoReader {
    agent: AgentId,
    reader: Reader,
    group: i32,
    located: Option<PathBuf>,
    located_at_ms: i64,
    title_lookup_at_ms: i64,
}

impl TodoReader {
    fn new(agent: AgentId) -> Self {
        let reader = match agent {
            AgentId::Cursor => Reader::Cursor(CursorTodoStore::new()),
            AgentId::Agy => Reader::Agy(AgyStepsTail::new()),
            _ => Reader::Rollout(CodexPlanTail::new()),
        };
        Self {
            agent,
            reader,
            group: 0,
            located: None,
            located_at_ms: i64::MIN / 2,
            title_lookup_at_ms: i64::MIN / 2,
        }
    }

    fn snapshot(&self) -> Option<&TodoSnapshot> {
        match &self.reader {
            Reader::Rollout(tail) => tail.snapshot(),
            Reader::Cursor(store) => store.snapshot(),
            Reader::Agy(tail) => tail.snapshot(),
        }
    }

    fn session(&self) -> Option<String> {
        self.located
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned())
    }

    fn todos_update(&mut self) -> Option<(String, Option<TodoSnapshot>)> {
        match &mut self.reader {
            Reader::Rollout(tail) => tail.todos_update(),
            Reader::Cursor(store) => store.todos_update(),
            Reader::Agy(tail) => tail.todos_update(),
        }
    }

    /// A Codex/TRAE rollout's unanswered async question (`codex_ask`).
    fn async_question(&self) -> Option<&fugue_agents::codex_ask::Outstanding> {
        match &self.reader {
            Reader::Rollout(tail) => tail.async_question(),
            Reader::Cursor(_) | Reader::Agy(_) => None,
        }
    }

    /// When the current answer began by an Antigravity transcript.
    fn answer_since_ms(&self) -> Option<i64> {
        match &self.reader {
            Reader::Agy(tail) => tail.answer_since_ms(),
            Reader::Rollout(_) | Reader::Cursor(_) => None,
        }
    }
}

/// What the block runs, for locating its session.
struct Target {
    agent: AgentId,
    program_name: String,
    pid: i32,
    group: i32,
    title: String,
    cwd: String,
}

/// The session file a Codex/TRAE/Cursor process writes (the rollout or the chat store), or the
/// folder of the conversation an Antigravity process runs.
fn locate(target: &Target, title_lookup: bool) -> Option<PathBuf> {
    if target.agent == AgentId::Agy {
        // The presence lock, wherever it is in the group's open files (agy's program name can be
        // a wrapper's); the same match its title lookup uses.
        let (id, dir) = fugue_pty::open_paths_of_group(target.pid, target.group)
            .iter()
            .find_map(|p| match_antigravity_presence(p))?;
        let dir = dir.or_else(|| TitleDirs::from_env(|v| std::env::var_os(v)).agy)?;
        return Some(conversation_dir(&dir, &id));
    }
    // The thread lock is looked for under the agent's name when the kernel names the process
    // otherwise (npm's `codex` runs as `node`, a wrapper under its interpreter's name).
    let program = match target.agent {
        AgentId::Codex if !target.program_name.to_lowercase().contains("codex") => "codex",
        AgentId::Traex if !target.program_name.to_lowercase().contains("trae") => "traex",
        _ => target.program_name.as_str(),
    };
    let hint = fugue_pty::locate_agent_session_from_process(program, target.pid, target.group);
    match target.agent {
        AgentId::Cursor => hint
            .filter(|h| h.agent == "cursor")
            .map(|h| PathBuf::from(h.data_dir)),
        AgentId::Codex | AgentId::Traex => {
            if let Some(h) = hint.filter(|h| h.agent == "codex" || h.agent == "traex") {
                let sessions = PathBuf::from(&h.data_dir).join("sessions");
                if let Some(path) =
                    fugue_conversations::codex_lookup::find_rollout(&sessions, &h.session_id)
                {
                    return Some(fugue_conversations::codex_lookup::main_rollout(path));
                }
            }
            if !title_lookup {
                return None;
            }
            let name = if target.agent == AgentId::Traex {
                "traex"
            } else {
                "codex"
            };
            let data_dir =
                fugue_conversations::codex_lookup::codex_data_dir(name, |v| std::env::var_os(v))?;
            fugue_conversations::codex_lookup::codex_rollout_fallback(
                &data_dir,
                &target.title,
                &target.cwd,
            )
            .map(fugue_conversations::codex_lookup::main_rollout)
        }
        _ => None,
    }
}

impl BlockActor {
    /// The update to hand the machine: the reader's list when it changed, or when the machine
    /// holds another session's list (it dropped it when the agent left and came back).
    fn todo_signal(
        &self,
        update: Option<(String, Option<TodoSnapshot>)>,
        current: (Option<String>, Option<&TodoSnapshot>),
    ) -> Option<Signal> {
        if let Some((session, snapshot)) = update {
            return Some(Signal::Todos { session, snapshot });
        }
        let (session, snapshot) = current;
        let (session, snapshot) = (session?, snapshot?);
        let machine_session = self
            .meta
            .read()
            .activity
            .todos()
            .session()
            .map(String::from);
        (machine_session.as_deref() != Some(session.as_str())).then(|| Signal::Todos {
            session,
            snapshot: Some(snapshot.clone()),
        })
    }

    /// The Claude Code log tail's to-do list, when it changed (called after its poll).
    pub(super) fn claude_todo_signal(
        &self,
        tail: &mut fugue_agents::logs::claude::ClaudeLogTail,
    ) -> Option<Signal> {
        let update = tail.todos_update();
        let (session, snapshot) = tail.todos();
        let snapshot = snapshot.cloned();
        self.todo_signal(update, (session, snapshot.as_ref()))
    }

    /// Reads a Codex/TRAE/Cursor/Antigravity block's to-do list where its agent keeps it, and
    /// feeds it when it changed. The reader is dropped when the block runs something else.
    pub(super) fn refresh_agent_todos(&self, state: &ServerState) {
        // An attached CLI's plan comes from the hosted app-server (`app_server_link`); a remote
        // CLI writes no rollout of its own.
        if self.app_server_attached(state) {
            *self.todo_reader.lock() = None;
            return;
        }
        let target = {
            let meta = self.meta.read();
            let agent = meta.activity.activity().agent.clone();
            match agent {
                Some(
                    agent @ (AgentId::Codex | AgentId::Traex | AgentId::Cursor | AgentId::Agy),
                ) if meta.exited.is_none() => Some(Target {
                    agent,
                    program_name: meta.program_name.clone(),
                    pid: meta.pid,
                    group: meta.foreground_group,
                    title: meta.title.clone(),
                    cwd: meta.cwd.clone(),
                }),
                _ => None,
            }
        };
        let signal = {
            let mut slot = self.todo_reader.lock();
            let Some(target) = target else {
                *slot = None;
                return;
            };
            if slot.as_ref().is_some_and(|r| r.agent != target.agent) {
                *slot = None;
            }
            let reader = slot.get_or_insert_with(|| TodoReader::new(target.agent.clone()));
            let now = Utc::now().timestamp_millis();
            let group_changed = reader.group != target.group;
            if group_changed || now - reader.located_at_ms >= LOCATE_INTERVAL_MS {
                let title_lookup = now - reader.title_lookup_at_ms >= TITLE_LOOKUP_INTERVAL_MS;
                let found = locate(&target, title_lookup);
                // A running Codex's rollout competes for the account quota whatever its date
                // folder (a resumed session writes under the day it started).
                if let (AgentId::Codex, Some(rollout)) = (&target.agent, &found) {
                    state.agent_quota().note_active_codex_rollout(rollout);
                }
                if found.is_none() && title_lookup {
                    reader.title_lookup_at_ms = now;
                }
                reader.located_at_ms = now;
                // A process that no longer holds a session open still had the last one (the
                // lock or the store can be closed between writes); another process has not.
                if found.is_some() || group_changed {
                    reader.located = found;
                }
                reader.group = target.group;
            }
            let located = reader.located.clone();
            match &mut reader.reader {
                Reader::Rollout(tail) => tail.poll(located),
                Reader::Cursor(store) => store.poll(located),
                Reader::Agy(tail) => tail.poll(located),
            }
            let update = reader.todos_update();
            let session = reader.session();
            let snapshot = reader.snapshot().cloned();
            // The rollout's unanswered async question: the agent waits on the user (rule 2d). Fed
            // when the machine holds another (it drops it when the agent leaves).
            let question = {
                let read = reader.async_question().cloned();
                let held = self.meta.read().activity.async_question().map(|q| q.call_id.clone());
                (read.as_ref().map(|q| q.call_id.clone()) != held).then_some(Signal::AsyncQuestion(read))
            };
            let answer = {
                let read = reader.answer_since_ms();
                let held = self.meta.read().activity.log_answer_since();
                (read != held).then_some(Signal::AnswerSince(read))
            };
            self.todo_signal(update, (session, snapshot.as_ref())).into_iter().chain(question).chain(answer).collect::<Vec<_>>()
        };
        if !signal.is_empty() {
            self.feed_and_publish(state, signal);
        }
    }

    /// `block.todos`: the block's to-do list and the history of its items' status changes.
    pub fn todos(&self) -> TodosResult {
        let meta = self.meta.read();
        let machine = &meta.activity;
        let agent = machine.activity().agent.clone();
        TodosResult {
            block_id: self.id.clone(),
            supported: todos_supported(agent.as_ref()),
            agent,
            todos: machine.activity().todos.clone(),
            history: machine.todos().history().to_vec(),
        }
    }
}
