//! Fugue Agents' own reading of a Claude Code log, on the server: the conversation as Deck's
//! `DeckLocalTrackAReader` reads it on the Mac (`ClaudeLogFold`, `DeckClaudeTools`,
//! `DeckClaudeTaskNotification`, `appendOrMergeAssistantSteps`), with each tool call's output,
//! exit code, duration, diffs, to-dos and subagent log, in Deck's wire shape
//! (`DeckTranscriptTurn`). `block.transcript` gives a summary only (a tool's name and one
//! detail); the Web Shell's Deck mode and `block.deck_transcript` read this.
//!
//! - The log's end: the last 4 MB (the window's start moves in 1 MB steps), its latest 80 turns,
//!   with `earlier_offset` where the first of them starts when the log has more
//!   (`DeckLocalTrackAReader.readEndWindow` / `finishedLog`).
//! - A page of earlier records ("加载更早的记录"): the 4 MB before `before`.
//! - A subagent's own log (`<session>/subagents/agent-<id>.jsonl`), its steps.
//! - The newest `/goal` record (`DeckClaudeGoal`).
//!
//! Turn and step ids count up from each record's place in the file, so they stay as the log
//! grows and the window moves: a page holding turns can tell which ones changed.

use crate::turn_images::{image_in_log_at_offset, TurnImage};
use fugue_agents::codex_ask;
use parking_lot::Mutex;
use serde::Serialize;
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

/// How far back the read of a log's end goes (`tailByteLimit`), and a page of earlier records.
pub const TAIL_BYTES: u64 = 4 * 1024 * 1024;
/// The start of the end window moves in steps of this many bytes (`windowQuantum`).
pub const WINDOW_QUANTUM: u64 = 1024 * 1024;
/// The latest turns the read of a log's end returns (`maxReturnedTurns`).
pub const MAX_RETURNED_TURNS: usize = 80;
/// The most a read goes back looking for `TAIL_BYTES` of lines (`maxReadBytes`).
const MAX_READ_BYTES: u64 = 64 * 1024 * 1024;
/// The longest message shown whole (`messageTextLimit`).
const MESSAGE_TEXT_LIMIT: usize = 60_000;
const CUT_NOTICE_START: &str = "\n\n…（消息太长";
/// Inline image payloads shorter than this count against the window (`inlineImageMinBytes`).
const INLINE_IMAGE_MIN_BYTES: usize = 4096;
/// Diff lines kept per file (`DeckToolFileChange.maxLines`).
const DIFF_MAX_LINES: usize = 400;

// MARK: - Deck's wire shape

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Hunk {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub old_start: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub new_start: Option<i64>,
    pub lines: Vec<String>,
}

/// `DeckToolFileChange`.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileChange {
    pub path: String,
    /// `added`, `modified` or `deleted`.
    pub status: &'static str,
    pub hunks: Vec<Hunk>,
    pub additions: usize,
    pub deletions: usize,
    pub omitted_lines: usize,
}

impl FileChange {
    fn new(path: String, status: &'static str, hunks: Vec<Hunk>) -> Self {
        let (mut additions, mut deletions, mut omitted) = (0, 0, 0);
        let mut budget = DIFF_MAX_LINES;
        let mut kept = Vec::new();
        for hunk in hunks {
            for line in &hunk.lines {
                if line.starts_with('+') {
                    additions += 1
                } else if line.starts_with('-') {
                    deletions += 1
                }
            }
            if budget == 0 {
                omitted += hunk.lines.len();
                continue;
            }
            let mut cut = hunk;
            if cut.lines.len() > budget {
                omitted += cut.lines.len() - budget;
                cut.lines.truncate(budget);
            }
            budget -= cut.lines.len();
            if !cut.lines.is_empty() {
                kept.push(cut);
            }
        }
        FileChange { path, status, hunks: kept, additions, deletions, omitted_lines: omitted }
    }

    fn added(path: String, content: &str) -> Self {
        let lines: Vec<String> = split_lines(content).into_iter().map(|l| format!("+{l}")).collect();
        let hunks = if lines.is_empty() { vec![] } else { vec![Hunk { old_start: Some(0), new_start: Some(1), lines }] };
        Self::new(path, "added", hunks)
    }

    fn deleted(path: String, content: &str) -> Self {
        let lines: Vec<String> = split_lines(content).into_iter().map(|l| format!("-{l}")).collect();
        let hunks = if lines.is_empty() { vec![] } else { vec![Hunk { old_start: Some(1), new_start: Some(0), lines }] };
        Self::new(path, "deleted", hunks)
    }

    fn replacement_hunk(old: &str, new: &str) -> Hunk {
        Hunk { old_start: None, new_start: None, lines: line_diff(&split_lines(old), &split_lines(new)) }
    }

    fn unified_diff(path: String, text: &str, status: &'static str) -> Self {
        let mut hunks = Vec::new();
        let mut current: Option<Hunk> = None;
        for raw in split_lines(text) {
            if raw.starts_with("@@") {
                if let Some(c) = current.take() {
                    hunks.push(c);
                }
                let (old, new) = hunk_starts(&raw);
                current = Some(Hunk { old_start: old, new_start: new, lines: vec![] });
                continue;
            }
            if current.is_none() {
                if ["diff --git", "--- ", "+++ ", "index ", "new file mode", "deleted file mode"].iter().any(|p| raw.starts_with(p)) {
                    continue;
                }
                current = Some(Hunk { old_start: None, new_start: None, lines: vec![] });
            }
            if raw.starts_with('\\') {
                continue;
            }
            let line = if raw.is_empty() {
                " ".to_string()
            } else if raw.starts_with(['+', '-', ' ']) {
                raw
            } else {
                format!(" {raw}")
            };
            if let Some(c) = current.as_mut() {
                c.lines.push(line);
            }
        }
        if let Some(c) = current.filter(|c| !c.lines.is_empty()) {
            hunks.push(c);
        }
        Self::new(path, status, hunks)
    }

    fn claude_structured_patch(path: String, patch: &[Value], status: &'static str) -> Self {
        let hunks = patch
            .iter()
            .map(|h| Hunk {
                old_start: h.get("oldStart").and_then(int),
                new_start: h.get("newStart").and_then(int),
                lines: h
                    .get("lines")
                    .and_then(Value::as_array)
                    .map(|ls| {
                        ls.iter()
                            .filter_map(Value::as_str)
                            .filter(|l| !l.starts_with('\\'))
                            .map(|l| if l.is_empty() { " ".to_string() } else { l.to_string() })
                            .collect()
                    })
                    .unwrap_or_default(),
            })
            .collect();
        Self::new(path, status, hunks)
    }

    /// Codex's file changes: its log's map from path to `{type, content | unified_diff}`, or the
    /// app-server's list of `{path, kind: {type}, diff}` (`DeckToolFileChange.codexChanges`).
    pub fn codex_changes(raw: Option<&Value>) -> Vec<FileChange> {
        fn change(path: String, kind: &str, body: &str) -> FileChange {
            match kind {
                "add" => FileChange::added(path, body),
                "delete" => FileChange::deleted(path, body),
                _ => FileChange::unified_diff(path, body, "modified"),
            }
        }
        match raw {
            Some(Value::Object(map)) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                keys.into_iter()
                    .filter_map(|path| {
                        let entry = map.get(path)?.as_object()?;
                        let kind = entry.get("type").and_then(Value::as_str).unwrap_or("update");
                        let body = ["unified_diff", "content", "diff"].iter().find_map(|k| entry.get(*k).and_then(Value::as_str)).unwrap_or("");
                        let target = entry.get("move_path").and_then(Value::as_str).unwrap_or(path);
                        Some(change(target.to_string(), kind, body))
                    })
                    .collect()
            }
            Some(Value::Array(list)) => list
                .iter()
                .filter_map(|entry| {
                    let path = entry.get("path")?.as_str()?;
                    let kind = entry.get("kind");
                    let t = kind
                        .and_then(|k| k.get("type"))
                        .and_then(Value::as_str)
                        .or_else(|| kind.and_then(Value::as_str))
                        .unwrap_or("update");
                    let target = kind.and_then(|k| k.get("move_path")).and_then(Value::as_str).unwrap_or(path);
                    let body = ["diff", "unified_diff", "content"].iter().find_map(|k| entry.get(*k).and_then(Value::as_str)).unwrap_or("");
                    Some(change(target.to_string(), t, body))
                })
                .collect(),
            _ => vec![],
        }
    }
}

/// `DeckToolTodo`.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Todo {
    pub text: String,
    pub status: String,
}

/// `DeckToolSummary`.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Tool {
    pub name: String,
    pub detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_paths: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_error: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_changes: Option<Vec<FileChange>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub todos: Option<Vec<Todo>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result_summary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subagent_log: Option<String>,
}

/// `DeckTimelineStep`.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Step {
    pub id: String,
    /// `thinking`, `tool`, `commentary` or `text`.
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<Tool>,
    #[serde(rename = "itemID", skip_serializing_if = "Option::is_none")]
    pub item_id: Option<String>,
}

/// `DeckTranscriptTurn`, with `at`: where its first record starts in the log (Deck's `logOffset`,
/// never on Deck's own wire).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Turn {
    pub id: String,
    /// `user`, `assistant`, `command`, `system` or `notice`.
    pub kind: &'static str,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thinking: Option<String>,
    pub tools: Vec<Tool>,
    pub steps: Vec<Step>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<TurnImage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
}

impl Turn {
    fn new(id: String, kind: &'static str, text: String) -> Self {
        Turn { id, kind, text, thinking: None, tools: vec![], steps: vec![], output: None, model: None, effort: None, images: vec![], at: None }
    }
}

/// Turns read from a log, and where the first starts when the log has more before it
/// (`DeckParsedLog`).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ParsedLog {
    pub turns: Vec<Turn>,
    pub earlier_offset: Option<u64>,
    /// The latest exchange of Claude Code's side chat (`/btw`), read at the log's end only.
    pub side_chat: Option<SideChat>,
}

/// The latest question of Claude Code's side chat and its answer (`DeckSideChat`).
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct SideChat {
    pub question: String,
    /// Markdown; empty when the question got none.
    pub answer: String,
    /// Questions the side chat holds, this one the last.
    pub count: usize,
    /// The user wrote in the conversation again after it.
    pub followed: bool,
    #[serde(skip)]
    offset: u64,
}

/// Claude Code's side chat (`/btw`, 2.1.354): a `system` record with no text of its own, whose
/// `pluginRow` holds every question asked in it so far with its answer (Markdown). The last one,
/// None for any other record. Same rule as `DeckLocalTrackAReader.claudeSideChat`.
fn claude_side_chat(obj: &Value, offset: u64) -> Option<SideChat> {
    let row = obj.get("pluginRow")?;
    if row.get("plugin")?.as_str()? != "cc-plugin-btw" || row.pointer("/data/key")?.as_str()? != "chat" {
        return None;
    }
    let exchanges = row.pointer("/data/value")?.as_array()?;
    let last = exchanges.last()?;
    let question = last.get("question")?.as_str()?.trim();
    if question.is_empty() {
        return None;
    }
    let answer = last.get("answer").and_then(Value::as_str).unwrap_or("").trim();
    Some(SideChat { question: truncate_message(question), answer: truncate_message(answer), count: exchanges.len(), followed: false, offset })
}

/// The side chat of the Claude Code log at `path`, for `block.transcript` (`DeckSideChat`); the log is
/// read whole only when its end holds one.
pub fn side_chat_of(path: &Path) -> Option<SideChat> {
    use std::io::{Read, Seek, SeekFrom};
    const END: u64 = 1 << 20;
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(END))).ok()?;
    let mut end = Vec::new();
    file.take(END).read_to_end(&mut end).ok()?;
    let mark: &[u8] = b"\"cc-plugin-btw\"";
    if !end.windows(mark.len()).any(|w| w == mark) {
        return None;
    }
    claude_end(path).side_chat.clone()
}

// MARK: - Reading the log

/// One whole line of the log and where it starts.
struct Record {
    offset: u64,
    line: String,
}

struct Window {
    records: Vec<Record>,
    /// There are records before them.
    truncated: bool,
    /// For a page: where it ends.
    before: Option<u64>,
}

/// A line's length as it counts against the window: long inline image payloads left out
/// (`withoutInlineImages`).
fn slim_len(line: &[u8]) -> usize {
    if line.len() <= INLINE_IMAGE_MIN_BYTES {
        return line.len();
    }
    let mut cut = 0;
    for marker in [&b"\"data\":\""[..], &b";base64,"[..]] {
        let mut from = 0;
        while let Some(at) = find(&line[from..], marker) {
            let start = from + at + marker.len();
            let end = line[start..].iter().position(|&b| b == b'"').map(|p| start + p).unwrap_or(line.len());
            let payload = &line[start..end];
            if payload.len() >= INLINE_IMAGE_MIN_BYTES && !payload.contains(&b'\\') {
                cut += payload.len();
            }
            from = end.max(start);
            if from >= line.len() {
                break;
            }
        }
    }
    line.len() - cut.min(line.len())
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() {
        return None;
    }
    hay.windows(needle.len()).position(|w| w == needle)
}

fn read_range(file: &mut std::fs::File, start: u64, end: u64) -> Option<Vec<u8>> {
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = vec![0u8; (end - start) as usize];
    file.read_exact(&mut buf).ok()?;
    Some(buf)
}

