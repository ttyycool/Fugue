use crate::turn_images::TurnImage;
pub use fugue_agents::logs::claude::{
    claude_pending_question, PendingQuestion, PendingQuestionItem, PendingQuestionOption,
};
use fugue_agents::logs::claude::{claude_log, locate_claude_log, newest_jsonl, ClaudeLogSource, CLAUDE_CONFIG_DIR};
#[cfg(test)]
use fugue_agents::logs::claude::{claude_registered_log, encode_claude_project_dir};
use fugue_protocol::{BlockSnapshot, Phase};
use crate::codex_lookup::{codex_agent, codex_data_dir, codex_rollout_fallback, located_rollout};
use fugue_pty::{locate_agent_session_from_process, AgentSessionHint};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock, Weak};
use std::time::UNIX_EPOCH;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileStamp {
    len: u64,
    mtime_nanos: u128,
    ino: u64,
}

fn file_stamp(path: &Path) -> Option<FileStamp> {
    let meta = std::fs::metadata(path).ok()?;
    let mtime_nanos = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    #[cfg(unix)]
    let ino = {
        use std::os::unix::fs::MetadataExt;
        meta.ino()
    };
    #[cfg(not(unix))]
    let ino = 0;
    Some(FileStamp {
        len: meta.len(),
        mtime_nanos,
        ino,
    })
}

struct StampCache<T: Clone> {
    max_entries: usize,
    entries: Mutex<HashMap<PathBuf, (FileStamp, T)>>,
}

impl<T: Clone> StampCache<T> {
    fn new(max_entries: usize) -> Self {
        Self {
            max_entries,
            entries: Mutex::new(HashMap::new()),
        }
    }

    fn get_or_compute(&self, path: &Path, compute: impl FnOnce() -> T) -> T {
        let Some(stamp) = file_stamp(path) else {
            return compute();
        };
        if let Some((cached_stamp, val)) = self.entries.lock().get(path) {
            if *cached_stamp == stamp {
                return val.clone();
            }
        }
        let val = compute();
        let mut guard = self.entries.lock();
        if guard.len() >= self.max_entries && !guard.contains_key(path) {
            guard.clear();
        }
        guard.insert(path.to_path_buf(), (stamp, val.clone()));
        val
    }
}

/// Read up to the last `max_lines` complete lines from the trailing `max_bytes` of `path`,
/// returning `(byte_offset_from_file_start, line_text)` for each line.
/// Avoids reading multi-hundred-MB logs from byte 0.
pub(crate) fn read_tail_lines_with_offsets(
    path: &Path,
    max_lines: usize,
    max_bytes: u64,
) -> Option<Vec<(u64, String)>> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len == 0 {
        return Some(Vec::new());
    }
    let start = len.saturating_sub(max_bytes);
    if start > 0 {
        file.seek(SeekFrom::Start(start)).ok()?;
    }
    let mut buf = Vec::with_capacity((len - start) as usize);
    file.read_to_end(&mut buf).ok()?;

    let mut lines: Vec<(u64, String)> = Vec::new();
    let mut cursor: usize = 0;
    if start > 0 {
        // Drop the first partial line that begins before `start`.
        match buf.iter().position(|&b| b == b'\n') {
            Some(pos) => cursor = pos + 1,
            None => return Some(Vec::new()),
        }
    }

    while cursor < buf.len() {
        let line_start = cursor;
        let line_end = match buf[cursor..].iter().position(|&b| b == b'\n') {
            Some(rel) => {
                cursor += rel + 1;
                line_start + rel
            }
            None => {
                cursor = buf.len();
                buf.len()
            }
        };
        let mut slice = &buf[line_start..line_end];
        if slice.ends_with(b"\r") {
            slice = &slice[..slice.len() - 1];
        }
        let offset = start + line_start as u64;
        lines.push((offset, String::from_utf8_lossy(slice).into_owned()));
    }

    if lines.len() > max_lines {
        let drain_end = lines.len() - max_lines;
        lines.drain(..drain_end);
    }
    Some(lines)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentActivityState {
    Idle,
    Working,
    WaitingForUser,
    Done,
    Error,
}

impl From<Phase> for AgentActivityState {
    /// The server's activity phase as Feishu cards and `block.transcript` show it.
    fn from(phase: Phase) -> Self {
        match phase {
            Phase::Idle => Self::Idle,
            Phase::Working => Self::Working,
            Phase::Blocked => Self::WaitingForUser,
            Phase::Done => Self::Done,
            Phase::Error => Self::Error,
        }
    }
}

