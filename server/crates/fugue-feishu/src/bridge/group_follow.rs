//! A flat group follows its terminal tab's agent conversation into the tab that resumes it.
//!
//! While a bound tab runs an agent, reconciliation records the conversation on the group's
//! binding (`GroupBinding::agent_session_key`), from evidence tied to the tab's own processes
//! (`TrackASource::resumed_session_key`). When the tab closes or is gone:
//! - a live tab with no group of its own that already runs the same conversation gets the group
//!   at once (the old tab closed after the new one resumed it);
//! - otherwise the binding is kept as detached (`topics::detached`) for up to a day, and the
//!   first tab that runs the conversation takes it: in `create_topic` (so the revived topic
//!   continues in the group's flat root) or in reconciliation (so it works without
//!   auto-binding). A record is taken once, so of two tabs resuming the conversation only one
//!   gets the group.
//!
//! A group whose tab is still alive never moves; an explicit unbind (`/unbind`, the tab menu)
//! writes no record and voids any; binding the group to any tab voids it too.

use super::*;

/// How long a lookup of a live block's conversation is reused by reconciliation (a new lookup
/// happens sooner when the block's foreground process changed).
pub(super) const SESSION_PROBE_INTERVAL_SECS: i64 = 3;

/// A block's last conversation lookup.
#[derive(Debug, Clone)]
pub(super) struct SessionProbe {
    pid: i32,
    foreground_group: i32,
    at: DateTime<Utc>,
    key: Option<String>,
}

/// What became of the flat group binding of a tab that closed.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum ClosedGroupRelease {
    /// A live tab already runs the closed tab's conversation: the group is bound there now.
    Followed(GroupBinding),
    /// Released; the group waits for the conversation to resume in another tab.
    Detached,
    /// Released (the conversation is unknown, or groups are not flat).
    Released,
}

/// The body of the "Terminal Tab Closed" notice for `released`.
pub(super) fn closed_tab_notice_body(released: &ClosedGroupRelease) -> String {
    let closed = l("The terminal tab bound to this group has closed, so the group is no longer bound. Your next message starts a new session.");
    match released {
        ClosedGroupRelease::Detached => {
            format!("{closed}\n{}", l("Resume its agent session in another tab within 24 hours and this group follows it; send /unbind to stop."))
        }
        _ => closed,
    }
}

impl FeishuService {
    /// The block's conversation (`resumed_session_key_of`), reusing the last lookup for
    /// `SESSION_PROBE_INTERVAL_SECS` unless the block's processes changed.
    fn probed_session_key(&self, block: &BlockSnapshot, now: DateTime<Utc>) -> Option<String> {
        if let Some(probe) = self.groups.session_probes.lock().get(&block.block_id) {
            let fresh = now >= probe.at && now - probe.at < ChronoDuration::seconds(SESSION_PROBE_INTERVAL_SECS);
            if fresh && probe.pid == block.pid && probe.foreground_group == block.foreground_group {
                return probe.key.clone();
            }
        }
        let key = self.resumed_session_key_of(block);
        let probe = SessionProbe { pid: block.pid, foreground_group: block.foreground_group, at: now, key: key.clone() };
        self.groups.session_probes.lock().insert(block.block_id.clone(), probe);
        key
    }

    /// Records on each live group binding the conversation its terminal runs (written only when
    /// it changes; kept when the agent exits), for the group to follow once the terminal closes,
    /// and whether its agent has a setup of its own, for a message that comes when it has exited.
    pub(super) fn note_bound_sessions(&self, groups: &[GroupBinding], live: &[LiveBlock], now: DateTime<Utc>) {
        for group in groups {
            let Some(bound) = live.iter().find(|b| b.block.block_id == group.block_id) else { continue };
            if let Some((own_setup, command)) = self.agent_setup(&bound.block) {
                let mut topics = self.topics.write();
                topics.update_group_binding(&group.chat_id, |g| {
                    if g.block_id == group.block_id {
                        g.agent_own_setup = Some(own_setup);
                        g.agent_command_id = command.clone();
                    }
                });
                // Its topic, too: an agent that does nothing until it exits is not synced before.
                topics.update_binding(&group.block_id, |topic| (topic.agent_own_setup, topic.agent_command_id) = (Some(own_setup), command));
            }
            let Some(key) = self.probed_session_key(&bound.block, now) else { continue };
            if group.agent_session_key.as_deref() == Some(key.as_str()) {
                continue;
            }
            self.topics.write().update_group_binding(&group.chat_id, |g| {
                if g.block_id == group.block_id {
                    g.agent_session_key = Some(key);
                }
            });
        }
    }

