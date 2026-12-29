//! The server resolves each terminal's activity and publishes it (`activity.v1`): in snapshots,
//! in BlockMeta, through `block.activity`, and as `block.activity_changed` events with the
//! window's rollup and what it was before. Raw status records keep their shape for old clients.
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

fn temp_state() -> (Arc<ServerState>, PathBuf) {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-activity-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    (ServerState::new(temp.clone(), None), temp)
}

fn first_block(session: &Value) -> String {
    session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string()
}

/// Events for `block_id` until one named `name` satisfies `pred`; returns it and every event
/// name seen for the block before it (in order).
async fn wait_event(
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
    name: &str,
    pred: impl Fn(&Value) -> bool,
) -> (Value, Vec<String>) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut seen = Vec::new();
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let ev = tokio::time::timeout(remaining, events.recv())
            .await
            .unwrap_or_else(|_| panic!("timed out waiting for {name}; saw {seen:?}"))
            .expect("event channel closed");
        if ev.block_id.as_deref() != Some(block_id) {
            continue;
        }
        if ev.event == name && pred(&ev.payload) {
            return (ev.payload, seen);
        }
        seen.push(ev.event);
    }
}

/// An OSC 7501 report printed by the block's program: through `printf` for a shell, as is for
/// `cat` (which writes back what is typed).
fn report(state: &Arc<ServerState>, block_id: &str, osc: &str) {
    let data = format!("printf '\\033]7501;{osc}\\007'\n");
    rpc(
        state,
        "block.write",
        json!({ "block_id": block_id, "data": data }),
    );
}

fn type_line(state: &Arc<ServerState>, block_id: &str, raw: &str) {
    rpc(
        state,
        "block.write",
        json!({ "block_id": block_id, "data": format!("{raw}\n") }),
    );
}

fn cat_report(state: &Arc<ServerState>, block_id: &str, osc: &str) {
    type_line(state, block_id, &format!("\u{1b}]7501;{osc}\u{7}"));
}

