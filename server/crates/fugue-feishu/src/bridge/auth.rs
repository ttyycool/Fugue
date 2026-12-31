//! Who may do what over Feishu: a port of the pure parts of `FeishuBridgeAuthPolicy`
//! (`apps/macos/Sources/Terminal/FeishuBridgeAuthPolicy.swift`). L2 is the owner (everything), L1 a
//! collaborator holding a grant (replies in bound sessions, read-only web terminal), L0 everyone
//! else (a read-only web terminal link, when the owner allows guests).
//!
//! The app read the bridge's preferences; here the few it needs are `FeishuAuthSettings`. The
//! app's macOS alert asking whether a first sender may become the owner is left to the caller:
//! `FeishuAuthPolicy::auto_pair_if_needed` takes the question as an injected async callback
//! (`OwnerPairingConfirmation`), and no callback means no.
//!
//! Sessions are named by the server's block ids where the app used pane UUIDs; a topic binding
//! is seen through `TopicBindingView`.

use super::grants::{FeishuCollaboratorGrant, FeishuCollaboratorScope};
use crate::card20::sanitized_mention_open_id;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundEvent, FeishuInboundMessage, FeishuMessageMention};
use chrono::{DateTime, Utc};
use fugue_conversations::i18n::l;
use parking_lot::Mutex;
use std::collections::{BTreeMap, HashMap};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use tracing::{info, warn};

/// Where the bot's messages go (`FeishuReceiveIDType`; raw values are Feishu's).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum FeishuReceiveIdType {
    #[default]
    ChatId,
    OpenId,
}

impl FeishuReceiveIdType {
    pub fn raw(self) -> &'static str {
        match self {
            Self::ChatId => "chat_id",
            Self::OpenId => "open_id",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "chat_id" => Some(Self::ChatId),
            "open_id" => Some(Self::OpenId),
            _ => None,
        }
    }
}

/// The bridge preferences authorization reads (`FeishuBridgePreferences`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FeishuAuthSettings {
    /// `ownerOpenID`: the paired owner, `ou_…`.
    pub owner_open_id: String,
    /// `targetID`: the conversation the bot posts to (`oc_…` group or `ou_…` person); empty
    /// while the bot is unpaired.
    pub target_id: String,
    /// `receiveIDType`, as chosen; see `effective_receive_id_type`.
    pub receive_id_type: FeishuReceiveIdType,
    /// `allowInboundControl`: Feishu messages may drive terminals at all (checked by the caller).
    pub allow_inbound_control: bool,
    /// `allowGuestReadOnlyWebTerminal`: anyone may open a session's read-only web terminal.
    pub allow_guest_read_only_web_terminal: bool,
}

impl FeishuAuthSettings {
    pub fn trimmed_target_id(&self) -> &str {
        self.target_id.trim()
    }

    /// `effectiveReceiveIDType`: an `oc_` or `ou_` target says which it is.
    pub fn effective_receive_id_type(&self) -> FeishuReceiveIdType {
        let id = self.trimmed_target_id();
        if id.starts_with("oc_") {
            FeishuReceiveIdType::ChatId
        } else if id.starts_with("ou_") {
            FeishuReceiveIdType::OpenId
        } else {
            self.receive_id_type
        }
    }

    /// `trimmedOwnerOpenID`: the owner, or an `ou_` direct-message target.
    pub fn trimmed_owner_open_id(&self) -> &str {
        let explicit = self.owner_open_id.trim();
        if !explicit.is_empty() {
            return explicit;
        }
        let target = self.trimmed_target_id();
        if self.effective_receive_id_type() == FeishuReceiveIdType::OpenId && target.starts_with("ou_") {
            return target;
        }
        ""
    }
}

/// The bot's own identity, as Feishu reported it (`botOpenID` / `botDisplayName`). `None` and
/// `Some("")` differ where the app's checks did (`nonBotMentions`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BotIdentity {
    pub open_id: Option<String>,
    pub display_name: Option<String>,
}

impl BotIdentity {
    pub fn new(open_id: Option<&str>, display_name: Option<&str>) -> Self {
        Self { open_id: open_id.map(String::from), display_name: display_name.map(String::from) }
    }

    fn open_id_nonempty(&self) -> Option<&str> {
        self.open_id.as_deref().filter(|s| !s.is_empty())
    }

    fn display_name_nonempty(&self) -> Option<&str> {
        self.display_name.as_deref().filter(|s| !s.is_empty())
    }
}

/// What grant matching needs of a session's topic binding (`FeishuTopicBinding`).
pub trait TopicBindingView {
    /// The session's block id (the app compared pane UUIDs).
    fn block_id(&self) -> &str;
    /// The chat the session's topic lives in; empty when unknown.
    fn chat_id(&self) -> &str;
    /// The topic's root message id; empty for a session without a topic.
    fn root_message_id(&self) -> &str;
    /// `matchesMessageID`: the root, the streaming card, any root it had in other chats, or a
    /// card it posted before.
    fn matches_message_id(&self, message_id: &str) -> bool;
}

/// A plain `TopicBindingView` (tests, and callers without a richer binding).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TopicBindingRef {
    pub block_id: String,
    pub chat_id: String,
    pub root_message_id: String,
    /// Other message ids the binding answers to (the streaming card, older cards).
    pub other_message_ids: Vec<String>,
}

impl TopicBindingView for TopicBindingRef {
    fn block_id(&self) -> &str {
        &self.block_id
    }
    fn chat_id(&self) -> &str {
        &self.chat_id
    }
    fn root_message_id(&self) -> &str {
        &self.root_message_id
    }
    fn matches_message_id(&self, message_id: &str) -> bool {
        !message_id.is_empty()
            && (self.root_message_id == message_id || self.other_message_ids.iter().any(|m| m == message_id))
    }
}

// MARK: - Owner identity

/// `effectiveOwnerOpenID`: the owner, or with none recorded the direct-message target.
pub fn effective_owner_open_id(settings: &FeishuAuthSettings) -> String {
    let explicit = settings.trimmed_owner_open_id();
    if !explicit.is_empty() {
        return explicit.to_string();
    }
    if settings.effective_receive_id_type() == FeishuReceiveIdType::OpenId && !settings.trimmed_target_id().is_empty() {
        return settings.trimmed_target_id().to_string();
    }
    String::new()
}

/// `resolvedMentionOpenID`: whom a card @mentions: `preferred` when it is a well-formed `ou_`
/// id other than the bot, else (with `fallback_to_owner`) the owner, else nobody.
pub fn resolved_mention_open_id(
    preferred: Option<&str>,
    fallback_to_owner: bool,
    settings: &FeishuAuthSettings,
    bot_open_id: Option<&str>,
) -> Option<String> {
    if let Some(clean) = sanitized_mention_open_id(preferred) {
        if Some(clean.as_str()) != bot_open_id {
            return Some(clean);
        }
    }
    if fallback_to_owner {
        if let Some(owner) = sanitized_mention_open_id(Some(&effective_owner_open_id(settings))) {
            if Some(owner.as_str()) != bot_open_id {
                return Some(owner);
            }
        }
    }
    None
}

/// `isVerifiedOwner`: strictly the recorded owner (a workspace session can type into every
/// terminal, so only this identity may start one).
pub fn is_verified_owner(open_id: &str, settings: &FeishuAuthSettings) -> bool {
    let owner = effective_owner_open_id(settings);
    let owner = owner.trim();
    !owner.is_empty() && open_id == owner
}

/// `isOwnerMessage`: fail-closed L2 check. An empty sender is never the owner; with no owner
/// recorded, only the direct-message conversation chosen as the target counts as the owner's.
pub fn is_owner_message(msg: &FeishuInboundMessage, settings: &FeishuAuthSettings) -> bool {
    let sender = msg.sender_open_id.trim();
    if sender.is_empty() {
        warn!("Rejected inbound message with empty senderOpenID");
        return false;
    }
    let owner = effective_owner_open_id(settings);
    let owner = owner.trim();
    if !owner.is_empty() {
        return sender == owner;
    }
    let target = settings.trimmed_target_id();
    if msg.chat_type == "p2p" && !target.is_empty() && (msg.chat_id == target || sender == target) {
        return true;
    }
    warn!(chat_type = %msg.chat_type, "Rejected inbound message: ownerOpenID is empty for non-p2p target");
    false
}

