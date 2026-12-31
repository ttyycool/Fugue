//! Replies in the server's own topics: who may send them and the commands inside a topic. The
//! topic part of `FeishuBridgeAuthorization.handleInboundEvent`, `handleOwnerInboundMessage`
//! (`deliverOwnerMessage`) and `handleCollaboratorInboundMessage`, with the collaborator grants
//! kept by the server (`feishu-grants.json`, `feishu.grants.*`).
//!
//! - The owner: `/grant`, `/ungrant`, `/grants` (`grant_commands`), `/web` (a web terminal card
//!   sent to the owner's direct messages), `/esc [follow-up]` (Escape, then the follow-up once
//!   the agent settles), `/relay`, `/share` (`share`), and anything else typed into the topic's
//!   terminal.
//! - A collaborator with a matching grant: `/web` (read-only), a notice for the owner-only
//!   commands, and prompts, each using up one message of a counted grant.
//! - Anyone else who mentions the bot: the "Read-Only Shared Thread" notice, once per person
//!   and topic.

use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use chrono::Utc;
use serde_json::{json, Value};
use tracing::warn;

use super::auth::{
    self, BotIdentity, FeishuAuthSettings, FeishuReceiveIdType, TopicBindingRef, TopicBindingView,
};
use super::grant_commands::{handle_collaborator_command, GrantCommandInput};
use super::grants::{FeishuCollaboratorGrant, GrantChanges};
use super::settings::BridgeSettings;
use super::launcher::inline_response;
use super::slash;
use crate::card20;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use crate::FeishuService;
use fugue_conversations::i18n::l;

/// The feature string: the server keeps the collaborator grants and answers replies in its
/// topics with the app's rules (`feishu.grants.*`).
pub const FEATURE: &str = "feishu_grants.v1";

/// `interruptFollowUpMinDelay` / `SettleTimeout` / `PollInterval`.
const INTERRUPT_MIN_DELAY: Duration = Duration::from_millis(250);
const INTERRUPT_SETTLE_TIMEOUT: Duration = Duration::from_millis(1800);
const INTERRUPT_POLL: Duration = Duration::from_millis(120);

/// What a topic reply is, once its sender is known.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TopicReplyAction {
    /// Type it into the topic's terminal (and use up one message of `grant`).
    Deliver { grant: Option<String> },
    /// `/grant`, `/ungrant`, `/grants` from the owner.
    GrantCommand,
    /// `/web`: a web terminal card (writable for the owner).
    WebLink { writable: bool },
    /// `/esc` with its follow-up prompt (empty: interrupt only).
    Interrupt { follow_up: String },
    /// A collaborator tried an owner-only command.
    PermissionNotice,
    /// Someone without a grant mentioned the bot.
    ReadOnlyNotice,
    /// `/relay [instruction]` from the owner: a relay launcher for this topic's agent.
    Relay { instruction: String },
    /// `/share [group]` from the owner: the share picker, or a share into the named group.
    Share { query: String },
    /// Nothing to do (no text, not addressed, or already told).
    Ignore,
}

impl FeishuService {
    /// The settings authorization reads, from the bridge's configuration.
    pub(crate) fn auth_settings(&self) -> FeishuAuthSettings {
        let cfg = self.get_config();
        let bridge = BridgeSettings::from_config(&cfg);
        FeishuAuthSettings {
            owner_open_id: cfg.owner_open_id.clone(),
            target_id: cfg.receive_id.clone(),
            receive_id_type: FeishuReceiveIdType::parse(&cfg.receive_id_type).unwrap_or(FeishuReceiveIdType::ChatId),
            allow_inbound_control: bridge.allow_inbound_control,
            allow_guest_read_only_web_terminal: bridge.allow_guest_read_only_web_terminal,
        }
    }

    pub(crate) fn bot_identity_for_auth(&self) -> BotIdentity {
        let bot = self.runtime.read().bot_identity.clone();
        BotIdentity::new(bot.bot_open_id.as_deref(), bot.bot_name.as_deref())
    }

