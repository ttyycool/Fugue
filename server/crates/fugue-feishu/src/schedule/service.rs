//! The scheduler inside fugue-server: its requests (`feishu.schedule.*`, feature
//! `feishu_schedules.v1`) and the host the engine runs against. A port of what the Mac app's
//! `FeishuBridgeCoordinator` did around `FeishuScheduleEngine`: `dispatchScheduledTask` (start
//! the agent in a new tab, post the run's topic), the pane probe, tab cleanup and the alert cards.
//!
//! The scheduler runs while the Feishu bridge is on (`reconcile_runtime`), whether or not the
//! Terminal app is connected. Tasks and runs live in the server's persistent directory
//! (`feishu-schedules.json` and the others the app used); the app hands its own over once
//! (`feishu.schedule.import`).

use super::card_text;
use crate::card20::{self, SessionLayout, TopicRootCardInput};
use crate::FeishuService;
use anyhow::{anyhow, bail, Result};
use chrono::{DateTime, TimeZone, Utc};
use fugue_conversations::i18n::l;
use fugue_conversations::{lf, private_file};
use fugue_protocol::{FeishuConfigDto, Phase};
use fugue_schedules::calendar;
use fugue_schedules::engine::{NewTaskInput, ScheduleEngine};
use fugue_schedules::host::{DispatchRequest, DispatchResult, ScheduleHost};
use fugue_schedules::model::{
    AgentActivityState, DeliveryMode, OptionalDoublePatch, PaneActivityProbeResult, PreconditionPatch, RunOutcome,
    ScheduleBlockedReminderContext, ScheduleCalendarAlertContext, ScheduleFailureAlertContext, ScheduleLiveBoundPane,
    ScheduleMissedAlertContext, SchedulePrecondition, ScheduledTask, ScheduledTaskPatch, TriggerKind,
};
use fugue_schedules::model::AgentActivityState as CardState;
use fugue_schedules::routing::{self, ResolvedScheduleDestination, SessionBoundTopic, SessionTopicRoot};
use fugue_schedules::store::{AppScheduleFiles, ScheduleStore};
use fugue_schedules::tab_cleanup::TabCleanupSnapshot;
use fugue_schedules::title;
use fugue_schedules::types::{CalendarDayType, LauncherAgent, ScheduleSettings, ScheduleTarget, ScheduleTrigger};
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use tracing::{info, warn};

/// Advertised in `server.version`'s `features`.
pub const FEATURE: &str = "feishu_schedules.v1";

/// An agent idle for this long after it worked has stopped: one look of the scheduler.
const IDLE_FOR: chrono::Duration = chrono::Duration::seconds(15);

/// Whether `method` is one of the scheduler's requests.
pub fn handles(method: &str) -> bool {
    method.starts_with("feishu.schedule.")
}

/// `/schedule …` or `/schedules …`: the arguments (`FeishuSlashCommand.parseScheduleArgs`).
pub fn parse_schedule_args(text: &str) -> Option<String> {
    let trimmed = text.trim();
    let lower = trimmed.to_lowercase();
    for command in ["/schedule", "/schedules"] {
        if lower == command {
            return Some(String::new());
        }
        let rest = lower.strip_prefix(command);
        if rest.is_some_and(|r| r.starts_with([' ', '\t', '\n'])) {
            return Some(trimmed[command.len()..].trim().to_string());
        }
    }
    None
}

/// The engine and its host, owned by the `FeishuService`.
pub struct ScheduleRuntime {
    pub engine: Arc<ScheduleEngine<FeishuScheduleHost>>,
    pub host: Arc<FeishuScheduleHost>,
}

/// How the scheduler posts to Feishu: the bot's IM client, a recording fake in tests.
pub trait ScheduleMessenger: Send + Sync + 'static {
    /// A new message (card) to `receive_id`; its message id.
    fn post_card<'a>(&'a self, cfg: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>>;
    /// A card replied inside the topic of `root_message_id`; its message id.
    fn reply_card_in_thread<'a>(&'a self, cfg: &'a FeishuConfigDto, root_message_id: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>>;
}

struct ImMessenger(Arc<crate::im::FeishuIMClient>);

impl ScheduleMessenger for ImMessenger {
    fn post_card<'a>(&'a self, cfg: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(self.0.post_card(cfg, card, Some(receive_id), Some(receive_id_type)))
    }

    fn reply_card_in_thread<'a>(&'a self, cfg: &'a FeishuConfigDto, root_message_id: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(self.0.reply_card_in_thread(cfg, root_message_id, card))
    }
}

/// What the scheduler remembers beside the engine's files: the dedicated workspace's session.
#[derive(Debug, Default, Clone, serde::Serialize, serde::Deserialize)]
struct WorkspaceState {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    dedicated_session_id: Option<String>,
}

/// A silent run's topic, posted only when the run first sends to Feishu.
#[derive(Debug, Clone)]
struct SilentRunContext {
    task_id: String,
    session_id: String,
    destination: ResolvedScheduleDestination,
    rendered_title: String,
    tab_label: String,
    agent_name: String,
    workspace_name: String,
    display_path: String,
}

pub struct FeishuScheduleHost {
    service: Weak<FeishuService>,
    messenger: parking_lot::RwLock<Arc<dyn ScheduleMessenger>>,
    /// Extra `agent.launch` parameters (tests: the block's shell).
    launch_overrides: Mutex<Option<serde_json::Map<String, Value>>>,
    revision: AtomicU64,
    /// Blocks of silent runs: no topic, but the server's all the same (the app must not open one).
    silent_runs: Mutex<HashSet<String>>,
    /// What a silent run's topic would be, by block: its first `fugue feishu send` posts it
    /// (`materializeSilentScheduledTopic`).
    silent_contexts: Mutex<HashMap<String, SilentRunContext>>,
    /// Blocks an agent was seen running in (`hasObservedForegroundAgent`).
    observed_agents: Mutex<HashSet<String>>,
    /// Restored blocks seen on this server run: `new_block_id -> (old_block_id, restored_at)`.
    restored_blocks: Mutex<HashMap<String, (Option<String>, DateTime<Utc>)>>,
    /// Explicit Feishu user follow-up interactions recorded per block (complements the server's
    /// `block_last_user_input_ms` for bridges without PTY-level tracking).
    user_interactions: Mutex<HashMap<String, DateTime<Utc>>>,
    /// Serializes dedicated workspace lookup/creation so concurrent due tasks never open
    /// duplicate workspaces.
    launch_session_lock: tokio::sync::Mutex<()>,
    workspace_path: PathBuf,
    workspace: Mutex<WorkspaceState>,
    /// The custom calendars file, named in the calendar alerts.
    custom_calendars_path: PathBuf,
}

impl FeishuScheduleHost {
    fn new(service: Weak<FeishuService>, messenger: Arc<dyn ScheduleMessenger>, state_dir: &Path) -> Self {
        let workspace_path = state_dir.join("feishu-schedule-workspace.json");
        let workspace = std::fs::read(&workspace_path)
            .ok()
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or_default();
        Self {
            service,
            messenger: parking_lot::RwLock::new(messenger),
            launch_overrides: Mutex::new(None),
            revision: AtomicU64::new(1),
            silent_runs: Mutex::new(HashSet::new()),
            silent_contexts: Mutex::new(HashMap::new()),
            observed_agents: Mutex::new(HashSet::new()),
            restored_blocks: Mutex::new(HashMap::new()),
            user_interactions: Mutex::new(HashMap::new()),
            launch_session_lock: tokio::sync::Mutex::new(()),
            workspace_path,
            workspace: Mutex::new(workspace),
            custom_calendars_path: calendar::default_local_calendars_path(state_dir),
        }
    }

    fn service(&self) -> Option<Arc<FeishuService>> {
        self.service.upgrade()
    }

    /// Replaces how the scheduler posts to Feishu (tests record instead of sending).
    pub fn set_messenger(&self, messenger: Arc<dyn ScheduleMessenger>) {
        *self.messenger.write() = messenger;
    }

    fn messenger(&self) -> Arc<dyn ScheduleMessenger> {
        Arc::clone(&self.messenger.read())
    }

