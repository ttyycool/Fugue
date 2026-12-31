//! Topic routing: where one tab's Feishu topics open. A port of the app's
//! `FeishuPaneRouting.swift`.
//!
//! A routed block opens each agent session as its own topic in the chosen group instead of the
//! default target, and replies in that topic reach the block the same way replies in a
//! direct-message topic do. A session can have a default group that its new tabs inherit.
//!
//! Requests reach it as `fugue feishu route` (`handle_feishu_cli`, `cli_route`), as the
//! `feishu.route.*`, `feishu.session_route.*` and `feishu.routes.*` RPCs (`handle_routes_rpc`),
//! and from fugue-server when it opens a tab (`apply_inherited_default_route`, the `new`
//! request's `feishu_chat_id`, the `feishu_route` and `feishu_default_route` parameters).
//!
//! Left out of the port: the Settings sheet's own helpers (batch apply to existing tabs, the
//! summary counts, the display state enum, the debug preview), which the clients build from
//! `feishu.routes.get` and the RPCs above.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use chrono::{DateTime, SecondsFormat, Utc};
use parking_lot::RwLock;
use serde_json::{json, Map, Value};
use tracing::{info, warn};

use super::proactive::{normalize_block_id, CliFailure};
use super::settings::BridgeSettings;
use super::sync::share::binding_streams_into;
use super::sync::block_runs_agent;
use super::topics::{PaneRoute, SessionLayout};
use crate::im::{FeishuChatInfo, FeishuDiscoveredChat};
use crate::FeishuService;
use fugue_conversations::i18n::l;
use fugue_schedules::types::ScheduleTarget;

/// The feature string: topic routes and session defaults are the server's (`feishu.route.*`,
/// `feishu.session_route.*`, `feishu.routes.*`, `fugue feishu route`, the `new` request's
/// `feishu_chat_id` / `no_feishu_route`, and `feishu_route` on `window.new`).
pub const FEATURE: &str = "feishu_routes.v1";

/// How many groups one refresh asks Feishu about to learn their `chat_mode`.
const MAX_CHAT_MODE_LOOKUPS: usize = 20;

/// The routing RPCs.
pub fn handles(method: &str) -> bool {
    method.starts_with("feishu.route.") || method.starts_with("feishu.session_route.") || method.starts_with("feishu.routes.")
}

/// The routing RPCs that ask Feishu and so answer later (the others answer at once).
pub fn waits_on_feishu(method: &str) -> bool {
    matches!(method, "feishu.route.check" | "feishu.route.set" | "feishu.routes.refresh_chats")
}

/// What routing remembers besides the store: each group's `chat_mode` as Feishu last told it
/// (`cachedChatModes`), and whether a refresh of the group list is under way.
#[derive(Default)]
pub struct RoutingState {
    chat_modes: RwLock<HashMap<String, String>>,
    refreshing: AtomicBool,
}

/// A group handed in as a route or a session default without asking Feishu (`feishu_route`,
/// `feishu_default_route`, `feishu.session_route.set`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RouteChat {
    pub chat_id: String,
    pub chat_name: String,
    pub chat_mode: Option<String>,
}

impl RouteChat {
    /// `{"chat_id", "chat_name"?, "chat_mode"?}`; `None` without a `chat_id` string.
    pub fn from_json(value: &Value) -> Option<Self> {
        let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        Some(Self {
            chat_id: value.get("chat_id").and_then(Value::as_str)?.to_string(),
            chat_name: text("chat_name").unwrap_or_default(),
            chat_mode: text("chat_mode"),
        })
    }
}

fn not_found(message: impl Into<String>) -> CliFailure {
    CliFailure::new(message, "not_found")
}

fn bad_request(message: impl Into<String>) -> CliFailure {
    CliFailure::new(message, "bad_request")
}

fn conflict(message: impl Into<String>) -> CliFailure {
    CliFailure::new(message, "conflict")
}

fn iso8601(date: &DateTime<Utc>) -> String {
    date.to_rfc3339_opts(SecondsFormat::Secs, true)
}

