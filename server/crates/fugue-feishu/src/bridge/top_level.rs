//! New (top-level) messages from the owner that the server answers itself, app or no app: the
//! session launcher (any text, image, file or voice message, `/new`), the server's own commands (`/help`,
//! `/sessions`, `/launch`, `/status`, `/stop`, `/web`), `/share` and `/relay` outside a topic
//! (for the agent in the focused terminal), `/grant`/`/ungrant`/`/grants` outside a topic,
//! `/esc` with no session, quoted replies and forwarded messages (the launcher with their
//! context, or a relay launcher when they quote a Fugue card of a running agent), and the
//! notice of a group kept for scheduled tasks. The top-level part of
//! `handleOwnerInboundMessage` and `handleUnboundQuotedOrForwardedMessage`
//! (`FeishuBridgeAuthorization.swift`).
//!
//! Left to the app while it runs (it handles them as before): making someone the owner of an
//! unpaired bot (the Mac user confirms it; `bridge::pairing`). The owner's `/auth` and OAuth
//! callback links are answered before this (`bridge::user_oauth`).

use std::path::Path;
use std::sync::Arc;

use fugue_protocol::FeishuConfigDto;
use tracing::warn;

use super::settings::{effective_owner_open_id, BridgeSettings};
use crate::card20;
use crate::inbound::{parse_slash_command, FeishuInboundMessage, FeishuSlashCommand};
use crate::FeishuService;
use fugue_conversations::i18n::l;

/// What the server does with a new message it takes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TopLevelRequest {
    /// The launcher card, with this first prompt (and directory, for `/new <directory>`).
    Launcher { prompt: String, directory: Option<String> },
    /// One of the server's own commands.
    Command(FeishuSlashCommand),
    /// The group is kept for scheduled tasks (`replyDedicatedScheduleGroupNotice`).
    DedicatedGroupNotice,
    /// `/share [group]` outside a topic: the topic of the agent in `block_id`.
    Share { block_id: String, query: String },
    /// `/relay [instruction]` outside a topic: a relay launcher for the agent in `block_id`.
    Relay { block_id: String, instruction: String },
    /// A quoted reply to a message no topic holds, or a forwarded message or card
    /// (`handleUnboundQuotedOrForwardedMessage`).
    Quoted,
    /// `/grant`, `/ungrant`, `/grants` outside a topic (chat-wide grants).
    GrantCommand,
    /// `/esc` with no session to interrupt.
    EscNotice,
}

/// `launcherWakeKeywords`.
const WAKE_KEYWORDS: [&str; 6] = ["new", "/new", "新建", "新建会话", "创建会话", "/start"];

/// `parseCommandArgument`: the text after `command` (empty for the bare command).
pub fn command_argument(text: &str, command: &str) -> Option<String> {
    let trimmed = text.trim();
    let lower = trimmed.to_lowercase();
    if lower == command {
        return Some(String::new());
    }
    for sep in [' ', '\t', '\n'] {
        if lower.starts_with(&format!("{command}{sep}")) {
            return Some(trimmed[command.len()..].trim().to_string());
        }
    }
    None
}

/// `parseNewSessionPrompt`: a wake keyword (empty prompt) or `/new <prompt>`.
pub fn new_session_prompt(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if WAKE_KEYWORDS.contains(&trimmed.to_lowercase().as_str()) {
        return Some(String::new());
    }
    command_argument(trimmed, "/new")
}

/// `extractLauncherPrompt`.
pub fn launcher_prompt(text: &str) -> String {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    new_session_prompt(trimmed).unwrap_or_else(|| trimmed.to_string())
}


/// `isOwnerMessage`: the recorded owner; with none, the direct-message conversation chosen as
/// the target.
pub fn is_owner_message(msg: &FeishuInboundMessage, cfg: &FeishuConfigDto) -> bool {
    let sender = msg.sender_open_id.trim();
    if sender.is_empty() {
        return false;
    }
    let owner = effective_owner_open_id(cfg);
    if !owner.is_empty() {
        return sender == owner;
    }
    let target = cfg.receive_id.trim();
    msg.chat_type == "p2p" && !target.is_empty() && (msg.chat_id == target || sender == target)
}

