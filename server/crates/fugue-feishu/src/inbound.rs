use serde_json::Value;
use std::collections::BTreeMap;

/// One `@mention` of a message: its placeholder key (`@_user_1`), the person's or bot's open id
/// and display name. Any of them may be empty.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FeishuMessageMention {
    pub key: String,
    pub open_id: String,
    pub name: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FeishuInboundMessage {
    pub event_id: String,
    pub message_id: String,
    pub root_id: Option<String>,
    pub parent_id: Option<String>,
    pub chat_id: String,
    pub chat_type: String,
    pub sender_open_id: String,
    /// `user` for a person; another bot's message says `app`.
    pub sender_type: String,
    /// Feishu's `message_type`: `text`, `post`, `image`, `file`, `audio`, `media`, ...
    pub message_type: String,
    pub text: String,
    pub image_keys: Vec<String>,
    /// The open ids of the mentions (see `mention_details` for names and keys).
    pub mentions: Vec<String>,
    /// Every mention with its key and name, as the Mac app's parser reads them.
    pub mention_details: Vec<FeishuMessageMention>,
    /// The files and voice messages it carries (`file` and `audio` messages).
    pub file_attachments: Vec<FeishuFileReference>,
}

/// What an inbound attachment is (`FeishuInboundAttachmentKind`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub enum FeishuAttachmentKind {
    #[default]
    File,
    Audio,
}

/// A file or voice message to download (`FeishuFileReference`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct FeishuFileReference {
    pub message_id: String,
    pub file_key: String,
    pub file_name: Option<String>,
    pub kind: FeishuAttachmentKind,
    pub duration_ms: Option<i64>,
}

