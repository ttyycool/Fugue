//! A pane the Mac app moves to another tab: `block.move_to_window` with the app's new tab id and
//! the layouts it drew, so the server (and the Web Shell) shows exactly what the app shows.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;

fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(resp.error.unwrap_or_default())
    }
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    call(state, method, params).unwrap_or_else(|e| panic!("{method} failed: {e}"))
}

fn view(state: &Arc<ServerState>, sid: &str) -> Value {
    rpc(state, "session.view", json!({ "session_id": sid }))
}

fn window<'a>(session: &'a Value, id: &str) -> &'a Value {
    session["windows"].as_array().unwrap().iter().find(|w| w["window_id"] == json!(id)).unwrap_or_else(|| panic!("no window {id}"))
}

fn terminal(block: &str) -> Value {
    json!({ "type": "terminal", "block_id": block })
}

fn split(id: &str, axis: &str, ratio: f64, first: Value, second: Value) -> Value {
    json!({ "type": "split", "split_id": id, "axis": axis, "ratio": ratio, "first": first, "second": second })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_pane_moved_in_the_app_keeps_the_apps_tab_id_and_layouts() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-pml-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);

    let session = rpc(&state, "session.create", json!({ "label": "moves", "cwd": cwd, "command": shell }));
    let sid = session["session_id"].as_str().unwrap().to_string();
    let w1 = session["windows"][0]["window_id"].as_str().unwrap().to_string();
    let a = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let b = rpc(&state, "block.split", json!({ "block_id": a, "direction": "right", "cwd": cwd, "command": shell }))["block_id"]
        .as_str().unwrap().to_string();
    let c = rpc(&state, "block.split", json!({ "block_id": b, "direction": "down", "cwd": cwd, "command": shell }))["block_id"]
        .as_str().unwrap().to_string();

    // Move Pane to New Tab: the new window has the app's tab id; the source window takes the app's
    // rebalanced layout under the app's split id.
    let app_tab = uuid::Uuid::new_v4().to_string().to_uppercase();
    let rest = split("AAAAAAAA-0000-4000-8000-000000000001", "columns", 0.5, terminal(&a), terminal(&b));
    let moved = rpc(&state, "block.move_to_window", json!({
        "block_id": c,
        "new_window_id": format!("window:{app_tab}"),
        "layouts": [{ "window_id": w1, "layout": rest, "focused_block_id": a }],
    }));
    let w2 = format!("window:{app_tab}");
    assert_eq!(moved["window_id"], json!(w2));
    let after = view(&state, &sid);
    assert_eq!(moved["revision"], after["revision"], "the answer names the revision the move made");
    assert_eq!(window(&after, &w1)["layout"], rest);
    assert_eq!(window(&after, &w1)["focused_block_id"], json!(a));
    assert_eq!(window(&after, &w2)["layout"], terminal(&c));

    // Dragged onto the left edge of the pane in the other tab: the destination takes the app's
    // layout (left of `c`, not the server's default right of its focused pane), the source its own.
    let joined = split("AAAAAAAA-0000-4000-8000-000000000002", "columns", 0.5, terminal(&b), terminal(&c));
    rpc(&state, "block.move_to_window", json!({
        "block_id": b,
        "window_id": w2,
        "layouts": [
            { "window_id": w2, "layout": joined, "focused_block_id": b },
            { "window_id": w1, "layout": terminal(&a) },
        ],
    }));
    let after = view(&state, &sid);
    assert_eq!(window(&after, &w2)["layout"], joined);
    assert_eq!(window(&after, &w2)["focused_block_id"], json!(b));
    assert_eq!(window(&after, &w1)["layout"], terminal(&a));

    // A layout that does not hold the window's blocks is left out: the server places the pane.
    rpc(&state, "block.move_to_window", json!({
        "block_id": b,
        "window_id": w1,
        "layouts": [{ "window_id": w1, "layout": terminal(&a) }],
    }));
    let after = view(&state, &sid);
    let blocks = |w: &Value| {
        let mut ids: Vec<String> = w["blocks"].as_array().unwrap().iter().map(|b| b["block_id"].as_str().unwrap().to_string()).collect();
        ids.sort();
        ids
    };
    let mut want = vec![a.clone(), b.clone()];
    want.sort();
    assert_eq!(blocks(window(&after, &w1)), want);
    assert_eq!(window(&after, &w1)["layout"]["type"], json!("split"));

    // A new tab id some window has already is refused, and nothing moves.
    let before = view(&state, &sid);
    let refused = call(&state, "block.move_to_window", json!({ "block_id": b, "new_window_id": w2 }));
    assert!(refused.is_err(), "a taken window id must be refused");
    // (Layouts only: a shell still printing its prompt moves its blocks' output_seq.)
    let layouts = |v: &Value| v["windows"].as_array().unwrap().iter().map(|w| (w["window_id"].clone(), w["layout"].clone())).collect::<Vec<_>>();
    assert_eq!(layouts(&view(&state, &sid)), layouts(&before));
    // Without a new id the server names the window, as before.
    let plain = rpc(&state, "block.move_to_window", json!({ "block_id": b }));
    assert!(plain["window_id"].as_str().unwrap().starts_with("window:"));

    // `block.move` (the Web Shell's pane drag) names its split as `block.split` does: a plain id.
    let d = rpc(&state, "block.split", json!({ "block_id": a, "direction": "right", "cwd": cwd, "command": shell }))["block_id"]
        .as_str().unwrap().to_string();
    rpc(&state, "block.move", json!({ "block_id": d, "target_block_id": a, "direction": "left" }));
    let after = view(&state, &sid);
    let layout = &window(&after, &w1)["layout"];
    assert_eq!(layout["first"], terminal(&d));
    let split_id = layout["split_id"].as_str().unwrap();
    assert!(uuid::Uuid::parse_str(split_id).is_ok(), "split id {split_id} is not a plain UUID");
    let _ = std::fs::remove_dir_all(&temp);
}

