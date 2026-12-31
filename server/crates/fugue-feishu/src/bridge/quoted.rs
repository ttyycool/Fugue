//! Quoted and forwarded messages: what a message the owner quotes, replies to or forwards
//! holds, read from Feishu's message API (`GET /im/v1/messages/{id}`). A port of the Mac app's
//! `FeishuInboundParser.extractSnapshotFromMessageItems` / `extractContentDetails` /
//! `stripCardMarkup` / `extractEmbeddedFuguePaneID` / `stripMentionPlaceholders` and
//! `FeishuBridgeMessaging.fetchMessageSnapshot` (`apps/macos/Sources/Terminal/FeishuBridgeTransport.swift`).
//!
//! A Fugue card names its terminal as `block:<uuid>`: the app's cards hold the pane's UUID in
//! lower case, the server's hold its block id (`block:<UUID>` in upper case). Either way the
//! snapshot carries the UUID in lower case; the server's block id is `block:` + its upper case.

use std::sync::OnceLock;

use regex::Regex;
use serde_json::{Map, Value};

use crate::card20::MENTION_FOOTER_ELEMENT_ID;
use crate::FeishuService;

/// `FeishuInboundImageDownloader.defaultMaxImagesPerMessage`.
pub const MAX_IMAGES_PER_MESSAGE: usize = 8;
/// `FeishuInboundAttachmentDownloader.defaultMaxAttachmentsPerMessage`.
pub const MAX_ATTACHMENTS_PER_MESSAGE: usize = 8;
/// The longest extracted text kept (characters), then `\n…(truncated)`.
pub const MAX_EXTRACTED_TEXT: usize = 4000;

/// An image in a message (`FeishuImageReference`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ImageRef {
    pub message_id: String,
    pub image_key: String,
}

/// What a file reference is (`FeishuFileReference.Kind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FileKind {
    File,
    Audio,
}

/// A file or voice message in a message (`FeishuFileReference`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FileRef {
    pub message_id: String,
    pub file_key: String,
    pub file_name: Option<String>,
    pub kind: FileKind,
    pub duration_ms: Option<i64>,
}

/// A quoted or forwarded message (`FeishuQuotedMessageSnapshot`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct QuotedMessageSnapshot {
    pub message_id: String,
    pub msg_type: String,
    /// The terminal a Fugue card in it names (`block:<uuid>`), the UUID in lower case.
    pub embedded_pane_id: Option<String>,
    pub extracted_text: String,
    pub image_refs: Vec<ImageRef>,
    pub file_refs: Vec<FileRef>,
}

impl QuotedMessageSnapshot {
    /// Whether it holds anything a prompt can use (`fetchMessageSnapshot`'s test).
    pub fn has_content(&self) -> bool {
        !self.extracted_text.is_empty()
            || self.embedded_pane_id.is_some()
            || !self.image_refs.is_empty()
            || !self.file_refs.is_empty()
    }
}

/// What one message's content holds (`extractContentDetails`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ContentDetails {
    pub text: String,
    pub embedded_pane_id: Option<String>,
    pub image_keys: Vec<String>,
    pub file_refs: Vec<FileRef>,
}

fn regex(cell: &'static OnceLock<Regex>, pattern: &str) -> &'static Regex {
    cell.get_or_init(|| Regex::new(pattern).expect("static regex"))
}

fn text_tag_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    regex(&R, r"<text_tag[^>]*>([^<]*)</text_tag>")
}

fn font_tag_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    regex(&R, r"</?font[^>]*>")
}

fn sent_to_line_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    // The line alone, or with the context after it on the same line (`… · ctx 12% …`).
    regex(&R, r"(?m)^\s*(?:发送给：|Sent to\s*:?\s*)(?:<at\b[^>]*>[^<]*</at>\s*)+(?:·[^\n]*)?$")
}

fn at_tag_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    regex(&R, r"<at\b[^>]*>([^<]*)</at>")
}

fn embedded_pane_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    regex(
        &R,
        r"block:([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})",
    )
}

fn mention_placeholder_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    regex(&R, r"@_user_\d+\s*")
}