    /// Releases `group`, whose tab closed or is gone; None when the group was rebound meanwhile
    /// (checked under the write lock). With flat groups and the tab's conversation known, the
    /// group moves at once to a live tab already running that conversation, else it waits for the
    /// conversation to resume (`topics::detached`).
    pub(super) fn release_closed_group_binding(&self, group: &GroupBinding, now: DateTime<Utc>) -> Option<ClosedGroupRelease> {
        let removed = {
            let mut topics = self.topics.write();
            if topics.group_binding_for_chat(&group.chat_id).is_some_and(|current| current.block_id == group.block_id) {
                topics.remove_group_binding(&group.chat_id)
            } else {
                None
            }
        }?;
        self.groups.seen_live_blocks.lock().remove(&removed.block_id);
        self.groups.restored_from_blocks.lock().remove(&removed.block_id);
        self.groups.mention_required_notified.lock().remove(&removed.chat_id);
        let flat = BridgeSettings::from_config(&self.get_config()).group_session_layout == GroupLayout::Flat;
        // Only the conversation recorded from the tab's own processes: a topic's key can be a
        // project's newest log, which another live tab in the same folder may be running.
        let key = removed.agent_session_key.clone().filter(|k| flat && !k.trim().is_empty());
        let Some(key) = key else {
            self.save_topics();
            return Some(ClosedGroupRelease::Released);
        };
        if let Some(next) = self.hand_over_to_resumed_tab(&removed, &key) {
            return Some(ClosedGroupRelease::Followed(next));
        }
        self.topics.write().detach_group_binding(removed.clone(), &key, now);
        info!(chat = %removed.chat_id, block = %removed.block_id, session = %key, "a closed tab's group waits for its conversation to resume in another tab");
        Some(ClosedGroupRelease::Detached)
    }

    /// The group just released from `removed`'s closed tab moves to the first live tab (in
    /// `live_blocks` order) with no group of its own that runs conversation `key`.
    fn hand_over_to_resumed_tab(&self, removed: &GroupBinding, key: &str) -> Option<GroupBinding> {
        for candidate in self.live_blocks() {
            let id = candidate.block.block_id.as_str();
            if id == removed.block_id || self.topics.read().group_binding_for_block(id).is_some() || self.is_schedule_run_block(id) {
                continue;
            }
            if self.resumed_session_key_of(&candidate.block).as_deref() != Some(key) {
                continue;
            }
            let mut next = removed.clone();
            next.block_id = id.to_string();
            if self.topics.write().attach_group_binding(next.clone()) {
                self.note_group_followed(&next, key);
                return Some(next);
            }
        }
        None
    }

    /// `create_topic`'s half: the group waiting for the conversation `block` runs binds to
    /// `block`; the binding made.
    pub(crate) fn follow_resumed_session(&self, block: &BlockSnapshot, now: DateTime<Utc>) -> Option<GroupBinding> {
        {
            let topics = self.topics.read();
            if !topics.has_detached_group_bindings() || topics.group_binding_for_block(&block.block_id).is_some() {
                return None;
            }
        }
        if self.is_schedule_run_block(&block.block_id) {
            return None;
        }
        let key = self.resumed_session_key_of(block)?;
        self.take_detached_group_binding_for(&key, &block.block_id, now)
    }

