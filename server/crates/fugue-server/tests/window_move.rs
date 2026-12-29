//! `window.move`: the tab menu's Move Tab to. The window leaves its session on the server too, so
//! a client that rebuilds a session from the server never finds it in both.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::legacy_control::serve_legacy_control;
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

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    call(state, method, params).unwrap_or_else(|e| panic!("{method} failed: {e}"))
}

fn window_ids(session: &Value) -> Vec<String> {
    session["windows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|w| w["window_id"].as_str().unwrap().to_string())
        .collect()
}

fn view(state: &Arc<ServerState>, sid: &str) -> Value {
    rpc(state, "session.view", json!({ "session_id": sid }))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn moving_a_window_takes_it_out_of_its_session_on_the_server() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-move-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let mut events = state.subscribe_events();
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);

    let first = rpc(
        &state,
        "session.create",
        json!({ "label": "first", "cwd": cwd, "command": shell }),
    );
    let first_id = first["session_id"].as_str().unwrap().to_string();
    let w1 = window_ids(&first)[0].clone();
    let b2 = rpc(
        &state,
        "window.new",
        json!({ "session_id": first_id, "cwd": cwd, "command": shell }),
    );
    let w2 = b2["window_id"].as_str().unwrap().to_string();
    let b3 = rpc(
        &state,
        "window.new",
        json!({ "session_id": first_id, "cwd": cwd, "command": shell }),
    );
    let w3 = b3["window_id"].as_str().unwrap().to_string();
    let second = rpc(
        &state,
        "session.create",
        json!({ "label": "second", "cwd": cwd, "command": shell }),
    );
    let second_id = second["session_id"].as_str().unwrap().to_string();
    let s1 = window_ids(&second)[0].clone();
    while events.try_recv().is_ok() {}

    // To another session: last, its blocks now say so, the old session no longer lists it.
    let moved = rpc(
        &state,
        "window.move",
        json!({ "window_id": w2, "to_session_id": second_id, "focus": false }),
    );
    assert_eq!(window_ids(&moved), vec![s1.clone(), w2.clone()]);
    assert_eq!(
        moved["active_window_id"],
        json!(s1),
        "focus false leaves the destination's active window"
    );
    assert_eq!(
        window_ids(&view(&state, &first_id)),
        vec![w1.clone(), w3.clone()]
    );
    let block = rpc(
        &state,
        "block.inspect",
        json!({ "block_id": b2["block_id"] }),
    );
    assert_eq!(block["session_id"], json!(second_id));
    assert_eq!(block["window_id"], json!(w2));
    let heard: Vec<(String, Option<String>)> = std::iter::from_fn(|| events.try_recv().ok())
        // A shell still starting may report its title or program (block.meta_changed) at any
        // moment; only window and session events are under test here.
        .filter(|e| !e.event.starts_with("block."))
        .map(|e| (e.event, e.session_id))
        .collect();
    assert_eq!(
        heard,
        vec![
            ("window.closed".to_string(), Some(first_id.clone())),
            ("window.created".to_string(), Some(second_id.clone())),
        ]
    );

    // To a place in another session, made active.
    let placed = rpc(
        &state,
        "window.move",
        json!({ "window_id": w3, "to_session_id": second_id, "index": 0 }),
    );
    assert_eq!(
        window_ids(&placed),
        vec![w3.clone(), s1.clone(), w2.clone()]
    );
    assert_eq!(placed["active_window_id"], json!(w3));

    // To a new session, made under the id the client gives it: the old one, now empty, ends.
    let fresh_id = format!(
        "session:{}",
        uuid::Uuid::new_v4().to_string().to_uppercase()
    );
    while events.try_recv().is_ok() {}
    let fresh = rpc(
        &state,
        "window.move",
        json!({ "window_id": w1, "to_session_id": fresh_id, "create": true, "label": "fresh" }),
    );
    assert_eq!(fresh["session_id"], json!(fresh_id));
    assert_eq!(fresh["label"], json!("fresh"));
    assert_eq!(window_ids(&fresh), vec![w1.clone()]);
    assert_eq!(fresh["active_window_id"], json!(w1));
    assert!(call(&state, "session.view", json!({ "session_id": first_id })).is_err());
    let heard: Vec<String> = std::iter::from_fn(|| events.try_recv().ok())
        .filter(|e| !e.event.starts_with("block."))
        .map(|e| e.event)
        .collect();
    assert_eq!(
        heard,
        vec![
            "window.closed",
            "session.closed",
            "session.created",
            "window.created"
        ]
    );
    let all = rpc(&state, "session.list", json!({}));
    let mut listed: Vec<String> = all["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|s| window_ids(s))
        .collect();
    listed.sort();
    let mut expected = vec![w1.clone(), w2.clone(), w3.clone(), s1.clone()];
    expected.sort();
    assert_eq!(listed, expected, "every window is listed exactly once");

    // What a move cannot do.
    assert!(call(
        &state,
        "window.move",
        json!({ "window_id": w1, "to_session_id": fresh_id })
    )
    .is_err());
    let nowhere = format!(
        "session:{}",
        uuid::Uuid::new_v4().to_string().to_uppercase()
    );
    assert!(call(
        &state,
        "window.move",
        json!({ "window_id": w1, "to_session_id": nowhere })
    )
    .is_err());
    assert!(call(
        &state,
        "window.move",
        json!({ "window_id": w2, "to_session_id": fresh_id, "create": true })
    )
    .is_err());
    assert!(call(
        &state,
        "window.move",
        json!({ "window_id": "window:NOPE", "to_session_id": second_id })
    )
    .is_err());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

fn session_ids(state: &Arc<ServerState>) -> Vec<String> {
    rpc(state, "session.list", json!({}))["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["session_id"].as_str().unwrap().to_string())
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reordering_windows_and_sessions_changes_the_servers_order() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-reorder-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let mut events = state.subscribe_events();
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);

    let a = rpc(
        &state,
        "session.create",
        json!({ "label": "a", "cwd": cwd, "command": shell }),
    );
    let a_id = a["session_id"].as_str().unwrap().to_string();
    let w1 = window_ids(&a)[0].clone();
    let w2 = rpc(
        &state,
        "window.new",
        json!({ "session_id": a_id, "cwd": cwd, "command": shell }),
    )["window_id"]
        .as_str()
        .unwrap()
        .to_string();
    let w3 = rpc(
        &state,
        "window.new",
        json!({ "session_id": a_id, "cwd": cwd, "command": shell }),
    )["window_id"]
        .as_str()
        .unwrap()
        .to_string();
    let b_id = rpc(
        &state,
        "session.create",
        json!({ "label": "b", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();
    let c_id = rpc(
        &state,
        "session.create",
        json!({ "label": "c", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();
    let active = view(&state, &a_id)["active_window_id"].clone();
    while events.try_recv().is_ok() {}

    // Move Tab Up on the last tab: the server's order follows, the active window stays.
    let moved = rpc(
        &state,
        "session.reorder_windows",
        json!({ "session_id": a_id, "window_ids": [w1, w3, w2] }),
    );
    assert_eq!(moved["window_ids"], json!([w1, w3, w2]));
    let after = view(&state, &a_id);
    assert_eq!(window_ids(&after), vec![w1.clone(), w3.clone(), w2.clone()]);
    assert_eq!(after["active_window_id"], active);
    let heard: Vec<String> = std::iter::from_fn(|| events.try_recv().ok())
        .filter(|e| !e.event.starts_with("block."))
        .map(|e| e.event)
        .collect();
    assert_eq!(heard, vec!["window.reordered"]);

    // Only the named windows move, among their own places; unknown ids are skipped; the same
    // order again changes nothing and is not announced.
    rpc(
        &state,
        "session.reorder_windows",
        json!({ "session_id": a_id, "window_ids": [w2, "window:NOT-THERE", w1] }),
    );
    assert_eq!(
        window_ids(&view(&state, &a_id)),
        vec![w2.clone(), w3.clone(), w1.clone()]
    );
    while events.try_recv().is_ok() {}
    rpc(
        &state,
        "session.reorder_windows",
        json!({ "session_id": a_id, "window_ids": [w2, w3, w1] }),
    );
    assert!(
        events.try_recv().is_err(),
        "an unchanged order is not announced"
    );

    // Sessions: Move Session Up on the last one, then a partial order.
    assert_eq!(
        session_ids(&state),
        vec![a_id.clone(), b_id.clone(), c_id.clone()]
    );
    rpc(
        &state,
        "session.reorder",
        json!({ "session_ids": [a_id, c_id, b_id] }),
    );
    assert_eq!(
        session_ids(&state),
        vec![a_id.clone(), c_id.clone(), b_id.clone()]
    );
    let heard: Vec<String> = std::iter::from_fn(|| events.try_recv().ok())
        .filter(|e| !e.event.starts_with("block."))
        .map(|e| e.event)
        .collect();
    assert_eq!(heard, vec!["session.reordered"]);
    rpc(
        &state,
        "session.reorder",
        json!({ "session_ids": [b_id, a_id] }),
    );
    assert_eq!(
        session_ids(&state),
        vec![b_id.clone(), c_id.clone(), a_id.clone()]
    );

    assert!(call(
        &state,
        "session.reorder_windows",
        json!({ "session_id": "session:NOPE", "window_ids": [] })
    )
    .is_err());
    assert!(call(&state, "session.reorder", json!({})).is_err());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn moving_a_session_reorders_it_and_emits_session_reordered() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-smove-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let mut events = state.subscribe_events();
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);

    let a = rpc(
        &state,
        "session.create",
        json!({ "label": "a", "cwd": cwd, "command": shell }),
    );
    let a_id = a["session_id"].as_str().unwrap().to_string();
    let a_block = a["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();
    let b_id = rpc(
        &state,
        "session.create",
        json!({ "label": "b", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();
    let c_id = rpc(
        &state,
        "session.create",
        json!({ "label": "c", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();
    while events.try_recv().is_ok() {}

    let drain_non_block_events = |events: &mut tokio::sync::broadcast::Receiver<fugue_protocol::ServerEvent>| {
        std::iter::from_fn(|| events.try_recv().ok())
            .filter(|e| !e.event.starts_with("block."))
            .map(|e| e.event)
            .collect::<Vec<_>>()
    };

    // before_session_id (backward and forward, case-insensitive UUID matching).
    let r = rpc(
        &state,
        "session.move",
        json!({ "session_id": c_id.to_lowercase(), "before_session_id": a_id.to_lowercase() }),
    );
    assert_eq!(r, json!({ "session_id": c_id, "index": 1 }));
    assert_eq!(session_ids(&state), vec![c_id.clone(), a_id.clone(), b_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    let r = rpc(
        &state,
        "session.move",
        json!({ "session_id": c_id, "before_session_id": b_id }),
    );
    assert_eq!(r, json!({ "session_id": c_id, "index": 2 }));
    assert_eq!(session_ids(&state), vec![a_id.clone(), c_id.clone(), b_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    // before self is a no-op and emits nothing.
    let r = rpc(
        &state,
        "session.move",
        json!({ "session_id": c_id, "before_session_id": c_id }),
    );
    assert_eq!(r, json!({ "session_id": c_id, "index": 2 }));
    assert!(drain_non_block_events(&mut events).is_empty());

    // index: 1, out-of-range past end clamps to last, and float integer (Swift JSON) accepted.
    let r = rpc(&state, "session.move", json!({ "session_id": b_id, "index": 1 }));
    assert_eq!(r, json!({ "session_id": b_id, "index": 1 }));
    assert_eq!(session_ids(&state), vec![b_id.clone(), a_id.clone(), c_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    let r = rpc(&state, "session.move", json!({ "session_id": b_id, "index": 99 }));
    assert_eq!(r, json!({ "session_id": b_id, "index": 3 }));
    assert_eq!(session_ids(&state), vec![a_id.clone(), c_id.clone(), b_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    let r = rpc(&state, "session.move", json!({ "session_id": b_id, "index": 2.0 }));
    assert_eq!(r, json!({ "session_id": b_id, "index": 2 }));
    assert_eq!(session_ids(&state), vec![a_id.clone(), b_id.clone(), c_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    // Absent placement moves last; block_id locates the owning session when session_id is omitted.
    let r = rpc(&state, "session.move", json!({ "block_id": a_block }));
    assert_eq!(r, json!({ "session_id": a_id, "index": 3 }));
    assert_eq!(session_ids(&state), vec![b_id.clone(), c_id.clone(), a_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    // step: -1, 1, and boundary no-ops.
    let r = rpc(&state, "session.move", json!({ "session_id": a_id, "step": -1 }));
    assert_eq!(r, json!({ "session_id": a_id, "index": 2, "moved": true }));
    assert_eq!(session_ids(&state), vec![b_id.clone(), a_id.clone(), c_id.clone()]);
    assert_eq!(drain_non_block_events(&mut events), vec!["session.reordered"]);

    let r = rpc(&state, "session.move", json!({ "session_id": b_id, "step": -1 }));
    assert_eq!(r, json!({ "session_id": b_id, "index": 1, "moved": false }));
    assert!(drain_non_block_events(&mut events).is_empty());

    let r = rpc(&state, "session.move", json!({ "session_id": c_id, "step": 1 }));
    assert_eq!(r, json!({ "session_id": c_id, "index": 3, "moved": false }));
    assert!(drain_non_block_events(&mut events).is_empty());

    // Error cases: invalid index/step, conflicting options, missing sessions, ambiguous target.
    assert!(call(&state, "session.move", json!({ "session_id": a_id, "index": 0 })).is_err());
    assert!(call(&state, "session.move", json!({ "session_id": a_id, "index": -1 })).is_err());
    assert!(call(&state, "session.move", json!({ "session_id": a_id, "index": 1.5 })).is_err());
    assert!(call(&state, "session.move", json!({ "session_id": a_id, "step": 2 })).is_err());
    assert!(call(&state, "session.move", json!({ "session_id": a_id, "step": 0 })).is_err());
    assert!(call(
        &state,
        "session.move",
        json!({ "session_id": a_id, "index": 1, "before_session_id": b_id })
    )
    .is_err());
    assert!(call(
        &state,
        "session.move",
        json!({ "session_id": "session:NOPE", "index": 1 })
    )
    .is_err());
    assert!(call(
        &state,
        "session.move",
        json!({ "session_id": a_id, "before_session_id": "session:NOPE" })
    )
    .is_err());
    assert!(call(&state, "session.move", json!({ "index": 1 })).is_err());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_session_move_end_to_end_against_fugue_server() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-clismove-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let control_sock = temp.join("control.sock");
    let state = ServerState::new(temp.clone(), None);
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);

    let ctrl_state = Arc::clone(&state);
    let ctrl_path = control_sock.clone();
    tokio::spawn(async move {
        let _ = serve_legacy_control(ctrl_state, &ctrl_path).await;
    });
    for _ in 0..50 {
        if control_sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    let a_id = rpc(
        &state,
        "session.create",
        json!({ "label": "a", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();
    let b_id = rpc(
        &state,
        "session.create",
        json!({ "label": "b", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();
    let c_id = rpc(
        &state,
        "session.create",
        json!({ "label": "c", "cwd": cwd, "command": shell }),
    )["session_id"]
        .as_str()
        .unwrap()
        .to_string();

    let run_cli = |args: Vec<String>, extra_env: Vec<(&'static str, String)>| {
        let dir = temp.clone();
        let sock = control_sock.clone();
        tokio::task::spawn_blocking(move || {
            let mut cmd = std::process::Command::new(env!("CARGO_BIN_EXE_fugue-server"));
            cmd.arg("ctl")
                .args(&args)
                .env("FUGUE_SOCKET", &sock)
                .env("FUGUE_STATE_DIR", &dir)
                .env_remove("FUGUE_PANE")
                .env_remove("FUGUE_SESSION")
                .env_remove("FUGUE_BLOCK")
                .env_remove("FUGUE_SERVER_SOCKET");
            for (k, v) in extra_env {
                cmd.env(k, v);
            }
            let out = cmd.output().unwrap();
            (
                out.status.code().unwrap_or(-1),
                String::from_utf8_lossy(&out.stdout).into_owned(),
                String::from_utf8_lossy(&out.stderr).into_owned(),
            )
        })
    };

    // --after (middle): [A, B, C] -> [B, A, C], silent without --json.
    let (code, stdout, stderr) = run_cli(
        vec!["session".into(), "move".into(), a_id.clone(), "--after".into(), b_id.clone()],
        vec![],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert!(stdout.is_empty(), "non-json move prints nothing: {stdout:?}");
    assert_eq!(session_ids(&state), vec![b_id.clone(), a_id.clone(), c_id.clone()]);

    // --before with --json: [B, A, C] -> [C, B, A].
    let (code, stdout, stderr) = run_cli(
        vec![
            "session".into(),
            "move".into(),
            c_id.clone(),
            "--before".into(),
            b_id.clone(),
            "--json".into(),
        ],
        vec![],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    let parsed: Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(parsed, json!({ "session_id": c_id, "index": 1 }));
    assert_eq!(session_ids(&state), vec![c_id.clone(), b_id.clone(), a_id.clone()]);

    // --after last session moves to end: [C, B, A] -> [B, A, C].
    let (code, _, stderr) = run_cli(
        vec!["session".into(), "move".into(), c_id.clone(), "--after".into(), a_id.clone()],
        vec![],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert_eq!(session_ids(&state), vec![b_id.clone(), a_id.clone(), c_id.clone()]);

    // --index 1: [B, A, C] -> [C, B, A].
    let (code, stdout, stderr) = run_cli(
        vec![
            "session".into(),
            "move".into(),
            c_id.clone(),
            "--index".into(),
            "1".into(),
            "--json".into(),
        ],
        vec![],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert_eq!(serde_json::from_str::<Value>(&stdout).unwrap(), json!({ "session_id": c_id, "index": 1 }));
    assert_eq!(session_ids(&state), vec![c_id.clone(), b_id.clone(), a_id.clone()]);

    // --index past end clamps to last: [C, B, A] -> [B, A, C].
    let (code, stdout, stderr) = run_cli(
        vec![
            "session".into(),
            "move".into(),
            c_id.clone(),
            "--index".into(),
            "99".into(),
            "--json".into(),
        ],
        vec![],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert_eq!(serde_json::from_str::<Value>(&stdout).unwrap(), json!({ "session_id": c_id, "index": 3 }));
    assert_eq!(session_ids(&state), vec![b_id.clone(), a_id.clone(), c_id.clone()]);

    // Omitting ID uses FUGUE_SESSION: [B, A, C] -> [A, B, C].
    let (code, _, stderr) = run_cli(
        vec!["session".into(), "move".into(), "--index".into(), "1".into()],
        vec![("FUGUE_SESSION", a_id.clone())],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    assert_eq!(session_ids(&state), vec![a_id.clone(), b_id.clone(), c_id.clone()]);

    // Verify `fugue session ls --json` matches the server's order.
    let (code, stdout, stderr) = run_cli(
        vec!["session".into(), "ls".into(), "--json".into()],
        vec![],
    )
    .await
    .unwrap();
    assert_eq!(code, 0, "stderr: {stderr}");
    let listed: Vec<String> = serde_json::from_str::<Value>(&stdout).unwrap()["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["session_id"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(listed, vec![a_id.clone(), b_id.clone(), c_id.clone()]);

    // Out-of-bounds lower index and missing sessions exit non-zero.
    for bad_args in [
        vec!["session".into(), "move".into(), a_id.clone(), "--index".into(), "0".into()],
        vec!["session".into(), "move".into(), "session:NOPE".into(), "--index".into(), "1".into()],
        vec!["session".into(), "move".into(), a_id.clone(), "--before".into(), "session:NOPE".into()],
        vec!["session".into(), "move".into(), a_id.clone(), "--after".into(), "session:NOPE".into()],
    ] {
        let (code, _, _) = run_cli(bad_args.clone(), vec![]).await.unwrap();
        assert_ne!(code, 0, "expected failure for {bad_args:?}");
    }

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
