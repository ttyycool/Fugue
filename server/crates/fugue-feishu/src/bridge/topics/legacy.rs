//! What the topic store reads once from before it existed: the server's own
//! `feishu-bindings.json` (`PersistedBinding` in `lib.rs`), and the app's topics as its
//! `FeishuTopicStore` kept them in UserDefaults.
//!
//! The app's UserDefaults values, as `FeishuTopicStore.swift` wrote them:
//!
//! | Key | Value |
//! | --- | --- |
//! | `feishuBridgeTopicBindings` | JSON `Data` of `[UUID: FeishuTopicBinding]` |
//! | `feishuBridgeArchivedTopicBindingsBySessionKey` | JSON `Data` of `[String: FeishuTopicBinding]` |
//! | `feishuBridgeArchivedTopicBindingsByPaneID` | JSON `Data` of `[UUID: FeishuTopicBinding]` |
//! | `feishuBridgeExitedRootMessageIDs` | a property-list string array (not JSON) |
//! | `feishuBridgeGroupBindings` | JSON `Data` of `[String: FeishuGroupBinding]` |
//! | `feishuBridgeGroupPrimaryBot` | JSON `Data` of `[String: Bool]` |
//!
//! `JSONEncoder` with its default strategies: dates are numbers (seconds since 2001-01-01), and
//! a dictionary keyed by `UUID` (not `String`) is a flat array of alternating keys and values,
//! `["<UUID>", {...}, "<UUID>", {...}]`. Both are read here.

use super::binding::TopicBinding;
use crate::cards::CardViewOptions;
use chrono::{DateTime, Utc};
use fugue_protocol::FeishuTopicBindingDto;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A binding as `feishu-bindings.json` holds it (the file is a JSON array of these): the
/// server's `PersistedBinding`, field for field.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LegacyServerBinding {
    pub binding_id: String,
    pub block_id: String,
    pub session_id: String,
    pub chat_id: String,
    pub root_message_id: String,
    pub card_message_id: Option<String>,
    pub title: String,
    pub active: bool,
    #[serde(default)]
    pub last_signature: String,
    #[serde(default)]
    pub last_activity: String,
    #[serde(default)]
    pub last_activity_key: String,
    #[serde(default)]
    pub notified_activity_key: String,
    #[serde(default)]
    pub view_options: Option<CardViewOptions>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scheduled_task_id: Option<String>,
}

impl TopicBinding {
    /// The server's old binding as a topic binding. `to_legacy_server_binding` gives it back
    /// unchanged: `title` is `tab_title`, `last_signature` is `card_signature`, `view_options`
    /// is `card_view_options`, `chat_id` is kept as `Some` even when empty. `now` is its
    /// `last_updated_at`, which the old binding did not have.
    pub fn from_legacy_server_binding(legacy: LegacyServerBinding, now: DateTime<Utc>) -> Self {
        let mut binding = TopicBinding::new(legacy.block_id, legacy.root_message_id, now);
        binding.binding_id = legacy.binding_id;
        binding.session_id = legacy.session_id;
        binding.chat_id = Some(legacy.chat_id);
        binding.card_message_id = legacy.card_message_id;
        binding.tab_title = legacy.title;
        binding.active = legacy.active;
        binding.card_signature = legacy.last_signature;
        binding.last_activity = legacy.last_activity;
        binding.last_activity_key = legacy.last_activity_key;
        binding.notified_activity_key = legacy.notified_activity_key;
        binding.card_view_options = legacy.view_options;
        binding.scheduled_task_id = legacy.scheduled_task_id;
        binding
    }

    /// This binding as the server's old `PersistedBinding` (a missing chat reads as empty).
    pub fn to_legacy_server_binding(&self) -> LegacyServerBinding {
        LegacyServerBinding {
            binding_id: self.binding_id.clone(),
            block_id: self.block_id.clone(),
            session_id: self.session_id.clone(),
            chat_id: self.chat_id.clone().unwrap_or_default(),
            root_message_id: self.root_message_id.clone(),
            card_message_id: self.card_message_id.clone(),
            title: self.tab_title.clone(),
            active: self.active,
            last_signature: self.card_signature.clone(),
            last_activity: self.last_activity.clone(),
            last_activity_key: self.last_activity_key.clone(),
            notified_activity_key: self.notified_activity_key.clone(),
            view_options: self.card_view_options,
            scheduled_task_id: self.scheduled_task_id.clone(),
        }
    }