/// The lines whole in `buf` (read from `start`): those after a newline, and the first one too
/// when `start` is the file's start. The last may lack its newline.
fn lines_of(buf: &[u8], start: u64) -> Vec<(u64, std::ops::Range<usize>)> {
    let mut out = Vec::new();
    let mut line_start = if start == 0 { Some(0) } else { None };
    for (i, &b) in buf.iter().enumerate() {
        if b == b'\n' {
            if let Some(s) = line_start {
                if i > s {
                    out.push((start + s as u64, s..i));
                }
            }
            line_start = Some(i + 1);
        }
    }
    if let Some(s) = line_start {
        if s < buf.len() {
            out.push((start + s as u64, s..buf.len()));
        }
    }
    out
}

/// The whole lines that end at `before` (or the file's end) and hold `max_bytes` (counted
/// without inline images); with `quantum`, back to the first line at or after the multiple of
/// `quantum` at or before where they would start (`readTail`).
fn read_window(path: &Path, max_bytes: u64, before: Option<u64>, quantum: Option<u64>) -> Option<Window> {
    let mut file = std::fs::File::open(path).ok()?;
    let file_end = file.metadata().ok()?.len();
    let end = before.map(|b| b.min(file_end)).unwrap_or(file_end);
    if end == 0 {
        return Some(Window { records: vec![], truncated: false, before });
    }
    let mut back = (1024 * 1024u64).min(end);
    let (buf, start, first_kept) = loop {
        let start = end - back;
        let buf = read_range(&mut file, start, end)?;
        let lines = lines_of(&buf, start);
        let mut kept = 0u64;
        let mut first = None;
        for (index, (_, range)) in lines.iter().enumerate().rev() {
            kept += slim_len(&buf[range.clone()]) as u64;
            if kept >= max_bytes {
                first = Some(index);
                break;
            }
        }
        if first.is_some() || start == 0 || back >= MAX_READ_BYTES {
            let first_offset = match first {
                Some(i) => Some(lines[i].0),
                None if start == 0 => Some(0),
                None => lines.first().map(|l| l.0),
            };
            break (buf, start, first_offset);
        }
        back = (back * 2).min(end).min(MAX_READ_BYTES);
    };
    let Some(mut first_offset) = first_kept else {
        return Some(Window { records: vec![], truncated: start > 0, before });
    };
    let (buf, start) = match quantum {
        Some(q) if first_offset > 0 => {
            let floor = first_offset / q * q;
            first_offset = floor;
            if floor <= start || floor == 0 {
                let from = floor.saturating_sub(1).min(start);
                if from < start {
                    (read_range(&mut file, from, end)?, from)
                } else {
                    (buf, start)
                }
            } else {
                (buf, start)
            }
        }
        _ => (buf, start),
    };
    let records: Vec<Record> = lines_of(&buf, start)
        .into_iter()
        .filter(|(offset, _)| *offset >= first_offset)
        .map(|(offset, range)| Record { offset, line: String::from_utf8_lossy(&buf[range]).into_owned() })
        .collect();
    let truncated = records.first().map(|r| r.offset > 0).unwrap_or(start > 0);
    Some(Window { records, truncated, before })
}

// MARK: - Claude Code's log, folded

struct ClaudeFold {
    path: PathBuf,
    side_chain: bool,
    /// Subagents' logs sit in the session's folder.
    session_dir: PathBuf,
}

#[derive(Default)]
struct ClaudeState {
    turns: Vec<Turn>,
    skip_next_command_output: bool,
    prompt_command: Option<(usize, String)>,
    side_chat: Option<SideChat>,
}

impl ClaudeFold {
    fn new(path: &Path, side_chain: bool) -> Self {
        let parent = path.parent().unwrap_or(Path::new(""));
        let session_dir = if parent.file_name().and_then(|n| n.to_str()) == Some("subagents") {
            parent.parent().unwrap_or(Path::new("")).to_path_buf()
        } else {
            path.with_extension("")
        };
        ClaudeFold { path: path.to_path_buf(), side_chain, session_dir }
    }

    fn fold(&self, obj: Option<&Value>, offset: u64, abandoned: &HashSet<String>, st: &mut ClaudeState) {
        let mut seq = offset;
        let Some(obj) = obj else { return };
        let Some(kind) = obj.get("type").and_then(Value::as_str) else { return };
        if kind == "system" {
            if let Some(chat) = claude_side_chat(obj, offset) {
                st.side_chat = Some(chat);
                return;
            }
        }
        if !self.side_chain && obj.get("isSidechain").and_then(Value::as_bool) == Some(true) {
            return;
        }
        if obj.get("uuid").and_then(Value::as_str).is_some_and(|id| abandoned.contains(id)) {
            return;
        }
        if obj.get("isMeta").and_then(Value::as_bool) == Some(true) {
            if kind == "user" {
                if let Some((index, text)) = st.prompt_command.clone() {
                    if Some(index + 1) == Some(st.turns.len()) && is_command_expansion(obj.get("message")) {
                        st.turns[index].kind = "user";
                        st.turns[index].text = truncate_message(&text);
                    }
                }
            }
            st.prompt_command = None;
            return;
        }
        if kind == "user" || kind == "assistant" {
            st.prompt_command = None;
        }
        if obj.get("isCompactSummary").and_then(Value::as_bool) == Some(true) {
            return;
        }
        if kind == "system" {
            if let Some((k, text)) = safeguard_notice(obj) {
                seq += 1;
                st.turns.push(Turn::new(format!("claude-sys-{seq}"), k, truncate(&text, 1200)));
            }
            return;
        }
        if kind == "attachment" {
            let a = obj.get("attachment");
            if let Some(text) = injected_prompt(a) {
                let blocks = a.and_then(|a| a.get("prompt")).and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
                let mut turn = Turn::new(format!("claude-u-{seq}"), "user", truncate_message(&text));
                turn.images = self.images(blocks, offset, "/attachment/prompt");
                st.turns.push(turn);
            } else if let Some(a) = a.filter(|a| a.get("type").and_then(Value::as_str) == Some("queued_command")) {
                if let Some(note) = a.get("prompt").and_then(Value::as_str).and_then(TaskNotification::parse) {
                    note.apply(&mut st.turns);
                }
            }
            return;
        }
        if kind == "user" {
            let Some(msg) = obj.get("message") else { return };
            let mut saw_tool_result = false;
            if let Some(items) = msg.get("content").and_then(Value::as_array) {
                for item in items.iter().filter(|i| i.get("type").and_then(Value::as_str) == Some("tool_result")) {
                    saw_tool_result = true;
                    if let Some(tid) = item.get("tool_use_id").and_then(Value::as_str) {
                        let text = tool_result_text(item.get("content")).replace("<persisted-output>", "").replace("</persisted-output>", "");
                        self.attach_tool_output(
                            st,
                            tid,
                            &text,
                            item.get("is_error").and_then(Value::as_bool) == Some(true),
                            obj.get("toolUseResult").and_then(Value::as_object),
                        );
                    }
                }
            }
            if saw_tool_result || obj.get("toolUseResult").is_some() {
                return;
            }
            let mut user_text = String::new();
            let mut images = vec![];
            match msg.get("content") {
                Some(Value::String(s)) => user_text = s.clone(),
                Some(Value::Array(items)) => {
                    let texts: Vec<&str> = items
                        .iter()
                        .filter(|i| i.get("type").and_then(Value::as_str) == Some("text"))
                        .filter_map(|i| i.get("text").and_then(Value::as_str))
                        .collect();
                    let has_image = items.iter().any(|i| i.get("type").and_then(Value::as_str) == Some("image"));
                    if has_image {
                        images = self.images(items, offset, "/message/content");
                    }
                    user_text = texts.join("\n");
                    if has_image && images.is_empty() && !user_text.contains("[Image") {
                        user_text = if user_text.is_empty() { "[图片]".into() } else { user_text + "\n[图片]" };
                    }
                }
                _ => {}
            }
            if let Some(note) = TaskNotification::parse(&user_text) {
                note.apply(&mut st.turns);
                return;
            }
            if user_text.starts_with("[Request interrupted by user") {
                st.turns.push(Turn::new(format!("claude-n-{seq}"), "notice", "已中断".into()));
                return;
            }
            if let Some(command) = slash_command(&user_text) {
                if command == "/clear" {
                    return;
                }
                if is_setting_command(&command) {
                    st.skip_next_command_output = true;
                    return;
                }
                st.skip_next_command_output = false;
                seq += 1;
                st.turns.push(Turn::new(format!("claude-c-{seq}"), "command", truncate(&command, 400)));
                if command.contains(' ') {
                    st.prompt_command = Some((st.turns.len() - 1, command));
                }
                return;
            }
            if let Some(printed) = local_command_output(&user_text) {
                if st.skip_next_command_output {
                    st.skip_next_command_output = false;
                    return;
                }
                if let Some(last) = st.turns.last_mut() {
                    if last.kind == "command" && last.output.is_none() && !printed.is_empty() {
                        last.output = Some(truncate(&printed, 1200));
                    }
                }
                return;
            }
            let cleaned = clean_user_text(&user_text);
            if (cleaned.is_empty() && images.is_empty()) || is_compaction_summary(&cleaned) {
                return;
            }
            seq += 1;
            let mut turn = Turn::new(format!("claude-u-{seq}"), "user", truncate_message(&cleaned));
            turn.images = images;
            st.turns.push(turn);
        } else if kind == "assistant" {
            let Some(msg) = obj.get("message") else { return };
            let Some(content) = msg.get("content").and_then(Value::as_array) else { return };
            if obj.get("isApiErrorMessage").and_then(Value::as_bool) == Some(true) {
                let text = content.iter().filter_map(|c| c.get("text").and_then(Value::as_str)).collect::<Vec<_>>().join("\n");
                let text = text.trim();
                if !text.is_empty() {
                    seq += 1;
                    st.turns.push(Turn::new(format!("claude-err-{seq}"), "system", truncate(text, 1200)));
                }
                return;
            }
            let mut new_steps = vec![];
            let cwd = obj.get("cwd").and_then(Value::as_str);
            for item in content {
                match item.get("type").and_then(Value::as_str) {
                    Some("thinking") => {
                        if let Some(t) = item.get("thinking").and_then(Value::as_str) {
                            let trimmed = t.trim();
                            if crate::dual_track::is_claude_interim_note(t) {
                                seq += 1;
                                new_steps.push(step(format!("claude-step-{seq}"), "text", Some(truncate_message(trimmed)), None, None));
                            } else if !trimmed.is_empty() {
                                seq += 1;
                                new_steps.push(step(format!("claude-step-{seq}"), "thinking", Some(truncate(trimmed, 2400)), None, None));
                            }
                        }
                    }
                    Some("tool_use") => {
                        let name = item.get("name").and_then(Value::as_str).unwrap_or("tool");
                        let tool = claude_tool(name, item.get("input").and_then(Value::as_object), cwd);
                        seq += 1;
                        let id = item.get("id").and_then(Value::as_str).map(String::from);
                        new_steps.push(step(format!("claude-step-{seq}"), "tool", None, Some(tool), id));
                    }
                    Some("text") => {
                        if let Some(t) = item.get("text").and_then(Value::as_str) {
                            let trimmed = t.trim();
                            if !trimmed.is_empty() {
                                seq += 1;
                                new_steps.push(step(format!("claude-step-{seq}"), "text", Some(truncate_message(trimmed)), None, None));
                            }
                        }
                    }
                    _ => {}
                }
            }
            if new_steps.is_empty() {
                return;
            }
            append_or_merge_assistant_steps(new_steps, "claude", &mut seq, &mut st.turns);
            if let Some(model) = msg.get("model").and_then(Value::as_str).filter(|m| m.starts_with("claude")) {
                if let Some(last) = st.turns.last_mut().filter(|t| t.kind == "assistant") {
                    last.model = Some(model.to_string());
                    if let Some(effort) = obj.get("effort").and_then(Value::as_str).filter(|e| !e.is_empty()) {
                        last.effort = Some(effort.to_string());
                    }
                }
            }
        }
    }

    fn attach_tool_output(&self, st: &mut ClaudeState, tool_use_id: &str, output: &str, is_error: bool, result: Option<&Map<String, Value>>) {
        let trimmed = output.trim();
        if tool_use_id.is_empty() {
            return;
        }
        let Some(last) = st.turns.last_mut().filter(|t| t.kind == "assistant") else { return };
        let clipped = if trimmed.is_empty() { None } else { Some(truncate(trimmed, 2400)) };
        for s in last.steps.iter_mut() {
            if s.kind != "tool" || s.item_id.as_deref() != Some(tool_use_id) {
                continue;
            }
            let Some(tool) = s.tool.as_mut() else { continue };
            if let Some(c) = &clipped {
                tool.output = Some(c.clone());
            }
            if is_error {
                tool.is_error = Some(true);
                if let Some(rest) = trimmed.strip_prefix("Exit code ") {
                    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect();
                    if let Ok(code) = digits.parse() {
                        tool.exit_code = Some(code);
                    }
                }
            }
            if let Some(result) = result {
                apply_result(result, tool);
            }
            if let Some(agent) = result.and_then(|r| r.get("agentId")).and_then(Value::as_str) {
                if !agent.is_empty() && !agent.contains('/') && !agent.contains("..") {
                    tool.subagent_log = Some(self.session_dir.join(format!("subagents/agent-{agent}.jsonl")).display().to_string());
                }
            }
        }
        // As Deck: the turn's last summary tool takes the output (its `lastIndex(where:)` looks
        // at the steps, not at the tool).
        if let Some(c) = clipped {
            if last.steps.iter().any(|s| s.item_id.as_deref() == Some(tool_use_id)) {
                if let Some(t) = last.tools.last_mut() {
                    t.output = Some(c);
                }
            }
        }
    }

