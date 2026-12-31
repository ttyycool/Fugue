//! Flat groups follow their session's name: a port of `scheduleFlatGroupAutoRenames`,
//! `followSessionName` and `isPermanentGroupRenameFailure` of `FeishuBridgeSyncEngine`
//! (Sources/Fugue/FeishuBridgeSyncEngine.swift).
//!
//! With groups in the flat layout, a group bound
//! to a tab takes the name of the session that streams into it, once a new name has held for
//! `NAME_STABLE_FOR`. The first look only records both names; a group a member renamed in the
//! meantime keeps its name for good, and so does one the bot may not rename (it is told once).

use fugue_conversations::text::truncate_inline;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use chrono::{DateTime, Duration as ChronoDuration, Utc};
use parking_lot::Mutex;
use tracing::{info, warn};

use super::settings::{BridgeSettings, GroupLayout};
use super::topics::{GroupBinding, SessionLayout};
use crate::card20;
use crate::im_groups::api_error_codes;
use crate::FeishuService;
use fugue_conversations::i18n::l;

/// Feishu's limit on group names.
pub const MAX_GROUP_NAME_LENGTH: usize = 60;
/// The shortest gap between two renames of one group (seconds).
pub const RENAME_COOLDOWN: i64 = 30;
/// The wait after a failed attempt (seconds).
pub const RENAME_RETRY_DELAY: i64 = 60;
/// How long a new session name must hold before the group takes it (seconds), so passing titles
/// (an agent starting up, say) don't each rename the group and post a system message.
pub const NAME_STABLE_FOR: i64 = 10;
/// Failed attempts after which a session name is given up until the next one.
pub const MAX_RENAME_ATTEMPTS: u32 = 5;

/// Feishu errors for a missing app scope (99991672, 99991679) and for an operator that is neither
/// the group's owner nor an admin (232002, 232016, 232017).
pub const PERMISSION_ERROR_CODES: [i64; 5] = [99991672, 99991679, 232002, 232016, 232017];

/// `isPermanentGroupRenameFailure`: missing scopes and missing group rights won't fix themselves
/// (those codes, or HTTP 403); anything else is retried.
pub fn is_permanent_rename_failure(err: &anyhow::Error) -> bool {
    let (http, code) = api_error_codes(err);
    code.is_some_and(|c| PERMISSION_ERROR_CODES.contains(&c)) || http == Some(403)
}

#[derive(Default)]
struct RenameInner {
    /// A new session name per chat and since when it holds.
    pending_since: HashMap<String, (String, DateTime<Utc>)>,
    in_flight: HashSet<String>,
    retry_after: HashMap<String, DateTime<Utc>>,
    /// Failed attempts at one name per chat.
    failures: HashMap<String, (String, u32)>,
}

/// The renaming state per group (`groupNamePendingSince`, `groupRenamesInFlight`,
/// `groupRenameRetryAfter`, `groupRenameFailures`).
#[derive(Default)]
pub struct GroupRenameState {
    inner: Mutex<RenameInner>,
}

impl GroupRenameState {
    /// Whether a rename of any group is still running.
    pub fn has_renames_in_flight(&self) -> bool {
        !self.inner.lock().in_flight.is_empty()
    }

    /// Forgets the timers and failures (the bridge stopped or switched bots).
    pub fn reset(&self) {
        let mut inner = self.inner.lock();
        inner.pending_since.clear();
        inner.retry_after.clear();
        inner.failures.clear();
    }
}

/// `isFlatGroupAutoRenameActive`: groups use the flat layout. (Renaming was a setting of its own,
/// `auto_rename_flat_groups`; it is always on now, whatever is stored for that key.)
fn is_active(settings: &BridgeSettings) -> bool {
    settings.group_session_layout == GroupLayout::Flat
}

