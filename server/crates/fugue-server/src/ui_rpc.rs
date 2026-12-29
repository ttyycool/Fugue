//! Requests one client makes of the others' user interface (contract C4). The server keeps no UI
//! state of its own: it checks the target and broadcasts an event, which a client with windows
//! (the Fugue Terminal app on a Mac) acts on. Nothing here depends on the platform.
//!
//! | Method | Params | Result | Event |
//! |---|---|---|---|
//! | `ui.reveal` | `{block_id, client?}` | `{block_id, window_id, session_id}` | `ui.reveal` with the same ids (and `client`) as payload |
//!
//! | `ui.focus` | `{block_id}` or `{window_id}` | `{block_id?, window_id, session_id}` | `ui.focus` with the same ids as payload |
//!
//! Fugue Agents' "Show in Terminal" sends `ui.reveal`; a running Terminal app brings the window,
//! tab and pane of that terminal to the front. With no such client the event reaches nobody and
//! the call still succeeds: telling the user that no Terminal app runs is the caller's job.
//!
//! `ui.focus` (feature `ui_focus.v1`) is the quiet form: the clients that show the terminal or
//! tab select it, without raising any window or app. The server also sends it when the `fugue`
//! CLI focuses something over the control socket (`focus`, `window focus`, `block focus`), so the
//! command moves the Terminal's UI as it did when the Terminal app served the CLI itself.

use crate::state::ServerState;
use serde_json::{json, Value};
use std::sync::Arc;

/// Advertised in `server.version` / `server.info` `features`.
pub const UI_REVEAL_FEATURE: &str = "ui_reveal.v1";
/// Advertised with `ui.focus` and the CLI's focus commands announcing it.
pub const UI_FOCUS_FEATURE: &str = "ui_focus.v1";

pub fn handles(method: &str) -> bool {
    method == "ui.reveal" || method == "ui.focus"
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    match method {
        "ui.reveal" => reveal(state, params),
        "ui.focus" => {
            let text = |k: &str| params.get(k).and_then(Value::as_str).filter(|s| !s.trim().is_empty());
            announce_focus(state, text("block_id"), text("window_id"))
                .ok_or_else(|| anyhow::anyhow!("block_id or window_id of a live terminal or tab required"))
        }
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

fn reveal(state: &Arc<ServerState>, params: &Value) -> anyhow::Result<Value> {
    let bid = params
        .get("block_id")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
    let block = state
        .get_block(bid)
        .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
    let snap = block.snapshot();
    let mut payload = json!({
        "block_id": snap.block_id,
        "window_id": snap.window_id,
        "session_id": snap.session_id,
    });
    if let Some(client) = params.get("client").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        payload["client"] = json!(client);
    }
    state.emit_event(
        "ui.reveal",
        Some(snap.session_id.clone()),
        Some(snap.window_id.clone()),
        Some(snap.block_id.clone()),
        payload,
    );
    Ok(json!({
        "block_id": snap.block_id,
        "window_id": snap.window_id,
        "session_id": snap.session_id,
    }))
}

/// Sends `ui.focus` for a block (its window and session), else a window (its session). None when
/// neither is live.
pub fn announce_focus(state: &Arc<ServerState>, block_id: Option<&str>, window_id: Option<&str>) -> Option<Value> {
    let payload = if let Some(block) = block_id.and_then(|b| state.get_block(b)) {
        let snap = block.snapshot();
        json!({ "block_id": snap.block_id, "window_id": snap.window_id, "session_id": snap.session_id })
    } else {
        let wid = crate::state::normalize_id(window_id?, "window");
        let session = state.snapshot().sessions.into_iter().find(|s| s.windows.iter().any(|w| w.window_id == wid))?;
        json!({ "window_id": wid, "session_id": session.session_id })
    };
    let text = |k: &str| payload.get(k).and_then(Value::as_str).map(String::from);
    state.emit_event("ui.focus", text("session_id"), text("window_id"), text("block_id"), payload.clone());
    Some(payload)
}