    fn images(&self, blocks: &[Value], offset: u64, base: &str) -> Vec<TurnImage> {
        blocks
            .iter()
            .enumerate()
            .filter(|(_, b)| b.get("type").and_then(Value::as_str) == Some("image"))
            .filter_map(|(i, b)| {
                let source = b.get("source")?;
                if source.get("type").and_then(Value::as_str) != Some("base64") {
                    return None;
                }
                let data = source.get("data")?.as_str()?;
                let media = source.get("media_type").and_then(Value::as_str);
                image_in_log_at_offset(&self.path, offset, &format!("{base}/{i}/source/data"), data, media)
            })
            .collect()
    }
}

fn step(id: String, kind: &'static str, text: Option<String>, tool: Option<Tool>, item_id: Option<String>) -> Step {
    Step { id, kind, text, tool, item_id }
}

/// `appendOrMergeAssistantSteps`: the steps go into the trailing assistant turn (or a new one);
/// a text before a later thought or tool call becomes a remark; a thought repeated at once is
/// dropped; the turn's summary fields follow its steps.
pub fn append_or_merge_assistant_steps(new_steps: Vec<Step>, prefix: &str, seq: &mut u64, turns: &mut Vec<Turn>) {
    if new_steps.is_empty() {
        return;
    }
    let (mut combined, id, model, effort, at) = match turns.last() {
        Some(last) if last.kind == "assistant" => {
            let last = turns.pop().unwrap();
            (resolved_steps(&last), last.id, last.model, last.effort, last.at)
        }
        _ => {
            *seq += 1;
            (vec![], format!("{prefix}-a-{seq}"), None, None, None)
        }
    };
    for s in new_steps {
        if s.kind == "thinking" || s.kind == "tool" {
            for c in combined.iter_mut().filter(|c| c.kind == "text") {
                c.kind = "commentary";
            }
        }
        if s.kind == "thinking" {
            if let (Some(text), Some(prev)) = (&s.text, combined.iter().rev().find(|c| c.kind == "thinking")) {
                if prev.text.as_ref() == Some(text) {
                    continue;
                }
            }
        }
        combined.push(s);
    }
    if let Some(last_work) = combined.iter().rposition(|c| c.kind == "thinking" || c.kind == "tool") {
        for c in combined[..last_work].iter_mut().filter(|c| c.kind == "text") {
            c.kind = "commentary";
        }
    }
    let thinking: Vec<String> = combined
        .iter()
        .filter(|c| c.kind == "thinking")
        .filter_map(|c| c.text.as_deref().map(str::trim))
        .filter(|t| !t.is_empty())
        .map(String::from)
        .collect();
    let tools: Vec<Tool> = combined.iter().filter(|c| c.kind == "tool").filter_map(|c| c.tool.clone()).collect();
    let texts: Vec<&str> = combined
        .iter()
        .filter(|c| c.kind == "text")
        .filter_map(|c| c.text.as_deref().map(str::trim))
        .filter(|t| !t.is_empty())
        .collect();
    let mut turn = Turn::new(id, "assistant", truncate_message(&texts.join("\n\n")));
    turn.thinking = if thinking.is_empty() { None } else { Some(truncate(&thinking.join("\n\n"), 4000)) };
    turn.tools = tools;
    turn.steps = combined;
    turn.model = model;
    turn.effort = effort;
    turn.at = at;
    turns.push(turn);
}

fn resolved_steps(turn: &Turn) -> Vec<Step> {
    if !turn.steps.is_empty() {
        return turn.steps.clone();
    }
    let mut out = vec![];
    if let Some(t) = turn.thinking.as_deref().filter(|t| !t.trim().is_empty()) {
        out.push(step(format!("{}-synth-think", turn.id), "thinking", Some(t.to_string()), None, None));
    }
    for (i, t) in turn.tools.iter().enumerate() {
        out.push(step(format!("{}-synth-tool-{i}", turn.id), "tool", None, Some(t.clone()), None));
    }
    if !turn.text.trim().is_empty() {
        out.push(step(format!("{}-synth-text", turn.id), "text", Some(turn.text.clone()), None, None));
    }
    out
}

// MARK: - What Claude Code's tools mean (`DeckClaudeTools`)

fn int(v: &Value) -> Option<i64> {
    v.as_i64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0).map(|f| f as i64))
}

pub fn claude_tool(name: &str, input: Option<&Map<String, Value>>, cwd: Option<&str>) -> Tool {
    let empty = Map::new();
    let input = input.unwrap_or(&empty);
    let string = |key: &str| input.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    let relative = |path: Option<String>| -> String {
        let Some(path) = path else { return String::new() };
        if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
            let prefix = if cwd.ends_with('/') { cwd.to_string() } else { format!("{cwd}/") };
            if let Some(rest) = path.strip_prefix(&prefix) {
                return rest.to_string();
            }
        }
        path
    };
    let prefix_chars = |s: String, n: usize| -> String { s.chars().take(n).collect() };
    let mut tool = Tool { name: name.to_string(), ..Tool::default() };
    match name {
        "Bash" => {
            tool.detail = string("command").unwrap_or_default();
            tool.hint = string("description");
        }
        "Read" => {
            tool.detail = relative(string("file_path"));
            if let (Some(offset), Some(limit)) = (input.get("offset").and_then(int), input.get("limit").and_then(int)) {
                tool.result_summary = Some(format!("L{offset}–{}", offset + limit - 1));
            }
        }
        "Edit" => {
            let path = relative(string("file_path"));
            tool.detail = path.clone();
            let hunk = FileChange::replacement_hunk(
                input.get("old_string").and_then(Value::as_str).unwrap_or(""),
                input.get("new_string").and_then(Value::as_str).unwrap_or(""),
            );
            tool.file_changes = Some(vec![FileChange::new(path, "modified", vec![hunk])]);
            if input.get("replace_all").and_then(Value::as_bool) == Some(true) {
                tool.result_summary = Some("全部替换".into());
            }
        }
        "MultiEdit" => {
            let path = relative(string("file_path"));
            tool.detail = path.clone();
            let hunks = input
                .get("edits")
                .and_then(Value::as_array)
                .map(|edits| {
                    edits
                        .iter()
                        .map(|e| {
                            FileChange::replacement_hunk(
                                e.get("old_string").and_then(Value::as_str).unwrap_or(""),
                                e.get("new_string").and_then(Value::as_str).unwrap_or(""),
                            )
                        })
                        .collect()
                })
                .unwrap_or_default();
            tool.file_changes = Some(vec![FileChange::new(path, "modified", hunks)]);
        }
        "Write" => {
            let path = relative(string("file_path"));
            tool.detail = path.clone();
            tool.file_changes = Some(vec![FileChange::added(path, input.get("content").and_then(Value::as_str).unwrap_or(""))]);
        }
        "NotebookEdit" => tool.detail = relative(string("notebook_path")),
        "Grep" => {
            tool.detail = [string("pattern"), string("glob"), string("path").map(|p| relative(Some(p)))].into_iter().flatten().collect::<Vec<_>>().join(" · ")
        }
        "Glob" => tool.detail = [string("pattern"), string("path").map(|p| relative(Some(p)))].into_iter().flatten().collect::<Vec<_>>().join(" · "),
        "WebFetch" => {
            tool.detail = string("url").unwrap_or_default();
            tool.hint = string("prompt");
        }
        "WebSearch" => tool.detail = string("query").unwrap_or_default(),
        "Task" | "Agent" => {
            tool.detail = string("description").unwrap_or_default();
            tool.hint = string("prompt").map(|p| prefix_chars(p, 600));
            tool.result_summary = string("subagent_type");
        }
        "REPL" => {
            tool.detail = string("code").or_else(|| string("description")).unwrap_or_default();
            tool.hint = string("description");
        }
        "Poll" => tool.detail = "等待后台事件".into(),
        "Skill" => tool.detail = [string("skill"), string("args")].into_iter().flatten().collect::<Vec<_>>().join(" "),
        "SendMessage" => {
            tool.detail = string("to").map(|t| format!("→ {t}")).unwrap_or_default();
            tool.hint = string("summary").or_else(|| string("message").map(|m| prefix_chars(m, 600)));
        }
        "TaskStop" | "KillShell" => tool.detail = string("task_id").or_else(|| string("shell_id")).unwrap_or_default(),
        "ScheduleWakeup" => {
            let delay = input.get("delaySeconds").and_then(int).map(|d| format!("{d}s 后"));
            tool.detail = [delay, string("reason")].into_iter().flatten().collect::<Vec<_>>().join(" · ");
            tool.hint = string("prompt");
        }
        "AskUserQuestion" => {
            let questions = input.get("questions").and_then(Value::as_array).cloned().unwrap_or_default();
            tool.detail = questions.first().and_then(|q| q.get("question")).and_then(Value::as_str).unwrap_or("").to_string();
            tool.output = Some(
                questions
                    .iter()
                    .map(|q| {
                        let mut lines = vec![q.get("question").and_then(Value::as_str).unwrap_or("").to_string()];
                        for o in q.get("options").and_then(Value::as_array).into_iter().flatten() {
                            if let Some(l) = o.get("label").and_then(Value::as_str) {
                                lines.push(format!("  · {l}"));
                            }
                        }
                        lines.join("\n")
                    })
                    .collect::<Vec<_>>()
                    .join("\n\n"),
            );
        }
        "ExitPlanMode" => {
            tool.detail = "计划".into();
            tool.output = string("plan");
        }
        "TodoWrite" => {
            let todos: Vec<Todo> = input
                .get("todos")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|t| Todo {
                    text: t.get("content").and_then(Value::as_str).unwrap_or("").to_string(),
                    status: t.get("status").and_then(Value::as_str).unwrap_or("pending").to_string(),
                })
                .collect();
            let done = todos.iter().filter(|t| t.status == "completed").count();
            tool.detail = todos.iter().find(|t| t.status == "in_progress").map(|t| t.text.clone()).unwrap_or_default();
            tool.result_summary = Some(format!("{done}/{}", todos.len()));
            tool.todos = Some(todos);
        }
        _ => {
            let keys = [
                "command", "file_path", "path", "pattern", "query", "url", "description", "intention", "prompt", "code", "skill", "task_id", "to",
                "message", "title", "name", "summary",
            ];
            tool.detail = keys.iter().find_map(|k| string(k)).map(|s| prefix_chars(s, 140)).unwrap_or_default();
        }
    }
    if let Some(changes) = tool.file_changes.as_ref().filter(|c| !c.is_empty()) {
        tool.file_paths = Some(changes.iter().map(|c| c.path.clone()).collect());
    }
    tool
}

/// What a tool's logged result adds (`DeckClaudeTools.applyResult`).
fn apply_result(result: &Map<String, Value>, tool: &mut Tool) {
    let s = |k: &str| result.get(k).and_then(Value::as_str);
    if s("status") == Some("async_launched") || result.get("isAsync").and_then(Value::as_bool) == Some(true) {
        tool.output = None;
        tool.result_summary = Some([tool.result_summary.clone(), Some("后台运行中".to_string())].into_iter().flatten().collect::<Vec<_>>().join(" · "));
    } else if result.get("backgroundTaskId").is_some_and(Value::is_string) {
        tool.output = None;
        tool.result_summary = Some("后台运行中".into());
    }
    if s("status") == Some("completed") {
        if let Some(content) = result.get("content").and_then(Value::as_array).filter(|c| c.iter().all(Value::is_object)) {
            let report = content.iter().filter_map(|c| c.get("text").and_then(Value::as_str)).collect::<Vec<_>>().join("\n");
            if !report.is_empty() {
                tool.output = Some(report.chars().take(8000).collect());
            }
            tool.result_summary = TaskNotification::stats(s("agentType"), result.get("totalToolUseCount").and_then(int), result.get("totalTokens").and_then(int));
            if let Some(ms) = result.get("totalDurationMs").and_then(int).filter(|m| *m > 0) {
                tool.duration_ms = Some(ms);
            }
        }
    }
    if let Some(answers) = result.get("answers").and_then(Value::as_object).filter(|a| !a.is_empty()) {
        tool.result_summary = Some(answers.values().filter_map(Value::as_str).collect::<Vec<_>>().join("、"));
    }
    if let Some(files) = result.get("bashEditDiff").and_then(|d| d.get("files")).and_then(Value::as_array) {
        let changes: Vec<FileChange> = files
            .iter()
            .filter_map(|f| {
                let path = f.get("filePath")?.as_str()?;
                let hunks = f.get("hunks")?.as_array()?;
                Some(FileChange::claude_structured_patch(path.to_string(), hunks, "modified"))
            })
            .collect();
        if !changes.is_empty() {
            tool.file_changes = Some(changes);
        }
    }
    if let Some(patch) = result.get("structuredPatch").and_then(Value::as_array).filter(|p| !p.is_empty()) {
        let path = tool.file_changes.as_ref().and_then(|c| c.first()).map(|c| c.path.clone()).or_else(|| s("filePath").map(String::from));
        if let Some(path) = path {
            let created = s("type") == Some("create");
            tool.file_changes = Some(vec![FileChange::claude_structured_patch(path, patch, if created { "added" } else { "modified" })]);
        }
    }
    if let Some(file) = result.get("file").and_then(Value::as_object) {
        if let (Some(start), Some(count)) = (file.get("startLine").and_then(int), file.get("numLines").and_then(int)) {
            if count > 0 {
                let total = file.get("totalLines").and_then(int);
                tool.result_summary = Some(if start <= 1 && total == Some(count) { format!("{count} 行") } else { format!("L{start}–{}", start + count - 1) });
            }
        }
    }
    if tool.name == "Grep" || tool.name == "Glob" {
        if s("mode") == Some("content") && result.get("numLines").and_then(int).is_some() {
            tool.result_summary = Some(format!("{} 行", result.get("numLines").and_then(int).unwrap_or(0)));
        } else if let Some(files) = result.get("numFiles").and_then(int) {
            tool.result_summary = Some(format!("{files} 个文件"));
        }
    }
    if let Some(ms) = result.get("durationMs").and_then(int).filter(|m| *m > 0) {
        if tool.duration_ms.is_none() {
            tool.duration_ms = Some(ms);
        }
    }
}

