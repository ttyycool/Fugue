//! `fugue __internal ask-hook --agent claude|agy [--phase pre|post]` (`AgentAskHookCommand` and
//! the hook parsers of `AgentAskAdapter`).
//!
//! Claude Code runs it around `AskUserQuestion` and Antigravity around `ask_question`. It tells
//! Fugue that a question opened (`ask_open`, before the tool) or closed (`ask_close`, after it)
//! and leaves at once:
//! - it never blocks or denies the tool call, so the agent's own picker opens in the terminal
//!   beside the Feishu card, and whichever is answered first wins;
//! - it always exits 0 and prints nothing, whatever fails. Not even `{}`: Antigravity reads `{}`
//!   from a PreToolUse hook as a denial without a reason.

use crate::client;
use crate::request::{Request, PANE_ENV};
use crate::state_dir::Env;
use serde_json::{Map, Value};
use std::collections::HashSet;
use std::time::Duration;

pub const MAX_STDIN_BYTES: usize = 512 * 1024;
pub const STDIN_TIMEOUT: Duration = Duration::from_millis(2_000);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Pre,
    Post,
}

impl Phase {
    fn parse(raw: &str) -> Option<Phase> {
        match raw.to_lowercase().as_str() {
            "pre" => Some(Phase::Pre),
            "post" => Some(Phase::Post),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Options {
    /// The canonical agent name, or the lower-cased text when it names no agent Fugue knows.
    pub agent: Option<String>,
    pub phase: Option<Phase>,
}

/// `--agent NAME`, `--agent=NAME`, `--phase pre|post`, `--phase=pre|post`; anything else is
/// skipped, and an unknown phase leaves it to be read from the payload.
pub fn parse_options(arguments: &[String]) -> Options {
    let agent_of = |raw: &str| {
        Some(crate::parser::normalize_coding_agent(raw).map(str::to_string).unwrap_or_else(|| raw.to_lowercase()))
    };
    let mut options = Options::default();
    let mut index = 0;
    while index < arguments.len() {
        let token = arguments[index].as_str();
        if token == "--agent" && index + 1 < arguments.len() {
            options.agent = agent_of(&arguments[index + 1]);
            index += 2;
        } else if let Some(raw) = token.strip_prefix("--agent=") {
            options.agent = agent_of(raw);
            index += 1;
        } else if token == "--phase" && index + 1 < arguments.len() {
            options.phase = Phase::parse(&arguments[index + 1]);
            index += 2;
        } else if let Some(raw) = token.strip_prefix("--phase=") {
            options.phase = Phase::parse(raw);
            index += 1;
        } else {
            index += 1;
        }
    }
    options
}

/// One choice of a question (`AgentAskOption`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AskOption {
    pub key: String,
    pub label: String,
    pub description: Option<String>,
}

/// One question as Fugue shows it, whichever agent asks (`AgentAskQuestion`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AskQuestion {
    pub id: String,
    pub header: Option<String>,
    pub prompt: String,
    pub multi_select: bool,
    pub is_text_only: bool,
    pub allow_custom_input: bool,
    pub options: Vec<AskOption>,
}

/// What a hook says before the question tool runs (`ParsedAgentAskHookPayload`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenedQuestions {
    pub agent: &'static str,
    pub hook_event_name: String,
    pub call_id: Option<String>,
    pub questions: Vec<AskQuestion>,
}

/// What a hook says after the question tool ran or failed (`ParsedAgentAskPostToolUsePayload`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClosedQuestions {
    pub agent: &'static str,
    pub hook_event_name: String,
    pub call_id: Option<String>,
    pub failed: bool,
    pub answer_summary: Option<String>,
}

/// The payload's top-level object; none for empty input, other JSON, or text that is not JSON.
fn root_object(data: &[u8]) -> Option<Map<String, Value>> {
    if data.is_empty() {
        return None;
    }
    match serde_json::from_slice::<Value>(data).ok()? {
        Value::Object(map) => Some(map),
        _ => None,
    }
}

fn string<'a>(map: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    map.get(key).and_then(Value::as_str)
}

/// The string under `key`, trimmed; none when absent, not a string, or blank.
fn trimmed(map: &Map<String, Value>, key: &str) -> Option<String> {
    string(map, key).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string)
}

/// Swift's `as? [[String: Any]]`: an array whose every element is an object.
fn objects(value: Option<&Value>) -> Option<Vec<&Map<String, Value>>> {
    value?.as_array()?.iter().map(Value::as_object).collect()
}

/// Swift's `as? [String]`: an array whose every element is a string.
fn strings(value: Option<&Value>) -> Option<Vec<&str>> {
    value?.as_array()?.iter().map(Value::as_str).collect()
}

/// Only a JSON `true` counts (a number or a string never does).
fn is_true(value: Option<&Value>) -> bool {
    value.and_then(Value::as_bool) == Some(true)
}

