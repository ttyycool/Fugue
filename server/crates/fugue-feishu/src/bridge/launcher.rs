//! The session launcher in the server: the card the owner gets for a new message (or `/new`,
//! `/launch`), its pickers, and starting the chosen agent in a Fugue session with its topic.
//! A port of the launcher parts of `FeishuBridgeSlashHandlers.swift` (drafts, catalog, card) and
//! `FeishuBridgeTopicSharing.swift` (the launcher callbacks, `handleLauncherSubmit`,
//! `launchAgentAndBindTopic`), on top of `agent.catalog` / `agent.launch` (contract C3).
//!
//! Differences from the app: sessions are the server's (the first one counts as the active
//! session; "New Fugue Window" opens a new session, the server has no app windows); the topic's
//! output streams with the server's streaming card until the server streams Card 2.0 segments;
//! the topic root card carries the web terminal link but not the relay and share buttons.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fugue_protocol::SessionSnapshot;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tracing::warn;

use super::launcher_card::{
    build_session_launcher_card_object, LauncherCardInput, CUSTOM_MODEL, DEFAULT_EFFORT, DEFAULT_MODEL,
};
use super::settings::BridgeSettings;
use super::topics::SessionLayout as TopicLayout;
use crate::card20::{self, LauncherOption, SessionLayout, TopicRootCardInput};
use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use crate::FeishuService;
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use fugue_conversations::named_images::home_dir;
use fugue_schedules::model::AgentActivityState as CardState;
use fugue_schedules::types::LauncherAgent;

/// The feature string `server.version` lists: the server answers the owner's new messages with
/// its launcher (contract for the app: it is not offered them any more).
pub const FEATURE: &str = "feishu_launcher.v1";

/// `maxActiveLaunchers`.
const MAX_ACTIVE_LAUNCHERS: usize = 64;
/// `launcherCatalogInlineTimeoutNs`: how long a card waits for the agent's live model list.
const CATALOG_INLINE_TIMEOUT: Duration = Duration::from_millis(1400);
/// `maxDisplayedModels`.
const MAX_DISPLAYED_MODELS: usize = 96;

// MARK: - Model catalog

/// One model of an agent (`AgentModelOption`), as `agent.catalog` lists it.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Default)]
#[serde(default)]
pub struct ModelOption {
    pub id: String,
    pub label: String,
    pub efforts: Vec<String>,
    pub is_default: bool,
    pub supports_fast_mode: bool,
}

impl ModelOption {
    pub fn picker_label(&self) -> String {
        let label = self.label.trim();
        if label.is_empty() { self.id.clone() } else { label.to_string() }
    }
}

/// What a model choice allows (`AgentModelCapability`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Capability {
    pub efforts: Vec<String>,
    pub supports_fast_mode: bool,
}

fn efforts(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| s.to_string()).collect()
}

/// `FeishuAgentModelCatalog.capability(for:modelSelection:catalog:)`.
pub fn capability(agent: LauncherAgent, selection: &str, catalog: &[ModelOption]) -> Capability {
    let normalized = selection.trim();
    if !normalized.is_empty() && normalized != DEFAULT_MODEL && normalized != CUSTOM_MODEL {
        if let Some(m) = catalog.iter().find(|m| m.id == normalized) {
            return Capability { efforts: m.efforts.clone(), supports_fast_mode: m.supports_fast_mode };
        }
    }
    if normalized == CUSTOM_MODEL {
        return match agent {
            LauncherAgent::Codex | LauncherAgent::Traex => Capability {
                efforts: efforts(&["low", "medium", "high", "xhigh", "max", "ultra"]),
                supports_fast_mode: true,
            },
            LauncherAgent::Claude => Capability {
                efforts: efforts(&["low", "medium", "high", "xhigh", "max"]),
                supports_fast_mode: true,
            },
            LauncherAgent::Antigravity => Capability {
                efforts: efforts(&["low", "medium", "high", "xhigh", "max"]),
                supports_fast_mode: false,
            },
            LauncherAgent::Cursor => Capability { efforts: Vec::new(), supports_fast_mode: false },
        };
    }
    match agent {
        LauncherAgent::Codex | LauncherAgent::Traex => {
            let reference = catalog.iter().find(|m| m.is_default).or_else(|| catalog.first());
            Capability {
                efforts: reference
                    .map(|m| m.efforts.clone())
                    .unwrap_or_else(|| efforts(&["low", "medium", "high", "xhigh", "max", "ultra"])),
                supports_fast_mode: catalog.is_empty() || catalog.iter().any(|m| m.supports_fast_mode),
            }
        }
        LauncherAgent::Claude => match catalog.iter().find(|m| m.is_default).or_else(|| catalog.first()) {
            Some(def) => Capability { efforts: def.efforts.clone(), supports_fast_mode: def.supports_fast_mode },
            None => Capability { efforts: efforts(&["low", "medium", "high", "xhigh", "max"]), supports_fast_mode: true },
        },
        LauncherAgent::Antigravity => Capability {
            efforts: catalog
                .iter()
                .find(|m| !m.efforts.is_empty())
                .map(|m| m.efforts.clone())
                .unwrap_or_else(|| efforts(&["low", "medium", "high"])),
            supports_fast_mode: false,
        },
        LauncherAgent::Cursor => Capability { efforts: Vec::new(), supports_fast_mode: false },
    }
}

/// `FeishuAgentModelCatalog.effortDisplayLabel(for:)`.
pub fn effort_display_label(token: &str) -> String {
    match token.to_lowercase().as_str() {
        "none" => l("None"),
        "minimal" => l("Minimal"),
        "low" => l("Low"),
        "medium" => l("Medium"),
        "high" => l("High"),
        "xhigh" => l("Extra High"),
        "max" => l("Max"),
        "ultra" => l("Ultra"),
        _ => token
            .replace('-', " ")
            .split(' ')
            .map(|word| {
                let mut chars = word.chars();
                match chars.next() {
                    Some(first) => first.to_uppercase().collect::<String>() + &chars.as_str().to_lowercase(),
                    None => String::new(),
                }
            })
            .collect::<Vec<_>>()
            .join(" "),
    }
}

/// `AgentModelValidation.isSafeModelID`.
pub fn is_safe_model_id(value: &str) -> bool {
    value.trim() == value
        && !value.is_empty()
        && value.chars().count() <= 128
        && !value.starts_with('-')
        && value.chars().all(|c| c.is_alphanumeric() || "-._/:+@[]".contains(c))
}

/// `AgentModelValidation.isSafeEffort`.
pub fn is_safe_effort(value: &str) -> bool {
    value.trim() == value
        && !value.is_empty()
        && value.chars().count() <= 32
        && !value.starts_with('-')
        && value.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_')
}

/// The models of `agent` in an `agent.catalog` answer.
pub fn models_from_catalog(catalog: &Value, agent: LauncherAgent) -> Vec<ModelOption> {
    catalog
        .get("agents")
        .and_then(Value::as_array)
        .and_then(|agents| agents.iter().find(|a| a.get("id").and_then(Value::as_str) == Some(agent.launch_id())))
        .and_then(|a| a.get("models"))
        .and_then(|m| serde_json::from_value(m.clone()).ok())
        .unwrap_or_default()
}

