//! An agent's to-do list (its plan), as fugue-server reads it from the agent's own log and
//! publishes it inside [`crate::BlockActivity::todos`], so every client (Fugue, Fugue Agents, the
//! mobile page, Feishu cards) shows the same list and the same progress.
//!
//! Additive to `activity.v1`: a server that publishes it lists [`TODOS_FEATURE`] in `features`;
//! clients that predate it ignore the field. `block.todos` returns the list with the history of
//! its items' status changes ([`TodosResult`]).
//!
//! Forward compatibility for clients: an unknown `status` reads as pending, an unknown `source`
//! as `other`.

use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// The `features` entry of a server that publishes [`TodoList`] and answers `block.todos`.
pub const TODOS_FEATURE: &str = "activity.todos";

/// At most this many items are published (the agent's first ones).
pub const TODO_MAX_ITEMS: usize = 100;
/// An item's text (and active text) is cut to this many characters.
pub const TODO_TEXT_MAX_CHARS: usize = 500;
/// `block.todos` keeps at most this many status changes (the newest).
pub const TODO_HISTORY_MAX: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TodoStatus {
    Pending,
    InProgress,
    Completed,
    Cancelled,
}

impl TodoStatus {
    /// An agent's status word in any of the spellings agents use (`in_progress`, `inProgress`,
    /// `IN_PROGRESS`, `done`, `canceled`, …). Unknown words are None.
    pub fn parse(word: &str) -> Option<Self> {
        let w: String = word
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .map(|c| c.to_ascii_lowercase())
            .collect();
        match w.as_str() {
            "pending" | "todo" | "notstarted" | "open" => Some(TodoStatus::Pending),
            "inprogress" | "active" | "running" | "doing" => Some(TodoStatus::InProgress),
            "completed" | "complete" | "done" | "finished" => Some(TodoStatus::Completed),
            "cancelled" | "canceled" | "skipped" | "abandoned" => Some(TodoStatus::Cancelled),
            _ => None,
        }
    }
}

impl<'de> Deserialize<'de> for TodoStatus {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Ok(TodoStatus::parse(&raw).unwrap_or(TodoStatus::Pending))
    }
}

/// Where the list was read from.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum TodoSource {
    /// Claude Code's `TodoWrite` (each call replaces the whole list).
    ClaudeTodowrite,
    /// Claude Code's task tools (`TaskCreate` / `TaskUpdate` / `TaskList`, merged by task id).
    ClaudeTasks,
    /// Codex's or TRAE's `update_plan` (each call replaces the whole plan).
    CodexPlan,
    /// Cursor's `TodoWrite` (`merge: true` updates items by id).
    CursorTodos,
    /// Antigravity's (`agy`) `update_steps` (each call replaces the whole list).
    AgySteps,
    Other(String),
}

impl TodoSource {
    pub fn as_str(&self) -> &str {
        match self {
            TodoSource::ClaudeTodowrite => "claude_todowrite",
            TodoSource::ClaudeTasks => "claude_tasks",
            TodoSource::CodexPlan => "codex_plan",
            TodoSource::CursorTodos => "cursor_todos",
            TodoSource::AgySteps => "agy_steps",
            TodoSource::Other(s) => s,
        }
    }

    pub fn from_id(id: &str) -> Self {
        match id {
            "claude_todowrite" => TodoSource::ClaudeTodowrite,
            "claude_tasks" => TodoSource::ClaudeTasks,
            "codex_plan" => TodoSource::CodexPlan,
            "cursor_todos" => TodoSource::CursorTodos,
            "agy_steps" => TodoSource::AgySteps,
            other => TodoSource::Other(other.to_string()),
        }
    }
}

impl Serialize for TodoSource {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for TodoSource {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(TodoSource::from_id(&String::deserialize(deserializer)?))
    }
}

/// One item of an agent's list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoItem {
    /// The agent's own id for the item (Cursor's `id`, a Claude Code task's number). Absent when
    /// the agent gives none (`TodoWrite`, `update_plan`): the text names the item then.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub text: String,
    /// What the agent shows while it works on the item ("Running tests"), when it gives one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_text: Option<String>,
    pub status: TodoStatus,
    /// When the server saw the item reach `status` (for a completed item: when it was done).
    /// Items already in the list when the server first read it carry the time of that read.
    pub since_ms: i64,
}

