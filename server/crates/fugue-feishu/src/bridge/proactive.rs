//! `fugue feishu send|chats|status` answered by the server: a port of the app's
//! `FeishuProactiveSendService`. A terminal (an agent, a script, a scheduled run) sends text, a
//! Card 2.0 card, images and files to Feishu: into its own topic by default, else to the bot's
//! target, a chat (`--chat`), a person (`--open-id`) or as a reply (`--reply-to`). Long bodies
//! are split into several messages or cards; a silent scheduled run's first send to its own
//! topic posts that topic first. `fugue feishu route` arrives the same way and is answered by
//! `routing`.
//!
//! Requests reach it through the server's control socket (`op: "feishu"`, the CLI in a terminal
//! the server hosts) and the RPC `feishu.cli` (the Terminal app forwards its own `fugue feishu`
//! requests there).

use std::path::{Path, PathBuf};
use std::sync::Arc;

use fugue_protocol::FeishuConfigDto;
use serde_json::{json, Map, Value};

use super::messenger::MessageTarget;
use crate::card20::{sanitized_mention_open_id, MAX_ENCODED_CARD_BYTES};
use crate::FeishuService;

/// The feature string: `fugue feishu send|chats|status` (and `feishu.cli`) are the server's.
pub const FEATURE: &str = "feishu_send.v1";

/// `maxCardMarkdownChunkBytes` / `maxTextMessageChunkBytes`.
pub const MAX_CARD_MARKDOWN_CHUNK_BYTES: usize = 20_000;
pub const MAX_TEXT_MESSAGE_CHUNK_BYTES: usize = 20_000;

/// A refused or failed CLI request (`LocalControlFailure`): its message, code and details.
#[derive(Debug, Clone, PartialEq)]
pub struct CliFailure {
    pub message: String,
    /// `bad_request`, `not_found`, `conflict`, `permission_denied` or `internal_error`.
    pub code: &'static str,
    pub details: Option<Map<String, Value>>,
}

impl CliFailure {
    pub fn new(message: impl Into<String>, code: &'static str) -> Self {
        Self { message: message.into(), code, details: None }
    }
    fn bad_request(message: impl Into<String>) -> Self {
        Self::new(message, "bad_request")
    }
    fn internal(message: impl Into<String>) -> Self {
        Self::new(message, "internal_error")
    }
    /// The reply the control socket sends: `ok: false`, the message and the details.
    pub fn reply(&self) -> Value {
        let mut out = Map::new();
        if let Some(details) = &self.details {
            for (k, v) in details {
                if k != "ok" && k != "protocol" && k != "error" {
                    out.insert(k.clone(), v.clone());
                }
            }
        }
        out.insert("ok".into(), json!(false));
        out.insert("error".into(), json!(self.message));
        Value::Object(out)
    }
    /// The answer of `feishu.cli` for a failure.
    pub fn rpc_value(&self) -> Value {
        json!({ "failure": { "message": self.message, "code": self.code, "details": self.details } })
    }
}

/// Where a send goes, as resolved (`TargetResolution`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetResolution {
    pub target: MessageTarget,
    pub resolved_chat_id: Option<String>,
    pub resolved_receive_id_type: Option<String>,
}

/// What a send carries.
struct MessageBody<'a> {
    text: &'a str,
    title: Option<&'a str>,
    text_mode: bool,
    mentions: &'a [String],
    images: &'a [PathBuf],
    files: &'a [PathBuf],
}

fn arg_str<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str)
}

fn arg_bool(args: &Value, key: &str) -> bool {
    args.get(key).and_then(Value::as_bool).unwrap_or(false)
}

fn arg_strings(args: &Value, key: &str) -> Vec<String> {
    args.get(key)
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(Value::as_str).map(String::from).collect())
        .unwrap_or_default()
}

/// `effectiveReceiveIDType`: an `oc_` target is a chat, an `ou_` one a person, else the setting.
fn effective_receive_id_type(target: &str, configured: &str) -> String {
    if target.starts_with("oc_") {
        "chat_id".into()
    } else if target.starts_with("ou_") {
        "open_id".into()
    } else if configured.trim().is_empty() {
        "chat_id".into()
    } else {
        configured.trim().to_string()
    }
}