// MARK: - Drafts

/// `FeishuLauncherSessionSelection`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionSelection {
    Existing(String),
    CreateNew,
    CreateNewWindow,
}

/// `FeishuSessionLauncherDraft`: one launcher card's choices so far.
#[derive(Debug, Clone, PartialEq)]
pub struct LauncherDraft {
    pub message_id: String,
    pub chat_id: String,
    pub chat_type: String,
    pub creator_open_id: String,
    pub initial_prompt: String,
    pub session_selection: SessionSelection,
    pub selected_agent: LauncherAgent,
    pub model_selection: String,
    pub custom_model: String,
    pub selected_effort: String,
    pub fast_mode: bool,
    pub custom_directory: String,
    pub custom_session_name: String,
    pub quoted_context: Option<String>,
    /// An Agent Relay's source (`relaySource`, `relayRole`): the launcher hands its context over.
    pub relay: Option<RelayDraft>,
    pub created_at: Instant,
}

/// `FeishuLauncherRelaySource` with the chosen handoff role.
#[derive(Debug, Clone, PartialEq)]
pub struct RelayDraft {
    pub source_block_id: String,
    pub source_agent_name: String,
    pub source_workspace_name: String,
    pub source_display_path: String,
    pub role: fugue_conversations::agent_relay::AgentRelayRolePreset,
}

/// `FeishuLauncherAgent.suggestedPartner`: another agent than the source's when the source is
/// the preferred one, and the role for a handoff from it.
pub fn suggested_partner(
    source_agent_name: &str,
    preferred: LauncherAgent,
) -> (LauncherAgent, fugue_conversations::agent_relay::AgentRelayRolePreset) {
    use fugue_conversations::agent_relay::AgentRelayRolePreset as Role;
    let detected = fugue_conversations::agent_relay::AgentRelayHarness::from_agent_name(source_agent_name)
        .and_then(|h| LauncherAgent::parse(h.agent_id()));
    let agent = match detected {
        Some(source) if source == preferred => {
            if source == LauncherAgent::Claude { LauncherAgent::Codex } else { LauncherAgent::Claude }
        }
        _ => preferred,
    };
    let role = if detected == Some(LauncherAgent::Claude) { Role::ImplementPlan } else { Role::ReviewAndTest };
    (agent, role)
}

/// The role options of the relay card (`"<badge> · <label>"`).
fn relay_role_options() -> Vec<LauncherOption> {
    use fugue_conversations::agent_relay::AgentRelayRolePreset as Role;
    [Role::ImplementPlan, Role::ReviewAndTest, Role::ContinueTask, Role::DebugFailure]
        .iter()
        .map(|r| LauncherOption { value: r.raw().into(), label: format!("{} · {}", l(r.badge()), l(r.label())) })
        .collect()
}

/// The launcher's memory: open cards' drafts, the agents' last model lists, the last agent used.
pub struct LauncherState {
    drafts: Mutex<HashMap<String, LauncherDraft>>,
    catalogs: Mutex<HashMap<LauncherAgent, Vec<ModelOption>>>,
    memory: Mutex<LauncherMemory>,
    memory_path: PathBuf,
}

/// What outlives a restart: the agent the owner launched last (`defaultLauncherAgent`, which the
/// app kept in its preferences).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct LauncherMemory {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    default_agent: Option<LauncherAgent>,
}

impl LauncherState {
    pub fn new(state_dir: &Path) -> Self {
        let memory_path = state_dir.join("feishu-launcher.json");
        let memory = std::fs::read(&memory_path)
            .ok()
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or_default();
        Self {
            drafts: Mutex::new(HashMap::new()),
            catalogs: Mutex::new(HashMap::new()),
            memory: Mutex::new(memory),
            memory_path,
        }
    }

    pub fn draft(&self, message_id: &str) -> Option<LauncherDraft> {
        self.drafts.lock().get(message_id).cloned()
    }

    pub fn store(&self, draft: LauncherDraft) {
        if draft.message_id.is_empty() {
            return;
        }
        let mut drafts = self.drafts.lock();
        drafts.insert(draft.message_id.clone(), draft);
        if drafts.len() > MAX_ACTIVE_LAUNCHERS {
            let mut by_age: Vec<(String, Instant)> = drafts.iter().map(|(k, d)| (k.clone(), d.created_at)).collect();
            by_age.sort_by_key(|(_, t)| *t);
            let excess = drafts.len() - MAX_ACTIVE_LAUNCHERS;
            for (key, _) in by_age.into_iter().take(excess) {
                drafts.remove(&key);
            }
        }
    }

    pub fn remove(&self, message_id: &str) -> Option<LauncherDraft> {
        self.drafts.lock().remove(message_id)
    }

    fn cached_catalog(&self, agent: LauncherAgent) -> Option<Vec<ModelOption>> {
        self.catalogs.lock().get(&agent).cloned()
    }

    fn remember_catalog(&self, agent: LauncherAgent, models: Vec<ModelOption>) {
        self.catalogs.lock().insert(agent, models);
    }

    fn default_agent(&self) -> Option<LauncherAgent> {
        self.memory.lock().default_agent
    }

    fn remember_default_agent(&self, agent: LauncherAgent) {
        let mut memory = self.memory.lock();
        if memory.default_agent == Some(agent) {
            return;
        }
        memory.default_agent = Some(agent);
        if let Ok(raw) = serde_json::to_vec_pretty(&*memory) {
            let _ = fugue_conversations::private_file::write_private_file(&self.memory_path, &raw);
        }
    }
}

// MARK: - Paths

/// `abbreviateHomePath`.
pub fn abbreviate_home(path: &str) -> String {
    crate::schedule::service::abbreviate_home(path, &home_dir())
}

/// `expandUserPath`: empty is the home folder, `~` and `~/…` expand.
pub fn expand_user_path(raw: &str) -> String {
    let trimmed = raw.trim();
    let home = home_dir();
    if trimmed.is_empty() {
        return home;
    }
    crate::schedule::service::expand_user_path(trimmed, &home)
}

/// The directory a session works in: its active tab's focused terminal, else its own.
fn session_directory(session: &SessionSnapshot) -> String {
    let window = session
        .active_window_id
        .as_deref()
        .and_then(|id| session.windows.iter().find(|w| w.window_id == id))
        .or_else(|| session.windows.first());
    window
        .and_then(|w| w.blocks.iter().find(|b| b.block_id == w.focused_block_id).or_else(|| w.blocks.first()))
        .map(|b| b.cwd.clone())
        .filter(|cwd| !cwd.is_empty())
        .unwrap_or_else(|| session.cwd.clone())
}

// MARK: - The card

/// What `buildLauncherCardObject` needs besides the draft.
pub struct CardContext<'a> {
    pub sessions: &'a [SessionSnapshot],
    pub catalog: &'a [ModelOption],
}

