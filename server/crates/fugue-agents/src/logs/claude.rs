//! Claude Code's own log as a signal (L): which log a terminal's Claude Code writes, an
//! incremental tail of it, and the facts the machine takes from it (server-state design 1.2, 2.1).
//!
//! - [`locate_claude_log`]: the session Claude Code registered for the foreground process in its
//!   own config folder, `<CLAUDE_CONFIG_DIR or ~/.claude>/sessions/<pid>.json` (it follows
//!   `/resume` and `/clear`). The project's newest log ([`newest_jsonl`]) only for a Claude Code
//!   that keeps no registry; never another session's in place of an unregistered one.
//! - [`ClaudeLogFold`]: facts from records, one line at a time (turn open/closed, pending
//!   AskUserQuestion, a failed request, the last prompt and whether it was answered).
//! - [`ClaudeLogTail`]: reads only appended bytes (offset, file identity, truncation), at most
//!   [`BACKLOG_BYTES`] of backlog when it attaches and [`MAX_APPEND_BYTES`] per read.
//!
//! The pending-question parser is the one `fugue-conversations`'s transcript uses (moved here from
//! `dual_track`), so the card and the activity cannot disagree.

use crate::facts::LogFacts;
use crate::todos::{TodoFold, TodoSnapshot};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

/// Backlog read when the tail attaches to a log that already exists.
pub const BACKLOG_BYTES: u64 = 512 * 1024;
/// More appended than this in one poll: only its last [`BACKLOG_BYTES`] are read.
pub const MAX_APPEND_BYTES: u64 = 4 * 1024 * 1024;
/// A line longer than this (a prompt with large images) is skipped, not buffered.
pub const MAX_LINE_BYTES: usize = 32 * 1024 * 1024;
/// How often the tail looks for the project's newest log for a Claude Code that keeps no registry.
pub const PROJECT_SCAN_INTERVAL_MS: i64 = 5_000;
/// Before the backlog, at most this much more of a log is searched for the session's to-do list
/// (a `TodoWrite` or task call made long ago still stands).
pub const TODO_PRESCAN_BYTES: u64 = 64 * 1024 * 1024;
/// Lines that may change the to-do list contain one of these.
const TODO_MARKERS: [&str; 5] = ["TodoWrite", "\"Task", "Task #", "task #", "\"tasks\""];

// MARK: - Pending AskUserQuestion

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingQuestionOption {
    pub label: String,
    #[serde(default)]
    pub description: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingQuestionItem {
    pub question: String,
    #[serde(default)]
    pub header: String,
    #[serde(default)]
    pub options: Vec<PendingQuestionOption>,
    #[serde(default)]
    pub multi_select: bool,
}

/// Claude Code's AskUserQuestion call at the end of its log with no result yet. `tool_use_id`
/// names the question, so an answer can check it is still the one waiting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingQuestion {
    pub tool_use_id: String,
    pub questions: Vec<PendingQuestionItem>,
    /// Whose picker asks it (`cursor`, `codex`, `traex`, `agy`); None for Claude Code's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub picker_kind: Option<String>,
    /// The question on screen, 0-based, when the picker shows one question at a time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_question: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_questions: Option<usize>,
    /// The option the picker's cursor is on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub highlighted_option: Option<usize>,
}

/// The AskUserQuestion call in Claude Code log records with no result yet, folded one record at
/// a time. A result for it (answered, or cancelled with Esc), a prompt typed after it, or a later
/// reply from the model (Claude went on without it) means it is no longer asked; results of other
/// calls made in the same reply do not. Mirrors `DeckClaudeQuestion.pendingQuestion` in Fugue Agents.
#[derive(Debug, Clone, Default)]
pub struct PendingQuestionFold {
    pending: Option<(PendingQuestion, Option<String>)>,
}

impl PendingQuestionFold {
    pub fn pending(&self) -> Option<&PendingQuestion> {
        self.pending.as_ref().map(|(q, _)| q)
    }

    pub fn into_pending(self) -> Option<PendingQuestion> {
        self.pending.map(|(q, _)| q)
    }

    /// One parsed log record.
    pub fn feed(&mut self, val: &Value) {
        if val.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) {
            return;
        }
        let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let message = val.get("message");
        if kind == "assistant" {
            let message_id = message
                .and_then(|m| m.get("id"))
                .and_then(|v| v.as_str())
                .map(String::from);
            // Claude Code logs each block of a reply as its own record with the reply's id.
            if let Some((_, current_id)) = &self.pending {
                if message_id.is_none() || message_id != *current_id {
                    self.pending = None;
                }
            }
            let content = message
                .and_then(|m| m.get("content"))
                .and_then(|v| v.as_array());
            for item in content.into_iter().flatten() {
                if item.get("type").and_then(|v| v.as_str()) != Some("tool_use")
                    || item.get("name").and_then(|v| v.as_str()) != Some("AskUserQuestion")
                {
                    continue;
                }
                let id = item.get("id").and_then(|v| v.as_str()).unwrap_or("");
                if id.is_empty() {
                    continue;
                }
                if let Some(questions) = parse_ask_questions(item.get("input")) {
                    self.pending = Some((
                        PendingQuestion {
                            tool_use_id: id.to_string(),
                            questions,
                            picker_kind: None,
                            current_question: None,
                            total_questions: None,
                            highlighted_option: None,
                        },
                        message_id.clone(),
                    ));
                }
            }
        } else if kind == "user" {
            let Some((current, _)) = &self.pending else {
                return;
            };
            if val.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
                return;
            }
            let content = message.and_then(|m| m.get("content"));
            if let Some(text) = content.and_then(|c| c.as_str()) {
                if !text.is_empty() {
                    self.pending = None;
                }
                return;
            }
            let blocks = content
                .and_then(|c| c.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            fn block_type(b: &Value) -> Option<&str> {
                b.get("type").and_then(|v| v.as_str())
            }
            let mut results = blocks
                .iter()
                .filter(|b| block_type(b) == Some("tool_result"))
                .peekable();
            let has_results = results.peek().is_some();
            let answered = results.any(|r| {
                r.get("tool_use_id").and_then(|v| v.as_str()) == Some(current.tool_use_id.as_str())
            });
            let prompt = !has_results && blocks.iter().any(|b| block_type(b) == Some("text"));
            if answered || prompt {
                self.pending = None;
            }
        }
    }
}

/// The unanswered AskUserQuestion in Claude Code log lines (see [`PendingQuestionFold`]).
pub fn claude_pending_question<'a>(
    lines: impl Iterator<Item = &'a str>,
) -> Option<PendingQuestion> {
    let mut fold = PendingQuestionFold::default();
    for line in lines {
        if let Ok(val) = serde_json::from_str::<Value>(line) {
            fold.feed(&val);
        }
    }
    fold.into_pending()
}

