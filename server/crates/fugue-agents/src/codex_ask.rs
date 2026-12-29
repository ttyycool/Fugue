//! Codex's asynchronous questions to the user (codex 0.179; TRAE, a Codex fork, the same).
//!
//! The model calls `request_user_input_async {"questions": [{"title", "options"?}]}`. The call
//! returns `{"accepted":true}` at once and the turn goes on: it neither waits nor ends. The terminal
//! UI shows the question (in the rollout an `item_completed` `AgentMessage` whose id is the call
//! id, `delivery: "async"`, `questions` as given; over the app-server an `item/completed`
//! `agentMessage` with the same fields) and the user's answer comes back later as an ordinary user
//! message, a turn of its own or steered into the running one:
//!
//! ```text
//! <send_user_message_question_reply>
//! [{"answer":"…","question":"<title>","questionItemId":"[\"request_user_input_async\",\"<call id>\",<index>]"}]
//! </send_user_message_question_reply>
//! ```
//!
//! `send_message_to_user_async {"message"}` is the same without questions: a message for the user
//! (`AgentMessage`, `delivery: "async"`), accepted at once.
//!
//! This module reads and writes those shapes for the transcripts (Fugue Agents, the web Agents
//! mode, Feishu cards), the activity (an unanswered question is the user's turn once the
//! agent's own is over) and the answer
//! Fugue Agents sends back.

use serde_json::{json, Value};

/// The asking tool's name.
pub const ASK_TOOL: &str = "request_user_input_async";
/// The message tool's name.
pub const MESSAGE_TOOL: &str = "send_message_to_user_async";
/// The tag around a reply.
pub const REPLY_OPEN: &str = "<send_user_message_question_reply>";
pub const REPLY_CLOSE: &str = "</send_user_message_question_reply>";
/// The `picker_kind` of a pending async question of `agent` (`codex` or `traex`): answered with
/// a reply message, not keys (`codex_async`, `traex_async`).
pub fn picker_kind(agent: &str) -> String {
    format!("{}_async", if agent == "traex" { "traex" } else { "codex" })
}

/// Whether a pending question's `picker_kind` is an async question's.
pub fn is_async_picker(kind: &str) -> bool {
    kind.ends_with("_async")
}
/// The row a question shows as in a transcript: Claude Code's AskUserQuestion's.
pub const QUESTION_TOOL_NAME: &str = "AskUserQuestion";

/// One question of a call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Question {
    pub title: String,
    pub options: Vec<String>,
}

/// The questions in `{"questions": [...]}` (a call's arguments, or an item carrying them).
pub fn questions(value: &Value) -> Vec<Question> {
    value
        .get("questions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|q| {
            let title = q.get("title").and_then(Value::as_str)?.trim().to_string();
            let options = q
                .get("options")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|o| !o.is_empty())
                .map(String::from)
                .collect();
            (!title.is_empty()).then_some(Question { title, options })
        })
        .collect()
}

/// The questions of a call's raw `arguments` string.
pub fn questions_in_arguments(arguments: &str) -> Vec<Question> {
    serde_json::from_str::<Value>(arguments).map(|v| questions(&v)).unwrap_or_default()
}

/// The questions of an async agent message (rollout `AgentMessage` or app-server `agentMessage`),
/// empty for any other item.
pub fn questions_of_item(item: &Value) -> Vec<Question> {
    if item.get("delivery").and_then(Value::as_str) != Some("async") {
        return Vec::new();
    }
    questions(item)
}

/// An async agent message without questions (`send_message_to_user_async`).
pub fn is_async_message(item: &Value) -> bool {
    item.get("delivery").and_then(Value::as_str) == Some("async") && questions(item).is_empty()
}

/// The message of `send_message_to_user_async`'s arguments.
pub fn message_in_arguments(arguments: &str) -> Option<String> {
    let v: Value = serde_json::from_str(arguments).ok()?;
    v.get("message").and_then(Value::as_str).map(str::trim).filter(|m| !m.is_empty()).map(String::from)
}

/// One answer of a reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Answer {
    pub call_id: String,
    pub index: usize,
    pub question: String,
    pub answer: String,
}

/// The answers of a reply message; None when `text` is not one.
pub fn parse_reply(text: &str) -> Option<Vec<Answer>> {
    let trimmed = text.trim();
    let inner = trimmed.strip_prefix(REPLY_OPEN)?.strip_suffix(REPLY_CLOSE)?;
    let entries: Vec<Value> = serde_json::from_str(inner.trim()).ok()?;
    let answers: Vec<Answer> = entries
        .iter()
        .filter_map(|e| {
            let id: Vec<Value> = serde_json::from_str(e.get("questionItemId")?.as_str()?).ok()?;
            let call_id = id.get(1)?.as_str()?.to_string();
            let index = id.get(2).and_then(Value::as_u64).unwrap_or(0) as usize;
            Some(Answer {
                call_id,
                index,
                question: e.get("question").and_then(Value::as_str).unwrap_or("").to_string(),
                answer: e.get("answer").and_then(Value::as_str).unwrap_or("").to_string(),
            })
        })
        .collect();
    Some(answers)
}

