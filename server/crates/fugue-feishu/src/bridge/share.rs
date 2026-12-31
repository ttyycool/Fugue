//! Sharing a live topic to a group (`/share`, the root card's "Share to Group…" button and its
//! picker) and the root card's relay button, in fugue-server. Ports of the sharing part of
//! `FeishuBridgeTopicSharing.swift` and `handleOpenRelayLauncher` of
//! `FeishuBridgeSlashHandlers.swift`; the move itself is `sync::share`.
//!
//! The source of a top-level `/share` or `/relay` (`preferredSourceAgentPaneForRelay`) is the
//! focused terminal of a session's active tab when it runs an agent, else the first terminal
//! running one: the server knows no frontmost window, so sessions are taken in their order.

use std::sync::Arc;

use serde_json::Value;
use tracing::warn;

use super::auth;
use super::launcher::inline_response;
use super::sync::block_runs_agent;
use super::topics::TopicBinding;
use crate::card20::{self, LauncherOption};
use crate::im::FeishuDiscoveredChat;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use crate::FeishuService;
use fugue_conversations::i18n::l;
use fugue_conversations::lf;

/// The picker's value for "create a new group" (`newGroupOptionValue`).
pub const NEW_GROUP_OPTION: &str = "__fugue_new_group__";

/// `isNewGroupRequest`.
pub fn is_new_group_request(query: &str) -> bool {
    ["new", "新建", "新群", "新建群", "新建群聊"].contains(&query.trim().to_lowercase().as_str())
}

/// The card ops this module answers.
pub fn is_share_op(op: &str) -> bool {
    matches!(op, "open_share_picker" | "share_topic_submit" | "share_topic_cancel" | "open_relay_launcher")
}

/// `/share` arguments: the group to share to and whether its members may send prompts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShareQuery {
    pub search_key: String,
    pub grant_talk: bool,
}

/// `handleSlashShareInTopic`'s parsing: a trailing `grant` / `l1` / `协作` / `允许对话` lets
/// the group's members talk.
pub fn parse_share_query(query: &str) -> ShareQuery {
    let mut tokens: Vec<&str> = query.split_whitespace().collect();
    let mut grant_talk = false;
    if tokens.len() > 1 {
        let last = tokens[tokens.len() - 1].to_lowercase();
        if ["grant", "l1", "协作", "允许对话"].contains(&last.as_str()) {
            grant_talk = true;
            tokens.pop();
        }
    }
    ShareQuery { search_key: tokens.join(" "), grant_talk }
}

/// The group a `/share` names: an exact name, else a name containing the key (case-insensitive);
/// an `oc_` id as it is.
pub fn match_share_target(chats: &[FeishuDiscoveredChat], key: &str) -> Option<FeishuDiscoveredChat> {
    if key.starts_with("oc_") {
        return Some(chats.iter().find(|c| c.chat_id == key).cloned().unwrap_or_else(|| FeishuDiscoveredChat {
            chat_id: key.to_string(),
            name: key.to_string(),
            chat_mode: "group".into(),
        }));
    }
    let lower = key.to_lowercase();
    chats
        .iter()
        .find(|c| c.name.to_lowercase() == lower)
        .or_else(|| chats.iter().find(|c| c.name.to_lowercase().contains(&lower)))
        .cloned()
}

impl FeishuService {
    /// `preferredSourceAgentPaneForRelay`: the terminal a top-level `/share` or `/relay` acts on.
    pub(crate) fn preferred_source_agent_block(&self) -> Option<String> {
        let sessions = self.bridge.list_sessions();
        for session in &sessions {
            let Some(window) = session.windows.iter().find(|w| Some(&w.window_id) == session.active_window_id.as_ref()) else { continue };
            if let Some(block) = window.blocks.iter().find(|b| b.block_id == window.focused_block_id) {
                if block_runs_agent(block) {
                    return Some(block.block_id.clone());
                }
            }
        }
        sessions.iter().flat_map(|s| s.windows.iter()).flat_map(|w| w.blocks.iter()).find(|b| block_runs_agent(b)).map(|b| b.block_id.clone())
    }