    /// The server's topic of `block_id` as grant matching sees it.
    pub(crate) fn own_topic_view(&self, block_id: &str) -> Option<TopicBindingRef> {
        let topics = self.topics.read();
        let b = topics.binding(block_id)?;
        Some(TopicBindingRef {
            block_id: b.block_id.clone(),
            chat_id: b.chat_id.clone().unwrap_or_default(),
            root_message_id: b.root_message_id.clone(),
            other_message_ids: b.routable_message_ids().into_iter().filter(|id| *id != b.root_message_id).collect(),
        })
    }

    /// Decides what a reply in the server's topic of `topic` is (pure apart from the grant
    /// store and the notice throttle).
    pub(crate) fn classify_topic_reply(&self, msg: &FeishuInboundMessage, topic: &TopicBindingRef) -> TopicReplyAction {
        let settings = self.auth_settings();
        let bot = self.bot_identity_for_auth();
        let text = auth::sanitize_inbound_message_text(msg, &bot);
        let topic_message = |id: &str| id == topic.root_message_id || topic.other_message_ids.iter().any(|m| m == id);
        let has_content = super::media::has_deliverable_content(msg, &text, &topic_message);
        if auth::is_owner_message(msg, &settings) {
            if !has_content {
                return TopicReplyAction::Ignore;
            }
            if slash::is_collaborator_command(&text) {
                return TopicReplyAction::GrantCommand;
            }
            if slash::is_web_terminal_command(&text) {
                return TopicReplyAction::WebLink { writable: settings.allow_inbound_control };
            }
            if let Some(follow_up) = slash::parse_esc_follow_up(&text) {
                return TopicReplyAction::Interrupt { follow_up };
            }
            if let Some(instruction) = slash::parse_relay_instruction(&text) {
                return TopicReplyAction::Relay { instruction };
            }
            if let Some(query) = slash::parse_share_query(&text) {
                return TopicReplyAction::Share { query };
            }
            return TopicReplyAction::Deliver { grant: None };
        }
        let now = Utc::now();
        let grant_id = {
            let mut grants = self.grants.write();
            if !grants.prune_expired(now).is_empty() {
                self.grants_revision.fetch_add(1, Ordering::Relaxed);
            }
            let chat = (!msg.chat_id.is_empty()).then_some(msg.chat_id.as_str());
            auth::matching_collaborator_grant(grants.grants(), &msg.sender_open_id, chat, Some(topic as &dyn TopicBindingView), now)
                .map(|g| g.id.clone())
        };
        if let Some(grant) = grant_id {
            if !has_content {
                return TopicReplyAction::Ignore;
            }
            if slash::is_web_terminal_command(&text) {
                return TopicReplyAction::WebLink { writable: false };
            }
            if slash::is_collaborator_command(&text)
                || slash::parse_auth_command_args(&text).is_some()
                || slash::parse_esc_follow_up(&text).is_some()
                || slash::parse_share_query(&text).is_some()
                || slash::parse_relay_instruction(&text).is_some()
            {
                return TopicReplyAction::PermissionNotice;
            }
            return TopicReplyAction::Deliver { grant: Some(grant) };
        }
        if auth::is_bot_mentioned(msg, &bot) && !msg.sender_open_id.is_empty() {
            let root = msg.root_id.as_deref().filter(|r| !r.is_empty()).unwrap_or(&topic.root_message_id);
            if self.auth_policy.should_notify_unauthorized_user(root, &msg.sender_open_id) {
                return TopicReplyAction::ReadOnlyNotice;
            }
        }
        TopicReplyAction::Ignore
    }

    /// A reply in one of the server's topics (`block_id`'s).
    pub(crate) async fn handle_topic_reply(self: &Arc<Self>, msg: FeishuInboundMessage, block_id: String) {
        self.handle_topic_reply_addressed(msg, block_id, false).await;
    }