    /// Parameters added to every `agent.launch` the scheduler makes (tests: a stub shell).
    pub fn set_launch_overrides(&self, overrides: Option<serde_json::Map<String, Value>>) {
        *self.launch_overrides.lock() = overrides;
    }

    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Relaxed)
    }

    fn bump(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
    }

    pub fn dedicated_session_id(&self) -> Option<String> {
        self.workspace.lock().dedicated_session_id.clone()
    }

    /// Returns the live dedicated schedule workspace session if one is open, matching first by
    /// remembered `dedicated_session_id` and otherwise healing by workspace name so restarts never
    /// report a live restored workspace as closed or create a duplicate.
    fn resolve_live_dedicated_session(
        &self,
        sessions: &[fugue_protocol::SessionSnapshot],
        settings: &ScheduleSettings,
    ) -> Option<(String, bool)> {
        if let Some(id) = self.dedicated_session_id() {
            if let Some(found) = sessions.iter().find(|s| s.session_id.eq_ignore_ascii_case(&id)) {
                return Some((found.session_id.clone(), false));
            }
        }
        if !settings.use_dedicated_workspace {
            return None;
        }
        let target_name = settings.resolved_workspace_name();
        let found = sessions
            .iter()
            .find(|s| session_label_matches_workspace(&s.label, &target_name))?;
        self.remember_dedicated_session(Some(found.session_id.clone()));
        Some((found.session_id.clone(), true))
    }

    pub(crate) fn note_restored_block(&self, new_block_id: &str, old_block_id: Option<&str>, now: DateTime<Utc>) {
        self.restored_blocks
            .lock()
            .insert(new_block_id.to_string(), (old_block_id.map(String::from), now));
    }

    pub(crate) fn note_user_interaction(&self, block_id: &str, now: DateTime<Utc>) {
        let mut map = self.user_interactions.lock();
        let entry = map.entry(block_id.to_string()).or_insert(now);
        if now > *entry {
            *entry = now;
        }
    }

    pub(crate) fn note_restored_session(
        &self,
        new_session_id: &str,
        restored_from_session_id: Option<&str>,
        label: &str,
    ) -> bool {
        let new_id = new_session_id.trim();
        if new_id.is_empty() {
            return false;
        }
        let remembered = self.dedicated_session_id();
        if let (Some(rem), Some(old)) = (remembered.as_deref(), restored_from_session_id.map(str::trim).filter(|s| !s.is_empty())) {
            if rem.eq_ignore_ascii_case(old) {
                if !rem.eq_ignore_ascii_case(new_id) {
                    self.remember_dedicated_session(Some(new_id.to_string()));
                    self.bump();
                }
                return true;
            }
        }
        let settings = self.settings();
        if !settings.use_dedicated_workspace {
            return false;
        }
        let remembered_live = remembered
            .as_deref()
            .zip(self.service())
            .is_some_and(|(id, svc)| svc.bridge.list_sessions().iter().any(|s| s.session_id.eq_ignore_ascii_case(id)));
        if !remembered_live && session_label_matches_workspace(label, &settings.resolved_workspace_name()) {
            self.remember_dedicated_session(Some(new_id.to_string()));
            self.bump();
            return true;
        }
        false
    }

    fn remember_dedicated_session(&self, session_id: Option<String>) {
        let snapshot = {
            let mut ws = self.workspace.lock();
            ws.dedicated_session_id = session_id;
            ws.clone()
        };
        if let Ok(raw) = serde_json::to_vec_pretty(&snapshot) {
            let _ = private_file::write_private_file(&self.workspace_path, &raw);
        }
    }

    pub fn silent_run_blocks(&self) -> Vec<String> {
        self.silent_runs.lock().iter().cloned().collect()
    }

    fn config(&self) -> FeishuConfigDto {
        self.service().map(|s| s.get_config()).unwrap_or_default()
    }

    /// `resolvedMentionOpenID(preferred:)`: `preferred` when it is a person other than the bot,
    /// else the owner.
    fn mention_for(&self, preferred: &str, settings: &ScheduleSettings) -> Option<String> {
        let bot = self
            .service()
            .and_then(|s| s.runtime.read().bot_identity.bot_open_id.clone())
            .unwrap_or_default();
        card20::sanitized_mention_open_id(Some(preferred))
            .filter(|p| *p != bot)
            .or_else(|| self.mention_open_id(settings))
    }

    /// `resolvedMentionOpenID(preferred: owner)`: the owner, unless it is the bot itself.
    fn mention_open_id(&self, settings: &ScheduleSettings) -> Option<String> {
        let owner = routing::resolved_direct_open_id(settings);
        let clean = card20::sanitized_mention_open_id(Some(owner.as_str()))?;
        let bot = self
            .service()
            .and_then(|s| s.runtime.read().bot_identity.bot_open_id.clone())
            .unwrap_or_default();
        (clean != bot).then_some(clean)
    }

    /// The server's own topics in group chats, as the routing rules see a session's topics. The
    /// app's topics and flat-group bindings are the app's and are not seen here.
    fn session_bound_topics(&self) -> Vec<SessionBoundTopic> {
        let Some(service) = self.service() else { return Vec::new() };
        let topics = service.topics.read();
        topics
            .bindings()
            .values()
            .filter_map(|b| {
                let chat = b.chat_id.clone().filter(|c| c.starts_with("oc_"))?;
                b.active.then(|| SessionBoundTopic {
                    scheduled_task_id: b.scheduled_task_id.clone(),
                    activity_state: AgentActivityState::Working,
                    chat_id: Some(chat.clone()),
                    chat_type: Some("group".into()),
                    roots: vec![SessionTopicRoot {
                        root_message_id: b.root_message_id.clone(),
                        chat_id: Some(chat),
                        chat_type: Some("group".into()),
                    }],
                })
            })
            .collect()
    }

    pub(crate) fn is_session_bound_group(&self, chat_id: &str) -> bool {
        routing::is_session_bound_group(chat_id, &[], &self.session_bound_topics(), &HashSet::new())
    }

    fn validate_alert_group_target(&self, chat_id: &str) -> Option<String> {
        if self.is_session_bound_group(chat_id) {
            return Some(routing::session_bound_group_execution_rejection_message(chat_id));
        }
        self.validate_group_target(chat_id)
    }

    /// `postScheduleAlertCard`: a status card to the task's target (an unavailable group falls
    /// back to the owner's direct messages).
    async fn post_alert_card(&self, target: &ScheduleTarget, kind: &str, title: &str, tag_text: &str, tag_color: &str, body: &str) -> bool {
        let settings = self.settings();
        if !self.bridge_active() {
            return false;
        }
        let validator = |chat: &str| self.validate_alert_group_target(chat);
        let resolved = match routing::resolve_alert_destination(target, &settings, Some(&validator)) {
            Ok(resolved) => resolved,
            Err(err) => {
                warn!(kind, error = %err, "no destination for a schedule alert");
                return false;
            }
        };
        let card = card20::build_launcher_status_card_object(
            title,
            tag_text,
            tag_color,
            card20::DEFAULT_STATUS_SUBTITLE,
            body,
            self.mention_open_id(&settings).as_deref(),
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        let cfg = self.config();
        let dest = &resolved.destination;
        match self.messenger().post_card(&cfg, dest.receive_id(), dest.receive_id_type(), &card).await {
            Ok(_) => true,
            Err(err) if matches!(dest, ResolvedScheduleDestination::Group { .. }) && is_group_chat_unavailable(&err.to_string()) => {
                warn!(kind, error = %err, "schedule alert group unavailable; falling back to the owner's direct messages");
                let Ok(direct) = routing::resolve_destination_for_target(&ScheduleTarget::Direct, &settings) else {
                    return false;
                };
                self.messenger()
                    .post_card(&cfg, direct.receive_id(), direct.receive_id_type(), &card)
                    .await
                    .is_ok()
            }
            Err(err) => {
                warn!(kind, error = %err, "failed to send a schedule alert");
                false
            }
        }
    }

    /// The tab a block is in: its window id, how many terminals the tab holds, and whether the
    /// server has any other tab.
    fn tab_of(&self, block_id: &str) -> Option<(String, usize, bool)> {
        let service = self.service()?;
        let sessions = service.bridge.list_sessions();
        let mut found: Option<(String, usize)> = None;
        let mut windows = 0usize;
        for session in &sessions {
            for window in &session.windows {
                windows += 1;
                if window.blocks.iter().any(|b| b.block_id == block_id) {
                    found = Some((window.window_id.clone(), window.blocks.len()));
                }
            }
        }
        found.map(|(window, count)| (window, count, windows > 1))
    }

    fn activity_state_of(block: &fugue_protocol::BlockSnapshot) -> Option<AgentActivityState> {
        if block.exited.is_some() {
            return Some(AgentActivityState::Exited);
        }
        block.activity.as_ref().map(|a| match a.phase {
            Phase::Working => AgentActivityState::Working,
            Phase::Blocked => AgentActivityState::Blocked,
            Phase::Done => AgentActivityState::Done,
            Phase::Error => AgentActivityState::Error,
            Phase::Idle => AgentActivityState::Idle,
        })
    }

    /// Whether a run's agent has worked and stopped. Its terminal is the run's own, so work there
    /// is the run's. An agent that is not "done" but idle (the user typed there, or it does not say
    /// "done") may be so for a moment while it starts: not before it has been for `IDLE_FOR`.
    fn has_finished(activity: &fugue_protocol::BlockActivity, now: DateTime<Utc>) -> bool {
        match activity.phase {
            // A turn that only asked something does not end in "done".
            Phase::Done => activity.turn > 0,
            Phase::Idle => activity.own_turn > 0 && now.timestamp_millis() - activity.since_ms >= IDLE_FOR.num_milliseconds(),
            Phase::Working | Phase::Blocked | Phase::Error => false,
        }
    }

    fn agent_seen(block: &fugue_protocol::BlockSnapshot) -> bool {
        block.agent.is_some() || block.activity.as_ref().is_some_and(|a| a.agent.is_some())
    }

    fn is_idle_interactive_shell(service: &Arc<FeishuService>, block: &fugue_protocol::BlockSnapshot) -> bool {
        if block.exited.is_some() {
            return false;
        }
        match service.bridge.block_is_interactive_shell(&block.block_id) {
            Some(is_shell) => is_shell,
            None => crate::bridge::groups::is_interactive_shell(block)
                && crate::bridge::groups::shell_in_foreground(block),
        }
    }

    fn is_recognized_agent_in_foreground(block: &fugue_protocol::BlockSnapshot) -> bool {
        block.exited.is_none()
            && (crate::bridge::sync::block_runs_agent(block)
                || fugue_agents::detect::agent_by_program(&block.program_name).is_some())
    }

    fn has_explicit_quiescent_agent_state(block: &fugue_protocol::BlockSnapshot) -> bool {
        if block.exited.is_some() {
            return true;
        }
        let status_is_quiescent = || {
            !block.statuses.is_empty()
                && matches!(
                    crate::bridge::sync::block_state(&fugue_protocol::BlockSnapshot {
                        activity: None,
                        ..block.clone()
                    }),
                    crate::bridge::topics::TopicActivityState::Idle
                        | crate::bridge::topics::TopicActivityState::Done
                        | crate::bridge::topics::TopicActivityState::Error
                        | crate::bridge::topics::TopicActivityState::Exited
                )
        };
        if let Some(activity) = &block.activity {
            return match activity.phase {
                Phase::Working | Phase::Blocked => false,
                Phase::Done | Phase::Error => true,
                Phase::Idle => {
                    activity.source != fugue_protocol::Source::Process
                        || activity.turn > 0
                        || status_is_quiescent()
                }
            };
        }
        status_is_quiescent()
    }

    /// True when the live foreground process is neither an idle interactive shell nor a
    /// recognized coding agent whose reported status is explicitly quiescent (idle/done/error/exited).
    fn has_busy_foreground_process(service: &Arc<FeishuService>, block: &fugue_protocol::BlockSnapshot) -> bool {
        if block.exited.is_some() {
            return false;
        }
        if Self::is_idle_interactive_shell(service, block) {
            return false;
        }
        if Self::is_recognized_agent_in_foreground(block) {
            return !Self::has_explicit_quiescent_agent_state(block);
        }
        true
    }

    /// Whether a newly opened dispatch block already has a started/running agent (or produced a
    /// turn) so it must be preserved and handed to idle cleanup rather than closed immediately on
    /// topic-card initialization failure.
    fn block_has_started_agent(block: &fugue_protocol::BlockSnapshot) -> bool {
        if block.exited.is_some() {
            return false;
        }
        if Self::agent_seen(block) || fugue_agents::detect::agent_by_program(&block.program_name).is_some() {
            return true;
        }
        block
            .activity
            .as_ref()
            .is_some_and(|a| a.turn > 0 || matches!(a.phase, Phase::Working | Phase::Blocked | Phase::Done))
    }

    /// Closes a newly created dispatch tab when initialization failed before any agent started.
    /// Returns true if the tab is gone (closed or already missing), false if it stays open.
    fn cleanup_failed_dispatch_tab(&self, service: &Arc<FeishuService>, block_id: &str) -> bool {
        let Some(block) = service.bridge.get_block(block_id) else {
            return true;
        };
        if Self::block_has_started_agent(&block) {
            return false;
        }
        let Some((window_id, count, has_other_tab)) = self.tab_of(block_id) else {
            return false;
        };
        if count != 1 || !has_other_tab {
            return false;
        }
        if service.bridge.close_window(&window_id).is_ok() {
            info!(block = %block_id, "closed empty scheduled tab after failed topic card initialization");
            true
        } else {
            false
        }
    }

    /// `launchAgent` dispatch: a new tab (or session) running the agent, then its topic.
    async fn dispatch_launch(
        &self,
        service: &Arc<FeishuService>,
        request: &DispatchRequest,
        destination: &ResolvedScheduleDestination,
        rendered_title: &str,
        settings: &ScheduleSettings,
    ) -> DispatchResult {
        let task = &request.task;
        let home = default_home();
        let expanded_dir = expand_user_path(&task.working_directory, &home);
        if !Path::new(&expanded_dir).is_dir() {
            return DispatchResult::failed(lf!("Directory does not exist: %@", task.working_directory.clone()));
        }
        let tab_label = format!("⏰ {}", task.name);
        let prompt = fugue_schedules::engine::effective_launch_prompt(task);
        let mut params = json!({
            "agent": task.agent.launch_id(),
            "cwd": expanded_dir,
            "label": tab_label,
            "prompt": if task.silent { prompt } else { task.prompt.clone() },
            "env": { "TZ": request.time_zone_id },
            // A scheduled run posts where its task says, not in its session's default group.
            "feishu_route": "none",
        });
        if let Some(command) = &task.agent_command {
            params["agent_command"] = json!(command);
        }
        if let Some(model) = task.model.as_deref().filter(|m| !m.trim().is_empty()) {
            params["model"] = json!(model);
        }
        if let Some(effort) = task.effort.as_deref().filter(|e| !e.trim().is_empty()) {
            params["effort"] = json!(effort);
        }
        let (block_id, session_id, workspace_name) = {
            let _launch_guard = self.launch_session_lock.lock().await;
            let sessions = service.bridge.list_sessions();
            let workspace_name;
            if settings.use_dedicated_workspace {
                workspace_name = settings.resolved_workspace_name();
                let existing = self.resolve_live_dedicated_session(&sessions, settings);
                params["focus"] = json!(false);
                match existing {
                    Some((session_id, _)) => {
                        params["target"] = json!({"kind": "new_window", "session_id": session_id});
                    }
                    None => {
                        params["target"] = json!("new_session");
                        params["session_label"] = json!(workspace_name);
                    }
                }
            } else if let Some(first) = sessions.first() {
                workspace_name = first.label.clone();
                params["target"] = json!({"kind": "new_window", "session_id": first.session_id});
            } else {
                workspace_name = task.name.clone();
                params["target"] = json!("new_session");
                params["session_label"] = json!(task.name);
            }
            if let Some(extra) = self.launch_overrides.lock().clone() {
                for (key, value) in extra {
                    params[key] = value;
                }
            }
            let launched = match service.bridge.launch_agent(&params) {
                Ok(v) => v,
                Err(err) => {
                    warn!(task = %task.id, error = %err, "scheduled agent launch failed");
                    return DispatchResult::failed(l("Failed to create terminal Tab."));
                }
            };
            let block_id = launched.get("block_id").and_then(Value::as_str).unwrap_or_default().to_string();
            let session_id = launched.get("session_id").and_then(Value::as_str).unwrap_or_default().to_string();
            if block_id.is_empty() {
                return DispatchResult::failed(l("Failed to create terminal Tab."));
            }
            if settings.use_dedicated_workspace && self.dedicated_session_id().as_deref() != Some(session_id.as_str()) {
                self.remember_dedicated_session(Some(session_id.clone()));
            }
            (block_id, session_id, workspace_name)
        };
        let agent_name = task.agent.display_name();
        let display_path = abbreviate_home(&expanded_dir, &home);
        if task.silent {
            self.silent_runs.lock().insert(block_id.clone());
            self.silent_contexts.lock().insert(
                block_id.clone(),
                SilentRunContext {
                    task_id: task.id.clone(),
                    session_id: session_id.clone(),
                    destination: destination.clone(),
                    rendered_title: rendered_title.to_string(),
                    tab_label: tab_label.clone(),
                    agent_name: agent_name.to_string(),
                    workspace_name: workspace_name.clone(),
                    display_path: display_path.clone(),
                },
            );
            self.bump();
            return DispatchResult {
                outcome: RunOutcome::Dispatched,
                message_id: None,
                pane_id: Some(block_id),
                detail: lf!("Started %@ silently in %@", agent_name, workspace_name),
            };
        }

        let root_card = run_topic_root_card(service, &block_id, agent_name, &tab_label, &workspace_name, &display_path, rendered_title, destination);
        let cfg = service.get_config();
        let root_id = match self
            .messenger()
            .post_card(&cfg, destination.receive_id(), destination.receive_id_type(), &root_card)
            .await
        {
            Ok(id) => id,
            Err(err) => {
                warn!(task = %task.id, error = %err, "failed to post a scheduled run's topic");
                let closed = self.cleanup_failed_dispatch_tab(service, &block_id);
                return DispatchResult {
                    outcome: RunOutcome::Failed,
                    message_id: None,
                    pane_id: (!closed).then_some(block_id),
                    detail: l("Failed to initialize Feishu topic card."),
                };
            }
        };
        // The run's output streams into the topic as Card 2.0 segments (`bridge::sync`).
        service.bind_scheduled_block(&block_id, &session_id, destination, &root_id, None, &task.id, rendered_title);
        self.bump();
        DispatchResult {
            outcome: RunOutcome::Dispatched,
            message_id: Some(root_id),
            pane_id: Some(block_id),
            detail: lf!("Started %@ in %@", agent_name, workspace_name),
        }
    }
}