impl AgentActivityState {
    pub fn label(&self) -> &'static str {
        match self {
            Self::Idle => "Idle",
            Self::Working => "Working",
            Self::WaitingForUser => "Waiting for input",
            Self::Done => "Done",
            Self::Error => "Error",
        }
    }

    pub fn header_template(&self) -> &'static str {
        match self {
            Self::Working => "blue",
            Self::WaitingForUser => "orange",
            Self::Done => "green",
            Self::Error => "red",
            Self::Idle => "grey",
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolSummary {
    pub name: String,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DualTrackSnapshot {
    pub agent_name: String,
    pub activity: AgentActivityState,
    pub thinking: Option<String>,
    pub tools: Vec<ToolSummary>,
    pub response_markdown: String,
    pub viewport_tail: String,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_question: Option<PendingQuestion>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TranscriptTurnKind {
    User,
    Assistant,
    Command,
    System,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TranscriptTurn {
    pub id: String,
    pub kind: TranscriptTurnKind,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thinking: Option<String>,
    #[serde(default)]
    pub tools: Vec<ToolSummary>,
    /// What the agent did in this turn, in order: thinking, tool calls and text interleaved.
    /// Empty for sources that only yield the summary fields above.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub steps: Vec<TimelineStep>,
    /// Images a user's prompt carried: hash, type and size only. A client fetches the bytes of
    /// the ones it shows with `block.turn_image`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<TurnImage>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TimelineStepKind {
    Thinking,
    Tool,
    Commentary,
    Text,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimelineStep {
    pub id: String,
    pub kind: TimelineStepKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<ToolSummary>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApprovalChoice {
    pub label: String,
    pub sequence: String,
    pub is_primary: bool,
    pub is_danger: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApprovalPrompt {
    pub message: String,
    pub choices: Vec<ApprovalChoice>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalStateSnapshot {
    pub objective: String,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StructuredTranscriptSnapshot {
    pub agent_name: String,
    pub activity: AgentActivityState,
    pub source: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    /// The conversation's id where it is not read from a log (`source_path`): the thread of a
    /// CLI attached to the server's app-server. A handoff to another agent names it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub approval: Option<ApprovalPrompt>,
    pub turns: Vec<TranscriptTurn>,
    pub viewport_tail: String,
    /// A question Claude Code asks in the terminal (AskUserQuestion) that nobody answered yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_question: Option<PendingQuestion>,
    /// Active, paused, or completed `/goal` state (Cursor CLI `CreateGoal` / `UpdateGoal`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal_state: Option<GoalStateSnapshot>,
}

pub fn detect_agent_name(program_name: &str, title: &str) -> String {
    let combined = format!("{} {}", program_name, title).to_lowercase();
    if combined.contains("claude") {
        "Claude Code".to_string()
    } else if combined.contains("codex") {
        "Codex".to_string()
    } else if combined.contains("trae") {
        "TRAE".to_string()
    } else if combined.contains("agy") || combined.contains("antigravity") {
        "Antigravity".to_string()
    } else if combined.contains("cursor") {
        "Cursor".to_string()
    } else if !program_name.is_empty() {
        program_name.to_string()
    } else {
        "Terminal".to_string()
    }
}

/// Extracts structured Dual-Track state:
/// - Track A: reads the agent's local transcript (JSONL/SQLite) when locatable.
/// - Track B: falls back to cleaned VT viewport output and OSC 7501 status records.
pub fn extract_dual_track(block: &BlockSnapshot, viewport_plain: &str) -> DualTrackSnapshot {
    let agent_name = detect_agent_name(&block.program_name, &block.title);
    let server_activity = server_activity(block);
    let mut activity = server_activity.unwrap_or_else(|| infer_activity_from_statuses(block));
    let cleaned_viewport = clean_viewport(viewport_plain, 40);
    let live_cursor_q = if block.exited.is_none() {
        cursor_pending_question_on_screen(viewport_plain)
    } else {
        None
    };

    // Attempt Track A from open process descriptors (Codex / Antigravity / Cursor) or Claude projects dir
    if let Some(track_a) = try_extract_track_a(block) {
        let pending_q = live_cursor_q.or_else(|| {
            if block.exited.is_some() {
                return None;
            }
            if track_a.source == "track_a_claude" {
                if let Some(home) = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")) {
                    let pids = claude_process_pids(block);
                    if let Some(log) = claude_log(&PathBuf::from(home), &pids, &block.cwd, &process_claude_config_dir) {
                        return claude_pending_question_in_log(&log);
                    }
                }
            }
            None
        });
        // The question stays on the card (it is answered there); the phase is the server's
        // when it resolves one (activity.v1), else the legacy fold.
        if server_activity.is_some() {
        } else if pending_q.is_some() {
            activity = AgentActivityState::WaitingForUser;
        } else if activity == AgentActivityState::Idle {
            activity = track_a.activity;
        }
        return DualTrackSnapshot {
            agent_name,
            activity,
            thinking: track_a.thinking,
            tools: track_a.tools,
            response_markdown: track_a.response_markdown,
            viewport_tail: cleaned_viewport,
            source: track_a.source,
            pending_question: pending_q,
        };
    }

    if server_activity.is_some() {
    } else if live_cursor_q.is_some() {
        activity = AgentActivityState::WaitingForUser;
    } else if activity == AgentActivityState::Idle {
        activity = infer_activity_from_viewport(&cleaned_viewport, block.exited);
    }

    DualTrackSnapshot {
        agent_name,
        activity,
        thinking: None,
        tools: Vec::new(),
        response_markdown: String::new(),
        viewport_tail: cleaned_viewport,
        source: "track_b_viewport".to_string(),
        pending_question: live_cursor_q,
    }
}

/// The activity the server resolved for the block (`activity.v1`): the same state every client
/// shows. None from a server that predates it; then the legacy fold below decides.
pub fn server_activity(block: &BlockSnapshot) -> Option<AgentActivityState> {
    block.activity.as_ref().map(|a| a.phase.into())
}

/// Legacy fold for a block without server activity.
fn infer_activity_from_statuses(block: &BlockSnapshot) -> AgentActivityState {
    // Program status priorities: 3 waiting, 4 error, 1 working, 2 done, 0 idle
    let mut best = AgentActivityState::Idle;
    for st in block.statuses.values() {
        match st.state {
            3 => return AgentActivityState::WaitingForUser,
            4 => best = AgentActivityState::Error,
            1 if best != AgentActivityState::Error => best = AgentActivityState::Working,
            2 if best == AgentActivityState::Idle => best = AgentActivityState::Done,
            _ => {}
        }
    }
    if block.exited.is_some() && best == AgentActivityState::Working {
        return AgentActivityState::Done;
    }
    best
}

/// Legacy screen words for a block without server activity.
fn infer_activity_from_viewport(viewport: &str, exited: Option<i32>) -> AgentActivityState {
    if let Some(code) = exited {
        return if code == 0 {
            AgentActivityState::Done
        } else {
            AgentActivityState::Error
        };
    }
    let tail_lower = viewport
        .lines()
        .rev()
        .take(6)
        .collect::<Vec<_>>()
        .join("\n")
        .to_lowercase();
    if tail_lower.contains("esc to interrupt")
        || tail_lower.contains("thinking")
        || tail_lower.contains("working")
        || tail_lower.contains("running")
    {
        return AgentActivityState::Working;
    }
    if tail_lower.contains("allow ") || tail_lower.contains("[y/n]") || tail_lower.contains("approve")
    {
        return AgentActivityState::WaitingForUser;
    }
    AgentActivityState::Idle
}

/// The end of a screen as a conversation carries it (`viewport_tail`).
pub fn viewport_tail(screen: &str) -> String {
    clean_viewport(screen, 80)
}

pub fn clean_viewport(raw: &str, max_lines: usize) -> String {
    let lines: Vec<&str> = raw
        .lines()
        .map(|l| l.trim_end())
        .filter(|l| !l.trim().is_empty())
        .collect();
    let start = lines.len().saturating_sub(max_lines);
    let mut joined = lines[start..].join("\n");
    if joined.len() > 3500 {
        let mut idx = joined.len() - 3500;
        while !joined.is_char_boundary(idx) && idx < joined.len() {
            idx += 1;
        }
        joined = format!("…\n{}", &joined[idx..]);
    }
    joined
}

#[derive(Clone)]
struct TrackAResult {
    activity: AgentActivityState,
    thinking: Option<String>,
    tools: Vec<ToolSummary>,
    response_markdown: String,
    source: String,
}

/// What `/status` shows of a conversation (the latest reply, the thinking before it and the tools
/// run since the last prompt): from the turns every other reader shows (`try_extract_structured_turns`).
fn try_extract_track_a(block: &BlockSnapshot) -> Option<TrackAResult> {
    if let Some((source, _, turns)) = try_extract_structured_turns(block) {
        return track_a_summary(source, &turns);
    }
    // Antigravity's older store (`conversations/<id>.db`) when it has no transcript, which Deck
    // does not read.
    let hint = locate_agent_session_from_process(&block.program_name, block.pid, block.foreground_group)?;
    if hint.agent != "agy" {
        return None;
    }
    let db = PathBuf::from(&hint.data_dir)
        .join("conversations")
        .join(format!("{}.db", hint.session_id));
    if db.exists() {
        parse_antigravity_sqlite(&db)
    } else {
        None
    }
}

/// The latest reply, the thinking before it and the tools run since the last prompt.
fn track_a_summary(source: String, turns: &[TranscriptTurn]) -> Option<TrackAResult> {
    let since = turns
        .iter()
        .rposition(|t| t.kind == TranscriptTurnKind::User)
        .map_or(0, |i| i + 1);
    let mut thinking: Option<String> = None;
    let mut tools: Vec<ToolSummary> = Vec::new();
    let mut response = String::new();
    for turn in turns[since..].iter().filter(|t| t.kind == TranscriptTurnKind::Assistant) {
        if let Some(text) = turn.thinking.as_deref().filter(|t| !t.trim().is_empty()) {
            thinking = Some(truncate_chars(text, 600));
        }
        for step in &turn.steps {
            match step.kind {
                TimelineStepKind::Thinking => {
                    if let Some(text) = step.text.as_deref().filter(|t| !t.trim().is_empty()) {
                        thinking = Some(truncate_chars(text, 600));
                    }
                }
                TimelineStepKind::Tool if turn.tools.is_empty() => {
                    if let Some(tool) = &step.tool {
                        tools.push(ToolSummary { name: tool.name.clone(), detail: String::new() });
                    }
                }
                _ => {}
            }
        }
        tools.extend(turn.tools.iter().map(|t| ToolSummary { name: t.name.clone(), detail: String::new() }));
        if !turn.text.trim().is_empty() {
            response = turn.text.clone();
        }
    }
    if response.is_empty() && thinking.is_none() && tools.is_empty() {
        return None;
    }
    let skip = tools.len().saturating_sub(8);
    Some(TrackAResult {
        activity: AgentActivityState::Done,
        thinking,
        tools: tools.into_iter().skip(skip).collect(),
        response_markdown: truncate_chars(&response, 3000),
        source,
    })
}

/// The rollout log of the Codex / TRAE thread a terminal shows: the one a process of it holds open,
/// else the one its title names (always so on Windows, where the server cannot list a process's
/// open files), else the one the managed app-server daemon it is attached to holds for it (see
/// `codex_lookup`).
///
/// A side chat's thread (`/btw`) stands for the conversation it was opened from.
fn codex_rollout(block: &BlockSnapshot, hint: Option<&AgentSessionHint>) -> Option<PathBuf> {
    codex_shown_rollout(block, hint).map(crate::codex_lookup::main_rollout)
}

/// The rollout log of the conversation in a Codex / TRAE terminal, side chats left out.
pub fn codex_conversation_log(block: &BlockSnapshot) -> Option<PathBuf> {
    let hint = locate_agent_session_from_process(&block.program_name, block.pid, block.foreground_group);
    codex_rollout(block, hint.as_ref())
}

fn codex_shown_rollout(block: &BlockSnapshot, hint: Option<&AgentSessionHint>) -> Option<PathBuf> {
    if let Some(hint) = hint.filter(|h| h.agent == "codex" || h.agent == "traex") {
        let sessions_dir = PathBuf::from(&hint.data_dir).join("sessions");
        if let Some(jsonl) = find_file_containing(&sessions_dir, &hint.session_id, ".jsonl") {
            return Some(jsonl);
        }
    }
    let agent = codex_agent(block)?;
    let data_dir = codex_data_dir(agent, |name| std::env::var_os(name))?;
    codex_rollout_fallback(&data_dir, &block.title, &block.cwd)
        .or_else(|| located_rollout(block, &data_dir))
}

/// The model provider the Codex in `block` runs its thread on; None for another agent, and before
/// the thread has a log (a new Codex, until its first prompt).
pub fn codex_block_provider(block: &BlockSnapshot) -> Option<String> {
    if codex_agent(block) != Some("codex") {
        return None;
    }
    let hint = locate_agent_session_from_process(&block.program_name, block.pid, block.foreground_group);
    crate::codex_lookup::rollout_provider(&codex_rollout(block, hint.as_ref())?)
}

fn find_file_containing(dir: &PathBuf, needle: &str, suffix: &str) -> Option<PathBuf> {
    static PATH_CACHE: OnceLock<Mutex<HashMap<(PathBuf, String, String), PathBuf>>> =
        OnceLock::new();
    let cache = PATH_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let key = (dir.clone(), needle.to_string(), suffix.to_string());
    if let Some(hit) = cache.lock().get(&key).cloned() {
        if hit.exists() {
            return Some(hit);
        }
    }

    let mut stack = vec![dir.clone()];
    let mut steps = 0;
    while let Some(cur) = stack.pop() {
        steps += 1;
        if steps > 200 {
            break;
        }
        let Ok(rd) = std::fs::read_dir(cur) else {
            continue;
        };
        for entry in rd.flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
            } else if let Some(name) = path.file_name().and_then(|s| s.to_str()) {
                if name.contains(needle) && name.ends_with(suffix) {
                    let mut guard = cache.lock();
                    if guard.len() >= 128 {
                        guard.clear();
                    }
                    guard.insert(key, path.clone());
                    return Some(path);
                }
            }
        }
    }
    None
}

fn parse_antigravity_sqlite(path: &PathBuf) -> Option<TrackAResult> {
    let conn = rusqlite::Connection::open_with_flags(
        path,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let mut stmt = conn
        .prepare("SELECT content FROM messages ORDER BY rowid DESC LIMIT 10")
        .ok()?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
    for text in rows.flatten() {
        if !text.trim().is_empty() {
            return Some(TrackAResult {
                activity: AgentActivityState::Done,
                thinking: None,
                tools: Vec::new(),
                response_markdown: truncate_chars(&text, 3000),
                source: "track_a_antigravity_db".to_string(),
            });
        }
    }
    None
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let count = s.chars().count();
    if count <= max_chars {
        s.to_string()
    } else {
        let prefix: String = s.chars().take(max_chars).collect();
        format!("{prefix}…")
    }
}

/// The longest message (an answer, a prompt) a structured transcript carries whole. Longer
/// ones are cut with a line that says so (Fugue Agents reads it, and finds a cut prompt by it),
/// never a bare "…" that reads as the message's own end.
const MESSAGE_TEXT_LIMIT: usize = 60_000;

fn truncate_message(s: &str) -> String {
    if s.len() <= MESSAGE_TEXT_LIMIT {
        return s.to_string();
    }
    let total = s.chars().count();
    if total <= MESSAGE_TEXT_LIMIT {
        return s.to_string();
    }
    let limit = MESSAGE_TEXT_LIMIT;
    let head: String = s.chars().take(limit).collect();
    format!("{head}\n\n…（消息太长，这里只显示了前 {limit} 字，共 {total} 字）")
}

/// Extracts a full multi-turn structured conversation transcript for desktop/mobile
/// agent GUIs (t3code / Paseo / Cindy style), reusing the same Track A (JSONL/SQLite)
/// and Track B (formatted terminal + OSC 7501 status) strategy as Feishu.
pub fn extract_structured_transcript(
    block: &BlockSnapshot,
    viewport_plain: &str,
) -> StructuredTranscriptSnapshot {
    let agent_name = detect_agent_name(&block.program_name, &block.title);
    let server_activity = server_activity(block);
    let mut activity = server_activity.unwrap_or_else(|| infer_activity_from_statuses(block));
    let cleaned_viewport = viewport_tail(viewport_plain);
    let approval = detect_approval_prompt(viewport_plain, &agent_name);

    if let Some((source, path, mut turns)) = try_extract_structured_turns(block) {
        if server_activity.is_none() && activity == AgentActivityState::Idle {
            activity = if approval.is_some() {
                AgentActivityState::WaitingForUser
            } else {
                infer_activity_from_viewport(&cleaned_viewport, block.exited)
            };
        }
        // Append live queued Cursor follow-ups from the `┌─ follow-ups ───┐` banner with the
        // `deck-queued-` prefix so remote Deck renders "排队中" and picks up live edits immediately.
        if source == "track_a_cursor" && block.exited.is_none() {
            if let Some(queued) = cursor_queued_messages_on_screen(viewport_plain) {
                for (idx, msg) in queued.into_iter().enumerate() {
                    let h = fnv1a_hex(&msg);
                    turns.push(TranscriptTurn {
                        id: format!("deck-queued-cursor-{idx}-{h}"),
                        kind: TranscriptTurnKind::User,
                        text: truncate_message(&msg),
                        thinking: None,
                        tools: Vec::new(),
                        steps: Vec::new(),
                        images: Vec::new(),
                    });
                }
            }
        }
        let pending_question = if block.exited.is_none() {
            if source == "track_a_claude" {
                claude_pending_question_in_log(&PathBuf::from(&path))
            } else if source == "track_a_cursor" {
                cursor_pending_question(Some(&PathBuf::from(&path)), viewport_plain)
            } else if source == "track_a_antigravity" {
                agy_pending_question_in_log(&PathBuf::from(&path))
            } else if source == "track_a_codex" {
                let kind = if agent_name == "TRAE" || block.program_name.to_lowercase().contains("trae") {
                    "traex"
                } else {
                    "codex"
                };
                codex_pending_question_in_log(&PathBuf::from(&path), kind)
            } else {
                None
            }
        } else {
            None
        };
        // An async question holds nothing up: an agent that works on is working.
        let held_up = pending_question
            .as_ref()
            .is_some_and(|q| activity != AgentActivityState::Working || !fugue_agents::codex_ask::is_async_picker(q.picker_kind.as_deref().unwrap_or("")));
        if server_activity.is_none() && held_up {
            activity = AgentActivityState::WaitingForUser;
        }
        let goal_state = if source == "track_a_cursor" {
            extract_cursor_goal_state(Some(&PathBuf::from(&path)), viewport_plain)
        } else {
            extract_cursor_goal_state(None, viewport_plain)
        };
        let effective_agent_name = if source == "track_a_cursor" {
            "Cursor".to_string()
        } else {
            agent_name
        };
        return StructuredTranscriptSnapshot {
            agent_name: effective_agent_name,
            activity,
            source,
            source_path: Some(path),
            conversation_id: None,
            approval: if pending_question.is_some() { None } else { approval },
            turns,
            viewport_tail: cleaned_viewport,
            pending_question,
            goal_state,
        };
    }

    let pending_question = if block.exited.is_none() {
        cursor_pending_question_on_screen(viewport_plain)
    } else {
        None
    };

    if server_activity.is_some() {
    } else if pending_question.is_some() {
        activity = AgentActivityState::WaitingForUser;
    } else if activity == AgentActivityState::Idle {
        activity = if approval.is_some() {
            AgentActivityState::WaitingForUser
        } else {
            infer_activity_from_viewport(&cleaned_viewport, block.exited)
        };
    }

    let turns = parse_viewport_into_turns(viewport_plain);
    let goal_state = extract_cursor_goal_state(None, viewport_plain);
    StructuredTranscriptSnapshot {
        agent_name,
        activity,
        source: "track_b_terminal".to_string(),
        source_path: None,
        conversation_id: None,
        approval: if pending_question.is_some() { None } else { approval },
        turns,
        viewport_tail: cleaned_viewport,
        pending_question,
        goal_state,
    }
}

/// The unanswered AskUserQuestion at the end of a Claude Code log (its last 512 KiB).
fn claude_pending_question_in_log(path: &PathBuf) -> Option<PendingQuestion> {
    static CACHE: OnceLock<StampCache<Option<PendingQuestion>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| StampCache::new(32));
    cache.get_or_compute(path, || {
        const TAIL: u64 = 512 * 1024;
        let mut file = File::open(path).ok()?;
        let len = file.metadata().ok()?.len();
        let start = len.saturating_sub(TAIL);
        file.seek(SeekFrom::Start(start)).ok()?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes).ok()?;
        let text = String::from_utf8_lossy(&bytes);
        let mut lines = text.lines();
        if start > 0 {
            // The first line read is the end of one that starts before the window.
            lines.next();
        }
        claude_pending_question(lines)
    })
}

/// What the agent asks the user to confirm, in its own words, with the keys most dialogs take. A
/// dialog whose choices are read is answered on the clients' card instead (`deck_cards::gate`,
/// Deck's `DeckAgentInterstitial`); this is for a client that has none.
fn detect_approval_prompt(screen: &str, agent_name: &str) -> Option<ApprovalPrompt> {
    use fugue_agents::screen::{approval, screen_lines};
    let lines = screen_lines(screen);
    // Claude Code asks with a dialog only: the words alone are its answer's.
    let asked = if agent_name == "Claude Code" { approval::with_choices(&lines) } else { approval::detect(&lines) }?;
    let yes_no = asked.choices.is_empty() && asked.message.to_lowercase().contains("[y/n]");
    let choice = |label: &str, sequence: &str, is_primary: bool, is_danger: bool| ApprovalChoice {
        label: label.to_string(),
        sequence: sequence.to_string(),
        is_primary,
        is_danger,
    };
    let mut choices = vec![choice("确认 (Enter)", "\r", !yes_no, false)];
    if asked.choices.is_empty() {
        choices.push(choice("允许 (y)", "y\r", yes_no, false));
    }
    choices.push(choice("取消 (Esc)", "\x1b", false, true));
    Some(ApprovalPrompt { message: asked.message, choices })
}

fn try_extract_structured_turns(block: &BlockSnapshot) -> Option<(String, String, Vec<TranscriptTurn>)> {
    let hint = locate_agent_session_from_process(
        &block.program_name,
        block.pid,
        block.foreground_group,
    );
    if let Some(jsonl) = codex_rollout(block, hint.as_ref()) {
        // As Deck: the rollout is the conversation, before it has a turn too.
        let turns = log_turns(DeckLog::Codex, &jsonl);
        return Some((
            "track_a_codex".to_string(),
            jsonl.display().to_string(),
            turns.to_vec(),
        ));
    }
    if let Some(hint) = hint {
        if hint.agent == "agy" {
            let logs = PathBuf::from(&hint.data_dir)
                .join("brain")
                .join(&hint.session_id)
                .join(".system_generated")
                .join("logs");
            // As Deck: the full transcript, else the compact one (which cuts long replies); a log
            // with no turns yet is a new conversation, not the screen.
            //
            // The path is the reading's `source_path`, and the ids and offsets of its turns are
            // that file's (`deck_log::agy`). What keeps them across readings goes by it: Deck and
            // the web page start their kept turns afresh when it changes (`keepingEarlierTurns`,
            // `keeping` in palette.js), so turns of the two files are never mixed; a page of
            // earlier records (`deck_view`'s `before`) is read from the file named now. The Feishu
            // sync keeps user turn ids in memory only (`TranscriptFeed`), fixed again on each
            // start: a server that read the compact file before an upgrade neither replays nor
            // skips a turn when it reads the full one after
            // (fugue-feishu's `bridge::sync::tests::an_upgrade_onto_the_full_agy_log_neither_replays_nor_skips_turns`).
            let transcript = crate::deck_log::agy::log_path(&logs.join(fugue_agents::logs::agy::FULL_TRANSCRIPT));
            if transcript.is_file() {
                return Some((
                    "track_a_antigravity".to_string(),
                    transcript.display().to_string(),
                    log_turns(DeckLog::Agy, &transcript).to_vec(),
                ));
            }
            // The session agy holds has no log until its first prompt (right after `/clear`).
            if block.exited.is_none() {
                return Some(("track_a_antigravity".to_string(), String::new(), Vec::new()));
            }
        }
        if hint.agent == "cursor" {
            let store = PathBuf::from(&hint.data_dir);
            if store.exists() {
                return Some((
                    "track_a_cursor".to_string(),
                    store.display().to_string(),
                    log_turns(DeckLog::Cursor, &store).to_vec(),
                ));
            }
        }
    }

    if is_claude_block(block) {
        if let Some(home) = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")) {
            // The conversation Claude Code runs now, which `/resume` and `/clear` change, in the
            // config folder of its own process (`CLAUDE_CONFIG_DIR`); not the project's newest
            // log, which can be another tab's. That one only for a Claude Code without a registry.
            let pids = claude_process_pids(block);
            match locate_claude_log(&PathBuf::from(home), &pids, &block.cwd, &process_claude_config_dir) {
                ClaudeLogSource::Registered(log) => {
                    let turns = log_turns(DeckLog::Claude, &log).to_vec();
                    return Some(("track_a_claude".to_string(), log.display().to_string(), turns));
                }
                ClaudeLogSource::Unregistered(dir) => {
                    if let Some(latest) = newest_jsonl(&dir) {
                        let turns = log_turns(DeckLog::Claude, &latest);
                        if !turns.is_empty() {
                            return Some((
                                "track_a_claude".to_string(),
                                latest.display().to_string(),
                                turns.to_vec(),
                            ));
                        }
                    }
                }
                ClaudeLogSource::Unknown => {}
            }
        }
    }
    unwritten_conversation(block, fugue_pty::read_process_argv)
        .map(|source| (source.to_string(), String::new(), Vec::new()))
}

/// The record source of a conversation the agent in `block` shows but has not written, as
/// Fugue Agents reads it (`DeckLocalTrackAReader`'s `.notWritten`): Codex, TRAE, Antigravity and
/// Cursor record a conversation only from its first prompt. Such a conversation is empty. The
/// screen (the banner, a model picker, the input box) is not a conversation: read as one, it
/// gave a new TRAE tab's Feishu topic the banner and each page of the model picker as cards
/// (user report 2026-12-18). None for an agent the server reads no record of: its screen is
/// all there is.
fn unwritten_conversation(block: &BlockSnapshot, argv: impl Fn(i32) -> Vec<String>) -> Option<&'static str> {
    if block.exited.is_some() {
        return None;
    }
    if codex_agent(block).is_some() {
        return Some("track_a_codex");
    }
    match block.agent.as_deref() {
        Some("agy") => Some("track_a_antigravity"),
        // Cursor opens a chat's store with the chat. One started on an earlier chat
        // (`--resume`) has a conversation the server has yet to find, not an empty one.
        Some("cursor") => {
            let resumes = argv(block.foreground_group).iter().any(|a| a == "--resume" || a == "resume");
            (!resumes).then_some("track_a_cursor")
        }
        _ => None,
    }
}

// MARK: - The agents' logs as Fugue Agents reads them

/// Which of Deck's readers a log is read with.
#[derive(Debug, Clone, Copy)]
enum DeckLog {
    Claude,
    Codex,
    Agy,
    Cursor,
}

/// How many of the latest turns a summary carries.
const MAX_SUMMARY_TURNS: usize = 40;

/// A log's latest turns as Fugue Agents reads them (`deck_log`), in this summary's shape: what the
/// Feishu topics, the relay, `/status`, `block.transcript` and Deck's own view
/// (`deck_log::deck_view`) show is one reading. The parse is `deck_log`'s, kept per log until the
/// file changes, so Deck and Feishu reading the same tab parse it once; the turns shaped from it
/// are kept beside it for as long as it is the current parse.
fn log_turns(kind: DeckLog, path: &Path) -> Arc<Vec<TranscriptTurn>> {
    type Entry = (Weak<crate::deck_log::ParsedLog>, Arc<Vec<TranscriptTurn>>);
    static SHAPED: OnceLock<Mutex<HashMap<PathBuf, Entry>>> = OnceLock::new();

    let parsed = match kind {
        DeckLog::Claude => crate::deck_log::claude_end(path),
        DeckLog::Codex => crate::deck_log::codex_end(path),
        DeckLog::Agy => crate::deck_log::agy::agy_end(path),
        DeckLog::Cursor => crate::deck_log::cursor::cursor_end(path),
    };
    let cache = SHAPED.get_or_init(|| Mutex::new(HashMap::new()));
    // The weak reference keeps the parse's allocation, so its address names that parse alone.
    if let Some((read, turns)) = cache.lock().get(path) {
        if std::ptr::eq(read.as_ptr(), Arc::as_ptr(&parsed)) {
            return turns.clone();
        }
    }
    let turns = Arc::new(shaped_turns(&parsed.turns));
    let mut guard = cache.lock();
    if guard.len() >= 64 && !guard.contains_key(path) {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), (Arc::downgrade(&parsed), turns.clone()));
    turns
}

/// Deck's turns (`deck_log::Turn`) as this summary's: the latest `MAX_SUMMARY_TURNS`.
fn shaped_turns(turns: &[crate::deck_log::Turn]) -> Vec<TranscriptTurn> {
    let tool = |t: &crate::deck_log::Tool| ToolSummary {
        name: t.name.clone(),
        detail: truncate_chars(&t.detail, 140),
    };
    let skip = turns.len().saturating_sub(MAX_SUMMARY_TURNS);
    turns[skip..]
        .iter()
        .filter_map(|t| {
            let kind = match t.kind {
                "user" => TranscriptTurnKind::User,
                "assistant" => TranscriptTurnKind::Assistant,
                "command" => TranscriptTurnKind::Command,
                "system" | "notice" => TranscriptTurnKind::System,
                _ => return None,
            };
            let steps = t
                .steps
                .iter()
                .filter_map(|step| {
                    let kind = match step.kind {
                        "thinking" => TimelineStepKind::Thinking,
                        "tool" => TimelineStepKind::Tool,
                        "commentary" => TimelineStepKind::Commentary,
                        "text" => TimelineStepKind::Text,
                        _ => return None,
                    };
                    Some(TimelineStep {
                        id: step.id.clone(),
                        kind,
                        text: step.text.clone(),
                        tool: step.tool.as_ref().map(tool),
                    })
                })
                .collect();
            Some(TranscriptTurn {
                id: t.id.clone(),
                kind,
                text: t.text.clone(),
                thinking: t.thinking.clone(),
                tools: t.tools.iter().map(tool).collect(),
                steps,
                images: t.images.clone(),
            })
        })
        .collect()
}

/// Tests' reading of a log, as `try_extract_structured_turns` reads it.
#[cfg(any(test, feature = "test-support"))]
pub fn log_turns_for_test(kind: &str, path: &Path) -> Option<Vec<TranscriptTurn>> {
    let kind = match kind {
        "claude" => DeckLog::Claude,
        "codex" => DeckLog::Codex,
        "agy" => DeckLog::Agy,
        _ => DeckLog::Cursor,
    };
    let turns = log_turns(kind, path);
    (!turns.is_empty()).then(|| turns.to_vec())
}

/// The processes a terminal's Claude Code may be: the foreground job's leader, the terminal's own
/// process, then the job's other members (Claude Code started by a wrapper that did not `exec`).
pub fn claude_process_pids(block: &BlockSnapshot) -> Vec<i32> {
    fugue_pty::job_pids(block.pid, block.foreground_group)
}

/// The session log of the conversation in a Claude Code terminal. None before its first message.
pub fn claude_conversation_log(block: &BlockSnapshot) -> Option<PathBuf> {
    let home = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE"))?;
    match locate_claude_log(&PathBuf::from(home), &claude_process_pids(block), &block.cwd, &process_claude_config_dir) {
        ClaudeLogSource::Registered(log) => log.is_file().then_some(log),
        ClaudeLogSource::Unregistered(dir) => newest_jsonl(&dir),
        ClaudeLogSource::Unknown => None,
    }
}

/// What process `pid`'s own environment says of `CLAUDE_CONFIG_DIR`, the folder that Claude Code
/// keeps its sessions and logs in (`fugue_agents::logs::claude::ConfigDirVar`).
pub fn process_claude_config_dir(pid: i32) -> Option<Option<String>> {
    fugue_pty::read_process_env_var(pid, CLAUDE_CONFIG_DIR)
}

/// A terminal running Claude Code. Claude Code renames its process after its version
/// ("2.1.339"), so the program name alone often does not say; the status its hooks report does.
fn is_claude_block(block: &BlockSnapshot) -> bool {
    block.program_name.to_lowercase().contains("claude")
        || block.statuses.values().any(|status| status.app == "claude-code")
}

/// Whether a Claude Code `thinking` block is a remark to the reader rather than a thought.
/// Claude Code (2.1.309-2.1.340 seen) records the short notes its model writes between tool
/// calls ("The tests pass; next I check …") as `thinking` blocks, while the model's own reasoning
/// is stored empty (signature only). Every non-empty one seen in 1,883 records across 19 versions
/// was such a note: at most 403 characters and ending with a blank line. A long block, or one
/// without that ending, stays a thought.
pub fn is_claude_interim_note(raw: &str) -> bool {
    let trimmed = raw.trim();
    !trimmed.is_empty() && raw.ends_with("\n\n") && trimmed.chars().count() <= 2000
}

/// The records of conversation branches a rewind left behind (Esc Esc in Claude Code). Claude
/// Code keeps them in the log: the prompt sent after the rewind starts a new branch from an
/// earlier record, and the conversation is the path from the newest record back through
/// `parentUuid`. A branch is left behind when it starts with a typed prompt and the
/// newest record is not in it; records sharing a parent for other reasons (parallel tool
/// results) stay. As Fugue Agents' reader on the Mac (`claudeAbandonedRecordIDs`).
pub(crate) fn claude_abandoned_record_ids(records: &[serde_json::Value]) -> std::collections::HashSet<String> {
    use std::collections::{HashMap, HashSet};
    let mut parents: HashMap<String, Option<String>> = HashMap::new();
    let mut prompts: HashSet<String> = HashSet::new();
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    let mut newest: Option<String> = None;
    for obj in records {
        let Some(uuid) = obj.get("uuid").and_then(|v| v.as_str()) else {
            continue;
        };
        if obj.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        let parent = obj
            .get("parentUuid")
            .and_then(|v| v.as_str())
            .or_else(|| obj.get("logicalParentUuid").and_then(|v| v.as_str()))
            .map(String::from);
        let is_prompt = obj.get("type").and_then(|v| v.as_str()) == Some("user")
            && obj.get("isMeta").and_then(|v| v.as_bool()) != Some(true)
            && match obj.pointer("/message/content") {
                Some(serde_json::Value::String(text)) => !text.is_empty(),
                Some(serde_json::Value::Array(blocks)) => {
                    let has = |kind: &str| {
                        blocks
                            .iter()
                            .any(|b| b.get("type").and_then(|t| t.as_str()) == Some(kind))
                    };
                    has("text") && !has("tool_result")
                }
                _ => false,
            };
        if is_prompt {
            prompts.insert(uuid.to_string());
        }
        if let Some(parent) = &parent {
            children
                .entry(parent.clone())
                .or_default()
                .push(uuid.to_string());
        }
        parents.insert(uuid.to_string(), parent);
        // The side chat's record is written beside the conversation, not at its end.
        if obj.get("pluginRow").is_none() {
            newest = Some(uuid.to_string());
        }
    }
    let mut abandoned = HashSet::new();
    let Some(newest) = newest else {
        return abandoned;
    };
    if !children.values().any(|kids| kids.len() > 1) {
        return abandoned;
    }
    let mut live = HashSet::new();
    let mut cursor = Some(newest);
    while let Some(id) = cursor {
        if !live.insert(id.clone()) {
            break;
        }
        cursor = parents.get(&id).cloned().flatten();
    }
    for kids in children.values().filter(|kids| kids.len() > 1) {
        for kid in kids {
            if live.contains(kid) || !prompts.contains(kid) {
                continue;
            }
            let mut stack = vec![kid.clone()];
            while let Some(id) = stack.pop() {
                if !abandoned.insert(id.clone()) {
                    continue;
                }
                if let Some(grandkids) = children.get(&id) {
                    stack.extend(grandkids.iter().cloned());
                }
            }
        }
    }
    abandoned
}

// MARK: - Cursor CLI (`store.db` + live `ask-question-form.tsx`)

fn decode_hex_bytes(hex: &str) -> Option<Vec<u8>> {
    let bytes = hex.trim().as_bytes();
    if bytes.len() % 2 != 0 {
        return None;
    }
    let val = |b: u8| match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    };
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for pair in bytes.chunks_exact(2) {
        out.push((val(pair[0])? << 4) | val(pair[1])?);
    }
    Some(out)
}

fn cursor_root_message_ids(root: &[u8]) -> Vec<String> {
    let mut index = 0usize;
    let mut ids = Vec::new();
    let read_varint = |bytes: &[u8], idx: &mut usize| -> Option<u64> {
        let mut value = 0u64;
        let mut shift = 0u32;
        while *idx < bytes.len() && shift < 64 {
            let b = bytes[*idx];
            *idx += 1;
            value |= ((b & 0x7f) as u64) << shift;
            if b < 0x80 {
                return Some(value);
            }
            shift += 7;
        }
        None
    };
    while index < root.len() {
        let Some(key) = read_varint(root, &mut index) else {
            break;
        };
        match key & 7 {
            0 => {
                if read_varint(root, &mut index).is_none() {
                    break;
                }
            }
            1 => index = index.saturating_add(8),
            5 => index = index.saturating_add(4),
            2 => {
                let Some(len) = read_varint(root, &mut index) else {
                    break;
                };
                let len = len as usize;
                if index + len > root.len() {
                    break;
                }
                if (key >> 3) == 1 && len == 32 {
                    let hex: String = root[index..index + 32]
                        .iter()
                        .map(|b| format!("{b:02x}"))
                        .collect();
                    ids.push(hex);
                }
                index += len;
            }
            _ => break,
        }
    }
    ids
}

/// A Cursor chat's messages (`read_cursor_messages`), kept while the store and its `-wal` are
/// unchanged, as Deck keeps its reading of the chat (`deck_log::cursor::cursor_end`): the pending
/// question and the goal of every read of the tab used to decode the whole store again each.
fn cursor_messages(path: &Path) -> Option<Arc<Vec<serde_json::Value>>> {
    use crate::deck_log::{stamp, Stamp};
    type Entry = ((Option<Stamp>, Option<Stamp>), Option<Arc<Vec<serde_json::Value>>>);
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Entry>>> = OnceLock::new();
    let now = (stamp(path), stamp(Path::new(&format!("{}-wal", path.display()))));
    if now.0.is_none() {
        return None;
    }
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some((s, messages)) = cache.lock().get(path) {
        if *s == now {
            return messages.clone();
        }
    }
    let messages = read_cursor_messages(path).map(Arc::new);
    let mut guard = cache.lock();
    if guard.len() >= 16 && !guard.contains_key(path) {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), (now, messages.clone()));
    messages
}

