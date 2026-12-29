//! Feishu topic routing as the server's clients reach it (`feishu_routes.v1`,
//! `fugue_feishu::bridge::routing`): the `feishu.route.*`, `feishu.session_route.*` and
//! `feishu.routes.*` RPCs, the route a tab gets when it opens (its session's default group,
//! `feishu_route` on `window.new` and `session.create`), and the control socket's `new` request
//! with a Feishu group (`fugue window new --feishu-chat`).
//!
//! `feishu.route.check`, `feishu.route.set` and `feishu.routes.refresh_chats` ask Feishu, and so
//! does a `new` with `feishu_chat_id`: they run on the async path, as `feishu.cli` does. A
//! refusal is answered the way `feishu.cli` answers one: `{"failure": {message, code, details}}`.

use std::sync::Arc;

use fugue_feishu::bridge::proactive::CliFailure;
use fugue_feishu::bridge::routing::{self, RouteChat};
use fugue_protocol::BlockSnapshot;
use serde_json::{json, Value};
use tracing::warn;

use crate::state::ServerState;

/// `args` keys of the control socket's `new` request (`LocalControlRequest`).
const NEW_FEISHU_CHAT_ARGUMENT: &str = "feishu_chat_id";
const NEW_NO_FEISHU_ROUTE_ARGUMENT: &str = "no_feishu_route";

pub fn handles(method: &str) -> bool {
    routing::handles(method)
}

/// Whether `method` must run on the async path (it waits on Feishu).
pub fn waits_on_feishu(method: &str) -> bool {
    routing::waits_on_feishu(method)
}

fn answer(result: Result<Value, CliFailure>) -> Value {
    match result {
        Ok(value) => value,
        Err(failure) => failure.rpc_value(),
    }
}

/// A routing RPC on the async path.
pub async fn rpc(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    let feishu = Arc::clone(state.feishu());
    Ok(answer(feishu.handle_routes_rpc(method, params).await))
}

/// A routing RPC where nothing can wait (`rpc::dispatch`: the `control` method, the control
/// socket's `call`): the ones that ask Feishu are refused.
pub fn dispatch_now(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    match state.feishu().handle_routes_rpc_now(method, params) {
        Some(result) => Ok(answer(result)),
        None if waits_on_feishu(method) => Err(anyhow::anyhow!("{method} is only available on a live connection")),
        None => Err(anyhow::anyhow!("method_not_found: {method}")),
    }
}

/// The route a tab gets as it opens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NewTabRoute {
    /// The default group of its session, if it has one (`FeishuNewTabRouteBehavior.inheritGroupDefault`).
    Inherit,
    /// None (`--no-feishu-route`, tabs the bridge opens itself).
    None,
    /// This group, handed back by a client that restores the tab.
    Chat(RouteChat),
}

impl NewTabRoute {
    /// `feishu_route` of `window.new` / `session.create` / `agent.launch`: absent inherits,
    /// `"none"` opts out, `{chat_id, chat_name?, chat_mode?}` routes the tab to that group.
    pub fn from_params(params: &Value) -> anyhow::Result<Self> {
        match params.get("feishu_route") {
            None | Some(Value::Null) => Ok(Self::Inherit),
            Some(Value::String(word)) if word == "none" => Ok(Self::None),
            // A group without an id fails the checks later: the tab opens unrouted.
            Some(value @ Value::Object(_)) => Ok(Self::Chat(RouteChat::from_json(value).unwrap_or(RouteChat {
                chat_id: String::new(),
                chat_name: String::new(),
                chat_mode: None,
            }))),
            Some(_) => Err(anyhow::anyhow!("feishu_route must be \"none\" or {{chat_id, chat_name?, chat_mode?}}")),
        }
    }
}

/// Gives the tab just opened its route. `restored`: a client reopens the tab from its own
/// snapshot, so a group it inherits is not noted as recently chosen. A group handed back that
/// fails the checks leaves the tab unrouted: restoring a tab must not fail on its route.
pub fn apply_to_new_tab(state: &ServerState, block: &BlockSnapshot, route: &NewTabRoute, restored: bool) {
    match route {
        NewTabRoute::None => {}
        NewTabRoute::Inherit => {
            state.feishu().apply_inherited_default_route(&block.session_id, &block.block_id, !restored);
        }
        NewTabRoute::Chat(chat) => {
            if let Err(failure) = state.feishu().restore_block_route(&block.block_id, chat) {
                warn!(block = %block.block_id, chat = %chat.chat_id, reason = %failure.message, "a new tab's Feishu route was refused; the tab opens unrouted");
            }
        }
    }
}