/// `buildLauncherCardObject(for:catalog:)`: the card for `draft`, correcting choices that no
/// longer exist (a closed session, a model or effort the agent does not offer).
pub fn build_launcher_card(draft: &mut LauncherDraft, ctx: &CardContext<'_>) -> Value {
    let sessions = ctx.sessions;
    if let SessionSelection::Existing(id) = &draft.session_selection {
        if !sessions.iter().any(|s| &s.session_id == id) {
            draft.session_selection = sessions
                .first()
                .map(|s| SessionSelection::Existing(s.session_id.clone()))
                .unwrap_or(SessionSelection::CreateNew);
        }
    }
    let active_id = sessions.first().map(|s| s.session_id.clone());
    let mut session_options: Vec<LauncherOption> = sessions
        .iter()
        .map(|s| {
            let current = Some(&s.session_id) == active_id.as_ref();
            let icon = if current { "🟢" } else { "⚪" };
            let dir = abbreviate_home(&session_directory(s));
            let active_suffix = if current { format!(" · {}", l("Active")) } else { String::new() };
            LauncherOption {
                value: format!("session:{}", s.session_id),
                label: format!("{icon} {} · {dir} ({} Tab{active_suffix})", s.label, s.windows.len()),
            }
        })
        .collect();
    session_options.push(LauncherOption { value: "new_session".into(), label: format!("➕ {}", l("New Fugue Session…")) });
    session_options.push(LauncherOption { value: "new_window".into(), label: format!("🪟 {}", l("New Fugue Window…")) });

    let (selected_session_value, is_new_session, is_new_window) = match &draft.session_selection {
        SessionSelection::CreateNew => ("new_session".to_string(), true, false),
        SessionSelection::CreateNewWindow => ("new_window".to_string(), false, true),
        SessionSelection::Existing(id) => (format!("session:{id}"), false, false),
    };

    let catalog = ctx.catalog;
    let default_label = match catalog.iter().find(|m| m.is_default) {
        Some(def) => lf!("Use CLI default (%@)", def.picker_label()),
        None => l("Use CLI default"),
    };
    let mut model_options = vec![LauncherOption { value: DEFAULT_MODEL.into(), label: default_label }];
    for entry in catalog.iter().take(MAX_DISPLAYED_MODELS) {
        model_options.push(LauncherOption { value: entry.id.clone(), label: entry.picker_label() });
    }
    model_options.push(LauncherOption { value: CUSTOM_MODEL.into(), label: format!("✏️ {}", l("Custom model…")) });
    if draft.model_selection != DEFAULT_MODEL
        && draft.model_selection != CUSTOM_MODEL
        && !model_options.iter().any(|o| o.value == draft.model_selection)
    {
        draft.model_selection = DEFAULT_MODEL.into();
    }

    let cap = capability(draft.selected_agent, &draft.model_selection, catalog);
    let effort_options = if cap.efforts.is_empty() {
        draft.selected_effort = DEFAULT_EFFORT.into();
        Vec::new()
    } else {
        let mut list = vec![LauncherOption { value: DEFAULT_EFFORT.into(), label: l("Use model default") }];
        list.extend(cap.efforts.iter().map(|e| LauncherOption { value: e.clone(), label: effort_display_label(e) }));
        if draft.selected_effort != DEFAULT_EFFORT && !cap.efforts.contains(&draft.selected_effort) {
            draft.selected_effort = DEFAULT_EFFORT.into();
        }
        list
    };
    if !cap.supports_fast_mode {
        draft.fast_mode = false;
    }

    build_session_launcher_card_object(&LauncherCardInput {
        session_options,
        selected_session_value,
        is_new_session,
        is_new_window,
        agent_options: LauncherAgent::ALL
            .iter()
            .map(|a| LauncherOption { value: a.raw().into(), label: a.option_label().into() })
            .collect(),
        selected_agent: draft.selected_agent.raw().into(),
        model_options,
        selected_model_value: draft.model_selection.clone(),
        custom_model: draft.custom_model.clone(),
        effort_options,
        selected_effort_value: draft.selected_effort.clone(),
        supports_fast_mode: cap.supports_fast_mode,
        fast_mode: draft.fast_mode,
        custom_directory: draft.custom_directory.clone(),
        custom_session_name: draft.custom_session_name.clone(),
        initial_prompt: draft.initial_prompt.clone(),
        quoted_context_preview: draft.quoted_context.clone(),
        relay_source: draft.relay.as_ref().map(|r| super::launcher_card::RelaySourceCardContext {
            source_agent_name: r.source_agent_name.clone(),
            source_workspace_name: r.source_workspace_name.clone(),
            source_display_path: r.source_display_path.clone(),
        }),
        relay_role_options: if draft.relay.is_some() { relay_role_options() } else { Vec::new() },
        selected_relay_role_value: draft.relay.as_ref().map(|r| r.role.raw().to_string()).unwrap_or_default(),
        ..Default::default()
    })
}

/// `inlineCardCallbackResponse`: a toast, and the card that replaces the clicked one.
/// The first prompt of an agent started from a quoted or forwarded Feishu message: the message's
/// context under a marker, then the user's instructions (or, without any, a request to handle the
/// context). English whatever the UI language (user decision 2026-12-19); the Mac app writes the
/// same (`FeishuBridgeTopicSharing.quotedLaunchPrompt`). Before, it was Chinese
/// (`[飞书引用/转发上下文]` … `[任务指令]`); nothing reads these markers back.
pub fn quoted_launch_prompt(quoted: &str, prompt: &str) -> String {
    if prompt.is_empty() {
        format!("{QUOTED_CONTEXT_MARK}\n{quoted}\n\n{QUOTED_CONTEXT_ONLY_REQUEST}")
    } else {
        format!("{QUOTED_CONTEXT_MARK}\n{quoted}\n\n{QUOTED_TASK_MARK}\n{prompt}")
    }
}

pub const QUOTED_CONTEXT_MARK: &str = "[Quoted/forwarded Feishu context]";
pub const QUOTED_TASK_MARK: &str = "[Task instructions]";
pub const QUOTED_CONTEXT_ONLY_REQUEST: &str = "Read the context above, then analyze it and handle it.";

pub fn inline_response(kind: &str, content: &str, card: Option<Value>) -> Value {
    let mut payload = json!({ "toast": { "type": kind, "content": content } });
    if let Some(card) = card {
        payload["card"] = json!({ "type": "raw", "data": card });
    }
    payload
}

/// The card ops the launcher answers.
pub fn is_launcher_op(op: &str) -> bool {
    matches!(
        op,
        "launcher_select_session" | "launcher_select_agent" | "launcher_select_model" | "launcher_cancel" | "launcher_submit"
    )
}

// MARK: - The service's side

