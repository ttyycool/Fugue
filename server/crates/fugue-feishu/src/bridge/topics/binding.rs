//! A Feishu topic bound to a terminal block, and a flat group bound to one: the port of the app's
//! `FeishuTopicBinding` and `FeishuGroupBinding` (`apps/macos/Sources/Terminal/FeishuTopicStore.swift`), with
//! the fields the server's own topics kept (`PersistedBinding` in `lib.rs`) added.
//!
//! Keys in JSON are the app's (`rootMessageID`, `historicalCardIDs`, ...), so the app's encoded
//! bindings decode as they are; dates read as the app's `JSONEncoder` wrote them (seconds since
//! 2001-01-01) or as ISO 8601, and are written as ISO 8601.
//!
//! Deliberate differences from the Swift:
//! - A binding is keyed by the server's block id (`block_id`), not by an app pane UUID. A binding
//!   imported from the app keeps its pane UUID in `pane_id` and the app's own block id
//!   (`block:<pane uuid>`, which its old cards carry in `value.block`) in `app_block_id`.
//! - `card_message_id` (the card the server's card pump patches) is one more message id of the
//!   topic: `matches_message_id` and `routable_message_ids` accept it, as the server's own topic
//!   lookup did.

use crate::cards::CardViewOptions;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// `FeishuAgentActivityState`: what the agent in the topic's terminal is doing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TopicActivityState {
    #[default]
    Idle,
    Working,
    Blocked,
    Done,
    Error,
    Exited,
}

impl TopicActivityState {
    /// The app's raw value (`idle`, `working`, ...), as signatures and JSON hold it.
    pub fn raw_value(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::Working => "working",
            Self::Blocked => "blocked",
            Self::Done => "done",
            Self::Error => "error",
            Self::Exited => "exited",
        }
    }
}

/// `FeishuSessionLayout`: how a conversation hosts a session. `Topic`: a root card and replies in
/// its thread. `Flat`: a group bound to one terminal, whose cards are ordinary chat messages.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionLayout {
    #[default]
    Topic,
    Flat,
}

impl SessionLayout {
    pub fn raw_value(self) -> &'static str {
        match self {
            Self::Topic => "topic",
            Self::Flat => "flat",
        }
    }

    /// A stored value back to a layout; missing or unknown values read as `Topic`.
    pub fn decoded(raw: Option<&str>) -> Self {
        match raw {
            Some("flat") => Self::Flat,
            _ => Self::Topic,
        }
    }
}

/// The app's `FeishuCardViewOptions`: how a topic's streaming card shows the terminal. (Not the
/// server's `CardViewOptions`, which a binding keeps in `card_view_options`.)
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ViewportOptions {
    /// `None`: automatic (collapsed when there is structured output and the agent is not blocked).
    #[serde(rename = "viewportExpanded", default, skip_serializing_if = "Option::is_none")]
    pub viewport_expanded: Option<bool>,
    /// `false`: 16 lines; `true`: 36 lines.
    #[serde(rename = "viewportFullHeight")]
    pub viewport_full_height: bool,
    /// `0`: the live bottom; `n > 0`: scrolled up by `n` lines.
    #[serde(rename = "viewportScrollOffset")]
    pub viewport_scroll_offset: i64,
    /// Whether the navigation keypad is shown under the viewport.
    #[serde(rename = "showKeypad")]
    pub show_keypad: bool,
}

/// How many earlier card ids a topic keeps (`appendHistoricalCardID`).
pub const MAX_HISTORICAL_CARD_IDS: usize = 256;