/// What a reply shows as in a conversation: the answer, or "question: answer" for several.
pub fn reply_summary(answers: &[Answer]) -> String {
    match answers {
        [one] => one.answer.clone(),
        many => many.iter().map(|a| format!("{}: {}", a.question, a.answer)).collect::<Vec<_>>().join("\n"),
    }
}

/// The reply message that answers `call_id`'s questions: `(index, question title, answer)` each.
pub fn reply_text(call_id: &str, answers: &[(usize, &str, &str)]) -> String {
    let entries: Vec<Value> = answers
        .iter()
        .map(|(index, question, answer)| {
            json!({
                "answer": answer,
                "question": question,
                "questionItemId": json!([ASK_TOOL, call_id, index]).to_string(),
            })
        })
        .collect();
    format!("{REPLY_OPEN}\n{}\n{REPLY_CLOSE}", Value::Array(entries))
}

/// The question rows of a transcript tool (`AskUserQuestion`'s): `output` lists the questions with
/// their options, `detail` is the first title.
pub fn tool_detail_and_output(questions: &[Question]) -> (String, String) {
    let detail = questions.first().map(|q| q.title.clone()).unwrap_or_default();
    let output = questions
        .iter()
        .map(|q| std::iter::once(q.title.clone()).chain(q.options.iter().map(|o| format!("  · {o}"))).collect::<Vec<_>>().join("\n"))
        .collect::<Vec<_>>()
        .join("\n\n");
    (detail, output)
}

/// The question an unanswered call leaves, following a rollout or thread in order: an ask sets
/// it, a reply to it (or any later prompt of the user's: they answered by typing) clears it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Outstanding {
    pub call_id: String,
    pub questions: Vec<Question>,
}

impl Outstanding {
    /// What the status line says while it waits: the first question.
    pub fn message(&self) -> String {
        self.questions.first().map(|q| q.title.clone()).unwrap_or_default()
    }
}

/// Follows async questions through a conversation's records.
#[derive(Debug, Clone, Default)]
pub struct AskFold {
    pub outstanding: Option<Outstanding>,
}

impl AskFold {
    /// The model asked (a call, or the agent message showing it; the same call id twice is one).
    pub fn asked(&mut self, call_id: &str, questions: Vec<Question>) {
        if questions.is_empty() || call_id.is_empty() {
            return;
        }
        if self.outstanding.as_ref().is_some_and(|o| o.call_id == call_id) {
            return;
        }
        self.outstanding = Some(Outstanding { call_id: call_id.to_string(), questions });
    }

    /// The user sent a message: a reply answers its call; any other prompt answers too.
    pub fn user_message(&mut self, text: &str) {
        if text.trim().is_empty() {
            return;
        }
        match parse_reply(text) {
            Some(answers) => {
                if self.outstanding.as_ref().is_some_and(|o| answers.iter().any(|a| a.call_id == o.call_id)) {
                    self.outstanding = None;
                }
            }
            None => self.outstanding = None,
        }
    }

    /// One rollout record (`response_item` `function_call`, `event_msg` `item_completed`
    /// `AgentMessage` / `UserMessage`, legacy `event_msg` `user_message`).
    pub fn rollout_record(&mut self, obj: &Value) {
        let payload = obj.get("payload").unwrap_or(obj);
        let ptype = payload.get("type").and_then(Value::as_str).unwrap_or("");
        match ptype {
            "function_call" if payload.get("name").and_then(Value::as_str) == Some(ASK_TOOL) => {
                let call = payload.get("call_id").and_then(Value::as_str).unwrap_or("");
                let args = payload.get("arguments").and_then(Value::as_str).unwrap_or("");
                self.asked(call, questions_in_arguments(args));
            }
            "item_completed" => {
                let Some(item) = payload.get("item") else { return };
                match item.get("type").and_then(Value::as_str) {
                    Some("AgentMessage") => {
                        let id = item.get("id").and_then(Value::as_str).unwrap_or("");
                        self.asked(id, questions_of_item(item));
                    }
                    Some("UserMessage") => self.user_message(&joined_text(item.get("content"))),
                    _ => {}
                }
            }
            "user_message" => {
                if let Some(m) = payload.get("message").and_then(Value::as_str) {
                    self.user_message(m);
                }
            }
            _ => {}
        }
    }
}