fn parse_ask_questions(input: Option<&Value>) -> Option<Vec<PendingQuestionItem>> {
    let raw = input?.get("questions")?.as_array()?;
    let questions: Vec<PendingQuestionItem> = raw
        .iter()
        .filter_map(|q| {
            let question = q.get("question")?.as_str()?;
            if question.is_empty() {
                return None;
            }
            let options = q
                .get("options")
                .and_then(|v| v.as_array())
                .map(|opts| {
                    opts.iter()
                        .filter_map(|o| {
                            Some(PendingQuestionOption {
                                label: o.get("label")?.as_str()?.to_string(),
                                description: o
                                    .get("description")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            Some(PendingQuestionItem {
                question: question.to_string(),
                header: q
                    .get("header")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                options,
                multi_select: q
                    .get("multiSelect")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
            })
        })
        .collect();
    if questions.is_empty() {
        None
    } else {
        Some(questions)
    }
}

// MARK: - Facts

/// SHA-256 (hex) of a prompt's text as the log and a client compare it: trimmed.
pub fn prompt_sha256(text: &str) -> String {
    let digest = Sha256::digest(text.trim().as_bytes());
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

/// The summary Claude Code stores as a user message after compacting its context. It is the
/// agent's own bookkeeping, not something the user said.
pub fn is_claude_compaction_summary(record: &Value, text: &str) -> bool {
    record.get("isCompactSummary").and_then(|v| v.as_bool()) == Some(true)
        || text.trim_start().starts_with(
            "This session is being continued from a previous conversation that ran out of context",
        )
}

/// What a user record of the conversation is, for the turn.
#[derive(Debug, Clone, PartialEq, Eq)]
enum UserRecord {
    /// A tool call's result: the turn goes on.
    ToolResult,
    /// A prompt the model answers.
    Prompt(String),
    /// A background task finished; Claude Code takes it up in a turn of its own.
    TaskNotification,
    /// `[Request interrupted by user]`: the turn is over, not done.
    Interrupted,
    /// Slash commands and what they print, compaction summaries, meta records: no turn.
    Bookkeeping,
}

fn user_record(val: &Value) -> UserRecord {
    if val.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
        return UserRecord::Bookkeeping;
    }
    let content = val.pointer("/message/content");
    let blocks = content.and_then(|c| c.as_array());
    let is_result = val.get("toolUseResult").is_some()
        || blocks.is_some_and(|b| {
            b.iter()
                .any(|x| x.get("type").and_then(|t| t.as_str()) == Some("tool_result"))
        });
    if is_result {
        return UserRecord::ToolResult;
    }
    let (text, images) = match (content.and_then(|c| c.as_str()), blocks) {
        (Some(text), _) => (text.to_string(), false),
        (None, Some(blocks)) => {
            let texts: Vec<&str> = blocks
                .iter()
                .filter(|b| b.get("type").and_then(|t| t.as_str()) == Some("text"))
                .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
                .collect();
            let images = blocks
                .iter()
                .any(|b| b.get("type").and_then(|t| t.as_str()) == Some("image"));
            (texts.join("\n"), images)
        }
        _ => (String::new(), false),
    };
    let trimmed = text.trim_start();
    let origin = val
        .pointer("/origin/kind")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if origin == "task-notification" || trimmed.starts_with("<task-notification>") {
        return UserRecord::TaskNotification;
    }
    if trimmed.starts_with("[Request interrupted by user") {
        return UserRecord::Interrupted;
    }
    const COMMAND_TAGS: &[&str] = &[
        "<command-name>",
        "<command-message>",
        "<command-args>",
        "<local-command-stdout>",
        "<local-command-stderr>",
        "<local-command-caveat>",
        "<bash-input>",
        "<bash-stdout>",
        "<bash-stderr>",
    ];
    if COMMAND_TAGS.iter().any(|tag| trimmed.starts_with(tag))
        || is_claude_compaction_summary(val, &text)
        || (text.trim().is_empty() && !images)
    {
        return UserRecord::Bookkeeping;
    }
    UserRecord::Prompt(text)
}

fn one_line(text: &str, max_chars: usize) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    let mut out: String = line.chars().take(max_chars).collect();
    if line.chars().count() > max_chars {
        out.push('…');
    }
    out
}

/// Claude Code's log records folded into [`LogFacts`], one at a time. Subagents' records
/// (`isSidechain`) are not the conversation. While not [`live`](Self::set_live) (the backlog read
/// on attach), a failed request is not taken as an error and a turn is not counted as live: an
/// old session's last error or turn is not news.
#[derive(Debug, Clone, Default)]
pub struct ClaudeLogFold {
    live: bool,
    facts: LogFacts,
    question: PendingQuestionFold,
    todos: TodoFold,
}

impl ClaudeLogFold {
    pub fn new() -> Self {
        Self::default()
    }

    /// From now on records are read as they are written.
    pub fn set_live(&mut self, live: bool) {
        self.live = live;
    }

    /// Forgets the log (another session's log comes next) but keeps the prompt count, which only
    /// grows.
    pub fn reset(&mut self) {
        let prompts = self.facts.prompts;
        let mut todos = std::mem::take(&mut self.todos);
        todos.clear();
        *self = Self {
            live: self.live,
            todos,
            ..Self::default()
        };
        self.facts.prompts = prompts;
    }

    /// The session's to-do list (`TodoWrite` or the task tools).
    pub fn todos(&self) -> &TodoFold {
        &self.todos
    }

    /// One line read only for the to-do list (the part of a log before the backlog).
    pub fn feed_todos_line(&mut self, line: &str) {
        if !TODO_MARKERS.iter().any(|m| line.contains(m)) {
            return;
        }
        if let Ok(val) = serde_json::from_str::<Value>(line) {
            if val.get("isSidechain").and_then(|v| v.as_bool()) != Some(true) {
                self.todos.feed_claude(&val);
            }
        }
    }

    pub fn facts(&self) -> LogFacts {
        let mut facts = self.facts.clone();
        let pending = self.question.pending();
        facts.pending_question = pending.map(|q| q.tool_use_id.clone());
        facts.question = pending
            .and_then(|q| q.questions.first())
            .map(|q| one_line(&q.question, 200));
        facts
    }

    /// One line of the log. Bookkeeping lines (most of a busy log) are skipped before parsing.
    pub fn feed_line(&mut self, line: &str) {
        if !(line.contains("\"type\":\"user\"")
            || line.contains("\"type\":\"assistant\"")
            || line.contains("turn_duration"))
        {
            return;
        }
        if let Ok(val) = serde_json::from_str::<Value>(line) {
            self.feed(&val);
        }
    }

    /// One parsed record.
    pub fn feed(&mut self, val: &Value) {
        if val.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) {
            return;
        }
        self.question.feed(val);
        self.todos.feed_claude(val);
        let f = &mut self.facts;
        match val.get("type").and_then(|v| v.as_str()).unwrap_or("") {
            "user" => match user_record(val) {
                UserRecord::ToolResult => f.turn_open = Some(true),
                UserRecord::Prompt(text) => {
                    f.prompts += 1;
                    f.last_prompt_sha256 = Some(prompt_sha256(&text));
                    f.last_prompt_answered = Some(false);
                    f.last_turn_system_error = None;
                    f.turn_open = Some(true);
                    f.live_turn = self.live;
                    f.interrupted = false;
                }
                UserRecord::TaskNotification => {
                    if f.turn_open != Some(true) {
                        f.live_turn = self.live;
                    }
                    f.turn_open = Some(true);
                    f.interrupted = false;
                }
                UserRecord::Interrupted => {
                    f.turn_open = Some(false);
                    f.interrupted = true;
                }
                UserRecord::Bookkeeping => {}
            },
            "assistant" => {
                if f.last_prompt_answered == Some(false) {
                    f.last_prompt_answered = Some(true);
                }
                let message = val.get("message");
                if val.get("isApiErrorMessage").and_then(|v| v.as_bool()) == Some(true) {
                    // A failed request: the conversation stopped on it.
                    let text: Vec<&str> = message
                        .and_then(|m| m.get("content"))
                        .and_then(|c| c.as_array())
                        .map(|a| a.iter().filter_map(|b| b.get("text")?.as_str()).collect())
                        .unwrap_or_default();
                    let text = one_line(&text.join("\n"), 200);
                    f.last_turn_system_error = self.live.then(|| {
                        if text.is_empty() {
                            "API error".to_string()
                        } else {
                            text
                        }
                    });
                    f.turn_open = Some(false);
                    f.interrupted = false;
                    return;
                }
                f.last_turn_system_error = None;
                let stop = message
                    .and_then(|m| m.get("stop_reason"))
                    .and_then(|v| v.as_str());
                f.turn_open = Some(!matches!(stop, Some("end_turn") | Some("stop_sequence")));
                if f.turn_open == Some(true) {
                    f.interrupted = false;
                }
            }
            "system" if val.get("subtype").and_then(|v| v.as_str()) == Some("turn_duration") => {
                f.turn_open = Some(false);
            }
            _ => {}
        }
    }
}

// MARK: - Which log

/// Claude Code names a project's log directory after its path with every character that is not
/// an ASCII letter or digit replaced by a dash (`/`, `.`, spaces, `_`, anything non-ASCII). It
/// works on UTF-16 units, so a character outside the BMP becomes two dashes.
pub fn encode_claude_project_dir(cwd: &str) -> String {
    cwd.encode_utf16()
        .map(|unit| match u8::try_from(unit) {
            Ok(byte) if byte.is_ascii_alphanumeric() => byte as char,
            _ => '-',
        })
        .collect()
}

/// The variable Claude Code takes its config folder from (sessions, logs, settings), which a
/// wrapper or an inline assignment (`CLAUDE_CONFIG_DIR=… claude`) sets for its process alone.
pub const CLAUDE_CONFIG_DIR: &str = "CLAUDE_CONFIG_DIR";

/// What a process's own environment says of [`CLAUDE_CONFIG_DIR`]: `Some(Some(value))` set,
/// `Some(None)` not set, `None` when it cannot be read. The server reads it from the kernel
/// (`fugue_pty::read_process_env_var`); tests give their own.
pub type ConfigDirVar<'a> = &'a dyn Fn(i32) -> Option<Option<String>>;

/// Claude Code's config folder for a process whose `CLAUDE_CONFIG_DIR` is `value`:
/// `<home>/.claude` when it is unset or blank; `~` and `~/…` from `home`, a relative path from
/// `home` too, an absolute one as it is (Fugue's `ClaudeAgentAdapter.configDirectories`).
pub fn claude_config_dir(home: &Path, value: Option<&str>) -> PathBuf {
    let raw = value.map(str::trim).unwrap_or("");
    let dir = if raw.is_empty() {
        home.join(".claude")
    } else if raw == "~" {
        home.to_path_buf()
    } else if let Some(rest) = raw.strip_prefix("~/") {
        home.join(rest)
    } else {
        home.join(raw)
    };
    lexically_normal(&dir)
}

/// `path` without `.`, `..` (against what precedes it) and trailing separators.
fn lexically_normal(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push(part);
                }
            }
            other => out.push(other),
        }
    }
    out
}