/// One Feishu topic and the terminal block it streams. Every field of the app's
/// `FeishuTopicBinding`, then the server's own (`PersistedBinding`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TopicBinding {
    /// The server's block id: the key of the binding.
    #[serde(rename = "blockID")]
    pub block_id: String,
    #[serde(rename = "rootMessageID")]
    pub root_message_id: String,
    #[serde(rename = "streamingMessageID")]
    pub streaming_message_id: String,
    #[serde(rename = "workspaceName")]
    pub workspace_name: String,
    /// The tab's title (the server's `PersistedBinding.title`).
    #[serde(rename = "tabTitle")]
    pub tab_title: String,
    #[serde(rename = "agentName")]
    pub agent_name: String,
    #[serde(rename = "displayPath")]
    pub display_path: String,
    #[serde(rename = "activityState")]
    pub activity_state: TopicActivityState,
    /// The last streamed segment's payload signature (`segment_payload_signature`, or its
    /// `sha256:` hash once sealed).
    #[serde(rename = "lastSignature")]
    pub last_signature: String,
    #[serde(rename = "lastUpdatedAt", with = "flex_date")]
    pub last_updated_at: DateTime<Utc>,
    #[serde(rename = "viewOptions", default, skip_serializing_if = "Option::is_none")]
    pub view_options: Option<ViewportOptions>,
    #[serde(rename = "pendingTurnPrompt", default, skip_serializing_if = "Option::is_none")]
    pub pending_turn_prompt: Option<String>,
    #[serde(rename = "previousTurnPromptBaseline", default, skip_serializing_if = "Option::is_none")]
    pub previous_turn_prompt_baseline: Option<String>,
    #[serde(rename = "pendingTurnSentAt", default, with = "flex_date::option", skip_serializing_if = "Option::is_none")]
    pub pending_turn_sent_at: Option<DateTime<Utc>>,
    #[serde(rename = "historicalCardIDs", default, skip_serializing_if = "Option::is_none")]
    pub historical_card_ids: Option<Vec<String>>,
    /// The chat of the current root (the server's `PersistedBinding.chat_id`).
    #[serde(rename = "chatID", default, skip_serializing_if = "Option::is_none")]
    pub chat_id: Option<String>,
    #[serde(rename = "chatType", default, skip_serializing_if = "Option::is_none")]
    pub chat_type: Option<String>,
    #[serde(rename = "turnLaunchCommand", default, skip_serializing_if = "Option::is_none")]
    pub turn_launch_command: Option<String>,
    #[serde(rename = "notifyOpenID", default, skip_serializing_if = "Option::is_none")]
    pub notify_open_id: Option<String>,
    #[serde(rename = "pendingCompletionNotifyOpenID", default, skip_serializing_if = "Option::is_none")]
    pub pending_completion_notify_open_id: Option<String>,
    #[serde(rename = "pendingCompletionIsLocalTurn", default, skip_serializing_if = "Option::is_none")]
    pub pending_completion_is_local_turn: Option<bool>,
    #[serde(rename = "pendingTurnStartedAt", default, with = "flex_date::option", skip_serializing_if = "Option::is_none")]
    pub pending_turn_started_at: Option<DateTime<Utc>>,
    #[serde(rename = "hasObservedTurnWorkingOrOutput", default, skip_serializing_if = "Option::is_none")]
    pub has_observed_turn_working_or_output: Option<bool>,
    #[serde(rename = "rootChatsByMessageID", default, skip_serializing_if = "Option::is_none")]
    pub root_chats_by_message_id: Option<BTreeMap<String, String>>,
    #[serde(rename = "rootChatTypesByMessageID", default, skip_serializing_if = "Option::is_none")]
    pub root_chat_types_by_message_id: Option<BTreeMap<String, String>>,
    #[serde(rename = "hasObservedForegroundAgent", default, skip_serializing_if = "Option::is_none")]
    pub has_observed_foreground_agent: Option<bool>,
    #[serde(rename = "launchedFromShellAt", default, with = "flex_date::option", skip_serializing_if = "Option::is_none")]
    pub launched_from_shell_at: Option<DateTime<Utc>>,
    #[serde(rename = "autoAssignedPaneLabel", default, skip_serializing_if = "Option::is_none")]
    pub auto_assigned_pane_label: Option<String>,
    #[serde(rename = "lastSegmentIndex", default, skip_serializing_if = "Option::is_none")]
    pub last_segment_index: Option<i64>,
    #[serde(rename = "lastPendingPrompt", default, skip_serializing_if = "Option::is_none")]
    pub last_pending_prompt: Option<String>,
    #[serde(rename = "lastMentionOpenID", default, skip_serializing_if = "Option::is_none")]
    pub last_mention_open_id: Option<String>,
    /// The agent conversation (`<agent>:<session id>`) this topic follows across exits and restarts.
    #[serde(rename = "agentSessionKey", default, skip_serializing_if = "Option::is_none")]
    pub agent_session_key: Option<String>,
    /// The layout (`flat`/`topic`) each root card was published with; roots without one are topics.
    #[serde(rename = "rootLayoutsByMessageID", default, skip_serializing_if = "Option::is_none")]
    pub root_layouts_by_message_id: Option<BTreeMap<String, String>>,
    /// The scheduled task whose run this topic is (both the app's `scheduledTaskID` and the
    /// server's `scheduled_task_id`).
    #[serde(rename = "scheduledTaskID", default, skip_serializing_if = "Option::is_none")]
    pub scheduled_task_id: Option<String>,
    /// An explicit root card title (a schedule's template, or `fugue feishu title`).
    #[serde(rename = "customTopicTitle", default, skip_serializing_if = "Option::is_none")]
    pub custom_topic_title: Option<String>,
    /// How far the topic's cards show its agent's record.
    #[serde(rename = "shownRecord", default, skip_serializing_if = "Option::is_none")]
    pub shown: Option<ShownRecord>,
    /// Whether the topic's agent was started with an account or config folder that one Fugue
    /// starts would not have (`ServerBridge::agent_own_setup`); none while that is not known. Once
    /// it has exited, no message starts it again then (`bridge::groups`).
    #[serde(rename = "agentOwnSetup", default, skip_serializing_if = "Option::is_none")]
    pub agent_own_setup: Option<bool>,
    /// The registered command the topic's agent ran on (`BlockSnapshot::agent_command`): what
    /// starts it again, and nothing else does while it is registered.
    #[serde(rename = "agentCommandID", default, skip_serializing_if = "Option::is_none")]
    pub agent_command_id: Option<String>,

    // --- Where an imported binding came from in the app.
    /// The app pane (UUID) the binding was imported from; `None` for the server's own topics.
    #[serde(rename = "paneID", default, skip_serializing_if = "Option::is_none")]
    pub pane_id: Option<String>,
    /// The app's block id for that pane (`block:<pane uuid>`), which the app's cards carry.
    #[serde(rename = "appBlockID", default, skip_serializing_if = "Option::is_none")]
    pub app_block_id: Option<String>,

    // --- The server's own fields (`PersistedBinding`).
    #[serde(rename = "bindingID", default)]
    pub binding_id: String,
    #[serde(rename = "sessionID", default)]
    pub session_id: String,
    /// The card the server's card pump patches.
    #[serde(rename = "cardMessageID", default, skip_serializing_if = "Option::is_none")]
    pub card_message_id: Option<String>,
    #[serde(default = "default_true")]
    pub active: bool,
    /// The card pump's signature of what it last sent (`PersistedBinding.last_signature`).
    #[serde(rename = "cardSignature", default, skip_serializing_if = "String::is_empty")]
    pub card_signature: String,
    #[serde(rename = "lastActivity", default, skip_serializing_if = "String::is_empty")]
    pub last_activity: String,
    /// The server activity's `turn:phase` at the last card update (empty: none seen yet).
    #[serde(rename = "lastActivityKey", default, skip_serializing_if = "String::is_empty")]
    pub last_activity_key: String,
    /// The `turn:phase` the last turn-complete notice was sent for.
    #[serde(rename = "notifiedActivityKey", default, skip_serializing_if = "String::is_empty")]
    pub notified_activity_key: String,
    #[serde(rename = "cardViewOptions", default, skip_serializing_if = "Option::is_none")]
    pub card_view_options: Option<CardViewOptions>,
}

