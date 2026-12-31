//! Groups in fugue-server: flat groups bound to one terminal (`/bind`, `/unbind`, the bind
//! picker, messages going straight to the bound terminal, the agent started again there, the
//! group released when its terminal closes), the multi-bot mention rules (`/primary`, the
//! group's other bots, mention-free messages) and the tab menu's binding RPCs
//! (`feishu.groups.*`). Ports of `FeishuBridgeGroupBinding.swift`, the flat-group and mention
//! parts of `FeishuBridgeAuthorization.swift` and `reconcileGroupBindings` of
//! `FeishuBridgeSyncEngine.swift`, driven by the server's blocks.
//!
//! Differences from the app: a terminal "runs an agent" when the server names one (contract
//! C1); an idle shell is the block's foreground process group being its shell's; the agent is
//! started again by typing the command `agent.launch` builds (`dry_run`) for the agent the
//! block ran last (the app also reopened a restored conversation whose resume failed, which
//! the server does not track).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use fugue_protocol::BlockSnapshot;
use futures_util::FutureExt;
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use tracing::{info, warn};

use super::auth::{self, FeishuAuthSettings};
use super::group_mentions::{takes_unmentioned_message, FeishuGroupBotRoster, ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE};
use super::launcher::inline_response;
use super::proactive::normalize_block_id;
use super::settings::{BridgeSettings, GroupLayout};
use super::slash::{self, PrimaryBotCommand};
use super::sync::share::binding_streams_into;
use super::sync::{block_runs_agent, NewTopic};
use super::topics::{GroupBinding, SessionLayout, TopicBinding};
use crate::card20::{self, LauncherOption, TopicRootCardInput};
use crate::im::FeishuDiscoveredChat;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use crate::FeishuService;
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use fugue_conversations::own_command::OwnCommandError;
use fugue_schedules::model::AgentActivityState as CardState;
use fugue_schedules::types::LauncherAgent;

#[path = "group_follow.rs"]
mod follow;
use follow::ClosedGroupRelease;

/// The feature string: the server runs flat groups, `/bind`, `/unbind`, `/primary` and the
/// mention rules, and answers `feishu.groups.*`.
pub const FEATURE: &str = "feishu_groups.v1";
/// The feature string: `session.create`, `window.new` and `block.split` accept
/// `restored_from_block_id` to carry flat group bindings across restarts, and pre-restart
/// bindings wait through batched restores before reconciliation drops them.
pub const REBIND_FEATURE: &str = "feishu_groups.rebind.v1";

/// How long pre-restart group bindings (whose blocks were never seen alive in this server run)
/// are spared once restore evidence arrives (Mac app connection or restored tabs), so multi-batch
/// restores finish before `reconcile_group_bindings` releases genuinely un-restored tabs.
pub(crate) const RESTORE_GRACE_SECS: i64 = 30;
/// Fallback cap for pre-restart group bindings when no Terminal app connects and no restore RPC
/// arrives (e.g. ADE-only, headless, or remote servers). 15 minutes covers slow Mac reboots and
/// delayed Terminal launches while ensuring orphaned bindings release instead of staying stuck.
pub(crate) const RESTORE_GRACE_NO_APP_CAP_SECS: i64 = 15 * 60;

/// `mentionFreeNoticeInterval`.
const MENTION_FREE_NOTICE_INTERVAL: Duration = Duration::from_secs(120);
/// `agentWrapperStartupWindow`: a script under a shell's name this soon after a launch was
/// typed is most likely the agent's wrapper still starting.
const AGENT_WRAPPER_STARTUP_WINDOW: Duration = Duration::from_secs(120);
/// How long a block waits for an operation on it (`inboundPaneLockTimeout`).
const BLOCK_LOCK_TIMEOUT: Duration = Duration::from_secs(5);
/// `interactiveShellNames`, with the Windows shells.
const INTERACTIVE_SHELLS: [&str; 13] = ["zsh", "bash", "sh", "fish", "nushell", "nu", "tcsh", "csh", "ksh", "dash", "pwsh", "powershell", "cmd"];

/// How long `GroupState::mention_required_notified` is tracked: once per `(block_id, bound_at, other_bot_keys)`
/// binding snapshot (independent of `mention_free_notices`).
#[derive(Debug, Clone, PartialEq, Eq)]
struct MentionRequiredNoticeKey {
    block_id: String,
    bound_at: DateTime<Utc>,
    other_bots: Vec<String>,
}

/// The groups' state in the service.
#[derive(Default)]
pub struct GroupState {
    roster: OnceLock<FeishuGroupBotRoster>,
    /// `hasGroupAllMessageScope`: whether the app may read every group message.
    group_scope: RwLock<Option<bool>>,
    /// `mentionFreeNoticeSentAt` by `chat|sender` (for agent-not-running / starting / restoring notices).
    mention_free_notices: Mutex<HashMap<String, Instant>>,
    /// Per bound chat, the `(block_id, bound_at, other_bots)` snapshot for which a one-time
    /// "Mention Required" notice was already sent (separate from `mention_free_notices`).
    mention_required_notified: Mutex<HashMap<String, MentionRequiredNoticeKey>>,
    /// When an agent's launch was last typed into a block (`firstPromptInputSentAt`).
    launch_typed_at: Mutex<HashMap<String, Instant>>,
    /// Blocks seen alive (or bound/migrated to) during this server run. A binding whose block is
    /// in this set belonged to a live tab that closed, so reconciliation releases it at once; a
    /// binding outside this set was loaded from disk before restart and gets the restore grace.
    seen_live_blocks: Mutex<HashSet<String>>,
    /// Deadline until which never-seen pre-restart group bindings are spared during restore.
    /// `None` until restore evidence arrives (`note_restored_block` or Mac app subscription).
    restore_grace_until: Mutex<Option<DateTime<Utc>>>,
    /// First time pre-restart bindings were checked without any restore evidence yet, used to cap
    /// the no-App wait at `RESTORE_GRACE_NO_APP_CAP_SECS`.
    restore_wait_started_at: Mutex<Option<DateTime<Utc>>>,
    /// `new_block_id -> old_block_id` for blocks created with `restored_from_block_id`.
    restored_from_blocks: Mutex<HashMap<String, String>>,
    /// The last lookup of each live block's agent conversation, so reconciliation looks again at
    /// most every `follow::SESSION_PROBE_INTERVAL_SECS` (`follow`).
    session_probes: Mutex<HashMap<String, follow::SessionProbe>>,
}

impl GroupState {
    /// Forgets the group-messages scope and the groups' bots (a bot switch, a new connection).
    pub fn reset(&self) {
        *self.group_scope.write() = None;
        self.reset_roster();
    }

    /// Forgets only the cached per-group bot rosters (e.g. once this bot's own identity arrives).
    pub fn reset_roster(&self) {
        if let Some(roster) = self.roster.get() {
            roster.reset();
        }
    }

    #[cfg(test)]
    pub(crate) fn clear_mention_free_notices_for_test(&self) {
        self.mention_free_notices.lock().clear();
    }

    #[cfg(test)]
    pub(crate) fn seen_live_blocks_len_for_test(&self) -> usize {
        self.seen_live_blocks.lock().len()
    }
}

/// What a group message starts in a bound terminal with no agent (`RelaunchOutcome`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RelaunchOutcome {
    Started,
    /// The terminal's foreground program is something other than an idle shell or an agent.
    Busy(String),
    /// An agent launch typed moments ago has not taken over the terminal yet.
    Starting,
    /// Another operation held the terminal, so nothing was typed.
    BlockBusy,
    Failed,
    /// The terminal's agent is for the user to start again: nothing was typed.
    ByHand(ReopenByHand),
    /// The registered command its agent ran on does not check out: nothing was typed.
    CommandRefused(OwnCommandError),
}

/// An agent that has exited and that Fugue does not start again: it ran with an account or
/// settings of its own, or nobody knows with which. One Fugue starts has the usual ones, and a
/// message handed to it would go to another account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReopenByHand {
    agent: String,
    /// The arguments that reopen its conversation, when that is known.
    resume: Option<String>,
    /// It is known to have had a setup of its own.
    known: bool,
}

impl ReopenByHand {
    /// To a group whose message stays undelivered for it.
    fn not_delivered(&self) -> String {
        let why = if self.known {
            lf!("This message was not delivered. This tab's previous %@ was started with its own launcher or settings, so Fugue does not reopen it.", self.agent.as_str())
        } else {
            lf!("This message was not delivered. Fugue cannot tell which account or settings this tab's previous %@ was started with, so it does not reopen it.", self.agent.as_str())
        };
        let how = match &self.resume {
            Some(resume) => lf!("Reopen it in the terminal the way you started it, adding `%@`, then send your message again. Send /new to start a new conversation with the usual launch command instead.", resume.as_str()),
            None => l("Start it in the terminal the way you started it, then send your message again. Send /new to start a new conversation with the usual launch command instead."),
        };
        format!("{why}\n{how}")
    }

    /// To a group bound to its terminal.
    fn on_binding(&self) -> String {
        let why = if self.known {
            lf!("No agent is running in this tab. Its previous %@ was started with its own launcher or settings, so Fugue does not reopen it.", self.agent.as_str())
        } else {
            lf!("No agent is running in this tab. Fugue cannot tell which account or settings its previous %@ was started with, so it does not reopen it.", self.agent.as_str())
        };
        let how = match &self.resume {
            Some(resume) => lf!("Reopen it in the terminal the way you started it, adding `%@`; until then, messages sent here are not delivered. Send /new to start a new conversation with the usual launch command instead.", resume.as_str()),
            None => l("Start it in the terminal the way you started it; until then, messages sent here are not delivered. Send /new to start a new conversation with the usual launch command instead."),
        };
        format!("{why}\n{how}")
    }
}

/// `/new` or `/clear`: the user asks for a new conversation, with the usual launch command.
fn asks_for_a_new_conversation(message: &str) -> bool {
    let command = message.split_whitespace().next().unwrap_or_default();
    ["/new", "/clear"].iter().any(|c| command.eq_ignore_ascii_case(c))
}

