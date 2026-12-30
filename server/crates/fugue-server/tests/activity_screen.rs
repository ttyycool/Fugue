//! The activity pump reads agent blocks' screens (server-state design, rollout step 3): a Claude
//! tab showing "Session paused" is blocked for every client, the detector that fired shows in
//! `block.activity {debug}`, and the configuration's kill switch turns a detector off live.
//!
//! The "agent" is a copy of this test binary named after the agent (the kernel names a process
//! after its executable file, as Claude Code's `2.1.339`), running [`agent_stand_in`]: it draws a
//! captured screen from `fugue-agents/tests/fixtures/screens`, or cycles through frames.
#![cfg(unix)]

use fugue_protocol::{RpcRequest, ServerEvent};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast;

pub fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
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

pub fn temp_state() -> (Arc<ServerState>, PathBuf) {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-screen-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    (ServerState::new(temp.clone(), None), temp)
}

pub fn fixture_screen(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../fugue-agents/tests/fixtures/screens")
        .join(name)
}

/// `dir/<name>`: a copy of this test binary that runs [`agent_stand_in`] drawing `frames`, one
/// every `frame_ms` (cycled when `cycle`, else it stays on the last). Returns the command that
/// starts it.
pub fn agent_command(
    dir: &Path,
    name: &str,
    frames: &[String],
    frame_ms: u64,
    cycle: bool,
) -> Vec<String> {
    let exe = dir.join(name);
    if !exe.exists() {
        std::fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();
    }
    std::fs::write(exe.with_extension("frames"), frames.join("\u{c}")).unwrap();
    std::fs::write(
        exe.with_extension("frame_ms"),
        format!("{frame_ms} {}", if cycle { "cycle" } else { "once" }),
    )
    .unwrap();
    vec![
        exe.to_string_lossy().into_owned(),
        "agent_stand_in".into(),
        "--exact".into(),
        "--ignored".into(),
        "--nocapture".into(),
        "--test-threads=1".into(),
        "-q".into(),
    ]
}

/// Not a test: an agent's TUI stand-in, run by [`agent_command`] as a copy of this binary named
/// after the agent. Draws the frames next to it (`<name>.frames`, form-feed separated) from the
/// top of a cleared screen, one every `<name>.frame_ms`, until killed. Like an agent's TUI it
/// reads raw input (the server names a block's agent only once its terminal UI is open), and
/// Ctrl+C does not stop it.
#[test]
#[ignore]
fn agent_stand_in() {
    let exe = std::env::current_exe().unwrap();
    let Ok(frames) = std::fs::read_to_string(exe.with_extension("frames")) else {
        return;
    };
    unsafe {
        libc::signal(libc::SIGINT, libc::SIG_IGN);
        let mut mode: libc::termios = std::mem::zeroed();
        if libc::tcgetattr(0, &mut mode) == 0 {
            mode.c_lflag &= !(libc::ICANON | libc::ECHO);
            libc::tcsetattr(0, libc::TCSANOW, &mode);
        }
    }
    let timing = std::fs::read_to_string(exe.with_extension("frame_ms")).unwrap_or_default();
    let mut timing = timing.split_whitespace();
    let frame_ms: u64 = timing.next().and_then(|s| s.parse().ok()).unwrap_or(0);
    let cycle = timing.next() == Some("cycle");
    let frames: Vec<&str> = frames.split('\u{c}').collect();
    use std::io::Write;
    let mut out = std::io::stdout();
    let mut index = 0;
    loop {
        let _ = write!(out, "\x1b[2J\x1b[H{}", frames[index]);
        let _ = out.flush();
        index += 1;
        if index == frames.len() {
            if !cycle || frame_ms == 0 {
                break;
            }
            index = 0;
        }
        std::thread::sleep(Duration::from_millis(frame_ms));
    }
    std::thread::sleep(Duration::from_secs(120));
}