fn default_true() -> bool {
    true
}

/// How far a topic's cards show the record of its agent's conversation, so that a server started
/// later goes on exactly there (`bridge::sync::shown`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShownRecord {
    /// The conversation (`<agent>:<session id>`).
    #[serde(rename = "sessionKey")]
    pub session_key: String,
    /// The last user turn on the cards, or the agent's turn that opened the conversation with no
    /// prompt before it; none before the first one.
    #[serde(rename = "turnID", default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    /// How many lines of that turn, its replies included, and their hash (empty without a turn).
    pub lines: usize,
    pub hash: String,
    #[serde(rename = "lastCard")]
    pub last_card: LastCard,
}

/// What the topic's last card waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LastCard {
    /// It has no text yet: the next output goes into it.
    Empty,
    /// The rest of the turn it shows.
    Open,
    /// Nothing: its turn is over, and what comes next gets a card of its own.
    Done,
}

impl TopicBinding {
    /// A binding of `block_id` to the topic rooted at `root_message_id`, everything else empty.
    pub fn new(block_id: impl Into<String>, root_message_id: impl Into<String>, now: DateTime<Utc>) -> Self {
        Self {
            block_id: block_id.into(),
            root_message_id: root_message_id.into(),
            streaming_message_id: String::new(),
            workspace_name: String::new(),
            tab_title: String::new(),
            agent_name: String::new(),
            display_path: String::new(),
            activity_state: TopicActivityState::Idle,
            last_signature: String::new(),
            last_updated_at: now,
            view_options: None,
            pending_turn_prompt: None,
            previous_turn_prompt_baseline: None,
            pending_turn_sent_at: None,
            historical_card_ids: None,
            chat_id: None,
            chat_type: None,
            turn_launch_command: None,
            notify_open_id: None,
            pending_completion_notify_open_id: None,
            pending_completion_is_local_turn: None,
            pending_turn_started_at: None,
            has_observed_turn_working_or_output: None,
            root_chats_by_message_id: None,
            root_chat_types_by_message_id: None,
            has_observed_foreground_agent: None,
            launched_from_shell_at: None,
            auto_assigned_pane_label: None,
            last_segment_index: None,
            last_pending_prompt: None,
            last_mention_open_id: None,
            agent_session_key: None,
            root_layouts_by_message_id: None,
            scheduled_task_id: None,
            custom_topic_title: None,
            shown: None,
            agent_own_setup: None,
            agent_command_id: None,
            pane_id: None,
            app_block_id: None,
            binding_id: String::new(),
            session_id: String::new(),
            card_message_id: None,
            active: true,
            card_signature: String::new(),
            last_activity: String::new(),
            last_activity_key: String::new(),
            notified_activity_key: String::new(),
            card_view_options: None,
        }
    }