/// A scheduled run's topic root card (`buildTopicRootCardObject` as the run posts it).
#[allow(clippy::too_many_arguments)]
fn run_topic_root_card(
    service: &FeishuService,
    block_id: &str,
    agent_name: &str,
    tab_label: &str,
    workspace_name: &str,
    display_path: &str,
    rendered_title: &str,
    destination: &ResolvedScheduleDestination,
) -> Value {
    let cfg = service.get_config();
    let mut root_input = TopicRootCardInput {
        agent_name: agent_name.to_string(),
        tab_title: tab_label.to_string(),
        workspace_name: workspace_name.to_string(),
        display_path: display_path.to_string(),
        activity_state: CardState::Working,
        block_id: block_id.to_string(),
        layout: SessionLayout::Topic,
        custom_title: Some(card20::truncated_topic_title(rendered_title, card20::MAX_CUSTOM_HEADER_TITLE_LENGTH)),
        ..Default::default()
    };
    // The web terminal, relay and share buttons as the launcher's topics get them.
    let (chat_type, chat_id) = if destination.receive_id_type() == "chat_id" {
        ("group", Some(destination.receive_id()))
    } else {
        ("p2p", None)
    };
    service.fill_root_card_options(&mut root_input, &cfg, chat_type, chat_id);
    card20::build_topic_root_card_object(&root_input)
}