/// Claude Code's report that background work finished (`DeckClaudeTaskNotification`).
struct TaskNotification {
    tool_use_id: Option<String>,
    status: String,
    summary: String,
    result: Option<String>,
    tool_uses: Option<i64>,
    tokens: Option<i64>,
    duration_ms: Option<i64>,
}

impl TaskNotification {
    fn parse(raw: &str) -> Option<Self> {
        let t = raw.trim();
        if !t.starts_with("<task-notification>") {
            return None;
        }
        let tag = |name: &str| tagged_text(name, t).filter(|v| !v.is_empty());
        Some(TaskNotification {
            tool_use_id: tag("tool-use-id"),
            status: tag("status").unwrap_or_default(),
            summary: tag("summary").unwrap_or_default(),
            result: tag("result"),
            tool_uses: tag("tool_uses").and_then(|v| v.parse().ok()),
            tokens: tag("subagent_tokens").and_then(|v| v.parse().ok()),
            duration_ms: tag("duration_ms").and_then(|v| v.parse().ok()),
        })
    }

    fn exit_code(&self) -> Option<i64> {
        let at = self.summary.rfind("(exit code ")?;
        let rest = &self.summary[at + "(exit code ".len()..];
        rest.chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect::<String>().parse().ok()
    }

    fn apply(&self, turns: &mut [Turn]) {
        let Some(id) = &self.tool_use_id else { return };
        if !["completed", "failed", "killed", "stopped"].contains(&self.status.as_str()) {
            return;
        }
        for turn in turns.iter_mut().rev().filter(|t| t.kind == "assistant") {
            let Some(step) = turn.steps.iter_mut().find(|s| s.kind == "tool" && s.item_id.as_deref() == Some(id)) else { continue };
            let Some(tool) = step.tool.as_mut() else { continue };
            if let Some(r) = &self.result {
                tool.output = Some(r.chars().take(8000).collect());
            }
            if let Some(d) = self.duration_ms.filter(|d| *d > 0) {
                tool.duration_ms = Some(d);
            }
            let exit = self.exit_code();
            if let Some(e) = exit {
                tool.exit_code = Some(e);
            }
            match self.status.as_str() {
                "completed" => {
                    tool.result_summary = Self::stats(None, self.tool_uses, self.tokens)
                        .or_else(|| tool.result_summary.as_ref().map(|s| s.replace(" · 后台运行中", "").replace("后台运行中", "")));
                    if exit.is_some_and(|e| e != 0) {
                        tool.is_error = Some(true);
                    }
                }
                "failed" => {
                    tool.is_error = Some(true);
                    tool.result_summary = Some("失败".into());
                }
                _ => tool.result_summary = Some("已停止".into()),
            }
            if tool.result_summary.as_deref() == Some("") {
                tool.result_summary = None;
            }
            return;
        }
    }

    fn stats(agent_type: Option<&str>, tool_uses: Option<i64>, tokens: Option<i64>) -> Option<String> {
        let parts: Vec<String> = [
            agent_type.map(String::from),
            tool_uses.map(|n| format!("{n} 次工具")),
            tokens.map(|n| format!("{} tok", if n >= 1000 { format!("{}", ((n as f64) / 1000.0).round() as i64) + "k" } else { n.to_string() })),
        ]
        .into_iter()
        .flatten()
        .collect();
        if parts.is_empty() { None } else { Some(parts.join(" · ")) }
    }
}

// MARK: - Claude Code's records

fn tagged_text(tag: &str, raw: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = raw.find(&open)? + open.len();
    let end = raw[start..].find(&close)? + start;
    Some(raw[start..end].trim().to_string())
}

fn tool_result_text(content: Option<&Value>) -> String {
    match content {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| {
                if let Some(t) = i.get("text").and_then(Value::as_str) {
                    return Some(t.to_string());
                }
                (i.get("type").and_then(Value::as_str) == Some("image")).then(|| "[图片]".to_string())
            })
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

fn safeguard_notice(obj: &Value) -> Option<(&'static str, String)> {
    let content = obj.get("content").and_then(Value::as_str).unwrap_or("").trim();
    if content.is_empty() {
        return None;
    }
    match obj.get("subtype").and_then(Value::as_str) {
        Some("model_refusal_fallback") => Some(("system", content.to_string())),
        Some("informational") if content.contains("safeguards stopped the response") => Some(("notice", "安全防护拦下了上面的回复 · 已继续".into())),
        _ => None,
    }
}

fn slash_command(raw: &str) -> Option<String> {
    let name = tagged_text("command-name", raw).filter(|n| !n.is_empty())?;
    let command = if name.starts_with('/') { name } else { format!("/{name}") };
    let args = tagged_text("command-args", raw).unwrap_or_default();
    Some(if args.is_empty() { command } else { format!("{command} {args}") })
}

fn injected_prompt(attachment: Option<&Value>) -> Option<String> {
    let a = attachment?.as_object()?;
    if a.get("type").and_then(Value::as_str) != Some("queued_command") || a.get("commandMode").and_then(Value::as_str) != Some("prompt") {
        return None;
    }
    if let Some(kind) = a.get("origin").and_then(|o| o.get("kind")).and_then(Value::as_str) {
        if kind != "human" {
            return None;
        }
    }
    let text = match a.get("prompt") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(blocks)) => {
            let parts: Vec<&str> = blocks.iter().filter(|b| b.get("type").and_then(Value::as_str) == Some("text")).filter_map(|b| b.get("text").and_then(Value::as_str)).collect();
            if parts.is_empty() && blocks.iter().any(|b| b.get("type").and_then(Value::as_str) == Some("image")) {
                "[图片]".to_string()
            } else {
                parts.join("\n")
            }
        }
        _ => return None,
    };
    let cleaned = clean_user_text(&text);
    if cleaned.is_empty() { None } else { Some(cleaned) }
}

fn is_command_expansion(message: Option<&Value>) -> bool {
    let text = match message.and_then(|m| m.get("content")) {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => return false,
    };
    let t = text.trim();
    !t.is_empty() && !t.starts_with('<')
}

fn is_setting_command(command: &str) -> bool {
    let name = command.split(' ').next().unwrap_or(command);
    name == "/model" || name == "/effort"
}

fn local_command_output(raw: &str) -> Option<String> {
    let t = raw.trim();
    if !t.starts_with("<local-command-stdout>") && !t.starts_with("<local-command-stderr>") {
        return None;
    }
    let body = tagged_text("local-command-stdout", t).or_else(|| tagged_text("local-command-stderr", t)).unwrap_or_default();
    Some(strip_ansi(&body).split('\n').map(str::trim).filter(|l| !l.is_empty()).collect::<Vec<_>>().join("\n"))
}

fn clean_user_text(raw: &str) -> String {
    let t = raw.trim();
    if t.is_empty() {
        return String::new();
    }
    let noise = ["<local-command-caveat>", "<local-command-stdout>", "<local-command-stderr>", "<command-name>", "<command-message>", "<system-reminder>"];
    if noise.iter().any(|p| t.starts_with(p)) {
        return String::new();
    }
    t.to_string()
}

fn is_compaction_summary(text: &str) -> bool {
    text.starts_with("This session is being continued from a previous conversation that ran out of context")
}

/// Escape sequences out of a terminal's text (`DeckTranscriptFallback.stripANSI`).
pub fn strip_ansi(raw: &str) -> String {
    static RES: OnceLock<Vec<regex::Regex>> = OnceLock::new();
    let res = RES.get_or_init(|| {
        [
            r"\x1bP[\s\S]*?\x1b\\",
            r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)",
            r"\x1b\[[0-?]*[ -/]*[@-~]",
            r"\x1b[()][A-Za-z0-9]",
            r"\x1b[@-Z\\-_]",
        ]
        .iter()
        .map(|p| regex::Regex::new(p).expect("ansi regex"))
        .collect()
    });
    let mut text = raw.replace("\r\n", "\n");
    for re in res {
        text = re.replace_all(&text, "").into_owned();
    }
    text = text.replace('\r', "");
    while text.contains("\n\n\n") {
        text = text.replace("\n\n\n", "\n\n");
    }
    text.trim_matches('\n').to_string()
}

// MARK: - Texts

fn truncate(s: &str, max_chars: usize) -> String {
    if s.len() <= max_chars {
        return s.to_string();
    }
    let mut it = s.char_indices();
    match it.nth(max_chars) {
        Some((at, _)) => format!("{}…", &s[..at]),
        None => s.to_string(),
    }
}

fn kept_head(text: &str) -> Option<&str> {
    if !text.ends_with("字）") {
        return None;
    }
    text.rfind(CUT_NOTICE_START).map(|at| &text[..at])
}

pub(crate) fn truncate_message(s: &str) -> String {
    if s.len() <= MESSAGE_TEXT_LIMIT {
        return s.to_string();
    }
    if kept_head(s).is_some_and(|k| k.chars().count() <= MESSAGE_TEXT_LIMIT) {
        return s.to_string();
    }
    let total = s.chars().count();
    match s.char_indices().nth(MESSAGE_TEXT_LIMIT) {
        Some((at, _)) => format!("{}{CUT_NOTICE_START}，这里只显示了前 {MESSAGE_TEXT_LIMIT} 字，共 {total} 字）", &s[..at]),
        None => s.to_string(),
    }
}

fn split_lines(text: &str) -> Vec<String> {
    if text.is_empty() {
        return vec![];
    }
    let mut lines: Vec<&str> = text.split('\n').collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    lines.into_iter().map(|l| l.strip_suffix('\r').unwrap_or(l).to_string()).collect()
}

fn hunk_starts(header: &str) -> (Option<i64>, Option<i64>) {
    let parts: Vec<&str> = header.split(' ').filter(|p| !p.is_empty()).collect();
    let start = |prefix: char| -> Option<i64> {
        let part = parts.iter().find(|p| p.starts_with(prefix))?;
        part[1..].split(',').next()?.parse().ok()
    };
    (start('-'), start('+'))
}

/// `DeckToolFileChange.lineDiff`: common lines as context, the rest removed then added.
fn line_diff(a: &[String], b: &[String]) -> Vec<String> {
    let mut head = 0;
    while head < a.len() && head < b.len() && a[head] == b[head] {
        head += 1;
    }
    let mut tail = 0;
    while tail < a.len() - head && tail < b.len() - head && a[a.len() - 1 - tail] == b[b.len() - 1 - tail] {
        tail += 1;
    }
    let mid_a = &a[head..a.len() - tail];
    let mid_b = &b[head..b.len() - tail];
    let mut middle: Vec<String> = vec![];
    if mid_a.len() * mid_b.len() > 250_000 || mid_a.is_empty() || mid_b.is_empty() {
        middle.extend(mid_a.iter().map(|l| format!("-{l}")));
        middle.extend(mid_b.iter().map(|l| format!("+{l}")));
    } else {
        let (n, m) = (mid_a.len(), mid_b.len());
        let mut table = vec![0i32; (n + 1) * (m + 1)];
        for i in (0..n).rev() {
            for j in (0..m).rev() {
                table[i * (m + 1) + j] = if mid_a[i] == mid_b[j] {
                    table[(i + 1) * (m + 1) + j + 1] + 1
                } else {
                    table[(i + 1) * (m + 1) + j].max(table[i * (m + 1) + j + 1])
                };
            }
        }
        let (mut i, mut j) = (0, 0);
        while i < n || j < m {
            if i < n && j < m && mid_a[i] == mid_b[j] {
                middle.push(format!(" {}", mid_a[i]));
                i += 1;
                j += 1;
            } else if j < m && (i == n || table[i * (m + 1) + j + 1] >= table[(i + 1) * (m + 1) + j]) {
                middle.push(format!("+{}", mid_b[j]));
                j += 1;
            } else {
                middle.push(format!("-{}", mid_a[i]));
                i += 1;
            }
        }
        let mut ordered = vec![];
        let (mut removed, mut added): (Vec<String>, Vec<String>) = (vec![], vec![]);
        for line in middle {
            if line.starts_with('-') {
                removed.push(line)
            } else if line.starts_with('+') {
                added.push(line)
            } else {
                ordered.append(&mut removed);
                ordered.append(&mut added);
                ordered.push(line);
            }
        }
        ordered.append(&mut removed);
        ordered.append(&mut added);
        middle = ordered;
    }
    let mut out: Vec<String> = a[..head].iter().map(|l| format!(" {l}")).collect();
    out.extend(middle);
    out.extend(a[a.len() - tail..].iter().map(|l| format!(" {l}")));
    out
}