/// Where a terminal's Claude Code log is, as far as its own processes tell.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClaudeLogSource {
    /// The session one of the processes registered in its own config folder
    /// (`<config>/sessions/<pid>.json`): its log, written or not yet.
    Registered(PathBuf),
    /// No process registered one, and the folder all of them use keeps no `sessions/` at all (a
    /// Claude Code from before the registry): its project log folder, whose newest log is the
    /// only evidence there is. Processes whose environment cannot be read are left out (macOS
    /// withholds it for Apple's own binaries, the shell among them; never for Claude Code), but
    /// one must have been read.
    Unregistered(PathBuf),
    /// No log is tied to these processes, so none is read: a Claude Code that keeps a registry
    /// and has not registered (yet), processes that disagree on their folder, none whose
    /// environment could be read. Another session's log, the project's newest, never stands in.
    Unknown,
}

/// The log of the terminal's Claude Code, among processes `pids` (the foreground job's leader,
/// the terminal's process, then the job's other members: `fugue_pty::job_pids`). Each process is
/// looked up in its own config folder ([`claude_config_dir`] of its own `CLAUDE_CONFIG_DIR`, from
/// `config_dir_var`): a Claude Code started with `CLAUDE_CONFIG_DIR=/elsewhere` registers and
/// logs there, not under `<home>/.claude`. A process whose environment cannot be read is looked
/// up in `<home>/.claude`. See [`ClaudeLogSource`] for when the project's newest log may be read.
pub fn locate_claude_log(home: &Path, pids: &[i32], cwd: &str, config_dir_var: ConfigDirVar) -> ClaudeLogSource {
    // The folders of the processes whose environment was read.
    let mut folders: Vec<PathBuf> = Vec::new();
    for pid in candidate_pids(pids) {
        let var = config_dir_var(pid);
        let config = claude_config_dir(home, var.as_ref().and_then(|v| v.as_deref()));
        if let Some(log) = registered_log_in(&config, pid) {
            return ClaudeLogSource::Registered(log);
        }
        if var.is_some() {
            folders.push(config);
        }
    }
    let Some(config) = folders.first() else {
        return ClaudeLogSource::Unknown;
    };
    if cwd.is_empty() || folders.iter().any(|f| f != config) || config.join("sessions").exists() {
        return ClaudeLogSource::Unknown;
    }
    ClaudeLogSource::Unregistered(claude_project_dir_in(config, cwd))
}