impl FeishuService {
    /// Whether `block_id` is a silent scheduled run that has no topic yet
    /// (`hasPendingSilentScheduledTopic`).
    pub(crate) fn has_pending_silent_scheduled_topic(&self, block_id: &str) -> bool {
        self.schedules.get().is_some_and(|rt| rt.host.silent_contexts.lock().contains_key(block_id))
    }

    /// `materializeSilentScheduledTopic`: a silent run's first send to its own topic posts the
    /// topic it skipped (root card in the task's target, bound and streamed from now on). The
    /// new root message id, or None when `block_id` is not such a run.
    pub(crate) async fn materialize_silent_scheduled_topic(&self, block_id: &str) -> Result<Option<String>> {
        let Some(rt) = self.schedules.get() else { return Ok(None) };
        if let Some(existing) = self.topics.read().binding(block_id) {
            rt.host.silent_contexts.lock().remove(block_id);
            return Ok(Some(existing.root_message_id.clone()));
        }
        let Some(ctx) = rt.host.silent_contexts.lock().get(block_id).cloned() else { return Ok(None) };
        let card = run_topic_root_card(
            self,
            block_id,
            &ctx.agent_name,
            &ctx.tab_label,
            &ctx.workspace_name,
            &ctx.display_path,
            &ctx.rendered_title,
            &ctx.destination,
        );
        let cfg = self.get_config();
        let root_id = rt
            .host
            .messenger()
            .post_card(&cfg, ctx.destination.receive_id(), ctx.destination.receive_id_type(), &card)
            .await?;
        if rt.host.silent_contexts.lock().remove(block_id).is_none() {
            // Another send got there first.
            if let Some(existing) = self.topics.read().binding(block_id) {
                return Ok(Some(existing.root_message_id.clone()));
            }
        }
        self.bind_scheduled_block(block_id, &ctx.session_id, &ctx.destination, &root_id, None, &ctx.task_id, &ctx.rendered_title);
        rt.host.silent_runs.lock().remove(block_id);
        rt.engine.mark_active_run_observed_working(block_id);
        rt.engine.record_topic_root_message_id(&root_id, block_id);
        rt.host.bump();
        Ok(Some(root_id))
    }
}

impl ScheduleHost for FeishuScheduleHost {
    fn settings(&self) -> ScheduleSettings {
        let cfg = self.config();
        let mut settings: ScheduleSettings = cfg
            .schedule
            .as_ref()
            .and_then(|v| serde_json::from_value(v.clone()).ok())
            .unwrap_or_default();
        // The owner and the default target are the bridge's own settings.
        if settings.owner_open_id.trim().is_empty() {
            settings.owner_open_id = cfg.owner_open_id.clone();
        }
        if settings.target_id.trim().is_empty() {
            settings.target_id = cfg.receive_id.clone();
            settings.receive_id_type = cfg.receive_id_type.clone();
        }
        settings
    }

    fn bridge_active(&self) -> bool {
        let cfg = self.config();
        cfg.enabled && !cfg.app_id.trim().is_empty() && !cfg.app_secret.trim().is_empty()
    }