/// Claude Code's `PreToolUse` / `PermissionRequest` payload for `AskUserQuestion`.
pub fn parse_claude_pre_tool_use(data: &[u8]) -> Option<OpenedQuestions> {
    let root = root_object(data)?;
    let event = string(&root, "hook_event_name").unwrap_or("");
    if event != "PreToolUse" && event != "PermissionRequest" {
        return None;
    }
    if string(&root, "tool_name") != Some("AskUserQuestion") {
        return None;
    }
    let raw_questions = objects(root.get("tool_input")?.as_object()?.get("questions"))?;
    let mut questions = Vec::new();
    for (index, q) in raw_questions.iter().enumerate() {
        // A question without text is left out; the others keep their own numbers.
        let Some(prompt) = trimmed(q, "question") else { continue };
        let mut seen: HashSet<String> = HashSet::new();
        let mut options = Vec::new();
        for (option_index, option) in objects(q.get("options")).unwrap_or_default().iter().enumerate() {
            let Some(label) = trimmed(option, "label") else { continue };
            let mut key = trimmed(option, "key").unwrap_or_else(|| label.clone());
            if seen.contains(&key) {
                key = format!("{key}#{}", option_index + 1);
            }
            seen.insert(key.clone());
            options.push(AskOption { key, label, description: trimmed(option, "description") });
        }
        questions.push(AskQuestion {
            id: format!("q{index}"),
            header: trimmed(q, "header"),
            prompt,
            multi_select: is_true(q.get("multiSelect")),
            is_text_only: options.is_empty(),
            allow_custom_input: true,
            options,
        });
    }
    if questions.is_empty() {
        return None;
    }
    Some(OpenedQuestions {
        agent: "claude",
        hook_event_name: event.to_string(),
        call_id: trimmed(&root, "tool_use_id"),
        questions,
    })
}

/// Claude Code's `PostToolUse` / `PostToolUseFailure` payload for `AskUserQuestion`.
pub fn parse_claude_post_tool_use(data: &[u8]) -> Option<ClosedQuestions> {
    let root = root_object(data)?;
    let event = string(&root, "hook_event_name").unwrap_or("");
    if event != "PostToolUse" && event != "PostToolUseFailure" {
        return None;
    }
    if string(&root, "tool_name") != Some("AskUserQuestion") {
        return None;
    }
    let failed = event == "PostToolUseFailure" || trimmed(&root, "error").is_some();
    Some(ClosedQuestions {
        agent: "claude",
        hook_event_name: event.to_string(),
        call_id: trimmed(&root, "tool_use_id"),
        failed,
        answer_summary: if failed { None } else { claude_answer_summary(&root) },
    })
}

/// The answers given in the terminal: `tool_response.answers` (question → answer) in the order
/// of the questions' text, joined with " / "; or `tool_response` when it is plain text.
fn claude_answer_summary(root: &Map<String, Value>) -> Option<String> {
    let answers = root
        .get("tool_response")
        .and_then(Value::as_object)
        .and_then(|response| response.get("answers"))
        .and_then(Value::as_object)
        // Swift's `as? [String: String]`: every value a string, and at least one.
        .filter(|answers| !answers.is_empty() && answers.values().all(Value::is_string));
    if let Some(answers) = answers {
        let mut keys: Vec<&String> = answers.keys().collect();
        keys.sort();
        let given: Vec<&str> =
            keys.into_iter().filter_map(|k| answers[k].as_str()).map(str::trim).filter(|v| !v.is_empty()).collect();
        return (!given.is_empty()).then(|| given.join(" / "));
    }
    trimmed(root, "tool_response")
}

/// Antigravity's `PreToolUse` payload for `ask_question`. Unlike Claude's, one question it cannot
/// show (no text, or fewer than two choices) drops the whole batch.
pub fn parse_agy_pre_tool_use(data: &[u8]) -> Option<OpenedQuestions> {
    let root = root_object(data)?;
    if string(&root, "hookEventName").is_some_and(|event| !event.is_empty() && event != "PreToolUse") {
        return None;
    }
    let tool_call = root.get("toolCall")?.as_object()?;
    if string(tool_call, "name") != Some("ask_question") {
        return None;
    }
    let raw_questions = objects(tool_call.get("args")?.as_object()?.get("questions"))?;
    if raw_questions.is_empty() {
        return None;
    }
    let mut questions = Vec::new();
    for (index, q) in raw_questions.iter().enumerate() {
        let prompt = trimmed(q, "question")?;
        let labels = strings(q.get("options")).filter(|labels| labels.len() >= 2)?;
        questions.push(AskQuestion {
            id: format!("q{index}"),
            header: None,
            prompt,
            multi_select: is_true(q.get("is_multi_select")),
            is_text_only: false,
            allow_custom_input: true,
            // Keys by position ("1", "2", …): Antigravity allows two choices with the same label.
            options: labels
                .iter()
                .enumerate()
                .map(|(i, label)| AskOption { key: (i + 1).to_string(), label: (*label).to_string(), description: None })
                .collect(),
        });
    }
    Some(OpenedQuestions {
        agent: "agy",
        hook_event_name: "PreToolUse".to_string(),
        call_id: trimmed(tool_call, "id"),
        questions,
    })
}

