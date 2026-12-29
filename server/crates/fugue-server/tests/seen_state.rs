//! "Seen" is the server's: a reply any client has shown clears the unseen dot on every client.
#![cfg(unix)]

use fugue_protocol::{RpcRequest, ServerEvent};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast;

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

/// The next `block.meta_changed` for `block_id` whose `agent` record satisfies `pred`.
async fn meta_event(
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
    pred: impl Fn(&Value) -> bool,
) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let ev = tokio::time::timeout(remaining, events.recv())
            .await
            .expect("timed out waiting for block.meta_changed")
            .expect("event channel closed");
        if ev.event == "block.meta_changed" && ev.block_id.as_deref() == Some(block_id) {
            let agent = &ev.payload["statuses"]["agent"];
            if pred(agent) {
                return agent.clone();
            }
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn any_client_marking_a_reply_seen_clears_it_for_every_client() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-seen-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    // Another client (Fugue, Fugue Agents, the mobile page) listens to the server's events.
    let mut events = state.subscribe_events();

    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh"], "cols": 80, "rows": 24 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();

    // The agent finishes a turn: a done report nobody has seen.
    let done = "printf '\\033]7501;state=done:id=agent:app=test\\007'\n";
    rpc(&state, "block.write", json!({ "block_id": block_id, "data": done }));
    let rec = meta_event(&mut events, &block_id, |a| a["state"] == 2).await;
    assert_eq!(rec["seen"], json!(false));

    // One client shows it: every client hears it is seen, and the state says so.
    let marked = rpc(&state, "block.mark_seen", json!({ "block_id": block_id }));
    assert_eq!(marked["changed"], json!(true));
    let rec = meta_event(&mut events, &block_id, |a| a["seen"] == true).await;
    assert_eq!(rec["state"], json!(2));
    let inspected = rpc(&state, "block.inspect", json!({ "block_id": block_id }));
    assert_eq!(inspected["statuses"]["agent"]["seen"], json!(true));

    // Marking again changes nothing (no event storm from clients that keep it on screen).
    let again = rpc(&state, "block.mark_seen", json!({ "block_id": block_id }));
    assert_eq!(again["changed"], json!(false));

    // The next reply is unseen again.
    let next = "printf '\\033]7501;state=working:id=agent:app=test\\007'; sleep 0.05; printf '\\033]7501;state=done:id=agent:app=test\\007'\n";
    rpc(&state, "block.write", json!({ "block_id": block_id, "data": next }));
    meta_event(&mut events, &block_id, |a| a["state"] == 1).await;
    let rec = meta_event(&mut events, &block_id, |a| a["state"] == 2).await;
    assert_eq!(rec["seen"], json!(false));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