    /// Reconciliation's half: binds each group waiting for a conversation to a live tab now
    /// running it (each tab looked up at most every `SESSION_PROBE_INTERVAL_SECS`), and brings
    /// the tab's output into the group.
    pub(super) async fn follow_resumed_sessions(self: &Arc<Self>, live: &[LiveBlock], now: DateTime<Utc>) {
        if !self.topics.read().has_detached_group_bindings() {
            return;
        }
        self.topics.write().prune_detached_group_bindings(now);
        if BridgeSettings::from_config(&self.get_config()).group_session_layout != GroupLayout::Flat {
            return;
        }
        for candidate in live {
            let waiting: HashSet<String> =
                self.topics.read().detached_group_bindings().values().filter_map(|r| r.session_key().map(str::to_string)).collect();
            if waiting.is_empty() {
                return;
            }
            let id = candidate.block.block_id.as_str();
            if self.topics.read().group_binding_for_block(id).is_some() || self.is_schedule_run_block(id) {
                continue;
            }
            let Some(key) = self.probed_session_key(&candidate.block, now).filter(|k| waiting.contains(k)) else { continue };
            if let Some(next) = self.take_detached_group_binding_for(&key, id, now) {
                self.post_group_follow_notice(&next).await;
                self.bring_followed_topic_into_group(&next).await;
            }
        }
    }

    /// Takes the group waiting for conversation `key` for `block_id` (never from an old block
    /// that is alive).
    fn take_detached_group_binding_for(&self, key: &str, block_id: &str, now: DateTime<Utc>) -> Option<GroupBinding> {
        // Liveness is looked up before taking the store's lock.
        let old_blocks: Vec<String> = self.topics.read().detached_group_bindings().values().map(|r| r.binding.block_id.clone()).collect();
        let alive: HashSet<String> =
            old_blocks.into_iter().filter(|b| self.bridge.get_block(b).is_some_and(|block| block.exited.is_none())).collect();
        let next = self.topics.write().take_detached_group_binding(key, block_id, now, &|b| alive.contains(b))?;
        self.note_group_followed(&next, key);
        Some(next)
    }

    fn note_group_followed(&self, next: &GroupBinding, key: &str) {
        self.groups.seen_live_blocks.lock().insert(next.block_id.clone());
        self.groups.mention_required_notified.lock().remove(&next.chat_id);
        info!(chat = %next.chat_id, block = %next.block_id, session = %key, "a flat group followed its conversation into the tab that resumed it");
    }

    /// Whether the block runs a scheduled task (its topic is the scheduler's).
    pub(crate) fn is_schedule_run_block(&self, block_id: &str) -> bool {
        self.schedules.get().is_some_and(|rt| {
            rt.host.silent_run_blocks().iter().any(|b| b == block_id) || rt.engine.active_runs().iter().any(|r| r.pane_id.as_deref() == Some(block_id))
        })
    }

    /// Tells the group it is now bound to the tab that resumed its conversation.
    pub(crate) async fn post_group_follow_notice(&self, group: &GroupBinding) {
        let display = self.live_block(&group.block_id).map(|b| b.display_name()).unwrap_or_else(|| l("Terminal Tab"));
        let body = l("This group's agent session resumed in this terminal tab, so the group is now bound to it.");
        self.post_group_notice(
            &group.chat_id,
            &format!("📌 {}", l("Group Follows Resumed Session")),
            &l("Bound"),
            &format!("**{}**\n<font color='grey'>{}</font>", card20::escape_markdown_inline(&display), card20::escape_markdown_inline(&body)),
        )
        .await;
    }

    /// Brings the output of the tab a group followed into the group: a topic opened now (a
    /// revived one continues in the group's flat root), or the tab's topic shared into the group
    /// when it streams elsewhere.
    pub(super) async fn bring_followed_topic_into_group(self: &Arc<Self>, group: &GroupBinding) {
        let Some(block) = self.bridge.get_block(&group.block_id).filter(|b| b.exited.is_none()) else { return };
        if !block_runs_agent(&block) {
            return;
        }
        let current = self.topics.read().binding(&group.block_id).cloned();
        match current {
            None => {
                let cfg = self.get_config();
                let settings = BridgeSettings::from_config(&cfg);
                if !self.may_create_topic(&group.block_id, &cfg, &settings) {
                    return;
                }
                let Some(ctx) = self.block_context(&group.block_id) else { return };
                if let Err(err) = self.sync_block(&ctx, false, true).await {
                    warn!(block = %group.block_id, error = %err, "could not open the topic of a tab its group followed");
                }
                self.save_topics();
            }
            Some(binding) if !binding_streams_into(Some(&binding), &group.chat_id, self.session_layout_for("group")) => {
                self.share_block_topic_to_group(&group.block_id, &group.chat_id, &group.chat_name, false, None, None).await;
            }
            Some(_) => {}
        }
    }
}