/// The log of the session one of `pids` registered in its own config folder (see
/// [`locate_claude_log`]). `/resume` and `/clear` change the session there; the log is where it
/// is, or will be once Claude Code writes it.
pub fn claude_registered_log(home: &Path, pids: &[i32], config_dir_var: ConfigDirVar) -> Option<PathBuf> {
    candidate_pids(pids).find_map(|pid| {
        let var = config_dir_var(pid);
        registered_log_in(&claude_config_dir(home, var.as_ref().and_then(|v| v.as_deref())), pid)
    })
}

/// The log [`locate_claude_log`] names: the registered session's, else the project's newest
/// only for a Claude Code that keeps no registry.
pub fn claude_log(home: &Path, pids: &[i32], cwd: &str, config_dir_var: ConfigDirVar) -> Option<PathBuf> {
    match locate_claude_log(home, pids, cwd, config_dir_var) {
        ClaudeLogSource::Registered(log) => Some(log),
        ClaudeLogSource::Unregistered(dir) => newest_jsonl(&dir),
        ClaudeLogSource::Unknown => None,
    }
}

fn candidate_pids(pids: &[i32]) -> impl Iterator<Item = i32> + '_ {
    pids.iter()
        .copied()
        .enumerate()
        .filter(|(i, pid)| *pid > 0 && !pids[..*i].contains(pid))
        .map(|(_, pid)| pid)
}

/// The log of the session `<config>/sessions/<pid>.json` names.
///
/// A conversation moved into a background job (`"parkedJobId"`) is the job's: the job is a
/// process of its own, registered (in the same folder) with `"jobId"` and a session of its own,
/// and its log is the one that grows. The terminal's registration keeps the session it started
/// with, whose log stops where the move happened (it ends in a `continued-in` record). Fugue
/// Agents follows it the same way (`DeckLocalTrackAReader.claudeRegisteredSession`).
fn registered_log_in(config: &Path, pid: i32) -> Option<PathBuf> {
    let sessions = config.join("sessions");
    let raw = std::fs::read_to_string(sessions.join(format!("{pid}.json"))).ok()?;
    let value = serde_json::from_str::<Value>(&raw).ok()?;
    let field = |name: &str| {
        value
            .get(name)
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(String::from)
    };
    let (mut session_id, mut cwd) = (field("sessionId")?, field("cwd")?);
    if let Some(job) = field("parkedJobId") {
        if let Some((job_session, job_cwd)) = claude_background_job(&sessions, &job) {
            session_id = job_session;
            cwd = job_cwd.unwrap_or(cwd);
        } else if let Some(log) = claude_log_named_after_job(&claude_project_dir_in(config, &cwd), &job) {
            return Some(log);
        }
    }
    if session_id.contains('/') || session_id.contains('\\') {
        return None;
    }
    Some(claude_project_dir_in(config, &cwd).join(format!("{session_id}.jsonl")))
}

/// The session and working directory of Claude Code's background job `job`, from the job
/// process's own registration (`"jobId"`).
fn claude_background_job(sessions: &Path, job: &str) -> Option<(String, Option<String>)> {
    for entry in std::fs::read_dir(sessions).ok()?.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        let Some(value) = std::fs::read_to_string(&path)
            .ok()
            .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        else {
            continue;
        };
        let text = |name: &str| {
            value
                .get(name)
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(String::from)
        };
        if text("jobId").as_deref() != Some(job) {
            continue;
        }
        if let Some(session) = text("sessionId") {
            return Some((session, text("cwd")));
        }
    }
    None
}

/// The job's log when its process is gone: the session id starts with the job id, so the one
/// log named `<job>-….jsonl` (none, or more than one, is no answer).
fn claude_log_named_after_job(dir: &Path, job: &str) -> Option<PathBuf> {
    let prefix = format!("{job}-");
    let mut found = std::fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).filter(|p| {
        p.extension().and_then(|e| e.to_str()) == Some("jsonl")
            && p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with(&prefix))
    });
    let first = found.next()?;
    found.next().is_none().then_some(first)
}

/// The most recently written `.jsonl` in `dir`.
pub fn newest_jsonl(dir: &Path) -> Option<PathBuf> {
    let entries = std::fs::read_dir(dir).ok()?;
    let mut best: Option<(std::time::SystemTime, PathBuf)> = None;
    for e in entries.flatten() {
        let p = e.path();
        if p.extension().and_then(|s| s.to_str()) != Some("jsonl") {
            continue;
        }
        if let Ok(mtime) = e.metadata().and_then(|m| m.modified()) {
            if best.as_ref().map(|b| mtime > b.0).unwrap_or(true) {
                best = Some((mtime, p));
            }
        }
    }
    best.map(|b| b.1)
}

/// The project's log directory for a working directory, in `<home>/.claude`.
pub fn claude_project_dir(home: &Path, cwd: &str) -> PathBuf {
    claude_project_dir_in(&home.join(".claude"), cwd)
}

/// The project's log directory for a working directory, in config folder `config`.
pub fn claude_project_dir_in(config: &Path, cwd: &str) -> PathBuf {
    config.join("projects").join(encode_claude_project_dir(cwd))
}

// MARK: - Tail

/// Where a terminal's Claude Code runs, for finding its log.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ClaudeLogTarget {
    pub home: PathBuf,
    /// The foreground process group, then the block's own pid, then the group's other members
    /// (`fugue_pty::job_pids`).
    pub pids: Vec<i32>,
    pub cwd: String,
}

/// An incremental reader of one terminal's Claude Code log. Call [`poll`](Self::poll) about once a
/// second: it follows the registered session (a `/clear` or `/resume` moves it to another log),
/// reads only what was appended since the last call, and returns the facts when they changed.
#[derive(Debug, Default)]
pub struct ClaudeLogTail {
    path: Option<PathBuf>,
    /// The project log picked for a Claude Code that keeps no registry: when, in which folder.
    project_pick: Option<(i64, PathBuf, Option<PathBuf>)>,
    file_id: Option<(u64, u64)>,
    offset: u64,
    partial: Vec<u8>,
    skipping_long_line: bool,
    fold: ClaudeLogFold,
    last: Option<LogFacts>,
    /// The (log, to-do generation) last handed out by [`todos_update`](Self::todos_update).
    todos_sent: Option<(String, u64)>,
}

impl ClaudeLogTail {
    pub fn new() -> Self {
        Self::default()
    }

    /// The log read now, if any.
    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn facts(&self) -> LogFacts {
        self.fold.facts()
    }

