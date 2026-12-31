//! Antigravity's (`agy`) transcripts as Fugue Agents reads them (`AntigravityLogFold`,
//! `antigravityTool`, `parseAntigravityLog` in `DeckLocalTrackAReader.swift`), in Deck's wire shape.
//!
//! The log is `<dataDir>/brain/<id>/.system_generated/logs/transcript_full.jsonl`, or its compact
//! sibling `transcript.jsonl` when the full one does not exist (`log_path`, `antigravityLogURL`).
//! The compact one cuts every long string (a long reply, thought, tool output or argument) to its
//! head and tail around `<truncated N bytes>`, so it is read only for want of the full one. The
//! two write tool arguments differently: the compact one JSON-encodes each into a string, the full
//! one keeps them as JSON values (`arg`). One record per line:
//!
//! - `USER_INPUT`: a prompt (`agy-u-N`), what the user typed out of its `<USER_REQUEST>`
//!   envelope, with the images it carried (`media`, files in the session's `.user_uploaded`).
//! - `PLANNER_RESPONSE`: a model step: its thought (a remark when it is a summary written for the
//!   reader and the step says nothing else), its text (a remark when the step also calls tools) and
//!   its tool calls (`antigravityTool`).
//! - `GENERIC`: the result of the next call still waiting for one (calls carry no id): output and
//!   exit code, an error, or that the call went to the background ("后台运行中").
//! - `SYSTEM_MESSAGE`: not shown; a background task's end completes the call that started it.
//! - `ERROR_MESSAGE`: a system row, dropped when the next model step (the retry) comes.
//!
//! Ids count up from each record's byte offset, as in Deck, so the two files give one
//! conversation different ids and offsets past the first record. A reading names the file it is
//! of (`source_path`), and what keeps ids or offsets across readings goes by it: see
//! `dual_track::try_extract_structured_turns`.

use super::{
    append_or_merge_assistant_steps, cached, earlier, empty_result, finished, read_window, step, summarize_dictionary_input,
    truncate, truncate_message, FileChange, ParsedLog, Step, Todo, Tool, Turn, Window, TAIL_BYTES, WINDOW_QUANTUM,
};
use crate::named_images::path_of_url;
use crate::turn_images::TurnImage;
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;


// MARK: - Entry points

/// Which of agy's two sibling logs is read (`antigravityLogURL`): the full one beside `log` when
/// it exists, else the compact one (`fugue_agents::logs::agy::transcript_in`); `log` itself when it
/// is neither and exists.
pub fn log_path(log: &Path) -> PathBuf {
    let chosen = fugue_agents::logs::agy::transcript_in(log.parent().unwrap_or(Path::new("")));
    if !chosen.is_file() && log.is_file() {
        return log.to_path_buf();
    }
    chosen
}

/// The end of an Antigravity transcript as Deck reads it: the latest `MAX_RETURNED_TURNS` turns of
/// the end window, and where the first starts when the log has more. `log` may name either sibling
/// (`log_path`).
pub fn agy_end(log: &Path) -> Arc<ParsedLog> {
    let chosen = log_path(log);
    let raw = fugue_agents::logs::agy::is_full_transcript(&chosen);
    cached(format!("agy|{}", chosen.display()), &chosen, || match read_window(&chosen, TAIL_BYTES, None, Some(WINDOW_QUANTUM)) {
        Some(w) => fold_window(&w, raw),
        None => ParsedLog::default(),
    })
}

/// A page of the transcript's earlier records: the turns of the part that ends at `before`, and
/// where to read back from next (`claude_earlier`).
pub fn agy_earlier(log: &Path, before: u64) -> ParsedLog {
    let chosen = log_path(log);
    let raw = fugue_agents::logs::agy::is_full_transcript(&chosen);
    earlier(&chosen, before, |w| fold_window(w, raw))
}

// MARK: - The fold (`AntigravityLogFold`)

#[derive(Default)]
struct State {
    turns: Vec<Turn>,
    /// Calls carry no id: each `GENERIC` record is the result of the next call still waiting.
    awaiting_result: VecDeque<String>,
    /// Background tasks by their id ("<conversation>/task-40"), to the call that started them.
    call_by_task: HashMap<String, String>,
    /// The log keeps tool arguments as JSON values (the full log), not JSON-encoded (`arg`).
    raw_args: bool,
}

impl State {
    /// The tool of the latest step with this item id, in the latest assistant turn holding one.
    fn update_tool(&mut self, item_id: &str, change: impl FnOnce(&mut Tool)) {
        for turn in self.turns.iter_mut().rev().filter(|t| t.kind == "assistant") {
            let Some(s) = turn.steps.iter().rposition(|s| s.item_id.as_deref() == Some(item_id)) else { continue };
            let Some(tool) = turn.steps[s].tool.as_mut() else { continue };
            change(tool);
            return;
        }
    }
}

fn fold_window(window: &Window, raw_args: bool) -> ParsedLog {
    if window.records.is_empty() {
        return empty_result(window);
    }
    let mut st = State { raw_args, ..State::default() };
    for record in &window.records {
        let object = serde_json::from_str::<Value>(&record.line).ok().filter(Value::is_object);
        fold(object.as_ref(), record.offset, &mut st);
        for t in st.turns.iter_mut().rev() {
            if t.at.is_some() {
                break;
            }
            t.at = Some(record.offset);
        }
    }
    finished(st.turns, "agy", window)
}

fn str_of<'a>(obj: &'a Value, key: &str) -> Option<&'a str> {
    obj.get(key).and_then(Value::as_str)
}

/// An array of objects (Swift's `as? [[String: Any]]`): none when any element is not one.
fn objects_of<'a>(v: Option<&'a Value>) -> Vec<&'a Value> {
    match v.and_then(Value::as_array) {
        Some(list) if list.iter().all(Value::is_object) => list.iter().collect(),
        _ => vec![],
    }
}