/// `stripCardMarkup`: `<text_tag>` as `[text]`, no `<font>`, no `Sent to: @…` lines, `<at>` as
/// the name it shows.
pub fn strip_card_markup(text: &str) -> String {
    if !text.contains('<') {
        return text.to_string();
    }
    let mut current = text.to_string();
    if current.contains("<text_tag") {
        current = text_tag_regex().replace_all(&current, "[$1]").into_owned();
    }
    if current.contains("font") {
        current = font_tag_regex().replace_all(&current, "").into_owned();
    }
    if current.contains("<at") {
        current = sent_to_line_regex().replace_all(&current, "").into_owned();
        current = at_tag_regex().replace_all(&current, "$1").into_owned();
    }
    current
}

/// `extractEmbeddedFuguePaneID`: the UUID of the first `block:<uuid>` in `raw`, in lower case.
pub fn extract_embedded_pane_id(raw: &str) -> Option<String> {
    if !raw.contains("block:") {
        return None;
    }
    let caps = embedded_pane_regex().captures(raw)?;
    Some(caps.get(1)?.as_str().to_lowercase())
}

/// The server's block id for an embedded pane id (`block:<UUID>`, upper case).
pub fn server_block_id(embedded_pane_id: &str) -> String {
    format!("block:{}", embedded_pane_id.to_uppercase())
}

/// `stripMentionPlaceholders`: drops `@_user_N` keys and the spaces after them.
pub fn strip_mention_placeholders(text: &str) -> String {
    if !text.contains("@_user_") {
        return text.to_string();
    }
    mention_placeholder_regex().replace_all(text, "").into_owned()
}

fn trimmed_str(v: Option<&Value>) -> Option<String> {
    v.and_then(Value::as_str).map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}

/// Swift's `as? [[[String: Any]]]`: an array of arrays of objects.
fn is_post_rows(v: Option<&Value>) -> bool {
    match v {
        Some(Value::Array(rows)) => rows
            .iter()
            .all(|row| row.as_array().is_some_and(|nodes| nodes.iter().all(Value::is_object))),
        _ => false,
    }
}

/// `selectPostBody`: the post itself, else its zh_cn / en_us / ja_jp body, else any locale's.
fn select_post_body(json: &Map<String, Value>) -> Map<String, Value> {
    if is_post_rows(json.get("content")) {
        return json.clone();
    }
    for locale in ["zh_cn", "en_us", "ja_jp"] {
        if let Some(Value::Object(localized)) = json.get(locale) {
            if is_post_rows(localized.get("content")) {
                return localized.clone();
            }
        }
    }
    let mut keys: Vec<&String> = json.keys().collect();
    keys.sort();
    for key in keys {
        if let Some(Value::Object(localized)) = json.get(key) {
            if is_post_rows(localized.get("content")) {
                return localized.clone();
            }
        }
    }
    Map::new()
}

/// `collectCardElementText`: the text of a card's elements, without buttons, pickers, inputs,
/// rules and the mention footer.
fn collect_card_element_text(nodes: &[Value], out: &mut Vec<String>) {
    for raw in nodes {
        if let Value::Array(nested) = raw {
            collect_card_element_text(nested, out);
            continue;
        }
        let Value::Object(dict) = raw else { continue };
        if dict.get("element_id").and_then(Value::as_str) == Some(MENTION_FOOTER_ELEMENT_ID) {
            continue;
        }
        let tag = dict.get("tag").and_then(Value::as_str).unwrap_or("");
        if matches!(tag, "button" | "select_static" | "input" | "checker" | "hr") {
            continue;
        }
        let content = if matches!(tag, "markdown" | "plain_text" | "lark_md") {
            dict.get("content").and_then(Value::as_str)
        } else if tag == "div" {
            dict.get("text").and_then(|t| t.get("content")).and_then(Value::as_str)
        } else {
            None
        };
        if let Some(content) = content {
            let cleaned = strip_card_markup(content).trim().to_string();
            if !cleaned.is_empty() {
                out.push(cleaned);
            }
        }
        if let Some(Value::Array(children)) = dict.get("elements") {
            collect_card_element_text(children, out);
        }
        if let Some(Value::Array(columns)) = dict.get("columns") {
            collect_card_element_text(columns, out);
        }
    }
}

