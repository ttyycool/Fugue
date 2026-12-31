//! Moving a block's live topic into a group (`sharePaneTopicToGroup`): a new root card in the
//! group, the stream restarted there from what the block shows now, the old root told where it
//! went, and (in a flat group) the group bound to the block. Part of the sync because it takes
//! over the block's stream.

use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use serde_json::Value;
use tracing::warn;

use super::stream_buffer::TerminalStreamBuffer;
use super::*;
use crate::bridge::grants::{FeishuCollaboratorScope, GrantChanges, NewGrant};

/// How long a share waits for an operation on the block to finish (`inboundPaneLockTimeout`).
const SHARE_LOCK_TIMEOUT: Duration = Duration::from_secs(5);

/// `FeishuBridgeSyncEngine.binding(_:streamsInto:layout:)`.
pub(crate) fn binding_streams_into(binding: Option<&TopicBinding>, chat_id: &str, layout: SessionLayout) -> bool {
    binding.is_some_and(|b| b.chat_id_for_root(&b.root_message_id) == Some(chat_id) && b.active_layout() == layout)
}

impl FeishuService {
    /// `sessionLayout(forChatType:chatID:)`: direct messages are topics; groups follow the setting.
    pub(crate) fn session_layout_for(&self, chat_type: &str) -> SessionLayout {
        session_layout(&BridgeSettings::from_config(&self.get_config()), chat_type)
    }

    /// A card into the conversation behind one of `binding`'s roots (`sendSessionCard` with a
    /// root): its thread for a topic root, its chat for a flat one.
    pub(crate) async fn send_card_to_root(&self, binding: &TopicBinding, root: &str, card: &Value) -> Option<String> {
        let mut target = binding.clone();
        target.root_message_id = root.to_string();
        self.send_session_card_with_retry(&target, card).await
    }

    /// `sharePaneTopicToGroup`: publishes the block's live topic in `target_chat_id` and streams
    /// it there from now on; the new root's id. `None` when the group is kept for scheduled
    /// tasks, the block is busy or gone, or the root card could not be posted.
    /// `layout_override`: the layout of the new root whatever the group layout setting says (a
    /// routed block's topic is always a topic).
    pub(crate) async fn share_block_topic_to_group(
        self: &Arc<Self>,
        block_id: &str,
        target_chat_id: &str,
        target_chat_name: &str,
        grant_group_talk: bool,
        sharer_open_id: Option<&str>,
        layout_override: Option<SessionLayout>,
    ) -> Option<String> {
        if self.is_schedule_dedicated_group(target_chat_id) {
            return None;
        }
        if !self.sync.locks.wait_for_idle_and_lock(block_id, "share_topic", Some(SHARE_LOCK_TIMEOUT)).await {
            return None;
        }
        let shared = self.share_locked(block_id, target_chat_id, target_chat_name, grant_group_talk, sharer_open_id, layout_override).await;
        self.sync.locks.unlock(block_id);
        if let Some((root, flat)) = &shared {
            if *flat {
                self.bind_group_record(target_chat_id, target_chat_name, block_id).await;
            }
            self.save_topics();
            return Some(root.clone());
        }
        None
    }