fn fold(object: Option<&Value>, offset: u64, st: &mut State) {
    let mut seq = offset;
    let Some(obj) = object else { return };
    let entry_type = str_of(obj, "type").unwrap_or("");
    let role = str_of(obj, "role").unwrap_or("");

    // A tool's result: its output, exit code or error, or that it went to the background.
    if entry_type == "GENERIC" {
        let Some(item_id) = st.awaiting_result.pop_front() else { return };
        let status = str_of(obj, "status").unwrap_or("");
        let content = result_text(str_of(obj, "content").unwrap_or(""));
        let mut task: Option<String> = None;
        st.update_tool(&item_id, |tool| {
            if status == "ERROR" || status == "INVALID" {
                tool.is_error = Some(true);
                tool.output = Some(truncate(str_of(obj, "error").unwrap_or(&content), 2400));
                return;
            }
            const MARK: &str = "background task with task id: ";
            if status == "RUNNING" {
                if let Some(at) = content.find(MARK) {
                    let rest = &content[at + MARK.len()..];
                    let id: String = rest.chars().take_while(|c| !c.is_whitespace()).collect();
                    task = Some(id);
                    tool.result_summary = Some("后台运行中".into());
                    return;
                }
            }
            let (exit_code, output) = command_result(&content);
            if let Some(code) = exit_code {
                tool.exit_code = Some(code);
            }
            if !output.is_empty() {
                tool.output = Some(truncate(&output, 2400));
            }
        });
        if let Some(id) = task {
            st.call_by_task.insert(id, item_id);
        }
        return;
    }

    // Injected notices (reminders, board pings, hook context) are not shown; a background task's
    // end completes the call that started it.
    if entry_type == "SYSTEM_MESSAGE" {
        let content = str_of(obj, "content").unwrap_or("");
        for (task_id, result) in task_finishes(content) {
            let Some(item_id) = st.call_by_task.get(&task_id).cloned() else { continue };
            st.update_tool(&item_id, |tool| {
                tool.result_summary = None;
                let (exit_code, output) = command_result(&result);
                if let Some(code) = exit_code {
                    tool.exit_code = Some(code);
                }
                if !output.is_empty() {
                    tool.output = Some(truncate(&output, 2400));
                }
            });
        }
        return;
    }

    if entry_type == "ERROR_MESSAGE" {
        if let Some(error) = str_of(obj, "error").filter(|e| !e.is_empty()) {
            seq += 1;
            st.turns.push(Turn::new(format!("agy-err-{seq}"), "system", truncate(error, 600)));
            return;
        }
    }
    if entry_type == "CHECKPOINT" {
        return;
    }

    // 1. A prompt.
    if entry_type == "USER_INPUT" || role == "user" || obj.get("user_request").is_some() {
        let raw = str_of(obj, "user_request").or_else(|| str_of(obj, "content")).or_else(|| str_of(obj, "text")).unwrap_or("");
        let stripped = strip_user_request_tags(raw);
        // Pasted images: files Antigravity keeps in the session's `.user_uploaded`.
        let images: Vec<TurnImage> = objects_of(obj.get("media"))
            .into_iter()
            .filter_map(|media| {
                let uri = str_of(media, "uri")?;
                let mime = str_of(media, "mime_type");
                if !mime.map(|m| m.starts_with("image/")).unwrap_or(true) {
                    return None;
                }
                let path = if uri.starts_with("file://") { file_uri_path(uri) } else { uri.to_string() };
                if !Path::new(&path).is_absolute() {
                    return None;
                }
                file_image(&path, mime)
            })
            .collect();
        if stripped.is_empty() && images.is_empty() {
            return;
        }
        seq += 1;
        let mut turn = Turn::new(format!("agy-u-{seq}"), "user", truncate_message(&stripped));
        turn.images = images;
        st.turns.push(turn);
        return;
    }

    // 2. A model step.
    if entry_type == "PLANNER_RESPONSE" {
        // A request that failed and was retried: the answer replaces the error.
        while st.turns.last().is_some_and(|t| t.id.starts_with("agy-err-")) {
            st.turns.pop();
        }
        let mut new_steps: Vec<Step> = vec![];
        let raw_text = str_of(obj, "content").or_else(|| str_of(obj, "response")).or_else(|| str_of(obj, "text")).unwrap_or("").trim();
        let raw_text = without_board_hint(raw_text);
        let raw_text = raw_text.as_str();
        let raw_calls = objects_of(obj.get("tool_calls"));

        if let Some(think) = str_of(obj, "thinking") {
            let t = think.trim();
            if !t.is_empty() {
                seq += 1;
                // Gemini's thought summary, when the step says nothing else, is what it tells the
                // reader it is doing: a remark between the calls.
                let narrates = reasoning_is_narration(t, str_of(obj, "model"), !raw_text.is_empty());
                new_steps.push(step(
                    format!("agy-step-{seq}"),
                    if narrates { "commentary" } else { "thinking" },
                    Some(if narrates { truncate_message(t) } else { truncate(t, 2400) }),
                    None,
                    None,
                ));
            }
        }
        if !raw_text.is_empty() {
            seq += 1;
            new_steps.push(step(
                format!("agy-step-{seq}"),
                if raw_calls.is_empty() { "text" } else { "commentary" },
                Some(truncate_message(raw_text)),
                None,
                None,
            ));
        }
        for call in raw_calls {
            let name = str_of(call, "name").unwrap_or("tool");
            let args = call.get("args").filter(|a| a.is_object());
            seq += 1;
            let item_id = str_of(call, "id").map(String::from).unwrap_or_else(|| format!("agy-call-{seq}"));
            st.awaiting_result.push_back(item_id.clone());
            new_steps.push(step(format!("agy-step-{seq}"), "tool", None, Some(agy_tool(name, args, st.raw_args)), Some(item_id)));
        }
        if new_steps.is_empty() {
            return;
        }
        append_or_merge_assistant_steps(new_steps, "agy", &mut seq, &mut st.turns);
        // The model the step ran on, its effort at the end of the id (`gemini-4-neon-xhigh`).
        if let Some(logged) = str_of(obj, "model").map(str::trim).filter(|m| !m.is_empty()) {
            if let Some(last) = st.turns.last_mut().filter(|t| t.kind == "assistant") {
                let split = fugue_agents::screen::agy::split_model_effort(logged);
                last.effort = split.as_ref().map(|(_, e)| e.clone());
                last.model = Some(split.map(|(m, _)| m).unwrap_or_else(|| logged.to_string()));
            }
        }
        return;
    }

    // 3. Older records (`thought`, `tool_name`, `response`).
    let mut legacy: Vec<Step> = vec![];
    if let Some(thought) = str_of(obj, "thought") {
        let t = thought.trim();
        if !t.is_empty() {
            seq += 1;
            legacy.push(step(format!("agy-step-{seq}"), "thinking", Some(truncate(t, 2400)), None, None));
        }
    }
    if let Some(tool_name) = str_of(obj, "tool_name").filter(|n| !n.is_empty()) {
        let summary = str_of(obj, "summary").unwrap_or("");
        seq += 1;
        let tool = Tool { name: tool_name.to_string(), detail: truncate(summary, 160), ..Default::default() };
        legacy.push(step(format!("agy-step-{seq}"), "tool", None, Some(tool), None));
    }
    let legacy_text = str_of(obj, "response").or_else(|| str_of(obj, "text")).unwrap_or("").trim();
    if !legacy_text.is_empty() {
        seq += 1;
        legacy.push(step(format!("agy-step-{seq}"), "text", Some(truncate_message(legacy_text)), None, None));
    }
    if !legacy.is_empty() {
        append_or_merge_assistant_steps(legacy, "agy", &mut seq, &mut st.turns);
    }
}

// MARK: - Texts

/// What the user typed, out of `<USER_REQUEST>…</USER_REQUEST>` and before `<ADDITIONAL_METADATA>`
/// (`stripUserRequestTags`).
/// agy's swarm tools return `open_board` ("Run /swarm board (default shortcut alt+s) to open the
/// live board."), a hint about its terminal UI, and Gemini often copies it into its reply word for
/// word. A conversation read outside agy has no such board: those lines are left out (as
/// `antigravityReplyText` does in Fugue Agents).
pub(crate) fn without_board_hint(text: &str) -> String {
    let is_hint = |line: &str| {
        let line = line.trim();
        line.starts_with("Run /swarm board") && line.trim_end_matches('.').ends_with("to open the live board")
    };
    if !text.lines().any(is_hint) {
        return text.to_string();
    }
    text.lines().filter(|line| !is_hint(line)).collect::<Vec<_>>().join("\n").trim().to_string()
}

fn strip_user_request_tags(raw: &str) -> String {
    const OPEN: &str = "<USER_REQUEST>";
    const CLOSE: &str = "</USER_REQUEST>";
    let mut text = raw.trim();
    match (text.find(OPEN), text.find(CLOSE)) {
        (Some(start), Some(end)) if end >= start + OPEN.len() => text = &text[start + OPEN.len()..end],
        _ => {
            if let Some(meta) = text.find("<ADDITIONAL_METADATA>") {
                text = &text[..meta];
            }
            if let Some(rest) = text.strip_prefix(OPEN) {
                text = rest;
            }
            if let Some(end) = text.find(CLOSE) {
                text = &text[..end];
            }
        }
    }
    text.trim().to_string()
}

/// `reasoningIsNarration`: the step says nothing else, and the reasoning is a summary written for
/// the reader (a bold title line, or any Gemini model's), not Antigravity's stand-in.
fn reasoning_is_narration(reasoning: &str, model: Option<&str>, step_has_text: bool) -> bool {
    if step_has_text {
        return false;
    }
    let text = reasoning.trim();
    if text.is_empty() || text == "I'm thinking through how to approach this." {
        return false;
    }
    // Swift's `.whitespaces`: spaces and tabs, not line breaks.
    let first_line = text
        .split('\n')
        .next()
        .unwrap_or("")
        .trim_matches(|c: char| c.is_whitespace() && !matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}'));
    let count = first_line.chars().count();
    let titled = count > 4 && first_line.starts_with("**") && first_line.ends_with("**") && !first_line[2..first_line.len() - 2].contains("**");
    titled || model.is_some_and(|m| m.to_lowercase().contains("gemini"))
}

/// A result without its "Created At"/"Completed At" bookkeeping (`antigravityResultText`).
fn result_text(raw: &str) -> String {
    raw.split('\n')
        .filter(|l| !l.starts_with("Created At: ") && !l.starts_with("Completed At: "))
        .collect::<Vec<_>>()
        .join("\n")
        .trim()
        .to_string()
}

/// "Command exited with code 1.\n\nCommand output:\n…" as the code and the output
/// (`antigravityCommandResult`).
fn command_result(text: &str) -> (Option<i64>, String) {
    const MARK: &str = "Command exited with code ";
    let Some(at) = text.find(MARK) else { return (None, text.to_string()) };
    let rest = &text[at + MARK.len()..];
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect();
    let code = digits.parse::<i64>().ok();
    let output = match rest.find("Command output:") {
        Some(o) => rest[o + "Command output:".len()..].trim().to_string(),
        None => String::new(),
    };
    (code, output)
}

/// `[Message] … content=Task id "<…>/task-N" finished with result:\n…` as the task and its result
/// (`antigravityTaskFinishes`).
fn task_finishes(content: &str) -> Vec<(String, String)> {
    const START: &str = "content=Task id \"";
    const CLOSE: &str = "\" finished with result:";
    content
        .split("[Message] ")
        .filter_map(|message| {
            let start = message.find(START)? + START.len();
            let close = start + message[start..].find(CLOSE)?;
            let task_id = message[start..close].to_string();
            let mut result = &message[close + CLOSE.len()..];
            if let Some(end) = result.find("</SYSTEM_MESSAGE>") {
                result = &result[..end];
            }
            Some((task_id, result_text(result)))
        })
        .collect()
}

/// An argument as the model wrote it, as text (`antigravityArg`). The compact log JSON-encodes
/// each argument into a string (`"\"a.rs\""`, `"30"`, `"[{…}]"`), decoded here; the full log
/// (`raw`) keeps the value itself: a string as it is, any other value as its JSON.
fn arg(args: Option<&Value>, key: &str, raw: bool) -> Option<String> {
    let value = args?.get(key)?;
    let text = match value {
        Value::String(s) if raw => s.clone(),
        Value::String(s) => unwrap_json_string_literal(s),
        Value::Null => return None,
        _ if raw => value.to_string(),
        _ => return None,
    };
    (!text.is_empty()).then_some(text)
}