/// `flatGroupTarget`'s answer: the group's binding, and whether the message @mentions the bot
/// or replies to a card of the group's terminal.
#[derive(Debug, Clone)]
struct FlatTarget {
    group: Option<GroupBinding>,
    mentioned: bool,
    replied_to_tab: bool,
}

/// `isAgentRunningInForeground`'s shell half: the block shows its shell's prompt.
pub(crate) fn is_interactive_shell(block: &BlockSnapshot) -> bool {
    let program = block.program_name.trim().trim_end_matches(".exe").to_lowercase();
    let program = program.rsplit(['/', '\\']).next().unwrap_or("").trim_start_matches('-').to_string();
    block.pid > 0 && INTERACTIVE_SHELLS.contains(&program.as_str())
}

/// The shell itself holds the terminal (not a script running under its name). Platforms that
/// report no foreground group count as the shell.
pub(crate) fn shell_in_foreground(block: &BlockSnapshot) -> bool {
    block.foreground_group <= 0 || block.foreground_group == block.pid
}

/// `paneDisplayName`: the tab's label, the terminal's label or title, the session's name.
pub(crate) fn block_display_name(block: &BlockSnapshot, window_label: &str, session_label: &str) -> String {
    [window_label, block.label.as_deref().unwrap_or(""), block.title.as_str(), session_label]
        .into_iter()
        .map(str::trim)
        .find(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| l("Terminal Tab"))
}

/// A launcher agent from an agent's display name (`CodingAgent.detect(text:)`).
fn launcher_agent_named(name: &str) -> Option<LauncherAgent> {
    fugue_conversations::agent_relay::AgentRelayHarness::from_agent_name(name).and_then(|h| LauncherAgent::parse(h.agent_id()))
}

/// One live terminal with its names (`bindablePanes`' entries).
#[derive(Debug, Clone)]
pub(crate) struct LiveBlock {
    pub block: BlockSnapshot,
    pub session_label: String,
    pub window_label: String,
}

impl LiveBlock {
    pub fn display_name(&self) -> String {
        block_display_name(&self.block, &self.window_label, &self.session_label)
    }
}

impl FeishuService {
    // MARK: - Mention rules

    /// Which other bots each group has (`groupBotRoster`), looked up through the messenger.
    pub(crate) fn bot_roster(self: &Arc<Self>) -> &FeishuGroupBotRoster {
        self.groups.roster.get_or_init(|| {
            let weak: Weak<FeishuService> = Arc::downgrade(self);
            let fetch_weak = weak.clone();
            FeishuGroupBotRoster::new(
                Arc::new(move |chat: String| {
                    let service = fetch_weak.upgrade();
                    async move {
                        let service = service?;
                        let cfg = service.get_config();
                        service.messenger().list_chat_bots(&cfg, &chat).await.ok()
                    }
                    .boxed()
                }),
                Arc::new(move || match weak.upgrade() {
                    Some(service) => service.bot_identity_for_auth(),
                    None => auth::BotIdentity::new(None, None),
                }),
                Arc::new(Utc::now),
            )
        })
    }

    /// `groupMentionScopeMissing`: without the all-messages scope Feishu delivers only group
    /// messages that @mention the bot.
    pub(crate) fn group_scope_missing(&self) -> bool {
        *self.groups.group_scope.read() != Some(true)
    }

    /// Records that Feishu delivered an unmentioned group message, proving the all-messages scope
    /// is granted whenever no explicit probe result is recorded yet.
    pub(crate) fn note_group_scope_observed(&self) {
        let mut scope = self.groups.group_scope.write();
        if scope.is_none() {
            *scope = Some(true);
        }
    }

    /// Asks Feishu once whether the bot may read every message of `chat_id`'s kind.
    pub(crate) async fn probe_group_scope_if_unknown(&self, chat_id: &str) {
        if self.groups.group_scope.read().is_some() || chat_id.trim().is_empty() {
            return;
        }
        let cfg = self.get_config();
        if let Some(granted) = self.messenger().probe_group_all_message_scope(&cfg, chat_id).await {
            *self.groups.group_scope.write() = Some(granted);
        }
    }

    /// `groupRequiresBotMention` without waiting for a lookup: the group's bots as last known.
    pub(crate) fn group_requires_bot_mention_now(&self, chat_id: Option<&str>, settings: &BridgeSettings) -> bool {
        if self.group_scope_missing() || !settings.group_mention_free {
            return true;
        }
        let Some(chat) = chat_id.filter(|c| !c.trim().is_empty()) else { return false };
        let others = self.groups.roster.get().and_then(|r| r.cached_other_bots(chat)).flatten().unwrap_or_default();
        if others.is_empty() {
            return false;
        }
        !self.topics.read().primary_bot_override(chat).unwrap_or(ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE)
    }

    /// `groupRequiresBotMention(isGroup: true, chatID:)`.
    pub(crate) async fn group_requires_bot_mention(self: &Arc<Self>, chat_id: &str) -> bool {
        let settings = BridgeSettings::from_config(&self.get_config());
        if self.group_scope_missing() || !settings.group_mention_free {
            return true;
        }
        if chat_id.trim().is_empty() {
            return false;
        }
        self.ensure_bot_identity_loaded().await;
        let others = self.bot_roster().other_bots(chat_id).await.unwrap_or_default();
        if others.is_empty() {
            return false;
        }
        !self.topics.read().primary_bot_override(chat_id).unwrap_or(ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE)
    }

    /// `takesUnmentionedGroupMessage`.
    pub(crate) async fn takes_unmentioned_group_message(self: &Arc<Self>, msg: &FeishuInboundMessage) -> bool {
        let settings = BridgeSettings::from_config(&self.get_config());
        if !settings.group_mention_free || msg.chat_id.trim().is_empty() {
            return false;
        }
        self.ensure_bot_identity_loaded().await;
        let others = self.bot_roster().other_bots(&msg.chat_id).await;
        takes_unmentioned_message(
            true,
            &msg.mention_details,
            others.as_deref(),
            self.topics.read().primary_bot_override(&msg.chat_id),
        )
    }

    /// `isForThisBot`: every direct message, every message that @mentions the bot, and in groups
    /// the messages the mention-free rules give it.
    pub(crate) async fn is_for_this_bot(self: &Arc<Self>, msg: &FeishuInboundMessage) -> bool {
        if msg.chat_type == "p2p" || msg.chat_type.trim().is_empty() {
            return true;
        }
        if auth::is_bot_mentioned(msg, &self.bot_identity_for_auth()) {
            return true;
        }
        self.takes_unmentioned_group_message(msg).await
    }

    /// Whether the mention-free rules give the bot a command (`/schedule`, `/auth`) sent in a group
    /// without an @mention.
    pub(crate) async fn takes_unmentioned_command(self: &Arc<Self>, msg: &FeishuInboundMessage) -> bool {
        BridgeSettings::from_config(&self.get_config()).allow_inbound_control && self.is_for_this_bot(msg).await
    }

    // MARK: - Inbound