/// Waits until the server has seen the block's program open its terminal UI: it names a block's
/// agent only from then on. A real agent's UI is open long before its first report.
async fn wait_for_terminal_ui(state: &Arc<ServerState>, block_id: &str) {
    for _ in 0..200 {
        let debug = rpc(state, "block.activity", json!({ "block_id": block_id, "debug": true }));
        if debug["inputs"]["process"]["entered_tui"] == json!(true) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("the stand-in never opened its terminal UI");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_server_resolves_and_publishes_each_blocks_activity() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();

    // Capability: additive, protocol stays 1.
    let version = rpc(&state, "server.version", json!({}));
    assert_eq!(version["protocol"], json!(1));
    assert!(version["features"]
        .as_array()
        .unwrap()
        .contains(&json!("activity.v1")));
    let info = rpc(&state, "server.info", json!({}));
    assert!(info["features"]
        .as_array()
        .unwrap()
        .contains(&json!("activity.v1")));

    // `cat` echoes what is typed: the reports come from the foreground program (not a shell, so
    // the record's app names the agent, as for Claude Code running under its version number).
    // It reads raw input, as an agent's terminal UI does: the server names no agent before.
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"], "cols": 80, "rows": 24 }),
    );
    let block_id = first_block(&session);
    let window_id = session["windows"][0]["window_id"]
        .as_str()
        .unwrap()
        .to_string();
    let activity = &session["windows"][0]["blocks"][0]["activity"];
    assert_eq!(activity["v"], json!(1));
    assert_eq!(activity["phase"], json!("idle"));
    assert_eq!(activity["seen"], json!(true));
    assert_eq!(session["windows"][0]["activity"]["phase"], json!("idle"));

    // The agent starts a turn: meta first, then the activity change with its window's rollup.
    wait_for_terminal_ui(&state, &block_id).await;
    cat_report(
        &state,
        &block_id,
        "state=working:app=claude-code:msg=VGhpbmtpbmc",
    );
    let (changed, before) = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "working"
    })
    .await;
    assert!(
        before.contains(&"block.meta_changed".to_string()),
        "BlockMeta goes out first: {before:?}"
    );
    assert_eq!(changed["block_id"], json!(block_id));
    assert_eq!(changed["window_id"], json!(window_id));
    assert_eq!(changed["prev"]["phase"], json!("idle"));
    assert_eq!(changed["activity"]["working"]["sub"], json!("turn"));
    assert_eq!(changed["activity"]["working"]["message"], json!("Thinking"));
    let debug = rpc(
        &state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    );
    assert_eq!(changed["activity"]["agent"], json!("claude"), "{debug}");
    assert_eq!(changed["activity"]["turn"], json!(1));
    assert_eq!(changed["activity"]["group"], json!("working"));
    assert_eq!(changed["window_activity"]["phase"], json!("working"));
    assert_eq!(
        changed["window_activity"]["block_id_of_best"],
        json!(block_id)
    );
    let working_rev = changed["activity"]["rev"].as_u64().unwrap();

    // Its own turn is over; a shell it started runs on: still working (background only).
    cat_report(
        &state,
        &block_id,
        "state=working:app=claude-code:msg=MSBzaGVsbCBzdGlsbCBydW5uaW5n",
    );
    cat_report(
        &state,
        &block_id,
        "state=working:id=bq1:app=claude-code:title=c2xlZXAgOTA",
    );
    let (changed, _) = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["background"]["tasks"][0]["id"] == "bq1"
    })
    .await;
    assert_eq!(changed["activity"]["phase"], json!("working"));
    assert_eq!(
        changed["activity"]["working"]["sub"],
        json!("background_only")
    );
    assert_eq!(
        changed["activity"]["background"]["phase"],
        json!("turn_ended")
    );
    assert_eq!(
        changed["activity"]["background"]["tasks"][0]["title"],
        json!("sleep 90")
    );
    assert_eq!(changed["activity"]["background"]["shells"], json!(1));
    assert!(changed["activity"]["rev"].as_u64().unwrap() > working_rev);

    // The turn ends: done, unread; BlockMeta carries the activity beside the raw records, which
    // keep their old shape.
    type_line(
        &state,
        &block_id,
        "\u{1b}]7501;state=clear:id=bq1\u{7}\u{1b}]7501;state=done:app=claude-code\u{7}",
    );
    let (meta, _) = wait_event(&mut events, &block_id, "block.meta_changed", |p| {
        p["activity"]["phase"] == "done"
    })
    .await;
    let record = &meta["statuses"][""];
    let mut keys: Vec<&str> = record
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort();
    assert_eq!(
        keys,
        [
            "app",
            "id",
            "kind",
            "message",
            "progress",
            "seen",
            "state",
            "title",
            "updated_at_ms"
        ]
    );
    assert_eq!(record["state"], json!(2));
    assert_eq!(record["seen"], json!(false));
    let (changed, _) = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "done"
    })
    .await;
    assert_eq!(changed["prev"]["phase"], json!("working"));
    assert_eq!(changed["activity"]["seen"], json!(false));
    assert_eq!(changed["activity"]["turn"], json!(1));
    assert_eq!(changed["window_activity"]["seen"], json!(false));

    // A client shows it: seen for every client, raw record and activity alike.
    let marked = rpc(&state, "block.mark_seen", json!({ "block_id": block_id }));
    assert_eq!(marked["changed"], json!(true));
    let (changed, _) = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["seen"] == true
    })
    .await;
    assert_eq!(changed["activity"]["phase"], json!("done"));
    assert_eq!(changed["prev"]["phase"], json!("done"));
    assert_eq!(changed["window_activity"]["seen"], json!(true));
    let again = rpc(&state, "block.mark_seen", json!({ "block_id": block_id }));
    assert_eq!(again["changed"], json!(false));

    // `block.activity`, with the diagnosis inputs on request.
    let got = rpc(&state, "block.activity", json!({ "block_id": block_id }));
    assert_eq!(got["activity"]["phase"], json!("done"));
    assert!(got.get("inputs").is_none());
    let debug = rpc(
        &state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    );
    assert_eq!(debug["inputs"]["rule"], json!("5 native done"));
    assert_eq!(debug["inputs"]["native"]["records"], json!(1));

    // `server.state` and `block.inspect` carry it too.
    let snapshot = rpc(&state, "server.state", json!({}));
    let window = &snapshot["sessions"][0]["windows"][0];
    assert_eq!(window["blocks"][0]["activity"]["phase"], json!("done"));
    assert_eq!(window["activity"]["phase"], json!("done"));
    assert_eq!(window["activity"]["seen"], json!(true));

    // A prompt mark (the agent left the foreground): working and blocked go, done stays.
    cat_report(&state, &block_id, "state=working:app=claude-code");
    wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "working"
    })
    .await;
    type_line(&state, &block_id, "\u{1b}]133;A\u{7}");
    let (changed, _) = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] != "working"
    })
    .await;
    assert_eq!(changed["activity"]["phase"], json!("idle"));
    assert_eq!(changed["prev"]["turn"], json!(2));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_window_rolls_up_its_panes_and_an_agent_exiting_mid_turn_is_an_error() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh"], "cols": 80, "rows": 24 }),
    );
    let shell_block = first_block(&session);
    let window_id = session["windows"][0]["window_id"]
        .as_str()
        .unwrap()
        .to_string();

    // The shell pane finished something; the split pane's agent works: the tab is working.
    report(&state, &shell_block, "state=done:id=job:app=make");
    wait_event(&mut events, &shell_block, "block.activity_changed", |p| {
        p["activity"]["phase"] == "done"
    })
    .await;
    let agent = rpc(
        &state,
        "block.split",
        json!({
            "block_id": shell_block,
            "direction": "right",
            "command": ["/bin/sh", "-c", "printf '\\033]7501;state=working:app=claude-code\\007'; sleep 0.6; exit 3"],
        }),
    );
    let agent_block = agent["block_id"].as_str().unwrap().to_string();
    let (changed, _) = wait_event(&mut events, &agent_block, "block.activity_changed", |p| {
        p["activity"]["phase"] == "working"
    })
    .await;
    assert_eq!(changed["window_id"], json!(window_id));
    assert_eq!(changed["window_activity"]["phase"], json!("working"));
    assert_eq!(
        changed["window_activity"]["block_id_of_best"],
        json!(agent_block)
    );
    assert_eq!(
        changed["window_activity"]["seen"],
        json!(false),
        "the shell pane's done is unread"
    );

    // It exits non-zero while its turn works: error (D7), and the tab is failed.
    let (changed, _) = wait_event(&mut events, &agent_block, "block.activity_changed", |p| {
        p["activity"]["phase"] == "error"
    })
    .await;
    assert_eq!(changed["activity"]["error"], json!("exited 3"));
    assert_eq!(changed["activity"]["source"], json!("process"));
    assert_eq!(changed["prev"]["phase"], json!("working"));
    assert_eq!(changed["window_activity"]["phase"], json!("error"));
    assert_eq!(changed["window_activity"]["group"], json!("failed"));

    let snapshot = state
        .session_snapshot(session["session_id"].as_str().unwrap())
        .unwrap();
    let rollup = snapshot.windows[0].activity.clone().unwrap();
    assert_eq!(
        rollup.block_id_of_best.as_deref(),
        Some(agent_block.as_str())
    );
    // Raw records of the exited block: working records are dropped as before.
    let agent_snapshot = state.get_block(&agent_block).unwrap().snapshot();
    assert!(agent_snapshot.statuses.is_empty());
    assert_eq!(agent_snapshot.exited, Some(3));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