    /// The binding as the server's control API reports it (`PersistedBinding::to_dto`).
    pub fn to_dto(&self) -> FeishuTopicBindingDto {
        FeishuTopicBindingDto {
            binding_id: self.binding_id.clone(),
            block_id: self.block_id.clone(),
            session_id: self.session_id.clone(),
            chat_id: self.chat_id.clone().unwrap_or_default(),
            root_message_id: self.root_message_id.clone(),
            card_message_id: self.card_message_id.clone(),
            title: self.tab_title.clone(),
            active: self.active,
        }
    }
}

/// The app's topic state as it hands it over, each value the JSON its UserDefaults key held
/// (`Null` for a key it does not have). See the module documentation for the keys.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AppTopicDefaults {
    /// `feishuBridgeTopicBindings`.
    pub topic_bindings: Value,
    /// `feishuBridgeArchivedTopicBindingsBySessionKey`.
    pub archived_by_session_key: Value,
    /// `feishuBridgeArchivedTopicBindingsByPaneID`.
    pub archived_by_pane_id: Value,
    /// `feishuBridgeExitedRootMessageIDs`: the string array as JSON.
    pub exited_root_message_ids: Value,
    /// `feishuBridgeGroupBindings`.
    pub group_bindings: Value,
    /// `feishuBridgeGroupPrimaryBot`.
    pub group_primary_bot: Value,
}

/// What `TopicStore::import_app_defaults` took.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct AppImportOutcome {
    /// False when the store had already imported the app's topics: nothing was changed.
    pub imported: bool,
    /// Active topics taken.
    pub topics: usize,
    /// Active topics dropped because their pane is not one of the server's blocks.
    pub topics_dropped_unmapped: usize,
    /// Active topics not taken because the server already binds their block.
    pub topics_kept_existing: usize,
    /// Topics archived for resume by conversation, taken (with or without a block).
    pub archived_by_session_key: usize,
    /// Of those, how many had a pane that is not one of the server's blocks: they are kept, with
    /// an empty block id, because a resume finds them by conversation, not by block.
    pub archived_by_session_key_unmapped: usize,
    /// Topics archived for resume by pane, taken under their block.
    pub archived_by_block: usize,
    /// Topics archived by a pane that is not one of the server's blocks, dropped.
    pub archived_by_block_dropped_unmapped: usize,
    /// Flat group bindings taken.
    pub group_bindings: usize,
    /// Flat group bindings dropped because their pane is not one of the server's blocks.
    pub group_bindings_dropped_unmapped: usize,
    /// Flat group bindings not taken because the server already binds the group or the block.
    pub group_bindings_kept_existing: usize,
    /// Exited root message ids taken.
    pub exited_root_message_ids: usize,
    /// `/primary` choices taken (groups the server had no choice for).
    pub primary_bot_overrides: usize,
    /// Entries that did not decode, skipped.
    pub undecodable: usize,
    /// Why nothing was imported, when nothing was.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// The entries of a dictionary as the app's `JSONEncoder` wrote it: a JSON object (`String`
/// keys), or, for `UUID` keys, an array of alternating keys and values. `Null` reads as empty;
/// `None` for anything else. An array entry whose key is not a string is skipped (counted in
/// `skipped`).
pub fn dictionary_entries(value: &Value, skipped: &mut usize) -> Option<Vec<(String, Value)>> {
    match value {
        Value::Null => Some(Vec::new()),
        Value::Object(map) => Some(map.iter().map(|(k, v)| (k.clone(), v.clone())).collect()),
        Value::Array(items) => {
            let mut entries = Vec::with_capacity(items.len() / 2);
            for pair in items.chunks(2) {
                match pair {
                    [Value::String(key), value] => entries.push((key.clone(), value.clone())),
                    _ => *skipped += 1,
                }
            }
            Some(entries)
        }
        _ => None,
    }
}