impl FeishuService {
    /// The session name a flat group would take: its tab's session name, while the tab streams
    /// into that group with the flat layout.
    fn flat_group_session_name(&self, group: &GroupBinding) -> Option<String> {
        let topics = self.topics.read();
        let binding = topics.binding(&group.block_id)?;
        let streams_here = binding.chat_id_for_root(&binding.root_message_id) == Some(group.chat_id.as_str())
            && binding.active_layout() == SessionLayout::Flat;
        if !streams_here {
            return None;
        }
        Some(truncate_inline(
            &card20::session_display_name(&binding.tab_title, &binding.workspace_name, &binding.agent_name),
            MAX_GROUP_NAME_LENGTH,
        ))
    }

    /// `scheduleFlatGroupAutoRenames`: starts renaming each flat group whose session name has
    /// changed since auto-renaming last looked. Runs once per sync pass.
    pub(crate) fn schedule_flat_group_auto_renames(self: &Arc<Self>, now: DateTime<Utc>) {
        for (group, name) in self.groups_to_rename(now) {
            let service = Arc::clone(self);
            tokio::spawn(async move {
                service.follow_session_name(&name, &group, now).await;
                service.group_renames.inner.lock().in_flight.remove(&group.chat_id);
            });
        }
    }

    /// The groups a pass at `now` starts renaming, with the name each follows; each is marked in
    /// flight. The caller runs `follow_session_name` for them and clears the mark.
    pub(crate) fn groups_to_rename(&self, now: DateTime<Utc>) -> Vec<(GroupBinding, String)> {
        let cfg = self.get_config();
        if !cfg.enabled || !is_active(&BridgeSettings::from_config(&cfg)) {
            return Vec::new();
        }
        let groups: Vec<GroupBinding> = self
            .topics
            .read()
            .group_bindings()
            .values()
            .filter(|g| g.auto_rename_stopped != Some(true))
            .cloned()
            .collect();
        let mut started = Vec::new();
        for group in groups {
            let Some(name) = self.flat_group_session_name(&group) else { continue };
            let mut inner = self.group_renames.inner.lock();
            if name.is_empty() || Some(&name) == group.observed_session_name.as_ref() {
                inner.pending_since.remove(&group.chat_id);
                continue;
            }
            if group.observed_session_name.is_some() {
                // The clock for a new name runs during the cooldown too.
                if inner.pending_since.get(&group.chat_id).map(|(n, _)| n) != Some(&name) {
                    inner.pending_since.insert(group.chat_id.clone(), (name.clone(), now));
                }
                let Some((_, since)) = inner.pending_since.get(&group.chat_id) else { continue };
                if now - *since < ChronoDuration::seconds(NAME_STABLE_FOR) {
                    continue;
                }
            }
            if inner.in_flight.contains(&group.chat_id) || inner.retry_after.get(&group.chat_id).is_some_and(|at| *at > now) {
                continue;
            }
            inner.in_flight.insert(group.chat_id.clone());
            drop(inner);
            started.push((group, name));
        }
        started
    }

    /// The group's binding while it is still the one being renamed (same block, renaming on).
    fn current_rename_target(&self, group: &GroupBinding) -> Option<GroupBinding> {
        if !is_active(&BridgeSettings::from_config(&self.get_config())) {
            return None;
        }
        let topics = self.topics.read();
        let current = topics.group_binding_for_chat(&group.chat_id)?;
        (current.block_id == group.block_id && current.auto_rename_stopped != Some(true)).then(|| current.clone())
    }