    fn dispatch(&self, request: DispatchRequest) -> impl std::future::Future<Output = DispatchResult> + Send {
        async move {
            let Some(service) = self.service() else {
                return DispatchResult::failed("Feishu bridge unavailable");
            };
            if !self.bridge_active() {
                return DispatchResult::failed(l("Feishu bridge is not enabled or configured."));
            }
            let settings = self.settings();
            let task = &request.task;
            let destination = match routing::resolve_destination(task, &settings) {
                Ok(d) => d,
                Err(err) => return DispatchResult::failed(err.to_string()),
            };
            if let ResolvedScheduleDestination::Group { chat_id } = &destination {
                if self.is_session_bound_group(chat_id) {
                    return DispatchResult::failed(routing::session_bound_group_execution_rejection_message(chat_id));
                }
                if let Some(rejection) = self.validate_group_target(chat_id).filter(|r| !r.is_empty()) {
                    return DispatchResult::failed(rejection);
                }
            }
            let system = self.system_time_zone();
            let rendered_title = title::preview(
                title::TitleTask {
                    name: &task.name,
                    title_template: task.title_template.as_deref(),
                    trigger: &task.trigger,
                    agent: task.agent,
                },
                request.scheduled_at,
                &settings.default_title_template,
                settings.default_time_zone.as_deref(),
                &system,
                request.run_number,
                Some(fugue_conversations::i18n::language()),
            );

            if task.delivery_mode == DeliveryMode::NotifyOnly {
                let mut lines = vec![task.prompt.clone()];
                if let Some(check) = &request.calendar_check {
                    lines.push(String::new());
                    lines.push(format!(
                        "<font color='grey'>📅 {}</font>",
                        card20::escape_markdown_inline(&check.localized_summary())
                    ));
                }
                let card = card20::build_launcher_status_card_object(
                    &rendered_title,
                    &l(if request.trigger_kind == TriggerKind::Manual { "Manual" } else { "Scheduled" }),
                    "blue",
                    card20::DEFAULT_STATUS_SUBTITLE,
                    &lines.join("\n"),
                    self.mention_open_id(&settings).as_deref(),
                    card20::MAX_CUSTOM_HEADER_TITLE_LENGTH,
                );
                let cfg = service.get_config();
                return match self
                    .messenger()
                    .post_card(&cfg, destination.receive_id(), destination.receive_id_type(), &card)
                    .await
                {
                    Ok(message_id) => DispatchResult {
                        outcome: RunOutcome::Completed,
                        message_id: Some(message_id),
                        pane_id: None,
                        detail: l("Sent scheduled reminder card."),
                    },
                    Err(err) => DispatchResult::failed(err.to_string()),
                };
            }
            self.dispatch_launch(&service, &request, &destination, &rendered_title, &settings).await
        }
    }

    fn probe_pane(&self, pane_id: &str) -> PaneActivityProbeResult {
        let Some(service) = self.service() else {
            return PaneActivityProbeResult::Unavailable { reason: l("Scheduled agent pane no longer exists.") };
        };
        let Some(block) = service.bridge.get_block(pane_id) else {
            self.silent_runs.lock().remove(pane_id);
            self.silent_contexts.lock().remove(pane_id);
            return PaneActivityProbeResult::Unavailable { reason: l("Scheduled agent pane no longer exists.") };
        };
        if block.exited.is_some() {
            self.silent_runs.lock().remove(pane_id);
            self.silent_contexts.lock().remove(pane_id);
            return PaneActivityProbeResult::Unavailable {
                reason: l("Scheduled agent process exited before completion."),
            };
        }
        let bound = service.topics.read().binding(pane_id).is_some_and(|b| b.active);
        let silent = self.silent_runs.lock().contains(pane_id);
        if !bound && !silent {
            return PaneActivityProbeResult::Unavailable {
                reason: l("Scheduled agent topic binding is no longer active."),
            };
        }
        let seen_now = Self::agent_seen(&block);
        let observed = {
            let mut observed = self.observed_agents.lock();
            if seen_now {
                observed.insert(pane_id.to_string());
            }
            observed.contains(pane_id)
        };
        let state = Self::activity_state_of(&block);
        if !observed {
            return match state {
                Some(AgentActivityState::Error) => PaneActivityProbeResult::Activity(AgentActivityState::Error),
                _ => PaneActivityProbeResult::AwaitingAgent,
            };
        }
        if !seen_now {
            // The agent ran here and the shell is back: it exited.
            return PaneActivityProbeResult::Activity(AgentActivityState::Exited);
        }
        if block.activity.as_ref().is_some_and(|a| Self::has_finished(a, self.now())) {
            return PaneActivityProbeResult::Finished;
        }
        PaneActivityProbeResult::Activity(state.unwrap_or(AgentActivityState::Idle))
    }

    fn send_failure_alert(&self, context: ScheduleFailureAlertContext) -> impl std::future::Future<Output = bool> + Send {
        async move {
            let (title, tag, color, body) = card_text::failure_alert(&context, &self.system_time_zone());
            self.post_alert_card(&context.task.target, "failure", &title, &tag, color, &body).await
        }
    }

    fn send_blocked_reminder(&self, context: ScheduleBlockedReminderContext) -> impl std::future::Future<Output = bool> + Send {
        async move {
            let (title, tag, color, body) = card_text::blocked_reminder(&context);
            self.post_alert_card(&context.task.target, "blocked", &title, &tag, color, &body).await
        }
    }

    fn send_calendar_alert(&self, context: ScheduleCalendarAlertContext) -> impl std::future::Future<Output = bool> + Send {
        async move {
            let path = abbreviate_home(&self.custom_calendars_path.to_string_lossy(), &default_home());
            let (title, tag, color, body) = card_text::calendar_alert(&context, &path);
            self.post_alert_card(&ScheduleTarget::Inherit, "calendar", &title, &tag, color, &body).await
        }
    }

    fn send_missed_alert(&self, context: ScheduleMissedAlertContext) -> impl std::future::Future<Output = bool> + Send {
        async move {
            let Some(first) = context.items.first() else { return false };
            let Some((title, tag, color, body)) = card_text::missed_alert(&context, &self.system_time_zone()) else {
                return false;
            };
            let target = if context.items.len() == 1 {
                first.task.target.clone()
            } else if context.destination_key == "direct" {
                ScheduleTarget::Direct
            } else if let Some(parsed) = ScheduleTarget::parse(&context.destination_key, false) {
                parsed
            } else {
                first.task.target.clone()
            };
            self.post_alert_card(&target, "missed", &title, &tag, color, &body).await
        }
    }

    fn missed_alert_destination_key(&self, task: &ScheduledTask) -> String {
        let settings = self.settings();
        let validator = |chat: &str| self.validate_alert_group_target(chat);
        match routing::resolve_alert_destination(&task.target, &settings, Some(&validator)) {
            Ok(resolved) => match resolved.destination {
                ResolvedScheduleDestination::Direct { .. } => "direct".into(),
                ResolvedScheduleDestination::Group { chat_id } => chat_id,
            },
            Err(_) => task.target.resolved(&settings.default_target).json_value(),
        }
    }

    fn validate_group_target(&self, chat_id: &str) -> Option<String> {
        self.is_session_bound_group(chat_id)
            .then(|| routing::session_bound_group_rejection_message(chat_id))
    }