impl FeishuService {
    /// `makeDefaultLauncherDraft`: the first session, its directory, the last agent used.
    pub(crate) fn default_launcher_draft(
        &self,
        message_id: &str,
        chat_id: &str,
        chat_type: &str,
        creator_open_id: &str,
        initial_prompt: &str,
    ) -> LauncherDraft {
        let sessions = self.bridge.list_sessions();
        let preferred = sessions.first();
        let raw_dir = preferred.map(session_directory).filter(|d| !d.is_empty()).unwrap_or_else(home_dir);
        let settings = BridgeSettings::from_config(&self.get_config());
        let agent = self
            .launcher
            .default_agent()
            .or_else(|| LauncherAgent::parse(&settings.default_launcher_agent))
            .unwrap_or(LauncherAgent::Codex);
        LauncherDraft {
            message_id: message_id.into(),
            chat_id: chat_id.into(),
            chat_type: chat_type.into(),
            creator_open_id: creator_open_id.into(),
            initial_prompt: initial_prompt.into(),
            session_selection: preferred
                .map(|s| SessionSelection::Existing(s.session_id.clone()))
                .unwrap_or(SessionSelection::CreateNew),
            selected_agent: agent,
            model_selection: DEFAULT_MODEL.into(),
            custom_model: String::new(),
            selected_effort: DEFAULT_EFFORT.into(),
            fast_mode: false,
            custom_directory: abbreviate_home(&raw_dir),
            custom_session_name: String::new(),
            quoted_context: None,
            relay: None,
            created_at: Instant::now(),
        }
    }

    /// `presentRelayLauncher`: a relay launcher for the agent in `source_block_id`, posted in
    /// `msg`'s chat, its session and directory preselected and a partner agent suggested.
    pub(crate) async fn present_relay_launcher(
        self: &Arc<Self>,
        msg: &FeishuInboundMessage,
        source_block_id: &str,
        instruction: String,
    ) -> Option<String> {
        let block = self.bridge.get_block(source_block_id)?;
        let sessions = self.bridge.list_sessions();
        let workspace = sessions
            .iter()
            .find(|s| s.session_id == block.session_id)
            .map(|s| s.label.clone())
            .unwrap_or_default();
        let agent_name = fugue_conversations::dual_track::detect_agent_name(&block.program_name, &block.title);
        let mut draft = self.default_launcher_draft("", &msg.chat_id, &msg.chat_type, &msg.sender_open_id, &instruction);
        let (agent, role) = suggested_partner(&agent_name, draft.selected_agent);
        draft.selected_agent = agent;
        draft.session_selection = SessionSelection::Existing(block.session_id.clone());
        draft.custom_directory = abbreviate_home(&block.cwd);
        draft.relay = Some(RelayDraft {
            source_block_id: block.block_id.clone(),
            source_agent_name: agent_name,
            source_workspace_name: workspace,
            source_display_path: abbreviate_home(&block.cwd),
            role,
        });
        let catalog = self.catalog_for_card(draft.selected_agent, None).await;
        let card = build_launcher_card(&mut draft, &CardContext { sessions: &sessions, catalog: &catalog });
        let cfg = self.get_config();
        let (receive_id, receive_type) = if !msg.chat_id.is_empty() {
            (msg.chat_id.clone(), "chat_id")
        } else {
            (msg.sender_open_id.clone(), "open_id")
        };
        let posted = self.messenger().post_card(&cfg, &receive_id, receive_type, &card).await.ok()?;
        draft.message_id = posted.clone();
        self.launcher.store(draft);
        Some(posted)
    }

    /// The handoff packet of `relay` for a launch into `target_cwd` (`AgentRelayBuilder` +
    /// `handleLauncherSubmit`): the kickoff prompt, or `None` when the source tab is gone.
    async fn relay_kickoff(
        &self,
        relay: &RelayDraft,
        target: LauncherAgent,
        role: fugue_conversations::agent_relay::AgentRelayRolePreset,
        instruction: &str,
        target_cwd: &str,
    ) -> Option<String> {
        use fugue_conversations::agent_relay::*;
        let block = self.bridge.get_block(&relay.source_block_id).filter(|b| b.exited.is_none())?;
        let plain = self.bridge.capture_plain(&block.block_id, true).unwrap_or_default();
        let lines: Vec<&str> = plain.lines().collect();
        let tail = lines[lines.len().saturating_sub(RELAY_CAPTURE_ROWS)..].join("\n");
        let viewport = self.bridge.capture_viewport(&block.block_id, false).unwrap_or_default();
        let source = AgentRelaySource {
            workspace_name: relay.source_workspace_name.clone(),
            block_id: block.block_id.clone(),
            agent: block.agent.clone(),
            program_name: block.program_name.clone(),
            title: block.title.clone(),
            label: block.label.clone(),
            cwd: block.cwd.clone(),
            terminal_text: Some(tail),
            transcript: None,
        };
        let request = AgentRelayRequest {
            target: AgentRelayHarness::parse(target.launch_id()).or_else(|| AgentRelayHarness::from_agent_name(target.display_name()))?,
            disposition: AgentRelayDisposition::NewTab,
            role,
            custom_instruction: instruction.to_string(),
        };
        let target_cwd = target_cwd.to_string();
        tokio::task::spawn_blocking(move || {
            let transcript = relay_transcript_from_structured(&fugue_conversations::dual_track::extract_structured_transcript(&block, &viewport));
            let source = AgentRelaySource { transcript, ..source };
            let packet = build_packet(source, &AgentRelayPreferences::standard(), &request, &SystemGit::default());
            let same_dir = std::fs::canonicalize(&packet.cwd).ok() == std::fs::canonicalize(&target_cwd).ok();
            let path = if same_dir {
                packet.preferred_relative_packet_path()
            } else {
                packet.saved_file_path.as_ref().map(|saved| {
                    Path::new(saved).with_file_name(packet.archive_file_name()).to_string_lossy().into_owned()
                })
            };
            packet.build_kickoff_prompt(path.as_deref())
        })
        .await
        .ok()
    }

    /// The agent's models from `agent.catalog` on a blocking thread; `None` when the CLI did
    /// not answer within `timeout` (the call goes on and fills the cache for the next card).
    pub(crate) async fn fetch_catalog(self: &Arc<Self>, agent: LauncherAgent, timeout: Duration) -> Option<Vec<ModelOption>> {
        let service = Arc::clone(self);
        let job = tokio::task::spawn_blocking(move || {
            let params = json!({ "agents": [agent.launch_id()] });
            match service.bridge.agent_catalog(&params) {
                Ok(catalog) => {
                    let models = models_from_catalog(&catalog, agent);
                    service.launcher.remember_catalog(agent, models.clone());
                    Some(models)
                }
                Err(err) => {
                    warn!(agent = agent.raw(), error = %err, "agent.catalog failed for the Feishu launcher");
                    None
                }
            }
        });
        tokio::time::timeout(timeout, job).await.ok().and_then(Result::ok).flatten()
    }

    /// Whether `agent`'s models are known already (`bridge::prewarm`).
    pub(crate) fn launcher_catalog_is_cached(&self, agent: LauncherAgent) -> bool {
        self.launcher.cached_catalog(agent).is_some()
    }