/// Antigravity's `PostToolUse` payload for `ask_question`; an `error` means it was cancelled.
pub fn parse_agy_post_tool_use(data: &[u8]) -> Option<ClosedQuestions> {
    let root = root_object(data)?;
    if string(&root, "hookEventName").is_some_and(|event| !event.is_empty() && event != "PostToolUse") {
        return None;
    }
    let tool_call = root.get("toolCall")?.as_object()?;
    if string(tool_call, "name") != Some("ask_question") {
        return None;
    }
    Some(ClosedQuestions {
        agent: "agy",
        hook_event_name: "PostToolUse".to_string(),
        call_id: trimmed(tool_call, "id"),
        failed: trimmed(&root, "error").is_some(),
        answer_summary: None,
    })
}

/// `encodeQuestionsJSON`: the questions as the JSON text `ask_open` carries, with
/// `AgentAskQuestion`'s Codable keys (an absent `header` or `description` is left out) and `/`
/// not escaped. Keys are in the order Swift declares them; `JSONEncoder` there gives no order.
pub fn encode_questions_json(questions: &[AskQuestion]) -> String {
    let text = |s: &str| crate::json::to_string(&Value::from(s), false, crate::json::Style::Encoder);
    let flag = |b: bool| if b { "true" } else { "false" };
    let mut out = String::from("[");
    for (i, q) in questions.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&format!("{{\"id\":{}", text(&q.id)));
        if let Some(header) = &q.header {
            out.push_str(&format!(",\"header\":{}", text(header)));
        }
        out.push_str(&format!(
            ",\"prompt\":{},\"multiSelect\":{},\"isTextOnly\":{},\"allowCustomInput\":{},\"options\":[",
            text(&q.prompt),
            flag(q.multi_select),
            flag(q.is_text_only),
            flag(q.allow_custom_input),
        ));
        for (j, option) in q.options.iter().enumerate() {
            if j > 0 {
                out.push(',');
            }
            out.push_str(&format!("{{\"key\":{},\"label\":{}", text(&option.key), text(&option.label)));
            if let Some(description) = &option.description {
                out.push_str(&format!(",\"description\":{}", text(description)));
            }
            out.push('}');
        }
        out.push_str("]}");
    }
    out.push(']');
    out
}

/// The phase a payload names: after the tool for `PostToolUse` / `PostToolUseFailure`, before it
/// for anything else (also for no payload at all).
pub fn infer_phase(data: &[u8]) -> Phase {
    let Some(root) = root_object(data) else { return Phase::Pre };
    let event = string(&root, "hook_event_name").or_else(|| string(&root, "hookEventName")).unwrap_or("");
    if event == "PostToolUse" || event == "PostToolUseFailure" {
        Phase::Post
    } else {
        Phase::Pre
    }
}

/// The block a `FUGUE_PANE` value names: a bare UUID gets the `block:` prefix, anything else
/// goes as it is.
pub fn block_id(raw_pane: &str) -> String {
    if raw_pane.starts_with("block:") || !is_uuid(raw_pane) {
        raw_pane.to_string()
    } else {
        format!("block:{raw_pane}")
    }
}

/// `UUID(uuidString:)` accepts exactly 8-4-4-4-12 hex digits.
fn is_uuid(text: &str) -> bool {
    let bytes = text.as_bytes();
    bytes.len() == 36
        && bytes.iter().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => *b == b'-',
            _ => b.is_ascii_hexdigit(),
        })
}

/// The request a hook payload turns into: `ask_open` before the tool, `ask_close` after it;
/// none when the payload is not a question tool's (the hook then says nothing to Fugue).
pub fn build_request(options: &Options, block: &str, payload: &[u8]) -> Option<Request> {
    let mut args = Map::new();
    let op = match options.phase.unwrap_or_else(|| infer_phase(payload)) {
        Phase::Pre => {
            let parsed = match options.agent.as_deref() {
                Some("claude") => parse_claude_pre_tool_use(payload),
                Some("agy") => parse_agy_pre_tool_use(payload),
                _ => parse_claude_pre_tool_use(payload).or_else(|| parse_agy_pre_tool_use(payload)),
            }?;
            args.insert("agent".into(), Value::from(parsed.agent));
            args.insert("hook_event_name".into(), Value::from(parsed.hook_event_name));
            args.insert("questions_json".into(), Value::from(encode_questions_json(&parsed.questions)));
            if let Some(call_id) = parsed.call_id {
                args.insert("call_id".into(), Value::from(call_id));
            }
            "ask_open"
        }
        Phase::Post => {
            let parsed = match options.agent.as_deref() {
                Some("claude") => parse_claude_post_tool_use(payload),
                Some("agy") => parse_agy_post_tool_use(payload),
                _ => parse_claude_post_tool_use(payload).or_else(|| parse_agy_post_tool_use(payload)),
            }?;
            args.insert("agent".into(), Value::from(parsed.agent));
            args.insert("hook_event_name".into(), Value::from(parsed.hook_event_name));
            args.insert("failed".into(), Value::from(parsed.failed));
            if let Some(call_id) = parsed.call_id {
                args.insert("call_id".into(), Value::from(call_id));
            }
            if let Some(summary) = parsed.answer_summary {
                args.insert("summary".into(), Value::from(summary));
            }
            "ask_close"
        }
    };
    Some(Request { op: op.to_string(), block: Some(block.to_string()), args: Some(args), ..Default::default() })
}