    /// Whether a scheduled task's run created this topic.
    pub fn is_scheduled_task_topic(&self) -> bool {
        self.scheduled_task_id.as_deref().is_some_and(|id| !id.trim().is_empty())
    }

    /// The layout of the root that streams now.
    pub fn active_layout(&self) -> SessionLayout {
        self.layout_for_root(&self.root_message_id)
    }

    pub fn layout_for_root(&self, message_id: &str) -> SessionLayout {
        SessionLayout::decoded(
            self.root_layouts_by_message_id
                .as_ref()
                .and_then(|m| m.get(message_id))
                .map(String::as_str),
        )
    }

    /// The chat of a root: its recorded chat, else `chat_id` for the current root. Empty reads as none.
    pub fn chat_id_for_root(&self, message_id: &str) -> Option<&str> {
        let chat = match self.root_chats_by_message_id.as_ref().and_then(|m| m.get(message_id)) {
            Some(chat) => Some(chat.as_str()),
            None if message_id == self.root_message_id => self.chat_id.as_deref(),
            None => None,
        };
        chat.filter(|c| !c.is_empty())
    }

    pub fn chat_type_for_root(&self, message_id: &str) -> Option<&str> {
        match self.root_chat_types_by_message_id.as_ref().and_then(|m| m.get(message_id)) {
            Some(kind) => Some(kind.as_str()),
            None if message_id == self.root_message_id => self.chat_type.as_deref(),
            None => None,
        }
    }