    /// `resolveCatalogForLauncher`: the cached list, else the live one if it comes quickly;
    /// with neither, an empty list now and the card patched once the CLI answers.
    async fn catalog_for_card(self: &Arc<Self>, agent: LauncherAgent, message_id: Option<&str>) -> Vec<ModelOption> {
        if let Some(cached) = self.launcher.cached_catalog(agent) {
            return cached;
        }
        if let Some(models) = self.fetch_catalog(agent, CATALOG_INLINE_TIMEOUT).await {
            return models;
        }
        if let Some(message_id) = message_id.filter(|m| !m.is_empty()) {
            self.patch_launcher_when_catalog_arrives(agent, message_id.to_string());
        }
        Vec::new()
    }

    /// `scheduleLauncherCardRefresh`: once `agent`'s models are known, the open card still
    /// showing that agent gets them.
    fn patch_launcher_when_catalog_arrives(self: &Arc<Self>, agent: LauncherAgent, message_id: String) {
        let service = Arc::clone(self);
        tokio::spawn(async move {
            let Some(models) = service.fetch_catalog(agent, Duration::from_secs(60)).await else { return };
            let Some(mut draft) = service.launcher.draft(&message_id) else { return };
            if draft.selected_agent != agent {
                return;
            }
            let sessions = service.bridge.list_sessions();
            let card = build_launcher_card(&mut draft, &CardContext { sessions: &sessions, catalog: &models });
            service.launcher.store(draft);
            let cfg = service.get_config();
            if let Err(err) = service.messenger().patch_card(&cfg, &message_id, &card).await {
                warn!(message_id, error = %err, "failed to patch the launcher card with the agent's models");
            }
        });
    }

    /// `presentSessionLauncher` / `postLauncherDraftCard`: posts a launcher card where `msg`
    /// came from (its chat, else the sender's direct messages).
    pub(crate) async fn present_launcher(
        self: &Arc<Self>,
        msg: &FeishuInboundMessage,
        prompt: String,
        directory: Option<String>,
    ) -> Option<String> {
        let mut draft = self.default_launcher_draft("", &msg.chat_id, &msg.chat_type, &msg.sender_open_id, &prompt);
        if let Some(dir) = directory {
            draft.custom_directory = abbreviate_home(&dir);
            draft.session_selection = SessionSelection::CreateNew;
        }
        self.post_launcher_draft(msg, draft).await
    }

    /// The launcher with a quoted or forwarded message's context (`draft.quotedContext`).
    pub(crate) async fn present_launcher_with_context(
        self: &Arc<Self>,
        msg: &FeishuInboundMessage,
        prompt: String,
        quoted_context: Option<String>,
    ) -> Option<String> {
        let mut draft = self.default_launcher_draft("", &msg.chat_id, &msg.chat_type, &msg.sender_open_id, &prompt);
        draft.quoted_context = quoted_context;
        self.post_launcher_draft(msg, draft).await
    }

    /// `postLauncherDraftCard`.
    async fn post_launcher_draft(self: &Arc<Self>, msg: &FeishuInboundMessage, mut draft: LauncherDraft) -> Option<String> {
        let catalog = self.catalog_for_card(draft.selected_agent, None).await;
        let sessions = self.bridge.list_sessions();
        let card = build_launcher_card(&mut draft, &CardContext { sessions: &sessions, catalog: &catalog });
        let cfg = self.get_config();
        let (receive_id, receive_type) = if !msg.chat_id.is_empty() {
            (msg.chat_id.clone(), "chat_id")
        } else {
            (msg.sender_open_id.clone(), "open_id")
        };
        let posted = match self.messenger().post_card(&cfg, &receive_id, receive_type, &card).await {
            Ok(id) => id,
            Err(err) => {
                warn!(error = %err, "failed to post the Feishu launcher card");
                return None;
            }
        };
        draft.message_id = posted.clone();
        let agent = draft.selected_agent;
        self.launcher.store(draft);
        if catalog.is_empty() && self.launcher.cached_catalog(agent).is_none() {
            self.patch_launcher_when_catalog_arrives(agent, posted.clone());
        }
        Some(posted)
    }

    /// Whether the server answers this card action as the launcher's: one of its ops on a card
    /// it posted, or on any launcher card while the app does not take events (the app's own
    /// cards, posted before, then get a fresh draft as the app gave them).
    pub(crate) fn launcher_takes_action(&self, action: &FeishuInboundCardAction) -> bool {
        let op = action.value_map.get("op").map(String::as_str).unwrap_or("");
        is_launcher_op(op)
            && (self.launcher.draft(&action.open_message_id).is_some() || !self.app_inbound.is_subscribed())
    }

    /// A launcher card's callback (`handleLauncher*`).
    pub(crate) async fn handle_launcher_action(self: &Arc<Self>, action: FeishuInboundCardAction) -> Value {
        let op = action.value_map.get("op").cloned().unwrap_or_default();
        let message_id = action.open_message_id.clone();
        let chat_id = action.open_chat_id.clone().unwrap_or_default();
        let mut draft = self
            .launcher
            .draft(&message_id)
            .unwrap_or_else(|| self.default_launcher_draft(&message_id, &chat_id, "", &action.operator_open_id, ""));
        let draft_chat = if draft.chat_id.is_empty() { chat_id.clone() } else { draft.chat_id.clone() };
        if op != "launcher_cancel" && draft.chat_type != "p2p" && self.is_schedule_dedicated_group(&draft_chat) {
            return inline_response(
                "error",
                &fugue_schedules::routing::dedicated_schedule_group_rejection_message(),
                None,
            );
        }
        let option = action.value_map.get("option").map(|s| s.trim().to_string()).unwrap_or_default();
        let toast = match op.as_str() {
            "launcher_select_session" => {
                if option == "new_session" {
                    draft.session_selection = SessionSelection::CreateNew;
                } else if option == "new_window" {
                    draft.session_selection = SessionSelection::CreateNewWindow;
                } else if let Some(id) = option.strip_prefix("session:") {
                    draft.session_selection = SessionSelection::Existing(id.to_string());
                    if let Some(s) = self.bridge.list_sessions().iter().find(|s| s.session_id == id) {
                        draft.custom_directory = abbreviate_home(&session_directory(s));
                    }
                }
                l("Updated Session selection.")
            }
            "launcher_select_agent" => {
                if let Some(next) = LauncherAgent::parse(&option).filter(|a| a.raw() == option) {
                    if next != draft.selected_agent {
                        draft.selected_agent = next;
                        draft.model_selection = DEFAULT_MODEL.into();
                        draft.custom_model.clear();
                        draft.selected_effort = DEFAULT_EFFORT.into();
                    }
                }
                l("Updated Agent selection.")
            }
            "launcher_select_model" => {
                if !option.is_empty() {
                    draft.model_selection = option;
                }
                l("Updated Model selection.")
            }
            "launcher_cancel" => return self.cancel_launcher(&message_id).await,
            _ => return self.submit_launcher(action, draft).await,
        };
        let catalog = self.catalog_for_card(draft.selected_agent, Some(&message_id)).await;
        let sessions = self.bridge.list_sessions();
        let card = build_launcher_card(&mut draft, &CardContext { sessions: &sessions, catalog: &catalog });
        self.launcher.store(draft);
        if !message_id.is_empty() {
            let cfg = self.get_config();
            if let Err(err) = self.messenger().patch_card(&cfg, &message_id, &card).await {
                warn!(message_id, error = %err, "failed to patch the launcher card");
            }
        }
        inline_response("info", &toast, Some(card))
    }