    /// The session's to-do list now, and the log it was read from (the session key).
    pub fn todos(&self) -> (Option<String>, Option<&TodoSnapshot>) {
        (
            self.path.as_ref().map(|p| p.to_string_lossy().into_owned()),
            self.fold.todos().snapshot(),
        )
    }

    /// The to-do list when it changed since the last call (or the log did): `(session, list)`.
    pub fn todos_update(&mut self) -> Option<(String, Option<TodoSnapshot>)> {
        let session = self.path.as_ref()?.to_string_lossy().into_owned();
        let key = (session.clone(), self.fold.todos().generation());
        if self.todos_sent.as_ref() == Some(&key) {
            return None;
        }
        self.todos_sent = Some(key);
        Some((session, self.fold.todos().snapshot().cloned()))
    }

    /// Reads what is new; Some(facts) when they changed since the last call that returned some.
    /// `config_dir_var` reads each process's `CLAUDE_CONFIG_DIR` ([`locate_claude_log`]).
    pub fn poll(&mut self, target: &ClaudeLogTarget, now_ms: i64, config_dir_var: ConfigDirVar) -> Option<LogFacts> {
        let path = self.locate(target, now_ms, config_dir_var);
        if path != self.path {
            self.attach(path);
        }
        self.read_appended();
        let facts = self.fold.facts();
        if self.last.as_ref() == Some(&facts) {
            return None;
        }
        self.last = Some(facts.clone());
        Some(facts)
    }

    fn locate(&mut self, target: &ClaudeLogTarget, now_ms: i64, config_dir_var: ConfigDirVar) -> Option<PathBuf> {
        match locate_claude_log(&target.home, &target.pids, &target.cwd, config_dir_var) {
            ClaudeLogSource::Registered(log) => {
                self.project_pick = None;
                Some(log)
            }
            ClaudeLogSource::Unknown => {
                self.project_pick = None;
                None
            }
            ClaudeLogSource::Unregistered(dir) => match &self.project_pick {
                Some((at, picked_in, pick)) if *picked_in == dir && now_ms - at < PROJECT_SCAN_INTERVAL_MS => pick.clone(),
                _ => {
                    let pick = newest_jsonl(&dir);
                    self.project_pick = Some((now_ms, dir, pick.clone()));
                    pick
                }
            },
        }
    }

    /// Starts on another log (or none): the facts start over; what it already holds is backlog.
    fn attach(&mut self, path: Option<PathBuf>) {
        self.path = path;
        self.file_id = None;
        self.offset = 0;
        self.partial.clear();
        self.skipping_long_line = false;
        self.fold.reset();
        self.fold.set_live(false);
        if let Some(path) = self.path.clone() {
            if let Ok(file) = File::open(&path) {
                if let Ok(meta) = file.metadata() {
                    self.read_backlog(file, &meta);
                    return;
                }
            }
        }
        // Not written yet (a new session after `/clear`): everything in it will be new.
        self.fold.set_live(true);
    }

    /// The end of the log, up to [`BACKLOG_BYTES`], read as backlog; then live.
    fn read_backlog(&mut self, mut file: File, meta: &std::fs::Metadata) {
        let len = meta.len();
        let start = len.saturating_sub(BACKLOG_BYTES);
        self.file_id = Some(file_identity(meta));
        self.fold.set_live(false);
        self.skipping_long_line = start > 0;
        if start > 0 {
            self.prescan_todos(&mut file, start, len);
        }
        if file.seek(SeekFrom::Start(start)).is_ok() {
            let mut bytes = Vec::with_capacity((len - start) as usize);
            if file.take(len - start).read_to_end(&mut bytes).is_ok() {
                self.take_bytes(&bytes);
            }
        }
        self.offset = len;
        self.fold.set_live(true);
    }

    /// Feeds the to-do markers' lines that start before `start` (where the backlog begins) to the
    /// to-do fold, reading at most [`TODO_PRESCAN_BYTES`] back. The line the backlog cuts is read
    /// whole here (the backlog skips it).
    fn prescan_todos(&mut self, file: &mut File, start: u64, len: u64) {
        const CHUNK: usize = 4 * 1024 * 1024;
        const MAX_CARRY: usize = 8 * 1024 * 1024;
        let from = start.saturating_sub(TODO_PRESCAN_BYTES);
        let until = len.min(start + 1024 * 1024);
        if file.seek(SeekFrom::Start(from)).is_err() {
            return;
        }
        let mut reader = file.take(until - from);
        let mut carry: Vec<u8> = Vec::new();
        // Starting mid-file: the first line is cut, skip it.
        let mut skip_first = from > 0;
        let mut too_long = false;
        let mut pos = from;
        let mut line_start = from;
        let mut buf = vec![0u8; CHUNK];
        loop {
            let n = match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            let mut rest = &buf[..n];
            while let Some(nl) = rest.iter().position(|b| *b == b'\n') {
                let (head, tail) = rest.split_at(nl);
                rest = &tail[1..];
                let starts_before = line_start < start;
                if !skip_first && !too_long && starts_before {
                    if carry.is_empty() {
                        if let Ok(text) = std::str::from_utf8(head) {
                            self.fold.feed_todos_line(text);
                        }
                    } else {
                        carry.extend_from_slice(head);
                        if let Ok(text) = std::str::from_utf8(&carry) {
                            self.fold.feed_todos_line(text);
                        }
                    }
                }
                carry.clear();
                skip_first = false;
                too_long = false;
                pos += nl as u64 + 1;
                line_start = pos;
                if line_start >= start {
                    return;
                }
            }
            pos += rest.len() as u64;
            if !skip_first && !too_long {
                if carry.len() + rest.len() > MAX_CARRY {
                    carry.clear();
                    too_long = true;
                } else {
                    carry.extend_from_slice(rest);
                }
            }
        }
    }

    fn read_appended(&mut self) {
        let Some(path) = self.path.clone() else {
            return;
        };
        let Ok(mut file) = File::open(&path) else {
            return;
        };
        let Ok(meta) = file.metadata() else { return };
        let id = file_identity(&meta);
        let len = meta.len();
        if self.file_id.is_none() {
            // The log appeared since the tail attached: all of it is new.
            self.file_id = Some(id);
            self.offset = 0;
        } else if self.file_id != Some(id) || len < self.offset {
            // Replaced or truncated: start over on what it holds now.
            self.fold.reset();
            self.partial.clear();
            self.read_backlog(file, &meta);
            return;
        }
        if len == self.offset {
            return;
        }
        let mut start = self.offset;
        if len - start > MAX_APPEND_BYTES {
            // A burst too large to read whole: its end says how things stand.
            start = len - BACKLOG_BYTES;
            self.partial.clear();
            self.skipping_long_line = true;
        }
        if file.seek(SeekFrom::Start(start)).is_err() {
            return;
        }
        let mut bytes = Vec::with_capacity((len - start) as usize);
        if file.take(len - start).read_to_end(&mut bytes).is_err() {
            return;
        }
        self.offset = start + bytes.len() as u64;
        self.take_bytes(&bytes);
    }