    /// Every message id of this topic a reply may point at: its roots, its streaming card, the
    /// server's card and its earlier cards; trimmed, without duplicates.
    pub fn routable_message_ids(&self) -> Vec<String> {
        let mut result: Vec<String> = Vec::new();
        let roots = self.all_root_message_ids();
        let candidates = roots
            .iter()
            .map(String::as_str)
            .chain(std::iter::once(self.streaming_message_id.as_str()))
            .chain(self.card_message_id.as_deref())
            .chain(self.historical_card_ids.iter().flatten().map(String::as_str));
        for candidate in candidates {
            let id = candidate.trim();
            if !id.is_empty() && !result.iter().any(|seen| seen == id) {
                result.push(id.to_string());
            }
        }
        result
    }

    /// The current root, then every root with a recorded chat type or chat (sorted), once each.
    pub fn all_root_message_ids(&self) -> Vec<String> {
        let mut result: Vec<String> = Vec::new();
        let candidates = std::iter::once(&self.root_message_id)
            .chain(self.root_chat_types_by_message_id.iter().flat_map(|m| m.keys()))
            .chain(self.root_chats_by_message_id.iter().flat_map(|m| m.keys()));
        for candidate in candidates {
            if !candidate.is_empty() && !result.contains(candidate) {
                result.push(candidate.clone());
            }
        }
        result
    }

    /// Whether `candidate` is one of this topic's message ids (`routable_message_ids`, untrimmed).
    pub fn matches_message_id(&self, candidate: &str) -> bool {
        if candidate.is_empty() {
            return false;
        }
        if self.root_message_id == candidate
            || self.streaming_message_id == candidate
            || self.card_message_id.as_deref() == Some(candidate)
        {
            return true;
        }
        if self.has_recorded_root(candidate) {
            return true;
        }
        self.historical_card_ids
            .as_ref()
            .is_some_and(|ids| ids.iter().any(|id| id == candidate))
    }

    /// Whether `candidate` is a root of this topic: the current one, a recorded one, or the first
    /// card it ever kept.
    pub fn is_known_root_message_id(&self, candidate: &str) -> bool {
        if candidate.is_empty() {
            return false;
        }
        if self.root_message_id == candidate || self.has_recorded_root(candidate) {
            return true;
        }
        self.historical_card_ids
            .as_ref()
            .and_then(|ids| ids.first())
            .is_some_and(|first| first == candidate)
    }

    fn has_recorded_root(&self, candidate: &str) -> bool {
        self.root_chat_types_by_message_id
            .as_ref()
            .is_some_and(|m| m.contains_key(candidate))
            || self.root_chats_by_message_id
                .as_ref()
                .is_some_and(|m| m.contains_key(candidate))
    }

    /// Records a root card published for this topic: its layout, chat and chat type (`p2p`
    /// when not given), and keeps it among the earlier cards.
    pub fn record_root_thread(
        &mut self,
        message_id: &str,
        chat_id: Option<&str>,
        chat_type: Option<&str>,
        layout: SessionLayout,
    ) {
        if message_id.is_empty() {
            return;
        }
        self.append_historical_card_id(message_id);
        self.root_layouts_by_message_id
            .get_or_insert_with(BTreeMap::new)
            .insert(message_id.to_string(), layout.raw_value().to_string());
        if let Some(chat) = chat_id.filter(|c| !c.is_empty()) {
            self.root_chats_by_message_id
                .get_or_insert_with(BTreeMap::new)
                .insert(message_id.to_string(), chat.to_string());
        }
        let clean_type = chat_type.filter(|t| !t.is_empty()).unwrap_or("p2p");
        self.root_chat_types_by_message_id
            .get_or_insert_with(BTreeMap::new)
            .insert(message_id.to_string(), clean_type.to_string());
    }

