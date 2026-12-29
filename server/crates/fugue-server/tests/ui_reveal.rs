//! `ui.reveal` (contract C4): Fugue Agents' "Show in Terminal" asks the clients with windows to
//! bring a terminal to the front. The server checks the block and broadcasts an event.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(
        state,
        RpcRequest {
            id: "t".into(),
            method: method.into(),
            params,
        },
    );
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(resp.error.unwrap_or_default())
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reveal_broadcasts_the_terminal_its_window_and_session() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-reveal-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let cwd = temp.to_string_lossy().to_string();
    let session = call(
        &state,
        "session.create",
        json!({ "label": "s", "cwd": cwd, "command": ["/bin/sh"] }),
    )
    .unwrap();
    let sid = session["session_id"].as_str().unwrap().to_string();
    let wid = session["windows"][0]["window_id"].as_str().unwrap().to_string();
    let bid = session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();

    let mut events = state.subscribe_events();
    let reply = call(&state, "ui.reveal", json!({ "block_id": bid, "client": "deck" })).unwrap();
    assert_eq!(reply["block_id"], json!(bid));
    assert_eq!(reply["window_id"], json!(wid));
    assert_eq!(reply["session_id"], json!(sid));

    let event = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let ev = events.recv().await.unwrap();
            if ev.event == "ui.reveal" {
                return ev;
            }
        }
    })
    .await
    .expect("ui.reveal event");
    assert_eq!(event.block_id.as_deref(), Some(bid.as_str()));
    assert_eq!(event.window_id.as_deref(), Some(wid.as_str()));
    assert_eq!(event.session_id.as_deref(), Some(sid.as_str()));
    assert_eq!(event.payload["block_id"], json!(bid));
    assert_eq!(event.payload["window_id"], json!(wid));
    assert_eq!(event.payload["session_id"], json!(sid));
    assert_eq!(event.payload["client"], json!("deck"));

    let version = call(&state, "server.version", json!({})).unwrap();
    let features: Vec<String> = serde_json::from_value(version["features"].clone()).unwrap();
    assert!(features.contains(&"ui_reveal.v1".to_string()), "{features:?}");

    let _ = call(&state, "session.destroy", json!({ "session_id": sid }));
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reveal_refuses_a_missing_or_unknown_block() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-reveal-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let mut events = state.subscribe_events();

    let missing = call(&state, "ui.reveal", json!({})).unwrap_err();
    assert!(missing.contains("block_id required"), "{missing}");
    let unknown = call(&state, "ui.reveal", json!({ "block_id": "block:nope" })).unwrap_err();
    assert!(unknown.contains("block not found"), "{unknown}");
    // Nothing was broadcast for either.
    let quiet = tokio::time::timeout(Duration::from_millis(200), async {
        loop {
            let ev = events.recv().await.unwrap();
            if ev.event == "ui.reveal" {
                return ev;
            }
        }
    })
    .await;
    assert!(quiet.is_err(), "no ui.reveal event for a refused request");
    let _ = std::fs::remove_dir_all(&temp);
}

async fn next_focus(events: &mut tokio::sync::broadcast::Receiver<fugue_protocol::ServerEvent>) -> fugue_protocol::ServerEvent {
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let ev = events.recv().await.unwrap();
            if ev.event == "ui.focus" {
                return ev;
            }
        }
    })
    .await
    .expect("ui.focus event")
}

/// `ui.focus` (ui_focus.v1): the quiet form, and what the `fugue` CLI's focus commands send
/// through the control socket so the Terminal's UI follows them.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn focus_requests_and_the_clis_focus_commands_broadcast_ui_focus() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-focus-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let cwd = temp.to_string_lossy().to_string();
    let session = call(&state, "session.create", json!({ "label": "s", "cwd": cwd, "command": ["/bin/sh"] })).unwrap();
    let sid = session["session_id"].as_str().unwrap().to_string();
    let wid = session["windows"][0]["window_id"].as_str().unwrap().to_string();
    let bid = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let mut events = state.subscribe_events();

    // The RPC, by block and by window.
    let reply = call(&state, "ui.focus", json!({ "block_id": bid })).unwrap();
    assert_eq!(reply, json!({ "block_id": bid, "window_id": wid, "session_id": sid }));
    let ev = next_focus(&mut events).await;
    assert_eq!((ev.block_id.as_deref(), ev.window_id.as_deref()), (Some(bid.as_str()), Some(wid.as_str())));
    call(&state, "ui.focus", json!({ "window_id": wid })).unwrap();
    let ev = next_focus(&mut events).await;
    assert_eq!((ev.block_id, ev.window_id.as_deref(), ev.session_id.as_deref()), (None, Some(wid.as_str()), Some(sid.as_str())));
    assert!(call(&state, "ui.focus", json!({ "block_id": "block:nope" })).is_err());

    // The CLI over the control socket: `focus`, `block focus` (session.focus_block),
    // `window focus` (session.focus_window).
    fugue_server::legacy_control::run_request(&state, json!({ "op": "focus", "block": bid })).unwrap();
    assert_eq!(next_focus(&mut events).await.block_id.as_deref(), Some(bid.as_str()));
    fugue_server::legacy_control::run_request(&state, json!({ "op": "call", "method": "session.focus_block", "args": { "block_id": bid } })).unwrap();
    assert_eq!(next_focus(&mut events).await.block_id.as_deref(), Some(bid.as_str()));
    fugue_server::legacy_control::run_request(&state, json!({ "op": "call", "method": "session.focus_window", "args": { "window_id": wid } })).unwrap();
    let ev = next_focus(&mut events).await;
    assert_eq!((ev.block_id, ev.window_id.as_deref()), (None, Some(wid.as_str())));

    let version = call(&state, "server.version", json!({})).unwrap();
    let features: Vec<String> = serde_json::from_value(version["features"].clone()).unwrap();
    assert!(features.contains(&"ui_focus.v1".to_string()), "{features:?}");

    let _ = call(&state, "session.destroy", json!({ "session_id": sid }));
    let _ = std::fs::remove_dir_all(&temp);
}
