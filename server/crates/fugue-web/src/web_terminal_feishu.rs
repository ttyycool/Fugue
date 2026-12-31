//! The Feishu items of the Web Shell's menus, as the Mac app has them (owner pages of the
//! permanent Web Shell only): the tab menu's "Bind to Feishu Group" ▸ New Group / the bot's group
//! chats and "Unbind from Feishu Group" (`WorkspaceContextMenu.addFeishuGroupBindingItems`), and
//! the pane header's "Bind & Stream to Feishu" / "Sync Card to Feishu" and "Unbind from Feishu"
//! (`PaneCard.headerMenu`). This server runs the Feishu bridge, so each item does here what the
//! app's does through it ([`FeishuItems`], which `fugue-feishu` implements).
//!
//! The tree's `feishu` (owner pages, only when the bridge is on and configured):
//! `{groups, stream, chats: [{id, name}], groupBindings: {<pane>: {chat, name}}, topics: [<pane>]}`
//! — `groups` as the app's `offersGroupBinding` (inbound control on, flat group chats), `stream`
//! as the pane menu's condition (on and configured).
//!
//! Nav actions (owner pages; others get 403 `forbidden`):
//! - `feishuChats`: refreshes the bot's group chats (the app does so as the menu opens)
//! - `feishuBindGroup {pane, chat, name?}`, `feishuNewGroup {pane}`, `feishuUnbindGroup {chat}`
//! - `feishuSync {pane}`: streams the pane's agent into its topic, opening one (Bind & Stream)
//! - `feishuUnbind {pane}`: ends the pane's topic and marks its cards, as the app's Unbind
//!
//! A refusal answers `{ok: false, error: "feishu", key: <the bridge's message>}`.

use super::{page_id, same_page_id, NavOutcome, WebTerminalState};
use axum::http::StatusCode;
use fugue_protocol::{BlockSnapshot, SessionSnapshot};
use futures_util::future::BoxFuture;
use serde_json::{json, Value};
use std::sync::Arc;

/// What the pages' Feishu items show and do, by the Feishu bot of this server.
pub trait FeishuItems: Send + Sync {
    /// What the menus show for these terminals; None while the bot is off or not configured.
    fn menu(&self, block_ids: &[&str]) -> Option<FeishuMenu>;
    fn act(self: Arc<Self>, action: FeishuAction) -> BoxFuture<'static, Result<(), FeishuRefusal>>;
}

#[derive(Debug, Clone, Default)]
pub struct FeishuMenu {
    /// Whether a tab may be bound to a group (`offersGroupBinding`).
    pub groups: bool,
    /// The group chats the bot is in: id and name.
    pub chats: Vec<(String, String)>,
    /// The terminals bound to a group, with it.
    pub group_bindings: Vec<FeishuGroupBinding>,
    /// The terminals with a topic of their own.
    pub topics: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct FeishuGroupBinding {
    pub block_id: String,
    pub chat_id: String,
    pub chat_name: String,
}

/// An item chosen on a page, its pane one of this server's terminals.
#[derive(Debug, Clone)]
pub enum FeishuAction {
    /// Reads the bot's group chats again.
    RefreshChats,
    BindGroup { block_id: String, chat_id: String, chat_name: String },
    NewGroup { block_id: String },
    UnbindGroup { chat_id: String },
    /// Streams the pane's agent into its topic, opening one.
    Sync { block: BlockSnapshot },
    /// Ends the pane's topic; nothing to do for a pane without one.
    Unbind { block: BlockSnapshot },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FeishuRefusal {
    /// The terminal is gone.
    Gone,
    /// The bot's own words, for the user.
    Refused(String),
}

/// Whether a nav request is one of these.
pub(super) fn handles(request: &Value) -> bool {
    request.get("action").and_then(Value::as_str).is_some_and(|a| a.starts_with("feishu"))
}

/// The bridge's state as the menus need it, or nothing when the bridge is off or unconfigured.
pub(super) fn tree_info(state: &WebTerminalState, sessions: &[SessionSnapshot]) -> Option<Value> {
    let blocks: Vec<&str> = sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .flat_map(|w| w.blocks.iter())
        .map(|b| b.block_id.as_str())
        .collect();
    let menu = state.feishu()?.menu(&blocks)?;
    let bindings: serde_json::Map<String, Value> = menu
        .group_bindings
        .iter()
        .map(|b| (page_id(&b.block_id), json!({ "chat": b.chat_id, "name": b.chat_name })))
        .collect();
    let topics: Vec<Value> = menu.topics.iter().map(|b| json!(page_id(b))).collect();
    let chats: Vec<Value> = menu.chats.iter().map(|(id, name)| json!({ "id": id, "name": name })).collect();
    Some(json!({ "groups": menu.groups, "stream": true, "chats": chats, "groupBindings": bindings, "topics": topics }))
}

fn refused(message: String) -> NavOutcome {
    let mut outcome = NavOutcome::failure("feishu", StatusCode::CONFLICT);
    outcome.key = Some(message);
    outcome
}

/// One of the actions above, for an owner page (`owner`).
pub(super) async fn perform(state: &WebTerminalState, owner: bool, request: &Value) -> NavOutcome {
    if !owner {
        return NavOutcome::failure("forbidden", StatusCode::FORBIDDEN);
    }
    let gone = || NavOutcome::failure("gone", StatusCode::NOT_FOUND);
    let Some(items) = state.feishu() else { return gone() };
    let field = |k: &str| request.get(k).and_then(Value::as_str).unwrap_or("").trim().to_string();
    // A pane the page names, as this server's block id.
    let block = |page: &str| -> Option<BlockSnapshot> {
        if page.is_empty() {
            return None;
        }
        state
            .bridge
            .list_sessions()
            .into_iter()
            .flat_map(|s| s.windows.into_iter())
            .flat_map(|w| w.blocks.into_iter())
            .find(|b| same_page_id(&b.block_id, page) && !super::remote::is_remote_id(&b.block_id))
    };
    let action = match field("action").as_str() {
        "feishuChats" => FeishuAction::RefreshChats,
        name @ ("feishuBindGroup" | "feishuNewGroup" | "feishuSync" | "feishuUnbind") => {
            let Some(block) = block(&field("pane")) else { return gone() };
            match name {
                "feishuBindGroup" => FeishuAction::BindGroup { block_id: block.block_id, chat_id: field("chat"), chat_name: field("name") },
                "feishuNewGroup" => FeishuAction::NewGroup { block_id: block.block_id },
                "feishuSync" => FeishuAction::Sync { block },
                _ => FeishuAction::Unbind { block },
            }
        }
        "feishuUnbindGroup" => FeishuAction::UnbindGroup { chat_id: field("chat") },
        _ => return NavOutcome::failure("action", StatusCode::BAD_REQUEST),
    };
    match items.act(action).await {
        Ok(()) => NavOutcome::ok(),
        Err(FeishuRefusal::Gone) => gone(),
        Err(FeishuRefusal::Refused(message)) => refused(message),
    }
}