    fn inspect_tab(&self, pane_id: &str) -> Option<TabCleanupSnapshot> {
        let service = self.service()?;
        let Some(block) = service.bridge.get_block(pane_id) else {
            self.silent_runs.lock().remove(pane_id);
            self.silent_contexts.lock().remove(pane_id);
            self.restored_blocks.lock().remove(pane_id);
            self.user_interactions.lock().remove(pane_id);
            return None;
        };
        let (_, count, _) = self.tab_of(pane_id)?;
        let now = self.now();
        let state = Self::activity_state_of(&block);
        let restored_at = service
            .bridge
            .block_restored_at_ms(pane_id)
            .and_then(|ms| Utc.timestamp_millis_opt(ms).single())
            .or_else(|| self.restored_blocks.lock().get(pane_id).map(|(_, at)| *at));
        let bridge_input = service
            .bridge
            .block_last_user_input_ms(pane_id)
            .and_then(|ms| Utc.timestamp_millis_opt(ms).single());
        let feishu_input = self.user_interactions.lock().get(pane_id).copied();
        let last_user_input_at = match (bridge_input, feishu_input) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        };
        let last_agent_activity_at = if matches!(state, Some(AgentActivityState::Working | AgentActivityState::Blocked)) {
            Some(now)
        } else {
            block
                .activity
                .as_ref()
                .filter(|a| a.turn > 0)
                .and_then(|a| Utc.timestamp_millis_opt(a.since_ms).single())
        };
        let last_activity = match (last_user_input_at, last_agent_activity_at) {
            (Some(a), Some(b)) => a.max(b),
            (Some(a), None) | (None, Some(a)) => a,
            (None, None) => DateTime::<Utc>::UNIX_EPOCH,
        };
        let mut snapshot = TabCleanupSnapshot::new(
            count as i64,
            state.filter(|s| *s != AgentActivityState::Idle),
            last_activity,
        );
        snapshot.restored_at = restored_at;
        snapshot.last_user_input_at = last_user_input_at;
        snapshot.last_agent_activity_at = last_agent_activity_at;
        snapshot.has_busy_foreground_process = Self::has_busy_foreground_process(&service, &block);
        Some(snapshot)
    }

    fn close_tab(&self, pane_id: &str) -> impl std::future::Future<Output = bool> + Send {
        let pane_id = pane_id.to_string();
        async move {
            let Some(service) = self.service() else { return false };
            if service.schedules.get().is_some_and(|rt| rt.engine.has_active_run_for_pane(&pane_id)) {
                return false;
            }
            let Some(block) = service.bridge.get_block(&pane_id) else {
                self.silent_runs.lock().remove(&pane_id);
            self.silent_contexts.lock().remove(&pane_id);
                return false;
            };
            let Some((window_id, count, has_other_tab)) = self.tab_of(&pane_id) else { return false };
            if count != 1 || !has_other_tab {
                return false;
            }
            if matches!(
                Self::activity_state_of(&block),
                Some(AgentActivityState::Working | AgentActivityState::Blocked)
            ) {
                return false;
            }
            if Self::has_busy_foreground_process(&service, &block) {
                return false;
            }
            self.silent_runs.lock().remove(&pane_id);
            self.silent_contexts.lock().remove(&pane_id);
            if service.bridge.close_window(&window_id).is_err() {
                return false;
            }
            if service.topics.read().binding(&pane_id).is_some() {
                service.unbind_block(&pane_id);
            }
            self.bump();
            info!(block = %pane_id, "closed an idle scheduled tab");
            true
        }
    }

    fn live_scheduled_panes(&self) -> Vec<ScheduleLiveBoundPane> {
        let Some(service) = self.service() else { return Vec::new() };
        let bindings: Vec<crate::bridge::topics::TopicBinding> =
            service.topics.read().bindings().values().cloned().collect();
        let restored = self.restored_blocks.lock().clone();
        let mut seen: HashSet<String> = HashSet::new();
        let mut out: Vec<ScheduleLiveBoundPane> = bindings
            .into_iter()
            .filter(|b| service.bridge.get_block(&b.block_id).is_some())
            .map(|b| {
                seen.insert(b.block_id.clone());
                let restored_from = service
                    .restored_from_block(&b.block_id)
                    .or_else(|| restored.get(&b.block_id).and_then(|(old, _)| old.clone()));
                ScheduleLiveBoundPane {
                    pane_id: b.block_id.clone(),
                    scheduled_task_id: b.scheduled_task_id.clone(),
                    root_message_id: b.root_message_id.clone(),
                    all_root_message_ids: b.all_root_message_ids(),
                    restored_from_pane_id: restored_from,
                }
            })
            .collect();
        for (new_block, (old_block, _)) in restored {
            if seen.contains(&new_block) || old_block.is_none() || service.bridge.get_block(&new_block).is_none() {
                continue;
            }
            out.push(ScheduleLiveBoundPane {
                pane_id: new_block,
                scheduled_task_id: None,
                root_message_id: String::new(),
                all_root_message_ids: Vec::new(),
                restored_from_pane_id: old_block,
            });
        }
        out
    }

    fn default_launcher_agent(&self) -> LauncherAgent {
        // The app's default preference is Codex; a server never told stays with Claude, as the
        // engine's own default.
        self.settings()
            .default_launcher_agent
            .as_deref()
            .and_then(LauncherAgent::parse)
            .unwrap_or_default()
    }

    fn apply_settings(&self, settings: ScheduleSettings) {
        if let Some(service) = self.service() {
            service.apply_schedule_settings(&settings);
        }
        self.bump();
    }

    fn dedicated_workspace_status(&self) -> fugue_schedules::host::DedicatedWorkspaceStatus {
        let Some(service) = self.service() else {
            return fugue_schedules::host::DedicatedWorkspaceStatus {
                session_id: self.dedicated_session_id(),
                is_open: false,
            };
        };
        let sessions = service.bridge.list_sessions();
        let settings = self.settings();
        if let Some((session_id, _)) = self.resolve_live_dedicated_session(&sessions, &settings) {
            return fugue_schedules::host::DedicatedWorkspaceStatus { session_id: Some(session_id), is_open: true };
        }
        fugue_schedules::host::DedicatedWorkspaceStatus {
            session_id: self.dedicated_session_id(),
            is_open: false,
        }
    }

    fn on_tasks_changed(&self) {
        self.bump();
    }

    fn on_runs_changed(&self) {
        self.bump();
    }
}

/// Whether a live session label matches the configured dedicated schedule workspace name.
fn session_label_matches_workspace(label: &str, workspace_name: &str) -> bool {
    let trimmed_label = label.trim();
    let trimmed_target = workspace_name.trim();
    !trimmed_label.is_empty() && !trimmed_target.is_empty() && trimmed_label.eq_ignore_ascii_case(trimmed_target)
}

/// Feishu's answer for a group the bot cannot post in (`isGroupChatUnavailableError`): the IM
/// client's error text carries the API code and message.
pub fn is_group_chat_unavailable(error: &str) -> bool {
    const CODES: [&str; 8] = ["230001", "230002", "230006", "230013", "230027", "232001", "232002", "232025"];
    if CODES.iter().any(|code| error.contains(&format!("code={code}"))) {
        return true;
    }
    let lowered = error.to_lowercase();
    ["not in chat", "chat not exist", "disband", "invalid chat_id", "invalid receive_id"]
        .iter()
        .any(|needle| lowered.contains(needle))
}

fn default_home() -> String {
    std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap_or_default()
}

/// `~` and `~/…` against `home` (`FeishuBridgeSlashHandlers.expandUserPath`).
pub fn expand_user_path(raw: &str, home: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "~" {
        return home.to_string();
    }
    if let Some(rest) = trimmed.strip_prefix("~/").or_else(|| trimmed.strip_prefix("~\\")) {
        return Path::new(home).join(rest).to_string_lossy().into_owned();
    }
    trimmed.to_string()
}

/// `/Users/me/x` → `~/x` (`abbreviateHomePath`).
pub fn abbreviate_home(path: &str, home: &str) -> String {
    if !home.is_empty() {
        if path == home {
            return "~".into();
        }
        if let Some(rest) = path.strip_prefix(home) {
            if rest.starts_with('/') || rest.starts_with('\\') {
                return format!("~{rest}");
            }
        }
    }
    path.to_string()
}

/// One reply of a `/schedule` command.
#[derive(Debug, Clone, PartialEq)]
pub enum CommandReply {
    /// A launcher status card (`postStatusReply`).
    Card { title: String, tag_text: String, tag_color: String, body: String },
    /// A ready card JSON (lists, previews).
    RawCard(Value),
}

/// Where a `/schedule` command came from.
#[derive(Debug, Clone, Default)]
pub struct CommandContext {
    pub sender_open_id: String,
    pub chat_id: String,
    pub chat_type: String,
    pub message_id: String,
    /// The scheduled task whose topic the command was sent in, if any.
    pub topic_task_id: Option<String>,
    /// Group chats the bot knows by name (`discoveredChats`), for target labels; empty shows
    /// abbreviated chat ids.
    pub discovered_chats: Vec<super::commands::DiscoveredChat>,
}

// MARK: - The service's side