/// `isOwnerCardAction`: fail-closed L2 check for a card button (an owner must be recorded).
pub fn is_owner_card_action(action: &FeishuInboundCardAction, settings: &FeishuAuthSettings) -> bool {
    let operator = action.operator_open_id.trim();
    if operator.is_empty() {
        warn!("Rejected card action with empty operatorOpenID");
        return false;
    }
    let owner = effective_owner_open_id(settings);
    let owner = owner.trim();
    if owner.is_empty() {
        warn!("Rejected card action: ownerOpenID is empty");
        return false;
    }
    operator == owner
}

// MARK: - Auto-pairing

/// How an unpaired bot pairs with the conversation an event came from (`PairingTransition`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingTransition {
    pub target_id: String,
    pub receive_id_type: FeishuReceiveIdType,
    pub owner_open_id: String,
    pub status_message: String,
}

/// What the user is asked before an event's sender becomes the bot's owner
/// (`FeishuOwnerPairingRequest`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OwnerPairingRequest {
    /// The `open_id` that would become the owner.
    pub open_id: String,
    /// A direct message to the bot (or a card with no chat), not a group conversation.
    pub is_direct_message: bool,
    /// The group's `chat_id`; empty for a direct message.
    pub chat_id: String,
    /// The first 200 characters of the message that asked; `None` for a card button.
    pub message_preview: Option<String>,
}

/// Asks whether `request.open_id` may become the bot's owner (the app's NSAlert); `true` allows.
pub type OwnerPairingConfirmation =
    Arc<dyn Fn(OwnerPairingRequest) -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

/// `evaluateAutoPairTransition`: how `event` would pair an unpaired bot, or `None`. Refuses an
/// empty sender and anyone but an owner already recorded; while waiting for a direct message
/// (`open_id` mode), group traffic never pairs.
pub fn evaluate_auto_pair_transition(event: &FeishuInboundEvent, settings: &FeishuAuthSettings) -> Option<PairingTransition> {
    if !settings.trimmed_target_id().is_empty() {
        return None;
    }
    let existing_owner = settings.trimmed_owner_open_id();
    let owner_for = |id: &str| if existing_owner.is_empty() { id.to_string() } else { existing_owner.to_string() };
    match event {
        FeishuInboundEvent::Message(msg) => {
            let sender = msg.sender_open_id.trim();
            if sender.is_empty() {
                warn!("Refused auto-pair for message with empty senderOpenID");
                return None;
            }
            if !(existing_owner.is_empty() || sender == existing_owner) {
                warn!("Refused auto-pair for message from non-owner sender");
                return None;
            }
            if msg.chat_type == "p2p" {
                return Some(PairingTransition {
                    target_id: sender.to_string(),
                    receive_id_type: FeishuReceiveIdType::OpenId,
                    owner_open_id: owner_for(sender),
                    status_message: l("Paired with your Feishu Direct Message automatically."),
                });
            }
            if settings.receive_id_type == FeishuReceiveIdType::ChatId && !msg.chat_id.is_empty() {
                return Some(PairingTransition {
                    target_id: msg.chat_id.clone(),
                    receive_id_type: FeishuReceiveIdType::ChatId,
                    owner_open_id: owner_for(sender),
                    status_message: l("Paired with your Feishu conversation automatically."),
                });
            }
            info!(chat_type = %msg.chat_type, "Ignored non-p2p message during DM auto-pairing");
            None
        }
        FeishuInboundEvent::CardAction(action) => {
            let operator = action.operator_open_id.trim();
            if operator.is_empty() {
                warn!("Refused auto-pair for card action with empty operatorOpenID");
                return None;
            }
            if !(existing_owner.is_empty() || operator == existing_owner) {
                warn!("Refused auto-pair for card action from non-owner operator");
                return None;
            }
            let chat = action.open_chat_id.as_deref().unwrap_or("");
            if settings.receive_id_type == FeishuReceiveIdType::ChatId && !chat.is_empty() {
                return Some(PairingTransition {
                    target_id: chat.to_string(),
                    receive_id_type: FeishuReceiveIdType::ChatId,
                    owner_open_id: owner_for(operator),
                    status_message: l("Paired with your Feishu conversation automatically."),
                });
            }
            Some(PairingTransition {
                target_id: operator.to_string(),
                receive_id_type: FeishuReceiveIdType::OpenId,
                owner_open_id: owner_for(operator),
                status_message: l("Paired with your Feishu Direct Message automatically."),
            })
        }
    }
}

/// `ownerPairingRequest(for:candidate:)`.
pub fn owner_pairing_request(event: &FeishuInboundEvent, candidate: &str) -> OwnerPairingRequest {
    match event {
        FeishuInboundEvent::Message(msg) => {
            let is_direct = msg.chat_type == "p2p";
            let text = msg.text.trim();
            OwnerPairingRequest {
                open_id: candidate.to_string(),
                is_direct_message: is_direct,
                chat_id: if is_direct { String::new() } else { msg.chat_id.clone() },
                message_preview: (!text.is_empty()).then(|| text.chars().take(200).collect()),
            }
        }
        FeishuInboundEvent::CardAction(action) => {
            let chat = action.open_chat_id.clone().unwrap_or_default();
            OwnerPairingRequest {
                open_id: candidate.to_string(),
                is_direct_message: chat.is_empty(),
                chat_id: chat,
                message_preview: None,
            }
        }
    }
}

/// An auto-pairing that was allowed, still to be applied to the settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoPairDecision {
    pub transition: PairingTransition,
    /// The pairing also makes the sender the owner (none was recorded).
    pub establishes_owner: bool,
}

impl AutoPairDecision {
    /// Applies the pairing to the settings as they are now, unless the bot was paired (or, when
    /// an owner is being established, given one) another way in the meantime. Returns the
    /// status message when it changed something.
    pub fn apply(&self, settings: &mut FeishuAuthSettings) -> Option<String> {
        if !settings.trimmed_target_id().is_empty() || (self.establishes_owner && !settings.trimmed_owner_open_id().is_empty()) {
            return None;
        }
        settings.target_id = self.transition.target_id.clone();
        settings.receive_id_type = self.transition.receive_id_type;
        if settings.owner_open_id.trim().is_empty() {
            settings.owner_open_id = self.transition.owner_open_id.clone();
        }
        Some(self.transition.status_message.clone())
    }
}

// MARK: - Collaborator grants

/// `matchingCollaboratorGrant`: the grant that lets `open_id` act in `chat_id` / `binding`, or
/// `None`. Grants past their expiry or out of messages never match (the app also pruned them
/// here; prune with `FeishuGrantStore::prune_expired`). A grant to the person beats one to `*`,
/// then a topic grant beats a chat grant beats a global one; among equals the first in the list.
///
/// A topic grant matches the session by block id (the app: pane id) or by its root message, and
/// only in the chat it was given in.
pub fn matching_collaborator_grant<'g>(
    grants: &'g [FeishuCollaboratorGrant],
    open_id: &str,
    chat_id: Option<&str>,
    binding: Option<&dyn TopicBindingView>,
    now: DateTime<Utc>,
) -> Option<&'g FeishuCollaboratorGrant> {
    let open_id = open_id.trim();
    if open_id.is_empty() {
        return None;
    }
    let chat_id = chat_id.map(str::trim).unwrap_or("");
    let candidates = grants.iter().filter(|grant| {
        if grant.is_expired(now) {
            return false;
        }
        if !(grant.grantee_open_id == "*" || grant.grantee_open_id == open_id) {
            return false;
        }
        match grant.scope {
            FeishuCollaboratorScope::Global => true,
            FeishuCollaboratorScope::Chat => {
                !grant.chat_id.is_empty()
                    && (grant.chat_id == chat_id || grant.chat_id == binding.map(|b| b.chat_id()).unwrap_or(""))
            }
            FeishuCollaboratorScope::Topic => {
                let Some(binding) = binding else { return false };
                // A session grant belongs to the chat it was given in: once the tab moves to
                // another group, that group's members do not inherit it.
                if !grant.chat_id.is_empty() && !chat_id.is_empty() && grant.chat_id != chat_id {
                    return false;
                }
                if grant.block_id.as_deref() == Some(binding.block_id()) {
                    return true;
                }
                matches!(grant.root_message_id.as_deref(), Some(root) if !root.is_empty() && binding.matches_message_id(root))
            }
        }
    });
    // `min` keeps the first of equal elements, as Swift's `min(by:)` does.
    candidates.min_by_key(|grant| (u8::from(grant.grantee_open_id != open_id), grant.scope.rank()))
}