fn required<'a>(params: &'a Value, key: &str) -> Result<&'a str, CliFailure> {
    params
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| bad_request(format!("{key} required")))
}

impl FeishuService {
    // MARK: - Checking a group

    fn has_credentials(&self) -> bool {
        let cfg = self.get_config();
        !cfg.app_id.trim().is_empty() && !cfg.app_secret.trim().is_empty()
    }

    /// Whether the bridge could open a topic now: on, with credentials and a target.
    fn bridge_can_open_topics(&self) -> bool {
        let cfg = self.get_config();
        cfg.enabled && self.has_credentials() && !cfg.receive_id.trim().is_empty()
    }

    /// The group's `chat_mode` as last learnt: from Feishu, else from a route to it.
    fn known_chat_mode(&self, chat_id: &str) -> Option<String> {
        if let Some(mode) = self.routing.chat_modes.read().get(chat_id) {
            return Some(mode.clone());
        }
        self.topics.read().pane_routes().values().find(|r| r.chat_id == chat_id).and_then(|r| r.chat_mode.clone())
    }

    fn remember_chat_mode(&self, chat_id: &str, mode: Option<&str>) {
        if let Some(mode) = mode.map(str::trim).filter(|m| !m.is_empty()) {
            self.routing.chat_modes.write().insert(chat_id.to_string(), mode.to_string());
        }
    }

    /// The checks a route's group must pass that need no request: a group chat id, not a direct
    /// chat (when its mode is known) and not a group reserved for scheduled tasks. The clean id.
    fn check_route_chat_locally(&self, raw_chat_id: &str, chat_mode: Option<&str>) -> Result<String, CliFailure> {
        let chat_id = raw_chat_id.trim();
        if !ScheduleTarget::is_valid_group_chat_id(chat_id) {
            return Err(bad_request(format!("A Feishu group chat ID starts with oc_: {raw_chat_id}")));
        }
        if chat_mode == Some("p2p") {
            return Err(bad_request(format!("{chat_id} is a direct chat, not a group")));
        }
        if self.is_schedule_dedicated_group(chat_id) {
            return Err(conflict(format!("Group {chat_id} is reserved for scheduled tasks; route the tab to another group")));
        }
        Ok(chat_id.to_string())
    }

    /// `validatePaneRouteChat`: checks that topics can open in `raw_chat_id` and returns what
    /// Feishu reports about it. Fails rather than falling back to the default target: the
    /// bridge must be on, the group must exist with the bot in it, and it must not be a direct
    /// chat or reserved for scheduled tasks.
    pub async fn validate_route_chat(&self, raw_chat_id: &str) -> Result<FeishuChatInfo, CliFailure> {
        let chat_id = raw_chat_id.trim();
        if !ScheduleTarget::is_valid_group_chat_id(chat_id) {
            return Err(bad_request(format!("A Feishu group chat ID starts with oc_: {raw_chat_id}")));
        }
        if !self.bridge_can_open_topics() {
            return Err(CliFailure::new(
                format!("The Feishu bridge is off or not configured, so no topic can open in {chat_id}"),
                "permission_denied",
            ));
        }
        let cfg = self.get_config();
        let info = self.messenger().fetch_chat_info(&cfg, chat_id).await.map_err(|err| {
            not_found(format!("Fugue cannot see Feishu group {chat_id}: it does not exist or the bot is not in it ({err})"))
        })?;
        let mode = info.chat_mode.as_deref().map(str::trim).filter(|m| !m.is_empty());
        self.check_route_chat_locally(chat_id, mode)?;
        self.remember_chat_mode(chat_id, mode);
        Ok(FeishuChatInfo { chat_id: chat_id.to_string(), name: info.name.trim().to_string(), chat_mode: mode.map(str::to_string) })
    }

    // MARK: - One block's route

