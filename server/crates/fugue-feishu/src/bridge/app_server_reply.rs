//! A Feishu reply to a topic whose Codex/TRAE runs on the server's app-server: the prompt goes in
//! as `turn/start` (or `turn/steer` while a turn runs) and an answer to an approval or a question
//! as the response the app-server waits for, through the server (`ServerBridge::app_server_*`),
//! never as keystrokes. The words people reply with map to the CLI's own choices: `1` / `y`
//! accept, `2` / `p` accept for the session, `3` / `n` / `esc` decline; anything else declines and
//! is sent as the next prompt, as the CLI's "No, and tell Codex what to do differently" does.

use serde_json::{json, Value};

/// What to do with a reply text.
#[derive(Debug, Clone, PartialEq)]
pub enum AppServerReply {
    /// `app_server.respond` params (without `block_id`).
    Respond(Value),
    /// Decline the request, then send the text as a prompt.
    DeclineThenPrompt(String),
    Prompt(String),
}

fn decision_word(text: &str) -> Option<&'static str> {
    let t = text.trim().trim_end_matches(['.', '。', '!', '！']).to_lowercase();
    Some(match t.as_str() {
        "1" | "y" | "yes" | "ok" | "approve" | "accept" | "allow" | "同意" | "允许" | "批准" | "是" | "好" | "可以" => "accept",
        "2" | "p" | "always" | "accept for session" | "总是允许" | "总是" | "本次会话允许" => "accept_for_session",
        "3" | "n" | "no" | "deny" | "decline" | "esc" | "拒绝" | "不" | "否" | "不同意" => "decline",
        "cancel" | "取消" | "中止" => "cancel",
        _ => return None,
    })
}

/// The reply for `text`, given the thread's first pending request (`app_server.block`'s
/// `pending_requests[0]`), if any.
pub fn classify(text: &str, pending: Option<&Value>) -> AppServerReply {
    let Some(request) = pending else { return AppServerReply::Prompt(text.to_string()) };
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    match request.get("kind").and_then(Value::as_str).unwrap_or("") {
        "command" | "file_change" | "permissions" => match decision_word(text) {
            Some(decision) => AppServerReply::Respond(json!({ "request_id": id, "decision": decision })),
            None => AppServerReply::DeclineThenPrompt(text.to_string()),
        },
        "user_input" => {
            let questions = request.get("questions").and_then(Value::as_array).cloned().unwrap_or_default();
            let Some(first) = questions.first() else { return AppServerReply::Prompt(text.to_string()) };
            let qid = first.get("id").and_then(Value::as_str).unwrap_or("").to_string();
            let options: Vec<String> = first
                .get("options")
                .and_then(Value::as_array)
                .map(|o| o.iter().filter_map(|x| x.get("label").and_then(Value::as_str).map(String::from)).collect())
                .unwrap_or_default();
            // "2" picks the second option; "1,3" several; anything else is the user's own answer.
            let picks: Option<Vec<String>> = text
                .split([',', '，', ' '])
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.trim().parse::<usize>().ok().and_then(|n| options.get(n.wrapping_sub(1)).cloned()))
                .collect();
            let answers = match picks.filter(|p| !p.is_empty()) {
                Some(p) => p,
                None => vec![text.trim().to_string()],
            };
            AppServerReply::Respond(json!({ "request_id": id, "answers": { qid: answers } }))
        }
        "elicitation" => AppServerReply::Respond(json!({
            "request_id": id,
            "decision": decision_word(text).unwrap_or("decline"),
        })),
        _ => AppServerReply::Prompt(text.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approvals_take_the_clis_choice_words() {
        let req = json!({ "id": 7, "kind": "command" });
        assert_eq!(classify("1", Some(&req)), AppServerReply::Respond(json!({ "request_id": 7, "decision": "accept" })));
        assert_eq!(classify("同意", Some(&req)), AppServerReply::Respond(json!({ "request_id": 7, "decision": "accept" })));
        assert_eq!(classify("p", Some(&req)), AppServerReply::Respond(json!({ "request_id": 7, "decision": "accept_for_session" })));
        assert_eq!(classify("3", Some(&req)), AppServerReply::Respond(json!({ "request_id": 7, "decision": "decline" })));
        assert_eq!(classify("use rg instead", Some(&req)), AppServerReply::DeclineThenPrompt("use rg instead".into()));
    }

    #[test]
    fn questions_take_option_numbers_or_free_text() {
        let req = json!({ "id": "q", "kind": "user_input", "questions": [
            { "id": "color", "question": "Which?", "options": [{ "label": "Red" }, { "label": "Blue" }] }
        ]});
        assert_eq!(classify("2", Some(&req)), AppServerReply::Respond(json!({ "request_id": "q", "answers": { "color": ["Blue"] } })));
        assert_eq!(classify("1,2", Some(&req)), AppServerReply::Respond(json!({ "request_id": "q", "answers": { "color": ["Red", "Blue"] } })));
        assert_eq!(classify("green", Some(&req)), AppServerReply::Respond(json!({ "request_id": "q", "answers": { "color": ["green"] } })));
    }

    #[test]
    fn without_a_request_it_is_a_prompt() {
        assert_eq!(classify("hello", None), AppServerReply::Prompt("hello".into()));
    }
}