pub async fn wait_event(
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
    name: &str,
    pred: impl Fn(&Value) -> bool,
) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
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
            return ev.payload;
        }
        seen.push(format!(
            "{} {}",
            ev.event,
            ev.payload["activity"]["phase"].as_str().unwrap_or("")
        ));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_claude_session_dialog_on_screen_is_blocked_and_the_kill_switch_turns_it_off() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let screen = std::fs::read_to_string(fixture_screen("claude-session-paused.txt")).unwrap();
    let command = agent_command(&temp, "claude", &[screen], 0, false);
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": command, "cols": 140, "rows": 40 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Detected as Claude by its process name; no record at all: the screen alone says it waits.
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "blocked"
    })
    .await;
    let activity = &changed["activity"];
    assert_eq!(activity["agent"], "claude");
    assert_eq!(activity["blocked"]["kind"], "session_dialog");
    assert_eq!(activity["blocked"]["detail"], "session_paused");
    assert_eq!(activity["blocked"]["message"], "Session paused");
    assert_eq!(activity["source"], "screen");
    assert_eq!(changed["window_activity"]["phase"], "blocked");

    // The field diagnosis: which rule decided and which detectors fired.
    let debug = rpc(
        &state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    );
    assert_eq!(debug["inputs"]["rule"], "2c session dialog");
    let fired = debug["inputs"]["screen"]["applied"]["fired"]
        .as_array()
        .unwrap();
    assert!(fired.contains(&json!("session_dialog")), "{debug}");
    assert!(
        debug["inputs"]["screen_reads"].as_u64().unwrap() >= 1,
        "{debug}"
    );

    // Old clients see no new raw record: the screen does not write statuses.
    let block = rpc(&state, "block.inspect", json!({ "block_id": block_id }));
    assert_eq!(block["statuses"], json!({}));

    // Kill switch: the session-dialog detector off, live. The dialog settles away (0.6 s).
    let cfg = rpc(
        &state,
        "server.set_config",
        json!({ "activity": { "disabled_detectors": ["session_dialog"] } }),
    );
    assert_eq!(
        cfg["config"]["activity"]["disabled_detectors"],
        json!(["session_dialog"])
    );
    wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "idle"
    })
    .await;

    // On again: blocked again, with no new output.
    rpc(
        &state,
        "server.set_config",
        json!({ "activity": { "disabled_detectors": [] } }),
    );
    wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "blocked"
    })
    .await;

    // All screen reading off.
    rpc(
        &state,
        "server.set_config",
        json!({ "activity": { "enabled": false } }),
    );
    wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "idle"
    })
    .await;

    rpc(
        &state,
        "session.destroy",
        json!({ "session_id": session["session_id"] }),
    );
    let _ = std::fs::remove_dir_all(&temp);
}

/// A shell is not an agent: its screen is never read, however much it prints.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_plain_shell_screen_is_not_read() {
    let (state, temp) = temp_state();
    let screen = fixture_screen("claude-session-paused.txt");
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/bash", "-c", format!("cat '{}'; sleep 60; true", screen.display())], "cols": 140, "rows": 40 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let debug = rpc(
        &state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    );
    assert_eq!(debug["activity"]["phase"], "idle", "{debug}");
    assert_eq!(debug["inputs"]["screen_reads"], 0, "{debug}");
    rpc(
        &state,
        "session.destroy",
        json!({ "session_id": session["session_id"] }),
    );
    let _ = std::fs::remove_dir_all(&temp);
}

/// Frames of a working Claude Code tab: a conversation, the spinner line with its timer and token
/// count changing every frame, the input box and the status line (~44 rows at 140 columns).
fn claude_working_frames(count: usize) -> Vec<String> {
    let conversation: String = (0..30)
        .map(|i| {
            format!(
                "  ⎿  src/module_{i}.rs: read {} lines, 3 matches for `activity`\n",
                100 + i
            )
        })
        .collect();
    let spinners = ["✻", "✶", "✳", "✢", "·", "✽"];
    (0..count)
        .map(|i| {
            format!(
                "⏺ Reading the sources.\n{conversation}\n{} Thinking… ({}s · ↑ {}.{}k tokens · esc to interrupt)\n\n{}\n❯ \n{}\n  ⏵⏵ bypass permissions on (shift+tab to cycle) · 2 agents\n",
                spinners[i % spinners.len()],
                12 + i / 20,
                1 + i / 10,
                i % 10,
                "─".repeat(138),
                "─".repeat(138),
            )
        })
        .collect()
}