    /// `routePane`: sends `block_id`'s topics to `chat` from now on. When an agent runs in the
    /// block and streams somewhere else, its live topic moves there now: a new root opens in
    /// the group and the old topic stays, with a note saying where the session went. Otherwise
    /// the block's next topic opens in the group. A failed move restores the previous route.
    pub async fn route_block(self: &Arc<Self>, block_id: &str, chat: &FeishuChatInfo) -> Result<Value, CliFailure> {
        let Some(block) = self.bridge.get_block(block_id).filter(|b| b.exited.is_none()) else {
            return Err(not_found("The terminal is no longer available"));
        };
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        if let Some(group) = self.active_group_binding(block_id, &settings) {
            return Err(conflict(format!(
                "This tab is bound to the flat group {} ({}); send /unbind there before routing it",
                group.chat_name, group.chat_id
            )));
        }
        let (previous_route, previous_binding) = {
            let topics = self.topics.read();
            (topics.pane_route(block_id).cloned(), topics.binding(block_id).cloned())
        };
        self.topics.write().set_pane_route(&chat.chat_id, &chat.name, chat.chat_mode.as_deref(), block_id, Utc::now(), true);

        let agent_running = block_runs_agent(&block);
        let mut moved = None;
        let mut warning = None;
        match &previous_binding {
            Some(previous) if agent_running && !binding_streams_into(Some(previous), &chat.chat_id, SessionLayout::Topic) => {
                let new_root = self
                    .share_block_topic_to_group(block_id, &chat.chat_id, &chat.name, false, None, Some(SessionLayout::Topic))
                    .await;
                if new_root.is_none() {
                    let mut topics = self.topics.write();
                    match &previous_route {
                        Some(route) => {
                            topics.set_pane_route(&route.chat_id, &route.chat_name, route.chat_mode.as_deref(), block_id, route.routed_at, false);
                        }
                        None => {
                            topics.remove_pane_route(block_id);
                        }
                    }
                    return Err(CliFailure::new(
                        format!(
                            "Could not move the tab's live topic into {}: the tab stayed busy or Feishu refused the card. Nothing changed; try again",
                            chat.chat_id
                        ),
                        "internal_error",
                    ));
                }
                moved = Some(previous.clone());
            }
            None if agent_running && self.may_create_topic(block_id, &cfg, &settings) => {
                // The agent runs but no topic is open yet: open it in the group now rather than
                // on the next pass.
                if let Some(ctx) = self.block_context(block_id) {
                    if let Err(err) = self.sync_block(&ctx, true, true).await {
                        warning = Some(format!("The topic did not open yet ({err}); Fugue tries again on its next pass"));
                    }
                    self.save_topics();
                }
            }
            _ => {}
        }

        let mut response = self.route_status(block_id);
        if let Some(moved) = moved {
            let root = moved.root_message_id.clone();
            response["previous_root_message_id"] = json!(root);
            if let Some(chat) = moved.chat_id_for_root(&root) {
                response["previous_chat_id"] = json!(chat);
            }
            if let Some(kind) = moved.chat_type_for_root(&root) {
                response["previous_chat_type"] = json!(kind);
            }
        }
        if let Some(warning) = warning {
            response["warning"] = json!(warning);
        }
        Ok(response)
    }

    /// `clearPaneRoute`: stops routing `block_id`. Its current topic stays where it is; the
    /// next one opens in the default target again.
    pub fn clear_block_route(&self, block_id: &str) -> Result<Value, CliFailure> {
        if self.bridge.get_block(block_id).is_none() {
            return Err(not_found("The terminal is no longer available"));
        }
        let removed = self.topics.write().remove_pane_route(block_id);
        let mut response = self.route_status(block_id);
        response["cleared"] = json!(removed.is_some());
        if let Some(removed) = removed {
            response["previous_chat_id"] = json!(removed.chat_id);
        }
        Ok(response)
    }