/// `extractContentDetails`: the text, Fugue pane, images and files of one message's content
/// (its `body.content` JSON string).
pub fn extract_content_details(raw_content: &str, msg_type: &str, message_id: &str) -> ContentDetails {
    if raw_content.is_empty() {
        return ContentDetails::default();
    }
    let embedded_pane_id = extract_embedded_pane_id(raw_content);
    let details = |text: String| ContentDetails { text, embedded_pane_id: embedded_pane_id.clone(), ..Default::default() };
    let json = match serde_json::from_str::<Value>(raw_content) {
        Ok(Value::Object(map)) => map,
        _ => return details(raw_content.to_string()),
    };

    if msg_type == "image" {
        let mut out = details(String::new());
        if let Some(key) = trimmed_str(json.get("image_key")) {
            out.image_keys.push(key);
        }
        return out;
    }

    if msg_type == "file" || msg_type == "audio" {
        let mut out = details(String::new());
        if let Some(key) = trimmed_str(json.get("file_key")) {
            let (file_name, kind, duration_ms) = if msg_type == "file" {
                (trimmed_str(json.get("file_name")), FileKind::File, None)
            } else {
                (None, FileKind::Audio, json.get("duration").and_then(Value::as_f64).map(|d| d as i64))
            };
            out.file_refs.push(FileRef { message_id: message_id.to_string(), file_key: key, file_name, kind, duration_ms });
        }
        return out;
    }

    if let Some(text) = json.get("text").and_then(Value::as_str) {
        return details(text.to_string());
    }

    let has_localized_post = json.values().any(|v| v.as_object().is_some_and(|o| is_post_rows(o.get("content"))));
    if msg_type == "post" || is_post_rows(json.get("content")) || has_localized_post {
        let post = select_post_body(&json);
        let mut lines: Vec<String> = Vec::new();
        let mut image_keys: Vec<String> = Vec::new();
        if let Some(title) = trimmed_str(post.get("title")) {
            lines.push(title);
        }
        if let Some(Value::Array(rows)) = post.get("content") {
            for row in rows {
                let mut parts: Vec<String> = Vec::new();
                for node in row.as_array().map(Vec::as_slice).unwrap_or(&[]) {
                    let tag = node.get("tag").and_then(Value::as_str);
                    if tag == Some("img") {
                        if let Some(key) = trimmed_str(node.get("image_key")) {
                            if !image_keys.contains(&key) && image_keys.len() < MAX_IMAGES_PER_MESSAGE {
                                image_keys.push(key);
                            }
                            continue;
                        }
                    }
                    if let Some(t) = node.get("text").and_then(Value::as_str) {
                        parts.push(t.to_string());
                    } else if tag == Some("at") {
                        match node.get("user_id").and_then(Value::as_str) {
                            Some(uid) if uid.starts_with("@_user_") => parts.push(format!("{uid} ")),
                            _ => {
                                if let Some(name) = node.get("user_name").and_then(Value::as_str) {
                                    parts.push(format!("@{name}"));
                                }
                            }
                        }
                    }
                }
                let row_text = parts.concat();
                if !row_text.is_empty() {
                    lines.push(row_text);
                }
            }
        }
        let mut out = details(lines.join("\n"));
        out.image_keys = image_keys;
        return out;
    }

    if msg_type == "interactive" || json.contains_key("elements") || json.contains_key("body") || json.contains_key("header") {
        let mut fragments: Vec<String> = Vec::new();
        if let Some(title) = json
            .get("header")
            .and_then(|h| h.get("title"))
            .and_then(|t| t.get("content"))
            .and_then(Value::as_str)
            .filter(|t| !t.is_empty())
        {
            fragments.push(strip_card_markup(title));
        }
        let body_elements = json.get("body").and_then(Value::as_object).and_then(|b| b.get("elements")).and_then(Value::as_array);
        if let Some(elements) = body_elements {
            collect_card_element_text(elements, &mut fragments);
        } else if let Some(Value::Array(elements)) = json.get("elements") {
            collect_card_element_text(elements, &mut fragments);
        }
        return details(fragments.join("\n"));
    }

    details(String::new())
}