/// `isBotMentioned`: the bot's open id among the mentions; while it is not known, its name, or
/// else any mention of a person or bot.
pub fn is_bot_mentioned(msg: &FeishuInboundMessage, bot_open_id: Option<&str>, bot_name: Option<&str>) -> bool {
    if msg.mention_details.is_empty() && msg.mentions.is_empty() {
        return false;
    }
    if let Some(bot) = bot_open_id.filter(|b| !b.is_empty()) {
        return msg.mentions.iter().any(|m| m == bot) || msg.mention_details.iter().any(|m| m.open_id == bot);
    }
    if let Some(name) = bot_name.filter(|n| !n.is_empty()) {
        if msg.mention_details.iter().any(|m| m.name.to_lowercase() == name.to_lowercase()) {
            return true;
        }
    }
    msg.mention_details.iter().any(|m| !m.open_id.is_empty() || m.key.starts_with("@_user_")) || !msg.mentions.is_empty()
}

/// The image paths of a message in its prompt (`composePrompt(text:imagePaths:)`).
pub fn compose_prompt(text: &str, image_paths: &[String]) -> String {
    super::media::compose_prompt(text, image_paths, &[])
}

impl FeishuService {
    pub(crate) fn is_owner_operator(&self, open_id: &str) -> bool {
        let owner = effective_owner_open_id(&self.get_config());
        !owner.is_empty() && open_id.trim() == owner
    }