    /// Keeps `card_id` among the earlier cards (the newest 256).
    pub fn append_historical_card_id(&mut self, card_id: &str) {
        if card_id.is_empty() {
            return;
        }
        let list = self.historical_card_ids.get_or_insert_with(Vec::new);
        if !list.iter().any(|id| id == card_id) {
            list.push(card_id.to_string());
            if list.len() > MAX_HISTORICAL_CARD_IDS {
                let excess = list.len() - MAX_HISTORICAL_CARD_IDS;
                list.drain(..excess);
            }
        }
    }

    /// `applyBindingTailState` without the exit cache: keeps the last segment's signature (hashed
    /// unless it already is a `sha256:` hash), index (at least 1), pending prompt and mention. The
    /// app also wrote the terminal text to its exit cache here; the caller keeps that if it wants.
    pub fn apply_tail_state(
        &mut self,
        raw_signature: &str,
        segment_index: i64,
        pending_prompt: Option<&str>,
        mention_open_id: Option<&str>,
    ) {
        self.last_signature = if raw_signature.starts_with(SHA256_PREFIX) {
            raw_signature.to_string()
        } else {
            compact_payload_hash(raw_signature)
        };
        self.last_segment_index = Some(segment_index.max(1));
        self.last_pending_prompt = pending_prompt.map(str::to_string);
        self.last_mention_open_id = mention_open_id.map(str::to_string);
    }

    /// `recoverPersistedTail`: the last segment to continue from after a restart. `exit_cache_text`
    /// is what the exit cache held for the terminal (the app read it from its exit cache file; the
    /// server has none, so the caller passes its own or `None`).
    pub fn recover_persisted_tail(&self, exit_cache_text: Option<&str>) -> Option<ParsedSegmentSignature> {
        let is_modern_hash = self.last_signature.starts_with(SHA256_PREFIX);
        let has_compact_metadata = self.last_segment_index.is_some()
            || self.last_pending_prompt.is_some()
            || self.last_mention_open_id.is_some();
        let compact = |text: &str| ParsedSegmentSignature {
            segment_index: self.last_segment_index.unwrap_or(1).max(1),
            pending_prompt: self.last_pending_prompt.clone(),
            mention_open_id: self.last_mention_open_id.clone(),
            footer: None,
            terminal_text: text.to_string(),
        };
        if let Some(text) = exit_cache_text.filter(|t| !t.is_empty()) {
            return Some(compact(text));
        }
        if is_modern_hash || has_compact_metadata {
            return Some(compact(exit_cache_text.unwrap_or("")));
        }
        parse_segment_payload_signature(&self.last_signature)
    }
}

/// A group chat in flat layout bound to one terminal block: every message to the bot in the group
/// goes to the block, and its output streams into the group as ordinary messages. A group has at
/// most one block and a block at most one group.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupBinding {
    #[serde(rename = "chatID")]
    pub chat_id: String,
    #[serde(rename = "chatName")]
    pub chat_name: String,
    /// The server's block id (the app kept a pane UUID, `pane_id`).
    #[serde(rename = "blockID", default)]
    pub block_id: String,
    #[serde(rename = "boundAt", with = "flex_date")]
    pub bound_at: DateTime<Utc>,
    /// The session name auto-renaming last saw for this group; a later, different name renames it.
    #[serde(rename = "observedSessionName", default, skip_serializing_if = "Option::is_none")]
    pub observed_session_name: Option<String>,
    /// The name auto-renaming expects the group to have; a live name that differs means a member
    /// renamed the group.
    #[serde(rename = "expectedChatName", default, skip_serializing_if = "Option::is_none")]
    pub expected_chat_name: Option<String>,
    /// Set once a member renamed the group or the bot may not rename it: auto-renaming stops.
    #[serde(rename = "autoRenameStopped", default, skip_serializing_if = "Option::is_none")]
    pub auto_rename_stopped: Option<bool>,
    /// The app pane (UUID) an imported group binding was bound to.
    #[serde(rename = "paneID", default, skip_serializing_if = "Option::is_none")]
    pub pane_id: Option<String>,
    /// The agent conversation (`<agent>:<session id>`) the bound terminal last ran, as its own
    /// processes name it. When the terminal closes, the group follows this conversation into the
    /// tab that resumes it (`topics::detached`).
    #[serde(rename = "agentSessionKey", default, skip_serializing_if = "Option::is_none")]
    pub agent_session_key: Option<String>,
    /// `TopicBinding::agent_own_setup` of the agent the bound terminal last ran, for when its
    /// topic is gone.
    #[serde(rename = "agentOwnSetup", default, skip_serializing_if = "Option::is_none")]
    pub agent_own_setup: Option<bool>,
    /// `TopicBinding::agent_command_id`, likewise.
    #[serde(rename = "agentCommandID", default, skip_serializing_if = "Option::is_none")]
    pub agent_command_id: Option<String>,
}