/// `feishu_default_route` of `session.create`: the new session's default group, handed back by
/// a client that restores the session. Refused quietly (the session keeps no default); true
/// when it was set.
pub fn apply_default_to_new_session(state: &ServerState, session_id: &str, params: &Value) -> bool {
    let Some(value) = params.get("feishu_default_route").filter(|v| !v.is_null()) else { return false };
    let result = match RouteChat::from_json(value) {
        Some(chat) => state.feishu().set_session_default_route(session_id, &chat, false).map(|_| ()),
        None => Err(CliFailure::new("feishu_default_route needs a chat_id", "bad_request")),
    };
    match result {
        Ok(()) => true,
        Err(failure) => {
            warn!(session = %session_id, reason = %failure.message, "a new session's default Feishu group was refused; the session has none");
            false
        }
    }
}

/// What the control socket's `new` asks about the tab's Feishu route (`args`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NewRequestRoute {
    Inherit,
    None,
    /// `feishu_chat_id`: the group is checked with Feishu before the tab opens.
    Chat(String),
}

impl NewRequestRoute {
    /// Reads a `new` request's `args` as `LocalControlRequest.validatedOperation` does: only
    /// `feishu_chat_id` (a non-empty string) or `no_feishu_route` (a boolean), not both.
    pub fn from_args(args: Option<&Value>) -> anyhow::Result<Self> {
        let Some(args) = args.filter(|a| !a.is_null()) else { return Ok(Self::Inherit) };
        let allowed = [NEW_FEISHU_CHAT_ARGUMENT, NEW_NO_FEISHU_ROUTE_ARGUMENT];
        let map = args.as_object().filter(|m| !m.is_empty() && m.keys().all(|k| allowed.contains(&k.as_str())));
        let Some(map) = map else {
            anyhow::bail!("new accepts only {NEW_FEISHU_CHAT_ARGUMENT} or {NEW_NO_FEISHU_ROUTE_ARGUMENT}");
        };
        let chat = match map.get(NEW_FEISHU_CHAT_ARGUMENT) {
            None => None,
            Some(raw) => match raw.as_str().map(str::trim).filter(|c| !c.is_empty()) {
                Some(chat) => Some(chat.to_string()),
                None => anyhow::bail!("new accepts only a non-empty {NEW_FEISHU_CHAT_ARGUMENT} argument"),
            },
        };
        let no_route = match map.get(NEW_NO_FEISHU_ROUTE_ARGUMENT) {
            None => false,
            Some(raw) => raw.as_bool().ok_or_else(|| anyhow::anyhow!("{NEW_NO_FEISHU_ROUTE_ARGUMENT} must be a boolean"))?,
        };
        match (chat, no_route) {
            (Some(_), true) => anyhow::bail!("Choose either --feishu-chat or --no-feishu-route"),
            (Some(chat), false) => Ok(Self::Chat(chat)),
            (None, true) => Ok(Self::None),
            (None, false) => Ok(Self::Inherit),
        }
    }
}

/// A `new` request's tab, already open, as its reply: the block, with `feishu` when the tab
/// inherited its session's default group.
pub fn opened_reply(state: &ServerState, block: &BlockSnapshot, route: &NewRequestRoute) -> anyhow::Result<Value> {
    let mut reply = serde_json::to_value(block)?;
    if *route == NewRequestRoute::Inherit {
        apply_to_new_tab(state, block, &NewTabRoute::Inherit, false);
        if let Some(status) = state.feishu().route_status_if_routed(&block.block_id) {
            reply["feishu"] = status;
        }
    }
    Ok(reply)
}

/// `handleRoutedNewAsync`: a `new` with a Feishu group. The group is checked before the tab
/// opens, so a group Fugue cannot see leaves no tab behind; then the new tab's topics are
/// routed there (the topic itself opens once an agent runs in the tab). `open` opens the tab
/// without a route. A tab that cannot be routed is closed again: unrouted, it would open its
/// topic in the default target instead.
pub async fn routed_new(
    state: &Arc<ServerState>,
    chat_id: &str,
    open: impl FnOnce() -> anyhow::Result<BlockSnapshot>,
) -> Result<Value, CliFailure> {
    let feishu = Arc::clone(state.feishu());
    let chat = feishu.validate_route_chat(chat_id).await?;
    let block = open().map_err(|err| CliFailure::new(err.to_string(), "internal_error"))?;
    let mut reply = serde_json::to_value(&block).map_err(|err| CliFailure::new(err.to_string(), "internal_error"))?;
    match feishu.route_block(&block.block_id, &chat).await {
        Ok(status) => {
            reply["feishu"] = status;
            Ok(reply)
        }
        Err(failure) => {
            let _ = state.close_block(&block.block_id);
            Err(CliFailure::new(
                format!("Could not route the new tab to {}, so it was closed: {}", chat.chat_id, failure.message),
                failure.code,
            ))
        }
    }
}

/// The fingerprint source of the `feishu_routes` settings area.
pub fn fingerprint_source(state: &ServerState) -> Value {
    json!(state.feishu().routes_fingerprint_source())
}

#[cfg(test)]
#[path = "feishu_routes_tests.rs"]
mod tests;