    /// `paneRouteStatus`: the block's route and the topic it streams into. `state` is `bound`
    /// once the live topic is in the route's group, `pending` while the route waits for the
    /// block's next topic, and `unrouted` without a route.
    pub fn route_status(&self, block_id: &str) -> Value {
        let topics = self.topics.read();
        let mut out = Map::new();
        out.insert("pane_id".into(), json!(block_id.strip_prefix("block:").unwrap_or(block_id)));
        out.insert("block_id".into(), json!(block_id));
        let binding = topics.binding(block_id);
        if let Some(b) = binding {
            let root = b.root_message_id.as_str();
            let mut topic = json!({ "root_message_id": root, "layout": b.layout_for_root(root).raw_value() });
            if let Some(chat) = b.chat_id_for_root(root) {
                topic["chat_id"] = json!(chat);
            }
            if let Some(kind) = b.chat_type_for_root(root) {
                topic["chat_type"] = json!(kind);
            }
            out.insert("topic".into(), topic);
        }
        let Some(route) = topics.pane_route(block_id) else {
            out.insert("state".into(), json!("unrouted"));
            return Value::Object(out);
        };
        out.insert("chat_id".into(), json!(route.chat_id));
        out.insert("chat_name".into(), json!(route.chat_name));
        if let Some(mode) = &route.chat_mode {
            out.insert("chat_mode".into(), json!(mode));
        }
        out.insert("layout".into(), json!(SessionLayout::Topic.raw_value()));
        out.insert("routed_at".into(), json!(iso8601(&route.routed_at)));
        match binding.filter(|b| binding_streams_into(Some(b), &route.chat_id, SessionLayout::Topic)) {
            Some(b) => {
                out.insert("state".into(), json!("bound"));
                out.insert("root_message_id".into(), json!(b.root_message_id));
            }
            None => {
                out.insert("state".into(), json!("pending"));
            }
        }
        Value::Object(out)
    }

    /// The status of a block that has a route (what a `new` reply carries as `feishu`).
    pub fn route_status_if_routed(&self, block_id: &str) -> Option<Value> {
        self.topics.read().pane_route(block_id)?;
        Some(self.route_status(block_id))
    }

    /// `fugue feishu route [--chat CHAT_ID | --clear]`: routes the block's topics to a group,
    /// stops routing it, or (with neither) reports its route and topic.
    pub(crate) async fn cli_route(self: &Arc<Self>, args: &Value, block_id: Option<&str>) -> Result<Value, CliFailure> {
        let Some(block_id) = block_id else {
            return Err(bad_request("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK"));
        };
        if args.get("clear").and_then(Value::as_bool) == Some(true) {
            return self.clear_block_route(block_id);
        }
        if let Some(raw_chat) = args.get("chat_id").and_then(Value::as_str) {
            let chat = self.validate_route_chat(raw_chat).await?;
            return self.route_block(block_id, &chat).await;
        }
        if self.bridge.get_block(block_id).is_none() {
            return Err(not_found("The terminal is no longer available"));
        }
        Ok(self.route_status(block_id))
    }

    // MARK: - New tabs

    /// `applyInheritedGroupDefaultRoute`: gives a newly opened block the default group of its
    /// session, without asking Feishu. Does nothing when the session has none, the bridge is
    /// off or not configured, the group is reserved for scheduled tasks, or the block already
    /// has a flat group binding or a route. `record_recent`: false for a tab restored from a
    /// client's snapshot, which is nobody's fresh choice. True when a route was set.
    pub fn apply_inherited_default_route(&self, session_id: &str, block_id: &str, record_recent: bool) -> bool {
        let Some(route) = self.topics.read().session_default_route(session_id).cloned() else { return false };
        let chat_id = route.chat_id.trim();
        if !ScheduleTarget::is_valid_group_chat_id(chat_id) || !self.bridge_can_open_topics() || self.is_schedule_dedicated_group(chat_id) {
            return false;
        }
        let settings = BridgeSettings::from_config(&self.get_config());
        if self.active_group_binding(block_id, &settings).is_some() || self.topics.read().pane_route(block_id).is_some() {
            return false;
        }
        let mode = route.chat_mode.clone().or_else(|| self.known_chat_mode(chat_id));
        self.topics.write().set_pane_route(chat_id, route.display_name(), mode.as_deref(), block_id, Utc::now(), record_recent);
        true
    }

