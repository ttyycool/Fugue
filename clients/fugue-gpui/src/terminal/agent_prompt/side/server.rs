//! The server that owns the PTY also owns its side-chat ID and input focus.
use super::{commands, Agent, Failure, TerminalPane};
use crate::{remote::FugueClient, terminal::Backend};
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub(crate) struct Exchange {
    pub question: String,
    pub state: String,
    pub answer: String,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub(crate) struct Card {
    pub id: String,
    #[serde(flatten)]
    pub latest: Exchange,
    pub markdown: bool,
    pub partial: bool,
    pub streaming: bool,
    pub panel_open: bool,
    pub followed: bool,
    #[serde(default)]
    pub chat: bool,
    #[serde(default)]
    pub asks: bool,
    pub waits: Option<String>,
    #[serde(default)]
    pub exchanges: Vec<Exchange>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct Reply {
    pub side_question: Option<Card>,
    pub refused: Option<String>,
    pub chats: Option<bool>,
}

#[derive(Clone)]
pub(crate) struct Route {
    client: Arc<FugueClient>,
    block: String,
    pub chats: bool,
}

#[derive(Debug)]
pub(crate) enum Request {
    Read,
    Ask(String, String),
    Dismiss(String),
    Close,
    Leave,
}

impl Request {
    fn params(&self, block: &str) -> serde_json::Value {
        match self {
            Self::Read => json!({"block_id":block, "op":"read"}),
            Self::Leave => json!({"block_id":block, "op":"leave"}),
            Self::Close => json!({"block_id":block, "op":"close"}),
            Self::Dismiss(id) => json!({"block_id":block, "op":"dismiss", "id":id}),
            Self::Ask(id, text) => json!({"block_id":block, "op":"ask", "id":id, "text":text}),
        }
    }
}

impl Route {
    pub(crate) fn call(&self, op: Request) -> Option<Reply> {
        if !self.chats && matches!(op, Request::Ask(..) | Request::Dismiss(_)) {
            return None;
        }
        let value = self
            .client
            .call_rpc("block.side_question", op.params(&self.block))
            .ok()?;
        if value.get("side_question").is_none() && value.get("refused").is_none() {
            return None;
        }
        serde_json::from_value(value).ok()
    }

    pub(super) fn leave(&self) -> Result<(), Failure> {
        self.call(Request::Leave)
            .filter(|r| r.refused.is_none())
            .map(|_| ())
            .ok_or(Failure::Gate)
    }
}

pub(crate) fn recognized(program: &str) -> bool {
    matches!(
        commands::cli(program),
        "claude" | "codex" | "traex" | "cursor" | "agy"
    )
}

impl TerminalPane {
    pub(crate) fn side_route(&self, agent: &Agent) -> Option<Route> {
        if !recognized(&agent.program) {
            return None;
        }
        let backend = self.backend.lock().ok()?;
        let Backend::Server {
            client, block_id, ..
        } = backend.as_ref()?
        else {
            return None;
        };
        let (read, chats) = client.side_question_support();
        if !read || (commands::cli(&agent.program) == "claude" && !chats) {
            return None;
        }
        Some(Route {
            client: client.clone(),
            block: block_id.clone(),
            chats,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_followups_carry_text_and_both_mutations_bind_the_chat() {
        assert_eq!(
            Request::Ask("chat".into(), "继续".into()).params("b"),
            json!({"op":"ask","block_id":"b","id":"chat","text":"继续"})
        );
        assert_eq!(
            Request::Dismiss("chat".into()).params("b"),
            json!({"op":"dismiss","block_id":"b","id":"chat"})
        );
        assert_eq!(
            Request::Leave.params("b"),
            json!({"op":"leave","block_id":"b"})
        );
    }

    #[test]
    fn old_server_can_return_a_panel_without_chat_fields() {
        let r: Reply = serde_json::from_value(json!({"side_question":{
            "id":"q","question":"one","answer":"two","state":"answered","markdown":false,
            "partial":false,"streaming":false,"panel_open":true,"followed":false
        }}))
        .unwrap();
        let card = r.side_question.unwrap();
        assert!(!card.chat && !card.asks && card.exchanges.is_empty());
        assert_eq!(card.latest.answer, "two");
    }
}