/// An argument holding JSON (a list of edits, an MCP call's arguments): the value itself in the
/// full log (`raw`), the JSON its string holds in either (`antigravityJSONArg`).
fn json_arg(args: Option<&Value>, key: &str, raw: bool) -> Option<Value> {
    match args?.get(key)? {
        v @ (Value::Array(_) | Value::Object(_)) if raw => Some(v.clone()),
        _ => arg(args, key, raw).and_then(|text| serde_json::from_str::<Value>(&text).ok()),
    }
}

/// `unwrapJSONStringLiteral`: `"\"a\\nb\""` as `a\nb`; anything else trimmed.
fn unwrap_json_string_literal(s: &str) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() < 2 || !trimmed.starts_with('"') || !trimmed.ends_with('"') {
        return trimmed.to_string();
    }
    match serde_json::from_str::<String>(trimmed) {
        Ok(decoded) => decoded,
        Err(_) => trimmed[1..trimmed.len() - 1].to_string(),
    }
}

/// `summarizeAntigravityToolArgs`: the first of a few telling arguments, else Deck's generic pick.
/// `raw`: the arguments are the full log's, not JSON-encoded (`arg`).
fn summarize_args(args: Option<&Value>, raw: bool) -> String {
    let Some(map) = args.and_then(Value::as_object) else { return String::new() };
    for key in ["toolSummary", "CommandLine", "Path", "Target", "query", "summary", "path"] {
        if let Some(text) = map.get(key).and_then(Value::as_str) {
            let unwrapped = if raw { text.to_string() } else { unwrap_json_string_literal(text) };
            let unwrapped = unwrapped.trim();
            if !unwrapped.is_empty() {
                return truncate(unwrapped, 140);
            }
        }
    }
    summarize_dictionary_input(args)
}

