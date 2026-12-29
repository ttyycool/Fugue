//! Contract C1 (`agent_meta.v1`) end to end: a block's canonical `agent` and conversation
//! `agent_title` and a window's `muted` reach `server.state`, the `BlockMeta` event
//! (`block.meta_changed`) and the legacy control `list`, and `window.set_muted` is announced.
//! A title that changes many times a second (an agent's spinner) is sent a few times a second,
//! ending on the last title, while other changes go out at once.
#![cfg(unix)]

use fugue_protocol::{RpcRequest, ServerEvent};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::broadcast;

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

fn temp_state() -> (Arc<ServerState>, PathBuf) {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-meta-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    (ServerState::new(temp.clone(), None), temp)
}

async fn wait_event(
    events: &mut broadcast::Receiver<ServerEvent>,
    name: &str,
    pred: impl Fn(&ServerEvent) -> bool,
) -> ServerEvent {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let ev = tokio::time::timeout(remaining, events.recv())
            .await
            .unwrap_or_else(|_| panic!("timed out waiting for {name}"))
            .expect("event channel closed");
        if ev.event == name && pred(&ev) {
            return ev;
        }
    }
}

/// Writes through `cat`, which writes back what it reads: the server's terminal sees the bytes
/// as the program's output.
fn cat_write(state: &Arc<ServerState>, block_id: &str, text: &str) {
    rpc(
        state,
        "block.write",
        json!({ "block_id": block_id, "data": format!("{text}\n") }),
    );
}