/// `validateLocalFiles`: each path (with `~` expanded) must be an existing file.
fn validate_local_files(paths: &[String], label: &str) -> Result<Vec<PathBuf>, CliFailure> {
    paths
        .iter()
        .map(|raw| {
            let expanded = PathBuf::from(super::launcher::expand_user_path(raw));
            if expanded.is_file() {
                Ok(expanded)
            } else {
                Err(CliFailure::bad_request(format!("Cannot find {label} file: {raw}")))
            }
        })
        .collect()
}

/// `partialChunkFailure`: chunk `failed_index` of `total` failed after the earlier ones went.
fn partial_chunk_failure(failed_index: usize, total: usize, sent: &[String], cause: &str) -> CliFailure {
    let failed = failed_index + 1;
    let ids = if sent.is_empty() { "none".to_string() } else { sent.join(", ") };
    let warning = "Do not retry the entire message to avoid duplicate deliveries.";
    let message = format!(
        "Failed on chunk {failed}/{total} (already sent {failed_index}/{total} chunks; sent message_ids: [{ids}]). {warning} Cause: {cause}"
    );
    let mut details = Map::new();
    details.insert("partial_send".into(), json!(true));
    details.insert("sent_chunks".into(), json!(failed_index as f64));
    details.insert("total_chunks".into(), json!(total as f64));
    details.insert("failed_chunk".into(), json!(failed as f64));
    details.insert("sent_message_ids".into(), json!(sent));
    details.insert("message_ids".into(), json!(sent));
    details.insert("retry_warning".into(), json!(warning));
    CliFailure { message, code: "internal_error", details: Some(details) }
}

/// `splitBodyForDelivery`: chunks of at most `max_bytes` UTF-8 bytes, cut at a paragraph break
/// (`\n\n`) or line break where one is far enough in, and with `preserve_fences` a Markdown
/// code fence left open at a cut is closed there and reopened in the next chunk.
pub fn split_body_for_delivery(text: &str, max_bytes: usize, preserve_fences: bool) -> Vec<String> {
    if text.is_empty() {
        return Vec::new();
    }
    let limit = max_bytes.max(16);
    if text.len() <= limit {
        return vec![text.to_string()];
    }
    let mut chunks = Vec::new();
    let mut remaining = text.to_string();
    let mut active_fence: Option<(String, String)> = None;
    let max_opening_bytes = (limit / 4).max(32);
    while !remaining.is_empty() {
        let reopen = if preserve_fences { active_fence.as_ref().map(|(_, open)| format!("{open}\n")).unwrap_or_default() } else { String::new() };
        if reopen.len() + remaining.len() <= limit {
            chunks.push(reopen + &remaining);
            break;
        }
        let close_reserve = if preserve_fences { 12 } else { 0 };
        let budget = limit.saturating_sub(reopen.len() + close_reserve).max(1);
        let chars: Vec<(usize, char)> = remaining.char_indices().collect();
        let mut hard_cut = 0usize; // byte offset
        let mut bytes = 0usize;
        let mut last_newline: Option<usize> = None;
        let mut last_paragraph: Option<usize> = None;
        for (i, &(offset, ch)) in chars.iter().enumerate() {
            let next = offset + ch.len_utf8();
            let ch_bytes = ch.len_utf8();
            if bytes + ch_bytes > budget {
                if hard_cut == 0 {
                    hard_cut = next;
                }
                break;
            }
            if ch == '\n' {
                if bytes >= budget / 3 {
                    last_newline = Some(offset);
                }
                if chars.get(i + 1).is_some_and(|(_, c)| *c == '\n') && bytes >= budget / 2 {
                    last_paragraph = Some(offset);
                }
            }
            bytes += ch_bytes;
            hard_cut = next;
        }
        let (cut, advance) = match (last_paragraph, last_newline) {
            (Some(p), _) if p > 0 => (p, p + 2),
            (_, Some(n)) if n > 0 => (n, n + 1),
            _ => (hard_cut, hard_cut),
        };
        let slice = remaining[..cut].to_string();
        remaining = remaining[advance.min(remaining.len())..].to_string();
        if preserve_fences {
            for line in slice.split('\n') {
                update_code_fence(&mut active_fence, line, max_opening_bytes);
            }
            let mut chunk = reopen + &slice;
            if let Some((marker, _)) = &active_fence {
                if !remaining.is_empty() {
                    chunk.push('\n');
                    chunk.push_str(marker);
                }
            }
            chunks.push(chunk);
        } else {
            chunks.push(slice);
        }
    }
    chunks
}