    /// The group messages the server answers before anything else: `/primary` (anyone's), and
    /// the messages of a flat group (the owner's and granted members'). True when handled.
    pub(crate) async fn take_group_message(self: &Arc<Self>, msg: &FeishuInboundMessage) -> bool {
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return false;
        }
        let cfg = self.get_config();
        if !cfg.enabled || !BridgeSettings::from_config(&cfg).allow_inbound_control {
            return false;
        }
        let settings = self.auth_settings();
        let bot = self.bot_identity_for_auth();
        let trimmed = auth::sanitize_inbound_message_text(msg, &bot);
        let is_group = !(msg.chat_type == "p2p" || msg.chat_type.trim().is_empty());
        if auth::is_owner_message(msg, &settings) {
            if let Some(command) = slash::parse_primary_bot_command(&trimmed) {
                if !is_group {
                    let body = l("Send /primary in a group chat: it chooses whether this bot takes messages there without an @mention.");
                    self.reply_primary_notice(msg, &body).await;
                } else if self.is_for_this_bot(msg).await {
                    // Another bot's `/primary` is left to that bot.
                    self.handle_primary_command(command, msg).await;
                }
                return true;
            }
            return self.handle_flat_group_owner_message(msg, &trimmed).await;
        }
        if slash::parse_primary_bot_command(&trimmed).is_some() {
            // Only the owner chooses the primary bot, and `/primary` is never a prompt.
            if is_group
                && auth::is_bot_mentioned(msg, &bot)
                && self.auth_policy.should_notify_unauthorized_user(&format!("primary:{}", msg.chat_id), &msg.sender_open_id)
            {
                self.reply_primary_notice(msg, &l("Only the owner of this bot can choose the group's primary bot.")).await;
            }
            return true;
        }
        self.handle_flat_group_guest_message(msg).await
    }

    /// `/primary`, `/primary off`, `/primary auto` in a group.
    async fn handle_primary_command(self: &Arc<Self>, command: PrimaryBotCommand, msg: &FeishuInboundMessage) {
        let bot_name = self.runtime.read().bot_identity.bot_name.clone().filter(|n| !n.is_empty()).unwrap_or_else(|| "Fugue".into());
        let settings = BridgeSettings::from_config(&self.get_config());
        let mut body = match command {
            PrimaryBotCommand::MakePrimary => {
                self.topics.write().set_primary_bot_override(Some(true), &msg.chat_id);
                lf!("%@ is now this group's primary bot: even with other bots here, messages from you and granted members reach the agent without an @mention.", bot_name)
            }
            PrimaryBotCommand::Yield => {
                self.topics.write().set_primary_bot_override(Some(false), &msg.chat_id);
                lf!("While this group has other bots, %@ only takes messages that @mention it.", bot_name)
            }
            PrimaryBotCommand::FollowGlobal => {
                self.topics.write().set_primary_bot_override(None, &msg.chat_id);
                // The global rule is fixed (`ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE`): the bot waits for an @mention.
                lf!("This group follows the global setting again: %@ only takes messages that @mention it when other bots are here.", bot_name)
            }
            PrimaryBotCommand::Usage => l("Send /primary to make this bot the group's primary bot, /primary off to have it wait for an @mention, or /primary auto to follow the global setting."),
        };
        if command != PrimaryBotCommand::Usage && !settings.group_mention_free {
            body.push_str("\n\n");
            body.push_str(&l("Mention-free messages are turned off in Fugue settings, so the bot still needs an @mention."));
        }
        self.save_topics();
        self.reply_primary_notice(msg, &body).await;
        if command != PrimaryBotCommand::Usage {
            // Group cards tell members whether they need to @mention the bot.
            self.refresh_root_cards_in_chat(&msg.chat_id).await;
        }
    }

    async fn reply_primary_notice(&self, msg: &FeishuInboundMessage, body: &str) {
        let card = self.notice_card(&format!("⭐ {}", l("Primary Bot")), &l("Group"), "blue", body, Some(&msg.sender_open_id), false);
        self.reply_card_in_place(msg, &card).await;
    }

    /// The root cards of the topics in `chat_id`, drawn again (their mention hint may change).
    async fn refresh_root_cards_in_chat(&self, chat_id: &str) {
        let bindings: Vec<TopicBinding> = self
            .topics
            .read()
            .bindings()
            .values()
            .filter(|b| b.all_root_message_ids().iter().any(|r| b.chat_id_for_root(r) == Some(chat_id)))
            .cloned()
            .collect();
        for binding in bindings {
            self.patch_all_topic_root_cards(&binding, binding.activity_state).await;
        }
    }

    /// `flatGroupTarget`.
    fn flat_group_target(&self, msg: &FeishuInboundMessage) -> Option<FlatTarget> {
        let settings = BridgeSettings::from_config(&self.get_config());
        if settings.group_session_layout != GroupLayout::Flat || msg.chat_type == "p2p" || msg.chat_type.trim().is_empty() || msg.chat_id.is_empty() {
            return None;
        }
        let topics = self.topics.read();
        let group = topics.group_binding_for_chat(&msg.chat_id).cloned();
        let mentioned = auth::is_bot_mentioned(msg, &self.bot_identity_for_auth());
        let is_reply = [msg.root_id.as_deref(), msg.parent_id.as_deref()].into_iter().flatten().any(|id| !id.is_empty());
        if is_reply {
            if let Some(replied) = topics.find_binding_for_message(msg) {
                let root = msg
                    .root_id
                    .as_deref()
                    .filter(|r| replied.is_known_root_message_id(r))
                    .unwrap_or(&replied.root_message_id)
                    .to_string();
                if replied.layout_for_root(&root) == SessionLayout::Topic {
                    return None;
                }
                if group.as_ref().is_some_and(|g| g.block_id == replied.block_id) {
                    return Some(FlatTarget { group, mentioned, replied_to_tab: true });
                }
            }
        }
        Some(FlatTarget { group, mentioned, replied_to_tab: false })
    }

    /// `isExplicitlyAddressed`.
    async fn is_explicitly_addressed(self: &Arc<Self>, msg: &FeishuInboundMessage, target: &FlatTarget) -> bool {
        if target.mentioned {
            return true;
        }
        if !target.replied_to_tab {
            return false;
        }
        !self.bot_roster().mentions_only_other_bots(msg, false).await
    }

    /// `handleFlatGroupOwnerMessage`: `/bind`, `/unbind`, and everything else addressed to the
    /// bot goes to the group's terminal. False to fall back to the launcher (an unbound group).
    async fn handle_flat_group_owner_message(self: &Arc<Self>, msg: &FeishuInboundMessage, trimmed: &str) -> bool {
        let Some(target) = self.flat_group_target(msg) else { return false };
        let explicit = self.is_explicitly_addressed(msg, &target).await;
        // Only a bound group takes messages without an @mention; starting a session needs one.
        if !explicit {
            let Some(group) = target.group.as_ref() else { return false };
            if !self.takes_unmentioned_group_message(msg).await {
                // Server is the sole authority for bound flat groups: never fall through to
                // app_inbound. When mention-free is turned off by the user, stay silent. In a
                // multi-bot group with mention-free enabled, tell the owner at most once per
                // binding (resetting only on rebind or bot-roster change), tracked separately
                // from other mention-free notices.
                let settings = BridgeSettings::from_config(&self.get_config());
                let plain_message = settings.group_mention_free
                    && msg.mention_details.is_empty()
                    && msg.root_id.as_deref().unwrap_or("").is_empty()
                    && msg.parent_id.as_deref().unwrap_or("").is_empty()
                    && has_deliverable_content(msg, trimmed)
                    && !slash::is_collaborator_command(trimmed);
                if plain_message && self.should_post_mention_required_notice(group).await {
                    self.reply_mention_required_notice(msg).await;
                }
                return true;
            }
        }
        if let Some(query) = slash::parse_bind_query(trimmed) {
            self.handle_bind_command(&query, msg).await;
            return true;
        }
        if slash::is_unbind_command(trimmed) {
            self.handle_unbind_command(msg).await;
            return true;
        }
        let Some(group) = target.group else { return false };
        if slash::is_collaborator_command(trimmed) {
            return false;
        }
        if !has_deliverable_content(msg, trimmed) {
            return true;
        }
        self.deliver_to_group_tab(msg, trimmed, &group, false, explicit).await;
        true
    }

    async fn should_post_mention_required_notice(self: &Arc<Self>, group: &GroupBinding) -> bool {
        let mut other_bots: Vec<String> = self
            .bot_roster()
            .other_bots(&group.chat_id)
            .await
            .unwrap_or_default()
            .into_iter()
            .map(|b| {
                let id = b.open_id.trim();
                if !id.is_empty() {
                    id.to_string()
                } else {
                    b.name.trim().to_lowercase()
                }
            })
            .collect();
        if other_bots.is_empty() {
            return false;
        }
        other_bots.sort();
        other_bots.dedup();
        let key = MentionRequiredNoticeKey {
            block_id: group.block_id.clone(),
            bound_at: group.bound_at,
            other_bots,
        };
        let mut notified = self.groups.mention_required_notified.lock();
        if notified.get(&group.chat_id) == Some(&key) {
            return false;
        }
        notified.insert(group.chat_id.clone(), key);
        true
    }

    async fn reply_mention_required_notice(&self, msg: &FeishuInboundMessage) {
        let bot_name = self.runtime.read().bot_identity.bot_name.clone().unwrap_or_default();
        let bot_name = bot_name.trim().to_string();
        let body = if bot_name.is_empty() {
            l("This group has other bots, so your message was not sent to the bound terminal tab. @mention the bot to send it, or send /primary with an @mention so this bot takes messages here without an @mention.")
        } else {
            lf!("This group has other bots, so your message was not sent to the bound terminal tab. @%@ to send it, or send @%@ /primary so this bot takes messages here without an @mention.", bot_name.as_str(), bot_name.as_str())
        };
        self.reply_group_notice(msg, &format!("💬 {}", l("Mention Required")), &l("Not Delivered"), &body).await;
    }

    /// `handleFlatGroupGuestMessage`: granted members reach the terminal; others who @mention
    /// the bot get a read-only notice, and their other messages are left alone.
    async fn handle_flat_group_guest_message(self: &Arc<Self>, msg: &FeishuInboundMessage) -> bool {
        let Some(target) = self.flat_group_target(msg) else { return false };
        let Some(group) = target.group.clone() else { return false };
        // A topic grant needs the terminal's topic; a group grant matches without one.
        let topic = self.own_topic_view(&group.block_id);
        let has_grant = {
            let grants = self.grants.read();
            let view = topic.as_ref().map(|t| t as &dyn auth::TopicBindingView);
            auth::matching_collaborator_grant(grants.grants(), &msg.sender_open_id, Some(&msg.chat_id), view, Utc::now()).is_some()
        };
        let explicit = self.is_explicitly_addressed(msg, &target).await;
        if !explicit && (!has_grant || !self.takes_unmentioned_group_message(msg).await) {
            // Bound flat group chatter not addressed to this bot is silently ignored here and
            // must not be forwarded to the Mac app.
            return true;
        }
        if has_grant {
            let trimmed = auth::sanitize_inbound_message_text(msg, &self.bot_identity_for_auth());
            if has_deliverable_content(msg, &trimmed) {
                self.deliver_to_group_tab(msg, &trimmed, &group, true, explicit).await;
            }
            return true;
        }
        if msg.sender_open_id.is_empty() || !self.auth_policy.should_notify_unauthorized_user(&msg.chat_id, &msg.sender_open_id) {
            return true;
        }
        self.reply_group_notice(
            msg,
            &format!("🔒 {}", l("Read-Only Group")),
            "L0",
            &l("Only the session owner or granted collaborators can send prompts to this group's terminal tab. Ask the owner to grant you access with /grant."),
        )
        .await;
        true
    }

    /// `deliverToGroupTab`: a running agent gets the message as a prompt (its topic brought
    /// into the group first); with no agent, the owner's message starts the agent the terminal
    /// ran last, with the message as its task.
    async fn deliver_to_group_tab(self: &Arc<Self>, msg: &FeishuInboundMessage, trimmed: &str, group: &GroupBinding, collaborator: bool, explicit: bool) {
        let followed: GroupBinding;
        let (group, block) = match self.bridge.get_block(&group.block_id).filter(|b| b.exited.is_none()) {
            Some(block) => (group, block),
            None => match self.closed_group_tab_on_message(msg, group, collaborator, explicit).await {
                // The tab closed, and another tab already resumed its conversation: the
                // message goes there.
                Some((next, block)) => {
                    followed = next;
                    (&followed, block)
                }
                None => return,
            },
        };
        let block_id = block.block_id.clone();
        info!(message = %msg.message_id, block = %block_id, agent_running = block_runs_agent(&block), "a flat group's message goes to its terminal");
        self.deliver_to_live_group_tab(msg, trimmed, group, block, collaborator, explicit).await;
    }

    /// A message for a group whose tab is gone: still restoring after a restart (the group is
    /// told to wait), closed with its conversation already resumed in another tab (the group
    /// moves there, and that tab is returned), else released (and told so).
    async fn closed_group_tab_on_message(
        self: &Arc<Self>,
        msg: &FeishuInboundMessage,
        group: &GroupBinding,
        collaborator: bool,
        explicit: bool,
    ) -> Option<(GroupBinding, BlockSnapshot)> {
        if self.is_group_binding_pending_restore(&group.block_id, Utc::now()) {
            let should_notify = explicit || (!collaborator && self.should_post_mention_free_notice(&msg.chat_id, &msg.sender_open_id));
            if should_notify {
                self.reply_group_notice(
                    msg,
                    &format!("⏳ {}", l("Terminal Tab Restoring")),
                    &l("Restoring"),
                    &l("This group's terminal tab is still restoring after restart. Send your message again in a moment, or send /unbind to unbind this group and start a new session."),
                )
                .await;
            }
            return None;
        }
        match self.release_closed_group_binding(group, Utc::now())? {
            ClosedGroupRelease::Followed(next) => {
                self.post_group_follow_notice(&next).await;
                let block = self.bridge.get_block(&next.block_id).filter(|b| b.exited.is_none())?;
                Some((next, block))
            }
            released => {
                let body = follow::closed_tab_notice_body(&released);
                self.reply_group_notice(msg, &format!("📌 {}", l("Terminal Tab Closed")), &l("Unbound"), &body).await;
                None
            }
        }
    }

    /// `deliver_to_group_tab` once the group's live terminal is known.
    async fn deliver_to_live_group_tab(
        self: &Arc<Self>,
        msg: &FeishuInboundMessage,
        trimmed: &str,
        group: &GroupBinding,
        block: BlockSnapshot,
        collaborator: bool,
        explicit: bool,
    ) {
        let block_id = block.block_id.clone();
        if block_runs_agent(&block) {
            let layout = self.session_layout_for("group");
            if !binding_streams_into(self.topics.read().binding(&block_id), &group.chat_id, layout) {
                // The terminal's output streams elsewhere (or nowhere yet): bring it here.
                self.share_block_topic_to_group(&block_id, &group.chat_id, &group.chat_name, false, Some(&msg.sender_open_id), None).await;
            }
            let binding = self.topics.read().binding(&block_id).cloned();
            let Some(binding) = binding.filter(|b| binding_streams_into(Some(b), &group.chat_id, layout)) else {
                self.reply_group_notice(
                    msg,
                    &format!("⚠️ {}", l("Message Not Delivered")),
                    &l("Failed"),
                    &l("Could not publish this terminal tab to the group. Please try again."),
                )
                .await;
                return;
            };
            // The topic's rules from here (owner commands, a collaborator's grant), as a reply
            // to the terminal's root in this group.
            let mut routed = msg.clone();
            if routed.root_id.as_deref().is_none_or(|r| r.is_empty()) {
                routed.root_id = Some(binding.root_message_id.clone());
            }
            self.handle_topic_reply_addressed(routed, block_id, true).await;
            return;
        }
        if collaborator {
            if explicit {
                self.reply_group_notice(
                    msg,
                    &format!("⏹ {}", l("Agent Not Running")),
                    "L1",
                    &l("No agent is running in this group's terminal tab. Only the owner can start one."),
                )
                .await;
            }
            return;
        }
        if !trimmed.is_empty() && slash::parse_esc_follow_up(trimmed).is_some() {
            if explicit || self.should_post_mention_free_notice(&msg.chat_id, &msg.sender_open_id) {
                self.reply_group_notice(
                    msg,
                    &format!("⏹ {}", l("Agent Not Running")),
                    &l("Idle"),
                    &l("No agent is running in this group's terminal tab, so /esc was not sent. Send your message without /esc to start a new session."),
                )
                .await;
            }
            return;
        }
        let outcome = match self.relaunch_blocker(&block) {
            Some(blocker) => {
                if trimmed.is_empty() && msg.image_keys.is_empty() && msg.file_attachments.is_empty() && !explicit {
                    return;
                }
                blocker
            }
            None => {
                // The message's images and files, and those it quotes (`bridge::media`).
                let topic = self.topics.read().binding(&block.block_id).cloned();
                let is_topic_message = |id: &str| topic.as_ref().is_some_and(|t| t.matches_message_id(id));
                let media = self.resolve_message_media(msg, &is_topic_message).await;
                if media.failed_entirely() {
                    let (title, body) = media.error_text();
                    self.reply_group_notice(msg, &format!("⚠️ {title}"), &l("Error"), &body).await;
                    return;
                }
                let prompt = media.prompt(trimmed);
                if prompt.is_empty() {
                    return;
                }
                self.relaunch_agent(&block, group, &prompt, &msg.sender_open_id).await
            }
        };
        if let RelaunchOutcome::ByHand(agent) = &outcome {
            // Every such message is answered: it was dropped, and so is the next one.
            self.reply_group_notice(msg, &format!("⚠️ {}", l("Message Not Delivered")), &l("Reopen by Hand"), &agent.not_delivered()).await;
            return;
        }
        if let RelaunchOutcome::CommandRefused(error) = &outcome {
            let why = lf!("This message was not delivered. %@", error.text());
            self.reply_group_notice(msg, &format!("⚠️ {}", l("Message Not Delivered")), &l("Failed"), &why).await;
            return;
        }
        if outcome == RelaunchOutcome::Started || !(explicit || self.should_post_mention_free_notice(&msg.chat_id, &msg.sender_open_id)) {
            return;
        }
        let (title, tag, body) = match outcome {
            RelaunchOutcome::Started | RelaunchOutcome::ByHand(_) | RelaunchOutcome::CommandRefused(_) => return,
            RelaunchOutcome::Starting => (
                format!("⏳ {}", l("Agent Starting")),
                l("Starting"),
                l("The agent in this group's terminal tab is still starting. Send your message again in a moment."),
            ),
            RelaunchOutcome::Busy(program) => (
                format!("⏹ {}", l("Agent Not Running")),
                l("Busy"),
                lf!("The terminal tab is running %@, not an agent, so Fugue did not type into it. Finish it in the terminal, or send /bind to choose another tab.", program),
            ),
            RelaunchOutcome::BlockBusy => (
                format!("⚠️ {}", l("Message Not Delivered")),
                l("Busy"),
                l("The terminal tab is still busy with an earlier update, so this message was not typed into it. Send it again in a moment."),
            ),
            RelaunchOutcome::Failed => (
                format!("⚠️ {}", l("Message Not Delivered")),
                l("Failed"),
                l("Could not start an agent in this group's terminal tab. Please try again."),
            ),
        };
        self.reply_group_notice(msg, &title, &tag, &body).await;
    }

    /// `shouldPostMentionFreeNotice`: one notice per sender and group per two minutes for
    /// messages taken without an @mention.
    pub(crate) fn should_post_mention_free_notice(&self, chat_id: &str, sender: &str) -> bool {
        let key = format!("{chat_id}|{sender}");
        let mut sent = self.groups.mention_free_notices.lock();
        if sent.get(&key).is_some_and(|at| at.elapsed() < MENTION_FREE_NOTICE_INTERVAL) {
            return false;
        }
        sent.insert(key, Instant::now());
        true
    }

    // MARK: - Starting the agent again

    /// `relaunchBlocker`: why the launch must not be typed into the block now, if anything.
    pub(crate) fn relaunch_blocker(&self, block: &BlockSnapshot) -> Option<RelaunchOutcome> {
        if block_runs_agent(block) {
            return Some(RelaunchOutcome::Starting);
        }
        let grace = Duration::from_secs_f64(self.sync.timing().launch_grace);
        let typed_at = self.groups.launch_typed_at.lock().get(&block.block_id).copied();
        if typed_at.is_some_and(|at| at.elapsed() < grace) {
            return Some(RelaunchOutcome::Starting);
        }
        if let Some(pending) = self.topics.read().binding(&block.block_id) {
            let launched = pending.launched_from_shell_at.map(|at| (Utc::now() - at).num_milliseconds() as f64 / 1000.0);
            if pending.has_observed_foreground_agent != Some(true) && launched.is_some_and(|s| s < grace.as_secs_f64()) {
                return Some(RelaunchOutcome::Starting);
            }
        }
        let program = if block.program_name.trim().is_empty() { l("another program") } else { block.program_name.clone() };
        if !is_interactive_shell(block) {
            return Some(RelaunchOutcome::Busy(program));
        }
        if !shell_in_foreground(block) {
            if typed_at.is_some_and(|at| at.elapsed() < AGENT_WRAPPER_STARTUP_WINDOW) {
                return Some(RelaunchOutcome::Starting);
            }
            return Some(RelaunchOutcome::Busy(program));
        }
        None
    }

    /// `previousAgent(of:)`: the agent the block ran last, newest record first.
    fn previous_agent(&self, block_id: &str) -> Option<LauncherAgent> {
        self.last_topic(block_id).map(|(agent, _)| agent)
    }

    /// The topic of the agent the block ran last, and that agent.
    fn last_topic(&self, block_id: &str) -> Option<(LauncherAgent, TopicBinding)> {
        let restored_from = self.restored_from_block(block_id);
        let topics = self.topics.read();
        let archived = topics.archived_by_block_id();
        let newest_first = [topics.binding(block_id), archived.get(block_id), restored_from.as_deref().and_then(|old| archived.get(old))];
        let last = newest_first.into_iter().flatten().find_map(|b| Some((launcher_agent_named(&b.agent_name)?, b.clone())));
        last
    }

    /// What the agent in `block` was started with, for when it has exited: whether it has a setup
    /// of its own (`ServerBridge::agent_own_setup`), and the registered command it runs on. None
    /// while that is not known.
    pub(super) fn agent_setup(&self, block: &BlockSnapshot) -> Option<(bool, Option<String>)> {
        let own_setup = self.bridge.agent_own_setup(&block.block_id)?;
        Some((own_setup, block.agent_command.as_ref().filter(|run| run.state != "failed").map(|run| run.id.clone())))
    }

    /// The registered command the block's last agent ran on, and its agent. None once it is no
    /// longer registered.
    fn last_command(&self, block_id: &str, group: Option<&GroupBinding>) -> Option<(String, LauncherAgent)> {
        let id = match self.last_topic(block_id) {
            Some((_, topic)) => topic.agent_command_id,
            None => group.and_then(|g| g.agent_command_id.clone()),
        }?;
        let agent = LauncherAgent::parse(&self.bridge.registered_agent_command(&id)?)?;
        Some((id, agent))
    }

    /// The block's last agent, when it is not for Fugue to start again. One whose setup nobody
    /// noted (it exited before that was known, or before the server did) is if its conversation
    /// is in the folder it would use then. So is an agent whose setup Fugue knows nothing about,
    /// and with no agent on record there is nothing to go wrong with. A remote host's agent is
    /// Fugue's to start: neither its setup nor its folders can be seen from here. One that ran on a
    /// registered command is started with that.
    fn reopened_by_hand(&self, block_id: &str, group: Option<&GroupBinding>) -> Option<ReopenByHand> {
        if self.last_command(block_id, group).is_some() {
            return None;
        }
        let last = self.last_topic(block_id);
        let own_setup = match &last {
            Some((_, topic)) => topic.agent_own_setup,
            None => group.and_then(|g| g.agent_own_setup),
        };
        let key = last.as_ref().and_then(|(_, b)| b.agent_session_key.clone()).or(group.and_then(|g| g.agent_session_key.clone()));
        let (kind, session_id) = key.as_deref().and_then(|k| k.split_once(':')).unzip();
        let agent = last.map(|(agent, _)| agent).or_else(|| LauncherAgent::parse(kind?));
        let session_id = session_id.filter(|_| agent.map(LauncherAgent::launch_id) == kind);
        match (own_setup, agent) {
            (Some(own), _) if !own => return None,
            (Some(_), _) => {}
            (None, Some(agent @ (LauncherAgent::Claude | LauncherAgent::Codex | LauncherAgent::Traex | LauncherAgent::Antigravity))) => {
                let elsewhere = fugue_web::web_terminal::remote::is_remote_id(block_id);
                if elsewhere || session_id.is_some_and(|id| self.bridge.usual_agent_folder_has(agent.launch_id(), id)) {
                    return None;
                }
            }
            (None, _) => return None,
        }
        let flag = match agent {
            Some(LauncherAgent::Codex | LauncherAgent::Traex) => "resume",
            Some(LauncherAgent::Antigravity) => "--conversation",
            _ => "--resume",
        };
        Some(ReopenByHand {
            agent: agent.map_or_else(|| "agent".to_string(), |a| a.display_name().to_string()),
            resume: session_id.map(|id| format!("{flag} {id}")),
            known: own_setup.is_some(),
        })
    }

    /// `relaunchAgent`: types the launch of the block's agent (the one it ran last, else the
    /// default) into its idle shell with `prompt` as the task, and opens its topic in the group.
    /// Not of one the user has to start again (`reopened_by_hand`): then `prompt` goes nowhere.
    pub(crate) async fn relaunch_agent(self: &Arc<Self>, block: &BlockSnapshot, group: &GroupBinding, prompt: &str, requester: &str) -> RelaunchOutcome {
        if let Some(blocker) = self.relaunch_blocker(block) {
            return blocker;
        }
        let block_id = block.block_id.clone();
        if !asks_for_a_new_conversation(prompt) {
            if let Some(agent) = self.reopened_by_hand(&block_id, Some(group)) {
                info!(block = %block_id, "a group message is not delivered: its terminal's last agent is reopened by hand");
                return RelaunchOutcome::ByHand(agent);
            }
        }
        let settings = BridgeSettings::from_config(&self.get_config());
        let command = self.last_command(&block_id, Some(group));
        let agent = command
            .as_ref()
            .map(|(_, agent)| *agent)
            .or_else(|| self.previous_agent(&block_id))
            .or_else(|| LauncherAgent::parse(&settings.default_launcher_agent))
            .unwrap_or(LauncherAgent::Codex);
        if self.topics.read().binding(&block_id).is_some()
            && !self.finalize_exited_topic(&block_id, Some(block.clone()), true, "a group message restarts the agent").await
        {
            return RelaunchOutcome::BlockBusy;
        }
        if !self.sync.locks.wait_for_idle_and_lock(&block_id, "relaunch_agent", Some(BLOCK_LOCK_TIMEOUT)).await {
            return RelaunchOutcome::BlockBusy;
        }
        let outcome = self.relaunch_locked(&block_id, agent, command.map(|(id, _)| id), group, prompt, requester).await;
        self.sync.locks.unlock(&block_id);
        if outcome == RelaunchOutcome::Started {
            let task = prompt.trim();
            if !task.is_empty() && !task.starts_with('/') {
                // The prompt's turn: its own card with the prompt pending, the @mention at its end.
                self.note_prompt_delivered_to_topic(&block_id, task, Some(requester)).await;
            }
        }
        outcome
    }

    async fn relaunch_locked(self: &Arc<Self>, block_id: &str, agent: LauncherAgent, command: Option<String>, group: &GroupBinding, prompt: &str, requester: &str) -> RelaunchOutcome {
        // Another message may have launched the agent while this one waited.
        let Some(block) = self.bridge.get_block(block_id) else { return RelaunchOutcome::Failed };
        if let Some(blocker) = self.relaunch_blocker(&block) {
            return blocker;
        }
        if self.topics.read().binding(block_id).is_some() {
            return RelaunchOutcome::Starting;
        }
        let task = prompt.trim();
        // A slash command such as `/clear` starts the agent without a task.
        let launch_prompt = if task.starts_with('/') { "" } else { task };
        let mut params = json!({ "agent": agent.launch_id(), "dry_run": true, "cwd": block.cwd });
        if !launch_prompt.is_empty() {
            params["prompt"] = json!(launch_prompt);
        }
        if let Some(extra) = self.launch_overrides.lock().clone() {
            for (key, value) in extra {
                if key != "target" && key != "shell_command" {
                    params[key] = value;
                }
            }
        }
        // A registered command is checked, and typed, by the server.
        let typed = command.is_some();
        if let Some(id) = &command {
            params["command_id"] = json!(id);
            params["dry_run"] = json!(false);
            params["target"] = json!({ "kind": "block", "block_id": block_id });
            params["first_prompt_fallback_ms"] = json!(0);
        }
        let bridge = Arc::clone(&self.bridge);
        let built = match tokio::task::spawn_blocking(move || bridge.launch_agent(&params)).await {
            Ok(Ok(v)) => v,
            Ok(Err(error)) if error.is::<OwnCommandError>() => {
                let error = error.downcast::<OwnCommandError>().unwrap_or(OwnCommandError::NotRegistered);
                info!(block = %block_id, code = error.code(), "a group message is not delivered: its terminal's command was not started");
                return RelaunchOutcome::CommandRefused(error);
            }
            other => {
                warn!(block = %block_id, result = ?other.map(|r| r.err().map(|e| e.to_string())), "could not build an agent's launch for a flat group");
                return RelaunchOutcome::Failed;
            }
        };
        let Some(line) = built.get("command_line").and_then(Value::as_str).filter(|l| !l.trim().is_empty()) else {
            return RelaunchOutcome::Failed;
        };
        info!(block = %block_id, agent = agent.raw(), "a group message starts the agent again in its terminal");
        if !typed {
            if let Err(err) = self.bridge.write_block(block_id, format!("{line}\r").as_bytes()) {
                warn!(block = %block_id, error = %err, "could not type an agent's launch");
                return RelaunchOutcome::Failed;
            }
        }
        self.groups.launch_typed_at.lock().insert(block_id.to_string(), Instant::now());

        // The topic in the group: the root card as a message there, the stream after it.
        let cfg = self.get_config();
        let ctx = self.block_context(block_id);
        let session_label = ctx.as_ref().map(|c| c.session_label().to_string()).unwrap_or_default();
        let tab_title = ctx.as_ref().map(|c| c.tab_title_text()).unwrap_or_else(|| agent.display_name().to_string());
        let mut root = TopicRootCardInput {
            agent_name: agent.display_name().into(),
            tab_title: tab_title.clone(),
            workspace_name: session_label,
            display_path: super::launcher::abbreviate_home(&block.cwd),
            activity_state: CardState::Working,
            block_id: block_id.to_string(),
            mention_open_id: self.mention_for_requester(requester),
            layout: card20::SessionLayout::Flat,
            ..Default::default()
        };
        self.fill_root_card_options(&mut root, &cfg, "group", Some(&group.chat_id));
        let card = card20::build_topic_root_card_object(&root);
        let root_id = match self.messenger().post_card(&cfg, &group.chat_id, "chat_id", &card).await {
            Ok(id) => id,
            Err(err) => {
                warn!(chat = %group.chat_id, error = %err, "could not post a flat group's root card");
                return RelaunchOutcome::Started;
            }
        };
        let mut binding = self.new_topic_binding(NewTopic {
            block_id: block_id.to_string(),
            session_id: block.session_id.clone(),
            chat_id: group.chat_id.clone(),
            chat_type: Some("group".into()),
            root_message_id: root_id.clone(),
            tab_title,
            launched: true,
            notify_open_id: self.mention_for_requester(requester),
            ..Default::default()
        });
        binding.agent_name = agent.display_name().into();
        if typed {
            // Known from the start: the agent may be gone again before a sync has seen it.
            (binding.agent_own_setup, binding.agent_command_id) = (Some(true), command);
        }
        binding.record_root_thread(&root_id, Some(&group.chat_id), Some("group"), SessionLayout::Flat);
        self.adopt_topic_binding(binding);
        RelaunchOutcome::Started
    }

    /// `resolvedMentionOpenID(preferred:)` with the owner as the fallback.
    pub(crate) fn mention_for_requester(&self, requester: &str) -> Option<String> {
        let settings: FeishuAuthSettings = self.auth_settings();
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        auth::resolved_mention_open_id(Some(requester), true, &settings, bot.as_deref())
    }

    // MARK: - Binding records

    /// `bindGroupRecord`: records `chat_id` -> `block_id` and stops streaming into the groups
    /// this replaces: the group's previous terminal is released, and the block's previous group
    /// is told it lost its terminal.
    pub(crate) async fn bind_group_record(&self, chat_id: &str, chat_name: &str, block_id: &str) {
        self.groups.seen_live_blocks.lock().insert(block_id.to_string());
        let displaced = self.topics.write().set_group_binding(chat_id, chat_name, block_id, Utc::now());
        for old in displaced {
            if old.chat_id == chat_id {
                self.stop_streaming_into_group(&old.block_id, chat_id);
            } else {
                self.post_group_notice(
                    &old.chat_id,
                    &format!("📌 {}", l("Terminal Tab Moved")),
                    &l("Unbound"),
                    &l("This group's terminal tab is now bound to another group, so this group is no longer bound. Send /bind to bind a tab again."),
                )
                .await;
            }
        }
        self.save_topics();
    }

    /// `stopStreaming(paneID:intoGroup:)`: the block's topic ends if it streams into the group.
    fn stop_streaming_into_group(&self, block_id: &str, chat_id: &str) {
        let streams = self.topics.read().binding(block_id).is_some_and(|b| b.chat_id_for_root(&b.root_message_id) == Some(chat_id));
        if streams {
            self.unbind_block(block_id);
        }
    }

    /// `bindGroup`: binds a flat group to a terminal. With an agent running there its topic
    /// moves into the group; otherwise the group is told its next message starts an agent.
    pub(crate) async fn bind_group(self: &Arc<Self>, chat_id: &str, chat_name: &str, block_id: &str, requester: &str) -> bool {
        let settings = BridgeSettings::from_config(&self.get_config());
        if settings.group_session_layout != GroupLayout::Flat || chat_id.trim().is_empty() || self.is_schedule_dedicated_group(chat_id) {
            return false;
        }
        let Some(block) = self.bridge.get_block(block_id).filter(|b| b.exited.is_none()) else { return false };
        let canonical_block_id = block.block_id.clone();
        self.groups.mention_required_notified.lock().remove(chat_id.trim());
        self.ensure_bot_identity_loaded().await;
        self.probe_group_scope_if_unknown(chat_id).await;
        if settings.group_mention_free {
            let _ = self.bot_roster().other_bots(chat_id).await;
        }
        let name = self.resolve_group_name(chat_id, chat_name).await;
        if block_runs_agent(&block) {
            let current = self.topics.read().binding(&canonical_block_id).cloned();
            if !binding_streams_into(current.as_ref(), chat_id, self.session_layout_for("group"))
                && self.share_block_topic_to_group(&canonical_block_id, chat_id, &name, false, Some(requester), None).await.is_none()
            {
                return false;
            }
            self.bind_group_record(chat_id, &name, &canonical_block_id).await;
            return true;
        }
        self.bind_group_record(chat_id, &name, &canonical_block_id).await;
        let agent = self
            .previous_agent(&canonical_block_id)
            .or_else(|| LauncherAgent::parse(&settings.default_launcher_agent))
            .unwrap_or(LauncherAgent::Codex);
        let group = self.topics.read().group_binding_for_chat(chat_id.trim()).cloned();
        let next = match self.reopened_by_hand(&canonical_block_id, group.as_ref()) {
            Some(agent) => agent.on_binding(),
            None => lf!("No agent is running in this tab. Your next message starts %@ in it with that message as its task.", agent.display_name()),
        };
        let display = self.live_block(&canonical_block_id).map(|b| b.display_name()).unwrap_or_else(|| l("Terminal Tab"));
        self.post_group_notice(
            chat_id,
            &format!("📌 {}", l("Group Bound to Terminal Tab")),
            &l("Bound"),
            &format!("**{}**\n<font color='grey'>{}</font>", card20::escape_markdown_inline(&display), card20::escape_markdown_inline(&next)),
        )
        .await;
        true
    }

    /// `unbindGroup`: releases a flat group's terminal (it keeps running). An explicit unbind:
    /// the group also stops waiting for a closed tab's conversation to resume (`follow`).
    pub(crate) async fn unbind_group(&self, chat_id: &str, announce: bool) -> Option<GroupBinding> {
        if self.topics.write().clear_detached_group_binding(chat_id).is_some() {
            info!(chat = %chat_id.trim(), "a group unbound explicitly stops following its closed tab's conversation");
        }
        let removed = self.topics.write().remove_group_binding(chat_id)?;
        self.groups.mention_required_notified.lock().remove(chat_id.trim());
        self.stop_streaming_into_group(&removed.block_id, chat_id);
        self.save_topics();
        if announce {
            let name = self.live_block(&removed.block_id).map(|b| b.display_name()).unwrap_or_else(|| l("Terminal Tab"));
            self.post_group_notice(
                chat_id,
                &format!("📌 {}", l("Group Unbound")),
                &l("Unbound"),
                &format!(
                    "**{}**\n<font color='grey'>{}</font>",
                    card20::escape_markdown_inline(&name),
                    card20::escape_markdown_inline(&l("The terminal tab keeps running on this Mac. Your next message starts a new session; send /bind to bind a tab instead."))
                ),
            )
            .await;
        }
        Some(removed)
    }

    /// `createGroupChat(for:)`: a group named after the terminal, with the owner in it.
    pub(crate) async fn create_group_chat_for_block(&self, block_id: &str, owner_open_id: &str) -> Result<FeishuDiscoveredChat> {
        let name = self.live_block(block_id).map(|b| b.display_name()).unwrap_or_else(|| l("Terminal Tab"));
        let name: String = format!("{name} · Fugue").chars().take(60).collect();
        let cfg = self.get_config();
        let created = self.messenger().create_group_chat(&cfg, &name, owner_open_id).await?;
        let mut chats = self.discovered_chats.read().clone();
        if !chats.iter().any(|c| c.chat_id == created.chat_id) {
            chats.insert(0, created.clone());
            self.set_discovered_chats(chats);
        }
        Ok(created)
    }

    /// Notes a block created by session restore (`restored: true` or `restored_from_block_id` on
    /// `session.create` / `window.new` / `block.split`). Extends the restore grace window for
    /// yet-unrestored tabs and, when `restored_from_block_id` is given, migrates any flat group
    /// binding from that previous block to `block_id` before any reconcile tick can drop it.
    pub fn note_restored_block(&self, block_id: &str, restored_from_block_id: Option<&str>) {
        self.note_restored_block_at(block_id, restored_from_block_id, Utc::now());
    }

    pub(crate) fn note_restored_block_at(&self, block_id: &str, restored_from_block_id: Option<&str>, now: DateTime<Utc>) {
        let new_block = normalize_block_id(block_id);
        self.groups.seen_live_blocks.lock().insert(new_block.clone());
        self.extend_restore_grace(now);
        let raw_from = restored_from_block_id.map(str::trim).filter(|s| !s.is_empty());
        let old_block = raw_from.map(normalize_block_id).filter(|old| !old.eq_ignore_ascii_case(&new_block));
        // Never steal a binding or settled tab from an old block that is still alive.
        let old_still_alive = old_block
            .as_deref()
            .is_some_and(|old| self.bridge.get_block(old).is_some_and(|b| b.exited.is_none()));
        let migratable_old = if old_still_alive { None } else { old_block };
        if let Some(rt) = self.schedules.get() {
            rt.host.note_restored_block(&new_block, migratable_old.as_deref(), now);
            if let Some(old) = migratable_old.as_deref() {
                if rt.engine.migrate_restored_pane(old, &new_block, now) {
                    info!(from = %old, to = %new_block, "migrated scheduled tab state to restored block");
                }
            }
        }
        let Some(old_block) = migratable_old else {
            return;
        };
        self.groups.restored_from_blocks.lock().insert(new_block.clone(), old_block.clone());
        let migrated = self.topics.write().migrate_group_binding(&old_block, &new_block);
        if let Some(chat_id) = migrated {
            info!(chat = %chat_id, from = %old_block, to = %new_block, "migrated flat group binding to restored block");
        }
    }

    /// Notes that the Mac app connected, providing restore evidence so any un-restored pre-restart
    /// group bindings begin their grace countdown instead of waiting forever.
    pub(crate) fn note_app_connected_for_restore(&self, now: DateTime<Utc>) {
        self.extend_restore_grace(now);
    }

    /// Notes a session created by session restore (`restored: true` or `restored_from_session_id`
    /// on `session.create`), rebinding the scheduler's dedicated workspace session id immediately.
    pub fn note_restored_session(&self, session_id: &str, restored_from_session_id: Option<&str>, label: &str) {
        if let Some(rt) = self.schedules.get() {
            if rt.host.note_restored_session(session_id, restored_from_session_id, label) {
                info!(session = %session_id, from = ?restored_from_session_id, "migrated dedicated schedule workspace to restored session");
            }
        }
    }

    /// Records a genuine Feishu user interaction on `block_id` for schedule idle-tab timing.
    pub(crate) fn note_schedule_user_interaction(&self, block_id: &str) {
        if let Some(rt) = self.schedules.get() {
            rt.host.note_user_interaction(block_id, Utc::now());
        }
    }

    /// Fallback migration when an older app restores a tab with a resumable agent session key
    /// (without sending `restored_from_block_id`): if the revived topic's dead block still holds
    /// a flat group binding and `to_block_id` has none, move it to `to_block_id`.
    pub(crate) fn migrate_group_binding_for_revived_topic(&self, from_block_id: &str, to_block_id: &str) -> bool {
        if self.bridge.get_block(from_block_id).is_some_and(|b| b.exited.is_none()) {
            return false;
        }
        let migrated = self.topics.write().migrate_group_binding(from_block_id, to_block_id);
        if let Some(chat_id) = migrated {
            self.groups.seen_live_blocks.lock().insert(to_block_id.to_string());
            info!(chat = %chat_id, from = %from_block_id, to = %to_block_id, "migrated flat group binding via resumed agent conversation");
            true
        } else {
            false
        }
    }

    pub(crate) fn restored_from_block(&self, block_id: &str) -> Option<String> {
        self.groups.restored_from_blocks.lock().get(block_id).cloned()
    }

    pub(crate) fn take_restored_from_block(&self, block_id: &str) -> Option<String> {
        self.groups.restored_from_blocks.lock().remove(block_id)
    }

    fn extend_restore_grace(&self, now: DateTime<Utc>) {
        let deadline = now + ChronoDuration::seconds(RESTORE_GRACE_SECS);
        let mut guard = self.groups.restore_grace_until.lock();
        if guard.is_none_or(|existing| existing < deadline) {
            *guard = Some(deadline);
        }
    }

    /// Whether pre-restart group bindings are still within their restore grace window at `now`.
    /// Once restore evidence arrives (`note_restored_block` or Mac app subscription), the 30 s
    /// sliding `restore_grace_until` window governs. Without restore evidence (e.g. headless or
    /// ADE-only servers), a 15-minute fallback cap from the first check prevents bindings from
    /// remaining stuck indefinitely.
    pub(crate) fn is_restore_grace_active(&self, now: DateTime<Utc>) -> bool {
        if let Some(until) = *self.groups.restore_grace_until.lock() {
            return now < until;
        }
        let mut started = self.groups.restore_wait_started_at.lock();
        let since = *started.get_or_insert(now);
        now < since + ChronoDuration::seconds(RESTORE_GRACE_NO_APP_CAP_SECS)
    }

    /// Whether a missing `block_id` is a pre-restart group binding still waiting for its tab to
    /// be restored (so neither reconciliation nor an inbound message should drop it yet).
    /// The 30 s sliding countdown starts on restore evidence (`note_restored_block` or Mac app
    /// subscription); without restore evidence, a fallback cap bounds the wait.
    pub(crate) fn is_group_binding_pending_restore(&self, block_id: &str, now: DateTime<Utc>) -> bool {
        // A block present in the server (with `exited.is_some()`) lived in this run and exited.
        if self.bridge.get_block(block_id).is_some() {
            return false;
        }
        if self.groups.seen_live_blocks.lock().contains(block_id) {
            return false;
        }
        self.is_restore_grace_active(now)
    }

    /// `reconcileGroupBindings`: groups whose terminal closed are released and told so (or
    /// follow the tab's conversation into the tab that resumed it, `follow`).
    pub async fn reconcile_group_bindings(self: &Arc<Self>) {
        self.reconcile_group_bindings_at(Utc::now()).await;
    }

    pub(crate) async fn reconcile_group_bindings_at(self: &Arc<Self>, now: DateTime<Utc>) {
        let live_blocks = self.live_blocks();
        let live: HashSet<String> = live_blocks.iter().map(|b| b.block.block_id.clone()).collect();
        // Groups of closed tabs waiting for their conversation: before the early return below,
        // since such a group has no binding (and without auto-binding, nothing else looks).
        self.follow_resumed_sessions(&live_blocks, now).await;
        let groups: Vec<GroupBinding> = self.topics.read().group_bindings().values().cloned().collect();
        if groups.is_empty() {
            self.groups.seen_live_blocks.lock().retain(|b| live.contains(b));
            self.groups.restored_from_blocks.lock().retain(|b, _| live.contains(b));
            self.groups.session_probes.lock().retain(|b, _| live.contains(b));
            *self.groups.restore_wait_started_at.lock() = None;
            return;
        }
        {
            let mut seen = self.groups.seen_live_blocks.lock();
            seen.extend(live.iter().cloned());
        }
        self.note_bound_sessions(&groups, &live_blocks, now);
        let grace_active = self.is_restore_grace_active(now);
        let flat = BridgeSettings::from_config(&self.get_config()).group_session_layout == GroupLayout::Flat;
        for group in groups.into_iter().filter(|g| !live.contains(&g.block_id)) {
            let was_seen_live = self.groups.seen_live_blocks.lock().contains(&group.block_id);
            if !was_seen_live && grace_active {
                continue;
            }
            // Re-checked under the write lock in case a concurrent restore RPC migrated this
            // group to a newly created live block while an earlier notice was posting.
            let Some(released) = self.release_closed_group_binding(&group, now) else { continue };
            match released {
                ClosedGroupRelease::Followed(next) => {
                    self.post_group_follow_notice(&next).await;
                    self.bring_followed_topic_into_group(&next).await;
                }
                released if flat => {
                    self.post_group_notice_colored(
                        &group.chat_id,
                        &format!("📌 {}", l("Terminal Tab Closed")),
                        &l("Unbound"),
                        "neutral",
                        &follow::closed_tab_notice_body(&released),
                    )
                    .await;
                }
                _ => {}
            }
        }
        // Prune closed unrelated tabs so `seen_live_blocks` and `restored_from_blocks` stay bounded.
        let active_group_blocks: HashSet<String> = self
            .topics
            .read()
            .group_bindings()
            .values()
            .map(|g| g.block_id.clone())
            .collect();
        self.groups
            .seen_live_blocks
            .lock()
            .retain(|b| live.contains(b) || active_group_blocks.contains(b));
        self.groups
            .restored_from_blocks
            .lock()
            .retain(|b, _| live.contains(b));
        self.groups.session_probes.lock().retain(|b, _| live.contains(b));
    }

    // MARK: - `/bind`, `/unbind` and the picker

    /// The live terminals of every session (`bindablePanes`), agents first.
    pub(crate) fn live_blocks(&self) -> Vec<LiveBlock> {
        let mut agents = Vec::new();
        let mut others = Vec::new();
        for session in self.bridge.list_sessions() {
            for window in &session.windows {
                for block in &window.blocks {
                    if block.exited.is_some() {
                        continue;
                    }
                    let live = LiveBlock { block: block.clone(), session_label: session.label.clone(), window_label: window.label.clone() };
                    if block_runs_agent(block) {
                        agents.push(live);
                    } else {
                        others.push(live);
                    }
                }
            }
        }
        agents.extend(others);
        agents
    }

    pub(crate) fn live_block(&self, block_id: &str) -> Option<LiveBlock> {
        self.live_blocks().into_iter().find(|b| b.block.block_id == block_id)
    }

    /// `/bind` or `/bind <name>`: binds at once when the name matches exactly one terminal,
    /// otherwise posts the picker.
    async fn handle_bind_command(self: &Arc<Self>, query: &str, msg: &FeishuInboundMessage) {
        if self.is_schedule_dedicated_group(&msg.chat_id) {
            let body = card20::escape_markdown_inline(&fugue_schedules::routing::dedicated_schedule_group_rejection_message());
            self.reply_status_card(msg, &format!("⏰ {}", l("Scheduled Task Group")), &l("Dedicated"), "orange", &body).await;
            return;
        }
        let candidates = self.live_blocks();
        let needle = query.trim().to_lowercase();
        if !needle.is_empty() {
            let matches: Vec<&LiveBlock> = candidates
                .iter()
                .filter(|b| [b.display_name(), b.session_label.clone(), b.block.title.clone()].iter().any(|s| s.to_lowercase().contains(&needle)))
                .collect();
            if matches.len() == 1 && self.bind_group(&msg.chat_id, "", &matches[0].block.block_id, &msg.sender_open_id).await {
                return;
            }
        }
        if candidates.is_empty() {
            self.reply_status_card(
                msg,
                &format!("📌 {}", l("Bind Group to Terminal Tab")),
                &l("No Tab"),
                "orange",
                &l("No open terminal tab in Fugue to bind. Open one on your Mac, or send a message to start a new session."),
            )
            .await;
            return;
        }
        let current = self.topics.read().group_binding_for_chat(&msg.chat_id).map(|g| g.block_id.clone());
        let options: Vec<LauncherOption> = candidates
            .iter()
            .take(40)
            .map(|b| {
                let marker = if block_runs_agent(&b.block) { "🤖" } else { "⌨️" };
                let suffix = if current.as_deref() == Some(b.block.block_id.as_str()) { format!(" · {}", l("Current")) } else { String::new() };
                LauncherOption { value: b.block.block_id.clone(), label: format!("{marker} {} — {}{suffix}", b.display_name(), b.session_label) }
            })
            .collect();
        let group_name = self.resolve_group_name(&msg.chat_id, "").await;
        let selected = current.unwrap_or_else(|| candidates[0].block.block_id.clone());
        let card = super::cards::build_group_bind_picker_card_object(&group_name, &msg.chat_id, &options, &selected, None);
        self.reply_card_in_place(msg, &card).await;
    }

    async fn handle_unbind_command(&self, msg: &FeishuInboundMessage) {
        if self.unbind_group(&msg.chat_id, true).await.is_none() {
            self.reply_status_card(msg, &format!("📌 {}", l("Group Unbound")), &l("Unbound"), "neutral", &l("This group is not bound to a terminal tab.")).await;
        }
    }

    /// The bind picker's buttons (`handleGroupBindSubmit`, `handleGroupBindCancel`).
    pub(crate) async fn handle_group_bind_action(self: &Arc<Self>, action: &FeishuInboundCardAction) -> Value {
        let op = action.value_map.get("op").cloned().unwrap_or_default();
        if op == "group_bind_cancel" {
            let card = card20::build_launcher_status_card_object(
                &format!("📌 {}", l("Bind Group to Terminal Tab")),
                &l("Cancelled"),
                "neutral",
                card20::DEFAULT_STATUS_SUBTITLE,
                &format!("<font color='grey'>{}</font>", card20::escape_markdown_inline(&l("Binding cancelled."))),
                None,
                card20::MAX_HEADER_TITLE_LENGTH,
            );
            return inline_response("info", &l("Binding cancelled."), Some(card));
        }
        let chat_id = action
            .value_map
            .get("chat")
            .cloned()
            .filter(|c| !c.trim().is_empty())
            .or_else(|| action.open_chat_id.clone())
            .unwrap_or_default()
            .trim()
            .to_string();
        if self.is_schedule_dedicated_group(&chat_id) {
            return inline_response("error", &fugue_schedules::routing::dedicated_schedule_group_rejection_message(), None);
        }
        let target = action.form_value.get("target_pane").cloned().unwrap_or_default();
        let block_id = self.block_for_card_value(&target);
        let Some(live) = block_id.as_deref().and_then(|b| self.live_block(b)) else {
            return inline_response("warning", &l("The selected terminal tab is no longer open."), None);
        };
        if !self.bind_group(&chat_id, "", &live.block.block_id, &action.operator_open_id).await {
            return inline_response("error", &l("Could not bind this group to the terminal tab."), None);
        }
        let tab_name = live.display_name();
        let card = card20::build_launcher_status_card_object(
            &format!("📌 {}", l("Group Bound to Terminal Tab")),
            &l("Bound"),
            "green",
            card20::DEFAULT_STATUS_SUBTITLE,
            &format!("✅ **{}** — {}", card20::escape_markdown_inline(&tab_name), card20::escape_markdown_inline(&live.session_label)),
            None,
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        inline_response("success", &lf!("Bound this group to %@", tab_name), Some(card))
    }

    /// A terminal a card names: a server block id, or the app's `block:<pane uuid>` / pane uuid
    /// of a topic it handed over.
    pub(crate) fn block_for_card_value(&self, raw: &str) -> Option<String> {
        let raw = raw.trim();
        if raw.is_empty() {
            return None;
        }
        if self.bridge.get_block(raw).is_some() {
            return Some(raw.to_string());
        }
        let pane = raw.strip_prefix("block:").unwrap_or(raw).to_lowercase();
        let topics = self.topics.read();
        topics
            .bindings()
            .values()
            .chain(topics.archived_by_block_id().values())
            .find(|b| b.pane_id.as_deref().map(str::to_lowercase).as_deref() == Some(pane.as_str()))
            .map(|b| b.block_id.clone())
            .filter(|b| self.bridge.get_block(b).is_some())
    }

    // MARK: - Names and notices

    /// `resolveGroupName`: the given name, the one known, the stored one, else Feishu's list.
    pub(crate) async fn resolve_group_name(&self, chat_id: &str, fallback: &str) -> String {
        let trimmed = fallback.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
        if let Some(known) = self.discovered_chats.read().iter().find(|c| c.chat_id == chat_id && !c.name.is_empty()) {
            return known.name.clone();
        }
        if let Some(stored) = self.topics.read().group_binding_for_chat(chat_id).map(|g| g.chat_name.clone()).filter(|n| !n.is_empty() && n != chat_id) {
            return stored;
        }
        self.resolve_available_group_chats().await.into_iter().find(|c| c.chat_id == chat_id).map(|c| c.name).unwrap_or_else(|| chat_id.to_string())
    }

    /// `resolveAvailableGroupChats`: the bot's groups from Feishu (remembered), else the last known.
    pub(crate) async fn resolve_available_group_chats(&self) -> Vec<FeishuDiscoveredChat> {
        let cfg = self.get_config();
        match self.messenger().list_chats(&cfg, 50).await {
            Ok(fresh) if !fresh.is_empty() => {
                self.set_discovered_chats(fresh.clone());
                fresh
            }
            Ok(_) => self.discovered_chats.read().clone(),
            Err(err) => {
                warn!(error = %err, "could not list the bot's Feishu chats");
                self.discovered_chats.read().clone()
            }
        }
    }

    /// A status card (`buildLauncherStatusCardData` with a mention of `mention`, never the owner
    /// in its place unless `fallback_to_owner`).
    pub(crate) fn notice_card(&self, title: &str, tag: &str, color: &str, body: &str, mention: Option<&str>, fallback_to_owner: bool) -> Value {
        let settings = self.auth_settings();
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        let mention = auth::resolved_mention_open_id(mention, fallback_to_owner, &settings, bot.as_deref());
        card20::build_launcher_status_card_object(title, tag, color, card20::DEFAULT_STATUS_SUBTITLE, body, mention.as_deref(), card20::MAX_HEADER_TITLE_LENGTH)
    }

    /// `replyCardInPlace`: a reply to the message, in its thread when it is in one.
    pub(crate) async fn reply_card_in_place(&self, msg: &FeishuInboundMessage, card: &Value) {
        if msg.message_id.is_empty() {
            return;
        }
        let in_thread = msg.root_id.as_deref().is_some_and(|r| !r.is_empty());
        let cfg = self.get_config();
        if let Err(err) = self.messenger().reply_card(&cfg, &msg.message_id, card, in_thread).await {
            warn!(message = %msg.message_id, error = %err, "failed to answer a Feishu message");
        }
    }

    /// `postGroupNotice(to:)` of the inbound router: a neutral notice quoting the message.
    async fn reply_group_notice(&self, msg: &FeishuInboundMessage, title: &str, tag: &str, body: &str) {
        let card = self.notice_card(title, tag, "neutral", body, Some(&msg.sender_open_id), false);
        self.reply_notice_card(msg, None, "", &card).await;
    }

    /// `replyNoticeCard`: in a flat conversation the card quotes the message in the chat;
    /// otherwise it lands in the thread of the message's root (or `fallback_root`).
    pub(crate) async fn reply_notice_card(&self, msg: &FeishuInboundMessage, binding: Option<&TopicBinding>, fallback_root: &str, card: &Value) {
        let message_root = msg.root_id.as_deref().filter(|r| !r.is_empty());
        let layout = match binding {
            Some(b) => b.layout_for_root(message_root.filter(|r| b.is_known_root_message_id(r)).unwrap_or(&b.root_message_id)),
            None => self.session_layout_for(if msg.chat_type.is_empty() { "p2p" } else { &msg.chat_type }),
        };
        let cfg = self.get_config();
        if layout == SessionLayout::Flat && !msg.message_id.is_empty() {
            if let Err(err) = self.messenger().reply_card(&cfg, &msg.message_id, card, false).await {
                warn!(message = %msg.message_id, error = %err, "failed to answer a Feishu message");
            }
            return;
        }
        let root = message_root.unwrap_or(fallback_root);
        if root.is_empty() {
            return;
        }
        if let Err(err) = self.messenger().reply_card_in_thread(&cfg, root, card).await {
            warn!(root, error = %err, "failed to post a notice in a Feishu topic");
        }
    }

    /// `postGroupNotice(chatID:)`: a blue notice posted to the group.
    pub(crate) async fn post_group_notice(&self, chat_id: &str, title: &str, tag: &str, body: &str) {
        self.post_group_notice_colored(chat_id, title, tag, "blue", body).await;
    }

    async fn post_group_notice_colored(&self, chat_id: &str, title: &str, tag: &str, color: &str, body: &str) {
        let card = card20::build_launcher_status_card_object(title, tag, color, card20::DEFAULT_STATUS_SUBTITLE, body, None, card20::MAX_HEADER_TITLE_LENGTH);
        let cfg = self.get_config();
        if let Err(err) = self.messenger().post_card(&cfg, chat_id, "chat_id", &card).await {
            warn!(chat = chat_id, error = %err, "failed to post a group notice");
        }
    }

    // MARK: - `feishu.groups.*`

    /// The tab menu's binding RPCs: `list`, `bind {chat_id, chat_name?, block_id}`,
    /// `create_and_bind {block_id}`, `unbind {chat_id}`.
    pub async fn handle_groups_rpc(self: &Arc<Self>, method: &str, params: &Value) -> Result<Value> {
        let text = |key: &str| params.get(key).and_then(Value::as_str).map(str::trim).unwrap_or("").to_string();
        match method {
            "feishu.groups.list" => Ok(json!({ "groups": self.group_binding_dtos() })),
            "feishu.groups.bind" => {
                let (chat_id, block_id) = (text("chat_id"), text("block_id"));
                if chat_id.is_empty() || block_id.is_empty() {
                    return Err(anyhow!("chat_id and block_id are required"));
                }
                if self.is_schedule_dedicated_group(&chat_id) {
                    return Err(anyhow!(fugue_schedules::routing::dedicated_schedule_group_rejection_message()));
                }
                let owner = self.auth_settings().trimmed_owner_open_id().to_string();
                if !self.bind_group(&chat_id, &text("chat_name"), &block_id, &owner).await {
                    return Err(anyhow!(l("Could not bind this group to the terminal tab.")));
                }
                Ok(json!({ "groups": self.group_binding_dtos() }))
            }
            "feishu.groups.create_and_bind" => {
                let block_id = text("block_id");
                if self.bridge.get_block(&block_id).is_none() {
                    return Err(anyhow!("block not found: {block_id}"));
                }
                let owner = auth::effective_owner_open_id(&self.auth_settings());
                let created = self
                    .create_group_chat_for_block(&block_id, &owner)
                    .await
                    .map_err(|err| anyhow!(lf!("Could not create a Feishu group (the bot needs the im:chat:create permission): %@", err.to_string())))?;
                if !self.bind_group(&created.chat_id, &created.name, &block_id, &owner).await {
                    return Err(anyhow!(l("Could not bind this group to the terminal tab.")));
                }
                Ok(json!({ "chat_id": created.chat_id, "chat_name": created.name, "groups": self.group_binding_dtos() }))
            }
            "feishu.topic.title" => self.update_topic_title(&text("block_id"), &text("title")).await,
            "feishu.groups.unbind" => {
                let removed = self.unbind_group(&text("chat_id"), true).await;
                Ok(json!({ "removed": removed.is_some(), "groups": self.group_binding_dtos() }))
            }
            other => Err(anyhow!("unknown method {other}")),
        }
    }

    /// The flat groups' bindings as `feishu.status` and `feishu.groups.list` list them.
    pub fn group_binding_dtos(&self) -> Vec<fugue_protocol::FeishuGroupBindingDto> {
        self.topics
            .read()
            .group_bindings()
            .values()
            .map(|g| fugue_protocol::FeishuGroupBindingDto {
                chat_id: g.chat_id.clone(),
                chat_name: g.chat_name.clone(),
                block_id: g.block_id.clone(),
                bound_at_ms: Some(g.bound_at.timestamp_millis()),
            })
            .collect()
    }
}

/// The `feishu.groups.*` methods and `feishu.topic.title` (asynchronous: they post to Feishu).
pub fn handles(method: &str) -> bool {
    method.starts_with("feishu.groups.") || method == "feishu.topic.title"
}

/// `messageHasDeliverableContent`: text, images, files or voice messages.
fn has_deliverable_content(msg: &FeishuInboundMessage, trimmed: &str) -> bool {
    !trimmed.is_empty() || !msg.image_keys.is_empty() || !msg.file_attachments.is_empty()
}