/// The pump with 20 agent blocks streaming (each redrawing its whole screen every 50 ms, as a
/// busy Claude Code tab does): the time the pump spends, as a share of one core. Budget: < 1 %
/// in a release build (design 2.2); a debug build only has to stay under 5 %.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn pump_cost_with_20_streaming_agent_blocks() {
    let (state, temp) = temp_state();
    let command = agent_command(&temp, "claude", &claude_working_frames(24), 50, true);
    let mut sessions = Vec::new();
    for _ in 0..20 {
        sessions.push(rpc(
            &state,
            "session.create",
            json!({ "cwd": temp.to_string_lossy(), "command": command, "cols": 140, "rows": 50 }),
        ));
    }
    let blocks: Vec<String> = sessions
        .iter()
        .map(|s| {
            s["windows"][0]["blocks"][0]["block_id"]
                .as_str()
                .unwrap()
                .to_string()
        })
        .collect();
    // Warm up: every block detected and streaming. On a loaded machine the 20 commands take
    // longer than a fixed pause to start, and a window with nothing streaming measures nothing:
    // wait (up to 20 s) until every block has written, then a little more for detection.
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while std::time::Instant::now() < deadline
        && blocks.iter().any(|b| state.get_block(b).unwrap().snapshot().output_seq == 0)
    {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let reads = |state: &Arc<ServerState>| -> u64 {
        blocks
            .iter()
            .map(|b| state.get_block(b).unwrap().activity_watch().reads())
            .sum()
    };
    let (passes0, busy0) = state.activity_pump_totals().unwrap();
    let reads0 = reads(&state);
    let output0: u64 = blocks
        .iter()
        .map(|b| state.get_block(b).unwrap().snapshot().output_seq)
        .sum();
    let started = std::time::Instant::now();
    tokio::time::sleep(Duration::from_secs(5)).await;
    let elapsed = started.elapsed();
    let (passes1, busy1) = state.activity_pump_totals().unwrap();
    let reads1 = reads(&state);
    let output1: u64 = blocks
        .iter()
        .map(|b| state.get_block(b).unwrap().snapshot().output_seq)
        .sum();

    let share = (busy1 - busy0) as f64 / elapsed.as_nanos() as f64;
    let read_rate = (reads1 - reads0) as f64 / elapsed.as_secs_f64() / blocks.len() as f64;
    let pass_us = (busy1 - busy0) as f64 / (passes1 - passes0).max(1) as f64 / 1000.0;
    let per_read_us = (busy1 - busy0) as f64 / (reads1 - reads0).max(1) as f64 / 1000.0;
    eprintln!(
        "activity pump, 20 streaming agent blocks, {} build: {:.3} % of one core; {} passes ({:.1} µs each), \
         {:.2} screen reads/s per block ({:.0} µs per read incl. publish), {:.0} KB/s of output",
        if cfg!(debug_assertions) { "debug" } else { "release" },
        share * 100.0,
        passes1 - passes0,
        pass_us,
        read_rate,
        per_read_us,
        (output1 - output0) as f64 / 1024.0 / elapsed.as_secs_f64(),
    );
    assert!(output1 > output0, "the blocks did not stream");
    assert!(reads1 > reads0, "the pump read no screen");
    assert!(
        read_rate <= 4.0,
        "more reads than the debounce allows: {read_rate:.2}/s"
    );
    let budget = if cfg!(debug_assertions) { 0.05 } else { 0.01 };
    assert!(share < budget, "pump used {:.3} % of a core", share * 100.0);
    let activity = rpc(&state, "block.activity", json!({ "block_id": blocks[0] }));
    assert_eq!(activity["activity"]["agent"], "claude");

    for s in &sessions {
        rpc(
            &state,
            "session.destroy",
            json!({ "session_id": s["session_id"] }),
        );
    }
    let _ = std::fs::remove_dir_all(&temp);
}

// Cursor (rollout step 4): its CLI reports nothing; the server reads its screen.

/// Cursor CLI 2026.12.04 mid-turn and after it, as read live (`ServerHostedPaneTests`).
fn cursor_screens() -> (String, String) {
    let read = |name: &str| std::fs::read_to_string(fixture_screen(name)).unwrap();
    (
        read("cursor-server-working-20261204.txt"),
        read("cursor-server-idle-20261204.txt"),
    )
}

fn block_of(session: &Value) -> String {
    session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string()
}