fn block_in(snapshot: &Value, block_id: &str) -> Value {
    snapshot["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|s| s["windows"].as_array().unwrap().iter())
        .flat_map(|w| w["blocks"].as_array().unwrap().iter())
        .find(|b| b["block_id"] == json!(block_id))
        .cloned()
        .unwrap_or_else(|| panic!("{block_id} not in {snapshot}"))
}

fn window_in(snapshot: &Value, window_id: &str) -> Value {
    snapshot["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|s| s["windows"].as_array().unwrap().iter())
        .find(|w| w["window_id"] == json!(window_id))
        .cloned()
        .unwrap_or_else(|| panic!("{window_id} not in {snapshot}"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn agent_title_and_mute_reach_state_meta_events_and_the_control_list() {
    let (state, temp) = temp_state();
    let version = rpc(&state, "server.version", json!({}));
    assert!(
        version["features"]
            .as_array()
            .unwrap()
            .contains(&json!("agent_meta.v1")),
        "{version}"
    );
    let mut events = state.subscribe_events();
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"], "cols": 80, "rows": 24 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();
    let window_id = session["windows"][0]["window_id"]
        .as_str()
        .unwrap()
        .to_string();

    // `cat` is no agent: no `agent`, no `agent_title`, and the window is not muted.
    let snap = rpc(&state, "server.state", json!({}));
    let block = block_in(&snap, &block_id);
    assert!(block.get("agent").is_none(), "{block}");
    assert!(block.get("agent_title").is_none(), "{block}");
    assert_eq!(window_in(&snap, &window_id)["muted"], json!(false));

    // It reports as Claude Code (its hook status app), then titles itself as Claude Code does.
    cat_write(
        &state,
        &block_id,
        "\u{1b}]7501;state=working:app=claude-code\u{7}",
    );
    let meta = wait_event(&mut events, "block.meta_changed", |ev| {
        ev.block_id.as_deref() == Some(block_id.as_str()) && ev.payload["agent"] == json!("claude")
    })
    .await;
    assert!(
        meta.payload.get("agent_title").is_none(),
        "{}",
        meta.payload
    );
    cat_write(
        &state,
        &block_id,
        "\u{1b}]0;\u{2733} Port the title resolver\u{7}",
    );
    let meta = wait_event(&mut events, "block.meta_changed", |ev| {
        ev.block_id.as_deref() == Some(block_id.as_str())
            && ev.payload["agent_title"] == json!("Port the title resolver")
    })
    .await;
    assert_eq!(meta.payload["agent"], json!("claude"));

    let snap = rpc(&state, "server.state", json!({}));
    let block = block_in(&snap, &block_id);
    assert_eq!(block["agent"], json!("claude"), "{block}");
    assert_eq!(
        block["agent_title"],
        json!("Port the title resolver"),
        "{block}"
    );

    // A title that only names the product is no conversation title.
    cat_write(&state, &block_id, "\u{1b}]0;\u{2733} Claude Code\u{7}");
    wait_event(&mut events, "block.meta_changed", |ev| {
        ev.block_id.as_deref() == Some(block_id.as_str())
            && ev.payload["agent"] == json!("claude")
            && ev.payload.get("agent_title").is_none()
    })
    .await;

    // Mute: set, announced, in the snapshot; setting it again announces nothing new.
    let result = rpc(
        &state,
        "window.set_muted",
        json!({ "window_id": window_id, "muted": true }),
    );
    assert_eq!(result["muted"], json!(true));
    let ev = wait_event(&mut events, "window.muted_changed", |_| true).await;
    assert_eq!(ev.window_id.as_deref(), Some(window_id.as_str()));
    assert_eq!(ev.payload, json!({ "window_id": window_id, "muted": true }));
    assert_eq!(
        window_in(&rpc(&state, "server.state", json!({})), &window_id)["muted"],
        json!(true)
    );
    assert!(call(
        &state,
        "window.set_muted",
        json!({ "window_id": window_id })
    )
    .is_err());
    assert!(call(
        &state,
        "window.set_muted",
        json!({ "window_id": "window:nope", "muted": true })
    )
    .is_err());

    // The legacy control `list` (the `fugue` CLI, Deck's local list) carries the same fields.
    let list = fugue_server::legacy_control::run_request(&state, json!({ "op": "list" })).unwrap();
    let listed = block_in(&list, &block_id);
    assert_eq!(listed["agent"], json!("claude"), "{listed}");
    assert_eq!(window_in(&list, &window_id)["muted"], json!(true));
    // Deck's old name for the call, forwarded to the server, works too.
    let result = rpc(
        &state,
        "session.set_window_muted",
        json!({ "window_id": window_id, "muted": false }),
    );
    assert_eq!(result["muted"], json!(false));

    rpc(
        &state,
        "session.destroy",
        json!({ "session_id": session["session_id"] }),
    );
    let _ = std::fs::remove_dir_all(&temp);
}

/// A `cat` reading its input raw, as an agent's terminal UI does; its block id.
fn raw_cat(state: &Arc<ServerState>, temp: &std::path::Path) -> String {
    let session = rpc(
        state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"], "cols": 80, "rows": 24 }),
    );
    session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string()
}

/// The block's `block.meta_changed` payloads (with when they arrived) until `stop` says so or
/// `limit` passes.
async fn meta_changes_until(
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
    limit: Duration,
    stop: impl Fn(&Value) -> bool,
) -> Vec<(Instant, Value)> {
    let deadline = tokio::time::Instant::now() + limit;
    let mut seen = Vec::new();
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let Ok(ev) = tokio::time::timeout(remaining, events.recv()).await else {
            return seen;
        };
        let ev = ev.expect("event channel closed");
        if ev.event != "block.meta_changed" || ev.block_id.as_deref() != Some(block_id) {
            continue;
        }
        let done = stop(&ev.payload);
        seen.push((Instant::now(), ev.payload));
        if done {
            return seen;
        }
    }
}

/// Codex's terminal title while it works: a braille spinner frame, the thread, the folder.
fn spinner_title(frame: usize) -> String {
    const FRAMES: [char; 10] = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
    format!(
        "{} Fix the loader | demo | 019b2c3d",
        FRAMES[frame % FRAMES.len()]
    )
}

fn osc_title(title: &str) -> String {
    format!("\u{1b}]0;{title}\u{7}")
}

/// Waits until the block's start-up changes (program, raw input) are over: a first title has gone
/// out and nothing else came for a moment.
async fn settle(
    state: &Arc<ServerState>,
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
) {
    cat_write(state, block_id, &osc_title("starting"));
    meta_changes_until(events, block_id, Duration::from_secs(8), |p| {
        p["title"] == json!("starting")
    })
    .await;
    while !meta_changes_until(events, block_id, Duration::from_millis(700), |_| true)
        .await
        .is_empty()
    {}
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_spinning_title_sends_a_few_meta_changes_a_second_and_ends_on_the_last_title() {
    let (state, temp) = temp_state();
    assert_eq!(
        state.title_meta_interval_ms(),
        fugue_server::state::TITLE_META_INTERVAL_MS
    );
    let mut events = state.subscribe_events();
    let block_id = raw_cat(&state, &temp);
    settle(&state, &mut events, &block_id).await;

    // Forty spinner frames a second apart by 25 ms (Codex draws about ten a second), then the
    // title without its spinner, as when the turn ends.
    let idle = "Fix the loader | demo | 019b2c3d";
    for frame in 0..40 {
        cat_write(&state, &block_id, &osc_title(&spinner_title(frame)));
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    cat_write(&state, &block_id, &osc_title(idle));
    let mut seen = meta_changes_until(&mut events, &block_id, Duration::from_secs(5), |p| {
        p["title"] == json!(idle)
    })
    .await;
    assert_eq!(
        seen.last().map(|(_, p)| p["title"].clone()),
        Some(json!(idle)),
        "{seen:?}"
    );
    // Nothing older comes after it.
    seen.extend(
        meta_changes_until(&mut events, &block_id, Duration::from_millis(600), |_| {
            false
        })
        .await,
    );
    assert_eq!(seen.last().unwrap().1["title"], json!(idle));
    let titles: Vec<&Value> = seen.iter().map(|(_, p)| &p["title"]).collect();
    // 41 title changes; one broadcast per 250 ms at most (about 1.4 s of them).
    assert!(seen.len() <= 12, "{} broadcasts: {titles:?}", seen.len());
    assert!(seen.len() >= 2, "{titles:?}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_folder_change_among_held_titles_goes_out_at_once_with_the_latest_title() {
    let (state, temp) = temp_state();
    // A long hold, so a change that is held and one that is not are far apart in time.
    state.set_title_meta_interval_ms(3_000);
    let mut events = state.subscribe_events();
    let block_id = raw_cat(&state, &temp);
    settle(&state, &mut events, &block_id).await;

    // A frame goes out (at once, or when the hold after the last change ends).
    cat_write(&state, &block_id, &osc_title(&spinner_title(0)));
    meta_changes_until(&mut events, &block_id, Duration::from_secs(8), |p| {
        p["title"] == json!(spinner_title(0))
    })
    .await;
    // The next frames are held; the folder changes after them.
    for frame in 1..=6 {
        cat_write(&state, &block_id, &osc_title(&spinner_title(frame)));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let folder = temp.join("elsewhere").to_string_lossy().into_owned();
    cat_write(
        &state,
        &block_id,
        &format!("\u{1b}]7;file://localhost{folder}\u{7}"),
    );
    let folder_written = Instant::now();
    let seen = meta_changes_until(&mut events, &block_id, Duration::from_secs(8), |_| true).await;
    let (at, payload) = seen.first().expect("a meta change");
    assert_eq!(
        payload["cwd"],
        json!(folder),
        "the next change is the folder's: {payload}"
    );
    assert_eq!(
        payload["title"],
        json!(spinner_title(6)),
        "with the latest title"
    );
    assert!(
        at.duration_since(folder_written) < Duration::from_millis(1_500),
        "not held: {:?}",
        at.duration_since(folder_written)
    );

    // Frames after it are held until 3 s after it, then the last one goes out, alone.
    let idle = "Fix the loader | demo | 019b2c3d";
    for frame in 7..=12 {
        cat_write(&state, &block_id, &osc_title(&spinner_title(frame)));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    cat_write(&state, &block_id, &osc_title(idle));
    let seen = meta_changes_until(&mut events, &block_id, Duration::from_secs(8), |p| {
        p["title"] == json!(idle)
    })
    .await;
    let titles: Vec<&Value> = seen.iter().map(|(_, p)| &p["title"]).collect();
    assert_eq!(
        seen.len(),
        1,
        "one broadcast for seven title changes: {titles:?}"
    );
    assert_eq!(seen[0].1["cwd"], json!(folder));
    assert!(
        seen[0].0.duration_since(folder_written) >= Duration::from_millis(2_500),
        "held: {:?}",
        seen[0].0.duration_since(folder_written)
    );

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