/// `updateCodeFenceState`: a ``` or ~~~ line opens a fence, or closes the open one.
fn update_code_fence(active: &mut Option<(String, String)>, raw_line: &str, max_opening_bytes: usize) {
    let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
    let trimmed = line.trim_matches(|c: char| c == ' ' || c == '\t');
    let Some(first) = trimmed.chars().next().filter(|c| *c == '`' || *c == '~') else { return };
    let count = trimmed.chars().take_while(|c| *c == first).count();
    if count < 3 {
        return;
    }
    let marker: String = std::iter::repeat_n(first, count).collect();
    let rest = &trimmed[count * first.len_utf8()..];
    if let Some((current, _)) = active.as_ref() {
        if current.starts_with(first) && count >= current.chars().count() && rest.trim_matches(|c: char| c == ' ' || c == '\t').is_empty() {
            *active = None;
        }
    } else {
        if first == '`' && rest.contains('`') {
            return;
        }
        let opening = if trimmed.len() <= max_opening_bytes { trimmed.to_string() } else { marker.clone() };
        *active = Some((marker, opening));
    }
}

/// `buildProactiveCardChunks`: one or more proactive cards, each encoded within
/// `max_encoded_bytes`; titled chunks are numbered "(i/n)" and only the first mentions.
pub fn build_proactive_card_chunks(
    title: Option<&str>,
    markdown: &str,
    mentions: &[String],
    max_markdown_bytes: usize,
    max_encoded_bytes: usize,
) -> Vec<String> {
    let clean_title = title.map(str::trim).unwrap_or_default();
    let title_opt = (!clean_title.is_empty()).then_some(clean_title);
    if markdown.trim().is_empty() {
        return vec![super::cards::build_proactive_card_data(title_opt, "", mentions)];
    }
    let mut budget = max_markdown_bytes.max(512);
    let mut latest = Vec::new();
    for _ in 0..8 {
        let raw = split_body_for_delivery(markdown, budget, true);
        let total = raw.len();
        let built: Vec<String> = raw
            .iter()
            .enumerate()
            .map(|(i, chunk)| {
                let chunk_title = match title_opt {
                    None => None,
                    Some(t) if total > 1 => Some(format!("{t} ({}/{total})", i + 1)),
                    Some(t) => Some(t.to_string()),
                };
                let chunk_mentions: &[String] = if i == 0 { mentions } else { &[] };
                super::cards::build_proactive_card_data(chunk_title.as_deref(), chunk, chunk_mentions)
            })
            .collect();
        let max_actual = built.iter().map(String::len).max().unwrap_or(0);
        latest = built;
        if max_actual <= max_encoded_bytes || budget <= 512 {
            return latest;
        }
        let scaled = (budget * max_encoded_bytes) / (max_actual + 1024).max(max_encoded_bytes + 1);
        budget = (budget / 2).min(scaled).max(512);
    }
    latest
}