    /// `followSessionName`: renames the group to `name` unless a member renamed it, records what
    /// both names are, and handles failures (retry, give the name up, or stop for good).
    pub(crate) async fn follow_session_name(&self, name: &str, group: &GroupBinding, now: DateTime<Utc>) {
        let cfg = self.get_config();
        let chat = group.chat_id.clone();
        let messenger = self.messenger();
        let result: anyhow::Result<()> = async {
            let live_name = messenger.fetch_chat_name(&cfg, &chat).await?;
            let Some(current) = self.current_rename_target(group) else { return Ok(()) };
            if current.observed_session_name.is_none() {
                // First look: remember what both names are now; later session names rename the group.
                self.topics.write().update_group_binding(&chat, |g| {
                    g.observed_session_name = Some(name.to_string());
                    g.expected_chat_name = Some(live_name.clone());
                    if !live_name.is_empty() {
                        g.chat_name = live_name.clone();
                    }
                });
                return Ok(());
            }
            if let Some(expected) = current.expected_chat_name.as_deref() {
                if live_name != expected && live_name != name {
                    // A member renamed the group: their name stays and auto-renaming stops here.
                    self.topics.write().update_group_binding(&chat, |g| {
                        g.auto_rename_stopped = Some(true);
                        g.chat_name = live_name.clone();
                    });
                    info!(chat = %chat, "the group was renamed in Feishu; no longer following its session name");
                    return Ok(());
                }
            }
            if live_name != name {
                messenger.update_chat_name(&cfg, &chat, name).await?;
            }
            {
                let mut inner = self.group_renames.inner.lock();
                inner.failures.remove(&chat);
                inner.pending_since.remove(&chat);
            }
            if self.current_rename_target(group).is_none() {
                return Ok(());
            }
            self.topics.write().update_group_binding(&chat, |g| {
                g.observed_session_name = Some(name.to_string());
                g.expected_chat_name = Some(name.to_string());
                g.chat_name = name.to_string();
            });
            self.group_renames.inner.lock().retry_after.insert(chat.clone(), now + ChronoDuration::seconds(RENAME_COOLDOWN));
            Ok(())
        }
        .await;
        let Err(err) = result else {
            self.save_topics();
            return;
        };
        if !is_permanent_rename_failure(&err) {
            let gave_up = {
                let mut inner = self.group_renames.inner.lock();
                let attempts = match inner.failures.get(&chat) {
                    Some((failed, count)) if failed == name => count + 1,
                    _ => 1,
                };
                inner.retry_after.insert(chat.clone(), now + ChronoDuration::seconds(RENAME_RETRY_DELAY));
                if attempts >= MAX_RENAME_ATTEMPTS {
                    // Give this name up; the next session name tries again.
                    inner.failures.remove(&chat);
                    inner.pending_since.remove(&chat);
                    warn!(chat = %chat, attempts, error = %err, "gave up renaming a Feishu group");
                    true
                } else {
                    inner.failures.insert(chat.clone(), (name.to_string(), attempts));
                    warn!(chat = %chat, error = %err, "renaming a Feishu group failed; will retry");
                    false
                }
            };
            if gave_up && self.current_rename_target(group).is_some_and(|g| g.observed_session_name.is_some()) {
                self.topics.write().update_group_binding(&chat, |g| g.observed_session_name = Some(name.to_string()));
                self.save_topics();
            }
            return;
        }
        if self.current_rename_target(group).is_none() {
            return;
        }
        self.topics.write().update_group_binding(&chat, |g| g.auto_rename_stopped = Some(true));
        self.save_topics();
        warn!(chat = %chat, error = %err, "the bot may not rename a Feishu group");
        let card = card20::build_launcher_status_card_object(
            &format!("🏷 {}", l("Cannot Rename This Group")),
            &l("Auto-Rename Off"),
            "neutral",
            card20::DEFAULT_STATUS_SUBTITLE,
            &l("The bot may not change this group's name, so it stops following the session name here. Give the app the im:chat:update and im:chat:operate_as_owner scopes in the Feishu console; for a group Fugue did not create, also let all members edit group info or make the bot a group admin."),
            None,
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        if let Err(err) = messenger.post_card(&cfg, &chat, "chat_id", &card).await {
            warn!(chat = %chat, error = %err, "failed to tell a Feishu group it is no longer renamed");
        }
    }
}

#[cfg(test)]
#[path = "group_rename_tests.rs"]
mod tests;