// MARK: - Codex's (and TRAE's) rollout, folded (`CodexLogFold`)

#[derive(Default)]
struct CodexFacts {
    uses_item_events: bool,
    item_ids: HashSet<String>,
}

#[derive(Default)]
struct CodexState {
    turns: Vec<Turn>,
    seen_call_ids: HashSet<String>,
    context: Option<(String, Option<String>)>,
    stamped: usize,
    latest_input_images: Option<(Option<String>, Vec<TurnImage>)>,
}

impl CodexState {
    fn stamp_turns(&mut self) {
        while self.stamped < self.turns.len() {
            if let Some((model, effort)) = &self.context {
                if self.turns[self.stamped].model.is_none() {
                    self.turns[self.stamped].model = Some(model.clone());
                    self.turns[self.stamped].effort = effort.clone();
                }
            }
            self.stamped += 1;
        }
    }
}

fn codex_gather(obj: &Value, facts: &mut CodexFacts) {
    let payload = obj.get("payload");
    if obj.get("type").and_then(Value::as_str) == Some("event_msg") && payload.and_then(|p| p.get("type")).and_then(Value::as_str) == Some("item_completed") {
        facts.uses_item_events = true;
    }
    let Some(item) = payload.and_then(|p| p.get("item")) else { return };
    let Some(id) = item.get("id").and_then(Value::as_str) else { return };
    facts.item_ids.insert(id.to_string());
    for part in id.split(':').filter(|p| p.starts_with("call_")) {
        facts.item_ids.insert(part.to_string());
    }
    if let Some(call) = item.get("call_id").and_then(Value::as_str) {
        facts.item_ids.insert(call.to_string());
    }
}

fn codex_int(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::String(s) => s.parse().ok(),
        other => other.as_i64().or_else(|| other.as_f64().map(|f| f as i64)),
    }
}

fn codex_duration_ms(item: &Value) -> Option<i64> {
    if let Some(ms) = codex_int(item.get("duration_ms")) {
        return Some(ms);
    }
    let d = item.get("duration")?;
    let ms = codex_int(d.get("secs")).unwrap_or(0) * 1000 + codex_int(d.get("nanos")).unwrap_or(0) / 1_000_000;
    (ms > 0).then_some(ms)
}

fn codex_mcp_result_text(raw: Option<&Value>) -> Option<String> {
    match raw? {
        Value::String(s) => (!s.is_empty()).then(|| s.clone()),
        Value::Object(o) => {
            if let Some(m) = o.get("message").and_then(Value::as_str) {
                return Some(m.to_string());
            }
            let text = o.get("content").and_then(Value::as_array).into_iter().flatten().filter_map(|c| c.get("text").and_then(Value::as_str)).collect::<Vec<_>>().join("\n");
            (!text.is_empty()).then_some(text)
        }
        _ => None,
    }
}

fn codex_command_text(raw: Option<&Value>) -> String {
    match raw {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(parts)) => {
            let parts: Vec<&str> = parts.iter().filter_map(Value::as_str).collect();
            if parts.len() >= 3 && ["-lc", "-c"].contains(&parts[parts.len() - 2]) {
                parts[parts.len() - 1].to_string()
            } else {
                parts.join(" ")
            }
        }
        _ => String::new(),
    }
}

fn codex_joined_text(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.trim().to_string(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| match i {
                Value::String(s) => Some(s.trim().to_string()),
                Value::Object(o) => o.get("text").and_then(Value::as_str).map(|t| t.trim().to_string()),
                _ => None,
            })
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

fn summarize_dictionary_input(dict: Option<&Value>) -> String {
    let Some(dict) = dict.and_then(Value::as_object) else { return String::new() };
    for key in ["command", "CommandLine", "file_path", "path", "Path", "pattern", "query", "url", "description", "intention", "action", "prompt", "name"] {
        if let Some(v) = dict.get(key).and_then(Value::as_str).map(str::trim).filter(|v| !v.is_empty()) {
            return truncate(v, 140);
        }
    }
    String::new()
}

fn turn_error_text(raw: Option<&Value>) -> Option<String> {
    let raw = raw?;
    let message = raw.get("message").and_then(Value::as_str).or_else(|| raw.as_str()).unwrap_or("").trim().to_string();
    if message.is_empty() {
        return None;
    }
    let details = raw.get("additionalDetails").and_then(Value::as_str).unwrap_or("").trim();
    Some(if details.is_empty() || message.contains(details) { message } else { format!("{message}\n{details}") })
}

struct CodexFold {
    path: PathBuf,
}

impl CodexFold {
    fn tool_step(&self, seq: &mut u64, tool: Tool, item_id: Option<String>, st: &mut CodexState) {
        *seq += 1;
        let s = step(format!("codex-step-{seq}"), "tool", None, Some(tool), item_id);
        append_or_merge_assistant_steps(vec![s], "codex", seq, &mut st.turns);
    }

    fn user_images(&self, parts: &[Value], data_urls: &[&str], turn_id: Option<&str>, offset: u64, pointer: &str, st: &mut CodexState) -> Vec<TurnImage> {
        let image_parts: Vec<(usize, &Value)> = parts
            .iter()
            .enumerate()
            .filter(|(_, p)| ["local_image", "localImage", "image", "input_image"].contains(&p.get("type").and_then(Value::as_str).unwrap_or("")))
            .collect();
        let expected = image_parts.len() + data_urls.len();
        if expected == 0 {
            return vec![];
        }
        if let Some((tid, images)) = st.latest_input_images.clone() {
            if !images.is_empty() && (tid.is_none() || turn_id.is_none() || tid.as_deref() == turn_id) {
                st.latest_input_images = None;
                return images.into_iter().take(expected).collect();
            }
        }
        let mut found = vec![];
        for (i, part) in image_parts {
            let (key, url) = match (part.get("image_url").and_then(Value::as_str), part.get("url").and_then(Value::as_str)) {
                (Some(u), _) => ("image_url", u),
                (None, Some(u)) => ("url", u),
                _ => continue,
            };
            if let Some(im) = image_in_log_at_offset(&self.path, offset, &format!("{pointer}/{i}/{key}"), url, None) {
                found.push(im);
            }
        }
        for (i, url) in data_urls.iter().enumerate() {
            if let Some(im) = image_in_log_at_offset(&self.path, offset, &format!("/payload/images/{i}"), url, None) {
                found.push(im);
            }
        }
        found
    }

    fn attach_output(st: &mut CodexState, call_id: Option<&str>, output: &str) {
        let Some(call_id) = call_id.filter(|c| !c.is_empty()) else { return };
        let trimmed = output.trim();
        if trimmed.is_empty() {
            return;
        }
        let Some(last) = st.turns.last_mut().filter(|t| t.kind == "assistant") else { return };
        let clipped = truncate(trimmed, 2400);
        for s in last.steps.iter_mut().filter(|s| s.item_id.as_deref() == Some(call_id)) {
            // An async question's `{"accepted":true}` is no answer: its row keeps the questions.
            if let Some(t) = s.tool.as_mut().filter(|t| t.name != codex_ask::QUESTION_TOOL_NAME) {
                t.output = Some(clipped.clone());
            }
        }
    }

    /// Codex's async question (`request_user_input_async`, `codex_ask`) as Claude Code's
    /// AskUserQuestion row: the first question, the questions with their options; the answer
    /// joins it when the reply comes.
    fn question_step(&self, seq: &mut u64, call_id: Option<String>, questions: &[codex_ask::Question], st: &mut CodexState) {
        let (detail, output) = codex_ask::tool_detail_and_output(questions);
        let tool = Tool { name: codex_ask::QUESTION_TOOL_NAME.into(), detail, output: Some(output), ..Tool::default() };
        self.tool_step(seq, tool, call_id, st);
    }

    /// A user message: a reply to async questions marks them answered and shows as its answers;
    /// any other text is the user's prompt.
    fn user_turn(&self, seq: &mut u64, msg: &str, images: Vec<TurnImage>, st: &mut CodexState) {
        let mut text = msg.to_string();
        if let Some(answers) = codex_ask::parse_reply(msg) {
            for turn in st.turns.iter_mut().rev() {
                for s in turn.steps.iter_mut() {
                    let Some(id) = s.item_id.as_deref() else { continue };
                    let mine: Vec<&str> = answers.iter().filter(|a| a.call_id == id).map(|a| a.answer.as_str()).collect();
                    if let (false, Some(t)) = (mine.is_empty(), s.tool.as_mut()) {
                        t.result_summary = Some(mine.join("、"));
                    }
                }
            }
            text = codex_ask::reply_summary(&answers);
        }
        if text.is_empty() && images.is_empty() {
            return;
        }
        *seq += 1;
        let mut t = Turn::new(format!("codex-u-{seq}"), "user", truncate_message(&text));
        t.images = images;
        st.turns.push(t);
    }

    fn fold(&self, obj: Option<&Value>, offset: u64, facts: &CodexFacts, st: &mut CodexState) {
        let Some(obj) = obj else { return };
        st.stamp_turns();
        let mut seq = offset;
        let record_type = obj.get("type").and_then(Value::as_str).unwrap_or("");
        let payload = obj.get("payload").filter(|p| p.is_object()).unwrap_or(obj);
        let ptype = payload.get("type").and_then(Value::as_str).unwrap_or("");
        let text = |k: &str| payload.get(k).and_then(Value::as_str);

        if record_type == "response_item" && ptype == "message" && text("role") == Some("user") {
            if let Some(content) = payload.get("content").and_then(Value::as_array) {
                if content.iter().any(|c| c.get("type").and_then(Value::as_str) == Some("input_image")) {
                    let images = content
                        .iter()
                        .enumerate()
                        .filter(|(_, c)| c.get("type").and_then(Value::as_str) == Some("input_image"))
                        .filter_map(|(i, c)| {
                            let url = c.get("image_url")?.as_str()?;
                            image_in_log_at_offset(&self.path, offset, &format!("/payload/content/{i}/image_url"), url, None)
                        })
                        .collect();
                    let turn_id = payload.pointer("/internal_chat_message_metadata_passthrough/turn_id").and_then(Value::as_str).map(String::from);
                    st.latest_input_images = Some((turn_id, images));
                }
            }
        }
        if record_type == "turn_context" {
            if let Some(model) = text("model").map(str::trim).filter(|m| !m.is_empty()) {
                let effort = text("effort").or_else(|| text("reasoning_effort")).map(str::trim).filter(|e| !e.is_empty()).map(String::from);
                st.context = Some((model.to_string(), effort));
            }
            return;
        }
        if ptype == "item_completed" {
            let Some(item) = payload.get("item") else { return };
            let item_type = item.get("type").and_then(Value::as_str).unwrap_or("");
            let item_id = item.get("id").and_then(Value::as_str).map(String::from);
            let tool = |name: &str, detail: String| Tool { name: name.to_string(), detail, ..Tool::default() };
            match item_type {
                "UserMessage" => {
                    let msg = codex_joined_text(item.get("content"));
                    let parts = item.get("content").and_then(Value::as_array).cloned().unwrap_or_default();
                    let images = self.user_images(&parts, &[], payload.get("turn_id").and_then(Value::as_str), offset, "/payload/item/content", st);
                    self.user_turn(&mut seq, &msg, images, st);
                }
                "Reasoning" => {
                    let combined = ["summary_text", "summary", "raw_content", "content"]
                        .iter()
                        .map(|k| codex_joined_text(item.get(*k)))
                        .filter(|t| !t.is_empty())
                        .collect::<Vec<_>>()
                        .join("\n");
                    let combined = combined.trim();
                    if combined.is_empty() {
                        return;
                    }
                    seq += 1;
                    let s = step(format!("codex-step-{seq}"), "thinking", Some(truncate(combined, 2400)), None, item_id);
                    append_or_merge_assistant_steps(vec![s], "codex", &mut seq, &mut st.turns);
                }
                "CommandExecution" => {
                    let cmd = codex_command_text(item.get("command"));
                    let output = item.get("aggregated_output").and_then(Value::as_str).or_else(|| item.get("formatted_output").and_then(Value::as_str)).map(str::trim);
                    let backgrounded = item.get("status").and_then(Value::as_str) == Some("backgrounded");
                    if let Some(call) = item.get("call_id").and_then(Value::as_str) {
                        st.seen_call_ids.insert(call.to_string());
                    }
                    let mut t = tool("Bash", cmd);
                    t.output = output.filter(|o| !o.is_empty()).map(|o| truncate(o, 2400));
                    t.exit_code = if backgrounded { None } else { codex_int(item.get("exit_code")) };
                    t.duration_ms = codex_duration_ms(item);
                    if backgrounded {
                        t.result_summary = Some("后台运行".into());
                    }
                    self.tool_step(&mut seq, t, item_id, st);
                }
                "ImageView" => self.tool_step(&mut seq, tool("ImageView", item.get("path").and_then(Value::as_str).unwrap_or("").into()), item_id, st),
                "Sleep" => {
                    let ms = codex_int(item.get("duration_ms")).unwrap_or(0);
                    self.tool_step(&mut seq, tool("Sleep", format!("{}s", ms / 1000)), item_id, st)
                }
                "FileChange" => {
                    let changes = FileChange::codex_changes(item.get("changes"));
                    let paths: Vec<String> = changes.iter().map(|c| c.path.clone()).collect();
                    let mut t = tool("Edit", if paths.is_empty() { "修改文件".into() } else { paths.join(", ") });
                    let status = item.get("status").and_then(Value::as_str).unwrap_or("");
                    t.file_paths = (!paths.is_empty()).then_some(paths);
                    t.file_changes = (!changes.is_empty()).then_some(changes);
                    t.is_error = (status == "failed" || status == "declined").then_some(true);
                    self.tool_step(&mut seq, t, item_id, st);
                }
                "McpToolCall" => {
                    let server = item.get("server").and_then(Value::as_str).unwrap_or("");
                    let name = item.get("tool").and_then(Value::as_str).unwrap_or("");
                    if name == "update_running_summary" {
                        return;
                    }
                    let full = [server, name].iter().filter(|x| !x.is_empty()).cloned().collect::<Vec<_>>().join(".");
                    let mut t = tool(if full.is_empty() { "MCP" } else { &full }, summarize_dictionary_input(item.get("arguments")));
                    // As Deck: a `result` of null is a result (no text), not a reason to show `error`.
                    t.output = codex_mcp_result_text(item.get("result").or_else(|| item.get("error"))).map(|o| truncate(&o, 2400));
                    if item.get("status").and_then(Value::as_str) == Some("failed") {
                        t.is_error = Some(true);
                    }
                    t.duration_ms = codex_duration_ms(item);
                    self.tool_step(&mut seq, t, item_id, st);
                }
                "WebSearch" => self.tool_step(&mut seq, tool("WebSearch", item.get("query").and_then(Value::as_str).unwrap_or("").into()), item_id, st),
                "Extension" => {
                    let kind = item.get("kind").and_then(Value::as_str).unwrap_or("Extension");
                    let action = item.get("action");
                    let a = |k: &str| action.and_then(|x| x.get(k)).and_then(Value::as_str);
                    let mut name = kind.to_string();
                    let mut detail = item.get("query").and_then(Value::as_str).or_else(|| a("query")).unwrap_or("").to_string();
                    match (kind, a("type")) {
                        ("web.search", Some("openPage")) => {
                            name = "WebFetch".into();
                            detail = a("url").map(String::from).unwrap_or(detail);
                        }
                        ("web.search", Some("findInPage")) => {
                            name = "WebFetch".into();
                            detail = [a("pattern").map(|p| format!("“{p}”")), a("url").map(String::from)].into_iter().flatten().collect::<Vec<_>>().join(" · ");
                        }
                        ("web.search", _) => name = "WebSearch".into(),
                        ("clock.sleep", _) => {
                            name = "Sleep".into();
                            detail = format!("{}s", codex_int(item.get("durationMs")).unwrap_or(0) / 1000);
                        }
                        ("image_gen.generation", _) => {
                            name = "ImageGen".into();
                            detail = item.get("savedPath").and_then(Value::as_str).or_else(|| item.get("revisedPrompt").and_then(Value::as_str)).unwrap_or("").into();
                        }
                        _ => {}
                    }
                    self.tool_step(&mut seq, tool(&name, truncate(&detail, 300)), item_id, st);
                }
                "AgentMessage" => {
                    let questions = codex_ask::questions_of_item(item);
                    if !questions.is_empty() {
                        self.question_step(&mut seq, item_id, &questions, st);
                        return;
                    }
                    let msg = codex_joined_text(item.get("content"));
                    if msg.is_empty() {
                        return;
                    }
                    let commentary = item.get("phase").and_then(Value::as_str).map(str::to_lowercase).as_deref() == Some("commentary");
                    seq += 1;
                    let s = step(format!("codex-step-{seq}"), if commentary { "commentary" } else { "text" }, Some(truncate_message(&msg)), None, item_id);
                    append_or_merge_assistant_steps(vec![s], "codex", &mut seq, &mut st.turns);
                }
                _ => {}
            }
            return;
        }
        if !facts.uses_item_events && ptype == "user_message" {
            if let Some(msg) = text("message") {
                let trimmed = msg.trim();
                let urls: Vec<&str> = payload.get("images").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str).collect();
                let images = self.user_images(&[], &urls, None, offset, "", st);
                self.user_turn(&mut seq, trimmed, images, st);
            }
        } else if ptype == "agent_reasoning" || (record_type == "response_item" && ptype == "reasoning") {
            let sum = codex_joined_text(payload.get("summary"));
            let raw = text("text").map(String::from).unwrap_or_else(|| codex_joined_text(payload.get("content")));
            let combined = [sum, raw].into_iter().filter(|t| !t.is_empty()).collect::<Vec<_>>().join("\n");
            let combined = combined.trim();
            if !combined.is_empty() {
                seq += 1;
                let s = step(format!("codex-step-{seq}"), "thinking", Some(truncate(combined, 2400)), None, None);
                append_or_merge_assistant_steps(vec![s], "codex", &mut seq, &mut st.turns);
            }
        } else if record_type == "event_msg"
            && (ptype == "task_complete" || ptype == "error")
            && turn_error_text(if ptype == "error" { Some(payload) } else { payload.get("error") }).is_some()
        {
            let message = turn_error_text(if ptype == "error" { Some(payload) } else { payload.get("error") }).unwrap_or_default();
            seq += 1;
            let turn_id = text("turn_id").map(String::from).unwrap_or_else(|| seq.to_string());
            st.turns.push(Turn::new(format!("codex-err-{turn_id}"), "system", truncate(&message, 1200)));
        } else if ptype == "turn_aborted" {
            seq += 1;
            st.turns.push(Turn::new(format!("codex-n-{seq}"), "notice", "已中断".into()));
        } else if ptype == "function_call" || ptype == "custom_tool_call" {
            let call_id = text("call_id").map(String::from);
            if let Some(c) = call_id.as_ref().filter(|c| !c.is_empty()) {
                if !st.seen_call_ids.insert(c.clone()) {
                    return;
                }
            }
            if facts.uses_item_events && (text("name") == Some("exec") || call_id.as_ref().is_some_and(|c| facts.item_ids.contains(c))) {
                return;
            }
            if let Some(name) = text("name") {
                let raw = text("arguments").or_else(|| text("input")).unwrap_or("");
                if name == codex_ask::ASK_TOOL {
                    let questions = codex_ask::questions_in_arguments(raw);
                    if !questions.is_empty() {
                        self.question_step(&mut seq, call_id, &questions, st);
                        return;
                    }
                }
                if name == codex_ask::MESSAGE_TOOL {
                    if let Some(message) = codex_ask::message_in_arguments(raw) {
                        seq += 1;
                        let s = step(format!("codex-step-{seq}"), "text", Some(truncate_message(&message)), None, call_id);
                        append_or_merge_assistant_steps(vec![s], "codex", &mut seq, &mut st.turns);
                        return;
                    }
                }
                let clean = if ["shell", "exec_command", "container.exec"].contains(&name) { "Bash" } else { name };
                let mut detail = truncate(raw.trim(), 140);
                if let Ok(args @ Value::Object(_)) = serde_json::from_str::<Value>(raw) {
                    let cmd = codex_command_text(args.get("command").or_else(|| args.get("cmd")));
                    if !cmd.is_empty() {
                        detail = truncate(&cmd, 140);
                    } else {
                        let s = summarize_dictionary_input(Some(&args));
                        if !s.is_empty() {
                            detail = s;
                        }
                    }
                }
                self.tool_step(&mut seq, Tool { name: clean.to_string(), detail, ..Tool::default() }, call_id, st);
            }
        } else if ptype == "function_call_output" || ptype == "custom_tool_call_output" {
            let out = text("output").map(String::from).unwrap_or_else(|| codex_joined_text(payload.get("output")));
            Self::attach_output(st, text("call_id"), &out);
        } else if !facts.uses_item_events && (ptype == "agent_message" || (record_type == "event_msg" && payload.get("message").is_some())) {
            if let Some(msg) = text("message").map(str::trim).filter(|m| !m.is_empty()) {
                seq += 1;
                let s = step(format!("codex-step-{seq}"), "text", Some(truncate_message(msg)), None, None);
                append_or_merge_assistant_steps(vec![s], "codex", &mut seq, &mut st.turns);
            }
        }
    }
}