    /// Routes a new block to the group a client hands back for it (`feishu_route` on
    /// `window.new` and `session.create`: a tab restored after the server restarted). Only the
    /// checks that need no request are made, and the group is not noted as recently chosen.
    pub fn restore_block_route(&self, block_id: &str, chat: &RouteChat) -> Result<(), CliFailure> {
        let chat_id = self.check_route_chat_locally(&chat.chat_id, chat.chat_mode.as_deref())?;
        let mode = chat.chat_mode.clone().or_else(|| self.known_chat_mode(&chat_id));
        self.topics.write().set_pane_route(&chat_id, &chat.chat_name, mode.as_deref(), block_id, Utc::now(), false);
        Ok(())
    }

    /// Gives a new split the route of the terminal it was split from. Without one it has none
    /// either, whatever its session's default is.
    pub fn copy_block_route(&self, from_block_id: &str, to_block_id: &str) {
        let mut topics = self.topics.write();
        let Some(route) = topics.pane_route(from_block_id).cloned() else { return };
        topics.set_pane_route(&route.chat_id, &route.chat_name, route.chat_mode.as_deref(), to_block_id, Utc::now(), false);
    }

    // MARK: - Session defaults

    fn session_exists(&self, session_id: &str) -> bool {
        self.bridge.list_sessions().iter().any(|s| s.session_id == session_id)
    }

    fn session_default_json(&self, session_id: &str) -> Value {
        let mut out = json!({ "session_id": session_id });
        if let Some(route) = self.topics.read().session_default_route(session_id) {
            out["chat_id"] = json!(route.chat_id);
            out["chat_name"] = json!(route.chat_name);
            if let Some(mode) = &route.chat_mode {
                out["chat_mode"] = json!(mode);
            }
        }
        out
    }

    /// `setSessionDefaultRoute`: the group new tabs of the session inherit. No request to
    /// Feishu: a group chat id, not a direct chat, not a group reserved for scheduled tasks.
    /// `record_recent`: the group was just chosen (false for a default a client hands back for
    /// a restored session).
    pub fn set_session_default_route(&self, session_id: &str, chat: &RouteChat, record_recent: bool) -> Result<Value, CliFailure> {
        if !self.session_exists(session_id) {
            return Err(not_found("No matching live session"));
        }
        let chat_id = self.check_route_chat_locally(&chat.chat_id, chat.chat_mode.as_deref())?;
        let mode = chat.chat_mode.clone().or_else(|| self.known_chat_mode(&chat_id));
        let mut topics = self.topics.write();
        topics.set_session_default_route(session_id, Some((&chat_id, &chat.chat_name, mode.as_deref())));
        if record_recent {
            topics.record_recent_route_chat(&chat_id, Utc::now());
        }
        drop(topics);
        Ok(self.session_default_json(session_id))
    }

    /// Clears the session's default group: its new tabs use the default target again.
    pub fn clear_session_default_route(&self, session_id: &str) -> Result<Value, CliFailure> {
        if !self.session_exists(session_id) {
            return Err(not_found("No matching live session"));
        }
        self.topics.write().set_session_default_route(session_id, None);
        Ok(self.session_default_json(session_id))
    }

    // MARK: - The groups to choose from