    /// A reply in `block_id`'s topic; `addressed` when the caller already knows it is for this
    /// bot (a flat group's message). Otherwise, in a group, the owner's and collaborators'
    /// replies count only when they are for this bot (`isForThisBot`: an @mention, or the
    /// mention-free rules).
    pub(crate) async fn handle_topic_reply_addressed(self: &Arc<Self>, msg: FeishuInboundMessage, block_id: String, addressed: bool) {
        // Another bot's message is not a prompt.
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return;
        }
        let Some(topic) = self.own_topic_view(&block_id) else { return };
        let action = self.classify_topic_reply(&msg, &topic);
        let needs_check = !matches!(action, TopicReplyAction::Ignore | TopicReplyAction::ReadOnlyNotice);
        if needs_check && !addressed && !self.is_for_this_bot(&msg).await {
            return;
        }
        match action {
            TopicReplyAction::Ignore => {}
            TopicReplyAction::Deliver { grant } => {
                if let Some(grant) = grant {
                    if self.grants.write().consume_quota(&grant).is_some() {
                        self.grants_revision.fetch_add(1, Ordering::Relaxed);
                    }
                } else if self.try_consume_ask_text_reply(&msg, Some(&topic.block_id)) {
                    // The owner's text answered the question the agent waits on (`bridge::ask`).
                    let cfg = self.get_config();
                    let _ = self.messenger().add_reaction(&cfg, &msg.message_id, "Typing").await;
                    return;
                }
                self.handle_inbound_message(msg, crate::ServerHandles::OwnTopic).await;
            }
            TopicReplyAction::GrantCommand => self.run_grant_command(&msg, &topic).await,
            TopicReplyAction::WebLink { writable } => self.send_topic_web_link(&msg, &topic, writable).await,
            TopicReplyAction::Interrupt { follow_up } => self.interrupt_topic(&msg, &topic, follow_up).await,
            TopicReplyAction::PermissionNotice => {
                let body = l("Collaborator access (L1) only allows replying in this thread and opening the read-only web terminal. Session creation, agent relay, topic sharing, and permission changes require the owner.");
                self.reply_topic_notice(&msg, &topic, &l("Permission Notice"), "L1", "orange", &body, false).await;
            }
            TopicReplyAction::Relay { instruction } => {
                // The reply's images and files (and those it quotes) go with the instruction.
                let Some(instruction) = self.topic_prompt_with_media(&msg, &instruction, Some(&topic.block_id)).await else {
                    return;
                };
                if self.present_relay_launcher(&msg, &topic.block_id, instruction).await.is_none() {
                    warn!(block = %topic.block_id, "no relay launcher for a Feishu topic");
                }
            }
            TopicReplyAction::Share { query } => self.handle_slash_share(&query, &topic.block_id, &msg).await,
            TopicReplyAction::ReadOnlyNotice => {
                let bot = self.runtime.read().bot_identity.bot_name.clone().unwrap_or_default();
                let prefix = if bot.is_empty() { String::new() } else { format!("@{bot} ") };
                let body = fugue_conversations::lf!(
                    "Only the session owner or granted collaborators can send prompts here. Ask the owner to reply `%@/grant @you` in this thread.",
                    prefix
                );
                let title = format!("🔒 {}", l("Read-Only Shared Thread"));
                self.reply_topic_notice(&msg, &topic, &title, "L0", "neutral", &body, false).await;
            }
        }
    }

    /// A status card inside the topic (`replyNoticeCard` for a topic-layout session).
    #[allow(clippy::too_many_arguments)]
    async fn reply_topic_notice(
        &self,
        msg: &FeishuInboundMessage,
        topic: &TopicBindingRef,
        title: &str,
        tag: &str,
        color: &str,
        body: &str,
        fallback_to_owner: bool,
    ) {
        let settings = self.auth_settings();
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        let mention = auth::resolved_mention_open_id(Some(&msg.sender_open_id), fallback_to_owner, &settings, bot.as_deref());
        let card = card20::build_launcher_status_card_object(
            title,
            tag,
            color,
            card20::DEFAULT_STATUS_SUBTITLE,
            body,
            mention.as_deref(),
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        let binding = self.topics.read().binding(&topic.block_id).cloned();
        self.reply_notice_card(msg, binding.as_ref(), &topic.root_message_id, &card).await;
    }

    /// `/grant`, `/ungrant`, `/grants` outside a topic (`handleCollaboratorCommand` with no
    /// binding): chat-wide and global grants, answered where the command was sent.
    pub(crate) async fn run_unbound_grant_command(&self, msg: &FeishuInboundMessage) {
        let settings = self.auth_settings();
        let bot = self.bot_identity_for_auth();
        let text = auth::sanitize_inbound_message_text(msg, &bot);
        let grants = self.grants.read().grants().to_vec();
        let outcome = handle_collaborator_command(&GrantCommandInput {
            text: &text,
            msg,
            binding: None,
            grants: &grants,
            settings: &settings,
            bot: &bot,
            now: Utc::now(),
        });
        let Some(outcome) = outcome else { return };
        if !outcome.changes.is_empty() {
            self.grants.write().apply(&outcome.changes);
            self.grants_revision.fetch_add(1, Ordering::Relaxed);
        }
        let reply = outcome.reply;
        let card = card20::build_launcher_status_card_object(
            &reply.title,
            &reply.tag_text,
            &reply.tag_color,
            card20::DEFAULT_STATUS_SUBTITLE,
            &reply.body_markdown,
            reply.mention_open_id.as_deref(),
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        self.reply_card_in_place(msg, &card).await;
    }

    async fn run_grant_command(&self, msg: &FeishuInboundMessage, topic: &TopicBindingRef) {
        let settings = self.auth_settings();
        let bot = self.bot_identity_for_auth();
        let text = auth::sanitize_inbound_message_text(msg, &bot);
        let grants = self.grants.read().grants().to_vec();
        let outcome = handle_collaborator_command(&GrantCommandInput {
            text: &text,
            msg,
            binding: Some(topic as &dyn TopicBindingView),
            grants: &grants,
            settings: &settings,
            bot: &bot,
            now: Utc::now(),
        });
        let Some(outcome) = outcome else { return };
        if !outcome.changes.is_empty() {
            self.grants.write().apply(&outcome.changes);
            self.grants_revision.fetch_add(1, Ordering::Relaxed);
        }
        let reply = outcome.reply;
        let card = card20::build_launcher_status_card_object(
            &reply.title,
            &reply.tag_text,
            &reply.tag_color,
            card20::DEFAULT_STATUS_SUBTITLE,
            &reply.body_markdown,
            reply.mention_open_id.as_deref(),
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        let root = msg.root_id.clone().filter(|r| !r.is_empty()).unwrap_or_else(|| topic.root_message_id.clone());
        let cfg = self.get_config();
        if let Err(err) = self.messenger().reply_card_in_thread(&cfg, &root, &card).await {
            warn!(root, error = %err, "failed to answer a grant command");
        }
    }

    /// `deliverWebTerminalLinkForBoundTopic`: the card goes to the sender's direct messages; a
    /// read-only one falls back to the topic, a writable one never does.
    async fn send_topic_web_link(&self, msg: &FeishuInboundMessage, topic: &TopicBindingRef, writable: bool) {
        let settings = self.auth_settings();
        let owner = auth::is_owner_message(msg, &settings);
        let workspace = writable && owner && auth::is_verified_owner(&msg.sender_open_id, &settings);
        let link = match self.create_web_link(&topic.block_id, writable, workspace, "http://127.0.0.1") {
            Ok(link) => link,
            Err(err) => {
                warn!(block = %topic.block_id, error = %err, "no web terminal link for a Feishu topic");
                return;
            }
        };
        let (agent, workspace_name, path) = self.topic_labels(&topic.block_id);
        let card = super::cards::build_web_terminal_access_card_object(&agent, &workspace_name, &path, &link.url, writable, None);
        let cfg = self.get_config();
        let recipient = if !msg.sender_open_id.is_empty() {
            msg.sender_open_id.clone()
        } else if writable {
            auth::effective_owner_open_id(&settings)
        } else {
            String::new()
        };
        if !recipient.is_empty() && self.messenger().post_card(&cfg, &recipient, "open_id", &card).await.is_ok() {
            return;
        }
        if !writable && !topic.root_message_id.is_empty() {
            let _ = self.messenger().reply_card_in_thread(&cfg, &topic.root_message_id, &card).await;
        }
    }

    /// A button of a topic's card that no other handler took (`handleInboundCardAction`): the web
    /// terminal one, or one this version does not know.
    pub(crate) async fn answer_topic_card_action(&self, action: &FeishuInboundCardAction) -> Value {
        let settings = self.auth_settings();
        if action.value_map.get("op").is_some_and(|op| op == "open_web_terminal") {
            return self.open_web_terminal(action, &settings).await;
        }
        if !settings.allow_inbound_control {
            return inline_response("warning", &l("Inbound prompt control is disabled in Fugue settings."), None);
        }
        if !auth::is_owner_card_action(action, &settings) {
            return inline_response("warning", &l("Only the paired Fugue owner can control this session."), None);
        }
        inline_response("info", &l("Please reply directly in this topic thread to send prompts."), None)
    }

    /// `handleOpenWebTerminal`: a link to the card's terminal, sent to the direct messages of
    /// whoever pressed the button. The owner's is writable (and reaches the other terminals); a
    /// collaborator's is read-only, and so is a guest's where the owner allows guests.
    async fn open_web_terminal(&self, action: &FeishuInboundCardAction, settings: &FeishuAuthSettings) -> Value {
        let Some((block_id, binding)) = self.card_source_block(action) else {
            return inline_response("warning", &l("Agent window is no longer open."), None);
        };
        let owner = auth::is_owner_card_action(action, settings);
        if !owner && !settings.allow_guest_read_only_web_terminal {
            let topic = self.own_topic_view(&block_id);
            let grants = self.grants.read().grants().to_vec();
            let granted = auth::matching_collaborator_grant(
                &grants,
                &action.operator_open_id,
                action.open_chat_id.as_deref(),
                topic.as_ref().map(|t| t as &dyn TopicBindingView),
                Utc::now(),
            );
            if granted.is_none() {
                return inline_response(
                    "warning",
                    &l("Only the session owner or granted collaborators (/grant @member) can open the web terminal."),
                    None,
                );
            }
        }
        let writable = owner && settings.allow_inbound_control;
        let workspace = writable && auth::is_verified_owner(&action.operator_open_id, settings);
        let link = match self.create_web_link(&block_id, writable, workspace, "http://127.0.0.1") {
            Ok(link) => link,
            Err(err) => {
                warn!(block = %block_id, error = %err, "no web terminal link for a Feishu card");
                return inline_response("error", &l("Live Web Terminal server is not ready."), None);
            }
        };
        let (agent, workspace_name, path) = self.topic_labels(&block_id);
        let card = super::cards::build_web_terminal_access_card_object(&agent, &workspace_name, &path, &link.url, writable, None);
        let cfg = self.get_config();
        let recipient = action.operator_open_id.trim();
        if !recipient.is_empty() {
            match self.messenger().post_card(&cfg, recipient, "open_id", &card).await {
                Ok(_) => {
                    let sent = if writable {
                        l("Sent one-time writable web terminal link to your Direct Message.")
                    } else {
                        l("Sent read-only web terminal link to your Direct Message.")
                    };
                    return inline_response("success", &sent, None);
                }
                Err(err) => warn!(error = %err, "could not send a web terminal link in a direct message"),
            }
        }
        // The thread's members all see its cards: only a read-only link goes there.
        let root = binding.map(|b| b.root_message_id).filter(|r| !r.is_empty());
        if let (Some(root), Ok(link)) = (root, self.create_web_link(&block_id, false, false, "http://127.0.0.1")) {
            let bot = self.runtime.read().bot_identity.bot_open_id.clone();
            let mention = auth::resolved_mention_open_id(Some(recipient), owner, settings, bot.as_deref());
            let card = super::cards::build_web_terminal_access_card_object(
                &agent,
                &workspace_name,
                &path,
                &link.url,
                false,
                mention.as_deref(),
            );
            if let Err(err) = self.messenger().reply_card_in_thread(&cfg, &root, &card).await {
                warn!(root, error = %err, "could not post a web terminal link in its topic");
            }
        }
        inline_response("info", &l("Posted live web terminal link in thread."), None)
    }

    /// The agent, workspace and path a topic's cards name.
    fn topic_labels(&self, block_id: &str) -> (String, String, String) {
        let Some(block) = self.bridge.get_block(block_id) else {
            return (String::new(), String::new(), String::new());
        };
        let agent = fugue_conversations::dual_track::detect_agent_name(&block.program_name, &block.title);
        let workspace = self
            .bridge
            .list_sessions()
            .into_iter()
            .find(|s| s.session_id == block.session_id)
            .map(|s| s.label)
            .unwrap_or_default();
        (agent, workspace, super::launcher::abbreviate_home(&block.cwd))
    }

    /// `/esc`: Escape into the agent, then (after it settles) the follow-up prompt, if any.
    async fn interrupt_topic(self: &Arc<Self>, msg: &FeishuInboundMessage, topic: &TopicBindingRef, follow_up: String) {
        let cfg = self.get_config();
        let follow_up = follow_up.trim().to_string();
        // A bare `/esc` interrupts at once, without the media of a quoted message; otherwise
        // the media are downloaded first, and nothing is interrupted when they all fail.
        let prompt = if follow_up.is_empty() && msg.image_keys.is_empty() && msg.file_attachments.is_empty() {
            String::new()
        } else {
            match self.topic_prompt_with_media(msg, &follow_up, Some(&topic.block_id)).await {
                Some(prompt) => prompt,
                None => return,
            }
        };
        if let Err(err) = fugue_conversations::interrupt::interrupt(Arc::clone(&self.bridge), &topic.block_id, b"\x1b") {
            self.reply_text(&cfg, &msg.message_id, &format!("发送失败: {err}"), true).await;
            return;
        }
        let _ = self.messenger().add_reaction(&cfg, &msg.message_id, "Typing").await;
        if prompt.is_empty() {
            return;
        }
        self.wait_for_interrupt_settle(&topic.block_id).await;
        if let Err(err) = self.type_prompt(&topic.block_id, &prompt).await {
            self.reply_text(&cfg, &msg.message_id, &format!("发送失败: {err}"), true).await;
            return;
        }
        self.note_prompt_delivered_to_topic(&topic.block_id, &prompt, Some(&msg.sender_open_id)).await;
    }

    /// The topic root a reply belongs to, when that topic's session has exited.
    pub(crate) fn exited_topic_root(&self, msg: &FeishuInboundMessage) -> Option<String> {
        let root = msg.root_id.as_deref().map(str::trim).filter(|r| !r.is_empty())?;
        self.topics.read().is_exited_root_message_id(root).then(|| root.to_string())
    }

    /// A reply in a topic whose session exited (`deliverOwnerMessage`'s exited branch): the
    /// owner, or anyone who mentions the bot, is told it can take no input any more.
    pub(crate) async fn answer_exited_topic(&self, msg: &FeishuInboundMessage, root: &str) {
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return;
        }
        let settings = self.auth_settings();
        let bot = self.bot_identity_for_auth();
        let has_content = !msg.text.trim().is_empty() || !msg.image_keys.is_empty() || !msg.file_attachments.is_empty();
        let addressed = msg.chat_type == "p2p" || auth::is_bot_mentioned(msg, &bot);
        if !has_content || !(auth::is_owner_message(msg, &settings) || addressed) {
            return;
        }
        let topic = TopicBindingRef { root_message_id: root.to_string(), ..Default::default() };
        let body = l("This agent terminal session has exited and can no longer receive input. Send a message in the main chat to start a new session.");
        self.reply_topic_notice(msg, &topic, &format!("⏹ {}", l("Session Exited")), &l("Exited"), "neutral", &body, true).await;
    }

    /// `waitForInterruptSettle`: at least 250 ms, then until the agent is no longer working
    /// (1.8 s at most).
    async fn wait_for_interrupt_settle(&self, block_id: &str) {
        let start = Instant::now();
        tokio::time::sleep(INTERRUPT_MIN_DELAY).await;
        while start.elapsed() < INTERRUPT_SETTLE_TIMEOUT {
            let Some(block) = self.bridge.get_block(block_id) else { return };
            if block.exited.is_some() {
                return;
            }
            let working = block
                .activity
                .as_ref()
                .is_some_and(|a| matches!(a.phase, fugue_protocol::Phase::Working));
            if !working {
                return;
            }
            tokio::time::sleep(INTERRUPT_POLL).await;
        }
    }

    // MARK: - feishu.grants.*

    pub fn grants_revision(&self) -> u64 {
        self.grants_revision.load(Ordering::Relaxed)
    }

    /// `feishu.grants.list|apply|revoke|import` for the app's Settings and its hand-over.
    pub fn handle_grants_rpc(&self, method: &str, params: &Value) -> Result<Value> {
        let now = Utc::now();
        let list = |store: &super::grants::FeishuGrantStore, revision: u64| {
            json!({ "grants": store.grants(), "revision": revision })
        };
        match method {
            "feishu.grants.list" => {
                let mut store = self.grants.write();
                if !store.prune_expired(now).is_empty() {
                    self.grants_revision.fetch_add(1, Ordering::Relaxed);
                }
                Ok(list(&store, self.grants_revision()))
            }
            "feishu.grants.apply" => {
                let removed_ids: Vec<String> = params
                    .get("removed_ids")
                    .cloned()
                    .map(serde_json::from_value)
                    .transpose()?
                    .unwrap_or_default();
                let added: Vec<FeishuCollaboratorGrant> = params
                    .get("added")
                    .cloned()
                    .map(serde_json::from_value)
                    .transpose()?
                    .unwrap_or_default();
                let mut store = self.grants.write();
                store.apply(&GrantChanges { removed_ids, added });
                let revision = self.grants_revision.fetch_add(1, Ordering::Relaxed) + 1;
                Ok(list(&store, revision))
            }
            "feishu.grants.revoke" => {
                let mut store = self.grants.write();
                let removed = if params.get("all").and_then(Value::as_bool) == Some(true) {
                    store.revoke_all()
                } else {
                    let id = params.get("id").and_then(Value::as_str).ok_or_else(|| anyhow!("id is required"))?;
                    usize::from(store.revoke(id))
                };
                let revision = if removed > 0 {
                    self.grants_revision.fetch_add(1, Ordering::Relaxed) + 1
                } else {
                    self.grants_revision()
                };
                let mut reply = list(&store, revision);
                reply["removed"] = json!(removed);
                Ok(reply)
            }
            "feishu.grants.import" => {
                let grants = params.get("grants").cloned().unwrap_or_else(|| json!([]));
                let pane_blocks: std::collections::HashMap<String, String> = params
                    .get("pane_blocks")
                    .cloned()
                    .map(serde_json::from_value)
                    .transpose()?
                    .unwrap_or_default();
                let mut store = self.grants.write();
                let outcome = store.import_app_grants(&grants, |pane| {
                    pane_blocks
                        .get(pane)
                        .or_else(|| pane_blocks.get(&pane.to_uppercase()))
                        .or_else(|| pane_blocks.get(&pane.to_lowercase()))
                        .cloned()
                });
                if outcome.imported {
                    self.grants_revision.fetch_add(1, Ordering::Relaxed);
                }
                let mut reply = list(&store, self.grants_revision());
                reply["imported"] = json!(outcome.imported);
                reply["count"] = json!(outcome.grants);
                Ok(reply)
            }
            other => Err(anyhow!("unknown method {other}")),
        }
    }
}

/// The `feishu.grants.*` methods.
pub fn handles(method: &str) -> bool {
    matches!(method, "feishu.grants.list" | "feishu.grants.apply" | "feishu.grants.revoke" | "feishu.grants.import")
}