fn fold_codex_window(path: &Path, window: &Window) -> ParsedLog {
    if window.records.is_empty() {
        return empty_result(window);
    }
    let objects: Vec<Option<Value>> = window.records.iter().map(|r| serde_json::from_str::<Value>(&r.line).ok().filter(Value::is_object)).collect();
    let mut facts = CodexFacts::default();
    for o in objects.iter().flatten() {
        codex_gather(o, &mut facts);
    }
    let fold = CodexFold { path: path.to_path_buf() };
    let mut st = CodexState::default();
    for (record, object) in window.records.iter().zip(objects.iter()) {
        fold.fold(object.as_ref(), record.offset, &facts, &mut st);
        for t in st.turns.iter_mut().rev() {
            if t.at.is_some() {
                break;
            }
            t.at = Some(record.offset);
        }
    }
    st.stamp_turns();
    finished(st.turns, "codex", window)
}

// MARK: - Folding a window

fn fold_window(path: &Path, side_chain: bool, window: &Window) -> ParsedLog {
    if window.records.is_empty() {
        return empty_result(window);
    }
    let objects: Vec<Option<Value>> = window.records.iter().map(|r| serde_json::from_str::<Value>(&r.line).ok().filter(Value::is_object)).collect();
    let present: Vec<Value> = objects.iter().flatten().cloned().collect();
    let abandoned = crate::dual_track::claude_abandoned_record_ids(&present);
    let fold = ClaudeFold::new(path, side_chain);
    let mut st = ClaudeState::default();
    for (record, object) in window.records.iter().zip(objects.iter()) {
        fold.fold(object.as_ref(), record.offset, &abandoned, &mut st);
        for t in st.turns.iter_mut().rev() {
            if t.at.is_some() {
                break;
            }
            t.at = Some(record.offset);
        }
    }
    let side_chat = st.side_chat.filter(|_| window.before.is_none()).map(|mut chat| {
        let prompt = st.turns.iter().rev().find(|t| t.kind == "user").and_then(|t| t.at);
        chat.followed = prompt.is_some_and(|at| at > chat.offset);
        chat
    });
    ParsedLog { side_chat, ..finished(st.turns, "claude", window) }
}

fn empty_result(window: &Window) -> ParsedLog {
    match window.before {
        None => ParsedLog::default(),
        Some(before) => ParsedLog {
            turns: vec![],
            earlier_offset: window.truncated.then(|| window.records.first().map(|r| r.offset).unwrap_or(before)),
            side_chat: None,
        },
    }
}

/// `finishedLog`: the head turn the window starts inside named after it; the log's end its latest
/// `MAX_RETURNED_TURNS` turns, a page all of them.
fn finished(mut turns: Vec<Turn>, prefix: &str, window: &Window) -> ParsedLog {
    if turns.is_empty() {
        return empty_result(window);
    }
    if window.truncated && turns[0].kind == "assistant" {
        turns[0].id = match window.before {
            None => format!("{prefix}-a-head"),
            Some(_) => format!("{prefix}-a-head-{}", window.records.first().map(|r| r.offset).unwrap_or(0)),
        };
    }
    if window.before.is_some() {
        let earlier = if window.truncated { turns[0].at } else { None };
        return ParsedLog { turns, earlier_offset: earlier, side_chat: None };
    }
    let total = turns.len();
    let kept: Vec<Turn> = turns.split_off(total.saturating_sub(MAX_RETURNED_TURNS));
    let more = window.truncated || kept.len() < total;
    let earlier = if more { kept[0].at } else { None };
    ParsedLog { turns: kept, earlier_offset: earlier, side_chat: None }
}

/// What says a file changed: its length, modification time and inode.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Stamp {
    len: u64,
    mtime: u128,
    ino: u64,
}

pub(crate) fn stamp(path: &Path) -> Option<Stamp> {
    let meta = std::fs::metadata(path).ok()?;
    let mtime = meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_nanos()).unwrap_or(0);
    #[cfg(unix)]
    let ino = std::os::unix::fs::MetadataExt::ino(&meta);
    #[cfg(not(unix))]
    let ino = 0;
    Some(Stamp { len: meta.len(), mtime, ino })
}