/// An agent's current list. Kept while its session goes on (across turns and compaction),
/// cleared when the session ends or a new one starts (`/clear`, `/new`, another chat).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoList {
    pub items: Vec<TodoItem>,
    /// Items completed.
    pub done: u32,
    /// Items not cancelled: progress is `done`/`total`.
    pub total: u32,
    /// The item worked on now (its active text, else its text): the first in-progress item.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current: Option<String>,
    /// What the agent said about its latest update (Codex's `explanation`), one line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub explanation: Option<String>,
    /// When the list last changed.
    pub updated_ms: i64,
    pub source: TodoSource,
    /// The block's activity `turn` when the list last changed.
    pub turn: u64,
    /// +1 on every change of the list; per block, it never goes back (a new session's list
    /// continues the count), so a client drops a list older than the one it has.
    pub rev: u64,
}

impl TodoList {
    pub fn counts(&self) -> TodoCounts {
        TodoCounts {
            done: self.done,
            total: self.total,
        }
    }
}

/// Progress of a list, as `block.activity_changed` reports what it was before (`3/7 → 4/7`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoCounts {
    pub done: u32,
    pub total: u32,
}

/// One change of an item's status, for `block.todos`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoChange {
    pub at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub text: String,
    /// None: the item is new.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<TodoStatus>,
    /// None: the agent removed the item.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to: Option<TodoStatus>,
    /// The block's activity `turn` then.
    pub turn: u64,
}

/// Result of `block.todos {block_id}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodosResult {
    pub block_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<crate::AgentId>,
    /// Whether the server reads a list for this block's agent at all (false: a shell, or an
    /// agent whose plan it cannot read).
    pub supported: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub todos: Option<TodoList>,
    /// This session's status changes, oldest first (at most [`TODO_HISTORY_MAX`]).
    #[serde(default)]
    pub history: Vec<TodoChange>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn statuses_read_every_spelling_and_unknown_is_pending() {
        assert_eq!(
            TodoStatus::parse("IN_PROGRESS"),
            Some(TodoStatus::InProgress)
        );
        assert_eq!(
            TodoStatus::parse("inProgress"),
            Some(TodoStatus::InProgress)
        );
        assert_eq!(TodoStatus::parse("done"), Some(TodoStatus::Completed));
        assert_eq!(TodoStatus::parse("canceled"), Some(TodoStatus::Cancelled));
        assert_eq!(TodoStatus::parse("weird"), None);
        let s: TodoStatus = serde_json::from_value(json!("blocked_on_x")).unwrap();
        assert_eq!(s, TodoStatus::Pending);
        assert_eq!(
            serde_json::to_value(TodoStatus::InProgress).unwrap(),
            json!("in_progress")
        );
    }

    #[test]
    fn list_json_shape() {
        let list = TodoList {
            items: vec![TodoItem {
                id: None,
                text: "Run tests".into(),
                active_text: Some("Running tests".into()),
                status: TodoStatus::InProgress,
                since_ms: 5,
            }],
            done: 0,
            total: 1,
            current: Some("Running tests".into()),
            explanation: None,
            updated_ms: 5,
            source: TodoSource::ClaudeTodowrite,
            turn: 2,
            rev: 1,
        };
        let v = serde_json::to_value(&list).unwrap();
        assert_eq!(v["source"], json!("claude_todowrite"));
        assert_eq!(v["items"][0]["status"], json!("in_progress"));
        assert!(v["items"][0].get("id").is_none());
        assert!(v.get("explanation").is_none());
        let back: TodoList = serde_json::from_value(v).unwrap();
        assert_eq!(back, list);
        let other: TodoSource = serde_json::from_value(json!("grok_plan")).unwrap();
        assert_eq!(other, TodoSource::Other("grok_plan".into()));
        let agy: TodoSource = serde_json::from_value(json!("agy_steps")).unwrap();
        assert_eq!(agy, TodoSource::AgySteps);
        assert_eq!(serde_json::to_value(&agy).unwrap(), json!("agy_steps"));
    }
}