    /// `resolveRelaySourcePane(for:)`: the running agent a card's button acts on, by the card's
    /// topic, else by the block it names.
    pub(crate) fn card_source_block(&self, action: &FeishuInboundCardAction) -> Option<(String, Option<TopicBinding>)> {
        let by_topic = self.topics.read().find_binding_for_card_action(action).cloned();
        if let Some(binding) = by_topic {
            if self.bridge.get_block(&binding.block_id).is_some_and(|b| block_runs_agent(&b)) {
                return Some((binding.block_id.clone(), Some(binding)));
            }
        }
        let named = action.value_map.get("block").cloned().unwrap_or_default();
        let block_id = self.block_for_card_value(&named)?;
        if !self.bridge.get_block(&block_id).is_some_and(|b| block_runs_agent(&b)) {
            return None;
        }
        let binding = self.topics.read().binding(&block_id).cloned();
        Some((block_id, binding))
    }

    /// `postShareTopicPickerCard`: into the topic's thread when it has one, else to the chat (or
    /// person) given.
    async fn post_share_picker(&self, block_id: &str, binding: Option<&TopicBinding>, chats: &[FeishuDiscoveredChat], fallback_chat: &str, fallback_open_id: &str) -> bool {
        let current = binding.and_then(|b| b.chat_id.clone()).unwrap_or_default();
        let mut options = vec![LauncherOption { value: NEW_GROUP_OPTION.into(), label: format!("➕ {}", l("New Group")) }];
        options.extend(chats.iter().map(|c| {
            let suffix = if !current.is_empty() && c.chat_id == current { format!(" · {}", l("Current")) } else { String::new() };
            LauncherOption { value: c.chat_id.clone(), label: format!("👥 {}{suffix}", c.name) }
        }));
        let default_target = chats.iter().find(|c| c.chat_id != current).map(|c| c.chat_id.clone()).unwrap_or_else(|| NEW_GROUP_OPTION.into());
        let live = self.live_block(block_id);
        let agent = live.as_ref().map(|b| super::sync::agent_display_name(&b.block)).unwrap_or_default();
        let workspace = live.as_ref().map(|b| b.session_label.clone()).unwrap_or_default();
        let path = live.as_ref().map(|b| super::launcher::abbreviate_home(&b.block.cwd)).unwrap_or_default();
        let in_thread = binding.is_some_and(|b| !b.root_message_id.is_empty());
        let mention = if in_thread {
            let bot = self.runtime.read().bot_identity.bot_open_id.clone();
            auth::resolved_mention_open_id(Some(fallback_open_id), true, &self.auth_settings(), bot.as_deref())
        } else {
            None
        };
        let card = super::cards::build_share_topic_picker_card_object(&agent, &workspace, &path, block_id, &options, &default_target, mention.as_deref());
        if let Some(binding) = binding.filter(|b| !b.root_message_id.is_empty()) {
            return self.send_card_to_root(binding, &binding.root_message_id.clone(), &card).await.is_some();
        }
        let (receive_id, receive_type) = if !fallback_chat.is_empty() {
            (fallback_chat, "chat_id")
        } else if !fallback_open_id.is_empty() {
            (fallback_open_id, "open_id")
        } else {
            return false;
        };
        let cfg = self.get_config();
        match self.messenger().post_card(&cfg, receive_id, receive_type, &card).await {
            Ok(_) => true,
            Err(err) => {
                warn!(error = %err, "failed to post the share picker");
                false
            }
        }
    }

    /// `handleSlashShareInTopic`: `/share` posts the picker; `/share <group> [grant]` shares to
    /// that group (`new` creates one).
    pub(crate) async fn handle_slash_share(self: &Arc<Self>, query: &str, block_id: &str, msg: &FeishuInboundMessage) {
        let binding = self.topics.read().binding(block_id).cloned();
        let chats = self.resolve_available_group_chats().await;
        if query.trim().is_empty() {
            self.post_share_picker(block_id, binding.as_ref(), &chats, &msg.chat_id, &msg.sender_open_id).await;
            return;
        }
        let parsed = parse_share_query(query.trim());
        let matched = if is_new_group_request(&parsed.search_key) {
            let owner = self.owner_or(&msg.sender_open_id);
            match self.create_group_chat_for_block(block_id, &owner).await {
                Ok(chat) => Some(chat),
                Err(err) => {
                    let body = lf!("Could not create a Feishu group (the bot needs the im:chat:create permission): %@", err.to_string());
                    let card = self.notice_card(&format!("📤 {}", l("Share Topic to Group")), &l("Failed"), "red", &body, Some(&msg.sender_open_id), true);
                    self.reply_notice_card(msg, binding.as_ref(), binding.as_ref().map(|b| b.root_message_id.as_str()).unwrap_or(""), &card).await;
                    return;
                }
            }
        } else {
            match_share_target(&chats, &parsed.search_key)
        };
        let Some(target) = matched else {
            self.post_share_picker(block_id, binding.as_ref(), &chats, &msg.chat_id, &msg.sender_open_id).await;
            return;
        };
        if self.is_schedule_dedicated_group(&target.chat_id) {
            let body = card20::escape_markdown_inline(&fugue_schedules::routing::dedicated_schedule_group_rejection_message());
            let card = self.notice_card(&format!("⏰ {}", l("Scheduled Task Group")), &l("Dedicated"), "orange", &body, Some(&msg.sender_open_id), true);
            self.reply_notice_card(msg, binding.as_ref(), binding.as_ref().map(|b| b.root_message_id.as_str()).unwrap_or(""), &card).await;
            return;
        }
        self.record_owner_if_missing(&msg.sender_open_id);
        self.share_block_topic_to_group(block_id, &target.chat_id, &target.name, parsed.grant_talk, Some(&msg.sender_open_id), None).await;
    }