impl FeishuService {
    /// `fugue feishu <subcommand>` for the terminal `block_id` (`FUGUE_PANE`, or `-b`).
    /// `schedule.*` goes to the scheduler, `title` to `feishu.topic.title`.
    pub async fn handle_feishu_cli(self: &Arc<Self>, subcommand: &str, args: &Value, block_id: Option<&str>) -> Result<Value, CliFailure> {
        let sub = subcommand.trim().to_lowercase();
        let block_id = block_id.map(str::trim).filter(|b| !b.is_empty()).map(normalize_block_id);
        let origin = args["origin_block"].as_str().map(str::trim).map(normalize_block_id);
        if matches!(sub.as_str(), "send" | "route" | "user_send")
            && block_id.iter().chain(origin.iter()).any(|id| self.is_personal_trigger_block(id)) {
            return Err(CliFailure::new("Only trigger-reply is available for personal trigger delivery.", "permission_denied"));
        }
        match sub.as_str() {
            "trigger_reply" => self.trigger_reply(args, block_id.as_deref()).await,
            "status" => Ok(self.cli_status(block_id.as_deref())),
            "chats" => self.cli_chats().await,
            "user_send" => self.user_send_cli(args, block_id.as_deref()).await,
            "send" if args.get("as_user").is_some() && args["as_user"] != false =>
                self.request_user_send(args, block_id.as_deref()).await,
            "send" if args.get("dry_run").is_some() || args.get("reply_in_thread").is_some() || args["mode"] == "post" =>
                Err(CliFailure::bad_request("Use --as-user for dry runs, thread replies and Markdown posts.")),
            "send" => self.cli_send(args, block_id.as_deref()).await,
            "title" => self.cli_title(args, block_id.as_deref()).await,
            "route" => self.cli_route(args, block_id.as_deref()).await,
            "auth" => self.handle_auth_cli(args).await,
            s if s.starts_with("schedule.") => self
                .handle_schedule_rpc("feishu.schedule.cli", &json!({ "subcommand": subcommand, "args": args }))
                .await
                .map_err(|e| {
                    let message = e.to_string();
                    let code = if message.starts_with("No scheduled task matched") { "not_found" } else { "bad_request" };
                    CliFailure::new(message, code)
                }),
            other => Err(CliFailure::bad_request(format!("unsupported op on server: feishu {other}"))),
        }
    }