/// The control API's swap of two panes in different tabs (the app's `swapPanes`): each takes the
/// other's place and focus, a zoom ends, and the answer names the revision; panes of different
/// sessions are refused.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn panes_of_two_tabs_swap_places_as_in_the_app() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-pms-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);
    let session = rpc(&state, "session.create", json!({ "label": "swap", "cwd": cwd, "command": shell }));
    let sid = session["session_id"].as_str().unwrap().to_string();
    let w1 = session["windows"][0]["window_id"].as_str().unwrap().to_string();
    let a = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let b = rpc(&state, "block.split", json!({ "block_id": a, "direction": "right", "cwd": cwd, "command": shell }))["block_id"]
        .as_str().unwrap().to_string();
    let second = rpc(&state, "window.new", json!({ "session_id": sid, "cwd": cwd, "command": shell }));
    let w2 = second["window_id"].as_str().unwrap().to_string();
    let c = second["block_id"].as_str().unwrap().to_string();
    rpc(&state, "block.zoom", json!({ "block_id": a, "zoom": true }));
    let before = view(&state, &sid);
    let layout1 = window(&before, &w1)["layout"].clone();
    assert_eq!(window(&before, &w1)["focused_block_id"], json!(b));

    let swapped = rpc(&state, "block.swap", json!({ "block_id": b, "other_block_id": c }));
    let after = view(&state, &sid);
    assert_eq!(swapped["revision"], after["revision"]);
    let want1 = serde_json::to_string(&layout1).unwrap().replace(&b, &c);
    assert_eq!(serde_json::to_string(&window(&after, &w1)["layout"]).unwrap(), want1, "c takes b's place");
    assert_eq!(window(&after, &w2)["layout"], terminal(&b));
    assert_eq!(window(&after, &w1)["focused_block_id"], json!(c));
    assert_eq!(window(&after, &w2)["focused_block_id"], json!(b));
    assert!(window(&after, &w1)["zoomed_block_id"].is_null(), "{}", window(&after, &w1));
    // The blocks know their new windows.
    let ids = |w: &Value| w["blocks"].as_array().unwrap().iter().map(|x| x["block_id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert!(ids(window(&after, &w1)).contains(&c) && ids(window(&after, &w2)) == vec![b.clone()]);
    let inspected = rpc(&state, "block.inspect", json!({ "block_id": b }));
    assert_eq!(inspected["window_id"], json!(w2));

    let other = rpc(&state, "session.create", json!({ "label": "other", "cwd": cwd, "command": shell }));
    let d = other["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    assert!(call(&state, "block.swap", json!({ "block_id": a, "other_block_id": d })).is_err(), "another session's pane");
    let _ = std::fs::remove_dir_all(&temp);
}

/// A window's panes in the order they were last focused (`focus_order.v1`), as the app orders a
/// tab's stacked icons (`WorkspaceTab.recentPaneFocus`): the server's own focus changes and the
/// app's (`window.note_focus`, which leaves the server's focused pane alone).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn windows_keep_their_panes_focus_order() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-pmf-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let cwd = temp.to_string_lossy().to_string();
    let shell = json!(["/bin/sh"]);
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().iter().any(|f| f == "focus_order.v1"), "{version}");
    let session = rpc(&state, "session.create", json!({ "cwd": cwd, "command": shell }));
    let sid = session["session_id"].as_str().unwrap().to_string();
    let w = session["windows"][0]["window_id"].as_str().unwrap().to_string();
    let a = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let split = |from: &str| rpc(&state, "block.split", json!({ "block_id": from, "direction": "right", "cwd": cwd, "command": shell }))["block_id"].as_str().unwrap().to_string();
    let b = split(&a);
    let c = split(&b);
    let order = || window(&view(&state, &sid), &w)["recent_focus"].clone();
    assert_eq!(order(), json!([c, b, a]), "each new pane takes focus");
    rpc(&state, "block.focus", json!({ "block_id": a }));
    assert_eq!(order(), json!([a, c, b]));
    // The app focused b: first in the order; the server's focused pane stays a.
    let mut events = state.subscribe_events();
    rpc(&state, "window.note_focus", json!({ "block_id": b }));
    assert_eq!(order(), json!([b, a, c]));
    assert_eq!(window(&view(&state, &sid), &w)["focused_block_id"], json!(a));
    let ev = events.try_recv().expect("an event for pages");
    assert_eq!(ev.event, "window.focus_noted");
    rpc(&state, "window.note_focus", json!({ "block_id": b }));
    assert!(events.try_recv().is_err(), "nothing changed, nothing said");
    // A closed pane leaves the order.
    rpc(&state, "block.close", json!({ "block_id": b }));
    assert_eq!(order(), json!([a, c]));
    assert!(call(&state, "window.note_focus", json!({ "block_id": "block:nope" })).is_err());
    let _ = std::fs::remove_dir_all(&temp);
}