/// A rollout's `content` parts joined (text parts only).
pub fn joined_text(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(parts)) => parts
            .iter()
            .filter_map(|p| match p {
                Value::String(s) => Some(s.as_str()),
                Value::Object(o) => o.get("text").and_then(Value::as_str),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reply_names_its_call_and_round_trips() {
        let text = reply_text("call_q1", &[(0, "Which one?", "The second"), (1, "Why?", "-because")]);
        assert!(text.starts_with("<send_user_message_question_reply>\n[{\"answer\":\"The second\",\"question\":\"Which one?\",\"questionItemId\":\"[\\\"request_user_input_async\\\",\\\"call_q1\\\",0]\"}"), "{text}");
        assert!(text.ends_with("]\n</send_user_message_question_reply>"));
        let answers = parse_reply(&text).unwrap();
        assert_eq!(answers.len(), 2);
        assert_eq!(answers[1], Answer { call_id: "call_q1".into(), index: 1, question: "Why?".into(), answer: "-because".into() });
        assert_eq!(reply_summary(&answers[..1]), "The second");
        assert_eq!(reply_summary(&answers), "Which one?: The second\nWhy?: -because");
        assert_eq!(parse_reply("just a prompt"), None);
        // Keys in any order, as the TUI writes them.
        let other = "<send_user_message_question_reply>\n[{\"questionItemId\":\"[\\\"request_user_input_async\\\",\\\"call_z\\\",0]\",\"question\":\"Q\",\"answer\":\"A\"}]\n</send_user_message_question_reply>";
        assert_eq!(parse_reply(other).unwrap()[0].call_id, "call_z");
    }

    #[test]
    fn questions_come_from_calls_and_async_items_only() {
        let q = questions_in_arguments(r#"{"questions":[{"title":"Pick one","options":["A","B"]},{"title":"Anything else?"}]}"#);
        assert_eq!(q, vec![Question { title: "Pick one".into(), options: vec!["A".into(), "B".into()] }, Question { title: "Anything else?".into(), options: vec![] }]);
        let item = json!({ "type": "AgentMessage", "delivery": "async", "questions": [{ "title": "Pick one", "options": ["A"] }] });
        assert_eq!(questions_of_item(&item).len(), 1);
        assert!(questions_of_item(&json!({ "type": "AgentMessage", "questions": [{ "title": "x" }] })).is_empty());
        assert!(is_async_message(&json!({ "delivery": "async", "text": "heads up" })));
        assert_eq!(message_in_arguments(r#"{"message":" Blocked on the VPN "}"#).as_deref(), Some("Blocked on the VPN"));
        let (detail, output) = tool_detail_and_output(&q);
        assert_eq!(detail, "Pick one");
        assert_eq!(output, "Pick one\n  · A\n  · B\n\nAnything else?");
        assert_eq!((picker_kind("codex"), picker_kind("traex")), ("codex_async".to_string(), "traex_async".to_string()));
        assert!(is_async_picker("traex_async") && !is_async_picker("codex"));
    }

    #[test]
    fn the_fold_waits_until_a_reply_or_a_prompt() {
        let ask = json!({ "type": "response_item", "payload": { "type": "function_call", "name": ASK_TOOL, "call_id": "call_1", "arguments": "{\"questions\":[{\"title\":\"Deploy now?\",\"options\":[\"Yes\",\"Later\"]}]}" } });
        let shown = json!({ "type": "event_msg", "payload": { "type": "item_completed", "item": { "type": "AgentMessage", "id": "call_1", "delivery": "async", "questions": [{ "title": "Deploy now?", "options": ["Yes", "Later"] }], "content": [{ "type": "Text", "text": "Deploy now?\n- Yes\n- Later" }] } } });
        let user = |text: &str| json!({ "type": "event_msg", "payload": { "type": "item_completed", "item": { "type": "UserMessage", "content": [{ "type": "text", "text": text }] } } });
        let mut fold = AskFold::default();
        fold.rollout_record(&ask);
        fold.rollout_record(&shown);
        assert_eq!(fold.outstanding.as_ref().map(|o| o.message()), Some("Deploy now?".into()));
        // A reply to another call leaves it waiting; its own reply answers it.
        fold.rollout_record(&user(&reply_text("call_0", &[(0, "Old", "x")])));
        assert!(fold.outstanding.is_some());
        fold.rollout_record(&user(&reply_text("call_1", &[(0, "Deploy now?", "Later")])));
        assert!(fold.outstanding.is_none());
        // Answered by typing a prompt instead.
        fold.rollout_record(&ask.clone());
        assert!(fold.outstanding.is_some());
        fold.rollout_record(&user("hold off, the VPN is down"));
        assert!(fold.outstanding.is_none());
    }
}