/// The attachment of a `file` or `audio` message's content (`extractContentDetails`).
pub fn extract_file_attachments(msg_type: &str, content_raw: &str, message_id: &str) -> Vec<FeishuFileReference> {
    if msg_type != "file" && msg_type != "audio" {
        return Vec::new();
    }
    let Ok(val) = serde_json::from_str::<Value>(content_raw) else {
        return Vec::new();
    };
    let key = val.get("file_key").and_then(Value::as_str).map(str::trim).unwrap_or("");
    if key.is_empty() {
        return Vec::new();
    }
    let reference = if msg_type == "file" {
        let name = val
            .get("file_name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|n| !n.is_empty())
            .map(String::from);
        FeishuFileReference { message_id: message_id.to_string(), file_key: key.to_string(), file_name: name, kind: FeishuAttachmentKind::File, duration_ms: None }
    } else {
        FeishuFileReference {
            message_id: message_id.to_string(),
            file_key: key.to_string(),
            file_name: None,
            kind: FeishuAttachmentKind::Audio,
            duration_ms: val.get("duration").and_then(Value::as_f64).map(|d| d as i64),
        }
    };
    vec![reference]
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FeishuInboundCardAction {
    pub event_id: String,
    pub operator_open_id: String,
    pub open_message_id: String,
    pub open_chat_id: Option<String>,
    pub action: String,
    pub block_id: Option<String>,
    pub value: Value,
    /// The button's value as strings (numbers and booleans as `1`/`0`), with the select's
    /// `option` and the element's `_name`, as the Mac app reads it.
    pub value_map: BTreeMap<String, String>,
    /// The submitted form's fields as strings (`action.form_value`).
    pub form_value: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FeishuInboundEvent {
    Message(FeishuInboundMessage),
    CardAction(FeishuInboundCardAction),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FeishuSlashCommand {
    Help,
    Sessions,
    Launch,
    Status { block_id: Option<String> },
    New { cwd: Option<String>, command: Option<String> },
    Stop { block_id: Option<String> },
    Web { block_id: Option<String> },
}

pub fn parse_slash_command(text: &str) -> Option<FeishuSlashCommand> {
    let trimmed = text.trim();
    if !trimmed.starts_with('/') {
        return None;
    }
    let mut parts = trimmed.split_whitespace();
    let cmd = parts.next()?.to_lowercase();
    let rest: Vec<&str> = parts.collect();
    match cmd.as_str() {
        "/help" | "/h" => Some(FeishuSlashCommand::Help),
        "/sessions" | "/ls" => Some(FeishuSlashCommand::Sessions),
        "/launch" | "/agent" => Some(FeishuSlashCommand::Launch),
        "/status" => Some(FeishuSlashCommand::Status {
            block_id: rest.first().map(|s| s.to_string()),
        }),
        "/stop" | "/ctrlc" => Some(FeishuSlashCommand::Stop {
            block_id: rest.first().map(|s| s.to_string()),
        }),
        "/web" | "/terminal" => Some(FeishuSlashCommand::Web {
            block_id: rest.first().map(|s| s.to_string()),
        }),
        "/new" => {
            let arg = rest.join(" ");
            if arg.is_empty() {
                Some(FeishuSlashCommand::New {
                    cwd: None,
                    command: None,
                })
            } else if arg.starts_with('/') || arg.starts_with('~') {
                Some(FeishuSlashCommand::New {
                    cwd: Some(arg),
                    command: None,
                })
            } else {
                Some(FeishuSlashCommand::New {
                    cwd: None,
                    command: Some(arg),
                })
            }
        }
        _ => None,
    }
}

pub fn parse_inbound_payload(payload: &[u8]) -> Option<FeishuInboundEvent> {
    let root: Value = serde_json::from_slice(payload).ok()?;
    let event_type = root
        .pointer("/header/event_type")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let event_id = root
        .pointer("/header/event_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    if event_type == "im.message.receive_v1" {
        let ev = root.get("event")?;
        let msg = ev.get("message")?;
        let message_id = msg.get("message_id")?.as_str()?.to_string();
        let chat_id = msg.get("chat_id")?.as_str()?.to_string();
        let chat_type = msg
            .get("chat_type")
            .and_then(|v| v.as_str())
            .unwrap_or("p2p")
            .to_string();
        let root_id = msg
            .get("root_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from);
        let parent_id = msg
            .get("parent_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from);
        let sender_open_id = ev
            .pointer("/sender/sender_id/open_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let sender_type = ev
            .pointer("/sender/sender_type")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        let msg_type = msg
            .get("message_type")
            .and_then(|v| v.as_str())
            .unwrap_or("text");
        let content_raw = msg.get("content").and_then(|v| v.as_str()).unwrap_or("{}");
        let (text, image_keys) = extract_message_content(msg_type, content_raw);
        let file_attachments = extract_file_attachments(msg_type, content_raw, &message_id);
        let mention_details: Vec<FeishuMessageMention> = msg
            .get("mentions")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|m| {
                        let text = |v: Option<&Value>| v.and_then(Value::as_str).unwrap_or("").to_string();
                        let mention = FeishuMessageMention {
                            key: text(m.get("key")),
                            open_id: {
                                let id = text(m.pointer("/id/open_id"));
                                if id.is_empty() { text(m.get("open_id")) } else { id }
                            },
                            name: text(m.get("name")),
                        };
                        (!mention.key.is_empty() || !mention.open_id.is_empty() || !mention.name.is_empty())
                            .then_some(mention)
                    })
                    .collect()
            })
            .unwrap_or_default();
        let mentions = mention_details
            .iter()
            .filter(|m| !m.open_id.is_empty())
            .map(|m| m.open_id.clone())
            .collect();

        return Some(FeishuInboundEvent::Message(FeishuInboundMessage {
            event_id,
            message_id,
            root_id,
            parent_id,
            chat_id,
            chat_type,
            sender_open_id,
            sender_type,
            message_type: msg_type.to_string(),
            text: strip_at_placeholders(&text),
            image_keys,
            mentions,
            mention_details,
            file_attachments,
        }));
    }

    if event_type == "card.action.trigger" {
        let ev = root.get("event")?;
        let operator_open_id = ev
            .pointer("/operator/open_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let open_message_id = ev
            .pointer("/context/open_message_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let open_chat_id = ev
            .pointer("/context/open_chat_id")
            .and_then(|v| v.as_str())
            .map(String::from);
        let value = ev
            .pointer("/action/value")
            .cloned()
            .unwrap_or(Value::Null);
        let mut value_map = flatten_string_map(ev.pointer("/action/value"), false);
        for (field, key) in [("option", "option"), ("name", "_name")] {
            if let Some(v) = ev.pointer(&format!("/action/{field}")).and_then(Value::as_str) {
                if !v.is_empty() {
                    value_map.entry(key.to_string()).or_insert_with(|| v.to_string());
                }
            }
        }
        let form_value = flatten_string_map(ev.pointer("/action/form_value"), true);
        let action = value
            .get("action")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let block_id = value
            .get("block_id")
            .and_then(|v| v.as_str())
            .map(String::from);

        return Some(FeishuInboundEvent::CardAction(FeishuInboundCardAction {
            event_id,
            operator_open_id,
            open_message_id,
            open_chat_id,
            action,
            block_id,
            value,
            value_map,
            form_value,
        }));
    }

    None
}

/// A card callback's `value` or `form_value` as strings, as the Mac app's
/// `flattenJSONStringMap` reads it: a JSON object or a string holding one; numbers as text,
/// booleans as `1`/`0`, arrays joined with commas. With `unwrap_single`, a form whose one field
/// holds an object of plain values is that object.
fn flatten_string_map(raw: Option<&Value>, unwrap_single: bool) -> BTreeMap<String, String> {
    let parsed: Option<serde_json::Map<String, Value>> = match raw {
        Some(Value::Object(map)) => Some(map.clone()),
        Some(Value::String(s)) => serde_json::from_str::<Value>(s)
            .ok()
            .and_then(|v| v.as_object().cloned()),
        _ => None,
    };
    let Some(outer) = parsed.filter(|m| !m.is_empty()) else {
        return BTreeMap::new();
    };
    let target = if unwrap_single && outer.len() == 1 {
        match outer.values().next() {
            Some(Value::Object(inner)) if inner.values().all(|v| !v.is_object()) => inner.clone(),
            _ => outer,
        }
    } else {
        outer
    };
    let mut out = BTreeMap::new();
    for (key, val) in target {
        let text = match val {
            Value::String(s) => Some(s),
            Value::Bool(b) => Some(if b { "1" } else { "0" }.to_string()),
            Value::Number(n) => Some(n.to_string()),
            Value::Array(items) => Some(
                items
                    .iter()
                    .filter_map(|item| match item {
                        Value::String(s) => Some(s.clone()),
                        Value::Number(n) => Some(n.to_string()),
                        _ => None,
                    })
                    .collect::<Vec<_>>()
                    .join(","),
            ),
            _ => None,
        };
        if let Some(text) = text {
            out.insert(key, text);
        }
    }
    out
}

fn extract_message_content(msg_type: &str, content_raw: &str) -> (String, Vec<String>) {
    let Ok(val) = serde_json::from_str::<Value>(content_raw) else {
        return (content_raw.to_string(), Vec::new());
    };
    let mut images = Vec::new();
    match msg_type {
        "text" => (
            val.get("text")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            images,
        ),
        "image" => {
            if let Some(key) = val.get("image_key").and_then(|v| v.as_str()) {
                if !key.is_empty() {
                    images.push(key.to_string());
                }
            }
            (String::new(), images)
        }
        "post" => {
            let mut out = Vec::new();
            if let Some(title) = val.get("title").and_then(|v| v.as_str()) {
                if !title.is_empty() {
                    out.push(title.to_string());
                }
            }
            if let Some(lines) = val.get("content").and_then(|v| v.as_array()) {
                for line in lines {
                    if let Some(elems) = line.as_array() {
                        let mut line_text = String::new();
                        for e in elems {
                            if let Some(t) = e.get("text").and_then(|v| v.as_str()) {
                                line_text.push_str(t);
                            }
                            if e.get("tag").and_then(|v| v.as_str()) == Some("img") {
                                if let Some(key) = e.get("image_key").and_then(|v| v.as_str()) {
                                    if !key.is_empty() {
                                        images.push(key.to_string());
                                    }
                                }
                            }
                        }
                        if !line_text.is_empty() {
                            out.push(line_text);
                        }
                    }
                }
            }
            (out.join("\n"), images)
        }
        _ => (String::new(), images),
    }
}

fn strip_at_placeholders(text: &str) -> String {
    let re = regex::Regex::new(r"@_user_\d+\s*").unwrap();
    re.replace_all(text, "").trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_text_event_and_slash_command() {
        let raw = serde_json::json!({
            "header": {
                "event_id": "ev-1",
                "event_type": "im.message.receive_v1"
            },
            "event": {
                "sender": { "sender_id": { "open_id": "ou_owner" } },
                "message": {
                    "message_id": "om_1",
                    "chat_id": "oc_1",
                    "chat_type": "group",
                    "message_type": "text",
                    "content": "{\"text\":\"@_user_1 /sessions\"}"
                }
            }
        });
        let ev = parse_inbound_payload(raw.to_string().as_bytes()).unwrap();
        let FeishuInboundEvent::Message(msg) = ev else {
            panic!("expected message");
        };
        assert_eq!(msg.text, "/sessions");
        assert_eq!(
            parse_slash_command(&msg.text),
            Some(FeishuSlashCommand::Sessions)
        );
    }

    #[test]
    fn parses_inbound_image_and_post_embedded_images() {
        let img_event = serde_json::json!({
            "header": { "event_id": "ev-2", "event_type": "im.message.receive_v1" },
            "event": {
                "sender": { "sender_id": { "open_id": "ou_1" } },
                "message": {
                    "message_id": "om_2",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "image",
                    "content": "{\"image_key\":\"img_v3_abc\"}"
                }
            }
        });
        let FeishuInboundEvent::Message(m) =
            parse_inbound_payload(img_event.to_string().as_bytes()).unwrap()
        else {
            panic!("expected image message");
        };
        assert_eq!(m.image_keys, vec!["img_v3_abc"]);
        assert_eq!(
            parse_slash_command("/launch"),
            Some(FeishuSlashCommand::Launch)
        );
    }

    #[test]
    fn reads_mention_names_and_card_form_values_as_the_app_does() {
        let msg = serde_json::json!({
            "header": { "event_id": "ev-3", "event_type": "im.message.receive_v1" },
            "event": {
                "sender": { "sender_id": { "open_id": "ou_1" }, "sender_type": "user" },
                "message": {
                    "message_id": "om_3", "chat_id": "oc_g", "chat_type": "group",
                    "message_type": "text",
                    "content": "{\"text\":\"@_user_1 hi\"}",
                    "mentions": [{ "key": "@_user_1", "id": { "open_id": "ou_bot" }, "name": "Fugue" }]
                }
            }
        });
        let Some(FeishuInboundEvent::Message(m)) = parse_inbound_payload(msg.to_string().as_bytes()) else {
            panic!("expected a message");
        };
        assert_eq!(m.mentions, vec!["ou_bot"]);
        assert_eq!(
            m.mention_details,
            vec![FeishuMessageMention { key: "@_user_1".into(), open_id: "ou_bot".into(), name: "Fugue".into() }]
        );

        let action = serde_json::json!({
            "header": { "event_id": "ev-4", "event_type": "card.action.trigger" },
            "event": {
                "operator": { "open_id": "ou_1" },
                "context": { "open_message_id": "om_card", "open_chat_id": "oc_g" },
                "action": {
                    "value": { "op": "launcher_select_agent", "n": 2, "on": true },
                    "option": "claude",
                    "name": "agent_select",
                    "form_value": { "launcher_form": { "prompt": "fix it", "fast_mode": false, "tags": ["a", "b"] } }
                }
            }
        });
        let Some(FeishuInboundEvent::CardAction(a)) = parse_inbound_payload(action.to_string().as_bytes()) else {
            panic!("expected a card action");
        };
        assert_eq!(a.value_map.get("op").map(String::as_str), Some("launcher_select_agent"));
        assert_eq!(a.value_map.get("n").map(String::as_str), Some("2"));
        assert_eq!(a.value_map.get("on").map(String::as_str), Some("1"));
        assert_eq!(a.value_map.get("option").map(String::as_str), Some("claude"));
        assert_eq!(a.value_map.get("_name").map(String::as_str), Some("agent_select"));
        assert_eq!(a.form_value.get("prompt").map(String::as_str), Some("fix it"));
        assert_eq!(a.form_value.get("fast_mode").map(String::as_str), Some("0"));
        assert_eq!(a.form_value.get("tags").map(String::as_str), Some("a,b"));
    }
}
