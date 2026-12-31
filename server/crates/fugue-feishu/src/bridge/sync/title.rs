//! `fugue feishu title`: a custom title on a topic's root cards (`updateTopicRootTitle` of
//! `FeishuBridgeSyncEngine`), as RPC `feishu.topic.title {block_id, title}`
//! (`feishu_topic_title.v1`). Expected refusals answer `{ok: false, code, message}` with the
//! app's codes (`bad_request`, `not_found`, `internal_error`) so the CLI reports them as before.

use std::time::Duration;

use anyhow::Result;
use chrono::Utc;
use serde_json::{json, Value};
use tracing::warn;

use super::*;
use fugue_conversations::i18n::l;

/// The feature string for `feishu.topic.title`.
pub const FEATURE: &str = "feishu_topic_title.v1";

fn refusal(code: &str, message: String) -> Value {
    json!({ "ok": false, "code": code, "message": message })
}

impl FeishuService {
    /// Sets the topic's custom title and patches every root card of it; the primary root's
    /// failure fails the call, other roots are skipped with a warning.
    pub async fn update_topic_title(&self, block_id: &str, raw_title: &str) -> Result<Value> {
        let title = card20::truncated_topic_title(raw_title, fugue_schedules::title::MAX_RENDERED_LENGTH);
        if title.is_empty() {
            return Ok(refusal("bad_request", l("Topic title cannot be empty.")));
        }
        if self.topics.read().binding(block_id).is_none() {
            return Ok(refusal("not_found", l("This terminal pane is not bound to a Feishu topic.")));
        }
        if !self.sync.locks.wait_for_idle_and_lock(block_id, "update_topic_title", Some(Duration::from_secs(5))).await {
            return Ok(refusal("internal_error", l("The terminal pane is currently busy; try updating the topic title again.")));
        }
        let result = self.update_topic_title_locked(block_id, &title).await;
        self.sync.locks.unlock(block_id);
        result
    }

    async fn update_topic_title_locked(&self, block_id: &str, title: &str) -> Result<Value> {
        let Some(mut binding) = self.topics.read().binding(block_id).cloned() else {
            return Ok(refusal("not_found", l("This terminal pane is not bound to a Feishu topic.")));
        };
        let roots = binding.all_root_message_ids();
        if roots.is_empty() {
            return Ok(refusal("not_found", l("This bound topic has no root card message to update.")));
        }
        binding.custom_topic_title = Some(title.to_string());
        binding.last_updated_at = Utc::now();
        let cfg = self.get_config();
        let mut updated = Vec::new();
        for root in &roots {
            let card = self.root_card(&binding, root, binding.activity_state).await;
            match self.messenger().patch_card(&cfg, root, &card).await {
                Ok(()) => updated.push(root.clone()),
                Err(err) if *root == binding.root_message_id => {
                    return Ok(refusal("internal_error", err.to_string()));
                }
                Err(err) => warn!(root, error = %err, "failed to patch a secondary topic root card's title"),
            }
        }
        {
            let mut topics = self.topics.write();
            topics.update_binding(block_id, |b| {
                b.custom_topic_title = Some(title.to_string());
                b.last_updated_at = binding.last_updated_at;
            });
            topics.flush();
        }
        let mut out = json!({
            "ok": true,
            "block_id": block_id,
            "root_message_id": binding.root_message_id,
            "updated_message_ids": updated,
            "title": title,
        });
        if let Some(chat) = binding.chat_id_for_root(&binding.root_message_id).filter(|c| !c.is_empty()) {
            out["chat_id"] = json!(chat);
        }
        Ok(out)
    }
}