    /// The share with the block's lock held: the new root and whether it is a flat group's.
    async fn share_locked(
        self: &Arc<Self>,
        block_id: &str,
        target_chat_id: &str,
        target_chat_name: &str,
        grant_group_talk: bool,
        sharer_open_id: Option<&str>,
        layout_override: Option<SessionLayout>,
    ) -> Option<(String, bool)> {
        // Callers read the binding before waiting for the block: work from the current one.
        let previous = self.topics.read().binding(block_id).cloned();
        let layout = layout_override.unwrap_or_else(|| self.session_layout_for("group"));
        if layout == SessionLayout::Flat && binding_streams_into(previous.as_ref(), target_chat_id, SessionLayout::Flat) {
            return previous.map(|p| (p.root_message_id, true));
        }
        let cfg = self.get_config();
        self.ensure_bot_identity_loaded().await;
        self.probe_group_scope_if_unknown(target_chat_id).await;
        let settings = BridgeSettings::from_config(&cfg);
        if settings.group_mention_free {
            let _ = self.bot_roster().other_bots(target_chat_id).await;
        }
        let ctx = self.block_context(block_id)?;
        let block = &ctx.block;
        let display = super::display_options_for(&cfg, block);
        let capture = self.capture(block_id)?;
        let mut ps = self.sync.pane(block_id);
        let track_a = self.read_track_a(block, display.show_thinking_process);
        // The shared topic starts afresh, as a new topic does.
        ps.transcript = None;
        let transcript = track_a.as_ref().and_then(|r| {
            super::transcript_stream_lines(
                &mut ps,
                r,
                &capture.screen_clean_lines,
                turn_state(block) == TopicActivityState::Working,
                true,
                display.show_thinking_process,
                block.foreground_group,
            )
        });
        let clean_lines = match transcript {
            Some((lines, _)) => lines,
            None => self.record_lines(&mut ps, block, &capture.screen_clean_lines, track_a.map(|r| r.lines)),
        };
        let state = turn_state(block);
        let agent_name = ctx.agent_name();
        let tab_title = ctx.tab_title();
        let workspace_name = ctx.session_label.clone();
        let display_path = ctx.display_path();
        let allow_inbound = settings.allow_inbound_control;
        let preferred = sharer_open_id.map(str::to_string).or_else(|| previous.as_ref().and_then(|p| p.notify_open_id.clone()));
        let mention = self.mention_for(preferred.as_deref(), &cfg, &settings);

        let mut root_input = TopicRootCardInput {
            agent_name: agent_name.clone(),
            tab_title: tab_title.clone(),
            workspace_name: workspace_name.clone(),
            display_path: display_path.clone(),
            activity_state: card_state(state),
            block_id: block_id.to_string(),
            layout: card_layout(layout),
            custom_title: previous.as_ref().and_then(|p| p.custom_topic_title.clone()),
            ..Default::default()
        };
        self.fill_root_card_options(&mut root_input, &cfg, "group", Some(target_chat_id));
        let root_card = card20::build_topic_root_card_object(&root_input);
        let new_root = match self.messenger().post_card(&cfg, target_chat_id, "chat_id", &root_card).await {
            Ok(id) => id,
            Err(err) => {
                warn!(chat = target_chat_id, error = %err, "failed to publish a shared topic's root card");
                return None;
            }
        };

        let mut buffer = TerminalStreamBuffer::new();
        buffer.initialize_on_bind(&clean_lines, None, false);
        let delta = buffer.ingest(&clean_lines);
        let classified = classify(&delta, display);
        let segments: Vec<String> = classified.iter().map(|s| s.text().to_string()).collect();

        let now = Utc::now();
        let mut binding = match previous.clone() {
            Some(prev) => {
                let mut b = prev;
                b.last_signature = String::new();
                b.last_segment_index = None;
                b.last_pending_prompt = None;
                b.last_mention_open_id = None;
                b.shown = None;
                b
            }
            None => {
                let mut b = TopicBinding::new(block_id, &new_root, now);
                b.binding_id = uuid::Uuid::new_v4().to_string();
                b.has_observed_foreground_agent = block_runs_agent(block).then_some(true);
                b
            }
        };
        binding.block_id = block_id.to_string();
        binding.session_id = block.session_id.clone();
        binding.root_message_id = new_root.clone();
        binding.streaming_message_id = new_root.clone();
        binding.workspace_name = workspace_name;
        binding.tab_title = tab_title.clone();
        binding.agent_name = agent_name.clone();
        binding.display_path = display_path.clone();
        binding.activity_state = state;
        binding.last_updated_at = now;
        binding.chat_id = Some(target_chat_id.to_string());
        binding.chat_type = Some("group".into());
        binding.notify_open_id = mention;
        binding.active = true;
        if let Some(prev) = previous.as_ref().filter(|p| !p.root_message_id.is_empty()) {
            let prev_layout = prev.active_layout();
            binding.record_root_thread(&prev.root_message_id, prev.chat_id.as_deref(), prev.chat_type.as_deref(), prev_layout);
        }
        binding.record_root_thread(&new_root, Some(target_chat_id), Some("group"), layout);
        ps.last_observed_turn_text = Some(segments.join("\u{1E}"));

        let timing = self.sync.timing();
        let initial_count = if classified.is_empty() { 1 } else { classified.len().min(timing.max_new_replies_per_pass) };
        for idx in 0..initial_count {
            let segment = classified.get(idx);
            let text = segment.map(|s| s.text().to_string()).unwrap_or_default();
            let sealed = idx + 1 < segments.len();
            let seg = SegmentCard {
                agent_name: &agent_name,
                tab_title: &tab_title,
                display_path: &display_path,
                state: if sealed { TopicActivityState::Done } else { state },
                text: &text,
                index: idx + 1,
                sealed,
                pending_prompt: None,
                block_id,
                allow_inbound,
                mention: None,
                footer: None,
                question: None,
            };
            let sig = seg.signature();
            let card = seg.card(display, segment);
            let Some(reply) = self.send_session_card_with_retry(&binding, &card).await else { break };
            buffer.segment_card_ids.push(reply.clone());
            buffer.record_sent_payload(&sig, &reply, sealed);
            binding.append_historical_card_id(&reply);
            binding.streaming_message_id = reply;
            binding.apply_tail_state(&sig, (idx + 1) as i64, None, None);
            self.record_exit_cache(block_id, &text);
        }
        ps.buffer = Some(buffer);
        ps.last_patch_time = Some(Utc::now());
        ps.last_synced = None;
        self.sync.put_pane(block_id, ps);
        {
            let mut topics = self.topics.write();
            topics.clear_exited_root_message_ids(&[new_root.as_str()]);
            topics.set_binding(binding.clone());
            topics.flush();
        }

        if grant_group_talk {
            let removed_ids: Vec<String> = self
                .grants
                .read()
                .grants()
                .iter()
                .filter(|g| g.grantee_open_id == "*" && g.scope == FeishuCollaboratorScope::Topic && g.block_id.as_deref() == Some(block_id))
                .map(|g| g.id.clone())
                .collect();
            let grant = NewGrant::new("*", target_chat_name, FeishuCollaboratorScope::Topic)
                .chat(target_chat_id)
                .root_message(new_root.clone())
                .block(block_id)
                .build();
            self.grants.write().apply(&GrantChanges { removed_ids, added: vec![grant] });
            self.grants_revision.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }

        if let Some(prev_root) = previous.as_ref().map(|p| p.root_message_id.clone()).filter(|r| !r.is_empty() && *r != new_root) {
            let body = format!(
                "<font color='grey'>{}</font>",
                card20::escape_markdown_inline(&fugue_conversations::lf!("Live terminal streaming has been shared and bound to group \"%@\".", target_chat_name))
            );
            let note = card20::build_launcher_status_card_object(
                &format!("📤 {}", fugue_conversations::i18n::l("Topic Migrated to Group")),
                &fugue_conversations::i18n::l("Shared"),
                "blue",
                card20::DEFAULT_STATUS_SUBTITLE,
                &body,
                None,
                card20::MAX_HEADER_TITLE_LENGTH,
            );
            self.send_card_to_root(&binding, &prev_root, &note).await;
        }
        Some((new_root, layout == SessionLayout::Flat))
    }
}