    /// The new message the server answers itself, if `msg` is one (see the module comment).
    pub(crate) fn launcher_request(&self, msg: &FeishuInboundMessage) -> Option<TopLevelRequest> {
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return None;
        }
        let cfg = self.get_config();
        if !cfg.enabled || !is_owner_message(msg, &cfg) {
            return None;
        }
        let settings = BridgeSettings::from_config(&cfg);
        if !settings.allow_inbound_control {
            return None;
        }
        let direct = msg.chat_type == "p2p" || msg.chat_type.trim().is_empty();
        let bot = self.runtime.read().bot_identity.clone();
        let mentioned = is_bot_mentioned(msg, bot.bot_open_id.as_deref(), bot.bot_name.as_deref());
        let command_text = super::auth::sanitize_inbound_message_text(msg, &self.bot_identity_for_auth());
        let text = msg.text.trim();
        let is_reply = [msg.root_id.as_deref(), msg.parent_id.as_deref()]
            .into_iter()
            .flatten()
            .any(|id| !id.trim().is_empty());
        if is_reply {
            // Replies in the server's topics (and exited ones) are routed as topic replies.
            if self.own_topic_for_message(msg).is_some() || !(direct || mentioned) {
                return None;
            }
            if super::slash::is_collaborator_command(&command_text) {
                return Some(TopLevelRequest::GrantCommand);
            }
            if super::slash::parse_esc_follow_up(&command_text).is_some() {
                return Some(TopLevelRequest::EscNotice);
            }
            if !matches!(msg.message_type.as_str(), "text" | "post" | "image" | "file" | "audio" | "interactive" | "merge_forward") {
                return None;
            }
            return Some(TopLevelRequest::Quoted);
        }
        if matches!(msg.message_type.as_str(), "merge_forward" | "interactive") {
            if !(direct || mentioned) {
                return None;
            }
            if !direct && self.is_schedule_dedicated_group(&msg.chat_id) {
                return Some(TopLevelRequest::DedicatedGroupNotice);
            }
            return Some(TopLevelRequest::Quoted);
        }
        if !matches!(msg.message_type.as_str(), "text" | "post" | "image" | "file" | "audio") {
            return None;
        }
        if direct {
            if text.is_empty() && msg.image_keys.is_empty() && msg.file_attachments.is_empty() && msg.mentions.is_empty() {
                return None;
            }
        } else if !mentioned || self.app_flat_groups.read().contains(msg.chat_id.trim()) {
            return None;
        }
        if super::slash::is_collaborator_command(&command_text) {
            return Some(TopLevelRequest::GrantCommand);
        }
        if super::slash::parse_esc_follow_up(&command_text).is_some() {
            return Some(TopLevelRequest::EscNotice);
        }
        if !direct && self.is_schedule_dedicated_group(&msg.chat_id) {
            return Some(TopLevelRequest::DedicatedGroupNotice);
        }
        if let Some(query) = super::slash::parse_share_query(&command_text) {
            if let Some(block_id) = self.preferred_source_agent_block() {
                return Some(TopLevelRequest::Share { block_id, query });
            }
        }
        if let Some(instruction) = super::slash::parse_relay_instruction(&command_text) {
            if let Some(block_id) = self.preferred_source_agent_block() {
                return Some(TopLevelRequest::Relay { block_id, instruction });
            }
        }
        match parse_slash_command(text) {
            Some(FeishuSlashCommand::New { .. }) | None => {}
            Some(other) => return Some(TopLevelRequest::Command(other)),
        }
        let prompt = launcher_prompt(text);
        // `/new <directory>`: a new session there.
        if let Some(arg) = new_session_prompt(text).filter(|a| !a.is_empty() && !a.contains(char::is_whitespace)) {
            let expanded = super::launcher::expand_user_path(&arg);
            if (arg.starts_with('/') || arg.starts_with('~') || arg.contains(':')) && Path::new(&expanded).is_dir() {
                return Some(TopLevelRequest::Launcher { prompt: String::new(), directory: Some(expanded) });
            }
        }
        Some(TopLevelRequest::Launcher { prompt, directory: None })
    }

    pub(crate) async fn handle_launcher_request(self: &Arc<Self>, msg: FeishuInboundMessage, request: TopLevelRequest) {
        let cfg = self.get_config();
        // A direct message from the target's person records them as the owner.
        if msg.chat_type == "p2p" {
            self.record_owner_if_missing(&msg.sender_open_id);
        }
        match request {
            TopLevelRequest::Share { block_id, query } => self.handle_slash_share(&query, &block_id, &msg).await,
            TopLevelRequest::Relay { block_id, instruction } => {
                // The message's images and files go with the instruction (`bridge::media`).
                let media = self.download_direct_media(&msg).await;
                if media.failed_entirely() {
                    let (title, body) = media.error_text();
                    self.reply_status_card(&msg, &format!("⚠️ {title}"), &l("Error"), "red", &body).await;
                    return;
                }
                let prompt = media.prompt(&instruction);
                if self.present_relay_launcher(&msg, &block_id, prompt).await.is_none() {
                    warn!(block = %block_id, "no relay launcher for a top-level /relay");
                }
            }
            TopLevelRequest::Quoted => self.handle_quoted_message(&msg).await,
            TopLevelRequest::GrantCommand => self.run_unbound_grant_command(&msg).await,
            TopLevelRequest::EscNotice => {
                let body = l("Send /esc (or /esc <new instruction>) inside an active session thread or bound group to interrupt the running agent.");
                self.reply_status_card(&msg, &format!("⎋ {}", l("Interrupt Session")), &l("No Session"), "neutral", &body).await;
            }
            TopLevelRequest::Launcher { prompt, directory } => {
                let media = self.download_direct_media(&msg).await;
                if media.failed_entirely() {
                    let (title, body) = media.error_text();
                    self.reply_status_card(&msg, &format!("⚠️ {title}"), &l("Error"), "red", &body).await;
                    return;
                }
                let prompt = media.prompt(&prompt);
                if self.present_launcher(&msg, prompt, directory).await.is_none() {
                    warn!(message_id = %msg.message_id, "the launcher card was not posted");
                }
            }
            TopLevelRequest::Command(cmd) => self.handle_slash_command(&cfg, &msg, cmd).await,
            TopLevelRequest::DedicatedGroupNotice => {
                let body = card20::escape_markdown_inline(&fugue_schedules::routing::dedicated_schedule_group_rejection_message());
                self.reply_status_card(&msg, &format!("⏰ {}", l("Scheduled Task Group")), &l("Dedicated"), "orange", &body).await;
            }
        }
    }

    /// `handleUnboundQuotedOrForwardedMessage`: the quoted or forwarded message's text and
    /// images become the launcher's context (the reply's own text its prompt); a quoted Fugue
    /// card of a running agent opens a relay launcher for that agent instead.
    pub(crate) async fn handle_quoted_message(self: &Arc<Self>, msg: &FeishuInboundMessage) {
        if msg.chat_type != "p2p" && self.is_schedule_dedicated_group(&msg.chat_id) {
            let body = card20::escape_markdown_inline(&fugue_schedules::routing::dedicated_schedule_group_rejection_message());
            self.reply_status_card(msg, &format!("⏰ {}", l("Scheduled Task Group")), &l("Dedicated"), "orange", &body).await;
            return;
        }
        let is_reply = [msg.root_id.as_deref(), msg.parent_id.as_deref()].into_iter().flatten().any(|id| !id.trim().is_empty());
        let reference = if is_reply {
            msg.parent_id.clone().filter(|p| !p.trim().is_empty()).or_else(|| msg.root_id.clone()).unwrap_or_default()
        } else {
            msg.message_id.clone()
        };
        let snapshot = if reference.trim().is_empty() { None } else { self.fetch_message_snapshot(reference.trim()).await };
        // The quoted message's images and files and the message's own (`bridge::media`).
        let media = self.quoted_message_media(msg, &reference, snapshot.as_ref()).await;
        let raw_instruction = if is_reply { super::slash::extract_launcher_prompt(&msg.text) } else { String::new() };
        let instruction = media.direct_prompt(&raw_instruction);

        let embedded = snapshot.as_ref().and_then(|s| s.embedded_pane_id.clone());
        if let Some(pane) = embedded {
            let block = self
                .block_for_card_value(&super::quoted::server_block_id(&pane))
                .or_else(|| self.block_for_card_value(&format!("block:{pane}")))
                .filter(|b| self.bridge.get_block(b).is_some_and(|block| super::sync::block_runs_agent(&block)));
            if let Some(block_id) = block {
                let relay_instruction = media.prompt(&raw_instruction);
                if self.present_relay_launcher(msg, &block_id, relay_instruction).await.is_none() {
                    warn!(block = %block_id, "no relay launcher for a quoted Fugue card");
                }
                return;
            }
        }

        let fallback_inline = if is_reply { String::new() } else { msg.text.trim().to_string() };
        let snapshot_text = snapshot.as_ref().map(|s| s.extracted_text.trim().to_string()).unwrap_or_default();
        let base = if snapshot_text.is_empty() { fallback_inline } else { snapshot_text };
        let quoted_lines = media.quoted_media_lines();
        let context = match (base.is_empty(), quoted_lines.is_empty()) {
            (_, true) => base,
            (true, false) => quoted_lines.join("\n"),
            (false, false) => format!("{base}\n{}", quoted_lines.join("\n")),
        };
        if context.is_empty() && instruction.is_empty() && media.attempted_images + media.attempted_attachments > 0 {
            let (title, body) = media.error_text();
            self.reply_status_card(msg, &format!("⚠️ {title}"), &l("Error"), "red", &body).await;
            return;
        }
        if self.present_launcher_with_context(msg, instruction, (!context.is_empty()).then_some(context)).await.is_none() {
            warn!(message_id = %msg.message_id, "the launcher card for a quoted message was not posted");
        }
    }

    /// A status card answering `msg` where it was sent (`replyCardInPlace`).
    pub(crate) async fn reply_status_card(&self, msg: &FeishuInboundMessage, title: &str, tag: &str, color: &str, body: &str) {
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        let mention = card20::sanitized_mention_open_id(Some(&msg.sender_open_id)).filter(|m| Some(m) != bot.as_ref());
        let card = card20::build_launcher_status_card_object(
            title,
            tag,
            color,
            card20::DEFAULT_STATUS_SUBTITLE,
            body,
            mention.as_deref(),
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        let in_thread = msg.root_id.as_deref().is_some_and(|r| !r.is_empty());
        let cfg = self.get_config();
        if let Err(err) = self.messenger().reply_card(&cfg, &msg.message_id, &card, in_thread).await {
            warn!(message_id = %msg.message_id, error = %err, "failed to answer a Feishu message");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::inbound::FeishuMessageMention;

    fn msg(text: &str) -> FeishuInboundMessage {
        FeishuInboundMessage {
            event_id: "ev".into(),
            message_id: "om_1".into(),
            chat_id: "oc_dm".into(),
            chat_type: "p2p".into(),
            sender_open_id: "ou_owner".into(),
            sender_type: "user".into(),
            message_type: "text".into(),
            text: text.into(),
            ..Default::default()
        }
    }

    #[test]
    fn launcher_prompts_and_wake_words() {
        assert_eq!(launcher_prompt("/new fix the tests"), "fix the tests");
        assert_eq!(launcher_prompt("新建会话"), "");
        assert_eq!(launcher_prompt("/start"), "");
        assert_eq!(launcher_prompt("  plain words "), "plain words");
        assert_eq!(launcher_prompt("/newer things"), "/newer things");
        assert_eq!(command_argument("/esc\tstop", "/esc").as_deref(), Some("stop"));
        assert_eq!(command_argument("/escape", "/esc"), None);
    }

    #[test]
    fn the_owner_is_the_recorded_one_or_the_direct_message_target() {
        let mut cfg = FeishuConfigDto { owner_open_id: "ou_owner".into(), ..Default::default() };
        assert!(is_owner_message(&msg("hi"), &cfg));
        let mut other = msg("hi");
        other.sender_open_id = "ou_guest".into();
        assert!(!is_owner_message(&other, &cfg));
        cfg.owner_open_id.clear();
        cfg.receive_id = "oc_dm".into();
        assert!(is_owner_message(&other, &cfg), "the target direct chat counts with no owner recorded");
        let mut group = other.clone();
        group.chat_type = "group".into();
        assert!(!is_owner_message(&group, &cfg));
        cfg.receive_id.clear();
        assert!(!is_owner_message(&msg("hi"), &cfg), "an unpaired bot has no owner");
    }

    #[test]
    fn a_group_message_is_for_this_bot_when_it_mentions_it() {
        let mut m = msg("hi");
        m.chat_type = "group".into();
        assert!(!is_bot_mentioned(&m, Some("ou_bot"), None));
        m.mention_details = vec![FeishuMessageMention { key: "@_user_1".into(), open_id: "ou_other".into(), name: "Other".into() }];
        m.mentions = vec!["ou_other".into()];
        assert!(!is_bot_mentioned(&m, Some("ou_bot"), Some("Fugue")));
        assert!(is_bot_mentioned(&m, None, None), "any mention while the bot is unknown");
        m.mention_details.push(FeishuMessageMention { key: "@_user_2".into(), open_id: "ou_bot".into(), name: "Fugue".into() });
        m.mentions.push("ou_bot".into());
        assert!(is_bot_mentioned(&m, Some("ou_bot"), None));
        let mut named = msg("hi");
        named.mention_details = vec![FeishuMessageMention { key: String::new(), open_id: String::new(), name: "fugue".into() }];
        assert!(is_bot_mentioned(&named, None, Some("Fugue")));
    }

    #[test]
    fn image_paths_join_the_prompt_as_the_app_writes_them() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
        let one = vec!["/m/a.png".to_string()];
        let two = vec!["/m/a.png".to_string(), "/m/b.png".to_string(), "/m/a.png".to_string()];
        assert_eq!(compose_prompt("", &one), "Please inspect this image: /m/a.png");
        assert_eq!(compose_prompt("", &two), "Please inspect these images: /m/a.png /m/b.png");
        assert_eq!(compose_prompt("look", &one), "look /m/a.png");
        assert_eq!(compose_prompt("a\nb", &two), "a\nb\n/m/a.png\n/m/b.png");
        assert_eq!(compose_prompt(" text ", &[]), "text");
    }
}