/// `isAuthorizedInboundEvent`: the owner, or a collaborator whose grant reaches the session
/// (`binding`: the message's session; for a card, the session its button names). A card from
/// anyone else is refused, except `open_web_terminal`, which guests may use when allowed.
/// A message with no session is the owner's only.
pub fn is_authorized_inbound_event(
    event: &FeishuInboundEvent,
    settings: &FeishuAuthSettings,
    grants: &[FeishuCollaboratorGrant],
    binding: Option<&dyn TopicBindingView>,
    now: DateTime<Utc>,
) -> bool {
    match event {
        FeishuInboundEvent::Message(msg) => {
            if is_owner_message(msg, settings) {
                return true;
            }
            match binding {
                Some(binding) => {
                    matching_collaborator_grant(grants, &msg.sender_open_id, Some(&msg.chat_id), Some(binding), now).is_some()
                }
                None => false,
            }
        }
        FeishuInboundEvent::CardAction(action) => {
            if is_owner_card_action(action, settings) {
                return true;
            }
            if action.value_map.get("op").map(String::as_str).unwrap_or("") == "open_web_terminal" {
                let chat = action.open_chat_id.as_deref().unwrap_or("");
                if matching_collaborator_grant(grants, &action.operator_open_id, Some(chat), binding, now).is_some() {
                    return true;
                }
                return settings.allow_guest_read_only_web_terminal;
            }
            false
        }
    }
}

// MARK: - Mentions and message text

/// `caseInsensitiveCompare(_:) == .orderedSame`.
pub(crate) fn eq_ignoring_case(a: &str, b: &str) -> bool {
    a == b || a.to_lowercase() == b.to_lowercase()
}

/// `isBotMentioned`: the message @mentions this bot. With the bot's open id known, only that id
/// counts; with only its name, a mention by that name; with neither, any real mention.
pub fn is_bot_mentioned(msg: &FeishuInboundMessage, bot: &BotIdentity) -> bool {
    let mentions = &msg.mention_details;
    if mentions.is_empty() {
        return false;
    }
    if let Some(bot_open_id) = bot.open_id_nonempty() {
        return mentions.iter().any(|m| m.open_id == bot_open_id);
    }
    if let Some(name) = bot.display_name_nonempty() {
        if mentions.iter().any(|m| eq_ignoring_case(&m.name, name)) {
            return true;
        }
    }
    mentions.iter().any(|m| !m.open_id.is_empty() || m.key.starts_with("@_user_"))
}

/// `nonBotMentions`: the people a message @mentions, without this bot. With the bot's identity
/// unknown, a top-level group message naming several people drops a leading `Fugue` / `Bot`.
pub fn non_bot_mentions(msg: &FeishuInboundMessage, bot: &BotIdentity) -> Vec<FeishuMessageMention> {
    let is_thread_reply = is_thread_reply(msg);
    let mut filtered: Vec<FeishuMessageMention> = msg
        .mention_details
        .iter()
        .filter(|m| {
            if m.open_id.is_empty() {
                return false;
            }
            if let Some(id) = bot.open_id_nonempty() {
                if m.open_id == id {
                    return false;
                }
            }
            if let Some(name) = bot.display_name_nonempty() {
                if eq_ignoring_case(&m.name, name) {
                    return false;
                }
            }
            true
        })
        .cloned()
        .collect();
    if bot.open_id.is_none() && bot.display_name.is_none() && !is_thread_reply && msg.chat_type != "p2p" && filtered.len() > 1 {
        let first = &filtered[0].name;
        if eq_ignoring_case(first, "Fugue") || eq_ignoring_case(first, "Bot") {
            filtered.remove(0);
        }
    }
    filtered
}

fn is_thread_reply(msg: &FeishuInboundMessage) -> bool {
    !msg.root_id.as_deref().unwrap_or("").is_empty() || !msg.parent_id.as_deref().unwrap_or("").is_empty()
}

/// `sanitizeInboundMessageText`: the message's text, trimmed, without a leading `@BotName`
/// (and the `:`/`：` and spaces after it) when the message mentions the bot.
pub fn sanitize_inbound_message_text(msg: &FeishuInboundMessage, bot: &BotIdentity) -> String {
    let mut text = msg.text.trim().to_string();
    if text.is_empty() {
        return String::new();
    }
    if is_bot_mentioned(msg, bot) {
        if let Some(name) = bot.display_name.as_deref().map(str::trim).filter(|n| !n.is_empty()) {
            let prefix = format!("@{name}");
            if text.to_lowercase().starts_with(&prefix.to_lowercase()) {
                let after: String = text.chars().skip(prefix.chars().count()).collect();
                let separated = match after.chars().next() {
                    None => true,
                    Some(c) => c.is_whitespace() || c == ':' || c == '：',
                };
                if separated {
                    text = after.trim_start_matches(|c: char| c.is_whitespace() || c == ':' || c == '：').to_string();
                }
            }
        }
    }
    text.trim().to_string()
}

/// `shouldTriggerSessionLauncher`: a top-level message that opens the session launcher: any
/// direct message with something in it, or a group message that @mentions the bot.
/// `has_file_attachments` is the app's `!msg.fileAttachments.isEmpty` (the server's inbound
/// message does not carry file attachments).
pub fn should_trigger_session_launcher(msg: &FeishuInboundMessage, has_file_attachments: bool, bot: &BotIdentity) -> bool {
    if is_thread_reply(msg) {
        return false;
    }
    if msg.chat_type == "p2p" {
        return !msg.text.trim().is_empty()
            || !msg.mention_details.is_empty()
            || !msg.image_keys.is_empty()
            || has_file_attachments;
    }
    is_bot_mentioned(msg, bot)
}

// MARK: - The stateful part: dedupe caches and the owner question

/// A bounded least-recently-used set (the app's `LockedLRUCache<String, Bool>`).
#[derive(Debug)]
struct LruSet {
    capacity: usize,
    tick: u64,
    last_use: HashMap<String, u64>,
    by_use: BTreeMap<u64, String>,
}

impl LruSet {
    fn new(capacity: usize) -> Self {
        Self { capacity: capacity.max(1), tick: 0, last_use: HashMap::new(), by_use: BTreeMap::new() }
    }

    /// Whether `key` is in the set; a hit makes it the most recently used.
    fn contains_touch(&mut self, key: &str) -> bool {
        let Some(old) = self.last_use.get(key).copied() else { return false };
        self.by_use.remove(&old);
        self.tick += 1;
        self.by_use.insert(self.tick, key.to_string());
        self.last_use.insert(key.to_string(), self.tick);
        true
    }

    fn insert(&mut self, key: &str) {
        if self.contains_touch(key) {
            return;
        }
        if self.last_use.len() >= self.capacity {
            if let Some((_, evicted)) = self.by_use.pop_first() {
                self.last_use.remove(&evicted);
            }
        }
        self.tick += 1;
        self.by_use.insert(self.tick, key.to_string());
        self.last_use.insert(key.to_string(), self.tick);
    }

    fn clear(&mut self) {
        self.last_use.clear();
        self.by_use.clear();
    }
}