    /// `routableTopicChats`: the bot's group chats a tab can be routed to, each with whether it
    /// was chosen recently: no direct chats and no groups reserved for scheduled tasks; topic
    /// groups first, then recently chosen ones (newest first), then by name.
    pub fn routable_topic_chats(&self) -> Vec<Value> {
        let known = self.discovered_chats.read().clone();
        let mut seen = HashSet::new();
        let mut chats: Vec<(FeishuDiscoveredChat, Option<DateTime<Utc>>)> = Vec::new();
        for raw in known {
            let id = raw.chat_id.trim().to_string();
            if !ScheduleTarget::is_valid_group_chat_id(&id) || !seen.insert(id.clone()) {
                continue;
            }
            let mode = Some(raw.chat_mode.trim().to_string()).filter(|m| !m.is_empty()).or_else(|| self.known_chat_mode(&id));
            if mode.as_deref() == Some("p2p") || self.is_schedule_dedicated_group(&id) {
                continue;
            }
            chats.push((FeishuDiscoveredChat { chat_id: id, name: raw.name.clone(), chat_mode: mode.unwrap_or_default() }, None));
        }
        {
            let topics = self.topics.read();
            for (chat, recent) in &mut chats {
                *recent = topics.recent_route_date(&chat.chat_id);
            }
        }
        let label = |chat: &FeishuDiscoveredChat| if chat.name.is_empty() { chat.chat_id.to_lowercase() } else { chat.name.to_lowercase() };
        chats.sort_by(|(a, a_recent), (b, b_recent)| {
            let topic = |c: &FeishuDiscoveredChat| c.chat_mode == "topic";
            topic(b)
                .cmp(&topic(a))
                .then_with(|| b_recent.cmp(a_recent))
                .then_with(|| label(a).cmp(&label(b)))
                .then_with(|| a.chat_id.cmp(&b.chat_id))
        });
        chats
            .into_iter()
            .map(|(chat, recent)| {
                let mut row = json!({ "id": chat.chat_id, "name": chat.name, "recent": recent.is_some() });
                if !chat.chat_mode.is_empty() {
                    row["chat_mode"] = json!(chat.chat_mode);
                }
                row
            })
            .collect()
    }

    /// `refreshRoutableChats`: lists the bot's groups again and asks Feishu for the `chat_mode`
    /// of those whose mode is unknown (at most 20), so topic groups sort first and direct chats
    /// are left out. `{chats, error?}`.
    pub async fn refresh_routable_chats(&self) -> Value {
        if !self.has_credentials() {
            return json!({
                "chats": [],
                "error": l("Connect a Feishu bot above to configure session default groups and tab topic routing."),
            });
        }
        if self.routing.refreshing.swap(true, Ordering::SeqCst) {
            return json!({ "chats": self.routable_topic_chats() });
        }
        let outcome = self.refresh_chats_now().await;
        self.routing.refreshing.store(false, Ordering::SeqCst);
        let mut reply = json!({ "chats": self.routable_topic_chats() });
        if let Err(error) = outcome {
            reply["error"] = json!(error);
        }
        reply
    }

    async fn refresh_chats_now(&self) -> Result<(), String> {
        let cfg = self.get_config();
        let messenger = self.messenger();
        let mut chats = messenger.list_chats(&cfg, 50).await.map_err(|err| err.to_string())?;
        let mut lookups: Vec<usize> = Vec::new();
        for (index, chat) in chats.iter_mut().enumerate() {
            let mode = chat.chat_mode.trim().to_string();
            if !mode.is_empty() {
                self.remember_chat_mode(&chat.chat_id, Some(&mode));
            } else if let Some(known) = self.known_chat_mode(&chat.chat_id) {
                chat.chat_mode = known;
            } else if ScheduleTarget::is_valid_group_chat_id(&chat.chat_id)
                && !self.is_schedule_dedicated_group(&chat.chat_id)
                && lookups.len() < MAX_CHAT_MODE_LOOKUPS
            {
                lookups.push(index);
            }
        }
        let asked = futures_util::future::join_all(lookups.iter().map(|&index| messenger.fetch_chat_info(&cfg, &chats[index].chat_id))).await;
        let modes: Vec<(usize, String)> = lookups
            .iter()
            .zip(asked)
            .filter_map(|(&index, info)| Some((index, info.ok()?.chat_mode.filter(|m| !m.trim().is_empty())?)))
            .collect();
        for (index, mode) in modes {
            self.remember_chat_mode(&chats[index].chat_id, Some(&mode));
            chats[index].chat_mode = mode.trim().to_string();
        }
        // Another bot was connected meanwhile: these are not its groups.
        if self.get_config().app_id.trim() == cfg.app_id.trim() {
            self.set_discovered_chats(chats);
        }
        Ok(())
    }

    // MARK: - What a client shows

