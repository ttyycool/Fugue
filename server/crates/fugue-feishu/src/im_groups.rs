//! The bot's chat and message lookups the bridge's groups, topic sharing and quoted messages
//! need: listing a group's bots, creating a group, reading and renaming a group, reading a
//! message (a quote or a forward), and probing the group-messages scope. Ports of the Mac app's
//! `FeishuBridgeMessaging` calls (`FeishuBridgeTransport.swift`), on the server's IM client.

use anyhow::{anyhow, Result};
use fugue_protocol::FeishuConfigDto;
use serde_json::{json, Value};

use crate::bridge::group_mentions::FeishuChatBot;
use crate::im::{FeishuChatInfo, FeishuDiscoveredChat, FeishuIMClient};

/// The HTTP status and Feishu code of an IM error (`Feishu API error (http=…, code=…)`).
pub fn api_error_codes(err: &anyhow::Error) -> (Option<u16>, Option<i64>) {
    let text = err.to_string();
    let number_after = |key: &str| -> Option<String> {
        let start = text.find(key)? + key.len();
        let digits: String = text[start..].chars().take_while(|c| c.is_ascii_digit() || *c == '-').collect();
        (!digits.is_empty()).then_some(digits)
    };
    (
        number_after("http=").and_then(|d| d.parse().ok()),
        number_after("code=").and_then(|d| d.parse().ok()),
    )
}

/// A path segment with everything but unreserved characters percent-encoded.
fn segment(raw: &str) -> String {
    let mut out = String::new();
    for b in raw.trim().bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

impl FeishuIMClient {
    /// `createGroupChat`: a private group named `name` with the owner in it (and as its owner).
    pub async fn create_group_chat(&self, cfg: &FeishuConfigDto, name: &str, owner_open_id: &str) -> Result<FeishuDiscoveredChat> {
        let owner = owner_open_id.trim();
        if owner.is_empty() {
            return Err(anyhow!("Feishu is not configured"));
        }
        let val = self
            .authed_request(
                cfg,
                reqwest::Method::POST,
                "/open-apis/im/v1/chats?user_id_type=open_id",
                Some(json!({
                    "name": name,
                    "owner_id": owner,
                    "user_id_list": [owner],
                    "chat_mode": "group",
                    "chat_type": "private",
                })),
            )
            .await?;
        let chat_id = val
            .pointer("/data/chat_id")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
            .ok_or_else(|| anyhow!("Missing chat_id in create chat response"))?;
        Ok(FeishuDiscoveredChat { chat_id: chat_id.to_string(), name: name.to_string(), chat_mode: "group".into() })
    }

    /// `listChatBots`: the group's bots; `bot_id` is the open id this app sees in their mentions.
    pub async fn list_chat_bots(&self, cfg: &FeishuConfigDto, chat_id: &str) -> Result<Vec<FeishuChatBot>> {
        let val = self
            .authed_request(cfg, reqwest::Method::GET, &format!("/open-apis/im/v1/chats/{}/members/bots", segment(chat_id)), None)
            .await?;
        let items = val
            .pointer("/data/items")
            .and_then(Value::as_array)
            .ok_or_else(|| anyhow!("Missing items in chat bots response"))?;
        Ok(items
            .iter()
            .filter_map(|item| {
                let text = |k: &str| item.get(k).and_then(Value::as_str).unwrap_or("").trim().to_string();
                let (open_id, name) = (text("bot_id"), text("bot_name"));
                (!open_id.is_empty() || !name.is_empty()).then(|| FeishuChatBot::new(open_id, name))
            })
            .collect())
    }

    /// `fetchChatName`.
    pub async fn fetch_chat_name(&self, cfg: &FeishuConfigDto, chat_id: &str) -> Result<String> {
        let val = self.authed_request(cfg, reqwest::Method::GET, &format!("/open-apis/im/v1/chats/{}", segment(chat_id)), None).await?;
        val.pointer("/data/name")
            .and_then(Value::as_str)
            .map(|n| n.trim().to_string())
            .ok_or_else(|| anyhow!("Missing name in chat info response"))
    }

    /// `fetchChatInfo` (`GET /im/v1/chats/:chat_id`): the chat's name and mode. Fails when the
    /// chat does not exist or the bot is not in it.
    pub async fn fetch_chat_info(&self, cfg: &FeishuConfigDto, chat_id: &str) -> Result<FeishuChatInfo> {
        let val = self.authed_request(cfg, reqwest::Method::GET, &format!("/open-apis/im/v1/chats/{}", segment(chat_id)), None).await?;
        let external = val.pointer("/data/external").and_then(Value::as_bool);
        let user_count = val.pointer("/data/user_count").and_then(|v| v.as_u64().or_else(|| v.as_str()?.parse().ok()));
        let name = val.pointer("/data/name").and_then(Value::as_str).unwrap_or_default().trim().to_string();
        if name.is_empty() && external.is_none() {
            return Err(anyhow!("Missing name in chat info response"));
        }
        let chat_mode = val.pointer("/data/chat_mode").and_then(Value::as_str).map(str::trim).filter(|m| !m.is_empty()).map(str::to_string);
        Ok(FeishuChatInfo { chat_id: chat_id.to_string(), name, chat_mode, external, user_count })
    }

    /// `updateChatName`.
    pub async fn update_chat_name(&self, cfg: &FeishuConfigDto, chat_id: &str, name: &str) -> Result<()> {
        self.authed_request(cfg, reqwest::Method::PUT, &format!("/open-apis/im/v1/chats/{}", segment(chat_id)), Some(json!({ "name": name })))
            .await?;
        Ok(())
    }

    /// `GET /im/v1/messages/{id}`: the message's items (a forward's children follow it). With
    /// `raw_card_content`, Card 2.0 cards come with their full elements.
    pub async fn fetch_message_items(&self, cfg: &FeishuConfigDto, message_id: &str, raw_card_content: bool) -> Result<Vec<Value>> {
        let mut path = format!("/open-apis/im/v1/messages/{}?user_id_type=open_id", segment(message_id));
        if raw_card_content {
            path.push_str("&card_msg_content_type=raw_card_content");
        }
        let val = self.authed_request(cfg, reqwest::Method::GET, &path, None).await?;
        Ok(val.pointer("/data/items").and_then(Value::as_array).cloned().unwrap_or_default())
    }

    /// `probeGroupAllMessageScope`: whether the app may read every group message
    /// (`im:message.group_msg`); `None` when the probe says nothing.
    pub async fn probe_group_all_message_scope(&self, cfg: &FeishuConfigDto, chat_id: &str) -> Option<bool> {
        let chat = chat_id.trim();
        if !chat.starts_with("oc_") {
            return None;
        }
        let path = format!("/open-apis/im/v1/messages?container_id_type=chat&container_id={}&page_size=1", segment(chat));
        match self.authed_request(cfg, reqwest::Method::GET, &path, None).await {
            Ok(_) => Some(true),
            Err(err) => {
                let text = err.to_string();
                (api_error_codes(&err).1 == Some(230027) || text.contains("im:message.group_msg")).then_some(false)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn error_codes_are_read_from_the_clients_errors() {
        let err = anyhow!("Feishu API error (http=400, code=232002): no permission");
        assert_eq!(api_error_codes(&err), (Some(400), Some(232002)));
        assert_eq!(api_error_codes(&anyhow!("timed out")), (None, None));
    }

    #[test]
    fn path_segments_are_escaped() {
        assert_eq!(segment(" oc_a/b?c "), "oc_a%2Fb%3Fc");
    }
}