/// `extractSnapshotFromMessageItems`: the message `root_message_id` (and a forward's children)
/// as one snapshot; `None` without items.
pub fn extract_snapshot_from_message_items(items: &[Value], root_message_id: &str) -> Option<QuotedMessageSnapshot> {
    if items.is_empty() {
        return None;
    }
    let item_id = |item: &Value| item.get("message_id").and_then(Value::as_str).unwrap_or("").to_string();
    let item_type = |item: &Value| {
        item.get("msg_type")
            .or_else(|| item.get("message_type"))
            .and_then(Value::as_str)
            .map(String::from)
    };
    let root_item = items.iter().find(|i| item_id(i) == root_message_id).unwrap_or(&items[0]);
    let root_type = item_type(root_item).unwrap_or_else(|| "text".to_string());

    let mut snapshot = QuotedMessageSnapshot {
        message_id: root_message_id.to_string(),
        msg_type: root_type,
        ..Default::default()
    };
    let mut blocks: Vec<String> = Vec::new();
    for item in items {
        let id = item_id(item);
        let msg_type = item_type(item).unwrap_or_default();
        if msg_type == "merge_forward" && id == root_message_id && items.len() > 1 {
            // The outer "合并转发消息" shell when its children are present.
            continue;
        }
        let raw_content = item
            .get("body")
            .and_then(|b| b.get("content"))
            .and_then(Value::as_str)
            .or_else(|| item.get("content").and_then(Value::as_str))
            .unwrap_or("");
        let effective_id = if id.is_empty() { root_message_id.to_string() } else { id };
        let details = extract_content_details(raw_content, &msg_type, &effective_id);
        if snapshot.embedded_pane_id.is_none() {
            snapshot.embedded_pane_id = details.embedded_pane_id.clone();
        }
        for key in details.image_keys {
            let image = ImageRef { message_id: effective_id.clone(), image_key: key };
            if !snapshot.image_refs.contains(&image) && snapshot.image_refs.len() < MAX_IMAGES_PER_MESSAGE {
                snapshot.image_refs.push(image);
            }
        }
        for file in details.file_refs {
            if !snapshot.file_refs.contains(&file) && snapshot.file_refs.len() < MAX_ATTACHMENTS_PER_MESSAGE {
                snapshot.file_refs.push(file);
            }
        }
        let cleaned = strip_mention_placeholders(&details.text).trim().to_string();
        if cleaned.is_empty() || cleaned == "合并转发消息" || cleaned == "请升级至最新版本客户端，以查看内容" {
            continue;
        }
        blocks.push(cleaned);
    }
    let joined = blocks.join("\n\n");
    snapshot.extracted_text = if joined.chars().count() > MAX_EXTRACTED_TEXT {
        format!("{}\n…(truncated)", joined.chars().take(MAX_EXTRACTED_TEXT).collect::<String>())
    } else {
        joined
    };
    Some(snapshot)
}