impl FeishuService {
    /// A `/schedule` command from the owner (`schedule_command_args`): run it and post the replies
    /// where the app did (inside the topic it came from, else to the chat).
    pub(crate) async fn handle_schedule_message(&self, msg: crate::inbound::FeishuInboundMessage, args: String) {
        let Some(rt) = self.schedules.get() else { return };
        let topic = self.own_topic_for_message(&msg).and_then(|block| self.topics.read().binding(&block).cloned());
        let ctx = CommandContext {
            sender_open_id: msg.sender_open_id.clone(),
            chat_id: msg.chat_id.clone(),
            chat_type: msg.chat_type.clone(),
            message_id: msg.message_id.clone(),
            topic_task_id: topic.as_ref().and_then(|b| b.scheduled_task_id.clone()),
            discovered_chats: self.discovered_schedule_chats(),
        };
        let replies = super::commands::handle_schedule_command(&rt.engine, &args, &ctx).await;
        let cfg = self.get_config();
        let messenger = rt.host.messenger();
        let settings = rt.host.settings();
        for reply in replies {
            let in_topic = topic.as_ref().map(|b| b.root_message_id.clone()).filter(|r| !r.is_empty());
            let card = match reply {
                CommandReply::Card { title, tag_text, tag_color, body } => card20::build_launcher_status_card_object(
                    &title,
                    &tag_text,
                    &tag_color,
                    card20::DEFAULT_STATUS_SUBTITLE,
                    &body,
                    in_topic.as_ref().and_then(|_| rt.host.mention_for(&msg.sender_open_id, &settings)).as_deref(),
                    card20::MAX_HEADER_TITLE_LENGTH,
                ),
                CommandReply::RawCard(card) => card,
            };
            let sent = match &in_topic {
                Some(root) => messenger.reply_card_in_thread(&cfg, root, &card).await,
                None if !msg.chat_id.is_empty() => messenger.post_card(&cfg, &msg.chat_id, "chat_id", &card).await,
                None => messenger.post_card(&cfg, &msg.sender_open_id, "open_id", &card).await,
            };
            if let Err(err) = sent {
                warn!(error = %err, "failed to answer /schedule");
            }
        }
    }

    pub(crate) fn init_schedules(self: &Arc<Self>) {
        self.init_schedules_with(Arc::new(ImMessenger(Arc::clone(&self.im))));
    }

    /// Sets the scheduler up with `messenger` (tests pass a recording one).
    pub fn init_schedules_with(self: &Arc<Self>, messenger: Arc<dyn ScheduleMessenger>) {
        if self.schedules.get().is_some() {
            return;
        }
        let host = Arc::new(FeishuScheduleHost::new(Arc::downgrade(self), messenger, &self.state_dir));
        let store = ScheduleStore::open(&self.state_dir);
        let engine = ScheduleEngine::new(
            Arc::clone(&host),
            store,
            Some(calendar::default_local_calendars_path(&self.state_dir)),
            Some(calendar::default_auto_calendars_path(&self.state_dir)),
        );
        let _ = self.schedules.set(ScheduleRuntime { engine, host });
    }

    pub fn schedule_runtime(&self) -> Option<&ScheduleRuntime> {
        self.schedules.get()
    }

    pub(crate) fn start_schedules(self: &Arc<Self>) {
        if let Some(rt) = self.schedules.get() {
            if !rt.engine.is_started() {
                rt.engine.start();
            }
        }
    }

    pub(crate) fn stop_schedules(&self) {
        if let Some(rt) = self.schedules.get() {
            rt.engine.stop();
        }
    }

    pub fn schedule_revision(&self) -> u64 {
        self.schedules.get().map(|rt| rt.host.revision()).unwrap_or(0)
    }

    /// Blocks the server streams to Feishu itself: its topics and its silent scheduled runs.
    pub(crate) fn server_owned_blocks(&self) -> Vec<String> {
        let mut blocks: Vec<String> = self.topics.read().bindings().keys().cloned().collect();
        if let Some(rt) = self.schedules.get() {
            blocks.extend(rt.host.silent_run_blocks());
            blocks.extend(rt.engine.active_runs().into_iter().filter_map(|r| r.pane_id));
        }
        blocks.sort();
        blocks.dedup();
        blocks
    }

    /// The topic of a scheduled run: streamed by the card pump, replies typed into `block_id`.
    pub(crate) fn bind_scheduled_block(
        &self,
        block_id: &str,
        session_id: &str,
        destination: &ResolvedScheduleDestination,
        root_message_id: &str,
        card_message_id: Option<String>,
        task_id: &str,
        title: &str,
    ) {
        let chat_id = destination.group_chat_id().unwrap_or_default().to_string();
        let custom_title = crate::card20::truncated_topic_title(title, crate::card20::MAX_CUSTOM_HEADER_TITLE_LENGTH);
        let binding = self.new_topic_binding(crate::bridge::sync::NewTopic {
            block_id: block_id.to_string(),
            session_id: session_id.to_string(),
            chat_type: Some(if chat_id.is_empty() { "p2p".to_string() } else { "group".to_string() }),
            chat_id,
            root_message_id: root_message_id.to_string(),
            first_card_message_id: card_message_id,
            tab_title: title.to_string(),
            launched: true,
            scheduled_task_id: Some(task_id.to_string()),
            custom_title: (!custom_title.is_empty()).then_some(custom_title),
            ..Default::default()
        });
        self.adopt_topic_binding(binding);
    }

    /// Answers a `feishu.schedule.*` request.
    pub async fn handle_schedule_rpc(&self, method: &str, params: &Value) -> Result<Value> {
        let rt = self.schedules.get().ok_or_else(|| anyhow!("the scheduler is not available"))?;
        let engine = &rt.engine;
        let id_arg = || -> Result<String> {
            params
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .ok_or_else(|| anyhow!("Task ID or name is required"))
        };
        match method {
            "feishu.schedule.state" => {
                let tasks = engine.tasks();
                let keep_alive = engine.is_started() && tasks.iter().any(|t| t.is_enabled());
                let ws_status = rt.host.dedicated_workspace_status();
                Ok(json!({
                    "revision": rt.host.revision(),
                    "tasks": tasks,
                    "runs": engine.runs(),
                    "keep_alive": keep_alive,
                    "dedicated_workspace_session_id": ws_status.session_id,
                }))
            }
            "feishu.schedule.add" => {
                let input = new_task_input(params)?;
                let task = engine.add_task(input).map_err(|e| anyhow!("{e}"))?;
                Ok(json!({ "task": task }))
            }
            "feishu.schedule.update" => {
                let id = id_arg()?;
                let patch = task_patch(params.get("patch").unwrap_or(&Value::Null))?;
                let task = engine.update_task(&id, patch).map_err(|e| anyhow!("{e}"))?;
                Ok(json!({ "task": task }))
            }
            "feishu.schedule.pause" | "feishu.schedule.resume" => {
                let paused = method.ends_with("pause");
                Ok(json!({ "task": engine.set_paused(paused, &id_arg()?) }))
            }
            "feishu.schedule.delete" => Ok(json!({ "task": engine.delete_task(&id_arg()?) })),
            "feishu.schedule.run" => {
                let skip = params.get("skip_precondition").and_then(Value::as_bool).unwrap_or(false);
                let run = engine.run_task_now(&id_arg()?, skip).await;
                Ok(json!({ "run": run }))
            }
            "feishu.schedule.calendars.refresh" => {
                let status = engine.refresh_work_calendars(None).await;
                Ok(status.json_object())
            }
            "feishu.schedule.cli" => {
                let subcommand = params
                    .get("subcommand")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow!("subcommand required"))?;
                let args = params.get("args").cloned().unwrap_or_else(|| json!({}));
                // `schedule.defaults` hands its new settings to the host (`apply_settings`).
                fugue_schedules::control::dispatch(engine, subcommand, &args)
                    .await
                    .map_err(|e| anyhow!("{}", e.message))
            }
            "feishu.schedule.import" => self.import_app_schedules(params),
            other => bail!("unknown method: {other}"),
        }
    }

    /// `schedule.defaults` from the CLI changes the scheduler's settings: kept with the Feishu
    /// settings (the app's own copy follows when it next pushes its preferences).
    pub(crate) fn apply_schedule_settings(&self, settings: &ScheduleSettings) {
        let mut cfg = self.config.write();
        cfg.schedule = serde_json::to_value(settings).ok();
        if let Ok(raw) = serde_json::to_vec_pretty(&*cfg) {
            let _ = private_file::write_private_file(&Self::config_path(&self.state_dir), &raw);
        }
    }

    /// `feishu.schedule.import`: the app's own scheduled tasks, once, into a server that has none.
    fn import_app_schedules(&self, params: &Value) -> Result<Value> {
        let rt = self.schedules.get().ok_or_else(|| anyhow!("the scheduler is not available"))?;
        let files = AppScheduleFiles {
            tasks: params.get("tasks").cloned().unwrap_or_else(|| json!([])),
            runs: params.get("runs").cloned().unwrap_or_else(|| json!([])),
            active_runs: params.get("active_runs").cloned().unwrap_or_else(|| json!([])),
            settled_tabs: params.get("settled_tabs").cloned().unwrap_or_else(|| json!([])),
            calendar_state: params.get("calendar_state").cloned().unwrap_or(Value::Null),
        };
        let pane_blocks: HashMap<String, String> = params
            .get("pane_blocks")
            .and_then(Value::as_object)
            .map(|o| {
                o.iter()
                    .filter_map(|(k, v)| v.as_str().map(|b| (k.to_uppercase(), b.to_string())))
                    .collect()
            })
            .unwrap_or_default();
        let live: HashSet<String> = self
            .bridge
            .list_sessions()
            .iter()
            .flat_map(|s| s.windows.iter().flat_map(|w| w.blocks.iter().map(|b| b.block_id.clone())))
            .collect();
        let outcome = rt.engine.import_app_files(&files, |pane| {
            if pane.starts_with("block:") {
                return live.contains(pane).then(|| pane.to_string());
            }
            pane_blocks.get(&pane.to_uppercase()).cloned()
        });
        if outcome.imported {
            if let Some(text) = params.get("custom_calendars").and_then(Value::as_str) {
                let path = calendar::default_local_calendars_path(&self.state_dir);
                if !path.exists() {
                    let _ = private_file::write_private_file(&path, text.as_bytes());
                }
            }
            if let Some(session) = params.get("dedicated_workspace_session_id").and_then(Value::as_str) {
                if rt.host.dedicated_session_id().is_none() {
                    rt.host.remember_dedicated_session(Some(session.to_string()));
                }
            }
            // A run imported mid-flight in one of the server's blocks: its topic is the app's.
            rt.host.bump();
        }
        Ok(serde_json::to_value(&outcome)?)
    }
}

