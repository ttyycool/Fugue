//! Agents' to-do lists (plans): what each agent's own records say, folded into one list, and the
//! tracker that turns successive lists into the published [`TodoList`] with when each item
//! reached its status.
//!
//! Sources and their semantics (real shapes in `tests/todo_fixtures.rs`):
//!
//! | Agent | Record | Semantics |
//! |---|---|---|
//! | Claude Code | `tool_use` `TodoWrite` `{todos:[{content, status, activeForm}]}` | replaces the list |
//! | Claude Code | `TaskCreate {subject, activeForm?}` → result `Task #N created…`; `TaskUpdate {taskId, status?, subject?, activeForm?}`; `TaskList` result `{tasks:[…]}` | merged by task id; `deleted` removes |
//! | Codex / TRAE | `function_call` `update_plan` (JSON `arguments`), or `tools.update_plan({…})` inside a code-mode `exec` call (a JS object literal), or an `event_msg` `plan_update` | replaces the plan |
//! | Cursor | `tool-call` `TodoWrite {merge, todos:[{id, content?, status}]}` (or wrapped in `CallDynamicTool {namespace:"cursor", toolName:"TodoWrite", arguments}`) | `merge:false` replaces, `merge:true` updates by id and appends new ids |
//! | Cursor | `tool-result` "Here are the latest contents of your todo list: - **STATUS**: text (id: x)" | the whole list after the call: wins |
//! | Antigravity (`agy`) | transcript `PLANNER_RESPONSE` `tool_calls` `update_steps {steps:[{title, status?}]}` (`steps` a JSON string in the compact transcript) | replaces the list; `done` is completed, `skipped`/`failed` cancelled, no status pending |
//!
//! A [`TodoFold`] reads one session's records; a new session (another log) starts a new fold.

use fugue_protocol::{
    TodoChange, TodoItem, TodoList, TodoSource, TodoStatus, TODO_HISTORY_MAX, TODO_MAX_ITEMS,
    TODO_TEXT_MAX_CHARS,
};
use serde_json::Value;
use std::collections::HashMap;

/// One item as the agent's record gives it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TodoEntry {
    pub id: Option<String>,
    pub text: String,
    pub active_text: Option<String>,
    pub status: TodoStatus,
}

/// The list an agent's records amount to now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TodoSnapshot {
    pub source: TodoSource,
    pub items: Vec<TodoEntry>,
    pub explanation: Option<String>,
}

/// A Claude Code task call waiting for its result.
#[derive(Debug, Clone)]
enum PendingTaskCall {
    Create {
        subject: String,
        active_text: Option<String>,
    },
    Update(Value),
}

/// One session's records folded into its current list.
#[derive(Debug, Clone, Default)]
pub struct TodoFold {
    snapshot: Option<TodoSnapshot>,
    pending_tasks: HashMap<String, PendingTaskCall>,
    /// Bumped on every change, so a reader can tell cheaply whether to publish.
    generation: u64,
}

fn str_field<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(|x| x.as_str())
}