/// Reads of a log's end, by path, while the file is unchanged.
fn cached(key: String, path: &Path, read: impl FnOnce() -> ParsedLog) -> Arc<ParsedLog> {
    static CACHE: OnceLock<Mutex<HashMap<String, (Stamp, Arc<ParsedLog>)>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let Some(now) = stamp(path) else { return Arc::new(read()) };
    if let Some((s, log)) = cache.lock().get(&key) {
        if *s == now {
            return log.clone();
        }
    }
    let log = Arc::new(read());
    let mut c = cache.lock();
    if c.len() >= 32 && !c.contains_key(&key) {
        c.clear();
    }
    c.insert(key, (now, log.clone()));
    log
}

// MARK: - Entry points

/// The end of a Codex or TRAE rollout as Deck reads it.
pub fn codex_end(path: &Path) -> Arc<ParsedLog> {
    cached(format!("codex|{}", path.display()), path, || match read_window(path, TAIL_BYTES, None, Some(WINDOW_QUANTUM)) {
        Some(w) => fold_codex_window(path, &w),
        None => ParsedLog::default(),
    })
}

/// A page of a rollout's earlier records (`claude_earlier`).
pub fn codex_earlier(path: &Path, before: u64) -> ParsedLog {
    earlier(path, before, |w| fold_codex_window(path, w))
}

/// The end of a Claude Code log as Deck reads it: its latest turns, and where they start when
/// the log has more.
pub fn claude_end(path: &Path) -> Arc<ParsedLog> {
    cached(format!("claude|{}", path.display()), path, || match read_window(path, TAIL_BYTES, None, Some(WINDOW_QUANTUM)) {
        Some(w) => fold_window(path, false, &w),
        None => ParsedLog::default(),
    })
}

/// A page of earlier records: the turns of the part of the log that ends at `before`, and where
/// to read back from next (nil at the log's start). Pages with no turns are skipped, a few times,
/// as Deck's "加载更早的记录" does.
pub fn claude_earlier(path: &Path, before: u64) -> ParsedLog {
    earlier(path, before, |w| fold_window(path, false, w))
}

fn earlier(path: &Path, before: u64, fold: impl Fn(&Window) -> ParsedLog) -> ParsedLog {
    let mut from = before;
    for _ in 0..8 {
        let Some(window) = read_window(path, TAIL_BYTES, Some(from), None) else { return ParsedLog::default() };
        let mut page = fold(&window);
        if page.earlier_offset.is_some_and(|next| next >= from) {
            page.earlier_offset = None;
        }
        match page.earlier_offset {
            Some(next) if page.turns.is_empty() => from = next,
            _ => return page,
        }
    }
    ParsedLog { turns: vec![], earlier_offset: Some(from), side_chat: None }
}

/// A subagent's own conversation (`<session>/subagents/agent-<id>.jsonl`), read as Deck reads it
/// (`parseClaudeSubagentTranscript`): its task (the first prompt), its answers and later
/// messages sent to it.
pub fn claude_subagent(path: &Path) -> Arc<ParsedLog> {
    cached(format!("claude-subagent|{}", path.display()), path, || match read_window(path, TAIL_BYTES, None, Some(WINDOW_QUANTUM)) {
        Some(w) => fold_window(path, true, &w),
        None => ParsedLog::default(),
    })
}

/// A subagent's own conversation: the steps it took.
pub fn claude_subagent_steps(path: &Path) -> Vec<Step> {
    claude_subagent(path).turns.iter().filter(|t| t.kind == "assistant").flat_map(resolved_steps).collect()
}

// MARK: - Background work (DeckBackgroundWork, DeckSubagentMeta)

/// An id that can name a file next to the session's log: letters and digits only
/// (`DeckBackgroundWork.isSafeAgentID`).
pub fn is_safe_agent_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric())
}

/// The log of the subagent `agent` of the session logged at `log` (`DeckSubagentRef.logPath`): a
/// subagent's own subagents log in the session's folder too.
pub fn subagent_log_path(log: &Path, agent: &str) -> Option<PathBuf> {
    if !is_safe_agent_id(agent) || log.extension().and_then(|e| e.to_str()) != Some("jsonl") {
        return None;
    }
    let parent = log.parent()?;
    let session = if parent.file_name().and_then(|n| n.to_str()) == Some("subagents") {
        parent.parent()?.to_path_buf()
    } else {
        log.with_extension("")
    };
    Some(session.join("subagents").join(format!("agent-{agent}.jsonl")))
}

/// `agent-<id>.meta.json` beside a subagent's log (`DeckSubagentMeta`): `{agentType, description,
/// model, finished, parentAgentId}`.
pub fn subagent_meta(log: &Path) -> Option<Value> {
    let meta = format!("{}.meta.json", log.to_str()?.strip_suffix(".jsonl")?);
    let obj: Map<String, Value> = serde_json::from_slice(&std::fs::read(meta).ok()?).ok()?;
    let text = |k: &str| obj.get(k).and_then(Value::as_str).map(str::trim).unwrap_or("").to_string();
    let model = Some(text("model")).filter(|m| !m.is_empty()).unwrap_or_else(|| text("resolvedModel"));
    let parent = Some(text("parentAgentId")).filter(|p| !p.is_empty());
    Some(serde_json::json!({
        "agentType": text("agentType"), "description": text("description"), "model": model,
        "finished": obj.get("finished").and_then(Value::as_bool).unwrap_or(false), "parentAgentId": parent,
    }))
}

/// Levels a subagent's own subagents are listed under it, at most (`maxShownDepth` draws 4).
const MAX_TASK_DEPTH: usize = 16;

/// What the agent has running apart from its own turn, as Deck's strip shows it
/// (`DeckServerActivity.backgroundWork`, `DeckStore.nestedBackgroundWork`), from the server's
/// classification (`activity.background`): `{phase, tasks: [{id, kind, title, depth, log?}]}`.
/// Only counts known: one unnamed task per count. A subagent whose log is beside the session's
/// (`log`) carries it, so it opens; with more than one, each one's own subagents are listed under
/// it (their meta files name who started whom).
pub fn background_view(background: &Value, log: Option<&Path>) -> Option<Value> {
    let phase = background.get("phase").and_then(Value::as_str)?.to_string();
    let field = |t: &Value, k: &str| t.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let mut tasks: Vec<(String, String, String)> = background
        .get("tasks")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|t| (field(t, "id"), field(t, "kind"), field(t, "title")))
        .collect();
    if tasks.is_empty() {
        for (kind, count) in [("agent", "agents"), ("shell", "shells"), ("other", "other")] {
            let n = background.get(count).and_then(Value::as_u64).unwrap_or(0);
            tasks.extend((0..n.min(16)).map(|_| (String::new(), kind.to_string(), String::new())));
        }
    }
    if tasks.is_empty() {
        return None;
    }
    let logs: Vec<Option<PathBuf>> = tasks
        .iter()
        .map(|(id, kind, _)| {
            let path = log.filter(|_| kind == "agent").and_then(|l| subagent_log_path(l, id))?;
            path.is_file().then_some(path)
        })
        .collect();
    let agents = tasks.iter().filter(|t| t.1 == "agent").count();
    let parent_of: Vec<Option<usize>> = tasks
        .iter()
        .enumerate()
        .map(|(i, (id, kind, _))| {
            if agents < 2 || kind != "agent" {
                return None;
            }
            let meta = subagent_meta(logs[i].as_ref()?)?;
            let parent = meta.get("parentAgentId")?.as_str()?;
            let p = tasks.iter().position(|t| t.0 == parent && !t.0.is_empty())?;
            (p != i && parent != id && tasks[p].1 == "agent").then_some(p)
        })
        .collect();
    // Parents that lead back to the task: it stays at the top level, so every task is listed.
    let mut parent_of = parent_of;
    for i in 0..tasks.len() {
        let mut current = parent_of[i];
        let mut steps = 0;
        while let Some(c) = current {
            if c == i || steps > tasks.len() {
                parent_of[i] = None;
                break;
            }
            current = parent_of[c];
            steps += 1;
        }
    }
    let mut out = Vec::with_capacity(tasks.len());
    fn visit(i: usize, depth: usize, tasks: &[(String, String, String)], logs: &[Option<PathBuf>], parent_of: &[Option<usize>], out: &mut Vec<Value>) {
        let (id, kind, title) = &tasks[i];
        let mut t = serde_json::json!({ "id": id, "kind": kind, "title": title, "depth": depth });
        if let Some(log) = &logs[i] {
            t["log"] = Value::String(log.display().to_string());
        }
        out.push(t);
        for child in (0..tasks.len()).filter(|&c| parent_of[c] == Some(i)) {
            visit(child, (depth + 1).min(MAX_TASK_DEPTH), tasks, logs, parent_of, out);
        }
    }
    for i in (0..tasks.len()).filter(|&i| parent_of[i].is_none()) {
        visit(i, 0, &tasks, &logs, &parent_of, &mut out);
    }
    Some(serde_json::json!({ "phase": phase, "tasks": out }))
}

/// A subagent's whole conversation, read-only (`DeckSubagentTranscriptView`): `{turns, meta,
/// running, found}`. Running: not finished by its meta, and listed among the tab's background work
/// (`running_ids`), or (a subagent's own subagent, not listed) its log written in the last 90 s.
pub fn subagent_view(path: &Path, running_ids: &[String]) -> Value {
    let found = path.is_file();
    let turns = if found { wire_turns(&claude_subagent(path).turns) } else { vec![] };
    let meta = subagent_meta(path);
    let id = path
        .file_stem()
        .and_then(|n| n.to_str())
        .and_then(|n| n.strip_prefix("agent-"))
        .unwrap_or("");
    let finished = meta.as_ref().and_then(|m| m.get("finished")).and_then(Value::as_bool).unwrap_or(false);
    let recent = std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.elapsed().ok())
        .is_some_and(|age| age.as_secs() < 90);
    let running = !finished && ((!id.is_empty() && running_ids.iter().any(|r| r == id)) || (meta.is_some() && recent));
    serde_json::json!({ "turns": turns, "meta": meta, "running": running, "found": found })
}

/// Whether `candidate` is a subagent log of the conversation logged at `log`: its session's
/// `subagents/agent-<id>.jsonl`, the id without a path in it.
pub fn is_subagent_log_of(log: &Path, candidate: &str) -> bool {
    let candidate = Path::new(candidate);
    let Some(name) = candidate.file_name().and_then(|name| name.to_str()) else { return false };
    candidate.parent() == Some(&log.with_extension("").join("subagents")) && name.starts_with("agent-") && name.ends_with(".jsonl") && !name.contains("..")
}