    async fn cancel_launcher(&self, message_id: &str) -> Value {
        self.launcher.remove(message_id);
        let body = format!("<font color='grey'>{}</font>", card20::escape_markdown_inline(&l("Session creation cancelled.")));
        let card = card20::build_launcher_status_card_object(
            &l("New Session"),
            &l("Cancelled"),
            "neutral",
            card20::DEFAULT_STATUS_SUBTITLE,
            &body,
            None,
            card20::MAX_HEADER_TITLE_LENGTH,
        );
        if !message_id.is_empty() {
            let cfg = self.get_config();
            if let Err(err) = self.messenger().patch_card(&cfg, message_id, &card).await {
                warn!(message_id, error = %err, "failed to patch the cancelled launcher card");
            }
        }
        inline_response("info", &l("Cancelled"), Some(card))
    }

    /// `handleLauncherSubmit` + `launchAgentAndBindTopic`: starts the agent with `agent.launch`,
    /// turns the launcher card into the topic's root card and binds the topic to the new tab.
    async fn submit_launcher(self: &Arc<Self>, action: FeishuInboundCardAction, mut draft: LauncherDraft) -> Value {
        // The person who starts the session is the owner when none is recorded yet.
        self.record_owner_if_missing(&action.operator_open_id);
        let form = |key: &str, fallback: &str| -> String {
            action.form_value.get(key).map(String::as_str).unwrap_or(fallback).trim().to_string()
        };
        let prompt = form("prompt", &draft.initial_prompt.clone());
        let selected_agent = action
            .form_value
            .get("agent")
            .and_then(|a| LauncherAgent::parse(a))
            .unwrap_or(draft.selected_agent);
        let model_choice = form("model", &draft.model_selection.clone());
        let raw_custom_model = form("custom_model", &draft.custom_model.clone());
        let raw_effort = form("effort", &draft.selected_effort.clone());
        let raw_cwd = form("custom_cwd", &draft.custom_directory.clone());
        let session_name = form("session_name", &draft.custom_session_name.clone());

        let catalog = self.launcher.cached_catalog(selected_agent).unwrap_or_default();
        let cap = capability(selected_agent, &model_choice, &catalog);
        let resolved_model = if model_choice == CUSTOM_MODEL {
            if raw_custom_model.is_empty() {
                return inline_response("warning", &l("Please enter a custom model ID."), None);
            }
            if !is_safe_model_id(&raw_custom_model) {
                return inline_response("warning", &l("Invalid custom model ID."), None);
            }
            Some(raw_custom_model.clone())
        } else if model_choice.is_empty() || model_choice == DEFAULT_MODEL {
            None
        } else {
            if !is_safe_model_id(&model_choice) {
                return inline_response("warning", &l("Invalid custom model ID."), None);
            }
            Some(model_choice.clone())
        };
        let resolved_effort = if raw_effort.is_empty() || raw_effort == DEFAULT_EFFORT || cap.efforts.is_empty() {
            None
        } else if cap.efforts.contains(&raw_effort) || (model_choice == CUSTOM_MODEL && is_safe_effort(&raw_effort)) {
            Some(raw_effort.clone())
        } else {
            None
        };
        let fast_mode = cap.supports_fast_mode
            && match action.form_value.get("fast_mode").map(|v| v.trim().to_lowercase()) {
                Some(raw) => raw == "1" || raw == "true" || raw == "yes",
                None => draft.fast_mode,
            };

        draft.initial_prompt = prompt.clone();
        draft.selected_agent = selected_agent;
        draft.model_selection = if model_choice.is_empty() { DEFAULT_MODEL.into() } else { model_choice };
        draft.custom_model = raw_custom_model;
        draft.selected_effort = resolved_effort.clone().unwrap_or_else(|| DEFAULT_EFFORT.into());
        draft.fast_mode = fast_mode;
        draft.custom_directory = raw_cwd.clone();
        draft.custom_session_name = session_name.clone();
        if let Some(relay) = draft.relay.as_mut() {
            let raw_role = form("relay_role", relay.role.raw());
            if let Some(role) = fugue_conversations::agent_relay::AgentRelayRolePreset::ALL.iter().find(|r| r.raw() == raw_role) {
                relay.role = *role;
            }
        }
        self.launcher.store(draft.clone());
        self.launcher.remember_default_agent(selected_agent);

        let tab_label = match &draft.relay {
            Some(relay) => format!("{} · {}", selected_agent.display_name(), l(relay.role.badge())),
            None => selected_agent.display_name().to_string(),
        };
        // A tab the launcher card opens posts in the chat the card is in: it does not inherit
        // its session's default group.
        let mut params = json!({ "agent": selected_agent.launch_id(), "label": tab_label, "feishu_route": "none" });
        let sessions = self.bridge.list_sessions();
        let (target_cwd, workspace_name) = match &draft.session_selection {
            SessionSelection::CreateNew | SessionSelection::CreateNewWindow => {
                let expanded = expand_user_path(&raw_cwd);
                if !Path::new(&expanded).is_dir() {
                    let shown = if raw_cwd.is_empty() { expanded.clone() } else { raw_cwd.clone() };
                    return inline_response("warning", &lf!("Directory does not exist: %@", shown), None);
                }
                params["target"] = json!("new_session");
                let name = if session_name.is_empty() { None } else { Some(session_name.clone()) };
                if let Some(name) = &name {
                    params["session_label"] = json!(name);
                }
                let workspace = name.unwrap_or_else(|| {
                    Path::new(&expanded)
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_else(|| expanded.clone())
                });
                (expanded, workspace)
            }
            SessionSelection::Existing(id) => {
                let Some(session) = sessions.iter().find(|s| &s.session_id == id).or_else(|| sessions.first()) else {
                    return inline_response("warning", &l("Selected Session is no longer open."), None);
                };
                params["target"] = json!({ "kind": "new_window", "session_id": session.session_id });
                (session_directory(session), session.label.clone())
            }
        };
        params["cwd"] = json!(target_cwd);
        if let Some(model) = &resolved_model {
            params["model"] = json!(model);
        }
        if let Some(effort) = &resolved_effort {
            params["effort"] = json!(effort);
        }
        if fast_mode {
            params["fast_mode"] = json!(true);
        }
        let relay_prompt = match &draft.relay {
            Some(relay) => match self.relay_kickoff(relay, selected_agent, relay.role, &prompt, &target_cwd).await {
                Some(kickoff) => Some(kickoff),
                None => return inline_response("warning", &l("Agent window is no longer open."), None),
            },
            None => None,
        };
        let launch_prompt = match draft.quoted_context.as_deref().map(str::trim).filter(|q| !q.is_empty()) {
            _ if relay_prompt.is_some() => relay_prompt.clone().unwrap_or_default(),
            Some(quoted) => quoted_launch_prompt(quoted, &prompt),
            None => prompt.clone(),
        };
        if !launch_prompt.is_empty() {
            params["prompt"] = json!(launch_prompt);
        }
        if let Some(extra) = self.launch_overrides.lock().clone() {
            for (key, value) in extra {
                params[key] = value;
            }
        }
        self.launcher.remove(&action.open_message_id);

        let bridge = Arc::clone(&self.bridge);
        let launched = tokio::task::spawn_blocking(move || bridge.launch_agent(&params)).await;
        let launched = match launched {
            Ok(Ok(v)) => v,
            Ok(Err(err)) => {
                warn!(error = %err, "the Feishu launcher could not start the agent");
                return inline_response("error", &l("Failed to create terminal Tab."), None);
            }
            Err(_) => return inline_response("error", &l("Failed to create terminal Tab."), None),
        };
        let text = |key: &str| launched.get(key).and_then(Value::as_str).unwrap_or_default().to_string();
        let (block_id, session_id) = (text("block_id"), text("session_id"));
        if block_id.is_empty() {
            return inline_response("error", &l("Failed to create terminal Tab."), None);
        }
        let workspace_name = self
            .bridge
            .list_sessions()
            .into_iter()
            .find(|s| s.session_id == session_id)
            .map(|s| s.label)
            .filter(|l| !l.trim().is_empty())
            .unwrap_or(workspace_name);

        let cfg = self.get_config();
        let chat_type = if !draft.chat_type.trim().is_empty() {
            draft.chat_type.clone()
        } else if draft.chat_id.starts_with("oc_") {
            "group".to_string()
        } else {
            "p2p".to_string()
        };
        let requester = if action.operator_open_id.is_empty() { draft.creator_open_id.clone() } else { action.operator_open_id.clone() };
        let chat_id = if draft.chat_id.is_empty() { action.open_chat_id.clone().unwrap_or_default() } else { draft.chat_id.clone() };
        let layout = self.session_layout_for(&chat_type);
        if chat_type != "p2p" && !chat_id.is_empty() {
            self.probe_group_scope_if_unknown(&chat_id).await;
        }
        let root_card = self.launched_topic_root_card(
            &block_id,
            selected_agent.display_name(),
            &tab_label,
            &workspace_name,
            &target_cwd,
            &chat_type,
            &chat_id,
            layout,
            &requester,
        );
        let root_id = action.open_message_id.clone();
        if let Err(err) = self.messenger().patch_card(&cfg, &root_id, &root_card).await {
            warn!(root_id, error = %err, "failed to turn the launcher card into the topic's root card");
        }
        // The agent's output streams into the topic as Card 2.0 segments (`bridge::sync`).
        self.bind_launched_block_in(&block_id, &session_id, chat_id.clone(), &chat_type, root_id, &tab_label, layout);
        // A session started from a flat group becomes the tab that group is bound to.
        if layout == TopicLayout::Flat && !chat_id.is_empty() {
            self.bind_group_record(&chat_id, "", &block_id).await;
        }
        let toast = if draft.relay.is_some() {
            lf!("Relayed to %@", selected_agent.display_name())
        } else {
            lf!("Started %@ in %@", selected_agent.display_name(), workspace_name)
        };
        inline_response("success", &toast, Some(root_card))
    }