/// A Cursor turn: working while its screen says so, done once the finished screen has settled,
/// and the raw `""` record (app cursor-agent) old Fugue and Deck builds read follows it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_cursor_turn_is_read_off_its_screen_and_old_clients_get_a_record() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let (working, idle) = cursor_screens();
    let command = agent_command(&temp, "cursor-agent", &[working, idle], 1500, false);
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": command, "cols": 141, "rows": 52 }),
    );
    let block_id = block_of(&session);

    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "working"
    })
    .await;
    assert_eq!(changed["activity"]["agent"], "cursor");
    assert_eq!(changed["activity"]["source"], "screen");
    let record = &rpc(&state, "block.inspect", json!({ "block_id": block_id }))["statuses"][""];
    assert_eq!(record["state"], 1, "{record}");
    assert_eq!(record["app"], "cursor-agent");

    let done = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] != "working"
    })
    .await;
    assert_eq!(done["activity"]["phase"], "done", "{done}");
    assert_eq!(done["activity"]["seen"], false);
    assert_eq!(done["prev"]["phase"], "working");
    let record = &rpc(
        &state,
        "block.program_status",
        json!({ "block_id": block_id }),
    )["statuses"][""];
    assert_eq!(record["state"], 2, "{record}");
    assert_eq!(record["seen"], false);

    // A client showed it: seen on the activity and on the old clients' record.
    let seen = rpc(&state, "block.mark_seen", json!({ "block_id": block_id }));
    assert_eq!(seen["changed"], true);
    let block = rpc(&state, "block.inspect", json!({ "block_id": block_id }));
    assert_eq!(block["statuses"][""]["seen"], true);
    assert_eq!(block["activity"]["seen"], true);

    rpc(
        &state,
        "session.destroy",
        json!({ "session_id": session["session_id"] }),
    );
    let _ = std::fs::remove_dir_all(&temp);
}

/// Cursor started as `node` with argv[0] `agent` (how its launcher runs it) is found by its argv;
/// its Stop hook ends the turn at once; a hook naming another agent is not this block's.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cursor_under_node_is_found_by_argv_and_its_stop_hook_ends_the_turn() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let (working, idle) = cursor_screens();
    let node = agent_command(&temp, "node", &[working, idle], 30_000, false);
    let script = format!(
        "exec -a /Users/u/.local/bin/agent {} {}",
        node[0],
        node[1..].join(" ")
    );
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/bash", "-c", script], "cols": 141, "rows": 52 }),
    );
    let block_id = block_of(&session);
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "working"
    })
    .await;
    assert_eq!(changed["activity"]["agent"], "cursor");
    let debug = rpc(
        &state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    );
    // Linux names a program by its argv[0].
    assert_eq!(
        debug["inputs"]["process"]["program_name"],
        if cfg!(target_os = "linux") { "agent" } else { "node" },
        "{debug}"
    );
    assert_eq!(
        debug["inputs"]["process"]["argv"][0], "/Users/u/.local/bin/agent",
        "{debug}"
    );

    let other = rpc(
        &state,
        "block.agent_hook",
        json!({ "block_id": block_id, "agent": "claude", "event": "Stop" }),
    );
    assert_eq!(other["handled"], false);
    let hook = rpc(
        &state,
        "block.agent_hook",
        json!({ "block_id": block_id, "agent": "cursor", "event": "Stop" }),
    );
    assert_eq!(hook["handled"], true);
    let done = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] != "working"
    })
    .await;
    assert_eq!(done["activity"]["phase"], "done", "{done}");

    rpc(
        &state,
        "session.destroy",
        json!({ "session_id": session["session_id"] }),
    );
    let _ = std::fs::remove_dir_all(&temp);
}

/// Ctrl+C typed into a working Cursor: its turn ends idle (a cancel, no unread dot), not done.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ctrl_c_makes_a_cursor_turn_end_idle_not_done() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let (working, idle) = cursor_screens();
    let command = agent_command(&temp, "cursor-agent", &[working, idle], 800, false);
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": command, "cols": 141, "rows": 52 }),
    );
    let block_id = block_of(&session);
    wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == "working"
    })
    .await;
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "\u{3}" }),
    );
    let ended = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] != "working"
    })
    .await;
    assert_eq!(ended["activity"]["phase"], "idle", "{ended}");
    assert_eq!(ended["activity"]["seen"], true);
    let record = &rpc(&state, "block.inspect", json!({ "block_id": block_id }))["statuses"][""];
    assert_eq!(record["state"], 0, "{record}");

    rpc(
        &state,
        "session.destroy",
        json!({ "session_id": session["session_id"] }),
    );
    let _ = std::fs::remove_dir_all(&temp);
}
