//! Flat group bindings released because their terminal tab closed, kept for a while by the agent
//! conversation (`<agent>:<session id>`) the tab ran, so the group follows that conversation when
//! it is resumed in another tab (`claude --resume <id>`, `codex resume <id>`, ...).
//!
//! A record is written only when a tab closes (never for `/unbind` or the tab menu's unbind),
//! is taken at most once, and is void once the group is bound to any tab again or after
//! [`DETACHED_GROUP_BINDING_TTL_SECS`]. Like group bindings, every change is saved at once.

use super::binding::{flex_date, GroupBinding};
use super::TopicStore;
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};

/// How long a closed tab's group waits for its conversation to resume elsewhere.
pub const DETACHED_GROUP_BINDING_TTL_SECS: i64 = 24 * 60 * 60;
/// The newest detached group bindings kept.
pub const MAX_DETACHED_GROUP_BINDINGS: usize = 64;

/// A group binding whose tab closed: the binding as it was (its `agent_session_key` is the
/// conversation it waits for), and when the tab closed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DetachedGroupBinding {
    pub binding: GroupBinding,
    #[serde(rename = "detachedAt", with = "flex_date")]
    pub detached_at: DateTime<Utc>,
}

impl DetachedGroupBinding {
    /// The conversation this group waits for.
    pub fn session_key(&self) -> Option<&str> {
        self.binding.agent_session_key.as_deref().filter(|k| !k.is_empty())
    }

    /// Whether the wait is over at `now` (a record dated in the future is not expired).
    pub fn is_expired(&self, now: DateTime<Utc>) -> bool {
        now - self.detached_at >= Duration::seconds(DETACHED_GROUP_BINDING_TTL_SECS)
    }
}

impl TopicStore {
    pub fn detached_group_bindings(&self) -> &std::collections::BTreeMap<String, DetachedGroupBinding> {
        &self.state.detached_group_bindings
    }

    pub fn has_detached_group_bindings(&self) -> bool {
        !self.state.detached_group_bindings.is_empty()
    }

    /// Keeps `binding` (just removed because its tab closed) waiting for conversation
    /// `session_key`. The newest `MAX_DETACHED_GROUP_BINDINGS` are kept.
    pub fn detach_group_binding(&mut self, mut binding: GroupBinding, session_key: &str, now: DateTime<Utc>) {
        let key = session_key.trim();
        let chat_id = binding.chat_id.trim().to_string();
        if key.is_empty() || chat_id.is_empty() || self.state.group_bindings.contains_key(&chat_id) {
            return;
        }
        binding.agent_session_key = Some(key.to_string());
        self.state.detached_group_bindings.insert(chat_id, DetachedGroupBinding { binding, detached_at: now });
        let records = &mut self.state.detached_group_bindings;
        if records.len() > MAX_DETACHED_GROUP_BINDINGS {
            let mut by_age: Vec<(DateTime<Utc>, String)> = records.iter().map(|(k, r)| (r.detached_at, k.clone())).collect();
            by_age.sort_by(|a, b| b.0.cmp(&a.0));
            for (_, chat) in by_age.into_iter().skip(MAX_DETACHED_GROUP_BINDINGS) {
                records.remove(&chat);
            }
        }
        self.commit();
    }

    /// Forgets the group's detached binding (an explicit unbind); the record, if there was one.
    pub fn clear_detached_group_binding(&mut self, chat_id: &str) -> Option<DetachedGroupBinding> {
        let removed = self.state.detached_group_bindings.remove(chat_id.trim());
        if removed.is_some() {
            self.commit();
        }
        removed
    }

    /// Drops the records that expired, have no conversation, or whose group is bound again.
    pub fn prune_detached_group_bindings(&mut self, now: DateTime<Utc>) {
        let before = self.state.detached_group_bindings.len();
        let bound = &self.state.group_bindings;
        self.state
            .detached_group_bindings
            .retain(|chat, r| !r.is_expired(now) && r.session_key().is_some() && !bound.contains_key(chat));
        if self.state.detached_group_bindings.len() != before {
            self.commit();
        }
    }

    /// Binds the group waiting for conversation `session_key` to `to_block_id`, which now runs
    /// it, keeping the binding's bound time and renaming history; the binding made. Nothing when
    /// `to_block_id` already has a group, the record expired, its group is bound again, or its
    /// old block is still alive (`is_live`). With several groups waiting for the conversation,
    /// the most recently detached one moves (a block has at most one group).
    pub fn take_detached_group_binding(
        &mut self,
        session_key: &str,
        to_block_id: &str,
        now: DateTime<Utc>,
        is_live: &dyn Fn(&str) -> bool,
    ) -> Option<GroupBinding> {
        let key = session_key.trim();
        if key.is_empty() || to_block_id.is_empty() || self.group_binding_for_block(to_block_id).is_some() {
            return None;
        }
        let chat_id = self
            .state
            .detached_group_bindings
            .iter()
            .filter(|(chat, r)| {
                r.session_key() == Some(key)
                    && !r.is_expired(now)
                    && !self.state.group_bindings.contains_key(chat.as_str())
                    && !is_live(&r.binding.block_id)
            })
            .max_by(|a, b| a.1.detached_at.cmp(&b.1.detached_at).then_with(|| b.0.cmp(a.0)))
            .map(|(chat, _)| chat.clone())?;
        let record = self.state.detached_group_bindings.remove(&chat_id)?;
        let mut binding = record.binding;
        binding.block_id = to_block_id.to_string();
        self.state.group_bindings.insert(chat_id, binding.clone());
        self.commit();
        Some(binding)
    }

    /// Binds a group released a moment ago to the tab already running its conversation: true
    /// when made (neither the group nor the block has a binding).
    pub fn attach_group_binding(&mut self, binding: GroupBinding) -> bool {
        let chat_id = binding.chat_id.trim().to_string();
        if chat_id.is_empty()
            || binding.block_id.is_empty()
            || self.state.group_bindings.contains_key(&chat_id)
            || self.group_binding_for_block(&binding.block_id).is_some()
        {
            return false;
        }
        self.state.detached_group_bindings.remove(&chat_id);
        self.state.group_bindings.insert(chat_id, binding);
        self.commit();
        true
    }
}