type GoalFound = Option<Option<(String, &'static str)>>;

/// The newest goal record of a log, followed as it grows (`DeckClaudeGoalScans`): the first read
/// looks in the end window; later reads take only the lines appended since and keep what was
/// found when they hold none, so a log polled while its agent works is not read again whole
/// (in a debug build that cost about a second per poll of a 6 MB log). A log that shrank or was
/// replaced is read again.
fn newest_goal(kind: &str, path: &Path, scan: fn(&[Record]) -> GoalFound) -> GoalFound {
    static SEEN: OnceLock<Mutex<HashMap<String, (u64, GoalFound)>>> = OnceLock::new();
    let seen = SEEN.get_or_init(|| Mutex::new(HashMap::new()));
    let key = format!("{kind}|{}", path.display());
    let len = std::fs::metadata(path).ok()?.len();
    let held = seen.lock().get(&key).cloned();
    let found = match held {
        Some((at, found)) if at == len => return found,
        Some((at, found)) if at < len && at > 0 => {
            // From the newline that ended the last read, so the first new line counts as whole.
            let mut file = std::fs::File::open(path).ok()?;
            let buf = read_range(&mut file, at - 1, len)?;
            let records: Vec<Record> = lines_of(&buf, at - 1)
                .into_iter()
                .map(|(offset, range)| Record { offset, line: String::from_utf8_lossy(&buf[range]).into_owned() })
                .collect();
            scan(&records).or(found)
        }
        _ => scan(&read_window(path, TAIL_BYTES, None, Some(WINDOW_QUANTUM))?.records),
    };
    let mut seen = seen.lock();
    if seen.len() >= 256 && !seen.contains_key(&key) {
        seen.clear();
    }
    seen.insert(key, (len, found.clone()));
    found
}

/// What a Codex or TRAE rollout says of its `/goal` (`DeckCodexGoal`): the newest
/// `thread_goal_updated` event's objective and status (`active`, `paused` or `complete`);
/// `Some(None)` when it was cleared; `None` when the window says nothing.
pub fn codex_goal(path: &Path) -> Option<Option<(String, &'static str)>> {
    newest_goal("codex", path, codex_goal_in)
}

fn codex_goal_in(records: &[Record]) -> Option<Option<(String, &'static str)>> {
    for r in records.iter().rev() {
        if !r.line.contains("thread_goal_updated") {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(&r.line) else { continue };
        let payload = obj.get("payload");
        if obj.get("type").and_then(Value::as_str) != Some("event_msg")
            || payload.and_then(|p| p.get("type")).and_then(Value::as_str) != Some("thread_goal_updated")
        {
            continue;
        }
        let Some(goal) = payload.and_then(|p| p.get("goal")).filter(|g| g.is_object()) else { return Some(None) };
        let objective = goal.get("objective").and_then(Value::as_str).unwrap_or("").trim();
        if objective.is_empty() {
            continue;
        }
        let status = match goal.get("status").and_then(Value::as_str).unwrap_or("").to_lowercase().as_str() {
            "complete" | "completed" => "complete",
            "paused" | "blocked" | "usagelimited" | "usage_limited" | "budgetlimited" | "budget_limited" => "paused",
            _ => "active",
        };
        return Some(Some((objective.to_string(), status)));
    }
    None
}

/// What Claude Code's log says of its `/goal` (`DeckClaudeGoal`): the newest record's objective
/// and whether it is met; `Some(None)` when it was cleared; `None` when the window says nothing.
pub fn claude_goal(path: &Path) -> Option<Option<(String, bool)>> {
    let found = newest_goal("claude", path, claude_goal_in)?;
    Some(found.map(|(objective, status)| (objective, status == "complete")))
}

fn claude_goal_in(records: &[Record]) -> Option<Option<(String, &'static str)>> {
    let found = claude_goal_record(records)?;
    Some(found.map(|(objective, met)| (objective, if met { "complete" } else { "active" })))
}

fn claude_goal_record(records: &[Record]) -> Option<Option<(String, bool)>> {
    for r in records.iter().rev() {
        let l = &r.line;
        if !(l.contains("goal_status") || l.contains("goal</command-name>") || l.contains("goal<\\/command-name>")) {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(l) else { continue };
        if obj.get("isSidechain").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let kind = obj.get("type").and_then(Value::as_str);
        let status = if kind == Some("goal_status") {
            Some(&obj)
        } else if kind == Some("attachment") {
            obj.get("attachment").filter(|a| a.get("type").and_then(Value::as_str) == Some("goal_status"))
        } else {
            None
        };
        if let Some(status) = status {
            let condition = status.get("condition").and_then(Value::as_str).unwrap_or("").trim();
            if condition.is_empty() {
                continue;
            }
            return Some(Some((condition.to_string(), status.get("met").and_then(Value::as_bool) == Some(true))));
        }
        if kind != Some("user") {
            continue;
        }
        let raw = match obj.pointer("/message/content") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Array(b)) => b
                .iter()
                .filter(|x| x.get("type").and_then(Value::as_str) == Some("text"))
                .filter_map(|x| x.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("\n"),
            _ => continue,
        };
        let t = raw.trim();
        if !t.starts_with("<command-") {
            continue;
        }
        let Some(name) = tagged_text("command-name", t) else { continue };
        if name != "/goal" && name != "goal" {
            continue;
        }
        let args = tagged_text("command-args", t).unwrap_or_default();
        if args.is_empty() {
            continue;
        }
        if args.eq_ignore_ascii_case("clear") {
            return Some(None);
        }
        return Some(Some((args, false)));
    }
    None
}

/// Whether Claude Code shows it is compacting its context (`terminalShowsCompaction`): the log
/// records a compaction only once it is done.
pub fn screen_compacting(screen: &str) -> bool {
    let lines: Vec<&str> = screen.split('\n').filter(|l| !l.is_empty()).collect();
    lines[lines.len().saturating_sub(14)..].iter().any(|l| l.to_lowercase().contains("compacting conversation"))
}

/// Claude Code waiting to retry a request (`terminalAPIRetry`), as Deck says it:
/// "等待 API 响应，3s 后重试 · 第 2/10 次 · 请检查网络".
pub fn screen_api_retry(screen: &str) -> Option<String> {
    static RES: OnceLock<(regex::Regex, regex::Regex, regex::Regex)> = OnceLock::new();
    let (retrying, seconds, attempt) = RES.get_or_init(|| {
        (
            regex::Regex::new(r"retrying in \d+").unwrap(),
            regex::Regex::new(r"retry(ing)? in (\d+)").unwrap(),
            regex::Regex::new(r"attempt (\d+)(/(\d+))?").unwrap(),
        )
    });
    let mut cut = screen.len().saturating_sub(8000);
    while !screen.is_char_boundary(cut) {
        cut += 1;
    }
    let tail = &screen[cut..];
    let lines: Vec<&str> = tail.split('\n').filter(|l| !l.is_empty()).collect();
    for raw in lines[lines.len().saturating_sub(24)..].iter().rev() {
        let line = raw.trim();
        let Some(first) = line.chars().next() else { continue };
        if first.is_alphanumeric() {
            continue;
        }
        let lowered = line.to_lowercase();
        if !lowered.contains("waiting for api response") && !retrying.is_match(&lowered) {
            continue;
        }
        let mut out = "等待 API 响应".to_string();
        if let Some(n) = seconds.captures(&lowered).and_then(|c| c[2].parse::<u64>().ok()) {
            out += &if n > 0 { format!("，{n}s 后重试") } else { "，正在重试".to_string() };
        }
        if let Some(c) = attempt.captures(&lowered) {
            out += &match c.get(3) {
                Some(max) => format!(" · 第 {}/{} 次", &c[1], max.as_str()),
                None => format!(" · 第 {} 次", &c[1]),
            };
        }
        if lowered.contains("check your network") {
            out += " · 请检查网络";
        }
        return Some(out);
    }
    None
}

/// The turns as the page takes them: an assistant turn with steps drops its summary fields
/// (`tools`, `thinking`), which repeat them.
pub fn wire_turns(turns: &[Turn]) -> Vec<Value> {
    turns
        .iter()
        .map(|t| {
            let mut v = serde_json::to_value(t).unwrap_or(Value::Null);
            if !t.steps.is_empty() {
                if let Some(o) = v.as_object_mut() {
                    o.remove("tools");
                    o.remove("thinking");
                }
            }
            v
        })
        .collect()
}

/// Deck's view of a terminal's conversation (`block.deck_transcript`), from the server's summary
/// (`block.transcript`, `summary`): for a Claude Code log, its turns as Deck reads them with
/// `earlier_offset`, and the goal of its log merged with the screen's banner
/// (`DeckGoalParser.merged`); other sources as the summary has them. `viewport_tail` is left
/// out (it changes with every frame of the screen).
///
/// `params`: `before` (a page of earlier records: `{turns, earlier_offset}`), `subagent` (a
/// subagent log of the conversation: `{steps}`).
pub fn deck_view(mut summary: Value, params: &Value) -> anyhow::Result<Value> {
    let source = summary.get("source").and_then(Value::as_str).unwrap_or("").to_string();
    let path = summary.get("source_path").and_then(Value::as_str).map(PathBuf::from);
    let claude = source == "track_a_claude" && path.as_ref().is_some_and(|p| p.is_file());
    let codex = source == "track_a_codex" && path.as_ref().is_some_and(|p| p.is_file());
    let cursor = source == "track_a_cursor" && path.as_ref().is_some_and(|p| p.is_file());
    let agy = source == "track_a_antigravity" && path.as_ref().is_some_and(|p| p.is_file());
    // What the agent runs apart from its turn: the server's classification, which the caller put
    // in (`background`), as Deck's strip shows it.
    let background = summary.as_object_mut().and_then(|o| o.remove("background")).filter(|b| b.is_object());
    if let Some(sub) = params.get("subagent").and_then(Value::as_str) {
        let log = path.filter(|_| claude).ok_or_else(|| anyhow::anyhow!("transcript: no Claude Code log"))?;
        anyhow::ensure!(is_subagent_log_of(&log, sub), "request: not a subagent log of this conversation");
        if params.get("whole").and_then(Value::as_bool) == Some(true) {
            let running: Vec<String> = background
                .iter()
                .flat_map(|b| b.get("tasks").and_then(Value::as_array).cloned().unwrap_or_default())
                .filter_map(|t| t.get("id").and_then(Value::as_str).map(String::from))
                .collect();
            return Ok(subagent_view(Path::new(sub), &running));
        }
        let steps = if Path::new(sub).is_file() { claude_subagent_steps(Path::new(sub)) } else { vec![] };
        return Ok(serde_json::json!({ "steps": steps, "found": Path::new(sub).is_file() }));
    }
    if let Some(bg) = background.as_ref().and_then(|b| background_view(b, path.as_deref().filter(|_| claude))) {
        if let Some(o) = summary.as_object_mut() {
            o.insert("background".into(), bg);
        }
    }
    if let Some(before) = params.get("before").and_then(Value::as_u64) {
        let page = match path {
            Some(log) if claude => claude_earlier(&log, before),
            Some(log) if codex => codex_earlier(&log, before),
            Some(log) if cursor => cursor::cursor_earlier(&log, before),
            Some(log) if agy => agy::agy_earlier(&log, before),
            _ => ParsedLog::default(),
        };
        return Ok(serde_json::json!({ "turns": wire_turns(&page.turns), "earlier_offset": page.earlier_offset }));
    }
    let screen = summary.get("viewport_tail").and_then(Value::as_str).unwrap_or("").to_string();
    let screen_empty = screen.trim().is_empty();
    // A source with no log of its own and nothing read from the screen yet: Deck shows the
    // terminal's screen instead ("当前会话尚未产生结构化对话"), so it stays.
    let preview = !source.starts_with("track_a")
        && summary.get("turns").and_then(Value::as_array).is_none_or(|t| t.is_empty());
    if let Some(o) = summary.as_object_mut() {
        if preview {
            o.insert("viewport_tail".into(), Value::String(screen.trim_end().to_string()));
        } else {
            o.remove("viewport_tail");
        }
        // What the screen says while the log says nothing: compacting, a request being retried.
        if screen_compacting(&screen) {
            o.insert("compacting".into(), Value::Bool(true));
        }
        if let Some(retry) = screen_api_retry(&screen) {
            o.insert("api_retry".into(), Value::String(retry));
        }
    }
    if codex {
        // Codex and TRAE: the rollout's turns; a queued Cursor-style line never applies.
        let read = codex_end(path.as_ref().unwrap());
        summary["turns"] = Value::Array(wire_turns(&read.turns));
        summary["earlier_offset"] = serde_json::json!(read.earlier_offset);
        // The goal: the rollout's objective and status, the screen's line live for active or
        // paused and its duration (DeckGoalParser.codexGoal, merged as for Claude Code).
        let shown = summary.get("goal_state").filter(|g| g.is_object()).cloned();
        let logged = codex_goal(path.as_ref().unwrap()).flatten();
        let goal = match (logged, shown) {
            (Some((objective, status)), Some(screen)) => {
                let live = screen.get("status").and_then(Value::as_str).unwrap_or("active");
                let status = if status != "complete" || live == "active" { live } else { status };
                Some(serde_json::json!({ "objective": objective, "status": status, "duration_label": screen.get("duration_label") }))
            }
            (None, Some(screen)) => Some(screen),
            (Some((objective, status)), None) if status == "complete" || screen_empty => {
                Some(serde_json::json!({ "objective": objective, "status": status }))
            }
            _ => None,
        };
        summary["goal_state"] = goal.unwrap_or(Value::Null);
        return Ok(summary);
    }
    if agy {
        // Antigravity: its transcript as Deck reads it.
        let read = agy::agy_end(path.as_ref().unwrap());
        summary["turns"] = Value::Array(wire_turns(&read.turns));
        summary["earlier_offset"] = serde_json::json!(read.earlier_offset);
        return Ok(summary);
    }
    if cursor {
        // Cursor: its chat's store as Deck reads it, then the follow-ups its screen shows queued.
        let read = cursor::cursor_end(path.as_ref().unwrap());
        let queued: Vec<Value> = summary
            .get("turns")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter(|t| t.get("id").and_then(Value::as_str).is_some_and(|id| id.starts_with("deck-queued-")))
            .cloned()
            .collect();
        let mut turns = wire_turns(&read.turns);
        turns.extend(queued);
        summary["turns"] = Value::Array(turns);
        summary["earlier_offset"] = serde_json::json!(read.earlier_offset);
        return Ok(summary);
    }
    if !claude {
        return Ok(summary);
    }
    let log = path.unwrap();
    let read = claude_end(&log);
    summary["turns"] = Value::Array(wire_turns(&read.turns));
    summary["earlier_offset"] = serde_json::json!(read.earlier_offset);
    if let Some(chat) = &read.side_chat {
        summary["side_chat"] = serde_json::json!(chat);
    }
    // The goal: the log's, with the screen's banner live for active or paused and its duration.
    let screen = summary.get("goal_state").filter(|g| g.is_object()).cloned();
    let logged = claude_goal(&log).flatten();
    let goal = match (logged, screen) {
        (Some((objective, met)), Some(screen)) => {
            let shown = screen.get("status").and_then(Value::as_str).unwrap_or("active");
            let status = if !met || shown == "active" { shown } else { "complete" };
            Some(serde_json::json!({ "objective": objective, "status": status, "duration_label": screen.get("duration_label") }))
        }
        (None, Some(screen)) => Some(screen),
        (Some((objective, met)), None) if met || screen_empty => {
            Some(serde_json::json!({ "objective": objective, "status": if met { "complete" } else { "active" } }))
        }
        _ => None,
    };
    summary["goal_state"] = goal.unwrap_or(Value::Null);
    Ok(summary)
}

/// Cursor's chats (`~/.cursor/chats/…/store.db`), read as Deck reads them (`DeckCursorTranscript`).
#[path = "deck_log_cursor.rs"]
pub mod cursor;

/// Antigravity's transcripts (`brain/<id>/…/transcript_full.jsonl`), read as Deck reads them
/// (`AntigravityLogFold`).
#[path = "deck_log_agy.rs"]
pub mod agy;

#[cfg(test)]
#[path = "deck_log_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "deck_log_shared_tests.rs"]
mod shared_tests;
