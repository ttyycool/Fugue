//! A session the server removes because its last tab or terminal closed is announced with
//! `session.closed`, as `session.destroy` announces it: clients that list sessions (the Terminal
//! app's sidebar, Fugue Agents) drop it without taking the whole state again.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(
        state,
        RpcRequest {
            id: "t".into(),
            method: method.into(),
            params,
        },
    );
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn closing_a_sessions_last_tab_or_terminal_announces_the_session_closed() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-send-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let mut events = state.subscribe_events();
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);
    let mut heard = || -> Vec<(String, Option<String>)> {
        // Terminals' own metadata changes come at their own pace; only what changes the list.
        std::iter::from_fn(|| events.try_recv().ok())
            .filter(|e| e.event.ends_with(".closed") || e.event.starts_with("session."))
            .map(|e| (e.event, e.session_id))
            .collect()
    };

    // Two tabs: closing one leaves the session.
    let a = rpc(
        &state,
        "session.create",
        json!({ "cwd": cwd, "command": shell }),
    );
    let a_id = a["session_id"].as_str().unwrap().to_string();
    let a_w1 = a["windows"][0]["window_id"].as_str().unwrap().to_string();
    let a_b2 = rpc(
        &state,
        "window.new",
        json!({ "session_id": a_id, "cwd": cwd, "command": shell }),
    );
    heard();
    rpc(&state, "window.close", json!({ "window_id": a_w1 }));
    assert_eq!(
        heard(),
        vec![("window.closed".to_string(), Some(a_id.clone()))]
    );

    // Its last tab: the session ends.
    rpc(
        &state,
        "window.close",
        json!({ "window_id": a_b2["window_id"] }),
    );
    assert_eq!(
        heard(),
        vec![
            ("window.closed".to_string(), Some(a_id.clone())),
            ("session.closed".to_string(), Some(a_id.clone())),
        ]
    );

    // Its last terminal: the session ends.
    let b = rpc(
        &state,
        "session.create",
        json!({ "cwd": cwd, "command": shell }),
    );
    let b_id = b["session_id"].as_str().unwrap().to_string();
    let b_block = b["windows"][0]["focused_block_id"]
        .as_str()
        .unwrap()
        .to_string();
    heard();
    rpc(&state, "block.close", json!({ "block_id": b_block }));
    assert_eq!(
        heard(),
        vec![
            ("block.closed".to_string(), Some(b_id.clone())),
            ("session.closed".to_string(), Some(b_id.clone())),
        ]
    );
    let listed = rpc(&state, "session.list", json!({}));
    assert_eq!(listed["sessions"].as_array().unwrap().len(), 0);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