    /// The recorded owner, else `candidate`.
    fn owner_or(&self, candidate: &str) -> String {
        let owner = self.auth_settings().trimmed_owner_open_id().to_string();
        if owner.is_empty() { candidate.to_string() } else { owner }
    }

    /// The share picker's and the root card's buttons: `open_share_picker`,
    /// `share_topic_submit`, `share_topic_cancel`, `open_relay_launcher`.
    pub(crate) async fn handle_share_action(self: &Arc<Self>, action: &FeishuInboundCardAction) -> Value {
        let op = action.value_map.get("op").cloned().unwrap_or_default();
        match op.as_str() {
            "share_topic_cancel" => {
                let card = card20::build_launcher_status_card_object(
                    &format!("📤 {}", l("Share Topic to Group")),
                    &l("Cancelled"),
                    "neutral",
                    card20::DEFAULT_STATUS_SUBTITLE,
                    &format!("<font color='grey'>{}</font>", card20::escape_markdown_inline(&l("Topic share cancelled."))),
                    None,
                    card20::MAX_HEADER_TITLE_LENGTH,
                );
                if !action.open_message_id.is_empty() {
                    let cfg = self.get_config();
                    if let Err(err) = self.messenger().patch_card(&cfg, &action.open_message_id, &card).await {
                        warn!(error = %err, "failed to patch the cancelled share picker");
                    }
                }
                inline_response("info", &l("Cancelled"), Some(card))
            }
            "open_share_picker" => {
                let Some((block_id, binding)) = self.card_source_block(action) else {
                    return inline_response("warning", &l("Agent window is no longer open."), None);
                };
                let chats = self.resolve_available_group_chats().await;
                let chat = action.open_chat_id.clone().unwrap_or_default();
                if self.post_share_picker(&block_id, binding.as_ref(), &chats, &chat, &action.operator_open_id).await {
                    inline_response("info", &l("Opened group share picker."), None)
                } else {
                    inline_response("error", &l("Could not open group picker card."), None)
                }
            }
            "open_relay_launcher" => {
                let Some((block_id, binding)) = self.card_source_block(action) else {
                    return inline_response("warning", &l("Agent window is no longer open."), None);
                };
                let chat_id = action.open_chat_id.clone().filter(|c| !c.is_empty()).or_else(|| binding.as_ref().and_then(|b| b.chat_id.clone())).unwrap_or_default();
                let chat_type = binding.as_ref().and_then(|b| b.chat_type.clone()).unwrap_or_default();
                let origin = FeishuInboundMessage {
                    chat_id,
                    chat_type,
                    sender_open_id: action.operator_open_id.clone(),
                    ..Default::default()
                };
                if self.present_relay_launcher(&origin, &block_id, String::new()).await.is_some() {
                    inline_response("info", &l("Opened Agent Relay launcher in chat."), None)
                } else {
                    inline_response("error", &l("Could not start agent relay."), None)
                }
            }
            _ => self.submit_share(action).await,
        }
    }