    /// The root card of a topic the launcher opened (`buildTopicRootCardObject` as
    /// `launchAgentAndBindTopic` fills it). Relay and share stay off: they are still the app's.
    #[allow(clippy::too_many_arguments)]
    fn launched_topic_root_card(
        &self,
        block_id: &str,
        agent_name: &str,
        tab_title: &str,
        workspace_name: &str,
        cwd: &str,
        chat_type: &str,
        chat_id: &str,
        layout: TopicLayout,
        requester: &str,
    ) -> Value {
        let bot = self.runtime.read().bot_identity.clone();
        let mention = card20::sanitized_mention_open_id(Some(requester))
            .filter(|m| Some(m.as_str()) != bot.bot_open_id.as_deref())
            .or_else(|| {
                card20::sanitized_mention_open_id(Some(&super::settings::effective_owner_open_id(&self.get_config())))
            });
        let mut input = TopicRootCardInput {
            agent_name: agent_name.into(),
            tab_title: tab_title.into(),
            workspace_name: workspace_name.into(),
            display_path: abbreviate_home(cwd),
            activity_state: CardState::Working,
            block_id: block_id.into(),
            mention_open_id: mention,
            layout: if layout == TopicLayout::Flat { SessionLayout::Flat } else { SessionLayout::Topic },
            ..Default::default()
        };
        let chat = (!chat_id.is_empty()).then_some(chat_id);
        self.fill_root_card_options(&mut input, &self.get_config(), chat_type, chat);
        card20::build_topic_root_card_object(&input)
    }