    /// Feeds complete lines; keeps an unfinished last line for the next read.
    fn take_bytes(&mut self, bytes: &[u8]) {
        let mut rest = bytes;
        while let Some(nl) = rest.iter().position(|b| *b == b'\n') {
            let (head, tail) = rest.split_at(nl);
            rest = &tail[1..];
            if self.skipping_long_line {
                self.skipping_long_line = false;
                self.partial.clear();
                continue;
            }
            if self.partial.is_empty() {
                self.feed_bytes(head);
            } else {
                let mut line = std::mem::take(&mut self.partial);
                line.extend_from_slice(head);
                self.feed_bytes(&line);
            }
        }
        if !self.skipping_long_line {
            if self.partial.len() + rest.len() > MAX_LINE_BYTES {
                self.partial.clear();
                self.skipping_long_line = true;
            } else {
                self.partial.extend_from_slice(rest);
            }
        }
    }

    fn feed_bytes(&mut self, line: &[u8]) {
        if let Ok(text) = std::str::from_utf8(line) {
            self.fold.feed_line(text);
        }
    }
}

#[cfg(unix)]
fn file_identity(meta: &std::fs::Metadata) -> (u64, u64) {
    use std::os::unix::fs::MetadataExt;
    (meta.dev(), meta.ino())
}