fn read_cursor_messages(path: &Path) -> Option<Vec<serde_json::Value>> {
    let wal_exists = PathBuf::from(format!("{}-wal", path.display())).exists();
    let conn = if wal_exists {
        rusqlite::Connection::open_with_flags(
            path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .ok()?
    } else {
        let uri = format!("file:{}?immutable=1", path.display());
        rusqlite::Connection::open_with_flags(
            uri,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
                | rusqlite::OpenFlags::SQLITE_OPEN_URI
                | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .ok()?
    };
    let _ = conn.busy_timeout(std::time::Duration::from_millis(200));
    let meta_hex: String = conn
        .query_row("SELECT value FROM meta WHERE key = '0'", [], |r| r.get(0))
        .ok()?;
    let meta_bytes = decode_hex_bytes(&meta_hex)?;
    let meta: serde_json::Value = serde_json::from_slice(&meta_bytes).ok()?;
    let root_id = meta.get("latestRootBlobId")?.as_str()?;
    let root_blob: Vec<u8> = conn
        .query_row("SELECT data FROM blobs WHERE id = ?1", [root_id], |r| r.get(0))
        .ok()?;
    let msg_ids = cursor_root_message_ids(&root_blob);
    let mut stmt = conn.prepare("SELECT data FROM blobs WHERE id = ?1").ok()?;
    let mut messages = Vec::new();
    for id in msg_ids {
        let Ok(blob) = stmt.query_row([&id], |r| r.get::<_, Vec<u8>>(0)) else {
            continue;
        };
        if blob.first() != Some(&b'{') {
            continue;
        }
        if let Ok(val) = serde_json::from_slice::<serde_json::Value>(&blob) {
            messages.push(val);
        }
    }
    Some(messages)
}

fn extract_cursor_user_query(raw: &str) -> Option<String> {
    if raw.contains("<system_notification>") {
        return None;
    }
    let mut queries = Vec::new();
    let mut rest = raw;
    while let Some(open) = rest.find("<user_query>") {
        let after = &rest[open + "<user_query>".len()..];
        let Some(close) = after.find("</user_query>") else {
            break;
        };
        let q = after[..close].trim();
        if !q.is_empty() {
            queries.push(q.to_string());
        }
        rest = &after[close + "</user_query>".len()..];
    }
    if !queries.is_empty() {
        return Some(queries.join("\n\n"));
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.starts_with('<') {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn is_cursor_trailing_other_label(label: &str) -> bool {
    let lower = label.trim().to_lowercase();
    lower == "other"
        || lower == "something else"
        || lower.starts_with("other:")
        || lower.starts_with("other -")
        || lower.starts_with("other (")
        || lower.starts_with("something else:")
        || lower.starts_with("something else -")
        || lower.starts_with("something else (")
}

fn cursor_pending_question_in_messages(messages: &[serde_json::Value]) -> Option<PendingQuestion> {
    let mut pending: Option<PendingQuestion> = None;
    for msg in messages {
        let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
        let parts = msg.get("content").and_then(|v| v.as_array());
        if role == "assistant" {
            let mut found = None;
            for part in parts.into_iter().flatten() {
                if part.get("type").and_then(|v| v.as_str()) != Some("tool-call") {
                    continue;
                }
                let name = part.get("toolName").and_then(|v| v.as_str()).unwrap_or("");
                if name != "AskQuestion" && name != "ask_question" {
                    continue;
                }
                let call_id = part.get("toolCallId").and_then(|v| v.as_str()).unwrap_or("");
                if call_id.is_empty() {
                    continue;
                }
                let Some(args) = part.get("args") else {
                    continue;
                };
                let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
                let raw_qs = args
                    .get("questions")
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let total = raw_qs.len();
                let questions: Vec<PendingQuestionItem> = raw_qs
                    .iter()
                    .enumerate()
                    .filter_map(|(idx, q)| {
                        let prompt = q
                            .get("prompt")
                            .or_else(|| q.get("question"))
                            .and_then(|v| v.as_str())?
                            .trim();
                        if prompt.is_empty() {
                            return None;
                        }
                        let mut options: Vec<PendingQuestionOption> = q
                            .get("options")
                            .and_then(|v| v.as_array())
                            .map(|opts| {
                                opts.iter()
                                    .filter_map(|o| {
                                        let label = o.get("label")?.as_str()?.trim();
                                        if label.is_empty() {
                                            return None;
                                        }
                                        Some(PendingQuestionOption {
                                            label: label.to_string(),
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
                        if options.last().is_some_and(|o| is_cursor_trailing_other_label(&o.label)) {
                            options.pop();
                        }
                        let multi_select = q
                            .get("allow_multiple")
                            .or_else(|| q.get("allowMultiple"))
                            .or_else(|| q.get("multiSelect"))
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        let header = if !title.is_empty() {
                            if total > 1 {
                                format!("{title} · {}/{total}", idx + 1)
                            } else {
                                title.to_string()
                            }
                        } else if total > 1 {
                            format!("问题 {}/{total}", idx + 1)
                        } else {
                            q.get("header").and_then(|v| v.as_str()).unwrap_or("").to_string()
                        };
                        Some(PendingQuestionItem {
                            question: prompt.to_string(),
                            header,
                            options,
                            multi_select,
                        })
                    })
                    .collect();
                if !questions.is_empty() {
                    found = Some(PendingQuestion {
                        tool_use_id: call_id.to_string(),
                        total_questions: Some(questions.len()),
                        questions,
                        picker_kind: Some("cursor".to_string()),
                        current_question: Some(0),
                        highlighted_option: Some(0),
                    });
                }
            }
            if found.is_some() {
                pending = found;
            } else {
                pending = None;
            }
        } else if role == "tool" {
            if let Some(ref cur) = pending {
                let answered = parts.into_iter().flatten().any(|p| {
                    p.get("type").and_then(|v| v.as_str()) == Some("tool-result")
                        && p.get("toolCallId").and_then(|v| v.as_str()) == Some(cur.tool_use_id.as_str())
                });
                if answered {
                    pending = None;
                }
            }
        } else if role == "user" && pending.is_some() {
            let raw = match msg.get("content") {
                Some(serde_json::Value::String(s)) => s.clone(),
                Some(serde_json::Value::Array(arr)) => arr
                    .iter()
                    .filter(|p| p.get("type").and_then(|t| t.as_str()) == Some("text"))
                    .filter_map(|p| p.get("text").and_then(|t| t.as_str()))
                    .collect::<Vec<_>>()
                    .join("\n"),
                _ => String::new(),
            };
            if extract_cursor_user_query(&raw).is_some() {
                pending = None;
            }
        }
    }
    pending
}

fn strip_box_borders(line: &str) -> &str {
    line.trim()
        .trim_start_matches(|c| c == '│' || c == '┃' || c == '║' || c == ' ')
        .trim_end_matches(|c| c == '│' || c == '┃' || c == '║' || c == ' ')
}

fn is_horizontal_box_rule(trimmed: &str) -> bool {
    trimmed.chars().count() >= 4
        && trimmed.chars().all(|c| {
            matches!(
                c,
                '─' | '━' | '═' | '╭' | '╮' | '╰' | '╯' | '┌' | '┐' | '└' | '┘' | '├' | '┤' | '┬' | '┴' | '-'
            ) || c.is_whitespace()
        })
}

/// Parses Cursor CLI's live `ask-question-form.tsx` picker off the terminal screen.
pub fn cursor_pending_question_on_screen(screen: &str) -> Option<PendingQuestion> {
    let lines: Vec<&str> = screen.lines().collect();
    let start = lines.len().saturating_sub(70);
    let window = &lines[start..];
    if window.is_empty() {
        return None;
    }

    let mut footer_idx: Option<usize> = None;
    let mut composer_idx: Option<usize> = None;
    for (idx, line) in window.iter().enumerate().rev() {
        let lower = strip_box_borders(line).to_lowercase();
        if composer_idx.is_none() && lower.contains("answer questions (enter to select/next") {
            composer_idx = Some(idx);
        }
        if footer_idx.is_none()
            && ((lower.contains("↑/↓ option")
                && (lower.contains("space select") || lower.contains("enter next/submit")))
                || (lower.contains("enter next/submit") && lower.contains("esc to skip")))
        {
            footer_idx = Some(idx);
            break;
        }
    }
    let anchor = footer_idx.or(composer_idx)?;

    if let Some(f_idx) = footer_idx {
        for below in &window[f_idx + 1..] {
            let t = below.trim();
            let lower = t.to_lowercase();
            if lower.contains("answer questions (enter to select/next") {
                continue;
            }
            if (t.starts_with("→ ") || t.starts_with("> "))
                && (lower.contains("add a follow-up")
                    || lower.contains("plan, search, build anything"))
            {
                return None;
            }
        }
    }

    // Locate `Question X of Y` above anchor.
    let mut q_meta: Option<(usize, usize, usize)> = None;
    let floor = anchor.saturating_sub(45);
    for idx in (floor..anchor).rev() {
        let inner = strip_box_borders(window[idx]);
        let parts: Vec<&str> = inner.split_whitespace().collect();
        if parts.len() == 4
            && parts[0].eq_ignore_ascii_case("question")
            && parts[2].eq_ignore_ascii_case("of")
        {
            if let (Ok(cur), Ok(tot)) = (parts[1].parse::<usize>(), parts[3].parse::<usize>()) {
                if cur >= 1 && tot >= cur {
                    q_meta = Some((idx, cur, tot));
                    break;
                }
            }
        }
    }
    let (q_line_idx, q_num, q_tot) = q_meta?;

    let mut title = "Clarifying Questions".to_string();
    for idx in (q_line_idx.saturating_sub(5)..q_line_idx).rev() {
        let trimmed = window[idx].trim();
        if is_horizontal_box_rule(trimmed) {
            break;
        }
        let inner = strip_box_borders(trimmed);
        if !inner.is_empty() {
            title = inner.to_string();
            break;
        }
    }

    let mut prompt_parts: Vec<String> = Vec::new();
    let mut options: Vec<PendingQuestionOption> = Vec::new();
    let mut highlighted: Option<usize> = None;
    let mut saw_other = false;
    let mut in_options = false;
    let mut in_other = false;

    for line in &window[(q_line_idx + 1)..anchor] {
        let trimmed = line.trim();
        if is_horizontal_box_rule(trimmed) {
            break;
        }
        let inner = strip_box_borders(line);
        if inner.is_empty() {
            continue;
        }
        let (has_cursor, rest) = if let Some(r) = inner
            .strip_prefix('›')
            .or_else(|| inner.strip_prefix('>'))
            .or_else(|| inner.strip_prefix('❯'))
        {
            (true, r.trim_start())
        } else {
            (false, inner)
        };
        if let Some(after_box) = rest
            .strip_prefix("[ ]")
            .or_else(|| rest.strip_prefix("[x]"))
            .or_else(|| rest.strip_prefix("[X]"))
        {
            in_options = true;
            let body = after_box.trim();
            let lower = body.to_lowercase();
            if lower == "other" || lower.starts_with("other:") {
                saw_other = true;
                in_other = true;
                if has_cursor {
                    highlighted = Some(options.len());
                }
            } else {
                in_other = false;
                if has_cursor {
                    highlighted = Some(options.len());
                }
                options.push(PendingQuestionOption {
                    label: body.to_string(),
                    description: String::new(),
                });
            }
            continue;
        }

        if !in_options {
            if prompt_parts.is_empty() {
                let digits_len = inner.bytes().take_while(|b| b.is_ascii_digit()).count();
                if digits_len > 0 && inner[digits_len..].starts_with(". ") {
                    prompt_parts.push(inner[digits_len + 2..].trim().to_string());
                    continue;
                }
            }
            prompt_parts.push(inner.to_string());
        } else if !in_other {
            if let Some(last) = options.last_mut() {
                last.label.push(' ');
                last.label.push_str(inner);
            }
        }
    }

    let mut prompt = prompt_parts.join(" ").trim().to_string();
    let mut multi_select = false;
    if let Some(stripped) = prompt.strip_suffix("(multi-select)") {
        multi_select = true;
        prompt = stripped.trim().to_string();
    }
    if prompt.is_empty() || (options.is_empty() && !saw_other) {
        return None;
    }

    let header = if q_tot > 1 {
        format!("{title} · 第 {q_num}/{q_tot} 题")
    } else {
        title
    };
    let key: String = prompt
        .chars()
        .filter(|c| !c.is_whitespace())
        .take(24)
        .collect();
    let highlighted_idx = highlighted.unwrap_or(0).min(options.len());
    Some(PendingQuestion {
        tool_use_id: format!("cursor-screen:{q_num}:{q_tot}:{key}"),
        questions: vec![PendingQuestionItem {
            question: prompt,
            header,
            options,
            multi_select,
        }],
        picker_kind: Some("cursor".to_string()),
        current_question: Some(q_num - 1),
        total_questions: Some(q_tot),
        highlighted_option: Some(highlighted_idx),
    })
}

pub fn cursor_pending_question(store: Option<&Path>, screen: &str) -> Option<PendingQuestion> {
    let on_screen = cursor_pending_question_on_screen(screen);
    let from_store = store
        .and_then(cursor_messages)
        .and_then(|msgs| cursor_pending_question_in_messages(&msgs));
    if let Some(mut store_q) = from_store {
        if let Some(screen_q) = on_screen {
            if screen_q.current_question.unwrap_or(0) == 0 {
                store_q.highlighted_option = screen_q.highlighted_option;
                return Some(store_q);
            }
            return Some(screen_q);
        }
        if screen.trim().is_empty() {
            return Some(store_q);
        }
        return None;
    }
    on_screen
}

/// Builds the exact terminal keystroke chunks (with pacing) to answer or skip Cursor CLI's
/// `ask-question-form.tsx` picker from a card button or Feishu thread text reply.
pub fn cursor_picker_key_chunks(
    selected_indices: &[usize],
    custom_text: Option<&str>,
    option_count: usize,
    allow_multiple: bool,
    highlighted_index: usize,
    skip: bool,
) -> Vec<Vec<u8>> {
    if skip {
        return vec![b"\x1b".to_vec()];
    }
    let cleaned_custom = custom_text
        .map(|s| s.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|s| !s.is_empty());
    let mut picked: Vec<usize> = selected_indices
        .iter()
        .copied()
        .filter(|&i| i < option_count)
        .collect();
    picked.sort_unstable();
    picked.dedup();
    if cleaned_custom.is_none() && picked.is_empty() {
        return Vec::new();
    }

    let mut chunks: Vec<Vec<u8>> = Vec::new();
    let mut cursor = highlighted_index.min(option_count);
    let move_to = |target: usize, cursor: &mut usize, chunks: &mut Vec<Vec<u8>>| {
        let clamped = target.min(option_count);
        if clamped > *cursor {
            for _ in 0..(clamped - *cursor) {
                chunks.push(b"\x1b[B".to_vec());
            }
        } else if clamped < *cursor {
            for _ in 0..(*cursor - clamped) {
                chunks.push(b"\x1b[A".to_vec());
            }
        }
        *cursor = clamped;
    };

    if allow_multiple {
        if let Some(custom) = cleaned_custom {
            for opt in picked {
                move_to(opt, &mut cursor, &mut chunks);
                chunks.push(b" ".to_vec());
            }
            move_to(option_count, &mut cursor, &mut chunks);
            chunks.push(custom.into_bytes());
            chunks.push(b"\r".to_vec());
        } else if let Some(&last) = picked.last() {
            for &opt in &picked[..picked.len() - 1] {
                move_to(opt, &mut cursor, &mut chunks);
                chunks.push(b" ".to_vec());
            }
            move_to(last, &mut cursor, &mut chunks);
            chunks.push(b"\r".to_vec());
        }
    } else if let Some(custom) = cleaned_custom {
        move_to(option_count, &mut cursor, &mut chunks);
        chunks.push(custom.into_bytes());
        chunks.push(b"\r".to_vec());
    } else if let Some(&choice) = picked.first() {
        move_to(choice, &mut cursor, &mut chunks);
        chunks.push(b"\r".to_vec());
    }
    chunks
}

/// Parses a plain-text reply from Feishu while Cursor shows `question` into exact keystroke chunks.
pub fn cursor_text_reply_key_chunks(text: &str, question: &PendingQuestion) -> Vec<Vec<u8>> {
    let Some(first_q) = question.questions.first() else {
        return Vec::new();
    };
    let trimmed = text.trim();
    let lower = trimmed.to_lowercase();
    let highlighted = question.highlighted_option.unwrap_or(0);
    if matches!(lower.as_str(), "skip" | "跳过" | "/esc" | "esc" | "取消") {
        return cursor_picker_key_chunks(&[], None, first_q.options.len(), first_q.multi_select, highlighted, true);
    }
    if !first_q.options.is_empty() {
        let tokens: Vec<&str> = trimmed
            .split(|c: char| matches!(c, ',' | '，' | '、' | ';' | '；' | ' ' | '\t'))
            .filter(|s| !s.is_empty())
            .collect();
        if !tokens.is_empty() && (tokens.len() == 1 || first_q.multi_select) {
            let parsed: Vec<usize> = tokens.iter().filter_map(|t| t.parse::<usize>().ok()).collect();
            if parsed.len() == tokens.len()
                && parsed.iter().all(|&n| n >= 1 && n <= first_q.options.len())
            {
                let indices: Vec<usize> = parsed.into_iter().map(|n| n - 1).collect();
                return cursor_picker_key_chunks(
                    &indices,
                    None,
                    first_q.options.len(),
                    first_q.multi_select,
                    highlighted,
                    false,
                );
            }
        }
    }
    cursor_picker_key_chunks(
        &[],
        Some(trimmed),
        first_q.options.len(),
        first_q.multi_select,
        highlighted,
        false,
    )
}

/// Text without its whitespace: the terminal wraps a long question anywhere.
fn squeezed(text: &str) -> String {
    text.chars().filter(|c| !c.is_whitespace()).collect()
}

/// The start of a question as Claude Code's picker shows it (squeezed).
pub fn claude_question_key(question: &str) -> String {
    squeezed(question).chars().take(24).collect()
}

/// Claude Code's AskUserQuestion picker at the bottom of `screen`, showing the question that
/// starts with `question_key` (`claude_question_key`): the 0-based row its cursor is on. The
/// footer says "Enter to select" on a single-choice question and, from Claude Code 2.1.340,
/// "Space to toggle" on a multi-select one (both with "Esc to cancel"). None when the picker is
/// not there, shows another question, or has its cursor off the numbered rows. An empty key
/// (a card posted before cards carried one) checks the picker only.
pub fn claude_picker_cursor_row(screen: &str, question_key: &str) -> Option<usize> {
    let lines: Vec<&str> = screen.lines().collect();
    let tail = &lines[lines.len().saturating_sub(60)..];
    let flat = squeezed(&tail.join("\n"));
    // 2.1.346 writes the footer in lower case ("space to toggle · esc to cancel").
    let lower = flat.to_lowercase();
    let footer = lower.contains("esctocancel")
        && (lower.contains("entertoselect") || lower.contains("spacetotoggle") || lower.contains("entertoconfirm"));
    if !footer || (!question_key.is_empty() && !flat.contains(question_key)) {
        return None;
    }
    tail.iter().rev().find_map(|line| {
        let rest = line.trim_start().strip_prefix('❯')?.trim_start();
        let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
        let number: usize = digits.parse().ok()?;
        rest[digits.len()..].starts_with('.').then(|| number.checked_sub(1)).flatten()
    })
}

/// Claude Code shows the review of a form's answers ("Submit answers" selected): Enter sends it.
pub fn claude_review_on_screen(screen: &str) -> bool {
    let lines: Vec<&str> = screen.lines().collect();
    let flat = squeezed(&lines[lines.len().saturating_sub(30)..].join("\n"));
    flat.contains("Reviewyouranswers") || flat.contains("Submitanswers")
}

/// The keys that answer the question Claude Code's picker shows, from row `cursor` (checked
/// against Claude Code 2.1.337 and 2.1.340). Rows: the options, then "Type something" (row N),
/// then for a multi-select question "Next"/"Submit" (row N + 1). A multi-select question takes
/// Space on each pick (Enter there only toggles), typing on row N (which checks it), then
/// Enter on row N + 1; a single-choice one Enter on its pick, or text on row N and Enter. A
/// review that may follow is not answered here: see `claude_review_on_screen`.
pub fn claude_picker_key_chunks(
    selected_indices: &[usize],
    custom_text: Option<&str>,
    option_count: usize,
    multi_select: bool,
    cursor: usize,
) -> Vec<Vec<u8>> {
    let custom = custom_text
        .map(|s| s.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|s| !s.is_empty());
    let mut picked: Vec<usize> = selected_indices.iter().copied().filter(|&i| i < option_count).collect();
    picked.sort_unstable();
    picked.dedup();
    if custom.is_none() && picked.is_empty() {
        return Vec::new();
    }
    let last_row = option_count + usize::from(multi_select);
    let mut cursor = cursor.min(last_row);
    let mut chunks: Vec<Vec<u8>> = Vec::new();
    let mut move_to = |target: usize, chunks: &mut Vec<Vec<u8>>| {
        while cursor < target {
            chunks.push(b"\x1b[B".to_vec());
            cursor += 1;
        }
        while cursor > target {
            chunks.push(b"\x1b[A".to_vec());
            cursor -= 1;
        }
    };
    if multi_select {
        for opt in picked {
            move_to(opt, &mut chunks);
            chunks.push(b" ".to_vec());
        }
        if let Some(text) = custom {
            move_to(option_count, &mut chunks);
            chunks.push(text.into_bytes());
        }
        move_to(option_count + 1, &mut chunks);
        chunks.push(b"\r".to_vec());
    } else if let Some(text) = custom {
        move_to(option_count, &mut chunks);
        chunks.push(text.into_bytes());
        chunks.push(b"\r".to_vec());
    } else if let Some(&choice) = picked.first() {
        move_to(choice, &mut chunks);
        chunks.push(b"\r".to_vec());
    }
    chunks
}

/// A Feishu reply to Claude Code's question `q`: option numbers ("2", "1,3" for a multi-select
/// question), else text of the user's own.
pub fn claude_text_reply_key_chunks(text: &str, q: &PendingQuestionItem, cursor: usize) -> Vec<Vec<u8>> {
    let trimmed = text.trim();
    let tokens: Vec<&str> = trimmed
        .split(|c: char| matches!(c, ',' | '，' | '、' | ';' | '；' | ' ' | '\t'))
        .filter(|s| !s.is_empty())
        .collect();
    if !q.options.is_empty() && !tokens.is_empty() && (tokens.len() == 1 || q.multi_select) {
        let parsed: Vec<usize> = tokens.iter().filter_map(|t| t.parse::<usize>().ok()).collect();
        if parsed.len() == tokens.len() && parsed.iter().all(|&n| n >= 1 && n <= q.options.len()) {
            let indices: Vec<usize> = parsed.into_iter().map(|n| n - 1).collect();
            return claude_picker_key_chunks(&indices, None, q.options.len(), q.multi_select, cursor);
        }
    }
    claude_picker_key_chunks(&[], Some(trimmed), q.options.len(), q.multi_select, cursor)
}

fn fnv1a_hex(text: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.as_bytes() {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{hash:x}")
}

/// Extracts active/paused/completed `/goal` state from Cursor's `store.db` and live terminal banner.
pub fn extract_cursor_goal_state(store: Option<&Path>, screen: &str) -> Option<GoalStateSnapshot> {
    let logged = store.and_then(cursor_messages).and_then(|m| cursor_logged_goal(&m));
    merged_goal_state(logged, screen)
}

fn cursor_logged_goal(messages: &[serde_json::Value]) -> Option<GoalStateSnapshot> {
    let mut goal: Option<GoalStateSnapshot> = None;
    let mut requested = String::new();
    for msg in messages {
        let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
        if role == "user" {
            let raw = match msg.get("content") {
                Some(serde_json::Value::String(s)) => s.clone(),
                Some(serde_json::Value::Array(arr)) => arr
                    .iter()
                    .filter(|p| p.get("type").and_then(|t| t.as_str()) == Some("text"))
                    .filter_map(|p| p.get("text").and_then(|t| t.as_str()))
                    .collect::<Vec<_>>()
                    .join("\n"),
                _ => String::new(),
            };
            if let Some(query) = extract_cursor_user_query(&raw) {
                let trimmed = query.trim();
                if let Some((cmd, obj)) = trimmed.split_once(char::is_whitespace) {
                    if cmd.eq_ignore_ascii_case("/goal") {
                        let obj = obj.trim();
                        requested = match obj.to_ascii_lowercase().as_str() {
                            "clear" | "pause" | "resume" | "status" | "stop" | "cancel" => String::new(),
                            _ => obj.to_owned(),
                        };
                    }
                }
            }
        } else if role == "assistant" {
            for part in msg.get("content").and_then(|v| v.as_array()).into_iter().flatten() {
                if part.get("type").and_then(|v| v.as_str()) != Some("tool-call") {
                    continue;
                }
                let raw_name = part.get("toolName").and_then(|v| v.as_str()).unwrap_or("");
                let (tool_name, tool_args) = if raw_name == "CallDynamicTool" {
                    let inner = part.pointer("/args/toolName").and_then(|v| v.as_str()).unwrap_or("");
                    (inner, part.pointer("/args/arguments"))
                } else {
                    (raw_name, part.get("args"))
                };
                if tool_name == "CreateGoal" {
                    let obj = tool_args.and_then(|a| a["objective"].as_str()).unwrap_or("").trim();
                    goal = Some(GoalStateSnapshot {
                        objective: if obj.is_empty() { requested.clone() } else { obj.to_owned() },
                        status: "active".into(),
                        duration_label: None,
                    });
                } else if tool_name == "UpdateGoal" {
                    if let Some(st) = tool_args
                        .and_then(|a| a.get("status"))
                        .and_then(|v| v.as_str())
                        .map(|s| s.trim().to_lowercase())
                    {
                        let normalized = match st.as_str() {
                            "complete" | "completed" => Some("complete"),
                            "paused" => Some("paused"),
                            "active" => Some("active"),
                            "cleared" | "cancelled" | "canceled" => {
                                goal = None;
                                requested.clear();
                                None
                            }
                            _ => None,
                        };
                        if let Some(norm) = normalized {
                            if let Some(ref mut g) = goal {
                                g.status = norm.to_string();
                            } else {
                                goal = Some(GoalStateSnapshot {
                                    objective: requested.clone(),
                                    status: norm.to_string(),
                                    duration_label: None,
                                });
                            }
                        }
                    }
                }
            }
        }
    }
    goal
}

/// The live footer is authoritative even before a log write has reached disk.
/// Do not resurrect a cleared goal from its prompt or an old completion message.
pub fn merged_goal_state(logged: Option<GoalStateSnapshot>, screen: &str) -> Option<GoalStateSnapshot> {
    static BANNER: OnceLock<regex::Regex> = OnceLock::new();
    let re = BANNER.get_or_init(|| regex::Regex::new(
        r"(?i)\b(?:goal\s+(active|paused|stalled|achieved|completed?|hit\s+usage\s+limits)|pursuing\s+goal)\b(?:\s*\(([^)]+)\))?"
    ).unwrap());
    for line in screen.lines().rev().take(30) {
        if line.trim_start().starts_with(['›', '❯', '>', '/']) { continue; }
        let Some(caps) = re.captures(line) else { continue };
        let word = caps.get(1).map_or("", |m| m.as_str()).to_ascii_lowercase();
        let status = match word.as_str() {
            "active" | "" => "active",
            "achieved" | "complete" | "completed" => "complete",
            _ => "paused",
        };
        if logged.is_none() && status == "complete" { return None; }
        let mut goal = logged.unwrap_or_else(|| GoalStateSnapshot {
            objective: String::new(),
            status: status.into(),
            duration_label: None,
        });
        if goal.status != "complete" || status == "active" {
            goal.status = status.into();
        }
        goal.duration_label = caps.get(2).map(|m| m.as_str().trim())
            .filter(|s| !s.is_empty() && !s.starts_with('/')).map(str::to_owned);
        return Some(goal);
    }
    logged.filter(|g| g.status == "complete" || screen.trim().is_empty())
}

/// Only read a path resolved on the machine owning the terminal.
pub fn logged_goal(source: &str, path: &Path) -> Option<GoalStateSnapshot> {
    let (objective, status) = match source {
        "track_a_codex" => crate::deck_log::codex_goal(path)??,
        "track_a_claude" => {
            let (text, met) = crate::deck_log::claude_goal(path)??;
            (text, if met { "complete" } else { "active" })
        }
        _ => return None,
    };
    Some(GoalStateSnapshot { objective, status: status.into(), duration_label: None })
}

/// Parses Cursor CLI's live `┌─ follow-ups ───┐` queued-message banner (`queued-message-banner.tsx`).
pub fn cursor_queued_messages_on_screen(screen: &str) -> Option<Vec<String>> {
    let lines: Vec<&str> = screen.lines().collect();
    let start_window = lines.len().saturating_sub(45);
    let window = &lines[start_window..];
    let header_idx = window.iter().rposition(|line| {
        let t = line.trim();
        t.starts_with('┌') && t.to_lowercase().contains("follow-ups")
    })?;

    let mut messages: Vec<String> = Vec::new();
    let mut closed = false;
    for line in &window[header_idx + 1..] {
        let t = line.trim();
        if t.starts_with('└') {
            closed = true;
            break;
        }
        if !t.starts_with('│') {
            break;
        }
        let inner = t
            .strip_prefix('│')
            .unwrap_or(t)
            .strip_suffix('│')
            .unwrap_or(t)
            .trim();
        if inner.is_empty() {
            continue;
        }
        let lower = inner.to_lowercase();
        if lower.contains("↑ select/edit")
            || lower == "↑ to edit"
            || lower.contains("· ↑ to edit")
            || lower.contains("editing · enter done")
            || lower.contains("enter send now")
            || lower.contains("enter steer")
            || lower.contains("enter interrupt and send")
        {
            continue;
        }
        if let Some(rest) = inner.strip_prefix("○ ").or_else(|| inner.strip_prefix("› ")) {
            let body = rest.trim().strip_suffix(" · steering").unwrap_or(rest.trim()).trim();
            if !body.is_empty() {
                messages.push(body.to_string());
            }
        } else if let Some(last) = messages.last_mut() {
            let extra = inner.strip_suffix(" · steering").unwrap_or(inner).trim();
            if !extra.is_empty() {
                last.push(' ');
                last.push_str(extra);
            }
        }
    }
    if closed && !messages.is_empty() {
        Some(messages)
    } else {
        None
    }
}

/// Extracts an unanswered `ask_question` tool call from Antigravity's transcript: the one the
/// conversation is read from (`try_extract_structured_turns`), the full one when it exists. Its
/// `questions` are a list there; the compact log JSON-encodes them into a string (and cuts a long
/// one), read too. The id (`agy-ask-<step_index>-<question>`) is the same from either file.
pub fn agy_pending_question_in_log(path: &PathBuf) -> Option<PendingQuestion> {
    static CACHE: OnceLock<StampCache<Option<PendingQuestion>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| StampCache::new(32));
    cache.get_or_compute(path, || {
        let lines = read_tail_lines_with_offsets(path, 80, 512 * 1024)?;
        let mut pending: Option<PendingQuestion> = None;
        for (_, line) in &lines {
            let Ok(obj) = serde_json::from_str::<serde_json::Value>(line) else { continue };
            match obj.get("type").and_then(|v| v.as_str()).unwrap_or("") {
                "PLANNER_RESPONSE" => {
                    let step_idx = obj.get("step_index").and_then(|v| v.as_u64()).unwrap_or(0);
                    let mut found = None;
                    for tc in obj.get("tool_calls").and_then(|v| v.as_array()).into_iter().flatten() {
                        if tc.get("name").and_then(|v| v.as_str()) != Some("ask_question") {
                            continue;
                        }
                        let raw_qs = match tc.pointer("/args/questions") {
                            Some(serde_json::Value::Array(list)) => list.clone(),
                            Some(serde_json::Value::String(encoded)) => serde_json::from_str::<Vec<serde_json::Value>>(encoded).unwrap_or_default(),
                            _ => Vec::new(),
                        };
                        let total = raw_qs.len();
                        let questions: Vec<PendingQuestionItem> = raw_qs
                            .iter()
                            .enumerate()
                            .filter_map(|(idx, q)| {
                                let prompt = q
                                    .get("question")
                                    .or_else(|| q.get("prompt"))
                                    .and_then(|v| v.as_str())?
                                    .trim();
                                if prompt.is_empty() {
                                    return None;
                                }
                                let mut options: Vec<PendingQuestionOption> = q
                                    .get("options")
                                    .and_then(|v| v.as_array())
                                    .map(|arr| {
                                        arr.iter()
                                            .filter_map(|item| {
                                                if let Some(s) = item.as_str() {
                                                    Some(PendingQuestionOption {
                                                        label: s.trim().to_string(),
                                                        description: String::new(),
                                                    })
                                                } else {
                                                    Some(PendingQuestionOption {
                                                        label: item.get("label")?.as_str()?.trim().to_string(),
                                                        description: item
                                                            .get("description")
                                                            .and_then(|v| v.as_str())
                                                            .unwrap_or("")
                                                            .to_string(),
                                                    })
                                                }
                                            })
                                            .collect()
                                    })
                                    .unwrap_or_default();
                                if options.last().is_some_and(|o| is_cursor_trailing_other_label(&o.label)) {
                                    options.pop();
                                }
                                let multi = q
                                    .get("is_multi_select")
                                    .or_else(|| q.get("allow_multiple"))
                                    .and_then(|v| v.as_bool())
                                    .unwrap_or(false);
                                Some(PendingQuestionItem {
                                    question: prompt.to_string(),
                                    header: if total > 1 {
                                        format!("问题 {}/{total}", idx + 1)
                                    } else {
                                        "Antigravity".to_string()
                                    },
                                    options,
                                    multi_select: multi,
                                })
                            })
                            .collect();
                        if !questions.is_empty() {
                            let key: String = questions[0]
                                .question
                                .chars()
                                .filter(|c| !c.is_whitespace())
                                .take(24)
                                .collect();
                            found = Some(PendingQuestion {
                                tool_use_id: format!("agy-ask-{step_idx}-{key}"),
                                total_questions: Some(questions.len()),
                                questions,
                                picker_kind: Some("agy".to_string()),
                                current_question: Some(0),
                                highlighted_option: Some(0),
                            });
                        }
                    }
                    pending = found;
                }
                "GENERIC" | "USER_INPUT" => pending = None,
                _ => {}
            }
        }
        pending
    })
}

/// Extracts an unanswered `request_user_input` function call from a Codex / TRAE rollout JSONL.
pub fn codex_pending_question_in_log(path: &PathBuf, picker_kind: &str) -> Option<PendingQuestion> {
    // An async question (`request_user_input_async`) leaves the turn running: its answer can be
    // many records after it, so the window is wider; only lines that can matter are parsed.
    let lines = read_tail_lines_with_offsets(path, 4000, 2 * 1024 * 1024)?;
    let mut pending: Option<PendingQuestion> = None;
    let mut asks = fugue_agents::codex_ask::AskFold::default();
    for (_, line) in &lines {
        let relevant = line.contains("request_user_input")
            || line.contains("user_message")
            || line.contains("UserMessage")
            || (pending.is_some() && line.contains("function_call_output"));
        if !relevant {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<serde_json::Value>(line) else { continue };
        asks.rollout_record(&obj);
        let payload = obj.get("payload").unwrap_or(&obj);
        let ptype = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if ptype == "function_call"
            && payload.get("name").and_then(|v| v.as_str()) == Some("request_user_input")
        {
            let call_id = payload
                .get("call_id")
                .or_else(|| payload.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if call_id.is_empty() {
                continue;
            }
            let args_val = match payload.get("arguments") {
                Some(serde_json::Value::String(s)) => serde_json::from_str::<serde_json::Value>(s).ok(),
                Some(v) => Some(v.clone()),
                None => None,
            };
            let raw_qs = args_val
                .as_ref()
                .and_then(|v| v.get("questions"))
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let questions: Vec<PendingQuestionItem> = raw_qs
                .iter()
                .filter_map(|q| {
                    let prompt = q
                        .get("question")
                        .or_else(|| q.get("prompt"))
                        .and_then(|v| v.as_str())?
                        .trim();
                    if prompt.is_empty() {
                        return None;
                    }
                    let options = q
                        .get("options")
                        .and_then(|v| v.as_array())
                        .map(|opts| {
                            opts.iter()
                                .filter_map(|o| {
                                    Some(PendingQuestionOption {
                                        label: o.get("label")?.as_str()?.trim().to_string(),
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
                        question: prompt.to_string(),
                        header: q.get("header").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                        options,
                        multi_select: false,
                    })
                })
                .collect();
            if !questions.is_empty() {
                pending = Some(PendingQuestion {
                    tool_use_id: call_id.to_string(),
                    total_questions: Some(questions.len()),
                    questions,
                    picker_kind: Some(picker_kind.to_string()),
                    current_question: Some(0),
                    highlighted_option: Some(0),
                });
            }
        } else if ptype == "function_call_output" {
            if let Some(ref cur) = pending {
                if payload.get("call_id").and_then(|v| v.as_str()) == Some(cur.tool_use_id.as_str()) {
                    pending = None;
                }
            }
        } else if ptype == "user_message" {
            pending = None;
        }
    }
    // The blocking question first: the TUI shows its picker until it is answered.
    pending.or_else(|| asks.outstanding.map(|o| codex_async_pending_question(&o, picker_kind)))
}

/// An unanswered async question of `agent` (`codex`, `traex`) as the question cards take it:
/// answered with a reply message (`picker_kind` `codex_async` / `traex_async`,
/// `fugue_agents::codex_ask`), never with keys.
pub fn codex_async_pending_question(outstanding: &fugue_agents::codex_ask::Outstanding, agent: &str) -> PendingQuestion {
    let questions: Vec<PendingQuestionItem> = outstanding
        .questions
        .iter()
        .map(|q| PendingQuestionItem {
            question: q.title.clone(),
            header: String::new(),
            options: q.options.iter().map(|o| PendingQuestionOption { label: o.clone(), description: String::new() }).collect(),
            multi_select: false,
        })
        .collect();
    PendingQuestion {
        tool_use_id: outstanding.call_id.clone(),
        total_questions: Some(questions.len()),
        questions,
        picker_kind: Some(fugue_agents::codex_ask::picker_kind(agent)),
        current_question: None,
        highlighted_option: None,
    }
}

/// Track B fallback parser: turns cleaned plain terminal output into structured
/// User / Command / Tool / Assistant cards when no Track A JSONL/SQLite is found.
pub fn parse_viewport_into_turns(viewport_plain: &str) -> Vec<TranscriptTurn> {
    let mut turns = Vec::new();
    let mut pending_tools: Vec<ToolSummary> = Vec::new();
    let mut pending_thinking: Option<String> = None;
    let mut text_buf: Vec<String> = Vec::new();
    let mut seq = 0usize;

    let flush_assistant = |turns: &mut Vec<TranscriptTurn>,
                           seq: &mut usize,
                           text_buf: &mut Vec<String>,
                           pending_thinking: &mut Option<String>,
                           pending_tools: &mut Vec<ToolSummary>| {
        let joined = text_buf.join("\n").trim().to_string();
        text_buf.clear();
        if !joined.is_empty() || pending_thinking.is_some() || !pending_tools.is_empty() {
            *seq += 1;
            turns.push(TranscriptTurn {
                id: format!("vt-a-{}", *seq),
                kind: TranscriptTurnKind::Assistant,
                text: joined,
                thinking: pending_thinking.take(),
                tools: std::mem::take(pending_tools),
                steps: Vec::new(),
                    images: Vec::new(),
            });
        }
    };

    for raw in viewport_plain.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            if !text_buf.is_empty() {
                text_buf.push(String::new());
            }
            continue;
        }
        if trimmed.chars().count() >= 8
            && trimmed
                .chars()
                .all(|c| matches!(c, '─' | '━' | '═' | '-' | '_'))
        {
            continue;
        }
        if trimmed.starts_with("? for shortcuts")
            || trimmed.to_lowercase().starts_with("auto ·")
            || trimmed.to_lowercase().starts_with("> auto mode:")
        {
            continue;
        }

        if let Some(prompt) = trimmed.strip_prefix("> ") {
            if prompt.trim().len() > 2 {
                flush_assistant(
                    &mut turns,
                    &mut seq,
                    &mut text_buf,
                    &mut pending_thinking,
                    &mut pending_tools,
                );
                seq += 1;
                turns.push(TranscriptTurn {
                    id: format!("vt-u-{seq}"),
                    kind: TranscriptTurnKind::User,
                    text: prompt.trim().to_string(),
                    thinking: None,
                    tools: Vec::new(),
                    steps: Vec::new(),
                    images: Vec::new(),
                });
                continue;
            }
        }

        let stripped_bullet = trimmed
            .trim_start_matches(['●', '○', '▸', '•'])
            .trim();
        if stripped_bullet.len() < trimmed.len() {
            let lower = stripped_bullet.to_lowercase();
            if lower.starts_with("thought") {
                pending_thinking = Some(stripped_bullet.to_string());
                continue;
            }
            if lower.starts_with("ran")
                || lower.starts_with("explored")
                || lower.starts_with("read")
                || lower.starts_with("edited")
                || lower.starts_with("created")
                || lower.starts_with("searched")
            {
                let mut parts = stripped_bullet.splitn(2, ' ');
                let name = parts.next().unwrap_or("Tool").to_string();
                let detail = parts.next().unwrap_or("").trim().to_string();
                pending_tools.push(ToolSummary { name, detail });
                continue;
            }
        }

        if looks_like_shell_prompt(trimmed) {
            flush_assistant(
                &mut turns,
                &mut seq,
                &mut text_buf,
                &mut pending_thinking,
                &mut pending_tools,
            );
            seq += 1;
            turns.push(TranscriptTurn {
                id: format!("vt-c-{seq}"),
                kind: TranscriptTurnKind::Command,
                text: trimmed.to_string(),
                thinking: None,
                tools: Vec::new(),
                steps: Vec::new(),
                    images: Vec::new(),
            });
            continue;
        }

        text_buf.push(trimmed.to_string());
    }

    flush_assistant(
        &mut turns,
        &mut seq,
        &mut text_buf,
        &mut pending_thinking,
        &mut pending_tools,
    );
    turns
}

fn looks_like_shell_prompt(line: &str) -> bool {
    if let Some(at) = line.find('@') {
        if let Some(colon) = line[at..].find(':') {
            let after_colon = &line[at + colon..];
            return after_colon.contains("$ ") || after_colon.ends_with('$') || after_colon.contains("# ");
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    #[test]
    fn cleans_viewport_and_infers_working_state() {
        let block = BlockSnapshot {
            block_id: "block:1".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: "Claude Code".into(),
            label: None,
            program_name: "claude".into(),
            cwd: "/tmp/nonexistent-proj".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: None,
            output_seq: 100,
            statuses: BTreeMap::new(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        let snap = extract_dual_track(&block, "\n\nThinking... (esc to interrupt)\n");
        assert_eq!(snap.agent_name, "Claude Code");
        assert_eq!(snap.activity, AgentActivityState::Working);
    }

    /// With the server's activity (`activity.v1`), cards and `block.transcript` show it, not
    /// their own fold of records and screen words, so they agree with Fugue and Deck.
    #[test]
    fn the_servers_activity_decides_over_screen_words() {
        let mut block = BlockSnapshot {
            block_id: "block:9".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: "Claude Code".into(),
            label: None,
            program_name: "claude".into(),
            cwd: "/tmp/nonexistent-proj".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: None,
            output_seq: 100,
            statuses: BTreeMap::new(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        let busy = "\n\nThinking... (esc to interrupt)\n";
        let approve = "\nDo you want to proceed?\n";
        // No server activity (an old server): the legacy fold of screen words.
        assert_eq!(extract_dual_track(&block, busy).activity, AgentActivityState::Working);

        let mut activity = fugue_protocol::BlockActivity::idle(0);
        block.activity = Some(activity.clone());
        assert_eq!(extract_dual_track(&block, busy).activity, AgentActivityState::Idle);
        assert_eq!(
            extract_structured_transcript(&block, approve).activity,
            AgentActivityState::Idle,
            "an approval phrase on screen is the server's to judge"
        );
        for (phase, want) in [
            (Phase::Working, AgentActivityState::Working),
            (Phase::Blocked, AgentActivityState::WaitingForUser),
            (Phase::Done, AgentActivityState::Done),
            (Phase::Error, AgentActivityState::Error),
        ] {
            activity.phase = phase;
            block.activity = Some(activity.clone());
            assert_eq!(extract_dual_track(&block, "").activity, want);
            assert_eq!(extract_structured_transcript(&block, busy).activity, want);
        }
        // An exited block: what the server says, not "done" for any exit.
        block.exited = Some(0);
        activity.phase = Phase::Idle;
        block.activity = Some(activity);
        assert_eq!(extract_dual_track(&block, "").activity, AgentActivityState::Idle);
    }

    fn agent_block(program: &str, agent: Option<&str>) -> BlockSnapshot {
        BlockSnapshot {
            block_id: "block:new".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: String::new(),
            label: None,
            program_name: program.into(),
            cwd: "/tmp/nonexistent-unwritten".into(),
            cols: 160,
            rows: 40,
            cell_width: 9,
            cell_height: 20,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: None,
            output_seq: 1,
            statuses: BTreeMap::new(),
            activity: None,
            agent: agent.map(str::to_string),
            agent_title: None,
            agent_command: None,
            own_account: false,
        }
    }

    /// TRAE 0.221 before its first prompt, with `/model` open (the screen of the user report of
    /// 2026-12-18: its Feishu topic got this banner and each page of the picker as cards).
    const TRAE_MODEL_PICKER: &str = "\
  ▄▄▄▄▄▄▄
  █ ─ ─ █  TRAE CLI (v0.221.0)
   ▀▀▀▀▀▀
  ~/repos/shop-workspace
  permissions: YOLO mode
  Good morning, devbox.qa
  Tip: Use /resume to reopen a saved chat from inside TRAE CLI.

  Select Model
  Session   Review   Plan
  Type to search models
  ▲
  Seed-Code-UltraFast         Available for reasoning and image input                 75% model load
  Seed-Evolving               Available for reasoning and image input                 30% model load
  GPT-6.1-Sol (current)       Available for reasoning and image input, beta          100% quota left
";

    #[test]
    fn a_running_agent_with_no_conversation_written_shows_an_empty_one_not_its_screen() {
        let block = agent_block("traex", Some("traex"));
        let snap = extract_structured_transcript(&block, TRAE_MODEL_PICKER);
        assert_eq!(snap.source, "track_a_codex", "TRAE's own record, though it has none yet");
        assert_eq!(snap.source_path.as_deref(), Some(""));
        assert!(snap.turns.is_empty(), "the banner and the model picker are not a conversation: {:?}", snap.turns);

        let no_args = |_: i32| Vec::new();
        for (program, agent, source) in [
            ("traex", Some("traex"), Some("track_a_codex")),
            ("codex", Some("codex"), Some("track_a_codex")),
            ("agy", Some("agy"), Some("track_a_antigravity")),
            ("node", Some("cursor"), Some("track_a_cursor")),
            // The server reads no record of it: its screen is all there is.
            ("grok", Some("grok"), None),
            ("zsh", None, None),
        ] {
            assert_eq!(unwritten_conversation(&agent_block(program, agent), no_args), source, "{program}");
        }
        // Cursor started on an earlier chat has a conversation, which the server has yet to find.
        let resumed = |_: i32| vec!["agent".to_string(), "--resume".to_string(), "chat-1".to_string()];
        assert_eq!(unwritten_conversation(&agent_block("node", Some("cursor")), resumed), None);
        // An agent that has quit left its screen.
        let mut exited = agent_block("traex", Some("traex"));
        exited.exited = Some(0);
        assert_eq!(unwritten_conversation(&exited, no_args), None);
        assert_eq!(extract_structured_transcript(&exited, TRAE_MODEL_PICKER).source, "track_b_terminal");
    }

    #[test]
    fn parses_structured_track_b_turns_and_approval_prompt() {
        let block = BlockSnapshot {
            block_id: "block:2".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: "agy".into(),
            label: None,
            program_name: "agy".into(),
            cwd: "/tmp/nonexistent".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: None,
            output_seq: 101,
            statuses: BTreeMap::new(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        let screen = "\
devbox@dev:~/repo$ agy
> 检查构建状态
● Ran (cargo test)
▸ Thought for 4s
全部通过！
Do you want to proceed? [y/N]";
        let res = extract_structured_transcript(&block, screen);
        assert_eq!(res.agent_name, "Antigravity");
        assert_eq!(res.activity, AgentActivityState::WaitingForUser);
        // The lines that ask, not a sentence that only says there is a question.
        assert!(res.approval.unwrap().message.ends_with("Do you want to proceed? [y/N]"));
        assert!(res.turns.iter().any(|t| t.kind == TranscriptTurnKind::Command));
        assert!(res.turns.iter().any(|t| t.kind == TranscriptTurnKind::User && t.text == "检查构建状态"));
        assert!(res.turns.iter().any(|t| t.kind == TranscriptTurnKind::Assistant && t.tools.len() == 1 && t.thinking.is_some()));
    }

    /// agy's `ask_question` keeps its questions as a list in the full log; the compact one
    /// JSON-encodes them into a string (which no reader decoded, so a question waiting there never
    /// showed). Either reads the same question, with the same id; an answer clears it.
    #[test]
    fn an_agy_question_reads_the_same_from_either_log() {
        let questions = serde_json::json!([
            {"question": "Which renderer?", "options": ["(Recommended) Metal", "OpenGL", "Other"], "is_multi_select": false},
            {"question": "Which targets?", "options": [{"label": "macOS", "description": "the app"}, {"label": "Linux"}], "is_multi_select": true},
        ]);
        let call = |questions: serde_json::Value| {
            serde_json::json!({"step_index": 12, "type": "PLANNER_RESPONSE", "tool_calls": [
                {"name": "run_command", "args": {"CommandLine": "ls"}},
                {"name": "ask_question", "args": {"questions": questions}},
            ]})
            .to_string()
        };
        let dir = std::env::temp_dir().join(format!("fugue-agy-question-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let full = dir.join("transcript_full.jsonl");
        let compact = dir.join("transcript.jsonl");
        std::fs::write(&full, call(questions.clone()) + "\n").unwrap();
        std::fs::write(&compact, call(serde_json::Value::String(questions.to_string())) + "\n").unwrap();

        let from_full = agy_pending_question_in_log(&full).expect("the question in the full log");
        assert_eq!(agy_pending_question_in_log(&compact), Some(from_full.clone()), "the compact log's string of it");
        assert_eq!(from_full.tool_use_id, "agy-ask-12-Whichrenderer?");
        assert_eq!(from_full.total_questions, Some(2));
        assert_eq!(from_full.questions[0].header, "问题 1/2");
        assert_eq!(from_full.questions[0].options.iter().map(|o| o.label.as_str()).collect::<Vec<_>>(), ["(Recommended) Metal", "OpenGL"]);
        assert_eq!(from_full.questions[1].options[0].description, "the app");
        assert!(from_full.questions[1].multi_select);

        let answer = serde_json::json!({"step_index": 13, "type": "GENERIC", "status": "DONE", "content": "A1: Metal"}).to_string();
        std::fs::write(&full, call(questions) + "\n" + &answer + "\n").unwrap();
        assert_eq!(agy_pending_question_in_log(&full), None, "answered");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn parses_antigravity_transcript_records_as_the_cli_writes_them() {
        let lines = [
            r#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nfix the login test\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-02T14:24:44+08:00.\n</ADDITIONAL_METADATA>"}"#,
            r#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","thinking":"Look at the test first.","tool_calls":[{"name":"run_command","args":{"CommandLine":"cargo test login","toolSummary":"Run the login test"}},{"name":"read_file","args":{"Path":"/repo/src/login.rs"}}]}"#,
            r#"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Command exited with code 1."}"#,
            r#"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"The assertion compared the wrong field. Fixed."}"#,
            r#"{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nthanks\n</USER_REQUEST>"}"#,
            r#"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"You're welcome."}"#,
        ];
        let dir = std::env::temp_dir().join(format!("fugue-agy-records-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("transcript.jsonl");
        std::fs::write(&log, lines.join("\n") + "\n").unwrap();
        let turns = log_turns_for_test("agy", &log).expect("the transcript's turns");
        std::fs::remove_dir_all(&dir).ok();

        assert_eq!(
            turns.iter().map(|t| t.kind).collect::<Vec<_>>(),
            vec![
                TranscriptTurnKind::User,
                TranscriptTurnKind::Assistant,
                TranscriptTurnKind::User,
                TranscriptTurnKind::Assistant
            ]
        );
        assert_eq!(turns[0].text, "fix the login test");
        assert_eq!(turns[2].text, "thanks");

        // The two model steps of the first reply form one turn, in the order they happened.
        let reply = &turns[1];
        assert_eq!(reply.text, "The assertion compared the wrong field. Fixed.");
        assert_eq!(reply.thinking.as_deref(), Some("Look at the test first."));
        assert_eq!(
            reply.tools,
            vec![
                ToolSummary { name: "run_command".into(), detail: "Run the login test".into() },
                ToolSummary { name: "read_file".into(), detail: "/repo/src/login.rs".into() },
            ]
        );
        assert_eq!(
            reply.steps.iter().map(|s| s.kind).collect::<Vec<_>>(),
            vec![
                TimelineStepKind::Thinking,
                TimelineStepKind::Tool,
                TimelineStepKind::Tool,
                TimelineStepKind::Text
            ]
        );
        assert_eq!(turns[3].text, "You're welcome.");

        // The wire names are the ones the Deck client decodes.
        let json = serde_json::to_value(reply).unwrap();
        assert_eq!(json["steps"][0]["kind"], "thinking");
        assert_eq!(json["steps"][1]["tool"]["name"], "run_command");
        assert!(serde_json::to_value(&turns[0]).unwrap().get("steps").is_none());
    }

    #[test]
    fn claude_project_dir_and_compaction_summary_follow_claude_code() {
        assert_eq!(
            encode_claude_project_dir("/Users/demo/repos/shop_monorepo"),
            "-Users-demo-repos-shop-monorepo"
        );
        assert_eq!(encode_claude_project_dir("/home/demo/My App.v2"), "-home-demo-My-App-v2");
        assert_eq!(encode_claude_project_dir("/home/demo/项目"), "-home-demo---");

        let dir = std::env::temp_dir().join(format!("fugue-claude-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.jsonl");
        std::fs::write(
            &path,
            [
                r#"{"type":"user","message":{"role":"user","content":"port the MR"}}"#,
                r#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Ported."}]}}"#,
                r#"{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context. Summary: ..."}}"#,
                r#"{"type":"user","message":{"role":"user","content":"merge it"}}"#,
            ]
            .join("\n"),
        )
        .unwrap();
        let turns = log_turns_for_test("claude", &path).unwrap();
        std::fs::remove_dir_all(&dir).ok();
        let user_texts: Vec<&str> = turns
            .iter()
            .filter(|t| t.kind == TranscriptTurnKind::User)
            .map(|t| t.text.as_str())
            .collect();
        assert_eq!(user_texts, vec!["port the MR", "merge it"]);
    }

    /// Claude Code records the model's notes between tool calls as `thinking` blocks ending in a
    /// blank line, and its reasoning as empty ones (shape seen in 2.1.340 logs).
    #[test]
    fn claude_interim_notes_are_commentary_and_reasoning_stays_thinking() {
        assert!(is_claude_interim_note("The tests pass; next I check the build.\n\n"));
        assert!(!is_claude_interim_note(""));
        assert!(!is_claude_interim_note("plain reasoning without the blank line"));
        assert!(!is_claude_interim_note(&format!("{}\n\n", "x".repeat(2100))));

        let dir = std::env::temp_dir().join(format!("fugue-claude-notes-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.jsonl");
        std::fs::write(
            &path,
            [
                r#"{"type":"user","message":{"role":"user","content":"why is it broken?"}}"#,
                r#"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"","signature":"s"}]}}"#,
                r#"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"The server is four days old; next I read its lookup.\n\n","signature":"s"}]}}"#,
                r#"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#,
                r#"{"type":"assistant","message":{"id":"m2","role":"assistant","content":[{"type":"thinking","thinking":"a real thought","signature":"s"}]}}"#,
                r#"{"type":"assistant","message":{"id":"m3","role":"assistant","content":[{"type":"text","text":"Found it."}]}}"#,
            ]
            .join("\n"),
        )
        .unwrap();
        let turns = log_turns_for_test("claude", &path).unwrap();
        std::fs::remove_dir_all(&dir).ok();
        // As Deck reads it: one reply, the note a commentary step (not a thought), the reasoning
        // a thinking step; the Feishu topic shows the same, in that order.
        let reply = turns.iter().find(|t| t.kind == TranscriptTurnKind::Assistant).expect("the reply");
        assert_eq!(
            reply.steps.iter().map(|s| (s.kind, s.text.as_deref().unwrap_or(""))).collect::<Vec<_>>(),
            vec![
                (TimelineStepKind::Commentary, "The server is four days old; next I read its lookup."),
                (TimelineStepKind::Tool, ""),
                (TimelineStepKind::Thinking, "a real thought"),
                (TimelineStepKind::Text, "Found it."),
            ]
        );
        assert_eq!(
            crate::track_a::render_virtual_screen(&turns, true),
            vec![
                "> why is it broken?",
                "",
                "  The server is four days old; next I read its lookup.",
                "",
                "● Bash(ls)",
                "",
                "  💭 a real thought",
                "",
                "  Found it.",
            ]
        );
    }

    const ASK: &str = r#"{"type":"assistant","uuid":"a2","message":{"id":"msg_2","role":"assistant","content":[{"type":"tool_use","id":"toolu_ask","name":"AskUserQuestion","input":{"questions":[{"question":"Pick a database?","header":"DB","multiSelect":false,"options":[{"label":"SQLite","description":"file based"},{"label":"Postgres","description":"server"}]},{"question":"Pick features?","header":"Features","multiSelect":true,"options":[{"label":"Auth","description":"login"},{"label":"Audit"}]}]}}]}}"#;

    fn pending(lines: &[&str]) -> Option<PendingQuestion> {
        claude_pending_question(lines.iter().copied())
    }

    #[test]
    fn claude_question_without_a_result_is_pending() {
        let thinking = r#"{"type":"assistant","message":{"id":"msg_2","content":[{"type":"thinking","thinking":"ask"}]}}"#;
        let meta = r#"{"type":"attachment","attachment":{"type":"hook_success"}}"#;
        let q = pending(&[r#"{"type":"user","message":{"content":"set it up"}}"#, thinking, ASK, meta, r#"{"type":"ai-title","aiTitle":"x"}"#])
            .expect("pending");
        assert_eq!(q.tool_use_id, "toolu_ask");
        assert_eq!(q.questions.len(), 2);
        assert_eq!(q.questions[0].header, "DB");
        assert_eq!(q.questions[0].options[1].label, "Postgres");
        assert_eq!(q.questions[0].options[1].description, "server");
        assert!(!q.questions[0].multi_select);
        assert!(q.questions[1].multi_select);
        assert_eq!(q.questions[1].options[1].description, "");

        // Another call's result from the same reply does not answer it.
        let other = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_read","content":"ok"}]}}"#;
        assert!(pending(&[ASK, other]).is_some());
    }

    #[test]
    fn answered_cancelled_or_moved_past_claude_question_is_not_pending() {
        let answered = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_ask","content":"Your questions have been answered"}]},"toolUseResult":{"answers":{}}}"#;
        assert!(pending(&[ASK, answered]).is_none());
        let rejected = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_ask","is_error":true,"content":"The user doesn't want to proceed with this tool use."}]}}"#;
        assert!(pending(&[ASK, rejected]).is_none());
        // No result was logged, but the conversation went on: a new prompt, or a new reply.
        let prompt = r#"{"type":"user","message":{"content":"never mind"}}"#;
        assert!(pending(&[ASK, prompt]).is_none());
        let interrupted = r#"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#;
        assert!(pending(&[ASK, interrupted]).is_none());
        let reply = r#"{"type":"assistant","message":{"id":"msg_3","content":[{"type":"text","text":"Going on."}]}}"#;
        assert!(pending(&[ASK, reply]).is_none());
        // A question in a subagent's side chain is not the terminal's.
        let side = ASK.replacen(r#""type":"assistant""#, r#""type":"assistant","isSidechain":true"#, 1);
        assert!(pending(&[side.as_str()]).is_none());
        assert!(pending(&[]).is_none());
    }

    #[test]
    fn pending_question_is_optional_on_the_wire() {
        let old = r#"{"agent_name":"Claude Code","activity":"idle","source":"track_a_claude","turns":[],"viewport_tail":""}"#;
        let snap: StructuredTranscriptSnapshot = serde_json::from_str(old).unwrap();
        assert!(snap.pending_question.is_none());
        assert!(serde_json::to_value(&snap).unwrap().get("pending_question").is_none());

        let mut with = snap.clone();
        with.pending_question = pending(&[ASK]);
        let json = serde_json::to_value(&with).unwrap();
        assert_eq!(json["pending_question"]["tool_use_id"], "toolu_ask");
        assert_eq!(json["pending_question"]["questions"][1]["multi_select"], true);
        assert_eq!(json["pending_question"]["questions"][0]["options"][0]["description"], "file based");
    }

    #[test]
    fn pending_question_is_read_from_the_end_of_a_long_log() {
        let dir = std::env::temp_dir().join(format!("fugue-claude-ask-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.jsonl");
        let filler = format!(r#"{{"type":"user","message":{{"content":"{}"}}}}"#, "x".repeat(4000));
        let mut lines: Vec<String> = (0..200).map(|_| filler.clone()).collect();
        lines.push(ASK.to_string());
        std::fs::write(&path, lines.join("\n")).unwrap();
        let found = claude_pending_question_in_log(&path);
        std::fs::remove_dir_all(&dir).ok();
        assert_eq!(found.map(|q| q.tool_use_id), Some("toolu_ask".to_string()));
    }

    /// After a rewind (Esc Esc in Claude Code) Claude Code's log keeps the rewound prompt
    /// and its answer as a branch left behind; the conversation leaves it out, keeps parallel
    /// tool results that share a parent.
    #[test]
    fn claude_turns_leave_claude_codes_own_meta_records_out() {
        let dir = std::env::temp_dir().join(format!("fugue-meta-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("s.jsonl");
        let lines = [
            r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"[Image #1] 这张图的背景怎么改"}}"#,
            r#"{"type":"user","uuid":"m1","parentUuid":"u1","isMeta":true,"message":{"role":"user","content":"[Image: original 2560x2560, displayed at 1932x1932. Multiply coordinates by 1.33 to map to original image.]"}}"#,
            r#"{"type":"assistant","uuid":"a1","parentUuid":"m1","message":{"role":"assistant","content":[{"type":"text","text":"换成渐变即可。"}]}}"#,
        ];
        std::fs::write(&path, lines.join("\n") + "\n").unwrap();
        let turns = log_turns_for_test("claude", &path).unwrap();
        let users: Vec<&str> = turns
            .iter()
            .filter(|t| matches!(t.kind, TranscriptTurnKind::User))
            .map(|t| t.text.as_str())
            .collect();
        assert_eq!(users, vec!["[Image #1] 这张图的背景怎么改"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_background_task_notification_is_the_calls_result_not_a_prompt() {
        let dir = std::env::temp_dir().join(format!("fugue-tasknote-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("s.jsonl");
        let note = "<task-notification>\n<task-id>b593</task-id>\n<tool-use-id>toolu_1</tool-use-id>\n<status>completed</status>\n<summary>Background command \"Run tests\" completed (exit code 0)</summary>\n</task-notification>";
        let notification = serde_json::json!({
            "type": "user", "uuid": "n1", "parentUuid": "a1",
            "origin": {"kind": "task-notification", "producer": "session-task"},
            "message": {"role": "user", "content": note},
        });
        let lines = [
            r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"run the tests in the background"}}"#.to_string(),
            r#"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"Started."}]}}"#.to_string(),
            notification.to_string(),
            r#"{"type":"assistant","uuid":"a2","parentUuid":"n1","message":{"role":"assistant","content":[{"type":"text","text":"All passed."}]}}"#.to_string(),
        ];
        std::fs::write(&path, lines.join("\n") + "\n").unwrap();
        let turns = log_turns_for_test("claude", &path).unwrap();
        let users: Vec<String> = turns
            .iter()
            .filter(|t| matches!(t.kind, TranscriptTurnKind::User))
            .map(|t| t.text.clone())
            .collect();
        // As Deck reads it (`DeckClaudeTaskNotification`): the report belongs to the call that
        // started the work, not to a message from the user; the reply after it still shows.
        assert_eq!(users, vec!["run the tests in the background".to_string()]);
        assert!(turns.iter().any(|t| t.text.contains("All passed.")));
        assert!(turns.iter().all(|t| !t.text.contains("<task-notification>")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn claude_turns_leave_a_rewound_branch_out() {
        let dir = std::env::temp_dir().join(format!("fugue-claude-rewind-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("session.jsonl");
        std::fs::write(
            &path,
            [
                r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"ONE"}}"#,
                r#"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}},{"type":"tool_use","id":"t2","name":"Bash","input":{"command":"pwd"}}]}}"#,
                r#"{"type":"user","uuid":"r1","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"x"}]}}"#,
                r#"{"type":"user","uuid":"r2","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"y"}]}}"#,
                r#"{"type":"assistant","uuid":"a1b","parentUuid":"r2","message":{"role":"assistant","content":[{"type":"text","text":"answer ONE"}]}}"#,
                r#"{"type":"user","uuid":"u2","parentUuid":"a1b","message":{"role":"user","content":"TWO"}}"#,
                r#"{"type":"assistant","uuid":"a2","parentUuid":"u2","message":{"role":"assistant","content":[{"type":"text","text":"answer TWO"}]}}"#,
                r#"{"type":"user","uuid":"u3","parentUuid":"a1b","message":{"role":"user","content":"THREE"}}"#,
                r#"{"type":"assistant","uuid":"a3","parentUuid":"u3","message":{"role":"assistant","content":[{"type":"text","text":"answer THREE"}]}}"#,
            ]
            .join("\n"),
        )
        .unwrap();
        let turns = log_turns_for_test("claude", &path).unwrap();
        std::fs::remove_dir_all(&dir).ok();
        let texts: Vec<&str> = turns
            .iter()
            .filter(|t| !t.text.is_empty())
            .map(|t| t.text.as_str())
            .collect();
        assert_eq!(texts, vec!["ONE", "answer ONE", "THREE", "answer THREE"]);
    }

    /// A Claude Code process renamed after its version ("2.1.339"), its hooks reporting
    /// "claude-code": the server reads the conversation the process registered, which `/resume`
    /// changed, and its last answer whole (a 6,615-character review was cut at 6,000 with "…").
    #[test]
    fn claude_follows_the_registered_session_and_keeps_long_answers_whole() {
        let home = std::env::temp_dir().join(format!("fugue-claude-resume-{}", std::process::id()));
        let cwd = "/Users/demo/repos/demo_monorepo";
        let project = home.join(".claude/projects").join(encode_claude_project_dir(cwd));
        std::fs::create_dir_all(&project).unwrap();
        std::fs::create_dir_all(home.join(".claude/sessions")).unwrap();
        let answer: String = (0..120)
            .map(|n| format!("- `apps/demo-desktop/docs/topic-{n}.md`：文档仍写旧的构建顺序；\n"))
            .collect();
        assert!(answer.chars().count() > 6_000);
        let picked = "7c261fae-0000-4000-8000-000000000002";
        let text = serde_json::to_string(&answer).unwrap();
        std::fs::write(
            project.join(format!("{picked}.jsonl")),
            [
                r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"review the MR"}}"#.to_string(),
                format!(r#"{{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{{"id":"msg_01","role":"assistant","content":[{{"type":"text","text":{text}}}]}}}}"#),
                r#"{"type":"last-prompt","lastPrompt":"review the MR","leafUuid":"a1","sessionId":"x"}"#.to_string(),
                r#"{"type":"system","subtype":"informational","uuid":"r1","parentUuid":"a1","content":"resumed"}"#.to_string(),
                r#"{"type":"attachment","uuid":"r2","parentUuid":"r1","attachment":{"type":"hook_success","hookName":"SessionStart:resume","hookEvent":"SessionStart"}}"#.to_string(),
            ]
            .join("\n"),
        )
        .unwrap();
        // The conversation the tab was started with is the project's newest log.
        std::fs::write(
            project.join("56094620-0000-4000-8000-000000000001.jsonl"),
            r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"the first conversation"}}"#,
        )
        .unwrap();
        let pid = 2_000_000_001;
        std::fs::write(
            home.join(format!(".claude/sessions/{pid}.json")),
            format!(r#"{{"pid":{pid},"sessionId":"{picked}","cwd":"{cwd}","status":"idle"}}"#),
        )
        .unwrap();

        let unset = |_: i32| Some(None);
        let found = claude_registered_log(&home, &[pid, 0], &unset).unwrap();
        assert_eq!(found, project.join(format!("{picked}.jsonl")));
        assert_eq!(claude_registered_log(&home, &[2_000_000_002], &unset), None);
        let turns = log_turns_for_test("claude", &found).unwrap();
        std::fs::remove_dir_all(&home).ok();
        assert_eq!(turns.last().unwrap().text, answer.trim());

        let mut statuses = BTreeMap::new();
        statuses.insert(
            String::new(),
            fugue_protocol::ProgramStatusRecord {
                id: String::new(),
                state: 0,
                kind: 0,
                progress: 0,
                app: "claude-code".into(),
                message: String::new(),
                title: String::new(),
                updated_at_ms: 0,
                seen: false,
            },
        );
        let mut block = BlockSnapshot {
            block_id: "block:1".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: "MR review".into(),
            label: None,
            program_name: "2.1.339".into(),
            cwd: cwd.into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 0,
            foreground_group: 0,
            starting: false,
            exited: None,
            output_seq: 1,
            statuses: BTreeMap::new(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        assert!(!is_claude_block(&block));
        block.statuses = statuses;
        assert!(is_claude_block(&block));
    }

    #[test]
    fn a_message_past_the_limit_says_it_was_cut() {
        assert_eq!(truncate_message("短消息"), "短消息");
        let long = "长".repeat(MESSAGE_TEXT_LIMIT + 10);
        let shown = truncate_message(&long);
        assert!(shown.starts_with(&"长".repeat(MESSAGE_TEXT_LIMIT)));
        assert!(shown.ends_with(&format!("\n\n…（消息太长，这里只显示了前 {MESSAGE_TEXT_LIMIT} 字，共 {} 字）", MESSAGE_TEXT_LIMIT + 10)));
    }

    /// Prompt images are reported by hash, type and size, never inlined; their bytes come back
    /// by hash from the log; a second read decodes nothing; a tool result's image is not a
    /// prompt image.
    #[test]
    fn prompt_images_are_reported_by_reference_and_fetched_by_hash() {
        const RED_3X2: &str = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP4z8AAQQxwFgBB0gX7h/C5SAAAAABJRU5ErkJggg==";
        const BLUE_4X3: &str = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgaPiPQDg5AFJYEfX/xS0pAAAAAElFTkSuQmCC";
        let dir = std::env::temp_dir().join(format!("fugue-turn-images-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();

        let claude = dir.join("session.jsonl");
        std::fs::write(
            &claude,
            [
                format!(r#"{{"type":"user","uuid":"u1","parentUuid":null,"message":{{"role":"user","content":[{{"type":"text","text":"[Image #1] what is this"}},{{"type":"image","source":{{"type":"base64","media_type":"image/png","data":"{RED_3X2}"}}}}]}}}}"#),
                r#"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/tmp/x.png"}}]}}"#.to_string(),
                format!(r#"{{"type":"user","uuid":"r1","parentUuid":"a1","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"t1","content":[{{"type":"image","source":{{"type":"base64","media_type":"image/png","data":"{BLUE_4X3}"}}}}]}}]}}}}"#),
                r#"{"type":"assistant","uuid":"a2","parentUuid":"r1","message":{"role":"assistant","content":[{"type":"text","text":"a red square"}]}}"#.to_string(),
            ]
            .join("\n"),
        )
        .unwrap();
        let turns = log_turns_for_test("claude", &claude).unwrap();
        let user = turns.iter().find(|t| t.kind == TranscriptTurnKind::User).unwrap();
        assert_eq!(user.text, "[Image #1] what is this");
        assert_eq!(user.images.len(), 1);
        let red = &user.images[0];
        assert_eq!((red.media_type.as_str(), red.width, red.height), ("image/png", 3, 2));
        assert_eq!(red.hash.len(), 16);
        assert!(turns.iter().all(|t| t.kind == TranscriptTurnKind::User || t.images.is_empty()));

        // On the wire: the reference, not the bytes.
        let wire = serde_json::to_string(&user).unwrap();
        assert!(wire.contains(&format!(r#""hash":"{}""#, red.hash)), "{wire}");
        assert!(!wire.contains(RED_3X2), "the image's base64 is not in the transcript");
        let no_images = serde_json::to_string(&turns.last().unwrap()).unwrap();
        assert!(!no_images.contains("images"), "turns without images leave the field out");

        let decodes = crate::turn_images::decode_count();
        let again = log_turns_for_test("claude", &claude).unwrap();
        assert_eq!(again, turns);
        assert_eq!(crate::turn_images::decode_count(), decodes, "a second read decodes nothing");

        let (media, data) = crate::turn_images::fetch_base64(&red.hash).unwrap();
        assert_eq!((media.as_str(), data.as_str()), ("image/png", RED_3X2));
        assert!(crate::turn_images::fetch_base64("0000000000000000").is_none());

        // Codex logs pasted images as data URLs in `user_message`.
        let codex = dir.join("rollout.jsonl");
        std::fs::write(
            &codex,
            format!(r#"{{"type":"event_msg","payload":{{"type":"user_message","message":"[Image #1] and this?","images":["data:image/png;base64,{BLUE_4X3}"]}}}}"#),
        )
        .unwrap();
        let turns = log_turns_for_test("codex", &codex).unwrap();
        assert_eq!(turns.len(), 1);
        let blue = &turns[0].images[0];
        assert_eq!((blue.width, blue.height), (4, 3));
        let (_, data) = crate::turn_images::fetch_base64(&blue.hash).unwrap();
        assert_eq!(data, BLUE_4X3);

        // The log changed under the image (another conversation at that path): not served.
        std::fs::write(&codex, "{}\n").unwrap();
        assert!(crate::turn_images::fetch_base64(&blue.hash).is_none());
        std::fs::remove_dir_all(&dir).ok();
    }

    /// Deck's view (`deck_log::deck_view`) and the Feishu topics read a log once per change of the
    /// file: one parse (`deck_log`'s), and the turns shaped from it, until the file changes.
    #[test]
    fn deck_and_feishu_share_one_reading_of_a_log() {
        let dir = std::env::temp_dir().join(format!("fugue-shared-read-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("s.jsonl");
        let lines = [
            r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"run the tests"}}"#,
            r#"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"All passed."}]}}"#,
        ];
        std::fs::write(&path, lines.join("\n") + "\n").unwrap();

        let feishu = log_turns(DeckLog::Claude, &path);
        let deck = crate::deck_log::claude_end(&path);
        assert!(Arc::ptr_eq(&deck, &crate::deck_log::claude_end(&path)), "Deck reads the parse Feishu made");
        assert!(Arc::ptr_eq(&feishu, &log_turns(DeckLog::Claude, &path)), "the shaped turns are kept");
        assert_eq!(feishu.len(), 2);

        let mut more = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
        use std::io::Write as _;
        writeln!(more, r#"{{"type":"user","uuid":"u2","parentUuid":"a1","message":{{"role":"user","content":"and the build?"}}}}"#).unwrap();
        drop(more);
        let changed = log_turns(DeckLog::Claude, &path);
        assert!(!Arc::ptr_eq(&feishu, &changed), "a changed log is read again");
        assert_eq!(changed.last().map(|t| t.text.as_str()), Some("and the build?"));
        std::fs::remove_dir_all(&dir).ok();
    }

    /// A rollout as Codex 0.177+ writes it: prompts and replies as `response_item` messages and
    /// `item_completed` events, no `user_message` / `agent_message` events. With no tool call in
    /// it, it read as no turns, and the transcript was the terminal's screen.
    #[test]
    fn a_current_codex_rollout_without_tool_calls_reads_as_its_turns() {
        let dir = std::env::temp_dir().join(format!("fugue-codex-current-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let rollout = dir.join("rollout-2026-12-16T19-47-01-01a27ead-6014-7a5c-8761-ef427c7fc2e3.jsonl");
        let lines = [
            r#"{"timestamp":"2026-12-16T11:47:01.000Z","type":"session_meta","payload":{"id":"01a27ead-6014-7a5c-8761-ef427c7fc2e3","cwd":"/work/proj","cli_version":"0.178.0","source":"vscode"}}"#,
            r#"{"timestamp":"2026-12-16T11:47:01.100Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
            r#"{"timestamp":"2026-12-16T11:47:01.200Z","type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"<permissions instructions>never shown</permissions instructions>"}]}}"#,
            r#"{"timestamp":"2026-12-16T11:47:01.300Z","type":"turn_context","payload":{"turn_id":"t1","cwd":"/work/proj","model":"gpt-5.5"}}"#,
            r#"{"timestamp":"2026-12-16T11:47:01.400Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Why does training stall?"}]}}"#,
            r#"{"timestamp":"2026-12-16T11:47:01.500Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"UserMessage","id":"u1","client_id":"c1","content":[{"type":"text","text":"Why does training stall?","text_elements":[]}]}}}"#,
            r#"{"timestamp":"2026-12-16T11:47:09.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"AgentMessage","id":"m1","phase":"final_answer","content":[{"type":"Text","text":"The learning rate is too high."}]}}}"#,
            r#"{"timestamp":"2026-12-16T11:47:09.100Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"The learning rate is too high."}]}}"#,
            r#"{"timestamp":"2026-12-16T11:47:09.200Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":"The learning rate is too high."}}"#,
        ];
        std::fs::write(&rollout, lines.join("\n") + "\n").unwrap();

        let turns = log_turns_for_test("codex", &rollout).expect("the rollout's turns");
        let shown: Vec<(TranscriptTurnKind, &str)> = turns.iter().map(|t| (t.kind, t.text.as_str())).collect();
        assert_eq!(
            shown,
            vec![
                (TranscriptTurnKind::User, "Why does training stall?"),
                (TranscriptTurnKind::Assistant, "The learning rate is too high."),
            ]
        );
        // `/status`'s reading of it: the reply, not nothing.
        let card = track_a_summary("track_a_codex".into(), &turns).expect("the summary");
        assert_eq!(card.response_markdown, "The learning rate is too high.");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn tail_reader_handles_offsets_and_cache_invalidates_on_append() {
        let dir = std::env::temp_dir().join(format!("fugue-tail-cache-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("claude.jsonl");
        let line1 = r#"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"first question"}}"#;
        let line2 = r#"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"first answer"}]}}"#;
        std::fs::write(&log, format!("{line1}\n{line2}\n")).unwrap();

        let first = log_turns_for_test("claude", &log).unwrap();
        assert_eq!(first.len(), 2);
        assert_eq!(first[1].text, "first answer");

        // Cache hit returns identical turns.
        let cached = log_turns_for_test("claude", &log).unwrap();
        assert_eq!(cached, first);

        // Appending a new line changes file length & invalidates cache immediately.
        let line3 = r#"{"type":"user","uuid":"u2","parentUuid":"a1","message":{"role":"user","content":"second question"}}"#;
        let line4 = r#"{"type":"assistant","uuid":"a2","parentUuid":"u2","message":{"role":"assistant","content":[{"type":"text","text":"second answer"}]}}"#;
        {
            use std::io::Write;
            let mut f = std::fs::OpenOptions::new().append(true).open(&log).unwrap();
            writeln!(f, "{line3}").unwrap();
            writeln!(f, "{line4}").unwrap();
        }
        let updated = log_turns_for_test("claude", &log).unwrap();
        assert_eq!(updated.len(), 4);
        assert_eq!(updated[3].text, "second answer");

        // Small max_bytes drops partial head line while preserving exact byte offsets of tail lines.
        let tail = read_tail_lines_with_offsets(&log, 10, (line4.len() + 20) as u64).unwrap();
        assert!(!tail.is_empty());
        assert_eq!(tail.last().unwrap().1, line4);
        let expected_offset = (line1.len() + 1 + line2.len() + 1 + line3.len() + 1) as u64;
        assert_eq!(tail.last().unwrap().0, expected_offset);

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn cursor_ask_question_screen_and_key_sequences_work() {
        let screen = "\
╭──────────────────────────────────────────────────────────────────╮
│ 确认目标                                                          │
│                                                                  │
│ Question 1 of 2                                                  │
│ 1. 要优化哪些模块？ (multi-select)                               │
│                                                                  │
│     [ ] FugueDeck                                                │
│   › [ ] fugue-server                                             │
│     [ ] build.sh                                                 │
│     [ ] Other: (type to answer)                                  │
│                                                                  │
│ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │
╰──────────────────────────────────────────────────────────────────╯
→ Answer questions (Enter to select/next, Esc to skip)
";
        let q = cursor_pending_question_on_screen(screen).expect("should parse live cursor question");
        assert_eq!(q.picker_kind.as_deref(), Some("cursor"));
        assert_eq!(q.current_question, Some(0));
        assert_eq!(q.total_questions, Some(2));
        assert_eq!(q.highlighted_option, Some(1));
        assert_eq!(q.questions.len(), 1);
        assert!(q.questions[0].multi_select);
        assert_eq!(q.questions[0].options.len(), 3);

        // Text reply "1, 3" from highlighted=1 -> Up, Space, Down, Down, Enter.
        let chunks = cursor_text_reply_key_chunks("1, 3", &q);
        assert_eq!(
            chunks,
            vec![
                b"\x1b[A".to_vec(),
                b" ".to_vec(),
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                b"\r".to_vec()
            ]
        );

        // Skip reply -> Esc.
        assert_eq!(cursor_text_reply_key_chunks("跳过", &q), vec![b"\x1b".to_vec()]);

        // Custom text reply -> Down, Down (to Other at index 3), text, Enter.
        let custom_chunks = cursor_text_reply_key_chunks("全部模块", &q);
        assert_eq!(
            custom_chunks,
            vec![
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                "全部模块".as_bytes().to_vec(),
                b"\r".to_vec()
            ]
        );

        // Live Cursor queued follow-ups banner (both normal and after inline edit).
        let queue_screen = "\
┌─ follow-ups ──────────────────────────────────────────────────────────┐
│ ○ edited queued task · steering                                       │
│ ○ second queued task                                                  │
│ enter send now · ↑ select/edit · esc cancel                           │
└───────────────────────────────────────────────────────────────────────┘
";
        assert_eq!(
            cursor_queued_messages_on_screen(queue_screen),
            Some(vec![
                "edited queued task".to_string(),
                "second queued task".to_string()
            ])
        );
    }

    #[test]
    fn goal_footer_merges_log_duration_limits_and_clear() {
        let parse = |screen: &str| merged_goal_state(Some(GoalStateSnapshot {
            objective: "Ship it".into(), status: "paused".into(), duration_label: None,
        }), screen);
        let g = parse("Goal paused\n• Pursuing goal (12m 30s)").unwrap();
        assert_eq!((g.status.as_str(), g.duration_label.as_deref()), ("active", Some("12m 30s")));
        for footer in ["Goal stalled", "Goal hit usage limits", "Goal paused"] {
            let g = parse(&format!("{footer} (/goal resume)")).unwrap();
            assert_eq!(g.status, "paused");
            assert!(g.duration_label.is_none());
        }
        let done = parse("Goal achieved (4h)").unwrap();
        assert_eq!(done.status, "complete");
        assert_eq!(merged_goal_state(Some(done), "idle").unwrap().objective, "Ship it");
        assert!(parse("› Goal paused").is_none());
        assert!(parse(&format!("Goal active\n{}", "idle\n".repeat(30))).is_none());
        assert!(merged_goal_state(None, "Goal completed").is_none());
        assert!(parse("").is_some());
    }

    #[test]
    fn cursor_goal_requires_a_tool_and_ignores_subcommands() {
        use serde_json::json;
        let user = |text| json!({"role":"user","content":format!("<user_query>/goal {text}</user_query>")});
        let create = json!({"role":"assistant","content":[{"type":"tool-call","toolName":"CallDynamicTool",
            "args":{"toolName":"CreateGoal","arguments":{}}}]});
        assert!(cursor_logged_goal(&[user("Ship it")]).is_none());
        assert!(cursor_logged_goal(&[user("clear"), create.clone()]).unwrap().objective.is_empty());
        let mut rows = vec![user("Ship it"), create];
        assert_eq!(cursor_logged_goal(&rows).unwrap().objective, "Ship it");
        rows.push(json!({"role":"assistant","content":[{"type":"tool-call","toolName":"UpdateGoal","args":{"status":"cleared"}}]}));
        assert!(cursor_logged_goal(&rows).is_none());
    }

    #[test]
    fn extract_cursor_goal_state_tracks_active_paused_and_complete() {
        let active_screen = "\
  Goal active (42s) · Fix all remaining Fugue issues
  → Working on tests
";
        let goal = extract_cursor_goal_state(None, active_screen).expect("active goal from screen");
        assert_eq!(goal.status, "active");
        assert_eq!(goal.duration_label.as_deref(), Some("42s"));

        let paused_screen = "\
  Goal paused (1m 15s) · Waiting for input
";
        let paused = extract_cursor_goal_state(None, paused_screen).expect("paused goal from screen");
        assert_eq!(paused.status, "paused");
        assert_eq!(paused.duration_label.as_deref(), Some("1m 15s"));

        assert!(extract_cursor_goal_state(None, "normal terminal output").is_none());
    }

    /// Claude Code 2.1.340's picker for one multi-select question (tmux capture-pane): no
    /// "Enter to select", and Enter on an option only ticks it.
    const CLAUDE_MULTI_SCREEN: &str = "────────────────────────────────────────\n  Ask · Sound\n\n  Which sounds should change?\n  ❯ 1. [ ] Reveal\n           when the wheel stops\n    2. [ ] Correct\n           stamp and confetti\n    3. [ ] Wrong\n           card shake\n    4. [ ] Type something else\n       Submit\n\n  ↑/↓ to navigate · Space to toggle · Esc to cancel\n";
    const CLAUDE_SINGLE_SCREEN: &str = "────────────────────────────────────────\n  Ask  DB   Features   Submit\n\n  Pick a database?\n  ❯ 1. SQLite\n       file based\n    2. Postgres\n       server\n    3. MySQL\n       classic\n    4. Type something else\n\n  ↑/↓ to navigate · ←/→ to switch · Enter to select · Esc to cancel\n";
    const CLAUDE_REVIEW_SCREEN: &str = "  Ask  DB ✔   Features ✔   Submit\n\n  DB:        Postgres\n  Features:  Auth, Audit, Billing\n\n  ❯ 1. Submit answers\n    2. Cancel\n\n  ↑/↓ to navigate · ←/→ to switch · Enter to select · Esc to cancel\n";

    #[test]
    fn claude_picker_is_found_with_its_cursor_row() {
        let key = claude_question_key("Which sounds should change?");
        assert_eq!(claude_picker_cursor_row(CLAUDE_MULTI_SCREEN, &key), Some(0));
        assert_eq!(claude_picker_cursor_row(CLAUDE_SINGLE_SCREEN, &claude_question_key("Pick a database?")), Some(0));
        let moved = CLAUDE_MULTI_SCREEN.replace("❯ 1. [ ] Reveal", "  1. [✔] Reveal").replace("    3. [ ] Wrong", "  ❯ 3. [ ] Wrong");
        assert_eq!(claude_picker_cursor_row(&moved, &key), Some(2));
        // Another question, or the answer already given: nothing to type into.
        assert_eq!(claude_picker_cursor_row(CLAUDE_SINGLE_SCREEN, &key), None);
        assert_eq!(claude_picker_cursor_row("⏺ Answered Claude's questions:\n  ⎿  · Which sounds should change? → Reveal\n\n❯ \n", &key), None);
        assert_eq!(claude_picker_cursor_row(CLAUDE_MULTI_SCREEN, ""), Some(0));
        assert_eq!(claude_picker_cursor_row("$ ls\nfoo\n", ""), None);
        assert!(claude_review_on_screen(CLAUDE_REVIEW_SCREEN));
        assert!(!claude_review_on_screen(CLAUDE_MULTI_SCREEN));
    }

    #[test]
    fn claude_2_1_346_lower_case_footer_is_a_picker() {
        // Claude Code 2.1.346 writes the footer in lower case.
        let screen = CLAUDE_MULTI_SCREEN.replace("Space to toggle · Esc to cancel", "space to toggle · esc to cancel");
        let key = claude_question_key("Which sounds should change?");
        assert_eq!(claude_picker_cursor_row(&screen, &key), Some(0));
        let single = CLAUDE_SINGLE_SCREEN.replace("Enter to select · Esc to cancel", "enter to select · esc to cancel");
        assert_eq!(claude_picker_cursor_row(&single, &claude_question_key("Pick a database?")), Some(0));
    }

    fn keys(chunks: Vec<Vec<u8>>) -> Vec<String> {
        chunks
            .into_iter()
            .map(|c| match c.as_slice() {
                b"\x1b[B" => "down".to_string(),
                b"\x1b[A" => "up".to_string(),
                b"\r" => "enter".to_string(),
                b" " => "space".to_string(),
                other => format!("text:{}", String::from_utf8_lossy(other)),
            })
            .collect()
    }

    #[test]
    fn claude_multi_select_answers_tick_with_space_and_submit() {
        // A card button: the option ticked, then Down to "Submit" (row N + 1) and Enter.
        assert_eq!(keys(claude_picker_key_chunks(&[1], None, 3, true, 0)), ["down", "space", "down", "down", "down", "enter"]);
        // Several, with text of the user's own (typing on row N checks it; no Enter there).
        assert_eq!(
            keys(claude_picker_key_chunks(&[2, 0], Some("finger  rests"), 3, true, 0)),
            ["space", "down", "down", "space", "down", "text:finger rests", "down", "enter"]
        );
        // From wherever the cursor is.
        assert_eq!(keys(claude_picker_key_chunks(&[0], None, 3, true, 2)), ["up", "up", "space", "down", "down", "down", "down", "enter"]);
        // Single choice: Enter on the pick, or text on row N and Enter.
        assert_eq!(keys(claude_picker_key_chunks(&[2], None, 3, false, 0)), ["down", "down", "enter"]);
        assert_eq!(keys(claude_picker_key_chunks(&[], Some("DuckDB"), 3, false, 0)), ["down", "down", "down", "text:DuckDB", "enter"]);
        assert!(claude_picker_key_chunks(&[7], None, 3, true, 0).is_empty());
    }

    #[test]
    fn claude_text_replies_pick_options_or_answer_in_own_words() {
        let multi = PendingQuestionItem {
            question: "Which sounds should change?".into(),
            header: "Sound".into(),
            options: ["Reveal", "Correct", "Wrong"]
                .iter()
                .map(|l| PendingQuestionOption { label: l.to_string(), description: String::new() })
                .collect(),
            multi_select: true,
        };
        assert_eq!(
            keys(claude_text_reply_key_chunks("1,3", &multi, 0)),
            ["space", "down", "down", "space", "down", "down", "enter"]
        );
        assert_eq!(
            keys(claude_text_reply_key_chunks("手指停留1秒后", &multi, 0)),
            ["down", "down", "down", "text:手指停留1秒后", "down", "enter"]
        );
        let single = PendingQuestionItem { multi_select: false, ..multi };
        assert_eq!(keys(claude_text_reply_key_chunks("2", &single, 0)), ["down", "enter"]);
        assert_eq!(keys(claude_text_reply_key_chunks("1,3", &single, 0)), ["down", "down", "down", "text:1,3", "enter"]);
    }
}