    /// Whether `chat_id` is a group the scheduler posts its runs to and nothing else
    /// (`isScheduleDedicatedGroup`): not when a session's topic or a tab is bound there.
    pub(crate) fn is_schedule_dedicated_group(&self, chat_id: &str) -> bool {
        use fugue_schedules::host::ScheduleHost;
        let Some(rt) = self.schedule_runtime() else { return false };
        if chat_id.trim().is_empty() || rt.host.is_session_bound_group(chat_id) || self.app_flat_groups.read().contains(chat_id) {
            return false;
        }
        fugue_schedules::routing::is_schedule_dedicated_group(chat_id, &rt.host.settings().default_target, &rt.engine.tasks())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model(id: &str, efforts: &[&str], default: bool, fast: bool) -> ModelOption {
        ModelOption {
            id: id.into(),
            label: format!("{id} label"),
            efforts: efforts.iter().map(|s| s.to_string()).collect(),
            is_default: default,
            supports_fast_mode: fast,
        }
    }

    fn session(id: &str, label: &str, cwd: &str, tabs: usize) -> SessionSnapshot {
        serde_json::from_value(json!({
            "session_id": id, "label": label, "cwd": cwd, "active_window_id": null, "revision": 0,
            "windows": (0..tabs).map(|i| json!({
                "window_id": format!("w{i}"), "session_id": id, "label": "", "focused_block_id": "",
                "layout": { "type": "terminal", "block_id": format!("b{i}") }, "zoomed_block_id": null, "blocks": []
            })).collect::<Vec<_>>()
        }))
        .unwrap()
    }

    fn draft(agent: LauncherAgent) -> LauncherDraft {
        LauncherDraft {
            message_id: "om_card".into(),
            chat_id: String::new(),
            chat_type: "p2p".into(),
            creator_open_id: "ou_owner".into(),
            initial_prompt: String::new(),
            session_selection: SessionSelection::Existing("s1".into()),
            selected_agent: agent,
            model_selection: DEFAULT_MODEL.into(),
            custom_model: String::new(),
            selected_effort: DEFAULT_EFFORT.into(),
            fast_mode: false,
            custom_directory: "~".into(),
            custom_session_name: String::new(),
            quoted_context: None,
            relay: None,
            created_at: Instant::now(),
        }
    }

    fn named<'a>(v: &'a Value, name: &str) -> Option<&'a Value> {
        match v {
            Value::Object(map) if map.get("name") == Some(&json!(name)) => Some(v),
            Value::Object(map) => map.values().find_map(|c| named(c, name)),
            Value::Array(items) => items.iter().find_map(|c| named(c, name)),
            _ => None,
        }
    }

    fn option_values(select: &Value) -> Vec<String> {
        select["options"].as_array().unwrap().iter().map(|o| o["value"].as_str().unwrap().to_string()).collect()
    }

    #[test]
    fn capability_follows_the_selected_model_then_the_agents_defaults() {
        let catalog = vec![model("gpt-a", &["low", "high"], true, true), model("gpt-b", &["medium"], false, false)];
        assert_eq!(capability(LauncherAgent::Codex, "gpt-b", &catalog).efforts, vec!["medium"]);
        assert!(!capability(LauncherAgent::Codex, "gpt-b", &catalog).supports_fast_mode);
        let def = capability(LauncherAgent::Codex, DEFAULT_MODEL, &catalog);
        assert_eq!(def.efforts, vec!["low", "high"]);
        assert!(def.supports_fast_mode);
        assert_eq!(capability(LauncherAgent::Codex, DEFAULT_MODEL, &[]).efforts.len(), 6);
        assert_eq!(capability(LauncherAgent::Claude, CUSTOM_MODEL, &[]).efforts, vec!["low", "medium", "high", "xhigh", "max"]);
        assert!(capability(LauncherAgent::Cursor, DEFAULT_MODEL, &catalog).efforts.is_empty());
        assert_eq!(capability(LauncherAgent::Antigravity, DEFAULT_MODEL, &[]).efforts, vec!["low", "medium", "high"]);
    }

    #[test]
    fn model_and_effort_ids_are_validated_as_the_app_does() {
        assert!(is_safe_model_id("claude-opus-5-5[1m]"));
        assert!(is_safe_model_id("vendor/gpt-6-luna"));
        assert!(!is_safe_model_id(" gpt"));
        assert!(!is_safe_model_id("-rf"));
        assert!(!is_safe_model_id("a;b"));
        assert!(!is_safe_model_id(&"a".repeat(129)));
        assert!(is_safe_effort("xhigh"));
        assert!(!is_safe_effort("x high"));
    }

    #[test]
    fn a_quoted_message_starts_the_agent_with_an_english_prompt() {
        assert_eq!(
            quoted_launch_prompt("线上出现 OOM 告警\nsecond line", "look into it"),
            "[Quoted/forwarded Feishu context]\n线上出现 OOM 告警\nsecond line\n\n[Task instructions]\nlook into it"
        );
        assert_eq!(
            quoted_launch_prompt("the build fails on CI", ""),
            "[Quoted/forwarded Feishu context]\nthe build fails on CI\n\nRead the context above, then analyze it and handle it."
        );
    }

    #[test]
    fn effort_labels() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
        assert_eq!(effort_display_label("xhigh"), "Extra High");
        assert_eq!(effort_display_label("super-fast"), "Super Fast");
    }

    #[test]
    fn the_card_lists_sessions_models_and_efforts_and_corrects_stale_choices() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
        let sessions = vec![session("s1", "Work", "/tmp", 2), session("s2", "Play", "/var", 1)];
        let catalog = vec![model("gpt-a", &["low", "high"], true, true)];
        let mut d = draft(LauncherAgent::Codex);
        d.session_selection = SessionSelection::Existing("gone".into());
        d.model_selection = "removed-model".into();
        d.selected_effort = "ultra".into();
        let card = build_launcher_card(&mut d, &CardContext { sessions: &sessions, catalog: &catalog });
        assert_eq!(d.session_selection, SessionSelection::Existing("s1".into()));
        assert_eq!(d.model_selection, DEFAULT_MODEL);
        assert_eq!(d.selected_effort, DEFAULT_EFFORT);
        let session_select = named(&card, "session_target").unwrap();
        assert_eq!(option_values(session_select), vec!["session:s1", "session:s2", "new_session", "new_window"]);
        let first_label = session_select["options"][0]["text"]["content"].as_str().unwrap();
        assert_eq!(first_label, "🟢 Work · /tmp (2 Tab · Active)");
        assert!(session_select["options"][1]["text"]["content"].as_str().unwrap().starts_with("⚪ Play"));
        let models = named(&card, "model_target").unwrap();
        assert_eq!(option_values(models), vec![DEFAULT_MODEL, "gpt-a", CUSTOM_MODEL]);
        assert_eq!(models["options"][0]["text"]["content"], json!("Use CLI default (gpt-a label)"));
        assert_eq!(option_values(named(&card, "effort").unwrap()), vec![DEFAULT_EFFORT, "low", "high"]);
        assert!(named(&card, "fast_mode").is_some());
        let agents = option_values(named(&card, "agent_target").unwrap());
        assert_eq!(agents, vec!["codex", "traex", "claude", "antigravity", "cursor"]);
    }

    #[test]
    fn without_sessions_the_card_offers_a_new_one() {
        let mut d = draft(LauncherAgent::Cursor);
        d.fast_mode = true;
        let card = build_launcher_card(&mut d, &CardContext { sessions: &[], catalog: &[] });
        assert_eq!(d.session_selection, SessionSelection::CreateNew);
        assert!(!d.fast_mode, "Cursor has no fast mode");
        assert!(named(&card, "custom_cwd").is_some());
        assert!(named(&card, "effort").is_none());
    }

    #[test]
    fn the_catalog_answer_is_read_per_agent() {
        let catalog = json!({ "agents": [
            { "id": "agy", "models": [{ "id": "gemini-3", "label": "Gemini 3", "efforts": ["low"], "is_default": true, "supports_fast_mode": false }] },
            { "id": "codex", "models": [] }
        ]});
        let models = models_from_catalog(&catalog, LauncherAgent::Antigravity);
        assert_eq!(models.len(), 1);
        assert_eq!(models[0].id, "gemini-3");
        assert!(models[0].is_default);
        assert!(models_from_catalog(&catalog, LauncherAgent::Claude).is_empty());
    }

    #[test]
    fn drafts_keep_the_newest_sixty_four() {
        let dir = std::env::temp_dir().join(format!("fg-launcher-{}", uuid::Uuid::new_v4().simple()));
        let state = LauncherState::new(&dir);
        for i in 0..70 {
            let mut d = draft(LauncherAgent::Codex);
            d.message_id = format!("om_{i}");
            state.store(d);
        }
        assert!(state.draft("om_0").is_none());
        assert!(state.draft("om_69").is_some());
        assert_eq!(state.drafts.lock().len(), MAX_ACTIVE_LAUNCHERS);
        std::fs::create_dir_all(&dir).unwrap();
        state.remember_default_agent(LauncherAgent::Claude);
        assert_eq!(LauncherState::new(&dir).default_agent(), Some(LauncherAgent::Claude));
        let _ = std::fs::remove_dir_all(dir);
    }
}
