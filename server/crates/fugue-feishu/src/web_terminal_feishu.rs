//! The Feishu items of the Web Shell's menus, as the Mac app has them (owner pages of the
//! permanent Web Shell only): the tab menu's "Bind to Feishu Group" ▸ New Group / the bot's group
//! chats and "Unbind from Feishu Group" (`WorkspaceContextMenu.addFeishuGroupBindingItems`), and
//! the pane header's "Bind & Stream to Feishu" / "Sync Card to Feishu" and "Unbind from Feishu"
//! (`PaneCard.headerMenu`). This server runs the Feishu bridge, so each item does here what the
//! app's does through it: `feishu.groups.*` for the groups, the server's own streaming for a
//! pane's topic.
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
use crate::bridge::settings::{BridgeSettings, GroupLayout};
use crate::FeishuService;
use axum::http::StatusCode;
use fugue_protocol::SessionSnapshot;
use serde_json::{json, Value};
use std::sync::Arc;

/// Whether a nav request is one of these.
pub(super) fn handles(request: &Value) -> bool {
    request.get("action").and_then(Value::as_str).is_some_and(|a| a.starts_with("feishu"))
}

/// The bridge's state as the menus need it, or nothing when the bridge is off or unconfigured.
pub(super) fn tree_info(state: &WebTerminalState, sessions: &[SessionSnapshot]) -> Option<Value> {
    let service = state.feishu_service()?;
    let cfg = service.get_config();
    let configured = !cfg.app_id.trim().is_empty() && !cfg.app_secret.trim().is_empty() && !cfg.receive_id.trim().is_empty();
    if !cfg.enabled || !configured {
        return None;
    }
    let settings = BridgeSettings::from_config(&cfg);
    let groups = settings.allow_inbound_control && settings.group_session_layout == GroupLayout::Flat;
    let blocks: Vec<&str> = sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .flat_map(|w| w.blocks.iter())
        .map(|b| b.block_id.as_str())
        .collect();
    let topics = service.topics.read();
    let mut bindings = serde_json::Map::new();
    let mut bound = Vec::new();
    for block in &blocks {
        if let Some(group) = topics.group_binding_for_block(block) {
            let name = if group.chat_name.trim().is_empty() { group.chat_id.clone() } else { group.chat_name.clone() };
            bindings.insert(page_id(block), json!({ "chat": group.chat_id, "name": name }));
        }
        if topics.binding(block).is_some() {
            bound.push(json!(page_id(block)));
        }
    }
    drop(topics);
    let chats: Vec<Value> = service
        .discovered_chats
        .read()
        .iter()
        .filter(|c| !c.chat_id.trim().is_empty())
        .map(|c| json!({ "id": c.chat_id, "name": c.name }))
        .collect();
    Some(json!({ "groups": groups, "stream": true, "chats": chats, "groupBindings": bindings, "topics": bound }))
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
    let Some(service) = state.feishu_service() else {
        return NavOutcome::failure("gone", StatusCode::NOT_FOUND);
    };
    let field = |k: &str| request.get(k).and_then(Value::as_str).unwrap_or("").trim().to_string();
    // A pane the page names, as this server's block id.
    let block = |page: &str| -> Option<fugue_protocol::BlockSnapshot> {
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
    let action = field("action");
    match action.as_str() {
        "feishuChats" => {
            let cfg = service.get_config();
            match service.messenger().list_chats(&cfg, 50).await {
                Ok(chats) => {
                    service.set_discovered_chats(chats);
                    NavOutcome::ok()
                }
                Err(error) => refused(error.to_string()),
            }
        }
        "feishuBindGroup" | "feishuNewGroup" => {
            let Some(target) = block(&field("pane")) else { return NavOutcome::failure("gone", StatusCode::NOT_FOUND) };
            let result = if action == "feishuNewGroup" {
                service.handle_groups_rpc("feishu.groups.create_and_bind", &json!({ "block_id": target.block_id })).await
            } else {
                let params = json!({ "chat_id": field("chat"), "chat_name": field("name"), "block_id": target.block_id });
                service.handle_groups_rpc("feishu.groups.bind", &params).await
            };
            match result {
                Ok(_) => NavOutcome::ok(),
                Err(error) => refused(error.to_string()),
            }
        }
        "feishuUnbindGroup" => match service.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": field("chat") })).await {
            Ok(_) => NavOutcome::ok(),
            Err(error) => refused(error.to_string()),
        },
        "feishuSync" => {
            let Some(target) = block(&field("pane")) else { return NavOutcome::failure("gone", StatusCode::NOT_FOUND) };
            // As the app's: only a coding agent's pane streams.
            if !crate::bridge::sync::block_runs_agent(&target) {
                return refused(fugue_conversations::i18n::l("Only coding agent panes are synced to Feishu."));
            }
            sync_now(&service, &target.block_id).await
        }
        "feishuUnbind" => {
            let Some(target) = block(&field("pane")) else { return NavOutcome::failure("gone", StatusCode::NOT_FOUND) };
            if service.topics.read().binding(&target.block_id).is_none() {
                return NavOutcome::ok();
            }
            service.finalize_exited_topic(&target.block_id, Some(target.clone()), true, "unbound from the Web Shell").await;
            NavOutcome::ok()
        }
        _ => NavOutcome::failure("action", StatusCode::BAD_REQUEST),
    }
}

/// `syncSpecificPane`: a forced pass that opens the topic when the pane has none.
async fn sync_now(service: &Arc<FeishuService>, block_id: &str) -> NavOutcome {
    let Some(ctx) = service.block_context(block_id) else { return NavOutcome::failure("gone", StatusCode::NOT_FOUND) };
    let result = service.sync_block(&ctx, true, true).await;
    service.save_topics();
    match result {
        Ok(Some(_)) => NavOutcome::ok(),
        Ok(None) => refused(fugue_conversations::i18n::l("Could not bind this pane to a Feishu topic.")),
        Err(error) => refused(error.to_string()),
    }
}