/// Runs the hook with the arguments after `__internal ask-hook`; always exits 0.
pub fn run(arguments: &[String], env: &Env) -> i32 {
    // Read before anything else, as the Swift CLI does: the agent's pipe is emptied either way.
    let payload = crate::hook_stdin::read_bounded(MAX_STDIN_BYTES, STDIN_TIMEOUT);
    run_with_payload(arguments, env, &payload)
}

/// `run` with the payload already read.
pub fn run_with_payload(arguments: &[String], env: &Env, payload: &[u8]) -> i32 {
    let options = parse_options(arguments);
    // Outside a Fugue terminal the hook has nothing to say.
    let Some(raw_pane) = env.get(PANE_ENV).map(|pane| pane.trim()).filter(|pane| !pane.is_empty()) else {
        return 0;
    };
    let Some(socket) = client::discover(env).ok().filter(|path| !path.is_empty()) else { return 0 };
    let Some(request) = build_request(&options, &block_id(raw_pane), payload) else { return 0 };
    // No server, a refusal, a late reply: the agent's own picker is already open; say nothing.
    let _ = client::exchange(&request, &socket);
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    fn bytes(value: Value) -> Vec<u8> {
        serde_json::to_vec(&value).unwrap()
    }

    fn claude_pre() -> Value {
        json!({
            "hook_event_name": "PreToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "tool_input": { "questions": [
                {
                    "header": "Database",
                    "question": "Which database should we use?",
                    "multiSelect": false,
                    "options": [
                        { "label": "SQLite (Recommended)", "description": "Zero-config embedded file" },
                        { "label": "PostgreSQL", "description": "Full server database" },
                    ],
                },
                {
                    "header": "Features",
                    "question": "Which features do you want?",
                    "multiSelect": true,
                    "options": [{ "label": "Auth" }, { "label": "Search" }, { "label": "Audit Logs" }],
                },
            ] },
        })
    }

    fn agy_pre() -> Value {
        json!({
            "hookEventName": "PreToolUse",
            "toolCall": {
                "id": "call-agy-1",
                "name": "ask_question",
                "args": { "questions": [
                    { "question": "Pick storage engine", "options": ["(Recommended) SQLite", "DuckDB", "SQLite"], "is_multi_select": false },
                    { "question": "Extra modules", "options": ["Metrics", "Tracing"], "is_multi_select": true },
                ] },
            },
        })
    }

    const BLOCK: &str = "block:11111111-2222-4333-8444-555555555555";

    fn request_json(arguments: &[&str], payload: Value) -> Option<Value> {
        build_request(&parse_options(&args(arguments)), BLOCK, &bytes(payload)).map(|r| r.to_value())
    }

    /// `testClaudeAskAdapterParsesPreAndPostToolUseAndFailure`.
    #[test]
    fn ask_hook_reads_claudes_question_its_answer_and_its_failure() {
        let parsed = parse_claude_pre_tool_use(&bytes(claude_pre())).unwrap();
        assert_eq!(parsed.agent, "claude");
        assert_eq!(parsed.hook_event_name, "PreToolUse");
        assert_eq!(parsed.call_id.as_deref(), Some("toolu_claude_1"));
        assert_eq!(parsed.questions.len(), 2);
        assert_eq!(parsed.questions[0].id, "q0");
        assert_eq!(parsed.questions[0].header.as_deref(), Some("Database"));
        assert_eq!(parsed.questions[0].options[0].key, "SQLite (Recommended)");
        assert_eq!(parsed.questions[0].options[0].description.as_deref(), Some("Zero-config embedded file"));
        assert!(!parsed.questions[0].multi_select && !parsed.questions[0].is_text_only);
        assert!(parsed.questions[1].multi_select);
        assert_eq!(parsed.questions[1].options[2].description, None);

        let post = parse_claude_post_tool_use(&bytes(json!({
            "hook_event_name": "PostToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "tool_response": { "answers": { "Which database should we use?": "SQLite (Recommended)" } },
        })))
        .unwrap();
        assert_eq!(post.call_id.as_deref(), Some("toolu_claude_1"));
        assert!(!post.failed);
        assert_eq!(post.answer_summary.as_deref(), Some("SQLite (Recommended)"));

        let failure = parse_claude_post_tool_use(&bytes(json!({
            "hook_event_name": "PostToolUseFailure",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "error": "User cancelled",
        })))
        .unwrap();
        assert_eq!(failure.call_id.as_deref(), Some("toolu_claude_1"));
        assert!(failure.failed);
        assert_eq!(failure.answer_summary, None);
    }

    #[test]
    fn ask_hook_claude_question_details() {
        // PermissionRequest opens a question too; another event or another tool does not.
        let mut payload = claude_pre();
        payload["hook_event_name"] = json!("PermissionRequest");
        assert_eq!(parse_claude_pre_tool_use(&bytes(payload.clone())).unwrap().hook_event_name, "PermissionRequest");
        payload["hook_event_name"] = json!("PostToolUse");
        assert_eq!(parse_claude_pre_tool_use(&bytes(payload.clone())), None);
        payload["hook_event_name"] = json!("PreToolUse");
        payload["tool_name"] = json!("Bash");
        assert_eq!(parse_claude_pre_tool_use(&bytes(payload)), None);
        assert_eq!(parse_claude_pre_tool_use(b""), None);
        assert_eq!(parse_claude_pre_tool_use(b"not json"), None);
        assert_eq!(parse_claude_pre_tool_use(b"[1]"), None);

        let parsed = parse_claude_pre_tool_use(&bytes(json!({
            "hook_event_name": "PreToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "  ",
            "tool_input": { "questions": [
                { "question": "   " },
                { "question": " Anything else? ", "header": " ", "multiSelect": 1 },
                { "question": "Pick", "options": [
                    { "label": " A ", "key": " a " },
                    { "label": "" },
                    { "label": "B", "key": "a", "description": "  " },
                    { "label": "B" },
                    { "label": "B" },
                ] },
                { "question": "Mixed", "options": [{ "label": "A" }, "B"] },
            ] },
        })))
        .unwrap();
        assert_eq!(parsed.call_id, None);
        // The blank question is left out; the others keep their numbers.
        assert_eq!(parsed.questions.iter().map(|q| q.id.as_str()).collect::<Vec<_>>(), ["q1", "q2", "q3"]);
        let text = &parsed.questions[0];
        assert_eq!((text.prompt.as_str(), text.header.as_deref()), ("Anything else?", None));
        // Only a JSON true selects several; no options makes it a text question.
        assert!(!text.multi_select && text.is_text_only && text.allow_custom_input);
        let keys: Vec<(&str, &str)> =
            parsed.questions[1].options.iter().map(|o| (o.key.as_str(), o.label.as_str())).collect();
        assert_eq!(keys, [("a", "A"), ("a#3", "B"), ("B", "B"), ("B#5", "B")]);
        assert_eq!(parsed.questions[1].options[1].description, None);
        // Options that are not all objects count as none.
        assert!(parsed.questions[2].is_text_only);

        // Questions that are not all objects, or none with text: no question.
        let odd = json!({ "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
            "tool_input": { "questions": [{ "question": "A?" }, "B?"] } });
        assert_eq!(parse_claude_pre_tool_use(&bytes(odd)), None);
        let blank = json!({ "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
            "tool_input": { "questions": [{ "question": "" }] } });
        assert_eq!(parse_claude_pre_tool_use(&bytes(blank)), None);
    }

    #[test]
    fn ask_hook_claude_answer_summary() {
        let post = |extra: Value| {
            let mut payload = json!({ "hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion" });
            for (k, v) in extra.as_object().unwrap() {
                payload[k] = v.clone();
            }
            parse_claude_post_tool_use(&bytes(payload)).unwrap()
        };
        // In the order of the questions' text, blanks left out.
        let several = post(json!({ "tool_response": { "answers": { "b?": " two ", "a?": "one", "c?": " " } } }));
        assert_eq!(several.answer_summary.as_deref(), Some("one / two"));
        assert_eq!(post(json!({ "tool_response": " picked A " })).answer_summary.as_deref(), Some("picked A"));
        assert_eq!(post(json!({ "tool_response": { "answers": { "a?": 1 } } })).answer_summary, None);
        assert_eq!(post(json!({ "tool_response": { "answers": {} } })).answer_summary, None);
        assert_eq!(post(json!({})).answer_summary, None);
        // An error on PostToolUse is a failure, and a failure has no summary.
        let failed = post(json!({ "error": " boom ", "tool_response": "x" }));
        assert!(failed.failed);
        assert_eq!(failed.answer_summary, None);
        assert!(!post(json!({ "error": "  " })).failed);
        let other = json!({ "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion" });
        assert_eq!(parse_claude_post_tool_use(&bytes(other)), None);
        let other_tool = json!({ "hook_event_name": "PostToolUse", "tool_name": "Bash" });
        assert_eq!(parse_claude_post_tool_use(&bytes(other_tool)), None);
    }

    /// `testAntigravityAskAdapterParsesPreAndPostToolUse`.
    #[test]
    fn ask_hook_reads_antigravitys_question_and_its_end() {
        let parsed = parse_agy_pre_tool_use(&bytes(agy_pre())).unwrap();
        assert_eq!(parsed.agent, "agy");
        assert_eq!(parsed.hook_event_name, "PreToolUse");
        assert_eq!(parsed.call_id.as_deref(), Some("call-agy-1"));
        assert_eq!(parsed.questions.len(), 2);
        // Keys by position keep two choices with one label apart.
        let keys: Vec<&str> = parsed.questions[0].options.iter().map(|o| o.key.as_str()).collect();
        assert_eq!(keys, ["1", "2", "3"]);
        assert_eq!(parsed.questions[0].options[0].label, "(Recommended) SQLite");
        assert!(!parsed.questions[0].multi_select && parsed.questions[1].multi_select);
        assert!(!parsed.questions[0].is_text_only && parsed.questions[0].header.is_none());

        let done = parse_agy_post_tool_use(&bytes(json!({
            "hookEventName": "PostToolUse",
            "toolCall": { "id": "call-agy-1", "name": "ask_question" },
        })))
        .unwrap();
        assert_eq!((done.call_id.as_deref(), done.failed, done.hook_event_name.as_str()), (Some("call-agy-1"), false, "PostToolUse"));

        let cancelled = parse_agy_post_tool_use(&bytes(json!({
            "hookEventName": "PostToolUse",
            "toolCall": { "id": "call-agy-1", "name": "ask_question" },
            "error": "cancelled by user",
        })))
        .unwrap();
        assert_eq!(cancelled.call_id.as_deref(), Some("call-agy-1"));
        assert!(cancelled.failed);
    }

    #[test]
    fn ask_hook_antigravity_question_details() {
        // No event name reads as the expected one; another event does not.
        let mut payload = agy_pre();
        payload.as_object_mut().unwrap().remove("hookEventName");
        assert!(parse_agy_pre_tool_use(&bytes(payload.clone())).is_some());
        payload["hookEventName"] = json!("");
        assert!(parse_agy_pre_tool_use(&bytes(payload.clone())).is_some());
        payload["hookEventName"] = json!("PostToolUse");
        assert_eq!(parse_agy_pre_tool_use(&bytes(payload.clone())), None);
        assert!(parse_agy_post_tool_use(&bytes(payload)).is_some());
        let mut other = agy_pre();
        other["toolCall"]["name"] = json!("run_command");
        assert_eq!(parse_agy_pre_tool_use(&bytes(other.clone())), None);
        assert_eq!(parse_agy_post_tool_use(&bytes(other)), None);
        assert_eq!(parse_agy_post_tool_use(&bytes(agy_pre())), None);

        // One question it cannot show drops the batch: no text, one choice, a choice not text.
        for bad in [
            json!({ "question": " ", "options": ["A", "B"] }),
            json!({ "question": "Pick", "options": ["A"] }),
            json!({ "question": "Pick", "options": ["A", 2] }),
            json!({ "question": "Pick" }),
        ] {
            let mut payload = agy_pre();
            payload["toolCall"]["args"]["questions"].as_array_mut().unwrap().push(bad);
            assert_eq!(parse_agy_pre_tool_use(&bytes(payload)), None);
        }
        let mut none = agy_pre();
        none["toolCall"]["args"]["questions"] = json!([]);
        assert_eq!(parse_agy_pre_tool_use(&bytes(none)), None);
    }

    #[test]
    fn ask_hook_options_phase_and_block() {
        let o = parse_options(&args(&["--agent", "Claude-Code", "--phase", "POST"]));
        assert_eq!(o, Options { agent: Some("claude".into()), phase: Some(Phase::Post) });
        let o = parse_options(&args(&["--phase=pre", "--agent=antigravity", "--other"]));
        assert_eq!(o, Options { agent: Some("agy".into()), phase: Some(Phase::Pre) });
        // A name Fugue does not know is kept in lower case; a phase it does not know is none.
        let o = parse_options(&args(&["--agent", "Gemini", "--phase", "during"]));
        assert_eq!(o, Options { agent: Some("gemini".into()), phase: None });
        // A flag without its value is skipped.
        assert_eq!(parse_options(&args(&["--phase", "pre", "--agent"])), Options { agent: None, phase: Some(Phase::Pre) });
        assert_eq!(parse_options(&[]), Options::default());

        assert_eq!(infer_phase(b""), Phase::Pre);
        assert_eq!(infer_phase(b"junk"), Phase::Pre);
        assert_eq!(infer_phase(&bytes(json!({ "hook_event_name": "PreToolUse" }))), Phase::Pre);
        assert_eq!(infer_phase(&bytes(json!({ "hook_event_name": "PostToolUse" }))), Phase::Post);
        assert_eq!(infer_phase(&bytes(json!({ "hook_event_name": "PostToolUseFailure" }))), Phase::Post);
        assert_eq!(infer_phase(&bytes(json!({ "hookEventName": "PostToolUse" }))), Phase::Post);

        let uuid = "0A1B2C3D-1111-4222-8333-abcdefABCDEF";
        assert_eq!(block_id(uuid), format!("block:{uuid}"));
        assert_eq!(block_id(&format!("block:{uuid}")), format!("block:{uuid}"));
        assert_eq!(block_id("pane-7"), "pane-7");
        // Not a UUID: no dashes, a digit that is not hex, a brace around it.
        for other in ["0A1B2C3D11114222833abcdefABCDEF0000", "0A1B2C3G-1111-4222-8333-abcdefABCDEF", "{0A1B2C3D-1111-4222-8333-abcdefABCDE}"] {
            assert_eq!(block_id(other), other);
        }
    }

    #[test]
    fn ask_hook_sends_ask_open_for_a_question() {
        let expected_questions = concat!(
            r#"[{"id":"q0","header":"Database","prompt":"Which database should we use?","multiSelect":false,"#,
            r#""isTextOnly":false,"allowCustomInput":true,"options":[{"key":"SQLite (Recommended)","#,
            r#""label":"SQLite (Recommended)","description":"Zero-config embedded file"},{"key":"PostgreSQL","#,
            r#""label":"PostgreSQL","description":"Full server database"}]},{"id":"q1","header":"Features","#,
            r#""prompt":"Which features do you want?","multiSelect":true,"isTextOnly":false,"allowCustomInput":true,"#,
            r#""options":[{"key":"Auth","label":"Auth"},{"key":"Search","label":"Search"},"#,
            r#"{"key":"Audit Logs","label":"Audit Logs"}]}]"#,
        );
        assert_eq!(
            request_json(&["--agent", "claude", "--phase", "pre"], claude_pre()),
            Some(json!({
                "op": "ask_open",
                "block": BLOCK,
                "args": {
                    "agent": "claude",
                    "hook_event_name": "PreToolUse",
                    "call_id": "toolu_claude_1",
                    "questions_json": expected_questions,
                },
            }))
        );
        // The phase and the agent are read from the payload when the flags leave them out.
        assert_eq!(request_json(&[], claude_pre()), request_json(&["--agent", "claude", "--phase", "pre"], claude_pre()));

        let agy = request_json(&["--agent", "agy"], agy_pre()).unwrap();
        assert_eq!(
            agy,
            json!({
                "op": "ask_open",
                "block": BLOCK,
                "args": {
                    "agent": "agy",
                    "hook_event_name": "PreToolUse",
                    "call_id": "call-agy-1",
                    "questions_json": concat!(
                        r#"[{"id":"q0","prompt":"Pick storage engine","multiSelect":false,"isTextOnly":false,"#,
                        r#""allowCustomInput":true,"options":[{"key":"1","label":"(Recommended) SQLite"},"#,
                        r#"{"key":"2","label":"DuckDB"},{"key":"3","label":"SQLite"}]},{"id":"q1","prompt":"Extra modules","#,
                        r#""multiSelect":true,"isTextOnly":false,"allowCustomInput":true,"#,
                        r#""options":[{"key":"1","label":"Metrics"},{"key":"2","label":"Tracing"}]}]"#,
                    ),
                },
            })
        );
        assert_eq!(request_json(&[], agy_pre()), Some(agy));

        // The questions text is JSON of its own: quotes and line ends escaped, `/` and other
        // scripts as they are.
        let tricky = json!({ "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
            "tool_input": { "questions": [{ "question": "Use \"a/b\"\nor 数据库?" }] } });
        let request = request_json(&["--agent", "claude"], tricky).unwrap();
        let text = request["args"]["questions_json"].as_str().unwrap();
        assert_eq!(
            text,
            r#"[{"id":"q0","prompt":"Use \"a/b\"\nor 数据库?","multiSelect":false,"isTextOnly":true,"allowCustomInput":true,"options":[]}]"#
        );
        assert!(request["args"].get("call_id").is_none());
        // On the wire: one line, the fields of `LocalControlRequest`.
        let line = build_request(&Options::default(), BLOCK, &bytes(claude_pre())).unwrap().encode();
        assert!(!line.contains('\n'));
        assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["op"], "ask_open");
    }

    #[test]
    fn ask_hook_sends_ask_close_for_an_answer_or_a_failure() {
        let answered = json!({
            "hook_event_name": "PostToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "tool_response": { "answers": { "Which database should we use?": "SQLite (Recommended)" } },
        });
        let expected = json!({
            "op": "ask_close",
            "block": BLOCK,
            "args": {
                "agent": "claude",
                "hook_event_name": "PostToolUse",
                "failed": false,
                "call_id": "toolu_claude_1",
                "summary": "SQLite (Recommended)",
            },
        });
        assert_eq!(request_json(&["--agent", "claude", "--phase", "post"], answered.clone()), Some(expected.clone()));
        // Without --phase the payload's event decides.
        assert_eq!(request_json(&["--agent", "claude"], answered.clone()), Some(expected));

        let failed = json!({
            "hook_event_name": "PostToolUseFailure",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "error": "User cancelled",
        });
        assert_eq!(
            request_json(&["--agent", "claude"], failed),
            Some(json!({
                "op": "ask_close",
                "block": BLOCK,
                "args": { "agent": "claude", "hook_event_name": "PostToolUseFailure", "failed": true, "call_id": "toolu_claude_1" },
            }))
        );

        let agy_cancel = json!({
            "hookEventName": "PostToolUse",
            "toolCall": { "id": "call-agy-99", "name": "ask_question" },
            "error": "cancelled",
        });
        assert_eq!(
            request_json(&["--agent", "agy"], agy_cancel),
            Some(json!({
                "op": "ask_close",
                "block": BLOCK,
                "args": { "agent": "agy", "hook_event_name": "PostToolUse", "failed": true, "call_id": "call-agy-99" },
            }))
        );

        // A phase flag that does not fit the payload, the other agent's payload, another tool,
        // no payload: nothing is sent.
        assert_eq!(request_json(&["--agent", "claude", "--phase", "pre"], answered.clone()), None);
        assert_eq!(request_json(&["--agent", "claude", "--phase", "post"], claude_pre()), None);
        assert_eq!(request_json(&["--agent", "agy"], claude_pre()), None);
        assert_eq!(request_json(&["--agent", "claude"], agy_pre()), None);
        assert_eq!(request_json(&["--agent", "codex"], agy_pre()).map(|r| r["args"]["agent"].clone()), Some(json!("agy")));
        assert_eq!(request_json(&[], json!({ "hook_event_name": "PreToolUse", "tool_name": "Bash" })), None);
        assert_eq!(build_request(&Options::default(), BLOCK, b""), None);
    }

    /// A scratch directory only this user can enter, as the client requires of a socket's parent.
    #[cfg(unix)]
    fn private_dir() -> std::path::PathBuf {
        use std::os::unix::fs::PermissionsExt;
        use std::sync::atomic::{AtomicUsize, Ordering};
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let dir = std::env::temp_dir()
            .join(format!("fah-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        dir
    }

    /// `testAskHookCommandIsNonBlockingForPreAndPostToolUse`, against a real socket.
    #[cfg(unix)]
    #[test]
    fn ask_hook_tells_the_control_socket_and_always_exits_zero() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::net::UnixListener;

        let dir = private_dir();
        let socket = dir.join("s");
        let listener = UnixListener::bind(&socket).unwrap();
        std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600)).unwrap();
        let server = std::thread::spawn(move || {
            let mut lines = Vec::new();
            for reply in [r#"{"ok":true,"protocol":1,"accepted":true}"#, r#"{"ok":false,"protocol":1,"error":"no"}"#] {
                let (stream, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(stream);
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                lines.push(line);
                let mut stream = reader.into_inner();
                stream.write_all(format!("{reply}\n").as_bytes()).unwrap();
            }
            lines
        });

        let pane = "11111111-2222-4333-8444-555555555555";
        let env: Env = [
            (PANE_ENV.to_string(), format!(" {pane}\n")),
            (crate::request::SOCKET_ENV.to_string(), socket.to_string_lossy().into_owned()),
        ]
        .into_iter()
        .collect();
        let pre = bytes(json!({
            "hook_event_name": "PreToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_99",
            "tool_input": { "questions": [{
                "question": "Proceed with migration?",
                "multiSelect": false,
                "options": [{ "label": "Yes" }, { "label": "No" }],
            }] },
        }));
        assert_eq!(run_with_payload(&args(&["--agent", "claude", "--phase", "pre"]), &env, &pre), 0);
        // The phase is read from the payload; a refusal from the server changes nothing.
        let post = bytes(json!({
            "hookEventName": "PostToolUse",
            "toolCall": { "id": "call-agy-99", "name": "ask_question" },
            "error": "cancelled",
        }));
        assert_eq!(run_with_payload(&args(&["--agent", "agy"]), &env, &post), 0);

        let lines = server.join().unwrap();
        let opened: Value = serde_json::from_str(&lines[0]).unwrap();
        assert!(lines[0].ends_with('\n'));
        assert_eq!(opened["op"], "ask_open");
        assert_eq!(opened["block"], format!("block:{pane}"));
        assert_eq!(opened["args"]["agent"], "claude");
        assert_eq!(opened["args"]["hook_event_name"], "PreToolUse");
        assert_eq!(opened["args"]["call_id"], "toolu_99");
        let questions: Value = serde_json::from_str(opened["args"]["questions_json"].as_str().unwrap()).unwrap();
        assert_eq!(
            questions,
            json!([{
                "id": "q0", "prompt": "Proceed with migration?", "multiSelect": false, "isTextOnly": false,
                "allowCustomInput": true,
                "options": [{ "key": "Yes", "label": "Yes" }, { "key": "No", "label": "No" }],
            }])
        );
        assert_eq!(
            serde_json::from_str::<Value>(&lines[1]).unwrap(),
            json!({
                "op": "ask_close",
                "block": format!("block:{pane}"),
                "args": { "agent": "agy", "hook_event_name": "PostToolUse", "failed": true, "call_id": "call-agy-99" },
            })
        );

        // Nobody listening any more, or no socket there at all: still 0.
        assert_eq!(run_with_payload(&args(&["--agent", "claude"]), &env, &pre), 0);
        let _ = std::fs::remove_file(&socket);
        assert_eq!(run_with_payload(&args(&["--agent", "claude"]), &env, &pre), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ask_hook_outside_a_fugue_terminal_says_nothing() {
        let pre = bytes(claude_pre());
        // No pane, or a blank one: it returns before looking for any socket.
        assert_eq!(run_with_payload(&args(&["--agent", "claude", "--phase", "pre"]), &Env::new(), &pre), 0);
        let blank: Env = [(PANE_ENV.to_string(), "  ".to_string())].into_iter().collect();
        assert_eq!(run_with_payload(&args(&["--agent", "claude"]), &blank, &pre), 0);
    }
}