    /// `feishu.routes.get`: every open block's route with its state, the flat group bindings,
    /// the sessions' default groups and the groups to choose from.
    pub fn routes_snapshot(&self) -> Value {
        let cfg = self.get_config();
        let configured = self.has_credentials();
        let sessions = self.bridge.list_sessions();
        let block_sessions: HashMap<&str, &str> = sessions
            .iter()
            .flat_map(|s| s.windows.iter().flat_map(move |w| w.blocks.iter().map(move |b| (b.block_id.as_str(), s.session_id.as_str()))))
            .collect();
        let topics = self.topics.read();
        let routes: Vec<Value> = topics
            .pane_routes()
            .values()
            .filter_map(|route| {
                // A route whose block is gone is about to be dropped (`reconcile_pane_routes`).
                let session_id = block_sessions.get(route.block_id.as_str())?;
                let mut row = route_row(route, topics.binding(&route.block_id));
                row["session_id"] = json!(session_id);
                Some(row)
            })
            .collect();
        let flat: Vec<Value> = if BridgeSettings::from_config(&cfg).group_session_layout == super::settings::GroupLayout::Flat {
            topics
                .group_bindings()
                .values()
                .map(|g| json!({ "block_id": g.block_id, "chat_id": g.chat_id, "chat_name": g.chat_name }))
                .collect()
        } else {
            Vec::new()
        };
        let session_defaults: Vec<Value> = topics
            .session_default_routes()
            .iter()
            .filter(|(session_id, _)| sessions.iter().any(|s| &s.session_id == *session_id))
            .map(|(session_id, route)| {
                let mut row = json!({ "session_id": session_id, "chat_id": route.chat_id, "chat_name": route.chat_name });
                if let Some(mode) = &route.chat_mode {
                    row["chat_mode"] = json!(mode);
                }
                row
            })
            .collect();
        drop(topics);
        json!({
            "configured": configured,
            "editable": configured && cfg.enabled,
            "routes": routes,
            "flat": flat,
            "session_defaults": session_defaults,
            "chats": self.routable_topic_chats(),
        })
    }

    /// What the `feishu_routes` settings area watches: the routes with their states, the flat
    /// group bindings and the session defaults, as stored (nothing is asked of the terminals).
    pub fn routes_fingerprint_source(&self) -> Value {
        let flat_layout = BridgeSettings::from_config(&self.get_config()).group_session_layout == super::settings::GroupLayout::Flat;
        let topics = self.topics.read();
        let routes: Vec<Value> = topics.pane_routes().values().map(|route| route_row(route, topics.binding(&route.block_id))).collect();
        let flat: Vec<(&str, &str, &str)> = topics
            .group_bindings()
            .values()
            .filter(|_| flat_layout)
            .map(|g| (g.block_id.as_str(), g.chat_id.as_str(), g.chat_name.as_str()))
            .collect();
        json!({ "routes": routes, "flat": flat, "session_defaults": topics.session_default_routes() })
    }

    // MARK: - Closed tabs

    /// `reconcilePaneRoutes`: drops the routes of blocks that have closed and the defaults of
    /// sessions that are gone. A route never outlives its tab, so nothing is posted.
    pub(crate) fn reconcile_pane_routes(&self) {
        {
            let topics = self.topics.read();
            if topics.pane_routes().is_empty() && topics.session_default_routes().is_empty() {
                return;
            }
        }
        let sessions = self.bridge.list_sessions();
        let live_blocks: HashSet<String> = sessions.iter().flat_map(|s| s.windows.iter().flat_map(|w| w.blocks.iter().map(|b| b.block_id.clone()))).collect();
        // Before any block exists the terminals may simply not be restored yet.
        if live_blocks.is_empty() {
            return;
        }
        let live_sessions: HashSet<String> = sessions.iter().map(|s| s.session_id.clone()).collect();
        let (routes, defaults) = {
            let mut topics = self.topics.write();
            (topics.prune_pane_routes(&live_blocks), topics.prune_session_default_routes(&live_sessions))
        };
        for route in routes {
            info!(block = %route.block_id, chat = %route.chat_id, "dropped the Feishu route of a closed block");
        }
        for session in defaults {
            info!(session = %session, "dropped the default Feishu group of a closed session");
        }
    }