    /// `handleShareTopicSubmit`.
    async fn submit_share(self: &Arc<Self>, action: &FeishuInboundCardAction) -> Value {
        let Some((block_id, _)) = self.card_source_block(action) else {
            return inline_response("warning", &l("Agent window is no longer open."), None);
        };
        let mut target = action.form_value.get("target_chat_id").map(|s| s.trim().to_string()).unwrap_or_default();
        if target.is_empty() {
            return inline_response("warning", &l("Please select a target Feishu group."), None);
        }
        let raw_grant = action.form_value.get("grant_group_talk").map(|s| s.trim().to_lowercase()).unwrap_or_default();
        let grant_talk = matches!(raw_grant.as_str(), "1" | "true" | "yes");
        self.record_owner_if_missing(&action.operator_open_id);
        let target_name = if target == NEW_GROUP_OPTION {
            let owner = self.owner_or(&action.operator_open_id);
            match self.create_group_chat_for_block(&block_id, &owner).await {
                Ok(created) => {
                    target = created.chat_id;
                    created.name
                }
                Err(err) => {
                    return inline_response(
                        "error",
                        &lf!("Could not create a Feishu group (the bot needs the im:chat:create permission): %@", err.to_string()),
                        None,
                    )
                }
            }
        } else {
            if self.is_schedule_dedicated_group(&target) {
                return inline_response("error", &fugue_schedules::routing::dedicated_schedule_group_rejection_message(), None);
            }
            let chats = self.resolve_available_group_chats().await;
            chats.into_iter().find(|c| c.chat_id == target).map(|c| c.name).unwrap_or_else(|| target.clone())
        };
        if self.share_block_topic_to_group(&block_id, &target, &target_name, grant_talk, Some(&action.operator_open_id), None).await.is_none() {
            return inline_response("error", &l("Failed to publish topic card to the selected group."), None);
        }
        let note = if grant_talk {
            l("Group members can reply in the shared thread (L1 collaboration, read-only web terminal).")
        } else {
            l("Read-only for group members until you run `/grant @member` in that thread.")
        };
        let mut lines = vec![
            format!("✅ **{}**", card20::escape_markdown_inline(&target_name)),
            format!("<font color='grey'>{}</font>", card20::escape_markdown_inline(&note)),
        ];
        if self.group_requires_bot_mention(&target).await {
            let bot = self.runtime.read().bot_identity.bot_name.clone().unwrap_or_default();
            let tip = match (bot.is_empty(), self.group_scope_missing()) {
                (false, true) => lf!("Tip: Reply with @%@ inside the group thread to send prompts (or enable im:message.group_msg in Feishu Console for @-free replies).", bot),
                (true, true) => l("Tip: @mention the bot when replying inside the group thread to send prompts (or enable im:message.group_msg in Feishu Console for @-free replies)."),
                (false, false) => lf!("Tip: Reply with @%@ inside the group thread to send prompts.", bot),
                (true, false) => l("Tip: @mention the bot when replying inside the group thread to send prompts."),
            };
            lines.push(format!("<font color='grey'>💡 {}</font>", card20::escape_markdown_inline(&tip)));
        }
        let card = card20::build_launcher_status_card_object(
            &format!("📤 {}", l("Shared Topic to Group")),
            &l("Shared"),
            "green",
            card20::DEFAULT_STATUS_SUBTITLE,
            &lines.join("\n"),
            None,
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        if !action.open_message_id.is_empty() {
            let cfg = self.get_config();
            if let Err(err) = self.messenger().patch_card(&cfg, &action.open_message_id, &card).await {
                warn!(error = %err, "failed to patch the share picker's completion card");
            }
        }
        inline_response("success", &lf!("Shared live topic to %@", target_name), Some(card))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chat(id: &str, name: &str) -> FeishuDiscoveredChat {
        FeishuDiscoveredChat { chat_id: id.into(), name: name.into(), chat_mode: "group".into() }
    }

    #[test]
    fn share_queries_take_a_trailing_grant_word() {
        assert_eq!(parse_share_query("Team Room grant"), ShareQuery { search_key: "Team Room".into(), grant_talk: true });
        assert_eq!(parse_share_query("Team 协作"), ShareQuery { search_key: "Team".into(), grant_talk: true });
        assert_eq!(parse_share_query("grant"), ShareQuery { search_key: "grant".into(), grant_talk: false }, "a lone word is the group");
        assert_eq!(parse_share_query("Team"), ShareQuery { search_key: "Team".into(), grant_talk: false });
        assert!(is_new_group_request(" 新建群 ") && is_new_group_request("NEW") && !is_new_group_request("news"));
    }

    #[test]
    fn share_targets_match_names_exactly_first_then_by_part() {
        let chats = vec![chat("oc_1", "Release Team"), chat("oc_2", "Team")];
        assert_eq!(match_share_target(&chats, "team").unwrap().chat_id, "oc_2");
        assert_eq!(match_share_target(&chats, "release").unwrap().chat_id, "oc_1");
        assert_eq!(match_share_target(&chats, "oc_9").unwrap().name, "oc_9");
        assert!(match_share_target(&chats, "nobody").is_none());
    }
}