// --- Segment payload signatures.

/// The prefix of a compact payload hash (`sha256:<64 hex>`).
pub const SHA256_PREFIX: &str = "sha256:";

/// `FeishuTerminalStreamBuffer.compactPayloadHash`: `sha256:` and the payload's SHA-256 in
/// lowercase hex (71 bytes).
pub fn compact_payload_hash(raw_payload: &str) -> String {
    let digest = Sha256::digest(raw_payload.as_bytes());
    let mut out = String::with_capacity(71);
    out.push_str(SHA256_PREFIX);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// What a streamed segment's signature is made of (`segmentPayloadSignature`). The Swift also
/// took the block id and whether inbound control is allowed, but left both out of the signature;
/// they are not taken here.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SegmentSignatureInput<'a> {
    pub agent_name: &'a str,
    pub tab_title: &'a str,
    pub display_path: &'a str,
    pub activity_state: TopicActivityState,
    pub terminal_text: &'a str,
    pub segment_index: i64,
    pub is_sealed: bool,
    pub pending_prompt: Option<&'a str>,
    pub mention_open_id: Option<&'a str>,
    pub footer: Option<&'a str>,
    pub cursor_question_signature: Option<&'a str>,
}

/// The nine `U+001F`-separated fields of a segment card's payload: agent, tab title, path,
/// activity, segment index, sealed (`1`/`0`), pending prompt, the mention slot (the mention's open
/// id, then `U+001E`-separated the footer and `cq:<cursor question>`), and the terminal text.
pub fn segment_payload_signature(input: &SegmentSignatureInput<'_>) -> String {
    let mut meta_parts: Vec<String> = vec![input.mention_open_id.unwrap_or("").to_string()];
    let cursor_question = input.cursor_question_signature.filter(|s| !s.is_empty());
    match input.footer.filter(|f| !f.is_empty()) {
        Some(footer) => meta_parts.push(footer.to_string()),
        None if cursor_question.is_some() => meta_parts.push(String::new()),
        None => {}
    }
    if let Some(cq) = cursor_question {
        meta_parts.push(format!("cq:{cq}"));
    }
    let mention_slot = meta_parts.join("\u{1E}");
    format!(
        "{}\u{1F}{}\u{1F}{}\u{1F}{}\u{1F}{}\u{1F}{}\u{1F}{}\u{1F}{}\u{1F}{}",
        input.agent_name,
        input.tab_title,
        input.display_path,
        input.activity_state.raw_value(),
        input.segment_index,
        if input.is_sealed { 1 } else { 0 },
        input.pending_prompt.unwrap_or(""),
        mention_slot,
        input.terminal_text
    )
}

/// What `parse_segment_payload_signature` reads back from a signature.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedSegmentSignature {
    pub segment_index: i64,
    pub pending_prompt: Option<String>,
    pub mention_open_id: Option<String>,
    /// The context line the card showed (model, context, quota, timing), so a card that is
    /// sealed or marked exited keeps it.
    pub footer: Option<String>,
    pub terminal_text: String,
}