    // MARK: - RPCs

    /// The routing RPCs that need no request to Feishu, answered at once; `None` for the ones
    /// that wait on Feishu (`waits_on_feishu`) and for methods that are not routing's.
    pub fn handle_routes_rpc_now(&self, method: &str, params: &Value) -> Option<Result<Value, CliFailure>> {
        let block = || required(params, "block_id").map(normalize_block_id);
        let session = || required(params, "session_id").map(normalize_session_id);
        Some(match method {
            "feishu.route.clear" => block().and_then(|block_id| self.clear_block_route(&block_id)),
            "feishu.route.status" => block().and_then(|block_id| {
                if self.bridge.get_block(&block_id).is_none() {
                    return Err(not_found("The terminal is no longer available"));
                }
                Ok(self.route_status(&block_id))
            }),
            "feishu.session_route.set" => session().and_then(|session_id| {
                let chat = RouteChat::from_json(params).ok_or_else(|| bad_request("chat_id required"))?;
                self.set_session_default_route(&session_id, &chat, true)
            }),
            "feishu.session_route.clear" => session().and_then(|session_id| self.clear_session_default_route(&session_id)),
            "feishu.routes.get" => Ok(self.routes_snapshot()),
            _ => return None,
        })
    }

    /// Every routing RPC: `feishu.route.check {chat_id}`, `feishu.route.set {block_id, chat_id}`,
    /// `feishu.route.clear|status {block_id}`, `feishu.session_route.set {session_id, chat_id,
    /// chat_name?, chat_mode?}`, `feishu.session_route.clear {session_id}`, `feishu.routes.get`
    /// and `feishu.routes.refresh_chats`.
    pub async fn handle_routes_rpc(self: &Arc<Self>, method: &str, params: &Value) -> Result<Value, CliFailure> {
        if let Some(answer) = self.handle_routes_rpc_now(method, params) {
            return answer;
        }
        match method {
            "feishu.route.check" => {
                let chat = self.validate_route_chat(required(params, "chat_id")?).await?;
                let mut out = json!({ "chat_id": chat.chat_id, "chat_name": chat.name });
                if let Some(mode) = chat.chat_mode {
                    out["chat_mode"] = json!(mode);
                }
                Ok(out)
            }
            "feishu.route.set" => {
                let block_id = normalize_block_id(required(params, "block_id")?);
                let chat = self.validate_route_chat(required(params, "chat_id")?).await?;
                self.route_block(&block_id, &chat).await
            }
            "feishu.routes.refresh_chats" => Ok(self.refresh_routable_chats().await),
            other => {
                warn!(method = other, "unknown Feishu routing method");
                Err(bad_request(format!("method_not_found: {other}")))
            }
        }
    }
}

/// One route as `feishu.routes.get` lists it (without its session).
fn route_row(route: &PaneRoute, binding: Option<&super::topics::TopicBinding>) -> Value {
    let mut row = json!({
        "block_id": route.block_id,
        "chat_id": route.chat_id,
        "chat_name": route.chat_name,
        "routed_at": iso8601(&route.routed_at),
    });
    if let Some(mode) = &route.chat_mode {
        row["chat_mode"] = json!(mode);
    }
    match binding.filter(|b| binding_streams_into(Some(b), &route.chat_id, SessionLayout::Topic)) {
        Some(b) => {
            row["state"] = json!("bound");
            row["root_message_id"] = json!(b.root_message_id);
        }
        None => row["state"] = json!("pending"),
    }
    row
}

/// A session id as a client may give it (`session:…` or the bare id), as the server writes it.
fn normalize_session_id(raw: &str) -> String {
    let bare = raw.strip_prefix("session:").unwrap_or(raw);
    match uuid::Uuid::parse_str(bare) {
        Ok(id) => format!("session:{}", id.to_string().to_uppercase()),
        Err(_) => format!("session:{bare}"),
    }
}

#[cfg(test)]
#[path = "routing_tests.rs"]
mod tests;