impl FeishuService {
    /// `fetchMessageSnapshot`: the message with Card 2.0 cards in full (`raw_card_content`),
    /// else as Feishu gives it by default (forwards come back reliably that way); the first
    /// answer that holds anything usable.
    pub async fn fetch_message_snapshot(&self, message_id: &str) -> Option<QuotedMessageSnapshot> {
        let id = message_id.trim();
        if id.is_empty() {
            return None;
        }
        let cfg = self.get_config();
        let messenger = self.messenger();
        for raw_card_content in [true, false] {
            match messenger.fetch_message_items(&cfg, id, raw_card_content).await {
                Ok(items) if !items.is_empty() => {
                    if let Some(snapshot) = extract_snapshot_from_message_items(&items, id).filter(|s| s.has_content()) {
                        return Some(snapshot);
                    }
                }
                Ok(_) => {}
                Err(err) => tracing::debug!(message_id = id, error = %err, "reading a quoted Feishu message failed"),
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn item(id: &str, msg_type: &str, content: &str) -> Value {
        json!({ "message_id": id, "msg_type": msg_type, "body": { "content": content } })
    }

    #[test]
    fn card_markup_mentions_and_embedded_panes_are_read_as_the_app_does() {
        let markup = "<text_tag color='blue'>Working</text_tag>\n<font color='grey'>Body</font>\nSent to: <at id='ou_1'>Alice</at>\nPing <at id='ou_2'>Bob</at>";
        let stripped = strip_card_markup(markup);
        assert!(stripped.contains("[Working]"));
        assert!(stripped.contains("Body"));
        assert!(stripped.contains("Ping Bob"));
        assert!(!stripped.contains("<font"));
        assert!(!stripped.contains("Sent to:"));
        assert_eq!(strip_card_markup("plain"), "plain");
        // The line with the context after it (the card's last line) goes too.
        let merged = "Reply\n<font color='grey'>发送给：<at id=ou_1></at> · claude-opus-5-5 · ctx 12% (120k/1.0M) · ⏱ 12s</font>";
        assert_eq!(strip_card_markup(merged).trim(), "Reply");

        let uuid = "1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d";
        assert_eq!(extract_embedded_pane_id(&format!("meta block:{uuid} end")).as_deref(), Some(uuid));
        assert_eq!(
            extract_embedded_pane_id(&format!("block:{}", uuid.to_uppercase())).as_deref(),
            Some(uuid),
            "the server's block ids are upper case"
        );
        assert_eq!(server_block_id(uuid), format!("block:{}", uuid.to_uppercase()));
        assert_eq!(extract_embedded_pane_id("no block marker here"), None);
        assert_eq!(extract_embedded_pane_id("block:not-a-uuid"), None);

        assert_eq!(strip_mention_placeholders("@_user_1   @_user_22 fix tests"), "fix tests");
        assert_eq!(strip_mention_placeholders("plain prompt"), "plain prompt");
    }

    #[test]
    fn a_merge_forward_keeps_its_children_and_their_images() {
        let items = vec![
            item("om_fwd_root", "merge_forward", r#"{"text":"合并转发消息"}"#),
            item("om_child_text", "text", r#"{"text":"现场日志如下"}"#),
            item("om_child_img", "image", r#"{"image_key":"img_v3_child_1"}"#),
        ];
        let snapshot = extract_snapshot_from_message_items(&items, "om_fwd_root").unwrap();
        assert_eq!(snapshot.extracted_text, "现场日志如下");
        assert_eq!(
            snapshot.image_refs,
            vec![ImageRef { message_id: "om_child_img".into(), image_key: "img_v3_child_1".into() }]
        );
    }

    #[test]
    fn a_forwarded_fugue_card_names_its_pane_and_drops_buttons_and_the_shell() {
        let uuid = "0f1e2d3c-4b5a-4968-8776-655443322110";
        let card = json!({
            "schema": "2.0",
            "body": { "elements": [
                { "tag": "markdown", "content": "**Claude Code · Fugue**  <text_tag color='green'>空闲</text_tag>\n📂 ~/repos/Fugue" },
                { "tag": "button", "text": { "tag": "plain_text", "content": "🖥 网页终端" },
                  "behaviors": [ { "type": "callback", "value": { "op": "open_web_terminal", "block": format!("block:{uuid}") } } ] }
            ] }
        })
        .to_string();
        let items = vec![
            item("om_merge_root", "merge_forward", "合并转发消息"),
            item("om_child_1", "text", r#"{"text":"线上出现 OOM 告警"}"#),
            item("om_child_2", "interactive", &card),
        ];
        let snapshot = extract_snapshot_from_message_items(&items, "om_merge_root").unwrap();
        assert_eq!(snapshot.msg_type, "merge_forward");
        assert_eq!(snapshot.embedded_pane_id.as_deref(), Some(uuid));
        assert!(snapshot.extracted_text.contains("线上出现 OOM 告警"));
        assert!(snapshot.extracted_text.contains("Claude Code · Fugue"));
        assert!(snapshot.extracted_text.contains("[空闲]"));
        assert!(!snapshot.extracted_text.contains("网页终端"), "buttons are not text");
        assert!(!snapshot.extracted_text.contains("合并转发消息"), "the outer shell is dropped");
    }

    #[test]
    fn a_forwarded_card_loses_its_mention_footer() {
        let card = crate::card20::build_launcher_status_card_object(
            "Done",
            "Done",
            "green",
            crate::card20::DEFAULT_STATUS_SUBTITLE,
            "All tests passed.",
            Some("ou_target_person"),
            crate::card20::MAX_HEADER_TITLE_LENGTH,
        );
        let items = vec![item("om_forwarded_card", "interactive", &card.to_string())];
        let snapshot = extract_snapshot_from_message_items(&items, "om_forwarded_card").unwrap();
        assert!(snapshot.extracted_text.contains("All tests passed."), "{}", snapshot.extracted_text);
        assert!(!snapshot.extracted_text.contains("ou_target_person"));
        assert!(!snapshot.extracted_text.contains("<at"));
    }

    #[test]
    fn forwarded_files_and_voice_messages_are_kept_with_their_message() {
        let items = vec![
            item("om_fwd", "merge_forward", r#"{"text":"合并转发消息"}"#),
            item("om_child_1", "text", r#"{"text":"See attached spec"}"#),
            item("om_child_2", "file", r#"{"file_key":"file_spec","file_name":"spec.md"}"#),
            item("om_child_3", "audio", r#"{"file_key":"file_v3_voice","duration":3400}"#),
        ];
        let snapshot = extract_snapshot_from_message_items(&items, "om_fwd").unwrap();
        assert_eq!(snapshot.extracted_text, "See attached spec");
        assert_eq!(
            snapshot.file_refs,
            vec![
                FileRef {
                    message_id: "om_child_2".into(),
                    file_key: "file_spec".into(),
                    file_name: Some("spec.md".into()),
                    kind: FileKind::File,
                    duration_ms: None
                },
                FileRef {
                    message_id: "om_child_3".into(),
                    file_key: "file_v3_voice".into(),
                    file_name: None,
                    kind: FileKind::Audio,
                    duration_ms: Some(3400)
                },
            ]
        );
    }

    #[test]
    fn posts_read_their_locale_title_rows_mentions_and_images() {
        let post = json!({ "zh_cn": { "title": " 标题 ", "content": [
            [ { "tag": "text", "text": "hello " }, { "tag": "at", "user_id": "@_user_1" }, { "tag": "text", "text": "there" } ],
            [ { "tag": "at", "user_name": "Alice" }, { "tag": "img", "image_key": "img_a" }, { "tag": "img", "image_key": "img_a" } ],
            []
        ] } })
        .to_string();
        let details = extract_content_details(&post, "post", "om_post");
        assert_eq!(details.text, "标题\nhello @_user_1 there\n@Alice");
        assert_eq!(details.image_keys, vec!["img_a".to_string()]);
        let snapshot = extract_snapshot_from_message_items(&[item("om_post", "post", &post)], "om_post").unwrap();
        assert_eq!(snapshot.extracted_text, "标题\nhello there\n@Alice");
        assert_eq!(snapshot.image_refs.len(), 1);
    }

    #[test]
    fn plain_and_card_contents_and_the_length_cap() {
        assert_eq!(extract_content_details("not json", "text", "om").text, "not json");
        assert_eq!(extract_content_details("", "text", "om"), ContentDetails::default());
        let v1 = json!({ "header": { "title": { "content": "<font color='red'>Alert</font>" } },
                         "elements": [ { "tag": "div", "text": { "content": "disk full" } },
                                       { "tag": "column_set", "columns": [ { "elements": [ { "tag": "lark_md", "content": "col" } ] } ] },
                                       { "tag": "hr" } ] })
        .to_string();
        assert_eq!(extract_content_details(&v1, "interactive", "om").text, "Alert\ndisk full\ncol");
        let long = "x".repeat(MAX_EXTRACTED_TEXT + 10);
        let snapshot =
            extract_snapshot_from_message_items(&[item("om_long", "text", &json!({ "text": long }).to_string())], "om_long").unwrap();
        assert_eq!(snapshot.extracted_text.chars().count(), MAX_EXTRACTED_TEXT + "\n…(truncated)".chars().count());
        assert!(snapshot.extracted_text.ends_with("\n…(truncated)"));
        assert_eq!(extract_snapshot_from_message_items(&[], "om"), None);
        let placeholder = extract_snapshot_from_message_items(
            &[item("om_old", "text", r#"{"text":"请升级至最新版本客户端，以查看内容"}"#)],
            "om_old",
        )
        .unwrap();
        assert!(!placeholder.has_content());
    }

    #[tokio::test]
    async fn the_service_reads_a_quoted_message_through_the_messenger() {
        let fx = super::super::launcher_flow_tests::fixture();
        assert_eq!(fx.svc.fetch_message_snapshot("om_missing").await, None, "a failed lookup is no snapshot");
        fx.feishu.chats.lock().messages.insert(
            "om_quote".into(),
            vec![item("om_quote", "text", r#"{"text":"@_user_1 please review"}"#)],
        );
        let snapshot = fx.svc.fetch_message_snapshot("om_quote").await.unwrap();
        assert_eq!(snapshot.extracted_text, "please review");
        assert_eq!(snapshot.msg_type, "text");
        fx.feishu.chats.lock().messages.insert("om_empty".into(), vec![item("om_empty", "text", r#"{"text":"  "}"#)]);
        assert_eq!(fx.svc.fetch_message_snapshot("om_empty").await, None, "nothing usable");
    }
}