/// Reads a raw segment signature (nine fields, or the older eight without the mention slot).
/// `None` for an empty signature, a `sha256:` hash or any other shape.
pub fn parse_segment_payload_signature(signature: &str) -> Option<ParsedSegmentSignature> {
    if signature.is_empty() || signature.starts_with(SHA256_PREFIX) {
        return None;
    }
    let parts: Vec<&str> = signature.splitn(9, '\u{1F}').collect();
    let segment_index = |raw: &str| raw.parse::<i64>().unwrap_or(1).max(1);
    let pending = |raw: &str| (!raw.is_empty()).then(|| raw.to_string());
    match parts.len() {
        9 => {
            // The mention slot: the mention, then the footer (empty when only a Cursor question
            // follows), then `cq:` and the question's signature.
            let mut slot = parts[7].split('\u{1E}');
            let mention_token = slot.next().unwrap_or("");
            let footer = slot.next().filter(|f| !f.is_empty() && !f.starts_with("cq:"));
            Some(ParsedSegmentSignature {
                segment_index: segment_index(parts[4]),
                pending_prompt: pending(parts[6]),
                mention_open_id: (!mention_token.is_empty()).then(|| mention_token.to_string()),
                footer: footer.map(str::to_string),
                terminal_text: parts[8].to_string(),
            })
        }
        8 => Some(ParsedSegmentSignature {
            segment_index: segment_index(parts[4]),
            pending_prompt: pending(parts[6]),
            mention_open_id: None,
            footer: None,
            terminal_text: parts[7].to_string(),
        }),
        _ => None,
    }
}

/// Dates as the app's `JSONEncoder` wrote them (default strategy: seconds since
/// 2001-01-01T00:00:00Z, a number) or as ISO 8601; written as ISO 8601 with fractions.
pub mod flex_date {
    use chrono::{DateTime, SecondsFormat, TimeZone, Utc};
    use serde::{Deserialize, Deserializer, Serializer};
    use serde_json::Value;

    /// Seconds from 1970-01-01 to 2001-01-01 (Foundation's reference date).
    pub const REFERENCE_DATE_UNIX: i64 = 978_307_200;

    /// A Foundation reference-date timestamp as a UTC date.
    pub fn from_reference_seconds(seconds: f64) -> Option<DateTime<Utc>> {
        if !seconds.is_finite() {
            return None;
        }
        let whole = seconds.floor();
        let nanos = ((seconds - whole) * 1e9).round().clamp(0.0, 999_999_999.0) as u32;
        Utc.timestamp_opt(REFERENCE_DATE_UNIX.checked_add(whole as i64)?, nanos).single()
    }

    pub fn format(date: &DateTime<Utc>) -> String {
        date.to_rfc3339_opts(SecondsFormat::AutoSi, true)
    }

    fn from_value(value: &Value) -> Option<DateTime<Utc>> {
        match value {
            Value::Number(n) => n.as_f64().and_then(from_reference_seconds),
            Value::String(s) => DateTime::parse_from_rfc3339(s.trim()).ok().map(|d| d.with_timezone(&Utc)),
            _ => None,
        }
    }

    pub fn serialize<S: Serializer>(date: &DateTime<Utc>, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&format(date))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<DateTime<Utc>, D::Error> {
        let value = Value::deserialize(d)?;
        from_value(&value).ok_or_else(|| serde::de::Error::custom(format!("invalid date: {value}")))
    }

    /// For `Option<DateTime<Utc>>` fields: `null` reads as `None`, anything else must be a date.
    pub mod option {
        use super::*;

        pub fn serialize<S: Serializer>(date: &Option<DateTime<Utc>>, s: S) -> Result<S::Ok, S::Error> {
            match date {
                Some(d) => s.serialize_str(&format(d)),
                None => s.serialize_none(),
            }
        }

        pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<DateTime<Utc>>, D::Error> {
            match Value::deserialize(d)? {
                Value::Null => Ok(None),
                value => from_value(&value)
                    .map(Some)
                    .ok_or_else(|| serde::de::Error::custom(format!("invalid date: {value}"))),
            }
        }
    }
}