fn opt_str(params: &Value, key: &str) -> Option<String> {
    params.get(key).and_then(Value::as_str).map(String::from)
}

fn parse_trigger(raw: &Value) -> Result<ScheduleTrigger> {
    serde_json::from_value(raw.clone()).map_err(|e| anyhow!("invalid trigger: {e}"))
}

fn parse_agent(raw: &str) -> Result<LauncherAgent> {
    LauncherAgent::parse(raw).ok_or_else(|| anyhow!("unknown agent: {raw}"))
}

fn parse_day_type(raw: &str) -> Result<CalendarDayType> {
    serde_json::from_value(json!(raw)).map_err(|_| anyhow!("invalid calendar day type: {raw}"))
}

fn parse_delivery(raw: &str) -> Result<DeliveryMode> {
    serde_json::from_value(json!(raw)).map_err(|_| anyhow!("invalid delivery mode: {raw}"))
}

fn parse_target(raw: &str) -> Result<ScheduleTarget> {
    ScheduleTarget::parse(raw, true).ok_or_else(|| anyhow!("{}", lf!("Group target chat ID must start with oc_: %@", raw)))
}

/// `feishu.schedule.add`'s parameters: the app's `addScheduledTask` arguments, camelCase.
fn new_task_input(params: &Value) -> Result<NewTaskInput> {
    let name = opt_str(params, "name").ok_or_else(|| anyhow!("name required"))?;
    let trigger = parse_trigger(params.get("trigger").ok_or_else(|| anyhow!("trigger required"))?)?;
    let prompt = opt_str(params, "prompt").ok_or_else(|| anyhow!("prompt required"))?;
    let mut input = NewTaskInput::new(name, trigger, prompt);
    input.calendar_id = opt_str(params, "calendarID");
    if let Some(day) = opt_str(params, "calendarDayType") {
        input.calendar_day_type = parse_day_type(&day)?;
    }
    if let Some(agent) = opt_str(params, "agent") {
        input.agent = parse_agent(&agent)?;
    }
    input.agent_command = opt_str(params, "agentCommand");
    input.model = opt_str(params, "model");
    input.effort = opt_str(params, "effort");
    if let Some(dir) = opt_str(params, "workingDirectory") {
        input.working_directory = dir;
    }
    input.target_chat_id = opt_str(params, "targetChatID");
    input.target = opt_str(params, "target").map(|t| parse_target(&t)).transpose()?;
    if let Some(mode) = opt_str(params, "deliveryMode") {
        input.delivery_mode = parse_delivery(&mode)?;
    }
    input.title_template = opt_str(params, "titleTemplate");
    input.precondition = params
        .get("precondition")
        .filter(|v| !v.is_null())
        .map(|v| serde_json::from_value::<SchedulePrecondition>(v.clone()))
        .transpose()
        .map_err(|e| anyhow!("invalid precondition: {e}"))?;
    if let Some(silent) = params.get("silent").and_then(Value::as_bool) {
        input.silent = silent;
    }
    if let Some(missed) = params.get("missedAlert").and_then(Value::as_bool) {
        input.missed_alert = missed;
    }
    input.tab_idle_close_hours = params.get("tabIdleCloseHours").and_then(Value::as_f64);
    Ok(input)
}

/// `feishu.schedule.update`'s `patch` (`FeishuScheduledTaskPatch.serverJSON()` in the app).
fn task_patch(raw: &Value) -> Result<ScheduledTaskPatch> {
    let mut patch = ScheduledTaskPatch::default();
    if raw.is_null() {
        return Ok(patch);
    }
    patch.name = opt_str(raw, "name");
    patch.trigger = raw.get("trigger").filter(|v| !v.is_null()).map(parse_trigger).transpose()?;
    patch.time_zone_id = opt_str(raw, "timeZoneID");
    patch.calendar_id = opt_str(raw, "calendarID");
    patch.calendar_day_type = opt_str(raw, "calendarDayType").map(|d| parse_day_type(&d)).transpose()?;
    patch.agent = opt_str(raw, "agent").map(|a| parse_agent(&a)).transpose()?;
    patch.agent_command = opt_str(raw, "agentCommand");
    patch.model = opt_str(raw, "model");
    patch.effort = opt_str(raw, "effort");
    patch.working_directory = opt_str(raw, "workingDirectory");
    patch.prompt = opt_str(raw, "prompt");
    patch.delivery_mode = opt_str(raw, "deliveryMode").map(|m| parse_delivery(&m)).transpose()?;
    patch.target = opt_str(raw, "target").map(|t| parse_target(&t)).transpose()?;
    patch.title_template = opt_str(raw, "titleTemplate");
    patch.precondition = match raw.get("precondition") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s == "clear" => Some(PreconditionPatch::Clear),
        Some(v) => {
            if let Some(set) = v.get("set") {
                let script = opt_str(set, "script").ok_or_else(|| anyhow!("precondition.set needs a script"))?;
                Some(PreconditionPatch::Set { script, enabled: set.get("enabled").and_then(Value::as_bool) })
            } else if let Some(enabled) = v.get("setEnabled").and_then(Value::as_bool) {
                Some(PreconditionPatch::SetEnabled(enabled))
            } else {
                bail!("invalid precondition patch")
            }
        }
    };
    patch.silent = raw.get("silent").and_then(Value::as_bool);
    patch.missed_alert = raw.get("missedAlert").and_then(Value::as_bool);
    patch.tab_idle_close_hours = match raw.get("tabIdleCloseHours") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s == "clear" => Some(OptionalDoublePatch::Clear),
        Some(v) => Some(OptionalDoublePatch::Set(
            v.get("set")
                .and_then(Value::as_f64)
                .or_else(|| v.as_f64())
                .ok_or_else(|| anyhow!("invalid tabIdleCloseHours patch"))?,
        )),
    };
    Ok(patch)
}