/// The policy's state: which events were seen, which unauthorized senders were told, and the
/// owner question (one at a time, never again for someone denied). Thread-safe; share it.
#[derive(Debug)]
pub struct FeishuAuthPolicy {
    seen_events: Mutex<LruSet>,
    notified_unauthorized: Mutex<LruSet>,
    denied_owner_candidates: Mutex<LruSet>,
    /// The candidate whose owner question is open; only one is asked at a time.
    pending_owner_candidate: Mutex<Option<String>>,
}

impl Default for FeishuAuthPolicy {
    fn default() -> Self {
        Self::new(256, 1024)
    }
}

/// Clears the open owner question when the asking ends, however it ends.
struct PendingCandidateGuard<'a>(&'a Mutex<Option<String>>);

impl Drop for PendingCandidateGuard<'_> {
    fn drop(&mut self) {
        *self.0.lock() = None;
    }
}

impl FeishuAuthPolicy {
    pub fn new(max_seen_events: usize, max_unauthorized_users: usize) -> Self {
        Self {
            seen_events: Mutex::new(LruSet::new(max_seen_events)),
            notified_unauthorized: Mutex::new(LruSet::new(max_unauthorized_users)),
            denied_owner_candidates: Mutex::new(LruSet::new(max_unauthorized_users)),
            pending_owner_candidate: Mutex::new(None),
        }
    }

    /// `recordEventIDIfNew`: false for an event id seen recently (Feishu redelivers); an empty
    /// id is always new.
    pub fn record_event_id_if_new(&self, event_id: &str) -> bool {
        if event_id.is_empty() {
            return true;
        }
        let mut seen = self.seen_events.lock();
        if seen.contains_touch(event_id) {
            return false;
        }
        seen.insert(event_id);
        true
    }

    /// `shouldNotifyUnauthorizedUser`: true the first time a sender is refused in a topic, so
    /// they hear it once.
    pub fn should_notify_unauthorized_user(&self, root_message_id: &str, sender_open_id: &str) -> bool {
        if root_message_id.is_empty() || sender_open_id.is_empty() {
            return false;
        }
        let key = format!("{root_message_id}|{sender_open_id}");
        let mut notified = self.notified_unauthorized.lock();
        if notified.contains_touch(&key) {
            return false;
        }
        notified.insert(&key);
        true
    }

    /// `resetCaches` (on disconnect / bot switch).
    pub fn reset_caches(&self) {
        self.seen_events.lock().clear();
        self.notified_unauthorized.lock().clear();
        self.denied_owner_candidates.lock().clear();
    }

    /// `isOwnerPairingAllowed`: asks `confirm` whether `request.open_id` may become the owner.
    /// No way to ask means no; someone denied before is not asked again; while one question is
    /// open, others are refused.
    pub async fn is_owner_pairing_allowed(&self, request: &OwnerPairingRequest, confirm: Option<&OwnerPairingConfirmation>) -> bool {
        let Some(confirm) = confirm else {
            warn!("Refused owner pairing: no way to confirm it");
            return false;
        };
        if self.denied_owner_candidates.lock().contains_touch(&request.open_id) {
            warn!("Refused owner pairing: this sender was already denied");
            return false;
        }
        {
            let mut pending = self.pending_owner_candidate.lock();
            if pending.is_some() {
                info!("Ignored owner pairing request while another is awaiting confirmation");
                return false;
            }
            *pending = Some(request.open_id.clone());
        }
        let _guard = PendingCandidateGuard(&self.pending_owner_candidate);
        let allowed = confirm(request.clone()).await;
        if !allowed {
            self.denied_owner_candidates.lock().insert(&request.open_id);
            info!("Owner pairing was denied");
        }
        allowed
    }