    /// `updateTopicTitlePayload` through `feishu.topic.title` (`bridge::sync::title`).
    async fn cli_title(&self, args: &Value, block_id: Option<&str>) -> Result<Value, CliFailure> {
        let cfg = self.get_config();
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(CliFailure::new("Feishu bot credentials are not configured", "permission_denied"));
        }
        let Some(block_id) = block_id else {
            return Err(CliFailure::bad_request("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK"));
        };
        let mut reply = self
            .update_topic_title(block_id, arg_str(args, "title").unwrap_or(""))
            .await
            .map_err(|e| CliFailure::internal(e.to_string()))?;
        if reply.get("ok").and_then(Value::as_bool) == Some(false) {
            let message = reply.get("message").and_then(Value::as_str).unwrap_or("").to_string();
            let code = match reply.get("code").and_then(Value::as_str) {
                Some("bad_request") => "bad_request",
                Some("not_found") => "not_found",
                _ => "internal_error",
            };
            return Err(CliFailure::new(message, code));
        }
        if let Some(map) = reply.as_object_mut() {
            map.remove("ok");
            map.insert("pane_id".into(), json!(block_id));
        }
        Ok(reply)
    }

    /// `statusPayload`.
    pub(crate) fn cli_status(&self, block_id: Option<&str>) -> Value {
        let cfg = self.get_config();
        let has_credentials = !cfg.app_id.trim().is_empty() && !cfg.app_secret.trim().is_empty();
        let target = cfg.receive_id.trim().to_string();
        let (connection_state, bot) = {
            let rt = self.runtime.read();
            (rt.connection_state.clone(), rt.bot_identity.clone())
        };
        let mut out = json!({
            "enabled": cfg.enabled,
            "configured": has_credentials && !target.is_empty(),
            "has_credentials": has_credentials,
            "connection_state": connection_state,
            "domain": cfg.domain.api_base_url(),
            "target_id": target,
            "target_type": effective_receive_id_type(&target, &cfg.receive_id_type),
            "bound_topics_count": self.topics.read().bindings().len(),
            "discovered_chats_count": self.discovered_chats.read().len(),
        });
        if let Some(name) = bot.bot_name.filter(|n| !n.is_empty()) {
            out["bot_name"] = json!(name);
        }
        if let Some(id) = bot.bot_open_id.filter(|n| !n.is_empty()) {
            out["bot_open_id"] = json!(id);
        }
        if let Some(block_id) = block_id {
            if let Some(b) = self.topics.read().binding(block_id) {
                let root = b.root_message_id.clone();
                let mut topic = json!({
                    "pane_id": block_id,
                    "block_id": block_id,
                    "root_message_id": root,
                    "layout": b.layout_for_root(&root).raw_value(),
                });
                if let Some(chat) = b.chat_id_for_root(&root).filter(|c| !c.is_empty()) {
                    topic["chat_id"] = json!(chat);
                }
                if let Some(kind) = b.chat_type_for_root(&root).filter(|c| !c.is_empty()) {
                    topic["chat_type"] = json!(kind);
                }
                out["current_pane_topic"] = topic;
            }
        }
        out
    }

    /// `chatsPayload`: the bot's group chats, live (the last known ones when that fails).
    pub(super) async fn cli_chats(&self) -> Result<Value, CliFailure> {
        let cfg = self.get_config();
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(CliFailure::new("Feishu bot credentials are not configured", "permission_denied"));
        }
        let known = self.discovered_chats.read().clone();
        let chats = match self.messenger().list_chats(&cfg, 100).await {
            Ok(fetched) if fetched.is_empty() => known,
            Ok(fetched) => fetched,
            Err(_) if !known.is_empty() => known,
            Err(err) => return Err(CliFailure::internal(err.to_string())),
        };
        let rows: Vec<Value> = chats.iter().map(|c| json!({ "chat_id": c.chat_id, "name": c.name })).collect();
        Ok(json!({ "count": rows.len(), "chats": rows }))
    }

    /// `resolveTarget`: an explicit chat or person (never the terminal's own topic), a reply,
    /// the terminal's topic or group, else the bot's target.
    pub(crate) fn resolve_send_target(
        &self,
        chat_id: Option<&str>,
        open_id: Option<&str>,
        reply_to: Option<&str>,
        force_top_level: bool,
        block_id: Option<&str>,
    ) -> Result<TargetResolution, CliFailure> {
        let chat = chat_id.map(str::trim).unwrap_or_default();
        let person = open_id.map(str::trim).unwrap_or_default();
        let reply = reply_to.map(str::trim).unwrap_or_default();
        if !chat.is_empty() && !person.is_empty() {
            return Err(CliFailure::bad_request("Specify either --chat or --open-id, not both"));
        }
        for (id, kind) in [(chat, "chat_id"), (person, "open_id")] {
            if id.is_empty() {
                continue;
            }
            let target = if !reply.is_empty() && !force_top_level {
                MessageTarget::Reply { message_id: reply.to_string(), in_thread: false }
            } else {
                MessageTarget::TopLevel { receive_id: id.to_string(), receive_id_type: kind.to_string() }
            };
            return Ok(TargetResolution { target, resolved_chat_id: Some(id.to_string()), resolved_receive_id_type: Some(kind.to_string()) });
        }
        if !reply.is_empty() && !force_top_level {
            let topics = self.topics.read();
            let in_thread = topics.bindings().values().any(|b| b.is_known_root_message_id(reply));
            return Ok(TargetResolution {
                target: MessageTarget::Reply { message_id: reply.to_string(), in_thread },
                resolved_chat_id: None,
                resolved_receive_id_type: None,
            });
        }
        let cfg = self.get_config();
        if let Some(b) = block_id.and_then(|id| self.topics.read().binding(id).cloned()) {
            let root = b.root_message_id.clone();
            let layout = b.layout_for_root(&root);
            let chat = b.chat_id_for_root(&root).map(String::from);
            let chat_type = b.chat_type_for_root(&root).map(String::from);
            if !force_top_level && layout == super::topics::SessionLayout::Topic && !root.is_empty() {
                let kind = chat.as_ref().map(|_| "chat_id".to_string());
                return Ok(TargetResolution { target: MessageTarget::Reply { message_id: root, in_thread: true }, resolved_chat_id: chat, resolved_receive_id_type: kind });
            }
            if let Some(chat) = chat.filter(|c| !c.is_empty()) {
                return Ok(TargetResolution {
                    target: MessageTarget::TopLevel { receive_id: chat.clone(), receive_id_type: "chat_id".into() },
                    resolved_chat_id: Some(chat),
                    resolved_receive_id_type: Some("chat_id".into()),
                });
            }
            let owner = cfg.owner_open_id.trim();
            if chat_type.as_deref() == Some("p2p") && !owner.is_empty() {
                return Ok(TargetResolution {
                    target: MessageTarget::TopLevel { receive_id: owner.into(), receive_id_type: "open_id".into() },
                    resolved_chat_id: Some(owner.into()),
                    resolved_receive_id_type: Some("open_id".into()),
                });
            }
        }
        let target = cfg.receive_id.trim();
        if target.is_empty() {
            return Err(CliFailure::bad_request("No Feishu target configured; pass --chat CHAT_ID or --open-id OPEN_ID"));
        }
        let kind = effective_receive_id_type(target, &cfg.receive_id_type);
        Ok(TargetResolution {
            target: MessageTarget::TopLevel { receive_id: target.into(), receive_id_type: kind.clone() },
            resolved_chat_id: Some(target.into()),
            resolved_receive_id_type: Some(kind),
        })
    }

    /// `sendPayload`.
    async fn cli_send(self: &Arc<Self>, args: &Value, block_id: Option<&str>) -> Result<Value, CliFailure> {
        let cfg = self.get_config();
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(CliFailure::new("Feishu bot credentials are not configured", "permission_denied"));
        }
        let text = arg_str(args, "text").unwrap_or("").trim_matches(|c| c == '\n' || c == '\r').to_string();
        let title = arg_str(args, "title").map(str::trim).filter(|t| !t.is_empty()).map(String::from);
        let mode = arg_str(args, "mode").unwrap_or("card").to_lowercase();
        let text_mode = mode == "text" && title.is_none();
        let (chat, person, reply) = (arg_str(args, "chat_id"), arg_str(args, "open_id"), arg_str(args, "reply_to"));
        let top_level = arg_bool(args, "top_level");
        let no_quote = arg_bool(args, "no_quote");
        let mentions = arg_strings(args, "mentions");
        let images = arg_strings(args, "images");
        let files = arg_strings(args, "files");
        if text.is_empty() && title.is_none() && images.is_empty() && files.is_empty() {
            return Err(CliFailure::bad_request("Provide message text, --image, or --file"));
        }
        let image_paths = validate_local_files(&images, "image")?;
        let file_paths = validate_local_files(&files, "file")?;

        // A silent scheduled run has no topic until its first send to it.
        let blank = |v: Option<&str>| v.map(str::trim).unwrap_or_default().is_empty();
        if let Some(block) = block_id {
            if blank(chat) && blank(person) && blank(reply) && !top_level && !no_quote
                && self.topics.read().binding(block).is_none()
                && self.has_pending_silent_scheduled_topic(block)
            {
                self.materialize_silent_scheduled_topic(block).await.map_err(|e| CliFailure::internal(e.to_string()))?;
            }
        }
        let resolution = self.resolve_send_target(chat, person, reply, top_level || no_quote, block_id)?;
        // Among the cards of the terminal's own topic, what the agent wrote before its message
        // stays above it and what it writes next goes below.
        let own = block_id.filter(|id| self.sends_among_cards(id, &resolution));
        let held = match own {
            Some(id) => self.hold_cards_for_message(id).await.map(|guard| (id, guard)),
            None => None,
        };
        let body = MessageBody { text: &text, title: title.as_deref(), text_mode, mentions: &mentions, images: &image_paths, files: &file_paths };
        let mut sent: Vec<String> = Vec::new();
        let outcome = self.send_body(&cfg, &resolution.target, &body, &mut sent).await;
        if let Some((id, _guard)) = held {
            self.close_cards_after_message(id, &sent).await;
        }
        let (uploaded_images, uploaded_files) = outcome?;

        let mut response = json!({
            "message_ids": sent,
            "mode": if text_mode { "text" } else { "card" },
            "uploaded_images": uploaded_images,
            "uploaded_files": uploaded_files,
        });
        if let Some(first) = sent.first() {
            response["message_id"] = json!(first);
        }
        match &resolution.target {
            MessageTarget::TopLevel { receive_id, receive_id_type } => {
                response["delivery"] = json!("top_level");
                response["receive_id"] = json!(receive_id);
                response["receive_id_type"] = json!(receive_id_type);
            }
            MessageTarget::Reply { message_id, in_thread } => {
                response["delivery"] = json!(if *in_thread { "thread" } else { "reply" });
                response["reply_to"] = json!(message_id);
            }
        }
        Ok(response)
    }

    /// Sends `body` to `target`: the text (in one or more messages or cards), then the images,
    /// then the files. The ids of what went out are in `sent`, also when a later part fails.
    async fn send_body(
        &self,
        cfg: &FeishuConfigDto,
        target: &MessageTarget,
        body: &MessageBody<'_>,
        sent: &mut Vec<String>,
    ) -> Result<(Vec<Value>, Vec<Value>), CliFailure> {
        let MessageBody { text, title, text_mode, mentions, images, files } = *body;
        let messenger = self.messenger();

        if !text.is_empty() || title.is_some() {
            if text_mode {
                let prefix = mentions
                    .iter()
                    .filter_map(|id| sanitized_mention_open_id(Some(id)))
                    .map(|id| format!("<at user_id=\"{id}\"></at>"))
                    .collect::<Vec<_>>()
                    .join(" ");
                let body = if prefix.is_empty() { text.to_string() } else { format!("{prefix} {text}") };
                let chunks = split_body_for_delivery(&body, MAX_TEXT_MESSAGE_CHUNK_BYTES, false);
                for (i, chunk) in chunks.iter().enumerate() {
                    match messenger.send_message(cfg, target, "text", &json!({ "text": chunk })).await {
                        Ok(id) => {
                            if !id.is_empty() {
                                sent.push(id);
                            }
                        }
                        Err(err) if chunks.len() > 1 && i > 0 => return Err(partial_chunk_failure(i, chunks.len(), sent, &err.to_string())),
                        Err(err) => return Err(CliFailure::internal(err.to_string())),
                    }
                }
            } else {
                let cards = build_proactive_card_chunks(title, text, mentions, MAX_CARD_MARKDOWN_CHUNK_BYTES, MAX_ENCODED_CARD_BYTES);
                for (i, card) in cards.iter().enumerate() {
                    let card: Value = serde_json::from_str(card).unwrap_or(Value::Null);
                    let result = match target {
                        MessageTarget::TopLevel { receive_id, receive_id_type } => messenger.post_card(cfg, receive_id, receive_id_type, &card).await,
                        MessageTarget::Reply { message_id, in_thread } => messenger.reply_card(cfg, message_id, &card, *in_thread).await,
                    };
                    match result {
                        Ok(id) => {
                            if !id.is_empty() {
                                sent.push(id);
                            }
                        }
                        Err(err) if cards.len() > 1 && i > 0 => return Err(partial_chunk_failure(i, cards.len(), sent, &err.to_string())),
                        Err(err) => return Err(CliFailure::internal(err.to_string())),
                    }
                }
            }
        }

        let mut uploaded_images = Vec::new();
        for path in images {
            let key = messenger.upload(cfg, "image", path).await.map_err(|e| CliFailure::internal(e.to_string()))?;
            let id = messenger
                .send_message(cfg, target, "image", &json!({ "image_key": key }))
                .await
                .map_err(|e| CliFailure::internal(e.to_string()))?;
            if !id.is_empty() {
                sent.push(id.clone());
            }
            uploaded_images.push(json!({ "path": path_string(path), "image_key": key, "message_id": id }));
        }
        let mut uploaded_files = Vec::new();
        for path in files {
            let key = messenger.upload(cfg, "file", path).await.map_err(|e| CliFailure::internal(e.to_string()))?;
            let id = messenger
                .send_message(cfg, target, "file", &json!({ "file_key": key }))
                .await
                .map_err(|e| CliFailure::internal(e.to_string()))?;
            if !id.is_empty() {
                sent.push(id.clone());
            }
            uploaded_files.push(json!({ "path": path_string(path), "file_key": key, "message_id": id }));
        }
        Ok((uploaded_images, uploaded_files))
    }
}

fn path_string(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

/// A block id as the CLI may give it (`block:…` or the bare id).
pub(crate) fn normalize_block_id(raw: &str) -> String {
    let bare = raw.strip_prefix("block:").unwrap_or(raw);
    match uuid::Uuid::parse_str(bare) {
        // The server names its blocks with upper-case UUIDs.
        Ok(id) => format!("block:{}", id.to_string().to_uppercase()),
        Err(_) => format!("block:{bare}"),
    }
}

#[cfg(test)]
#[path = "proactive_tests.rs"]
mod tests;