#[cfg(not(unix))]
fn file_identity(meta: &std::fs::Metadata) -> (u64, u64) {
    // No inode: a log is told from another by when it was created.
    let created = meta
        .created()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    (0, created)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn user(text: &str) -> String {
        serde_json::json!({"type": "user", "isSidechain": false, "message": {"role": "user", "content": text}}).to_string()
    }

    fn assistant(stop: &str) -> String {
        serde_json::json!({"type": "assistant", "isSidechain": false, "message": {"id": "m1", "stop_reason": stop, "content": [{"type": "text", "text": "ok"}]}}).to_string()
    }

    fn temp_dir() -> PathBuf {
        // Tests run in parallel and the clock has microseconds on macOS: a counter keeps two
        // tests from sharing (and removing) one folder.
        static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!(
            "fugue-agents-claude-log-{}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A process whose `CLAUDE_CONFIG_DIR` is not set: Claude Code keeps its files in `~/.claude`.
    fn unset(_: i32) -> Option<Option<String>> {
        Some(None)
    }

    fn append(path: &Path, text: &str) {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        f.write_all(text.as_bytes()).unwrap();
    }

    #[test]
    fn a_prompt_opens_a_turn_and_end_turn_closes_it() {
        let mut fold = ClaudeLogFold::new();
        fold.set_live(true);
        fold.feed_line(&user("hello"));
        let f = fold.facts();
        assert_eq!(f.turn_open, Some(true));
        assert!(f.live_turn);
        assert_eq!(f.prompts, 1);
        assert_eq!(f.last_prompt_answered, Some(false));
        assert_eq!(
            f.last_prompt_sha256.as_deref(),
            Some(prompt_sha256("hello").as_str())
        );
        fold.feed_line(&assistant("tool_use"));
        assert_eq!(fold.facts().turn_open, Some(true));
        assert_eq!(fold.facts().last_prompt_answered, Some(true));
        fold.feed_line(&assistant("end_turn"));
        assert_eq!(fold.facts().turn_open, Some(false));
    }

    #[test]
    fn slash_commands_and_sidechains_are_not_turns() {
        let mut fold = ClaudeLogFold::new();
        fold.set_live(true);
        fold.feed_line(&user("<command-name>/model</command-name>"));
        fold.feed_line(&user(
            "<local-command-stdout>Set model</local-command-stdout>",
        ));
        let side =
            serde_json::json!({"type": "user", "isSidechain": true, "message": {"content": "sub"}})
                .to_string();
        fold.feed_line(&side);
        let f = fold.facts();
        assert_eq!(f.turn_open, None);
        assert_eq!(f.prompts, 0);
    }

    #[test]
    fn the_tail_reads_only_what_was_appended_and_follows_truncation() {
        let dir = temp_dir();
        let home = dir.join("home");
        let cwd = "/work/demo";
        let project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&project).unwrap();
        let log = project.join("s1.jsonl");
        append(
            &log,
            &format!("{}\n{}\n", user("old"), assistant("end_turn")),
        );
        let target = ClaudeLogTarget {
            home: home.clone(),
            pids: vec![4242],
            cwd: cwd.into(),
        };
        let mut tail = ClaudeLogTail::new();
        let first = tail.poll(&target, 0, &unset).unwrap();
        assert_eq!(first.turn_open, Some(false));
        assert!(!first.live_turn, "backlog is not live");
        assert_eq!(first.prompts, 1);
        assert_eq!(tail.poll(&target, 1000, &unset), None, "nothing new");

        // Half a line, then the rest.
        let line = user("new");
        let (a, b) = line.split_at(10);
        append(&log, a);
        assert_eq!(tail.poll(&target, 2000, &unset), None);
        append(&log, &format!("{b}\n"));
        let f = tail.poll(&target, 3000, &unset).unwrap();
        assert_eq!(f.turn_open, Some(true));
        assert!(f.live_turn);
        assert_eq!(f.prompts, 2);

        // Truncated and rewritten: start over on what it holds (backlog again).
        std::fs::write(&log, format!("{}\n", user("again"))).unwrap();
        let f = tail.poll(&target, 4000, &unset).unwrap();
        assert_eq!(f.prompts, 3);
        assert!(!f.live_turn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_todo_list_written_before_the_backlog_is_found_on_attach() {
        let dir = temp_dir();
        let home = dir.join("home");
        let cwd = "/work/todos";
        let project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&project).unwrap();
        let log = project.join("s1.jsonl");
        let todo_write = |status: &str| {
            serde_json::json!({"type": "assistant", "isSidechain": false, "message": {"id": "m0",
                "stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "toolu_0", "name": "TodoWrite",
                "input": {"todos": [{"content": "Plan it", "status": status, "activeForm": "Planning it"}]}}]}})
            .to_string()
        };
        append(
            &log,
            &format!("{}\n{}\n", user("start"), todo_write("in_progress")),
        );
        // Far more than the backlog after it, with an image-sized line among it.
        let bulk = user(&"y".repeat(64 * 1024));
        for _ in 0..((BACKLOG_BYTES as usize) / (64 * 1024) + 4) {
            append(&log, &format!("{bulk}\n"));
        }
        append(&log, &format!("{}\n", assistant("end_turn")));
        let target = ClaudeLogTarget {
            home: home.clone(),
            pids: vec![4242],
            cwd: cwd.into(),
        };
        let mut tail = ClaudeLogTail::new();
        tail.poll(&target, 0, &unset);
        let (session, list) = tail.todos_update().unwrap();
        assert_eq!(session, log.to_string_lossy());
        let list = list.expect("the list before the backlog");
        assert_eq!(list.items[0].text, "Plan it");
        assert!(tail.todos_update().is_none());

        // A later update, read live.
        append(&log, &format!("{}\n", todo_write("completed")));
        tail.poll(&target, 1000, &unset);
        let (_, list) = tail.todos_update().unwrap();
        assert_eq!(
            list.unwrap().items[0].status,
            fugue_protocol::TodoStatus::Completed
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_line_the_backlog_cuts_is_read_by_the_prescan() {
        let dir = temp_dir();
        let home = dir.join("home");
        let cwd = "/work/cut";
        let project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&project).unwrap();
        let log = project.join("s1.jsonl");
        let line = serde_json::json!({"type": "assistant", "isSidechain": false, "message": {"id": "m0",
            "stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "toolu_0", "name": "TodoWrite",
            "input": {"todos": [{"content": "Straddles", "status": "pending", "activeForm": "Straddling"}]}}],
            "pad": "z".repeat(1000)}})
        .to_string();
        // Make the backlog start in the middle of `line`.
        let tail_bytes = BACKLOG_BYTES as usize - line.len() / 2;
        let filler = user(&"f".repeat(1000));
        let mut after = String::new();
        while after.len() < tail_bytes {
            after.push_str(&filler);
            after.push('\n');
        }
        let cut = after.len() - tail_bytes;
        append(&log, &format!("{}\n{}\n{}", user("x"), line, &after[cut..]));
        let target = ClaudeLogTarget {
            home: home.clone(),
            pids: vec![4242],
            cwd: cwd.into(),
        };
        let mut tail = ClaudeLogTail::new();
        tail.poll(&target, 0, &unset);
        let (_, list) = tail.todos_update().unwrap();
        assert_eq!(list.expect("the cut line").items[0].text, "Straddles");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_conversation_parked_in_a_background_job_is_read_from_the_jobs_log() {
        let home = temp_dir();
        let cwd = "/Users/demo/repos/demo-app";
        let sessions = home.join(".claude/sessions");
        let project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::create_dir_all(&project).unwrap();
        let started = "11111111-0000-4000-8000-000000000001";
        let job_session = "9abc0def-0000-4000-8000-000000000002";
        std::fs::write(project.join(format!("{started}.jsonl")), "").unwrap();
        std::fs::write(project.join(format!("{job_session}.jsonl")), "").unwrap();
        std::fs::write(
            sessions.join("2000000101.json"),
            format!(r#"{{"pid":2000000101,"sessionId":"{started}","cwd":"{cwd}","kind":"interactive","parkedJobId":"9abc0def"}}"#),
        )
        .unwrap();
        // The job's own process holds the session that grows.
        std::fs::write(
            sessions.join("2000000102.json"),
            format!(r#"{{"pid":2000000102,"sessionId":"{job_session}","cwd":"{cwd}","kind":"bg","jobId":"9abc0def"}}"#),
        )
        .unwrap();
        assert_eq!(
            claude_registered_log(&home, &[2000000101], &unset),
            Some(project.join(format!("{job_session}.jsonl")))
        );

        // The job's process gone: its log, named after the job.
        std::fs::remove_file(sessions.join("2000000102.json")).unwrap();
        assert_eq!(
            claude_registered_log(&home, &[2000000101], &unset),
            Some(project.join(format!("{job_session}.jsonl")))
        );

        // Neither found: the session the terminal registered.
        std::fs::remove_file(project.join(format!("{job_session}.jsonl"))).unwrap();
        assert_eq!(
            claude_registered_log(&home, &[2000000101], &unset),
            Some(project.join(format!("{started}.jsonl")))
        );

        // A Claude Code with its own config folder parks its conversation there too.
        let own = home.join("claude-own");
        let own_sessions = own.join("sessions");
        let own_project = claude_project_dir_in(&own, cwd);
        std::fs::create_dir_all(&own_sessions).unwrap();
        std::fs::create_dir_all(&own_project).unwrap();
        std::fs::write(
            own_sessions.join("2000000103.json"),
            format!(r#"{{"pid":2000000103,"sessionId":"{started}","cwd":"{cwd}","kind":"interactive","parkedJobId":"9abc0def"}}"#),
        )
        .unwrap();
        std::fs::write(
            own_sessions.join("2000000104.json"),
            format!(r#"{{"pid":2000000104,"sessionId":"{job_session}","cwd":"{cwd}","kind":"bg","jobId":"9abc0def"}}"#),
        )
        .unwrap();
        let own_dir = own.to_string_lossy().into_owned();
        let env = move |_: i32| Some(Some(own_dir.clone()));
        assert_eq!(
            claude_registered_log(&home, &[2000000103], &env),
            Some(own_project.join(format!("{job_session}.jsonl")))
        );
        std::fs::remove_dir_all(&home).ok();
    }

    #[test]
    fn the_registered_session_wins_and_a_new_log_is_live() {
        let dir = temp_dir();
        let home = dir.join("home");
        let cwd = "/work/reg";
        let project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&project).unwrap();
        std::fs::create_dir_all(home.join(".claude/sessions")).unwrap();
        append(
            &project.join("other.jsonl"),
            &format!("{}\n", user("someone else")),
        );
        std::fs::write(
            home.join(".claude/sessions/4242.json"),
            serde_json::json!({"sessionId": "mine", "cwd": cwd}).to_string(),
        )
        .unwrap();
        let target = ClaudeLogTarget {
            home: home.clone(),
            pids: vec![4242],
            cwd: cwd.into(),
        };
        let mut tail = ClaudeLogTail::new();
        // Registered but not written yet: no facts from the other tab's log.
        assert_eq!(tail.poll(&target, 0, &unset), Some(LogFacts::default()));
        assert_eq!(tail.path(), Some(project.join("mine.jsonl").as_path()));
        append(&project.join("mine.jsonl"), &format!("{}\n", user("hi")));
        let f = tail.poll(&target, 1000, &unset).unwrap();
        assert_eq!(f.turn_open, Some(true));
        assert!(f.live_turn, "a log written while watched is live");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn the_config_dir_follows_claude_config_dir_as_the_app_reads_it() {
        let home = Path::new("/Users/u");
        let dir = |value: Option<&str>| claude_config_dir(home, value);
        assert_eq!(dir(None), PathBuf::from("/Users/u/.claude"));
        assert_eq!(dir(Some("  ")), PathBuf::from("/Users/u/.claude"));
        assert_eq!(dir(Some("~")), PathBuf::from("/Users/u"));
        assert_eq!(dir(Some("~/work/.claude/")), PathBuf::from("/Users/u/work/.claude"));
        assert_eq!(dir(Some(" /opt/claude/./x/../cfg ")), PathBuf::from("/opt/claude/cfg"));
        assert_eq!(dir(Some("cfg/claude")), PathBuf::from("/Users/u/cfg/claude"));
    }

    /// A Claude Code started with its own config folder (`CLAUDE_CONFIG_DIR=… claude`, or through
    /// a wrapper) registers and logs there. It is found there by its own environment; another
    /// session's newer log in `~/.claude/projects/<cwd>` is never taken for it, also not while
    /// it has not registered.
    #[test]
    fn a_session_is_found_in_its_processes_own_config_dir_and_never_another_sessions_log() {
        let dir = temp_dir();
        let home = dir.join("home");
        let custom = dir.join("elsewhere").join("claude-work");
        let cwd = "/work/own-config";
        let (shell, claude) = (4100, 4243);
        let own_project = claude_project_dir_in(&custom, cwd);
        std::fs::create_dir_all(&own_project).unwrap();
        std::fs::create_dir_all(custom.join("sessions")).unwrap();
        let mine = own_project.join("mine.jsonl");
        append(&mine, &format!("{}\n", user("mine")));
        std::fs::write(
            custom.join(format!("sessions/{claude}.json")),
            serde_json::json!({"sessionId": "mine", "cwd": cwd}).to_string(),
        )
        .unwrap();
        // Another session in the same folder under ~/.claude, written after ours.
        let default_project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&default_project).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        append(&default_project.join("other.jsonl"), &format!("{}\n", user("someone else")));

        // The shell's environment has no CLAUDE_CONFIG_DIR; Claude Code's own has it.
        let custom_var = custom.to_string_lossy().into_owned();
        let env = move |pid: i32| Some((pid == claude).then(|| custom_var.clone()));
        let pids = [shell, claude];
        assert_eq!(locate_claude_log(&home, &pids, cwd, &env), ClaudeLogSource::Registered(mine.clone()));
        assert_eq!(claude_registered_log(&home, &pids, &env), Some(mine.clone()));
        assert_eq!(claude_log(&home, &pids, cwd, &env), Some(mine.clone()));
        let target = ClaudeLogTarget { home: home.clone(), pids: pids.to_vec(), cwd: cwd.into() };
        let mut tail = ClaudeLogTail::new();
        let facts = tail.poll(&target, 0, &env).unwrap();
        assert_eq!(tail.path(), Some(mine.as_path()));
        assert_eq!(facts.last_prompt_sha256.as_deref(), Some(prompt_sha256("mine").as_str()));

        // Not registered (yet) in its own folder, which keeps a registry: no log at all, neither
        // the other session's nor its own folder's newest.
        std::fs::remove_file(custom.join(format!("sessions/{claude}.json"))).unwrap();
        assert_eq!(locate_claude_log(&home, &pids, cwd, &env), ClaudeLogSource::Unknown);
        assert_eq!(claude_log(&home, &pids, cwd, &env), None);
        let facts = tail.poll(&target, 1000, &env).unwrap();
        assert_eq!(tail.path(), None);
        assert_eq!(facts.last_prompt_sha256, None, "nothing read from any log");

        // A registration for its pid under ~/.claude is another (ended) process's, not its own.
        std::fs::create_dir_all(home.join(".claude/sessions")).unwrap();
        std::fs::write(
            home.join(format!(".claude/sessions/{claude}.json")),
            serde_json::json!({"sessionId": "other", "cwd": cwd}).to_string(),
        )
        .unwrap();
        assert_eq!(claude_registered_log(&home, &pids, &env), None);
        assert_eq!(claude_log(&home, &pids, cwd, &env), None);
        // A process whose environment cannot be read is looked up in ~/.claude.
        let unreadable = |_: i32| None;
        assert_eq!(
            claude_registered_log(&home, &pids, &unreadable),
            Some(default_project.join("other.jsonl"))
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The project's newest log stands in only for a Claude Code that keeps no registry, and only
    /// in the one config folder all its processes use.
    #[test]
    fn the_newest_log_stands_in_only_without_a_registry_in_the_processes_own_folder() {
        let dir = temp_dir();
        let home = dir.join("home");
        let custom = dir.join("old-claude");
        let cwd = "/work/old";
        let own_project = claude_project_dir_in(&custom, cwd);
        std::fs::create_dir_all(&own_project).unwrap();
        append(&own_project.join("old-own.jsonl"), &format!("{}\n", user("ours")));
        let default_project = claude_project_dir(&home, cwd);
        std::fs::create_dir_all(&default_project).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        append(&default_project.join("newer-default.jsonl"), &format!("{}\n", user("not ours")));
        let custom_var = custom.to_string_lossy().into_owned();
        let pids = [4100, 4243];

        // Every process uses the custom folder, which has no `sessions/`: its project's newest.
        let all_custom = {
            let v = custom_var.clone();
            move |_: i32| Some(Some(v.clone()))
        };
        assert_eq!(locate_claude_log(&home, &pids, cwd, &all_custom), ClaudeLogSource::Unregistered(own_project.clone()));
        assert_eq!(claude_log(&home, &pids, cwd, &all_custom), Some(own_project.join("old-own.jsonl")));
        // The processes disagree on their folder: nothing.
        let shell_default = {
            let v = custom_var.clone();
            move |pid: i32| Some((pid == 4243).then(|| v.clone()))
        };
        assert_eq!(locate_claude_log(&home, &pids, cwd, &shell_default), ClaudeLogSource::Unknown);
        // A shell whose environment macOS withholds is left out; with no environment read at all,
        // nothing.
        let shell_unknown = {
            let v = custom_var.clone();
            move |pid: i32| (pid == 4243).then(|| Some(v.clone()))
        };
        assert_eq!(locate_claude_log(&home, &pids, cwd, &shell_unknown), ClaudeLogSource::Unregistered(own_project.clone()));
        assert_eq!(locate_claude_log(&home, &pids, cwd, &|_: i32| None), ClaudeLogSource::Unknown);
        assert_eq!(locate_claude_log(&home, &[], cwd, &all_custom), ClaudeLogSource::Unknown, "no process");
        assert_eq!(locate_claude_log(&home, &pids, "", &all_custom), ClaudeLogSource::Unknown, "no folder");
        // Once the folder keeps a registry, an unregistered process gets nothing.
        std::fs::create_dir_all(custom.join("sessions")).unwrap();
        assert_eq!(locate_claude_log(&home, &pids, cwd, &all_custom), ClaudeLogSource::Unknown);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