    /// The decision half of `applyAutoPairIfNeeded`: how `event` pairs the unpaired bot, after
    /// asking `confirm` when it would make the sender the owner. Apply the result with
    /// `AutoPairDecision::apply` to the settings as they are then (the question may have been
    /// open for a while).
    pub async fn auto_pair_if_needed(
        &self,
        event: &FeishuInboundEvent,
        settings: &FeishuAuthSettings,
        confirm: Option<&OwnerPairingConfirmation>,
    ) -> Option<AutoPairDecision> {
        let transition = evaluate_auto_pair_transition(event, settings)?;
        let establishes_owner = settings.trimmed_owner_open_id().is_empty();
        if establishes_owner {
            let request = owner_pairing_request(event, &transition.owner_open_id);
            if !self.is_owner_pairing_allowed(&request, confirm).await {
                return None;
            }
        }
        Some(AutoPairDecision { transition, establishes_owner })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::grants::NewGrant;
    use chrono::TimeZone;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn now() -> DateTime<Utc> {
        Utc.timestamp_opt(1_800_000_000, 0).unwrap()
    }

    fn msg(chat_id: &str, chat_type: &str, sender: &str, text: &str) -> FeishuInboundMessage {
        FeishuInboundMessage {
            event_id: format!("evt_{sender}_{text}"),
            message_id: "om_1".into(),
            chat_id: chat_id.into(),
            chat_type: chat_type.into(),
            sender_open_id: sender.into(),
            sender_type: "user".into(),
            message_type: "text".into(),
            text: text.into(),
            ..Default::default()
        }
    }

    fn reply_in(mut m: FeishuInboundMessage, root: &str) -> FeishuInboundMessage {
        m.root_id = Some(root.into());
        m.parent_id = Some(root.into());
        m
    }

    fn with_mentions(mut m: FeishuInboundMessage, mentions: &[(&str, &str, &str)]) -> FeishuInboundMessage {
        m.mention_details = mentions
            .iter()
            .map(|(key, id, name)| FeishuMessageMention { key: key.to_string(), open_id: id.to_string(), name: name.to_string() })
            .collect();
        m.mentions = m.mention_details.iter().filter(|x| !x.open_id.is_empty()).map(|x| x.open_id.clone()).collect();
        m
    }

    fn card(chat: &str, operator: &str, op: &str) -> FeishuInboundCardAction {
        FeishuInboundCardAction {
            event_id: format!("evt_card_{operator}_{op}"),
            operator_open_id: operator.into(),
            open_message_id: "om_root".into(),
            open_chat_id: Some(chat.into()),
            value_map: [("op".to_string(), op.to_string())].into_iter().collect(),
            ..Default::default()
        }
    }

    fn settings(target: &str, kind: FeishuReceiveIdType, owner: &str) -> FeishuAuthSettings {
        FeishuAuthSettings {
            owner_open_id: owner.into(),
            target_id: target.into(),
            receive_id_type: kind,
            allow_inbound_control: true,
            allow_guest_read_only_web_terminal: false,
        }
    }

    fn binding(block: &str, chat: &str, root: &str) -> TopicBindingRef {
        TopicBindingRef { block_id: block.into(), chat_id: chat.into(), root_message_id: root.into(), other_message_ids: vec![] }
    }

    fn fugue() -> BotIdentity {
        BotIdentity::new(Some("ou_fugue_bot"), Some("Fugue"))
    }

    // FeishuBridgeHardeningTests.testFeishuBridgeAuthPolicyLRUDedupAndFailClosedPairing
    #[test]
    fn dedupe_caches_are_bounded_lru_and_auto_pairing_fails_closed() {
        let policy = FeishuAuthPolicy::new(2, 2);
        assert!(policy.record_event_id_if_new("e1"));
        assert!(!policy.record_event_id_if_new("e1"));
        assert!(policy.record_event_id_if_new("e2"));
        assert!(policy.record_event_id_if_new("e3"), "evicts e1");
        assert!(policy.record_event_id_if_new("e1"), "an evicted id is accepted again");
        assert!(policy.record_event_id_if_new(""), "an empty id is always new");
        assert!(policy.record_event_id_if_new(""));

        assert!(policy.should_notify_unauthorized_user("om_1", "ou_a"));
        assert!(!policy.should_notify_unauthorized_user("om_1", "ou_a"));
        assert!(!policy.should_notify_unauthorized_user("", "ou_a"));
        assert!(!policy.should_notify_unauthorized_user("om_1", ""));
        policy.reset_caches();
        assert!(policy.should_notify_unauthorized_user("om_1", "ou_a"));

        let unpaired = settings("", FeishuReceiveIdType::OpenId, "");
        let empty_sender = FeishuInboundEvent::Message(msg("oc_1", "p2p", "", "hi"));
        assert_eq!(evaluate_auto_pair_transition(&empty_sender, &unpaired), None);
        let dm = FeishuInboundEvent::Message(msg("oc_dm", "p2p", "ou_owner_1", "hi"));
        let transition = evaluate_auto_pair_transition(&dm, &unpaired).unwrap();
        assert_eq!(transition.target_id, "ou_owner_1");
        assert_eq!(transition.receive_id_type, FeishuReceiveIdType::OpenId);
        assert_eq!(transition.owner_open_id, "ou_owner_1");
        assert_eq!(transition.status_message, l("Paired with your Feishu Direct Message automatically."));

        let owner_pinned = settings("", FeishuReceiveIdType::OpenId, "ou_real_owner");
        assert_eq!(evaluate_auto_pair_transition(&dm, &owner_pinned), None, "a pinned owner blocks anyone else");
        // A paired bot never re-pairs.
        assert_eq!(evaluate_auto_pair_transition(&dm, &settings("ou_owner_1", FeishuReceiveIdType::OpenId, "")), None);
    }

    #[test]
    fn the_lru_keeps_recently_seen_ids() {
        let policy = FeishuAuthPolicy::new(2, 2);
        assert!(policy.record_event_id_if_new("e1"));
        assert!(policy.record_event_id_if_new("e2"));
        assert!(!policy.record_event_id_if_new("e1"), "touches e1");
        assert!(policy.record_event_id_if_new("e3"), "evicts e2, the least recently seen");
        assert!(!policy.record_event_id_if_new("e1"));
        assert!(policy.record_event_id_if_new("e2"));
    }

    // FeishuBridgeHardeningTests.testFailClosedOwnerAuthRejectsUnpairedGroupAndEmptySendersWhilePreservingP2P
    #[test]
    fn owner_checks_fail_closed_for_unowned_groups_and_empty_senders() {
        let unowned_group = settings("oc_shared_group", FeishuReceiveIdType::ChatId, "");
        let stranger = reply_in(msg("oc_shared_group", "group", "ou_stranger", "rm -rf /"), "om_root");
        assert!(!is_owner_message(&stranger, &unowned_group), "an unowned group fails closed");
        assert!(!is_owner_card_action(&card("oc_shared_group", "ou_stranger", "launcher_submit"), &unowned_group));

        let owned = settings("oc_shared_group", FeishuReceiveIdType::ChatId, "ou_real_owner");
        assert!(!is_owner_message(&msg("oc_shared_group", "group", "   ", "x"), &owned));
        assert!(!is_owner_card_action(&card("oc_shared_group", "", "launcher_submit"), &owned));
        assert!(is_owner_message(&msg("oc_shared_group", "group", " ou_real_owner ", "x"), &owned));
        assert!(is_owner_card_action(&card("oc_shared_group", "ou_real_owner", "x"), &owned));

        // An unpaired bot with an owner refuses a non-owner pairing it into their group.
        let unpaired = settings("", FeishuReceiveIdType::ChatId, "ou_real_owner");
        let hijack = FeishuInboundEvent::Message(msg("oc_evil_group", "group", "ou_attacker", "hello"));
        assert_eq!(evaluate_auto_pair_transition(&hijack, &unpaired), None);

        // A direct-message target with no owner recorded is the owner's conversation.
        let dm_target = settings("ou_dm_user", FeishuReceiveIdType::OpenId, "");
        assert!(is_owner_message(&msg("oc_p2p_1", "p2p", "ou_dm_user", "hello"), &dm_target));
        assert_eq!(effective_owner_open_id(&dm_target), "ou_dm_user");
        // …and a chosen p2p chat with no owner is too, from whoever writes there.
        let p2p_chat = settings("oc_p2p_1", FeishuReceiveIdType::ChatId, "");
        assert!(is_owner_message(&msg("oc_p2p_1", "p2p", "ou_someone", "hello"), &p2p_chat));
        assert!(!is_owner_message(&msg("oc_p2p_2", "p2p", "ou_someone", "hello"), &p2p_chat));
    }

    // WebTerminalNavigationTests.testOnlyTheRecordedOwnerIdentityMayStartAWorkspaceSession
    #[test]
    fn only_the_recorded_owner_is_verified() {
        let mut s = settings("", FeishuReceiveIdType::OpenId, "");
        assert!(!is_verified_owner("", &s), "an unpaired bridge has no owner to verify");
        assert!(!is_verified_owner("ou_someone", &s));
        s.owner_open_id = "ou_owner".into();
        assert!(is_verified_owner("ou_owner", &s));
        assert!(!is_verified_owner("ou_someone", &s));
        assert!(!is_verified_owner("", &s), "a card action without an operator is not the owner");
    }

    #[test]
    fn effective_owner_and_receive_type_follow_the_target_prefix() {
        let s = settings(" ou_x ", FeishuReceiveIdType::ChatId, "");
        assert_eq!(s.effective_receive_id_type(), FeishuReceiveIdType::OpenId);
        assert_eq!(s.trimmed_owner_open_id(), "ou_x");
        assert_eq!(effective_owner_open_id(&s), "ou_x");
        let s = settings("custom", FeishuReceiveIdType::OpenId, "");
        assert_eq!(s.trimmed_owner_open_id(), "");
        assert_eq!(effective_owner_open_id(&s), "custom", "an open_id target counts even without the ou_ prefix");
        let s = settings("oc_x", FeishuReceiveIdType::OpenId, "");
        assert_eq!(effective_owner_open_id(&s), "");
        assert_eq!(FeishuReceiveIdType::parse("open_id"), Some(FeishuReceiveIdType::OpenId));
        assert_eq!(FeishuReceiveIdType::ChatId.raw(), "chat_id");
    }

    #[test]
    fn mentions_resolve_to_the_sender_or_the_owner_never_the_bot() {
        let s = settings("", FeishuReceiveIdType::OpenId, "ou_owner");
        assert_eq!(resolved_mention_open_id(Some(" ou_sender "), true, &s, Some("ou_bot")).as_deref(), Some("ou_sender"));
        assert_eq!(resolved_mention_open_id(Some("ou_bot"), true, &s, Some("ou_bot")).as_deref(), Some("ou_owner"));
        assert_eq!(resolved_mention_open_id(Some("oc_chat"), true, &s, None).as_deref(), Some("ou_owner"));
        assert_eq!(resolved_mention_open_id(Some("bad id!"), false, &s, None), None);
        assert_eq!(resolved_mention_open_id(None, true, &s, Some("ou_owner")), None);
        assert_eq!(resolved_mention_open_id(None, true, &settings("", FeishuReceiveIdType::OpenId, ""), None), None);
    }

    fn confirmation(answer: bool, asked: Arc<Mutex<Vec<OwnerPairingRequest>>>) -> OwnerPairingConfirmation {
        Arc::new(move |request| {
            asked.lock().push(request);
            Box::pin(async move { answer })
        })
    }

    // FeishuBridgeHardeningTests.testOwnerPairingFromAnInboundMessageNeedsConfirmationOnTheMac
    #[tokio::test]
    async fn owner_pairing_needs_confirmation_and_a_denied_sender_is_not_asked_again() {
        let unpaired = settings("", FeishuReceiveIdType::OpenId, "");
        let dm = |sender: &str, text: &str| FeishuInboundEvent::Message(msg(&format!("oc_p2p_{sender}"), "p2p", sender, text));

        // 1. No way to ask means no.
        let policy = FeishuAuthPolicy::default();
        assert_eq!(policy.auto_pair_if_needed(&dm("ou_stranger", "hi"), &unpaired, None).await, None);
        assert!(!is_owner_message(&msg("oc_p2p_ou_stranger", "p2p", "ou_stranger", "hi"), &unpaired));

        // 2. Deny: asked once, with the message on show; the same sender is not asked again.
        let policy = FeishuAuthPolicy::default();
        let asked = Arc::new(Mutex::new(Vec::new()));
        let deny = confirmation(false, Arc::clone(&asked));
        assert_eq!(policy.auto_pair_if_needed(&dm("ou_stranger", "  hello\nthere  "), &unpaired, Some(&deny)).await, None);
        assert_eq!(
            *asked.lock(),
            vec![OwnerPairingRequest {
                open_id: "ou_stranger".into(),
                is_direct_message: true,
                chat_id: String::new(),
                message_preview: Some("hello\nthere".into()),
            }]
        );
        assert_eq!(policy.auto_pair_if_needed(&dm("ou_stranger", "/new"), &unpaired, Some(&deny)).await, None);
        assert_eq!(asked.lock().len(), 1, "a denied sender cannot bring the question back");
        policy.auto_pair_if_needed(&dm("ou_other", "hi"), &unpaired, Some(&deny)).await;
        assert_eq!(asked.lock().iter().map(|r| r.open_id.as_str()).collect::<Vec<_>>(), ["ou_stranger", "ou_other"]);
        let stranger_card = FeishuInboundCardAction { open_chat_id: Some(String::new()), ..card("", "ou_stranger", "launcher_submit") };
        assert!(!is_owner_card_action(&stranger_card, &unpaired));

        // 3. Allow: the sender becomes owner and target.
        let policy = FeishuAuthPolicy::default();
        let allow = confirmation(true, Arc::new(Mutex::new(Vec::new())));
        let decision = policy.auto_pair_if_needed(&dm("ou_me", "hi"), &unpaired, Some(&allow)).await.unwrap();
        assert!(decision.establishes_owner);
        let mut live = unpaired.clone();
        assert_eq!(decision.apply(&mut live), Some(l("Paired with your Feishu Direct Message automatically.")));
        assert_eq!(live.trimmed_owner_open_id(), "ou_me");
        assert_eq!(live.trimmed_target_id(), "ou_me");
        assert_eq!(live.effective_receive_id_type(), FeishuReceiveIdType::OpenId);
        assert!(is_verified_owner("ou_me", &live));
        assert_eq!(policy.auto_pair_if_needed(&dm("ou_stranger", "hi"), &live, Some(&allow)).await, None, "paired now");

        // 4. An answer that arrives after the bot was paired another way changes nothing.
        let mut paired_meanwhile = unpaired.clone();
        paired_meanwhile.target_id = "ou_set_in_settings".into();
        assert_eq!(decision.apply(&mut paired_meanwhile), None);
        assert_eq!(paired_meanwhile.trimmed_owner_open_id(), "ou_set_in_settings");
        let mut owner_set_meanwhile = unpaired.clone();
        owner_set_meanwhile.owner_open_id = "ou_pinned".into();
        assert_eq!(decision.apply(&mut owner_set_meanwhile), None);

        // 5. An owner pinned beforehand is never put to a vote.
        let policy = FeishuAuthPolicy::default();
        let calls = Arc::new(AtomicUsize::new(0));
        let never: OwnerPairingConfirmation = {
            let calls = Arc::clone(&calls);
            Arc::new(move |_| {
                calls.fetch_add(1, Ordering::SeqCst);
                Box::pin(async { true })
            })
        };
        let pinned = settings("", FeishuReceiveIdType::OpenId, "ou_registered_owner");
        assert_eq!(policy.auto_pair_if_needed(&dm("ou_stranger", "hi"), &pinned, Some(&never)).await, None);
        let decision = policy.auto_pair_if_needed(&dm("ou_registered_owner", "hi"), &pinned, Some(&never)).await.unwrap();
        assert!(!decision.establishes_owner);
        let mut live = pinned.clone();
        assert!(decision.apply(&mut live).is_some());
        assert_eq!(live.trimmed_target_id(), "ou_registered_owner");
        assert_eq!(live.trimmed_owner_open_id(), "ou_registered_owner");
        assert_eq!(calls.load(Ordering::SeqCst), 0);
    }

    // FeishuBridgeHardeningTests.testOwnerPairingFromAnInboundMessageNeedsConfirmationOnTheMac, part 4
    #[tokio::test]
    async fn only_one_owner_question_is_open_at_a_time() {
        let policy = Arc::new(FeishuAuthPolicy::default());
        let unpaired = settings("", FeishuReceiveIdType::OpenId, "");
        let asked = Arc::new(Mutex::new(Vec::<String>::new()));
        let (release_tx, release_rx) = tokio::sync::oneshot::channel::<bool>();
        let release_rx = Arc::new(Mutex::new(Some(release_rx)));
        let slow: OwnerPairingConfirmation = {
            let asked = Arc::clone(&asked);
            Arc::new(move |request: OwnerPairingRequest| {
                asked.lock().push(request.open_id);
                let rx = release_rx.lock().take();
                Box::pin(async move {
                    match rx {
                        Some(rx) => rx.await.unwrap_or(false),
                        None => true,
                    }
                })
            })
        };
        let first_event = FeishuInboundEvent::Message(msg("oc_p2p_1", "p2p", "ou_first", "hi"));
        let pending = {
            let policy = Arc::clone(&policy);
            let slow = Arc::clone(&slow);
            let unpaired = unpaired.clone();
            tokio::spawn(async move { policy.auto_pair_if_needed(&first_event, &unpaired, Some(&slow)).await })
        };
        while asked.lock().is_empty() {
            tokio::task::yield_now().await;
        }
        let second = FeishuInboundEvent::Message(msg("oc_p2p_2", "p2p", "ou_second", "hi"));
        assert_eq!(policy.auto_pair_if_needed(&second, &unpaired, Some(&slow)).await, None);
        assert_eq!(*asked.lock(), ["ou_first"], "a second sender does not stack another question");
        release_tx.send(true).unwrap();
        let decision = pending.await.unwrap().unwrap();
        assert_eq!(decision.transition.owner_open_id, "ou_first");
        // The question is closed now: the next one is asked.
        assert!(policy.auto_pair_if_needed(&second, &unpaired, Some(&slow)).await.is_some());
    }

    // FeishuBridgeSyncTests.testThreeTierPermissionModelGrantQuotaExpiryAndRevoke (pairing and authorization)
    #[tokio::test]
    async fn group_pairing_locks_the_owner_and_guests_collaborators_and_owner_get_their_levels() {
        let unpaired = settings("", FeishuReceiveIdType::ChatId, "");
        let pairing = FeishuInboundEvent::Message(with_mentions(
            msg("oc_group_perm", "group", "ou_owner_locked", "hi"),
            &[("@_user_1", "ou_fugue_bot", "Fugue")],
        ));
        let asked = Arc::new(Mutex::new(Vec::new()));
        let allow = confirmation(true, Arc::clone(&asked));
        let policy = FeishuAuthPolicy::default();
        let decision = policy.auto_pair_if_needed(&pairing, &unpaired, Some(&allow)).await.unwrap();
        let mut s = unpaired.clone();
        assert_eq!(decision.apply(&mut s), Some(l("Paired with your Feishu conversation automatically.")));
        assert_eq!(s.trimmed_target_id(), "oc_group_perm");
        assert_eq!(s.trimmed_owner_open_id(), "ou_owner_locked", "group auto-pair locks the owner");
        let request = asked.lock()[0].clone();
        assert_eq!((request.open_id.as_str(), request.is_direct_message, request.chat_id.as_str()), ("ou_owner_locked", false, "oc_group_perm"));

        let b = binding("block:p1", "oc_group_perm", "om_root");
        let grants: Vec<FeishuCollaboratorGrant> = vec![];
        let authorized = |event: &FeishuInboundEvent, s: &FeishuAuthSettings, grants: &[FeishuCollaboratorGrant]| {
            is_authorized_inbound_event(event, s, grants, Some(&b), now())
        };

        // L0: no replies in the topic, no session launcher, no web terminal unless guests may.
        let alice_reply = FeishuInboundEvent::Message(reply_in(msg("oc_group_perm", "group", "ou_alice", "unauthorized prompt"), "om_root"));
        assert!(!authorized(&alice_reply, &s, &grants));
        let guest_web = FeishuInboundEvent::CardAction(card("oc_group_perm", "ou_bob_guest", "open_web_terminal"));
        assert!(!authorized(&guest_web, &s, &grants));
        let mut guests_allowed = s.clone();
        guests_allowed.allow_guest_read_only_web_terminal = true;
        assert!(authorized(&guest_web, &guests_allowed, &grants));
        let guest_relay = FeishuInboundEvent::CardAction(card("oc_group_perm", "ou_bob_guest", "open_relay_launcher"));
        assert!(!authorized(&guest_relay, &guests_allowed, &grants), "guests get the web terminal only");

        // L1: replies in the topic and the web terminal, nothing else.
        let grants = vec![NewGrant::new("ou_alice", "Alice", FeishuCollaboratorScope::Topic)
            .chat("oc_group_perm")
            .root_message("om_root")
            .block("block:p1")
            .remaining(2)
            .build()];
        assert!(authorized(&alice_reply, &s, &grants));
        assert!(authorized(&FeishuInboundEvent::CardAction(card("oc_group_perm", "ou_alice", "open_web_terminal")), &s, &grants));
        assert!(!authorized(&FeishuInboundEvent::CardAction(card("oc_group_perm", "ou_alice", "open_relay_launcher")), &s, &grants));
        // A message with no session is the owner's only.
        assert!(!is_authorized_inbound_event(&alice_reply, &s, &grants, None, now()));

        // L2: everything.
        let owner_card = FeishuInboundEvent::CardAction(card("oc_group_perm", "ou_owner_locked", "open_relay_launcher"));
        assert!(authorized(&owner_card, &s, &grants));
    }

    // FeishuBridgeTests.testZeroConfigAutoPairingIdentityAndDisconnect (pairing part)
    #[tokio::test]
    async fn a_first_direct_message_pairs_the_bot_once_allowed() {
        let unpaired = settings("", FeishuReceiveIdType::OpenId, "");
        let asked = Arc::new(Mutex::new(Vec::new()));
        let allow = confirmation(true, Arc::clone(&asked));
        let event = FeishuInboundEvent::Message(msg("oc_p2p_chat_9", "p2p", "ou_human_owner_9", "你好"));
        let decision = FeishuAuthPolicy::default().auto_pair_if_needed(&event, &unpaired, Some(&allow)).await.unwrap();
        assert_eq!(
            *asked.lock(),
            vec![OwnerPairingRequest {
                open_id: "ou_human_owner_9".into(),
                is_direct_message: true,
                chat_id: String::new(),
                message_preview: Some("你好".into()),
            }]
        );
        let mut s = unpaired;
        decision.apply(&mut s);
        assert_eq!(s.trimmed_target_id(), "ou_human_owner_9");
        assert_eq!(s.effective_receive_id_type(), FeishuReceiveIdType::OpenId);
    }

    #[test]
    fn card_buttons_pair_with_their_chat_or_the_operator() {
        let chat_mode = settings("", FeishuReceiveIdType::ChatId, "");
        let in_group = FeishuInboundEvent::CardAction(card("oc_team", "ou_me", "x"));
        let t = evaluate_auto_pair_transition(&in_group, &chat_mode).unwrap();
        assert_eq!((t.target_id.as_str(), t.receive_id_type), ("oc_team", FeishuReceiveIdType::ChatId));
        assert_eq!(
            owner_pairing_request(&in_group, "ou_me"),
            OwnerPairingRequest { open_id: "ou_me".into(), is_direct_message: false, chat_id: "oc_team".into(), message_preview: None }
        );
        let dm_mode = settings("", FeishuReceiveIdType::OpenId, "");
        let t = evaluate_auto_pair_transition(&in_group, &dm_mode).unwrap();
        assert_eq!((t.target_id.as_str(), t.receive_id_type), ("ou_me", FeishuReceiveIdType::OpenId));
        let no_operator = FeishuInboundEvent::CardAction(card("oc_team", " ", "x"));
        assert_eq!(evaluate_auto_pair_transition(&no_operator, &chat_mode), None);
        // Group messages never pair a bot waiting for a direct message.
        let group_msg = FeishuInboundEvent::Message(msg("oc_team", "group", "ou_me", "hi"));
        assert_eq!(evaluate_auto_pair_transition(&group_msg, &dm_mode), None);
        // The preview is the first 200 characters.
        let long = FeishuInboundEvent::Message(msg("oc_team", "group", "ou_me", &"字".repeat(250)));
        let preview = owner_pairing_request(&long, "ou_me").message_preview.unwrap();
        assert_eq!(preview.chars().count(), 200);
        assert_eq!(owner_pairing_request(&FeishuInboundEvent::Message(msg("oc", "p2p", "ou", "  ")), "ou").message_preview, None);
    }

    // FeishuBridgeFlatGroupTests.testSessionGrantsDoNotFollowATabIntoAnotherGroup
    #[test]
    fn session_grants_do_not_follow_a_tab_into_another_group() {
        let b = binding("block:x", "oc_b", "om_b_root");
        let grants = vec![NewGrant::new("*", "Group A", FeishuCollaboratorScope::Topic).chat("oc_a").block("block:x").build()];
        assert!(matching_collaborator_grant(&grants, "ou_member", Some("oc_a"), Some(&b), now()).is_some());
        assert!(matching_collaborator_grant(&grants, "ou_member", Some("oc_b"), Some(&b), now()).is_none());
    }

    // FeishuBridgeFlatGroupTests.testGroupMembersReachTheTabOnlyWithAGrant and
    // FeishuServerInboundForwardingTests.testOnlyGrantedMembersReachABoundGroupsTab (authorization part)
    #[test]
    fn group_members_reach_a_bound_tab_only_with_a_grant() {
        let s = settings("ou_owner", FeishuReceiveIdType::OpenId, "ou_owner");
        let grants = vec![NewGrant::new("ou_member", "Member", FeishuCollaboratorScope::Chat).chat("oc_team").build()];
        let flat = binding("block:tab", "oc_team", "");
        let member = FeishuInboundEvent::Message(msg("oc_team", "group", "ou_member", "please rerun"));
        let stranger = FeishuInboundEvent::Message(msg("oc_team", "group", "ou_stranger", "rm -rf /"));
        assert!(is_authorized_inbound_event(&member, &s, &grants, Some(&flat), now()));
        assert!(!is_authorized_inbound_event(&stranger, &s, &grants, Some(&flat), now()));
        // A chat grant also matches through the binding's chat (a card with no chat).
        assert!(matching_collaborator_grant(&grants, "ou_member", None, Some(&flat), now()).is_some());
    }

    #[test]
    fn the_most_specific_grant_wins_and_expired_ones_never_match() {
        let b = TopicBindingRef {
            block_id: "block:1".into(),
            chat_id: "oc_team".into(),
            root_message_id: "om_root".into(),
            other_message_ids: vec!["om_stream".into()],
        };
        let wildcard_topic = NewGrant::new("*", "", FeishuCollaboratorScope::Topic).chat("oc_team").block("block:1").build();
        let alice_global = NewGrant::new("ou_alice", "", FeishuCollaboratorScope::Global).build();
        let alice_chat = NewGrant::new("ou_alice", "", FeishuCollaboratorScope::Chat).chat("oc_team").build();
        let alice_topic_by_root = NewGrant::new("ou_alice", "", FeishuCollaboratorScope::Topic).chat("oc_team").root_message("om_stream").build();
        let expired = NewGrant::new("ou_alice", "", FeishuCollaboratorScope::Topic).block("block:1").expires(now()).build();
        let found = |grants: &[FeishuCollaboratorGrant]| {
            matching_collaborator_grant(grants, " ou_alice ", Some("oc_team"), Some(&b), now()).map(|g| g.id.clone())
        };
        let mut grants = vec![expired.clone(), wildcard_topic.clone(), alice_global.clone()];
        assert_eq!(found(&grants), Some(alice_global.id.clone()), "a grant to the person beats one to everyone");
        grants.push(alice_chat.clone());
        assert_eq!(found(&grants), Some(alice_chat.id.clone()), "chat beats global");
        grants.push(alice_topic_by_root.clone());
        assert_eq!(found(&grants), Some(alice_topic_by_root.id.clone()), "topic beats chat; a root message the binding knows matches");
        assert_eq!(found(std::slice::from_ref(&expired)), None);
        assert_eq!(found(std::slice::from_ref(&wildcard_topic)), Some(wildcard_topic.id.clone()));
        assert_eq!(matching_collaborator_grant(std::slice::from_ref(&alice_global), "  ", None, None, now()), None);
        // A topic grant needs a session; a chat grant needs a chat.
        assert_eq!(matching_collaborator_grant(&[alice_topic_by_root], "ou_alice", Some("oc_team"), None, now()), None);
        let chatless = NewGrant::new("ou_alice", "", FeishuCollaboratorScope::Chat).build();
        assert_eq!(matching_collaborator_grant(&[chatless], "ou_alice", Some(""), Some(&binding("b", "", "r")), now()), None);
    }

    #[test]
    fn bot_mentions_use_the_open_id_then_the_name_then_any_mention() {
        let m = with_mentions(msg("oc", "group", "ou_x", "hi"), &[("@_user_1", "ou_colleague", "Alice")]);
        assert!(!is_bot_mentioned(&m, &fugue()), "mentioning a colleague is not mentioning the bot");
        let m = with_mentions(msg("oc", "group", "ou_x", "hi"), &[("@_user_1", "ou_fugue_bot", "Fugue")]);
        assert!(is_bot_mentioned(&m, &fugue()));
        let by_name = with_mentions(msg("oc", "group", "ou_x", "hi"), &[("@_user_1", "", "FUGUE")]);
        assert!(!is_bot_mentioned(&by_name, &fugue()), "with the open id known, only it counts");
        assert!(is_bot_mentioned(&by_name, &BotIdentity::new(None, Some("Fugue"))));
        assert!(is_bot_mentioned(&by_name, &BotIdentity::new(Some(""), Some("fugue"))));
        let someone = with_mentions(msg("oc", "group", "ou_x", "hi"), &[("@_user_1", "ou_colleague", "Alice")]);
        assert!(is_bot_mentioned(&someone, &BotIdentity::new(None, Some("Fugue"))), "unknown bot id: any real mention");
        let placeholder_only = with_mentions(msg("oc", "group", "ou_x", "hi"), &[("@_user_3", "", "")]);
        assert!(is_bot_mentioned(&placeholder_only, &BotIdentity::default()));
        let nameless = with_mentions(msg("oc", "group", "ou_x", "hi"), &[("@all", "", "所有人")]);
        assert!(!is_bot_mentioned(&nameless, &BotIdentity::default()));
        assert!(!is_bot_mentioned(&msg("oc", "group", "ou_x", "hi"), &BotIdentity::default()));
    }

    #[test]
    fn non_bot_mentions_drop_the_bot_and_nameless_ids() {
        let m = with_mentions(
            msg("oc", "group", "ou_owner", "/grant"),
            &[("@_user_1", "ou_fugue_bot", "Fugue"), ("@_user_2", "ou_alice", "Alice"), ("@_user_3", "", "Ghost"), ("@_user_4", "ou_f2", "fugue")],
        );
        let names: Vec<_> = non_bot_mentions(&m, &fugue()).into_iter().map(|x| x.name).collect();
        assert_eq!(names, ["Alice"], "the bot by id and by name, and mentions without an id, are dropped");

        // With the bot unknown, a top-level group message naming several drops a leading Fugue/Bot.
        let m = with_mentions(msg("oc", "group", "ou_owner", "/grant"), &[("@_user_1", "ou_1", "Bot"), ("@_user_2", "ou_alice", "Alice")]);
        let names: Vec<_> = non_bot_mentions(&m, &BotIdentity::default()).into_iter().map(|x| x.name).collect();
        assert_eq!(names, ["Alice"]);
        let in_thread = reply_in(m.clone(), "om_root");
        assert_eq!(non_bot_mentions(&in_thread, &BotIdentity::default()).len(), 2);
        assert_eq!(non_bot_mentions(&m, &BotIdentity::new(Some(""), None)).len(), 2, "an empty id is still an identity");
    }

    #[test]
    fn sanitizing_strips_a_leading_at_bot_name() {
        let mentioned = |text: &str| with_mentions(msg("oc", "group", "ou_x", text), &[("@_user_1", "ou_fugue_bot", "Fugue")]);
        assert_eq!(sanitize_inbound_message_text(&mentioned("  @Fugue: run tests "), &fugue()), "run tests");
        assert_eq!(sanitize_inbound_message_text(&mentioned("@fugue：检查"), &fugue()), "检查");
        assert_eq!(sanitize_inbound_message_text(&mentioned("@Fugue"), &fugue()), "");
        assert_eq!(sanitize_inbound_message_text(&mentioned("@Fuguebot hi"), &fugue()), "@Fuguebot hi", "only the whole name");
        assert_eq!(sanitize_inbound_message_text(&mentioned("hi @Fugue"), &fugue()), "hi @Fugue");
        let unmentioned = msg("oc", "group", "ou_x", "@Fugue hi");
        assert_eq!(sanitize_inbound_message_text(&unmentioned, &fugue()), "@Fugue hi");
        assert_eq!(sanitize_inbound_message_text(&mentioned("   "), &fugue()), "");
    }

    // FeishuBridgeTests.testCrossGroupMentionByOwnerCascadesNewSessionAndRejectsNonOwner (decision part)
    #[test]
    fn the_session_launcher_opens_for_direct_messages_and_group_mentions_of_the_bot() {
        let owner = settings("ou_owner_77", FeishuReceiveIdType::OpenId, "ou_owner_77");
        let plain = msg("oc_other_group_99", "group", "ou_owner_77", "普通群聊讨论");
        assert!(!should_trigger_session_launcher(&plain, false, &fugue()));
        let other = with_mentions(msg("oc_other_group_99", "group", "ou_owner_77", "请看下"), &[("@_user_1", "ou_colleague_2", "Alice")]);
        assert!(!should_trigger_session_launcher(&other, false, &fugue()));
        let stranger = with_mentions(msg("oc_other_group_99", "group", "ou_stranger_colleague", "帮我跑命令"), &[("@_user_1", "ou_fugue_bot", "Fugue")]);
        assert!(should_trigger_session_launcher(&stranger, false, &fugue()));
        assert!(!is_owner_message(&stranger, &owner), "but a non-owner is refused");
        let mine = with_mentions(msg("oc_other_group_99", "group", "ou_owner_77", "检查发布分支测试"), &[("@_user_1", "ou_fugue_bot", "Fugue")]);
        assert!(should_trigger_session_launcher(&mine, false, &fugue()) && is_owner_message(&mine, &owner));
        assert!(!should_trigger_session_launcher(&reply_in(mine, "om_root"), false, &fugue()), "replies stay in their topic");

        let mut dm = msg("oc_p2p", "p2p", "ou_owner_77", "  ");
        assert!(!should_trigger_session_launcher(&dm, false, &fugue()));
        assert!(should_trigger_session_launcher(&dm, true, &fugue()), "a file counts");
        dm.image_keys = vec!["img_1".into()];
        assert!(should_trigger_session_launcher(&dm, false, &fugue()));
        dm.image_keys.clear();
        dm.text = "fix it".into();
        assert!(should_trigger_session_launcher(&dm, false, &fugue()));
    }
}