fn prefix_chars(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

/// What an Antigravity tool call means (`antigravityTool`): edits as diffs, a new file's content,
/// the plan's to-dos, MCP calls by server and tool, subagents, plan mode, the final result.
/// `raw`: the arguments are the full log's, kept as JSON values (`arg`).
pub(crate) fn agy_tool(name: &str, args: Option<&Value>, raw: bool) -> Tool {
    let arg = |key: &str| arg(args, key, raw);
    let mut tool = Tool { name: name.to_string(), detail: summarize_args(args, raw), ..Default::default() };
    match name {
        "edit_file" | "replace_file_content" => {
            let Some(path) = arg("Path").or_else(|| arg("TargetFile")) else { return tool };
            let mut pairs: Vec<(String, String)> = vec![];
            if let (Some(target), Some(replacement)) = (arg("Target"), arg("Replacement")) {
                pairs.push((target, replacement));
            } else if let Some(edits) = json_arg(args, "Edits", raw) {
                if let Some(list) = edits.as_array().filter(|l| l.iter().all(Value::is_object)) {
                    pairs = list
                        .iter()
                        .filter_map(|e| {
                            let t = e.get("Target").or_else(|| e.get("TargetContent"))?.as_str()?;
                            let r = e.get("Replacement").or_else(|| e.get("ReplacementContent"))?.as_str()?;
                            Some((t.to_string(), r.to_string()))
                        })
                        .collect();
                }
            }
            tool.detail = path.clone();
            if !pairs.is_empty() {
                let hunks = pairs.iter().map(|(t, r)| FileChange::replacement_hunk(t, r)).collect();
                tool.file_changes = Some(vec![FileChange::new(path, "modified", hunks)]);
            }
        }
        "write_file" | "write_to_file" => {
            let Some(path) = arg("Path").or_else(|| arg("TargetFile")) else { return tool };
            tool.detail = path.clone();
            if let Some(content) = arg("Content").or_else(|| arg("CodeContent")) {
                let hunk = FileChange::replacement_hunk("", &prefix_chars(&content, 20_000));
                tool.file_changes = Some(vec![FileChange::new(path, "added", vec![hunk])]);
            }
        }
        "update_steps" => {
            let given = args.and_then(|a| a.get("steps"));
            let parsed;
            let steps: Vec<&Value> = match given.and_then(Value::as_array).filter(|l| l.iter().all(Value::is_object)) {
                Some(list) => list.iter().collect(),
                None => {
                    parsed = json_arg(args, "steps", raw);
                    objects_of(parsed.as_ref())
                }
            };
            tool.todos = Some(
                steps
                    .iter()
                    .filter_map(|s| {
                        let title = s.get("title")?.as_str()?;
                        let status = s.get("status").and_then(Value::as_str).unwrap_or("pending");
                        Some(Todo { text: title.to_string(), status: if status == "done" { "completed".into() } else { status.to_string() } })
                    })
                    .collect(),
            );
            tool.detail = format!("{} 个步骤", steps.len());
        }
        "call_mcp_tool" => {
            let server = arg("ServerName").unwrap_or_default();
            let tool_name = arg("ToolName").unwrap_or_default();
            let parts: Vec<&str> = [server.as_str(), tool_name.as_str()].into_iter().filter(|p| !p.is_empty()).collect();
            tool.name = format!("mcp_{}", parts.join("."));
            let inner = json_arg(args, "Arguments", raw).filter(Value::is_object);
            tool.detail = summarize_args(inner.as_ref(), raw);
        }
        "manage_task" => {
            tool.detail = [arg("Action"), arg("TaskId")].into_iter().flatten().collect::<Vec<_>>().join(" ");
        }
        "send_message" => {
            tool.detail = arg("Recipient").map(|r| format!("→ {}", prefix_chars(&r, 8))).unwrap_or_default();
            tool.hint = arg("Message").map(|m| prefix_chars(&m, 600));
        }
        "schedule" => {
            tool.detail = [arg("DurationSeconds").map(|d| format!("{d}s 后")), arg("Prompt")]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>()
                .join(" · ");
        }
        "generate_image" => {
            tool.detail = arg("ImageName").or_else(|| arg("Prompt")).unwrap_or_default();
            tool.hint = arg("Prompt");
        }
        "exit_plan_mode" | "enter_plan_mode" => {
            tool.detail = if name == "exit_plan_mode" { "计划".into() } else { "进入计划模式".into() };
            tool.output = arg("plan").or_else(|| arg("reason"));
        }
        "finish" => {
            tool.detail = "提交结果".into();
            // The full log keeps an object result (a subagent's structured answer) as one: shown
            // as its JSON, as the compact log's string of it was.
            let result = args.and_then(|a| a.get("result"));
            let text = match result {
                Some(v @ (Value::Object(_) | Value::Array(_))) if raw => Some(v.to_string()),
                _ => result.and_then(Value::as_str).map(String::from),
            };
            tool.output = text.map(|r| prefix_chars(&r, 4000));
        }
        "invoke_subagent" => {
            tool.detail = arg("Role").or_else(|| arg("TypeName")).unwrap_or_else(|| "子代理".into());
            tool.hint = arg("Prompt").map(|p| prefix_chars(&p, 600));
            tool.result_summary = arg("TypeName");
        }
        _ => {}
    }
    tool
}

// MARK: - Images

/// `URL(string:).path` of a `file://` URI: the path after the host, percent-decoded. On Windows
/// without the `/` before its drive.
fn file_uri_path(uri: &str) -> String {
    let rest = &uri["file://".len()..];
    let rest = rest.split(['?', '#']).next().unwrap_or("");
    let path = if rest.starts_with('/') {
        rest
    } else {
        match rest.find('/') {
            Some(at) => &rest[at..],
            None => "",
        }
    };
    let bytes = path.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex = |b: u8| (b as char).to_digit(16);
            if let (Some(h), Some(l)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                out.push((h * 16 + l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    let path = String::from_utf8(out).unwrap_or_default();
    path_of_url(&path, cfg!(windows)).to_string()
}

/// An image file on this machine (`DeckTurnImages.image(file:mediaType:)`): its hash, type and
/// size. None when it is not a regular, non-empty file of at most 64 MB holding a PNG, JPEG, GIF
/// or WebP image.
fn file_image(path: &str, _media_type: Option<&str>) -> Option<TurnImage> {
    // Registered by hash so the page can fetch it (`block.turn_image`); the media type is the
    // bytes' own (every image whose size the server reads is one it can name).
    crate::turn_images::image_in_file(Path::new(path))
}

/// agy's logs as tests write them, here and in the crates above.
#[cfg(any(test, feature = "test-support"))]
pub mod test_logs {
    use serde_json::{json, Value};
    use std::path::Path;

    pub const FULL: &str = fugue_agents::logs::agy::FULL_TRANSCRIPT;
    pub const COMPACT: &str = fugue_agents::logs::agy::COMPACT_TRANSCRIPT;

    /// A long string whose middle only the full log keeps: `<tag>-HEAD … <tag>-MIDDLE … <tag>-TAIL`.
    pub fn long_text(tag: &str, bytes: usize) -> String {
        let half = "x".repeat(bytes / 2);
        format!("{tag}-HEAD {half} {tag}-MIDDLE {half} {tag}-TAIL")
    }

    /// The compact log's cut of a string longer than 4 KB: about 2 KB of its head and of its tail
    /// around `<truncated N bytes>` (ASCII here, so any byte is a character boundary).
    fn cut(s: &str) -> String {
        if s.len() <= 4096 {
            return s.to_string();
        }
        let (head, tail) = (2000, s.len() - 2000);
        format!("{}<truncated {} bytes>{}", &s[..head], tail - head, &s[tail..])
    }

    /// Tool arguments as the compact log writes them: each JSON-encoded into a string.
    pub fn encode_args(args: &Value) -> Value {
        Value::Object(args.as_object().unwrap().iter().map(|(k, v)| (k.clone(), Value::String(v.to_string()))).collect())
    }

    /// A record of the full log as the compact log writes it (synthetic, after the shape of
    /// agy's): tool arguments JSON-encoded, every string over 4 KB cut, the cut fields listed.
    pub fn compact_record(full: &Value) -> Value {
        fn cut_all(v: &mut Value, path: &str, cuts: &mut Vec<String>) {
            match v {
                Value::String(s) if s.len() > 4096 => {
                    *s = cut(s);
                    cuts.push(path.to_string());
                }
                Value::Array(list) => list.iter_mut().enumerate().for_each(|(i, x)| cut_all(x, &format!("{path}[{i}]"), cuts)),
                Value::Object(map) => map.iter_mut().for_each(|(k, x)| cut_all(x, &format!("{path}.{k}"), cuts)),
                _ => {}
            }
        }
        let mut record = full.clone();
        if let Some(calls) = record.get_mut("tool_calls").and_then(Value::as_array_mut) {
            for call in calls {
                if let Some(args) = call.get("args").filter(|a| a.is_object()).cloned() {
                    call["args"] = encode_args(&args);
                }
            }
        }
        let mut cuts = vec![];
        cut_all(&mut record, "", &mut cuts);
        if !cuts.is_empty() {
            record["truncated_fields"] = json!(cuts);
        }
        record
    }

    /// Writes a conversation's records as agy does: the full log, and the compact one beside it
    /// (each only when asked).
    pub fn write_agy_logs(logs: &Path, records: &[Value], full: bool, compact: bool) {
        if compact {
            write_lines(&logs.join(COMPACT), &records.iter().map(|r| compact_record(r).to_string()).collect::<Vec<_>>());
        }
        if full {
            write_lines(&logs.join(FULL), &records.iter().map(Value::to_string).collect::<Vec<_>>());
        }
    }

    pub fn write_lines(path: &Path, lines: &[String]) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut text = lines.join("\n");
        text.push('\n');
        // Unchanged content is not written again: Deck's reading beside it stays valid.
        if std::fs::read_to_string(path).ok().as_deref() != Some(text.as_str()) {
            std::fs::write(path, text).unwrap();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::wire_turns;
    use super::test_logs::{encode_args, long_text, write_agy_logs, write_lines, COMPACT, FULL};
    use super::*;
    use crate::turn_images::hash_of;
    use base64::Engine;
    use serde_json::json;

    /// A 3×2 PNG, the image the fixture's first prompt carries (also in `web-deck-fixtures/agy.py`).
    const PNG_BASE64: &str = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR42mP4b2AAQQxwFgBXMgg7FCB8iQAAAABJRU5ErkJggg==";
    const SESSION: &str = "5b0c2a3e-7d41-4c8e-9f6a-2e1d3c4b5a69";

    fn logs_dir(data_dir: &Path) -> PathBuf {
        data_dir.join("brain").join(SESSION).join(".system_generated").join("logs")
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-deck-agy-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn enc(s: &str) -> String {
        serde_json::to_string(s).unwrap()
    }

    /// The swarm board hint Gemini copies from agy's swarm tools into its reply is left out; the
    /// rest of the reply, and a reply that only mentions the board, are kept.
    #[test]
    fn a_reply_drops_the_swarm_board_hint_agy_copies_into_it() {
        let reply = "Step 3 is done.\n\nRun /swarm board (default shortcut alt+s) to open the live board.\n";
        assert_eq!(without_board_hint(reply), "Step 3 is done.");
        assert_eq!(without_board_hint("Run /swarm board (default shortcut alt+s) to open the live board."), "");
        let mention = "The swarm board shows 3 workers; run /swarm board to see them.";
        assert_eq!(without_board_hint(mention), mention);
        assert_eq!(without_board_hint("Line one\nLine two"), "Line one\nLine two");
    }

    /// The `file://` URI of `path`: `/tmp/a.png` is `file:///tmp/a.png`, `C:\a.png` is `file:///C:/a.png`.
    fn file_uri(path: &Path) -> String {
        let path = path.to_string_lossy();
        if cfg!(windows) { format!("file:///{}", path.replace('\\', "/")) } else { format!("file://{path}") }
    }

    /// A realistic Antigravity session (the same one `scripts/web-deck-fixtures/agy.py` writes):
    /// every record type, edits, a new file, to-dos, a background build finished later, a retried
    /// error, an image, MCP, a subagent, plan mode, the final result, an older record, a last error.
    fn fixture_lines(data_dir: &Path, cwd: &str) -> Vec<String> {
        let brain = data_dir.join("brain").join(SESSION);
        let uploads = brain.join(".user_uploaded");
        std::fs::create_dir_all(&uploads).unwrap();
        let image = uploads.join("shot.png");
        std::fs::write(&image, base64::engine::general_purpose::STANDARD.decode(PNG_BASE64).unwrap()).unwrap();
        let src = format!("{cwd}/src/login.ts");
        let records = vec![
            json!({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
                   "content": "<USER_REQUEST>\n修复登录测试，看看截图\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-15T10:00:00+08:00.\n</ADDITIONAL_METADATA>",
                   "media": [{"uri": file_uri(&image), "mime_type": "image/png"},
                             {"uri": file_uri(&brain.join("notes.pdf")), "mime_type": "application/pdf"},
                             {"uri": "relative.png"}]}),
            json!({"step_index": 1, "type": "ERROR_MESSAGE", "status": "DONE", "error": "API error (attempt 1): HTTP 503 Service Unavailable"}),
            json!({"step_index": 2, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "model": "gemini-3-pro",
                   "thinking": "**Inspecting the failing test**\n\nI'm reading the login test and its source before changing anything.",
                   "tool_calls": [
                       {"name": "view_file", "args": {"AbsolutePath": enc(&src)}},
                       {"name": "edit_file", "args": {"Path": enc(&src), "Target": enc("if (user.name == input) {\n  return true\n}"),
                                                      "Replacement": enc("if (user.email === input) {\n  return true\n}")}},
                       {"name": "run_command", "args": {"CommandLine": enc("pnpm test login"), "toolSummary": enc("Run the login test")}},
                       {"name": "run_command", "args": {"CommandLine": enc("pnpm build")}},
                       {"name": "update_steps", "args": {"steps": "[{\"status\":\"done\",\"title\":\"读测试\"},{\"status\":\"in_progress\",\"title\":\"修复断言\"},{\"title\":\"跑构建\"}]"}},
                   ]}),
            json!({"step_index": 3, "type": "GENERIC", "status": "DONE",
                   "content": "Created At: 2026-12-15T02:00:01Z\nCompleted At: 2026-12-15T02:00:01Z\nexport function login(user, input) {\n  return user.name == input\n}"}),
            json!({"step_index": 4, "type": "GENERIC", "status": "DONE", "content": "Created At: x\nCompleted At: y\nThe following changes were made to the file."}),
            json!({"step_index": 5, "type": "GENERIC", "status": "DONE",
                   "content": "Created At: x\nCompleted At: y\nCommand exited with code 1.\n\nCommand output:\nFAIL src/login.test.ts\n  ✕ logs in by email (4 ms)\n1 failing"}),
            json!({"step_index": 6, "type": "GENERIC", "status": "RUNNING",
                   "content": "Created At: x\nTool is running as a background task with task id: 9f2c/task-7\nTask Description: pnpm build"}),
            json!({"step_index": 7, "type": "GENERIC", "status": "DONE", "content": "Created At: x\nCompleted At: y\nUpdated."}),
            json!({"step_index": 8, "type": "SYSTEM_MESSAGE", "content": "<SYSTEM_MESSAGE>\nReminder: work efficiently.\n</SYSTEM_MESSAGE>"}),
            json!({"step_index": 9, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
                   "thinking": "The assertion compares the name, not the email.", "content": "先补一个测试文件，再改断言。",
                   "tool_calls": [
                       {"name": "write_to_file", "args": {"TargetFile": enc(&format!("{cwd}/src/login.email.test.ts")),
                                                          "CodeContent": enc("import { login } from './login'\n\ntest('email', () => {\n  expect(login({ email: 'a@b.c' }, 'a@b.c')).toBe(true)\n})\n")}},
                       {"id": "call-replace-1", "name": "replace_file_content",
                        "args": {"TargetFile": enc(&format!("{cwd}/src/login.test.ts")), "Edits": "[{\"TargetContent\":\"by name\",\"ReplacementContent\":\"by email\"}]"}},
                   ]}),
            json!({"step_index": 10, "type": "GENERIC", "status": "DONE", "content": "Created At: x\nCompleted At: y\nCreated file."}),
            json!({"step_index": 11, "type": "GENERIC", "status": "ERROR", "error": "target content not found in the file",
                   "content": "Created At: x\nEncountered error in step execution: target content not found in the file"}),
            json!({"step_index": 12, "type": "SYSTEM_MESSAGE",
                   "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=t sender=9f2c/task-7 priority=MESSAGE_PRIORITY_LOW content=Task id \"9f2c/task-7\" finished with result:\nCreated At: x\nCommand exited with code 0.\n\nCommand output:\nbuilt in 2.1s\n</SYSTEM_MESSAGE>"}),
            json!({"step_index": 13, "type": "CHECKPOINT", "content": "summary of the work so far"}),
            json!({"step_index": 14, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "content": "登录测试已修复：断言改为比较邮箱，构建通过。"}),
            Value::String("not json".into()),
            json!({"step_index": 16, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
                   "content": "<USER_REQUEST>\n用 MCP 查一下文档，再派个子代理复查\n</USER_REQUEST>"}),
            json!({"step_index": 17, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "model": "gemini-3-pro",
                   "thinking": "I'm thinking through how to approach this.",
                   "tool_calls": [
                       {"name": "call_mcp_tool", "args": {"ServerName": enc("docs"), "ToolName": enc("search"), "Arguments": "{\"query\":\"login email\"}"}},
                       {"name": "invoke_subagent", "args": {"Role": enc("reviewer"), "TypeName": enc("code-review"), "Prompt": enc("复查 src/login.ts 的改动")}},
                       {"name": "send_message", "args": {"Recipient": enc("9f2c4e7a-1111-2222"), "Message": enc("请先看测试")}},
                       {"name": "manage_task", "args": {"Action": enc("kill"), "TaskId": enc("9f2c/task-7")}},
                       {"name": "schedule", "args": {"DurationSeconds": "30", "Prompt": enc("再检查一次 CI")}},
                       {"name": "generate_image", "args": {"ImageName": enc("login-flow"), "Prompt": enc("登录流程示意图")}},
                       {"name": "enter_plan_mode", "args": {"reason": enc("需要先规划")}},
                       {"name": "exit_plan_mode", "args": {"plan": enc("1. 改断言\n2. 跑测试")}},
                       {"name": "list_dir", "args": {"DirectoryPath": enc(&format!("{cwd}/src")), "toolSummary": enc("List src")}},
                       {"name": "grep_search", "args": {"Query": enc("email"), "SearchPath": enc(cwd)}},
                   ]}),
            json!({"step_index": 18, "type": "GENERIC", "status": "DONE", "content": "Created At: x\nCompleted At: y\n3 results:\n- docs/login.md"}),
            json!({"step_index": 19, "type": "GENERIC", "status": "DONE", "content": "Command exited with code 2."}),
            json!({"step_index": 20, "type": "GENERIC", "status": "INVALID", "content": "Created At: x\nrecipient not found"}),
            json!({"step_index": 21, "type": "GENERIC", "status": "DONE", "content": "Task killed."}),
            json!({"step_index": 22, "type": "GENERIC", "status": "RUNNING", "content": "Scheduled."}),
            json!({"step_index": 23, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "thinking": "Wrapping up.",
                   "tool_calls": [{"name": "finish", "args": {"result": "全部完成"}}]}),
            json!({"thought": "旧版记录的思考", "tool_name": "grep", "summary": "grep -n email src", "response": "旧版回答"}),
            json!({"step_index": 25, "type": "ERROR_MESSAGE", "status": "DONE", "error": "quota exceeded: try again later"}),
        ];
        records.into_iter().map(|r| if let Value::String(s) = r { s } else { r.to_string() }).collect()
    }

    fn offsets(lines: &[String]) -> Vec<u64> {
        let mut at = 0u64;
        lines
            .iter()
            .map(|l| {
                let o = at;
                at += l.len() as u64 + 1;
                o
            })
            .collect()
    }

    fn wire(log: &ParsedLog) -> Vec<Value> {
        wire_turns(&log.turns)
    }

    #[test]
    fn reads_every_record_type_as_deck_does() {
        let dir = scratch("records");
        let log = logs_dir(&dir).join("transcript.jsonl");
        let lines = fixture_lines(&dir, "/work/demo");
        write_lines(&log, &lines);
        let at = offsets(&lines);
        let read = agy_end(&log);
        assert_eq!(read.earlier_offset, None);
        let turns = wire(&read);
        let kinds: Vec<&str> = turns.iter().map(|t| t["kind"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["user", "assistant", "user", "assistant", "system"], "the retried error is gone, the last one stays");

        // The prompt: out of its envelope, with the image (not the PDF, not a relative path).
        let prompt = &turns[0];
        assert_eq!(prompt["id"], json!(format!("agy-u-{}", at[0] + 1)));
        assert_eq!(prompt["text"], "修复登录测试，看看截图");
        let png = base64::engine::general_purpose::STANDARD.decode(PNG_BASE64).unwrap();
        assert_eq!(prompt["images"], json!([{ "hash": hash_of(&png), "media_type": "image/png", "width": 3, "height": 2, "bytes": png.len() }]));
        assert_eq!(read.turns[0].at, Some(at[0]));

        // The first answer: one turn across its model steps, results on their calls.
        let answer = &turns[1];
        assert!(answer.get("tools").is_none() && answer.get("thinking").is_none(), "the wire drops the summary fields");
        assert_eq!(read.turns[1].at, Some(at[2]));
        let steps = answer["steps"].as_array().unwrap();
        let kinds: Vec<&str> = steps.iter().map(|s| s["kind"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["commentary", "tool", "tool", "tool", "tool", "tool", "thinking", "commentary", "tool", "tool", "text"]);
        assert_eq!(steps[0]["id"], json!(format!("agy-step-{}", at[2] + 1)));
        assert_eq!(steps[0]["text"], "**Inspecting the failing test**\n\nI'm reading the login test and its source before changing anything.");
        assert_eq!(answer["id"], json!(format!("agy-a-{}", at[2] + 7)), "named after the steps that opened it");
        let tool = |i: usize| &steps[i]["tool"];
        assert_eq!(tool(1)["name"], "view_file");
        assert_eq!(tool(1)["output"], "export function login(user, input) {\n  return user.name == input\n}");
        assert_eq!(steps[1]["itemID"], json!(format!("agy-call-{}", at[2] + 2)));
        // The edit: its diff.
        assert_eq!(tool(2)["detail"], "/work/demo/src/login.ts");
        assert_eq!(tool(2)["output"], "The following changes were made to the file.");
        let change = &tool(2)["fileChanges"][0];
        assert_eq!(change["status"], "modified");
        assert_eq!(change["hunks"][0]["lines"], json!(["-if (user.name == input) {", "+if (user.email === input) {", "   return true", " }"]));
        assert_eq!((change["additions"].as_u64(), change["deletions"].as_u64()), (Some(1), Some(1)));
        // A command that failed, and one that went to the background and finished later.
        assert_eq!(tool(3)["detail"], "Run the login test");
        assert_eq!(tool(3)["exitCode"], 1);
        assert_eq!(tool(3)["output"], "FAIL src/login.test.ts\n  ✕ logs in by email (4 ms)\n1 failing");
        assert_eq!(tool(4)["detail"], "pnpm build");
        assert_eq!(tool(4)["exitCode"], 0);
        assert_eq!(tool(4)["output"], "built in 2.1s");
        assert!(tool(4).get("resultSummary").is_none(), "no longer running");
        // The plan's to-dos.
        assert_eq!(tool(5)["detail"], "3 个步骤");
        assert_eq!(
            tool(5)["todos"],
            json!([{ "text": "读测试", "status": "completed" }, { "text": "修复断言", "status": "in_progress" }, { "text": "跑构建", "status": "pending" }])
        );
        assert_eq!(tool(5)["output"], "Updated.");
        // The second step: its thought, its words beside calls, a new file and a failed edit.
        assert_eq!(steps[6]["text"], "The assertion compares the name, not the email.");
        assert_eq!(steps[7]["text"], "先补一个测试文件，再改断言。");
        assert_eq!(tool(8)["detail"], "/work/demo/src/login.email.test.ts");
        let added = &tool(8)["fileChanges"][0];
        assert_eq!(added["status"], "added");
        assert!(added["hunks"][0].get("oldStart").is_none());
        assert_eq!(added["hunks"][0]["lines"][0], "+import { login } from './login'");
        assert_eq!(added["additions"], 5);
        assert_eq!(steps[9]["itemID"], "call-replace-1");
        assert_eq!(tool(9)["isError"], true);
        assert_eq!(tool(9)["output"], "target content not found in the file");
        assert_eq!(tool(9)["fileChanges"][0]["hunks"][0]["lines"], json!(["-by name", "+by email"]));
        assert_eq!(steps[10]["text"], "登录测试已修复：断言改为比较邮箱，构建通过。");
        assert_eq!(answer["text"], "登录测试已修复：断言改为比较邮箱，构建通过。");

        // The second answer: every other tool kind.
        assert_eq!(turns[2]["text"], "用 MCP 查一下文档，再派个子代理复查");
        let steps = turns[3]["steps"].as_array().unwrap();
        let kinds: Vec<&str> = steps.iter().map(|s| s["kind"].as_str().unwrap()).collect();
        assert_eq!(
            kinds,
            ["thinking", "tool", "tool", "tool", "tool", "tool", "tool", "tool", "tool", "tool", "tool", "thinking", "tool", "thinking", "tool", "text"],
            "the stand-in thought stays a thought; the older record joins the turn"
        );
        let tool = |i: usize| &steps[i]["tool"];
        assert_eq!((tool(1)["name"].as_str(), tool(1)["detail"].as_str()), (Some("mcp_docs.search"), Some("login email")));
        assert_eq!(tool(1)["output"], "3 results:\n- docs/login.md");
        assert_eq!(tool(2)["detail"], "reviewer");
        assert_eq!(tool(2)["hint"], "复查 src/login.ts 的改动");
        assert_eq!(tool(2)["resultSummary"], "code-review");
        assert_eq!(tool(2)["exitCode"], 2);
        assert!(tool(2).get("output").is_none());
        assert_eq!(tool(3)["detail"], "→ 9f2c4e7a");
        assert_eq!(tool(3)["hint"], "请先看测试");
        assert_eq!((tool(3)["isError"].as_bool(), tool(3)["output"].as_str()), (Some(true), Some("recipient not found")));
        assert_eq!((tool(4)["detail"].as_str(), tool(4)["output"].as_str()), (Some("kill 9f2c/task-7"), Some("Task killed.")));
        assert_eq!(tool(5)["detail"], "30s 后 · 再检查一次 CI");
        assert_eq!(tool(5)["output"], "Scheduled.");
        assert!(tool(5).get("resultSummary").is_none());
        assert_eq!((tool(6)["detail"].as_str(), tool(6)["hint"].as_str()), (Some("login-flow"), Some("登录流程示意图")));
        assert_eq!((tool(7)["detail"].as_str(), tool(7)["output"].as_str()), (Some("进入计划模式"), Some("需要先规划")));
        assert_eq!((tool(8)["detail"].as_str(), tool(8)["output"].as_str()), (Some("计划"), Some("1. 改断言\n2. 跑测试")));
        assert_eq!(tool(9)["detail"], "List src");
        assert_eq!(tool(10)["detail"], "");
        assert_eq!(steps[11]["text"], "Wrapping up.");
        assert_eq!((tool(12)["detail"].as_str(), tool(12)["output"].as_str()), (Some("提交结果"), Some("全部完成")));
        assert_eq!(steps[13]["text"], "旧版记录的思考");
        assert_eq!((tool(14)["name"].as_str(), tool(14)["detail"].as_str()), (Some("grep"), Some("grep -n email src")));
        assert!(steps[14].get("itemID").is_none());
        assert_eq!(turns[3]["text"], "旧版回答");

        assert_eq!(turns[4]["id"], json!(format!("agy-err-{}", at[25] + 1)));
        assert_eq!(turns[4]["text"], "quota exceeded: try again later");
        assert_eq!(turns[4]["steps"], json!([]));
    }

    #[test]
    fn a_running_call_shows_as_background_until_its_task_finishes() {
        let dir = scratch("background");
        let log = logs_dir(&dir).join("transcript.jsonl");
        let mut lines = vec![
            json!({"type": "USER_INPUT", "content": "<USER_REQUEST>build</USER_REQUEST>"}).to_string(),
            json!({"type": "PLANNER_RESPONSE", "tool_calls": [{"name": "run_command", "args": {"CommandLine": "\"make\""}}]}).to_string(),
            json!({"type": "GENERIC", "status": "RUNNING", "content": "Tool is running as a background task with task id: c/task-3\nTask Description: make"}).to_string(),
        ];
        write_lines(&log, &lines);
        let running = wire(&agy_end(&log));
        assert_eq!(running[1]["steps"][0]["tool"]["resultSummary"], "后台运行中");
        assert!(running[1]["steps"][0]["tool"].get("output").is_none());
        lines.push(
            json!({"type": "SYSTEM_MESSAGE", "content": "[Message] sender=c/task-3 content=Task id \"c/task-3\" finished with result:\nCommand exited with code 2.\n\nCommand output:\nmake: *** error"})
                .to_string(),
        );
        write_lines(&log, &lines);
        let done = wire(&agy_end(&log));
        let tool = &done[1]["steps"][0]["tool"];
        assert!(tool.get("resultSummary").is_none());
        assert_eq!((tool["exitCode"].as_i64(), tool["output"].as_str()), (Some(2), Some("make: *** error")));
    }

    #[test]
    fn a_retried_request_replaces_its_errors() {
        let dir = scratch("retry");
        let log = logs_dir(&dir).join("transcript.jsonl");
        let mut lines = vec![
            json!({"type": "USER_INPUT", "content": "<USER_REQUEST>hi</USER_REQUEST>"}).to_string(),
            json!({"type": "ERROR_MESSAGE", "error": "HTTP 503 (attempt 1)"}).to_string(),
            json!({"type": "ERROR_MESSAGE", "error": "HTTP 503 (attempt 2)"}).to_string(),
        ];
        write_lines(&log, &lines);
        let failed = wire(&agy_end(&log));
        assert_eq!(failed.iter().map(|t| t["kind"].as_str().unwrap()).collect::<Vec<_>>(), ["user", "system", "system"]);
        lines.push(json!({"type": "PLANNER_RESPONSE", "content": "Hello."}).to_string());
        write_lines(&log, &lines);
        let retried = wire(&agy_end(&log));
        assert_eq!(retried.iter().map(|t| t["kind"].as_str().unwrap()).collect::<Vec<_>>(), ["user", "assistant"]);
        assert_eq!(retried[1]["text"], "Hello.");
        assert_eq!(retried[1]["steps"][0]["kind"], "text");
    }

    /// A conversation whose reply, thought, tool output and edit are longer than the compact log
    /// keeps.
    fn long_records() -> Vec<Value> {
        vec![
            json!({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
                   "content": "<USER_REQUEST>\nexplain the build\n</USER_REQUEST>"}),
            json!({"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
                   "thinking": long_text("THOUGHT", 6000),
                   "tool_calls": [
                       {"name": "run_command", "args": {"CommandLine": "make test", "WaitMsBeforeAsync": 500, "toolSummary": "Run the tests"}},
                       {"name": "edit_file", "args": {"Path": "/w/a.rs", "Target": "old()", "Replacement": long_text("NEWCODE", 5000)}},
                   ]}),
            json!({"step_index": 2, "type": "GENERIC", "status": "DONE",
                   "content": format!("Command exited with code 0.\n\nCommand output:\n{}", long_text("OUTPUT", 7000))}),
            json!({"step_index": 3, "type": "GENERIC", "status": "DONE", "content": "Edited."}),
            json!({"step_index": 4, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "content": long_text("REPLY", 9000)}),
        ]
    }

    /// User report 2026-12-20: a long agy reply showed `<truncated 8791 bytes>` in its middle, in
    /// the web page and in Fugue Agents. agy writes each conversation twice, and the compact log
    /// they read cuts every long string; the full one beside it is read whenever it exists.
    #[test]
    fn the_full_log_is_read_and_shows_what_the_compact_one_cut() {
        let dir = scratch("cut");
        let logs = logs_dir(&dir);
        write_agy_logs(&logs, &long_records(), true, true);
        assert!(std::fs::read_to_string(logs.join(COMPACT)).unwrap().contains("<truncated"), "the fixture's compact log cuts");

        // Either path names the conversation: the full log is the one read.
        assert_eq!(log_path(&logs.join(COMPACT)), logs.join(FULL));
        assert_eq!(log_path(&logs.join(FULL)), logs.join(FULL));
        let read = agy_end(&logs.join(COMPACT));
        assert_eq!(*agy_end(&logs.join(FULL)), *read);
        let turns = wire(&read);
        assert!(!Value::Array(turns.clone()).to_string().contains("<truncated"), "{turns:?}");
        assert_eq!(turns[1]["text"], long_text("REPLY", 9000), "the whole reply");
        let steps = turns[1]["steps"].as_array().unwrap();
        assert_eq!(steps.iter().map(|s| s["kind"].as_str().unwrap()).collect::<Vec<_>>(), ["thinking", "tool", "tool", "text"]);
        assert_eq!(steps[0]["text"], truncate(&long_text("THOUGHT", 6000), 2400), "the thought as Deck clips it, from the whole one");
        assert_eq!(steps[1]["tool"]["detail"], "Run the tests");
        assert_eq!(steps[1]["tool"]["output"], truncate(&long_text("OUTPUT", 7000), 2400));
        assert_eq!(steps[2]["tool"]["detail"], "/w/a.rs");
        let diff = steps[2]["tool"]["fileChanges"][0]["hunks"][0]["lines"].to_string();
        assert!(diff.contains("NEWCODE-MIDDLE") && diff.contains("-old()"), "the whole edit: {diff}");
    }

    /// An agy that writes no full log: the compact one is read, its JSON-encoded arguments decoded.
    /// When the full one appears, it is read from then on.
    #[test]
    fn the_compact_log_is_read_while_there_is_no_full_one() {
        let dir = scratch("fallback");
        let logs = logs_dir(&dir);
        write_agy_logs(&logs, &long_records(), false, true);
        assert_eq!(log_path(&logs.join(FULL)), logs.join(COMPACT));
        let read = wire(&agy_end(&logs.join(FULL)));
        let reply = read[1]["text"].as_str().unwrap();
        assert!(reply.starts_with("REPLY-HEAD") && reply.contains("<truncated") && !reply.contains("REPLY-MIDDLE"), "what the compact log has");
        let steps = read[1]["steps"].as_array().unwrap();
        assert_eq!((steps[1]["tool"]["detail"].as_str(), steps[2]["tool"]["detail"].as_str()), (Some("Run the tests"), Some("/w/a.rs")));

        write_agy_logs(&logs, &long_records(), true, false);
        assert_eq!(wire(&agy_end(&logs.join(COMPACT)))[1]["text"], long_text("REPLY", 9000));
        assert_eq!(agy_earlier(&logs.join(COMPACT), 0), ParsedLog::default());
        assert_eq!(*agy_end(&logs.join("missing").join(COMPACT)), ParsedLog::default());
    }

    /// agy creates the compact log first and the full one a moment later (under a second apart in
    /// every conversation checked), so a new conversation's first prompt can be read from the
    /// compact log before the full one exists. Both files start with it, so it has the same id in
    /// either, though the compact one cut it; the records after it start at other offsets.
    #[test]
    fn a_conversations_first_prompt_has_one_id_in_either_log() {
        let dir = scratch("first-id");
        let logs = logs_dir(&dir);
        let mut records = long_records();
        records[0]["content"] = json!(format!("<USER_REQUEST>\nfirst prompt\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\n{}\n</ADDITIONAL_METADATA>", "m".repeat(6000)));
        write_agy_logs(&logs, &records[..1], false, true);
        let early = wire(&agy_end(&logs.join(COMPACT)));
        write_agy_logs(&logs, &records, true, true);
        let later = wire(&agy_end(&logs.join(COMPACT)));
        assert_eq!(early.len(), 1);
        assert_eq!((early[0]["id"].clone(), early[0]["text"].clone()), (later[0]["id"].clone(), later[0]["text"].clone()));
        assert_eq!(later[0]["id"], "agy-u-1");
        let compact_only = {
            let other = scratch("first-id-compact");
            write_agy_logs(&logs_dir(&other), &records, false, true);
            wire(&agy_end(&logs_dir(&other).join(COMPACT)))
        };
        assert_ne!(compact_only[1]["id"], later[1]["id"], "later ids are each file's own");
    }

    /// Calls with each kind of argument the full log keeps as a JSON value.
    fn full_calls() -> Vec<(&'static str, Value)> {
        vec![
            ("edit_file", json!({"Path": "/w/a.rs", "Edits": [{"Target": "x", "Replacement": "y"}, {"TargetContent": "\"q\"", "ReplacementContent": "\"r\""}]})),
            ("edit_file", json!({"Path": "/w/b.rs", "Target": "    indented()\n", "Replacement": "    changed()\n"})),
            ("edit_file", json!({"Path": "/w/c.json", "Target": "\"a\": 1, \"b\"", "Replacement": "\"a\": 2, \"b\""})),
            ("replace_file_content", json!({"TargetFile": "/w/d.rs", "Target": "a", "Replacement": "b", "AllowMultiple": true, "StartLine": 3})),
            ("write_file", json!({"Path": "/w/e.json", "Content": "{\"k\": 1}\n", "Overwrite": true})),
            ("update_steps", json!({"steps": [{"title": "A", "status": "done"}, {"title": "B"}]})),
            ("call_mcp_tool", json!({"ServerName": "docs", "ToolName": "search", "Arguments": {"query": "login", "limit": 3}})),
            ("schedule", json!({"DurationSeconds": 30, "Prompt": "check CI", "IsDaemon": false})),
            ("manage_task", json!({"Action": "kill", "TaskId": "c/task-7"})),
            ("send_message", json!({"Recipient": "9f2c4e7a-1111", "Message": "hi"})),
            ("invoke_subagent", json!({"Role": "reviewer", "TypeName": "code-review", "Prompt": "review"})),
            ("generate_image", json!({"ImageName": "flow", "Prompt": "a flow", "ImagePaths": ["/w/x.png"]})),
            ("run_command", json!({"CommandLine": "make", "WaitMsBeforeAsync": 500, "IsDaemon": false})),
            ("read_file", json!({"Path": "/w/a.rs", "StartLine": 1, "EndLine": 40})),
            ("exit_plan_mode", json!({"plan": "1. a"})),
        ]
    }

    /// A conversation in the full log's shape: long texts, and calls with every kind of argument
    /// (`full_calls`), each with its result, then a structured final result.
    fn full_format_records() -> Vec<Value> {
        let mut records = long_records();
        let calls: Vec<Value> = full_calls().into_iter().map(|(name, args)| json!({"name": name, "args": args})).collect();
        let count = calls.len();
        records.push(json!({"step_index": 5, "type": "USER_INPUT", "content": "<USER_REQUEST>now the rest</USER_REQUEST>"}));
        records.push(json!({"step_index": 6, "type": "PLANNER_RESPONSE", "model": "gemini-3-pro", "thinking": "**Doing it all**", "tool_calls": calls}));
        for i in 0..count {
            records.push(json!({"step_index": 7 + i, "type": "GENERIC", "status": "DONE", "content": format!("Created At: x\nCompleted At: y\nresult {i}")}));
        }
        records.push(json!({"step_index": 7 + count, "type": "PLANNER_RESPONSE", "tool_calls": [{"name": "finish", "args": {"result": {"cases": [1, 2], "batch_id": "b1"}}}]}));
        records
    }

    /// The full log keeps tool arguments as JSON values (strings, numbers, lists, objects) where the
    /// compact one JSON-encodes each into a string: a call reads the same from either.
    #[test]
    fn tool_arguments_read_the_same_from_either_log() {
        let calls = full_calls();
        for (name, full) in &calls {
            let from_full = agy_tool(name, Some(full), true);
            assert_eq!(from_full, agy_tool(name, Some(&encode_args(full)), false), "{name} {full}");
            assert!(!from_full.detail.is_empty(), "{name}: {from_full:?}");
        }
        // What the calls mean, read from the full log's values.
        let tool = |i: usize| agy_tool(calls[i].0, Some(&calls[i].1), true);
        let lines = |t: Tool| t.file_changes.unwrap()[0].hunks.iter().flat_map(|h| h.lines.clone()).collect::<Vec<_>>();
        assert_eq!(lines(tool(0)), ["-x", "+y", "-\"q\"", "+\"r\""]);
        assert_eq!(lines(tool(1)), ["-    indented()", "+    changed()"]);
        assert_eq!(lines(tool(2)), ["-\"a\": 1, \"b\"", "+\"a\": 2, \"b\""], "a value that looks JSON-encoded is the value");
        assert_eq!((tool(6).name, tool(6).detail), ("mcp_docs.search".to_string(), "login".to_string()));
        assert_eq!(tool(7).detail, "30s 后 · check CI");
        assert_eq!(tool(5).todos.unwrap().len(), 2);
        // A structured result: its JSON.
        let finish = agy_tool("finish", Some(&json!({"result": {"cases": [1], "batch_id": "b1"}})), true);
        assert_eq!(finish.output.as_deref(), Some(r#"{"batch_id":"b1","cases":[1]}"#));
        let finish = agy_tool("finish", Some(&json!({"result": "{\"batch_id\":\"b1\"}"})), false);
        assert_eq!(finish.output.as_deref(), Some(r#"{"batch_id":"b1"}"#));
    }

    fn long_lines(pairs: usize) -> Vec<String> {
        long_lines_with(pairs, 0)
    }

    /// `pairs` prompts and answers, each with a command whose output has `output_bytes` more bytes.
    fn long_lines_with(pairs: usize, output_bytes: usize) -> Vec<String> {
        let mut lines = vec![];
        let filler = "x".repeat(output_bytes);
        for i in 0..pairs {
            lines.push(json!({"type": "USER_INPUT", "content": format!("<USER_REQUEST>Step {i}</USER_REQUEST>")}).to_string());
            lines.push(json!({"type": "PLANNER_RESPONSE", "thinking": format!("think {i}"),
                              "tool_calls": [{"name": "run_command", "args": {"CommandLine": format!("make {i}")}}]}).to_string());
            lines.push(json!({"type": "GENERIC", "status": "DONE", "content": format!("Command exited with code 0.\n\nCommand output:\nok {i}{filler}")}).to_string());
            lines.push(json!({"type": "PLANNER_RESPONSE", "content": format!("Answer {i}")}).to_string());
        }
        lines
    }

    #[test]
    fn the_end_holds_the_latest_turns_and_pages_read_back_to_the_start() {
        let dir = scratch("pages");
        let log = logs_dir(&dir).join("transcript.jsonl");
        let lines = long_lines(60);
        write_lines(&log, &lines);
        let at = offsets(&lines);
        let end = agy_end(&log);
        assert_eq!(end.turns.len(), MAX_RETURNED_TURNS_FOR_TESTS);
        // 120 turns: the end keeps the latest 80, starting at the 21st prompt.
        assert_eq!(end.earlier_offset, Some(at[80]));
        assert_eq!(end.turns[0].id, format!("agy-u-{}", at[80] + 1));
        let page = agy_earlier(&log, end.earlier_offset.unwrap());
        assert_eq!(page.earlier_offset, None, "the page reaches the log's start");
        assert_eq!(page.turns.len(), 40);
        assert_eq!(page.turns[0].id, format!("agy-u-{}", at[0] + 1));
        assert_eq!(page.turns[39].steps.last().and_then(|s| s.text.as_deref()), Some("Answer 19"));
        assert_eq!(page.turns[39].steps[1].tool.as_ref().and_then(|t| t.output.as_deref()), Some("ok 19"));

        // A window that starts inside an answer names it after the window (`finishedLog`).
        let window = read_window(&log, 200, None, None).unwrap();
        assert!(window.truncated);
        let head = fold_window(&window, false);
        assert_eq!(head.turns[0].id, "agy-a-head");
        let window = read_window(&log, 200, Some(at[3]), None).unwrap();
        let head = fold_window(&window, false);
        assert_eq!(head.turns[0].id, format!("agy-a-head-{}", window.records[0].offset));
        assert_eq!(head.earlier_offset, Some(window.records[0].offset));
    }

    const MAX_RETURNED_TURNS_FOR_TESTS: usize = super::super::MAX_RETURNED_TURNS;

    #[test]
    fn texts_are_read_as_deck_reads_them() {
        assert_eq!(strip_user_request_tags("  <USER_REQUEST>\n hi \n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"), "hi");
        assert_eq!(strip_user_request_tags("plain words\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"), "plain words");
        assert_eq!(strip_user_request_tags("<USER_REQUEST>cut off"), "cut off");
        assert_eq!(command_result("Command exited with code -1.\n\nCommand output:\n boom \n"), (Some(-1), "boom".to_string()));
        assert_eq!(command_result("Command exited with code 3."), (Some(3), String::new()));
        assert_eq!(command_result("just text"), (None, "just text".to_string()));
        assert_eq!(unwrap_json_string_literal(" \"a\\nb\" "), "a\nb");
        assert_eq!(unwrap_json_string_literal("\"broken\\\""), "broken\\");
        assert!(reasoning_is_narration("**Title**\n\nbody", None, false));
        assert!(!reasoning_is_narration("**Title**\n\nbody", None, true));
        assert!(!reasoning_is_narration("**a**b**", None, false));
        assert!(!reasoning_is_narration("plain", Some("claude-x"), false));
        assert!(reasoning_is_narration("plain", Some("Gemini-3"), false));
        assert_eq!(file_uri_path("file:///Users/a%20b/x.png"), "/Users/a b/x.png");
        assert_eq!(file_uri_path("file://localhost/tmp/x.png"), "/tmp/x.png");
        assert_eq!(task_finishes("no messages here"), vec![]);
        let tool = agy_tool("edit_file", Some(&json!({"TargetFile": "\"/a.rs\"", "Edits": "[{\"Target\":\"x\",\"Replacement\":\"y\"}]"})), false);
        assert_eq!(tool.file_changes.unwrap()[0].hunks[0].lines, ["-x", "+y"]);
        let tool = agy_tool("edit_file", Some(&json!({"CommandLine": "\"no path\""})), false);
        assert_eq!((tool.detail.as_str(), tool.file_changes), ("no path", None));
        let tool = agy_tool("update_steps", Some(&json!({"steps": [{"title": "A", "status": "done"}, {"status": "x"}]})), false);
        assert_eq!((tool.detail.as_str(), tool.todos.unwrap().len()), ("2 个步骤", 1));
        assert_eq!(agy_tool("call_mcp_tool", Some(&json!({"ToolName": "\"t\""})), false).name, "mcp_t");
        assert_eq!(agy_tool("invoke_subagent", None, false).detail, "子代理");
    }

    /// Each turn as Deck shows it (`steps_of` in `scripts/web-deck.py`): the summary fields of a turn
    /// with steps (`tools`, `thinking`) left out, as on the wire, and no empty `images`.
    fn shown(turns: &Value) -> Vec<Value> {
        turns
            .as_array()
            .unwrap()
            .iter()
            .map(|t| {
                let mut t = t.clone();
                let o = t.as_object_mut().unwrap();
                o.remove("at");
                if o.get("steps").and_then(Value::as_array).is_some_and(|s| !s.is_empty()) {
                    o.remove("tools");
                    o.remove("thinking");
                }
                if o.get("images").and_then(Value::as_array).is_some_and(|i| i.is_empty()) {
                    o.remove("images");
                }
                t
            })
            .collect()
    }

    fn assert_same_turns(mine: &Value, deck: &Value, what: &str) {
        let (mine, deck) = (shown(mine), shown(deck));
        for (i, (m, d)) in mine.iter().zip(deck.iter()).enumerate() {
            assert_eq!(m, d, "{what}: turn {i} differs");
        }
        assert_eq!(mine.len(), deck.len(), "{what}: turn count");
    }

    /// The server reads Antigravity transcripts as Fugue Agents does. Writes the fixture logs to
    /// `$AGY_PARITY_DIR` (default: `<temp>/fugue-deck-agy-parity`) and compares the server's reading
    /// of each with Deck's own, `<log>.deck.json` (and `<log>.deck-earlier.json`, the page before
    /// the end), which `DeckWebAntigravityProbeTests` writes beside the log:
    ///
    /// ```text
    /// FUGUE_DECK_PARITY_AGY_LOGS=<log>,<log>,… swift test --filter DeckWebAntigravityProbeTests
    /// ```
    ///
    /// A log without Deck's reading beside it is listed and skipped; `AGY_PARITY_REQUIRE=1` fails then.
    #[test]
    fn transcripts_read_as_deck_reads_them() {
        let root = std::env::var_os("AGY_PARITY_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| std::env::temp_dir().join("fugue-deck-agy-parity"));
        let mut logs = vec![];
        let inline = root.join("inline");
        let log = logs_dir(&inline).join("transcript.jsonl");
        write_lines(&log, &fixture_lines(&inline, "/work/demo"));
        logs.push(log);
        let long = root.join("long");
        let log = logs_dir(&long).join("transcript_full.jsonl");
        write_lines(&log, &long_lines(60));
        logs.push(log);
        // A conversation agy wrote twice, named by the compact log's path: read from the full one.
        let both = root.join("both");
        write_agy_logs(&logs_dir(&both), &full_format_records(), true, true);
        logs.push(logs_dir(&both).join(COMPACT));
        // Longer than the end window (4 MB): the window starts inside the log, in 1 MB steps.
        let huge = root.join("huge");
        let log = logs_dir(&huge).join("transcript.jsonl");
        write_lines(&log, &long_lines_with(500, 12_000));
        logs.push(log);
        // The browser harness's fixture (`scripts/web-deck-fixtures/agy.py`), when Python runs here.
        let script = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../scripts/web-deck-fixtures/agy.py");
        let home = root.join("py-home");
        let made = std::process::Command::new("python3")
            .arg("-I")
            .arg(&script)
            .arg(&home)
            .arg("/work/demo")
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()));
        match made {
            Some(log) => logs.push(log),
            None => eprintln!("agy parity: {} did not run", script.display()),
        }
        let mut missing = vec![];
        for log in &logs {
            let deck_file = PathBuf::from(format!("{}.deck.json", log.display()));
            let Ok(text) = std::fs::read_to_string(&deck_file) else {
                missing.push(log.display().to_string());
                continue;
            };
            let deck: Value = serde_json::from_str(&text).unwrap();
            let end = agy_end(log);
            assert_same_turns(&Value::Array(wire(&end)), &deck, &log.display().to_string());
            let earlier_file = PathBuf::from(format!("{}.deck-earlier.json", log.display()));
            if let Ok(text) = std::fs::read_to_string(&earlier_file) {
                let deck: Value = serde_json::from_str(&text).unwrap();
                assert_eq!(end.earlier_offset, deck["before"].as_u64(), "{}: where the end starts", log.display());
                let page = agy_earlier(log, end.earlier_offset.unwrap());
                assert_same_turns(&Value::Array(wire(&page)), &deck["turns"], &format!("{} (earlier page)", log.display()));
                assert_eq!(page.earlier_offset, deck["earlier_offset"].as_u64(), "{}: the page's earlier_offset", log.display());
            } else {
                assert_eq!(end.earlier_offset, None, "{}: Deck's reading has no earlier page", log.display());
            }
            eprintln!("agy parity: {} equals Deck's reading", log.display());
        }
        if !missing.is_empty() {
            let msg = format!("agy parity: no Deck reading yet; run FUGUE_DECK_PARITY_AGY_LOGS={} swift test --filter DeckWebAntigravityProbeTests", missing.join(","));
            assert!(std::env::var_os("AGY_PARITY_REQUIRE").is_none(), "{msg}");
            eprintln!("{msg}");
        }
    }
}