/// A string or number field as text (task ids are numbers in some versions).
fn id_field(v: &Value, key: &str) -> Option<String> {
    match v.get(key)? {
        Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn non_empty(s: Option<&str>) -> Option<String> {
    s.map(str::trim).filter(|s| !s.is_empty()).map(String::from)
}

impl TodoFold {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn snapshot(&self) -> Option<&TodoSnapshot> {
        self.snapshot.as_ref()
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Forgets the session (a new one comes next).
    pub fn clear(&mut self) {
        if self.snapshot.is_some() {
            self.generation += 1;
        }
        self.snapshot = None;
        self.pending_tasks.clear();
    }

    fn set(&mut self, next: Option<TodoSnapshot>) {
        // An empty list is no list: the agent cleared it.
        let next = next.filter(|s| !s.items.is_empty());
        if next != self.snapshot {
            self.snapshot = next;
            self.generation += 1;
        }
    }

    /// The whole list, replacing what was there.
    pub fn replace(
        &mut self,
        source: TodoSource,
        items: Vec<TodoEntry>,
        explanation: Option<String>,
    ) {
        self.set(Some(TodoSnapshot {
            source,
            items,
            explanation,
        }));
    }

    /// Items updated by id; unknown ids are appended. Items without an id are appended.
    pub fn merge(&mut self, source: TodoSource, updates: Vec<PartialEntry>) {
        let mut next = match &self.snapshot {
            Some(s) if s.source == source => s.clone(),
            _ => TodoSnapshot {
                source,
                items: Vec::new(),
                explanation: None,
            },
        };
        for u in updates {
            let found =
                u.id.as_ref()
                    .and_then(|id| next.items.iter_mut().find(|e| e.id.as_ref() == Some(id)));
            match found {
                Some(e) => {
                    if let Some(text) = u.text {
                        e.text = text;
                    }
                    if u.active_text.is_some() {
                        e.active_text = u.active_text;
                    }
                    if let Some(status) = u.status {
                        e.status = status;
                    }
                }
                None => {
                    let Some(text) = u.text.or_else(|| u.id.clone()) else {
                        continue;
                    };
                    next.items.push(TodoEntry {
                        id: u.id,
                        text,
                        active_text: u.active_text,
                        status: u.status.unwrap_or(TodoStatus::Pending),
                    });
                }
            }
        }
        self.set(Some(next));
    }

    // MARK: Claude Code

    /// One Claude Code log record (not a subagent's: the caller skips `isSidechain`).
    pub fn feed_claude(&mut self, record: &Value) {
        let content = record
            .pointer("/message/content")
            .and_then(|c| c.as_array());
        match str_field(record, "type") {
            Some("assistant") => {
                for block in content.into_iter().flatten() {
                    if str_field(block, "type") != Some("tool_use") {
                        continue;
                    }
                    let input = block.get("input").unwrap_or(&Value::Null);
                    let call_id = str_field(block, "id").unwrap_or("").to_string();
                    match str_field(block, "name") {
                        Some("TodoWrite") => self.claude_todowrite(input),
                        Some("TaskCreate") if !call_id.is_empty() => {
                            if let Some(subject) = non_empty(str_field(input, "subject")) {
                                self.pending_tasks.insert(
                                    call_id,
                                    PendingTaskCall::Create {
                                        subject,
                                        active_text: non_empty(str_field(input, "activeForm")),
                                    },
                                );
                            }
                        }
                        Some("TaskUpdate") if !call_id.is_empty() => {
                            self.pending_tasks
                                .insert(call_id, PendingTaskCall::Update(input.clone()));
                        }
                        _ => {}
                    }
                }
            }
            Some("user") => {
                let results: Vec<&Value> = content
                    .into_iter()
                    .flatten()
                    .filter(|b| str_field(b, "type") == Some("tool_result"))
                    .collect();
                let single = results.len() == 1;
                for result in results {
                    let call_id = str_field(result, "tool_use_id").unwrap_or("");
                    let failed = result.get("is_error").and_then(|v| v.as_bool()) == Some(true);
                    // `toolUseResult` is the structured result of a record's only tool result.
                    let structured = if single {
                        record.get("toolUseResult")
                    } else {
                        None
                    };
                    let text = tool_result_text(result);
                    if let Some(call) = self.pending_tasks.remove(call_id) {
                        if !failed {
                            self.claude_task_result(call, structured, &text);
                        }
                    } else if !failed {
                        if let Some(tasks) = structured
                            .and_then(|s| s.get("tasks"))
                            .and_then(|t| t.as_array())
                        {
                            self.claude_task_list(tasks);
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn claude_todowrite(&mut self, input: &Value) {
        let Some(todos) = input.get("todos").and_then(|t| t.as_array()) else {
            return;
        };
        let items = todos
            .iter()
            .filter_map(|t| {
                Some(TodoEntry {
                    id: id_field(t, "id"),
                    text: non_empty(str_field(t, "content"))?,
                    active_text: non_empty(str_field(t, "activeForm")),
                    status: status_of(t),
                })
            })
            .collect();
        self.replace(TodoSource::ClaudeTodowrite, items, None);
    }

    fn claude_task_result(
        &mut self,
        call: PendingTaskCall,
        structured: Option<&Value>,
        text: &str,
    ) {
        match call {
            PendingTaskCall::Create {
                subject,
                active_text,
            } => {
                let id = structured
                    .and_then(|s| s.get("task"))
                    .and_then(|t| id_field(t, "id"))
                    .or_else(|| structured.and_then(|s| id_field(s, "taskId")))
                    .or_else(|| task_number_after(text, "Task #"));
                self.merge(
                    TodoSource::ClaudeTasks,
                    vec![PartialEntry {
                        id,
                        text: Some(subject),
                        active_text,
                        status: Some(TodoStatus::Pending),
                    }],
                );
            }
            PendingTaskCall::Update(input) => {
                let Some(id) = id_field(&input, "taskId") else {
                    return;
                };
                let status_word = str_field(&input, "status").unwrap_or("");
                if status_word == "deleted" {
                    if let Some(s) = &self.snapshot {
                        if s.source == TodoSource::ClaudeTasks {
                            let mut next = s.clone();
                            next.items.retain(|e| e.id.as_deref() != Some(id.as_str()));
                            self.set(Some(next));
                        }
                    }
                    return;
                }
                // An update of a task created before the log the server read: its subject is
                // all that names it.
                self.merge(
                    TodoSource::ClaudeTasks,
                    vec![PartialEntry {
                        text: non_empty(str_field(&input, "subject")),
                        active_text: non_empty(str_field(&input, "activeForm")),
                        status: TodoStatus::parse(status_word),
                        id: Some(id),
                    }],
                );
            }
        }
    }

    /// A `TaskList` result: the whole list as Claude Code has it.
    fn claude_task_list(&mut self, tasks: &[Value]) {
        let known: HashMap<String, TodoEntry> = self
            .snapshot
            .iter()
            .filter(|s| s.source == TodoSource::ClaudeTasks)
            .flat_map(|s| s.items.iter())
            .filter_map(|e| Some((e.id.clone()?, e.clone())))
            .collect();
        let items = tasks
            .iter()
            .filter_map(|t| {
                let id = id_field(t, "id");
                let old = id.as_ref().and_then(|id| known.get(id));
                let text =
                    non_empty(str_field(t, "subject")).or_else(|| old.map(|o| o.text.clone()))?;
                Some(TodoEntry {
                    active_text: non_empty(str_field(t, "activeForm"))
                        .or_else(|| old.and_then(|o| o.active_text.clone())),
                    status: status_of(t),
                    id,
                    text,
                })
            })
            .collect();
        self.replace(TodoSource::ClaudeTasks, items, None);
    }

    // MARK: Codex / TRAE

    /// One Codex or TRAE rollout record.
    pub fn feed_codex(&mut self, record: &Value) {
        let Some(payload) = record.get("payload") else {
            return;
        };
        let kind = str_field(payload, "type");
        let args: Option<Value> = match (str_field(record, "type"), kind) {
            (Some("response_item"), Some("function_call"))
                if str_field(payload, "name") == Some("update_plan") =>
            {
                match payload.get("arguments") {
                    Some(Value::String(raw)) => serde_json::from_str(raw).ok(),
                    Some(v @ Value::Object(_)) => Some(v.clone()),
                    _ => None,
                }
            }
            // Code mode: the model calls `tools.update_plan({...})` inside a script.
            (Some("response_item"), Some("custom_tool_call")) => str_field(payload, "input")
                .and_then(|script| update_plan_calls_in_script(script).pop()),
            (Some("event_msg"), Some("plan_update")) => Some(payload.clone()),
            _ => None,
        };
        let Some(args) = args else { return };
        let Some(plan) = args.get("plan").and_then(|p| p.as_array()) else {
            return;
        };
        let items = plan
            .iter()
            .filter_map(|step| {
                Some(TodoEntry {
                    id: None,
                    text: non_empty(str_field(step, "step"))?,
                    active_text: None,
                    status: status_of(step),
                })
            })
            .collect();
        let explanation = non_empty(str_field(&args, "explanation")).map(|e| one_line(&e));
        self.replace(TodoSource::CodexPlan, items, explanation);
    }

    // MARK: Cursor

    /// One Cursor `store.db` message blob (JSON: `{role, content:[…]}`).
    pub fn feed_cursor(&mut self, blob: &Value) {
        let Some(content) = blob.get("content").and_then(|c| c.as_array()) else {
            return;
        };
        for part in content {
            let tool = str_field(part, "toolName").unwrap_or("");
            match str_field(part, "type") {
                Some("tool-call") => {
                    let args = part.get("args").unwrap_or(&Value::Null);
                    let todo_args = match tool {
                        "TodoWrite" => Some(args),
                        "CallDynamicTool" if str_field(args, "toolName") == Some("TodoWrite") => {
                            args.get("arguments")
                        }
                        _ => None,
                    };
                    if let Some(args) = todo_args {
                        self.cursor_todowrite(args);
                    }
                }
                Some("tool-result") if tool == "TodoWrite" || tool == "CallDynamicTool" => {
                    if let Some(items) = part
                        .get("result")
                        .and_then(|r| r.as_str())
                        .and_then(parse_cursor_todo_result)
                    {
                        self.replace(TodoSource::CursorTodos, items, None);
                    }
                }
                _ => {}
            }
        }
    }

    // MARK: Antigravity

    /// One Antigravity transcript record (`transcript_full.jsonl` or `transcript.jsonl`): a model
    /// step's `update_steps` call replaces the list. Applied on the call, as Fugue Agents shows
    /// it: results carry no call id (they pair with calls by order), and the call is the list
    /// agy shows.
    pub fn feed_agy(&mut self, record: &Value) {
        if str_field(record, "type").is_some_and(|t| t != "PLANNER_RESPONSE") {
            return;
        }
        let Some(calls) = record.get("tool_calls").and_then(|c| c.as_array()) else {
            return;
        };
        let Some(steps) = calls
            .iter()
            .filter(|c| str_field(c, "name") == Some("update_steps"))
            .filter_map(|c| agy_steps(c.get("args")?))
            .last()
        else {
            return;
        };
        let items = steps
            .iter()
            .filter_map(|step| {
                Some(TodoEntry {
                    id: None,
                    text: non_empty(str_field(step, "title"))?,
                    active_text: None,
                    status: agy_status(str_field(step, "status")),
                })
            })
            .collect();
        self.replace(TodoSource::AgySteps, items, None);
    }

    fn cursor_todowrite(&mut self, args: &Value) {
        let Some(todos) = args.get("todos").and_then(|t| t.as_array()) else {
            return;
        };
        let merge = args.get("merge").and_then(|m| m.as_bool()) == Some(true);
        let updates: Vec<PartialEntry> = todos
            .iter()
            .map(|t| PartialEntry {
                id: id_field(t, "id"),
                text: non_empty(str_field(t, "content")),
                active_text: None,
                status: str_field(t, "status").and_then(TodoStatus::parse),
            })
            .collect();
        if merge {
            self.merge(TodoSource::CursorTodos, updates);
        } else {
            let items = updates
                .into_iter()
                .filter_map(|u| {
                    Some(TodoEntry {
                        text: u.text.or_else(|| u.id.clone())?,
                        id: u.id,
                        active_text: None,
                        status: u.status.unwrap_or(TodoStatus::Pending),
                    })
                })
                .collect();
            self.replace(TodoSource::CursorTodos, items, None);
        }
    }
}

/// An item update: what the record gives, the rest kept.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PartialEntry {
    pub id: Option<String>,
    pub text: Option<String>,
    pub active_text: Option<String>,
    pub status: Option<TodoStatus>,
}

/// `update_steps`'s `steps`: an array of objects, or that array as a JSON string (the compact
/// transcript; the arguments may also be a JSON string).
fn agy_steps(args: &Value) -> Option<Vec<Value>> {
    let parsed;
    let args = match args {
        Value::String(raw) => {
            parsed = serde_json::from_str::<Value>(raw).ok()?;
            &parsed
        }
        other => other,
    };
    let steps = match args.get("steps")? {
        Value::String(raw) => serde_json::from_str::<Value>(raw).ok()?,
        other => other.clone(),
    };
    match steps {
        Value::Array(list) => Some(list.into_iter().filter(Value::is_object).collect()),
        _ => None,
    }
}

/// An `update_steps` status: `done`, `in_progress`, `pending` (also when absent), `skipped` and
/// `failed` (a step that will not be done: cancelled, so the list can finish). Unknown words are
/// pending.
fn agy_status(word: Option<&str>) -> TodoStatus {
    let Some(word) = word else {
        return TodoStatus::Pending;
    };
    if word.trim().eq_ignore_ascii_case("failed") {
        return TodoStatus::Cancelled;
    }
    TodoStatus::parse(word).unwrap_or(TodoStatus::Pending)
}

fn status_of(item: &Value) -> TodoStatus {
    str_field(item, "status")
        .and_then(TodoStatus::parse)
        .unwrap_or(TodoStatus::Pending)
}

fn tool_result_text(result: &Value) -> String {
    match result.get("content") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(parts)) => parts
            .iter()
            .filter_map(|p| str_field(p, "text"))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// The number after `marker` (`Task #12 created successfully` → `12`).
fn task_number_after(text: &str, marker: &str) -> Option<String> {
    let rest = &text[text.find(marker)? + marker.len()..];
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    (!digits.is_empty()).then_some(digits)
}

fn one_line(text: &str) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    cut(line, TODO_TEXT_MAX_CHARS)
}

fn cut(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out: String = text.chars().take(max_chars).collect();
    out.push('…');
    out
}

/// Cursor's TodoWrite result: the whole list after the call, one `- **STATUS**: text (id: x)` line
/// per item, after "Here are the latest contents of your todo list:".
pub fn parse_cursor_todo_result(text: &str) -> Option<Vec<TodoEntry>> {
    const HEADER: &str = "contents of your todo list:";
    let start = text.find(HEADER)? + HEADER.len();
    let mut items = Vec::new();
    for line in text[start..].lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Some(rest) = line.strip_prefix("- **") else {
            break;
        };
        let Some((word, rest)) = rest.split_once("**:") else {
            break;
        };
        let Some(status) = TodoStatus::parse(word) else {
            break;
        };
        let rest = rest.trim();
        let (text, id) = match rest.rsplit_once(" (id: ") {
            Some((text, id)) if id.ends_with(')') => (
                text.trim(),
                Some(id.trim_end_matches(')').trim().to_string()),
            ),
            _ => (rest, None),
        };
        if text.is_empty() {
            continue;
        }
        items.push(TodoEntry {
            id: id.filter(|i| !i.is_empty()),
            text: text.to_string(),
            active_text: None,
            status,
        });
    }
    // "Here are the latest contents of your todo list:" with nothing after: the list is empty.
    Some(items)
}

// MARK: - Code-mode scripts

/// The argument objects of every `tools.update_plan({...})` call in a code-mode script, in order.
/// Arguments that are not plain literals (variables, expressions) are skipped.
pub fn update_plan_calls_in_script(script: &str) -> Vec<Value> {
    const CALL: &str = "update_plan(";
    let mut out = Vec::new();
    let mut from = 0;
    while let Some(pos) = script[from..].find(CALL) {
        let start = from + pos + CALL.len();
        from = start;
        let mut parser = JsLiteral {
            src: script[start..].as_bytes(),
            text: &script[start..],
            pos: 0,
        };
        if let Some(value) = parser.value() {
            if value.is_object() {
                out.push(value);
            }
        }
    }
    out
}

/// A parser of JavaScript literals (objects with bare or quoted keys, arrays, strings in any
/// quotes, numbers, true/false/null, trailing commas) into JSON values. Anything else fails.
struct JsLiteral<'a> {
    src: &'a [u8],
    text: &'a str,
    pos: usize,
}

impl JsLiteral<'_> {
    const MAX_DEPTH: usize = 32;

    fn value(&mut self) -> Option<Value> {
        self.value_at(0)
    }

    fn skip_ws(&mut self) {
        while let Some(&c) = self.src.get(self.pos) {
            if c.is_ascii_whitespace() {
                self.pos += 1;
            } else if self.src[self.pos..].starts_with(b"//") {
                while self.src.get(self.pos).is_some_and(|&c| c != b'\n') {
                    self.pos += 1;
                }
            } else if self.src[self.pos..].starts_with(b"/*") {
                match self.text[self.pos + 2..].find("*/") {
                    Some(end) => self.pos += 2 + end + 2,
                    None => self.pos = self.src.len(),
                }
            } else {
                break;
            }
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.src.get(self.pos).copied()
    }

    fn value_at(&mut self, depth: usize) -> Option<Value> {
        if depth > Self::MAX_DEPTH {
            return None;
        }
        match self.peek()? {
            b'{' => {
                self.pos += 1;
                let mut map = serde_json::Map::new();
                loop {
                    match self.peek()? {
                        b'}' => {
                            self.pos += 1;
                            return Some(Value::Object(map));
                        }
                        b'"' | b'\'' => {
                            let key = self.string()?;
                            map.insert(key, self.after_key(depth)?);
                        }
                        c if c == b'_' || c == b'$' || c.is_ascii_alphabetic() => {
                            let start = self.pos;
                            while self.src.get(self.pos).is_some_and(|&c| {
                                c == b'_' || c == b'$' || c.is_ascii_alphanumeric()
                            }) {
                                self.pos += 1;
                            }
                            let key = self.text[start..self.pos].to_string();
                            map.insert(key, self.after_key(depth)?);
                        }
                        _ => return None,
                    }
                    match self.peek()? {
                        b',' => self.pos += 1,
                        b'}' => {}
                        _ => return None,
                    }
                }
            }
            b'[' => {
                self.pos += 1;
                let mut items = Vec::new();
                loop {
                    if self.peek()? == b']' {
                        self.pos += 1;
                        return Some(Value::Array(items));
                    }
                    items.push(self.value_at(depth + 1)?);
                    match self.peek()? {
                        b',' => self.pos += 1,
                        b']' => {}
                        _ => return None,
                    }
                }
            }
            b'"' | b'\'' | b'`' => self.string().map(Value::String),
            c if c == b'-' || c.is_ascii_digit() => {
                let start = self.pos;
                self.pos += 1;
                while self.src.get(self.pos).is_some_and(|&c| {
                    c.is_ascii_digit() || matches!(c, b'.' | b'e' | b'E' | b'+' | b'-')
                }) {
                    self.pos += 1;
                }
                let n: f64 = self.text[start..self.pos].parse().ok()?;
                serde_json::Number::from_f64(n).map(Value::Number)
            }
            _ => {
                for (word, value) in [
                    ("true", Value::Bool(true)),
                    ("false", Value::Bool(false)),
                    ("null", Value::Null),
                    ("undefined", Value::Null),
                ] {
                    if self.text[self.pos..].starts_with(word) {
                        self.pos += word.len();
                        return Some(value);
                    }
                }
                None
            }
        }
    }

    fn after_key(&mut self, depth: usize) -> Option<Value> {
        if self.peek()? != b':' {
            return None;
        }
        self.pos += 1;
        self.value_at(depth + 1)
    }

    /// A quoted string at `pos` (the quote included); a template literal only without `${`.
    fn string(&mut self) -> Option<String> {
        let quote = *self.src.get(self.pos)?;
        self.pos += 1;
        let mut out = String::new();
        loop {
            let rest = &self.text[self.pos..];
            let mut chars = rest.chars();
            let c = chars.next()?;
            self.pos += c.len_utf8();
            match c {
                c if c as u32 == quote as u32 => return Some(out),
                '$' if quote == b'`' && self.src.get(self.pos) == Some(&b'{') => return None,
                '\\' => {
                    let e = self.text[self.pos..].chars().next()?;
                    self.pos += e.len_utf8();
                    match e {
                        'n' => out.push('\n'),
                        't' => out.push('\t'),
                        'r' => out.push('\r'),
                        'b' => out.push('\u{8}'),
                        'f' => out.push('\u{c}'),
                        'v' => out.push('\u{b}'),
                        '0' => out.push('\0'),
                        '\n' => {}
                        'u' => {
                            let hex = if self.src.get(self.pos) == Some(&b'{') {
                                let end = self.text[self.pos..].find('}')?;
                                let h = &self.text[self.pos + 1..self.pos + end];
                                self.pos += end + 1;
                                h
                            } else {
                                let h = self.text.get(self.pos..self.pos + 4)?;
                                self.pos += 4;
                                h
                            };
                            let code = u32::from_str_radix(hex, 16).ok()?;
                            // A surrogate pair: `😀`.
                            if (0xD800..0xDC00).contains(&code)
                                && self.text[self.pos..].starts_with("\\u")
                            {
                                let low = self.text.get(self.pos + 2..self.pos + 6)?;
                                let low = u32::from_str_radix(low, 16).ok()?;
                                self.pos += 6;
                                let joined = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                                out.push(char::from_u32(joined)?);
                            } else {
                                out.push(char::from_u32(code).unwrap_or('\u{FFFD}'));
                            }
                        }
                        other => out.push(other),
                    }
                }
                '\n' if quote != b'`' => return None,
                other => out.push(other),
            }
        }
    }
}

// MARK: - Tracker

/// Successive lists of one block → the published [`TodoList`], with when each item reached its
/// status and the history of status changes (`block.todos`).
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct TodoTracker {
    session: Option<String>,
    list: Option<TodoList>,
    history: Vec<TodoChange>,
    rev: u64,
}

/// How an item is told from the others across updates: the agent's id, else its text.
fn item_key(id: &Option<String>, text: &str) -> String {
    match id {
        Some(id) => format!("id:{id}"),
        None => format!("text:{text}"),
    }
}

impl TodoTracker {
    pub fn list(&self) -> Option<&TodoList> {
        self.list.as_ref()
    }

    pub fn history(&self) -> &[TodoChange] {
        &self.history
    }

    /// Stamps the current list with the block's turn (the machine knows it only at commit).
    pub fn set_turn(&mut self, turn: u64) {
        if let Some(list) = &mut self.list {
            list.turn = turn;
        }
    }

    /// The session (log) the list comes from.
    pub fn session(&self) -> Option<&str> {
        self.session.as_deref()
    }

    /// No list any more, and a new session's history starts empty. True when it had one.
    pub fn clear(&mut self) -> bool {
        let had = self.list.is_some();
        self.list = None;
        self.history.clear();
        self.session = None;
        had
    }

    /// The list `session` amounts to now (None: it keeps none). True when the published list
    /// changed. A new session starts a new history; within one, an item that changes status, is
    /// added or is removed is recorded.
    pub fn update(
        &mut self,
        session: &str,
        snapshot: Option<&TodoSnapshot>,
        now_ms: i64,
        turn: u64,
    ) -> bool {
        if self.session.as_deref() != Some(session) {
            let had = self.list.is_some();
            self.list = None;
            self.history.clear();
            self.session = Some(session.to_string());
            if snapshot.is_none() {
                return had;
            }
        }
        let Some(snapshot) = snapshot else {
            if self.list.is_none() {
                return false;
            }
            if let Some(old) = self.list.take() {
                for item in old.items {
                    self.record(now_ms, turn, &item.id, &item.text, Some(item.status), None);
                }
            }
            return true;
        };

        let old: HashMap<String, TodoItem> = self
            .list
            .iter()
            .flat_map(|l| l.items.iter())
            .map(|i| (item_key(&i.id, &i.text), i.clone()))
            .collect();
        let first_read = self.list.is_none() && self.history.is_empty();
        let mut items = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for entry in snapshot.items.iter().take(TODO_MAX_ITEMS) {
            let text = cut(entry.text.trim(), TODO_TEXT_MAX_CHARS);
            let active_text = entry
                .active_text
                .as_deref()
                .map(|t| cut(t.trim(), TODO_TEXT_MAX_CHARS))
                .filter(|t| !t.is_empty());
            let key = item_key(&entry.id, &text);
            if !seen.insert(key.clone()) {
                continue;
            }
            let since_ms = match old.get(&key) {
                Some(prev) if prev.status == entry.status => prev.since_ms,
                Some(prev) => {
                    self.record(
                        now_ms,
                        turn,
                        &entry.id,
                        &text,
                        Some(prev.status),
                        Some(entry.status),
                    );
                    now_ms
                }
                None => {
                    if !first_read {
                        self.record(now_ms, turn, &entry.id, &text, None, Some(entry.status));
                    }
                    now_ms
                }
            };
            items.push(TodoItem {
                id: entry.id.clone(),
                text,
                active_text,
                status: entry.status,
                since_ms,
            });
        }
        for (key, prev) in &old {
            if !seen.contains(key) {
                self.record(now_ms, turn, &prev.id, &prev.text, Some(prev.status), None);
            }
        }

        let done = items
            .iter()
            .filter(|i| i.status == TodoStatus::Completed)
            .count() as u32;
        let total = items
            .iter()
            .filter(|i| i.status != TodoStatus::Cancelled)
            .count() as u32;
        let current = items
            .iter()
            .find(|i| i.status == TodoStatus::InProgress)
            .map(|i| i.active_text.clone().unwrap_or_else(|| i.text.clone()));
        let next = TodoList {
            items,
            done,
            total,
            current,
            explanation: snapshot.explanation.clone(),
            updated_ms: now_ms,
            source: snapshot.source.clone(),
            turn,
            rev: self.rev + 1,
        };
        let same = self.list.as_ref().is_some_and(|l| {
            l.items == next.items && l.explanation == next.explanation && l.source == next.source
        });
        if same {
            return false;
        }
        self.rev += 1;
        self.list = Some(next);
        true
    }

    fn record(
        &mut self,
        at_ms: i64,
        turn: u64,
        id: &Option<String>,
        text: &str,
        from: Option<TodoStatus>,
        to: Option<TodoStatus>,
    ) {
        self.history.push(TodoChange {
            at_ms,
            id: id.clone(),
            text: text.to_string(),
            from,
            to,
            turn,
        });
        if self.history.len() > TODO_HISTORY_MAX {
            let excess = self.history.len() - TODO_HISTORY_MAX;
            self.history.drain(..excess);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn js_literals_parse_like_json() {
        let v = update_plan_calls_in_script(
            r#"text(await tools.update_plan({explanation:'a "b"', plan:[{step:"x\n1",status:"completed"},{ "step": `y`, status: 'pending', },], n: -1.5e2, ok: true}));"#,
        );
        assert_eq!(v.len(), 1);
        assert_eq!(v[0]["explanation"], json!("a \"b\""));
        assert_eq!(v[0]["plan"][0]["step"], json!("x\n1"));
        assert_eq!(v[0]["plan"][1]["step"], json!("y"));
        assert_eq!(v[0]["n"], json!(-150.0));
        // Not a literal: skipped.
        assert!(update_plan_calls_in_script("tools.update_plan(plan)").is_empty());
        assert!(update_plan_calls_in_script("tools.update_plan({plan: steps.map(f)})").is_empty());
        assert!(update_plan_calls_in_script("tools.update_plan({plan:`${x}`})").is_empty());
        let unicode =
            update_plan_calls_in_script(r#"update_plan({plan:[{step:"下😀",status:"pending"}]})"#);
        assert_eq!(unicode[0]["plan"][0]["step"], json!("下😀"));
    }

    #[test]
    fn cursor_result_lines_parse_with_ids_in_the_text() {
        let items = parse_cursor_todo_result(
            "Successfully updated TODOs.\n\nHere are the latest contents of your todo list:\n- **COMPLETED**: a (b) (id: x)\n- **CANCELLED**: c (id: two words)\n- **IN_PROGRESS**: no id",
        )
        .unwrap();
        assert_eq!(items.len(), 3);
        assert_eq!(items[0].text, "a (b)");
        assert_eq!(items[0].id.as_deref(), Some("x"));
        assert_eq!(items[1].status, TodoStatus::Cancelled);
        assert_eq!(items[2].id, None);
    }

    #[test]
    fn agy_update_steps_in_every_shape_replace_the_list() {
        let record = |args: Value| {
            json!({"type": "PLANNER_RESPONSE",
                   "tool_calls": [{"name": "view_file", "args": {"AbsolutePath": "/w/a"}},
                                  {"name": "update_steps", "args": args}]})
        };
        let mut fold = TodoFold::new();
        // Steps as an array (the full transcript); every status agy writes.
        fold.feed_agy(&record(json!({"steps": [
            {"status": "done", "title": "A"}, {"status": "in_progress", "title": "B"},
            {"title": "C"}, {"status": "pending", "title": "D"}, {"status": "skipped", "title": "E"},
            {"status": "failed", "title": "F"}, {"status": "weird", "title": "G"}, {"status": "done"},
            {"status": "done", "title": "  "}]})));
        let snap = fold.snapshot().unwrap();
        assert_eq!(snap.source, TodoSource::AgySteps);
        let statuses: Vec<(&str, TodoStatus)> = snap
            .items
            .iter()
            .map(|e| (e.text.as_str(), e.status))
            .collect();
        assert_eq!(
            statuses,
            vec![
                ("A", TodoStatus::Completed),
                ("B", TodoStatus::InProgress),
                ("C", TodoStatus::Pending),
                ("D", TodoStatus::Pending),
                ("E", TodoStatus::Cancelled),
                ("F", TodoStatus::Cancelled),
                ("G", TodoStatus::Pending),
            ]
        );
        // Steps as a JSON string (the compact transcript), and the arguments as one.
        fold.feed_agy(&record(
            json!({"steps": "[{\"status\":\"done\",\"title\":\"A\"}]"}),
        ));
        assert_eq!(fold.snapshot().unwrap().items.len(), 1);
        fold.feed_agy(&record(json!(
            "{\"steps\":[{\"status\":\"in_progress\",\"title\":\"X\"}]}"
        )));
        assert_eq!(fold.snapshot().unwrap().items[0].text, "X");
        // Not a list, another record type, another tool: nothing changes.
        let generation = fold.generation();
        fold.feed_agy(&record(json!({"steps": "[{\"title\": \"cut…"})));
        fold.feed_agy(
            &json!({"type": "GENERIC", "tool_calls": [{"name": "update_steps",
            "args": {"steps": [{"title": "no"}]}}]}),
        );
        fold.feed_agy(
            &json!({"type": "PLANNER_RESPONSE", "tool_calls": [{"name": "run_command"}]}),
        );
        assert_eq!(fold.generation(), generation);
        // An empty list clears it.
        fold.feed_agy(&record(json!({"steps": []})));
        assert!(fold.snapshot().is_none());
    }

    #[test]
    fn the_tracker_keeps_since_for_unchanged_items_and_logs_changes() {
        let entry = |text: &str, status| TodoEntry {
            id: None,
            text: text.into(),
            active_text: None,
            status,
        };
        let snap = |items| TodoSnapshot {
            source: TodoSource::CodexPlan,
            items,
            explanation: None,
        };
        let mut t = TodoTracker::default();
        assert!(t.update(
            "s",
            Some(&snap(vec![
                entry("a", TodoStatus::InProgress),
                entry("b", TodoStatus::Pending)
            ])),
            100,
            1
        ));
        assert!(t.history().is_empty(), "the first read is not a change");
        assert!(!t.update(
            "s",
            Some(&snap(vec![
                entry("a", TodoStatus::InProgress),
                entry("b", TodoStatus::Pending)
            ])),
            150,
            1
        ));
        assert!(t.update(
            "s",
            Some(&snap(vec![
                entry("a", TodoStatus::Completed),
                entry("b", TodoStatus::InProgress)
            ])),
            200,
            2
        ));
        let l = t.list().unwrap();
        assert_eq!((l.done, l.total, l.rev), (1, 2, 2));
        assert_eq!(l.items[0].since_ms, 200);
        assert_eq!(l.current.as_deref(), Some("b"));
        assert_eq!(t.history().len(), 2);
        assert_eq!(t.history()[0].to, Some(TodoStatus::Completed));
        // Another session: a new list and a new history.
        assert!(t.update("s2", None, 300, 3));
        assert!(t.list().is_none());
        assert!(t.history().is_empty());
    }
}
