//! What clients and the agent's own log tell the server about a block's activity (rollout steps
//! 5 and 6): `block.prompt_sent`, `block.acknowledge` and typed input, `block.interrupted` and
//! Ctrl+C, `block.report_activity` with its lease, `restored: true` on creation, and Claude Code's
//! log. Each one's effect is checked on `block.activity_changed`.
#![cfg(unix)]

use fugue_protocol::{RpcRequest, ServerEvent};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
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
    let temp = PathBuf::from(format!("/tmp/fg-hints-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    (ServerState::new(temp.clone(), None), temp)
}

fn first_block(session: &Value) -> String {
    session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string()
}

fn new_cat_session(state: &Arc<ServerState>, temp: &Path, extra: Value) -> Value {
    let mut params =
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"], "cols": 80, "rows": 24 });
    if let (Some(p), Some(e)) = (params.as_object_mut(), extra.as_object()) {
        p.extend(e.clone());
    }
    rpc(state, "session.create", params)
}

/// Events for `block_id` until one named `name` satisfies `pred`.
async fn wait_event(
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
    name: &str,
    pred: impl Fn(&Value) -> bool,
) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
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
        if ev.event == "block.activity_changed" {
            seen.push(ev.payload["activity"]["phase"].clone());
        }
    }
}

async fn wait_phase(
    events: &mut broadcast::Receiver<ServerEvent>,
    block_id: &str,
    phase: &str,
) -> Value {
    wait_event(events, block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == phase
    })
    .await
}

/// An OSC 7501 report written through `cat`, which writes back what is typed.
fn cat_report(state: &Arc<ServerState>, block_id: &str, osc: &str) {
    rpc(
        state,
        "block.write",
        json!({ "block_id": block_id, "data": format!("\u{1b}]7501;{osc}\u{7}\n") }),
    );
}

fn activity(state: &Arc<ServerState>, block_id: &str) -> Value {
    rpc(
        state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    )
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_server_lists_the_hint_features() {
    let (state, temp) = temp_state();
    let version = rpc(&state, "server.version", json!({}));
    assert_eq!(version["protocol"], json!(1));
    let features = version["features"].as_array().unwrap();
    for f in [
        "activity.v1",
        "activity.prompt_sent",
        "activity.report",
        "activity.ack",
        "activity.interrupt",
        "activity.restored",
        "activity.agent_hook",
    ] {
        assert!(features.contains(&json!(f)), "{f} missing: {features:?}");
    }
    let info = rpc(&state, "server.info", json!({}));
    assert_eq!(info["features"], version["features"]);
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_sent_prompt_holds_working_until_the_agent_takes_it() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let block_id = first_block(&new_cat_session(&state, &temp, json!({})));

    cat_report(&state, &block_id, "state=done:app=claude-code");
    wait_phase(&mut events, &block_id, "done").await;

    // Deck is about to type a prompt: working at once, the held prompt named.
    let sent = rpc(
        &state,
        "block.prompt_sent",
        json!({ "block_id": block_id, "prompt_id": "p1", "client": "deck", "text": "fix the bug" }),
    );
    assert_eq!(sent["accepted"], json!(true));
    assert_eq!(sent["prompt_id"], json!("p1"));
    let changed = wait_phase(&mut events, &block_id, "working").await;
    assert_eq!(changed["prev"]["phase"], json!("done"));
    assert_eq!(
        changed["activity"]["working"]["sub"],
        json!("pending_prompt")
    );
    assert_eq!(changed["activity"]["source"], json!("hint"));
    assert_eq!(
        changed["activity"]["prompt_pending"]["prompt_id"],
        json!("p1")
    );
    assert_eq!(
        changed["activity"]["prompt_pending"]["client"],
        json!("deck")
    );
    let held_since = changed["activity"]["since_ms"].clone();
    let debug = activity(&state, &block_id);
    assert_eq!(
        debug["inputs"]["hints"]["prompt_sha256"]
            .as_str()
            .map(str::len),
        Some(64),
        "the text is hashed for the log check: {debug}"
    );

    // The agent takes it: its own working report ends the hold; the time runs from the prompt.
    cat_report(&state, &block_id, "state=working:app=claude-code");
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["working"]["sub"] == "turn"
    })
    .await;
    assert!(changed["activity"].get("prompt_pending").is_none());
    assert_eq!(changed["activity"]["source"], json!("native"));
    assert_eq!(changed["activity"]["since_ms"], held_since);

    // A block that exited does not take a prompt. (Ctrl+C ends the stand-in: it reads raw
    // input, where Ctrl+D is a byte like any other.)
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "\u{3}" }),
    );
    wait_event(&mut events, &block_id, "terminal.child_exited", |_| true).await;
    let late = rpc(
        &state,
        "block.prompt_sent",
        json!({ "block_id": block_id, "prompt_id": "p2", "client": "deck" }),
    );
    assert_eq!(late["accepted"], json!(false));
    assert!(call(
        &state,
        "block.prompt_sent",
        json!({ "block_id": "block-nope" })
    )
    .is_err());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn acknowledge_and_typing_end_a_done_but_terminal_replies_do_not() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let block_id = first_block(&new_cat_session(&state, &temp, json!({})));

    cat_report(
        &state,
        &block_id,
        "state=done:app=claude-code:msg=RmluaXNoZWQ",
    );
    let changed = wait_phase(&mut events, &block_id, "done").await;
    assert_eq!(changed["activity"]["seen"], json!(false));

    // `block.acknowledge` (Fugue: a click in the pane): idle and seen; the raw done record goes
    // too, so no client brings it back.
    let ack = rpc(&state, "block.acknowledge", json!({ "block_id": block_id }));
    assert_eq!(ack["changed"], json!(true));
    let changed = wait_phase(&mut events, &block_id, "idle").await;
    assert_eq!(changed["prev"]["phase"], json!("done"));
    assert_eq!(changed["activity"]["seen"], json!(true));
    assert_eq!(changed["window_activity"]["seen"], json!(true));
    let snap = rpc(&state, "block.inspect", json!({ "block_id": block_id }));
    assert!(
        snap["statuses"].as_object().unwrap().is_empty(),
        "raw done dropped: {snap}"
    );
    let again = rpc(&state, "block.acknowledge", json!({ "block_id": block_id }));
    assert_eq!(again["changed"], json!(false));

    // A terminal's reply (a cursor position report) is not the user: the done stays.
    cat_report(&state, &block_id, "state=done:app=claude-code");
    wait_phase(&mut events, &block_id, "done").await;
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "\u{1b}[12;40R\u{1b}[I" }),
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(
        activity(&state, &block_id)["activity"]["phase"],
        json!("done")
    );

    // Typing is: idle.
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "x" }),
    );
    let changed = wait_phase(&mut events, &block_id, "idle").await;
    assert_eq!(changed["prev"]["phase"], json!("done"));

    // An error is acknowledged the same way.
    cat_report(&state, &block_id, "state=error:app=claude-code:msg=Ym9vbQ");
    let changed = wait_phase(&mut events, &block_id, "error").await;
    assert_eq!(changed["activity"]["error"], json!("boom"));
    rpc(&state, "block.acknowledge", json!({ "block_id": block_id }));
    wait_phase(&mut events, &block_id, "idle").await;

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

/// Claude Code is done beside a shell it left running, and the user types: that drops its done
/// report, and the shell's own, all there is then, is no turn of the agent's.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn typing_beside_a_shell_left_running_begins_no_turn() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let block_id = first_block(&new_cat_session(&state, &temp, json!({})));
    let rests = |a: &Value| (a["working"]["sub"].clone(), a["background"]["phase"].clone(), a["own_turn"].clone(), a["phase"].clone());
    let resting = (json!("background_only"), json!("turn_ended"), json!(1), json!("working"));

    cat_report(&state, &block_id, "state=working:app=claude-code");
    wait_phase(&mut events, &block_id, "working").await;
    cat_report(&state, &block_id, "state=working:app=claude-code:id=b1:title=c2xlZXA");
    cat_report(&state, &block_id, "state=done:app=claude-code");
    let snapshot = || rpc(&state, "block.inspect", json!({ "block_id": block_id }));
    for _ in 0..100 {
        if snapshot()["statuses"][""]["state"] == json!(2) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(rests(&activity(&state, &block_id)["activity"]), resting);

    rpc(&state, "block.write", json!({ "block_id": block_id, "data": "x" }));
    let statuses = snapshot()["statuses"].clone();
    assert_eq!(statuses.as_object().unwrap().keys().collect::<Vec<_>>(), ["b1"], "{statuses}");
    assert_eq!(rests(&activity(&state, &block_id)["activity"]), resting);

    // The shell is over and wakes it: that is a turn.
    cat_report(&state, &block_id, "state=clear:id=b1");
    cat_report(&state, &block_id, "state=working:app=claude-code");
    let mut woken = Value::Null;
    for _ in 0..100 {
        woken = activity(&state, &block_id)["activity"].clone();
        if woken["own_turn"] == json!(2) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!((&woken["working"]["sub"], &woken["own_turn"]), (&json!("turn"), &json!(2)), "{woken}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_interrupt_ends_a_held_prompt() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    // A program that ignores SIGINT, so Ctrl+C does not end it; it says when it does (its title).
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh", "-c", "trap '' INT; printf '\\033]0;ready\\007'; exec cat"], "cols": 80, "rows": 24 }),
    );
    let block_id = first_block(&session);
    wait_event(&mut events, &block_id, "block.meta_changed", |p| {
        p["title"] == "ready"
    })
    .await;

    rpc(
        &state,
        "block.prompt_sent",
        json!({ "block_id": block_id, "prompt_id": "p1", "client": "deck" }),
    );
    wait_phase(&mut events, &block_id, "working").await;
    // Deck interrupted an app-server turn.
    let out = rpc(&state, "block.interrupted", json!({ "block_id": block_id }));
    assert_eq!(out["changed"], json!(true));
    let changed = wait_phase(&mut events, &block_id, "idle").await;
    assert_eq!(changed["prev"]["phase"], json!("working"));
    assert!(changed["activity"].get("prompt_pending").is_none());

    // Ctrl+C typed into the terminal.
    rpc(
        &state,
        "block.prompt_sent",
        json!({ "block_id": block_id, "prompt_id": "p2", "client": "deck" }),
    );
    wait_phase(&mut events, &block_id, "working").await;
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "\u{3}" }),
    );
    wait_phase(&mut events, &block_id, "idle").await;

    // The kitty keyboard encoding of Ctrl+C too.
    rpc(
        &state,
        "block.prompt_sent",
        json!({ "block_id": block_id, "prompt_id": "p3", "client": "deck" }),
    );
    wait_phase(&mut events, &block_id, "working").await;
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "\u{1b}[99;5u" }),
    );
    wait_phase(&mut events, &block_id, "idle").await;

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_app_server_report_drives_its_tab_while_its_lease_holds() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let block_id = first_block(&new_cat_session(&state, &temp, json!({})));
    let report = |phase: &str, extra: Value| {
        let mut p = json!({
            "block_id": block_id, "source": "app_server", "provider": "codex",
            "thread_id": "th1", "turn_id": "tu1", "phase": phase, "lease_ms": 30000,
        });
        p.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        rpc(&state, "block.report_activity", p)
    };

    let out = report("working", json!({}));
    assert_eq!(out["accepted"], json!(true));
    assert_eq!(out["lease_ms"], json!(30000));
    let changed = wait_phase(&mut events, &block_id, "working").await;
    assert_eq!(changed["activity"]["source"], json!("app_server"));
    assert_eq!(changed["activity"]["turn"], json!(1));

    report("blocked", json!({ "blocked_kind": "approval" }));
    let changed = wait_phase(&mut events, &block_id, "blocked").await;
    assert_eq!(changed["activity"]["blocked"]["kind"], json!("approval"));
    assert_eq!(changed["activity"]["seen"], json!(false));

    report("done", json!({}));
    let changed = wait_phase(&mut events, &block_id, "done").await;
    assert_eq!(changed["activity"]["turn"], json!(1));
    // A lease refresh of the same done changes nothing.
    let rev = activity(&state, &block_id)["activity"]["rev"].clone();
    report("done", json!({}));
    assert_eq!(activity(&state, &block_id)["activity"]["rev"], rev);
    rpc(&state, "block.acknowledge", json!({ "block_id": block_id }));
    wait_phase(&mut events, &block_id, "idle").await;

    // A short lease lapses (the client went away): back to what the terminal reports.
    report("working", json!({ "turn_id": "tu2", "lease_ms": 1000 }));
    wait_phase(&mut events, &block_id, "working").await;
    let changed = wait_phase(&mut events, &block_id, "idle").await;
    assert_eq!(changed["prev"]["phase"], json!("working"));

    // Bad reports are refused.
    let bad = call(
        &state,
        "block.report_activity",
        json!({ "block_id": block_id, "source": "app_server", "thread_id": "t", "phase": "busy" }),
    );
    assert!(bad.is_err());
    let bad = call(
        &state,
        "block.report_activity",
        json!({ "block_id": block_id, "source": "screen", "thread_id": "t", "phase": "working" }),
    );
    assert!(bad.is_err());
    let bad = call(
        &state,
        "block.report_activity",
        json!({ "block_id": block_id, "phase": "working" }),
    );
    assert!(bad.is_err(), "thread_id is required");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_restored_blocks_first_quick_done_is_not_news() {
    let (state, temp) = temp_state();
    let mut events = state.subscribe_events();
    let session = new_cat_session(&state, &temp, json!({ "restored": true }));
    let block_id = first_block(&session);
    assert_eq!(
        activity(&state, &block_id)["inputs"]["restored"],
        json!(true)
    );

    // The restored agent says its last session's state while it starts: no done, no dot.
    cat_report(&state, &block_id, "state=working:app=claude-code");
    wait_phase(&mut events, &block_id, "working").await;
    cat_report(&state, &block_id, "state=done:app=claude-code");
    let changed = wait_phase(&mut events, &block_id, "idle").await;
    assert_eq!(changed["activity"]["seen"], json!(true));

    // Real work after that: its done counts.
    cat_report(&state, &block_id, "state=working:app=claude-code");
    wait_phase(&mut events, &block_id, "working").await;
    tokio::time::sleep(Duration::from_millis(2100)).await;
    cat_report(&state, &block_id, "state=done:app=claude-code");
    let changed = wait_phase(&mut events, &block_id, "done").await;
    assert_eq!(changed["activity"]["seen"], json!(false));

    // window.new and block.split take the flag too; a block made without it is not restored.
    let window = rpc(
        &state,
        "window.new",
        json!({ "session_id": session["session_id"], "cwd": temp.to_string_lossy(), "command": ["/bin/cat"], "restored": true }),
    );
    let window_block = window["block_id"].as_str().unwrap().to_string();
    assert_eq!(
        activity(&state, &window_block)["inputs"]["restored"],
        json!(true)
    );
    let split = rpc(
        &state,
        "block.split",
        json!({ "block_id": window_block, "command": ["/bin/cat"], "restored": true }),
    );
    let split_block = split["block_id"].as_str().unwrap().to_string();
    assert_eq!(
        activity(&state, &split_block)["inputs"]["restored"],
        json!(true)
    );
    let plain = rpc(
        &state,
        "block.split",
        json!({ "block_id": window_block, "command": ["/bin/cat"] }),
    );
    let plain_block = plain["block_id"].as_str().unwrap().to_string();
    assert_eq!(
        activity(&state, &plain_block)["inputs"]["restored"],
        json!(false)
    );

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

fn append(path: &Path, records: &[Value]) {
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .unwrap();
    for r in records {
        writeln!(f, "{r}").unwrap();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn claude_codes_log_tells_a_question_and_a_failed_request() {
    let (state, temp) = temp_state();
    // The log tail reads `.claude` under this home (every test of this binary sees the same one;
    // only this test's block runs as Claude Code with a registered session).
    let home = temp.join("home");
    std::env::set_var("FUGUE_AGENT_HOME", &home);
    // Its processes keep Claude Code's files in `<home>/.claude`, whatever the test runner's own
    // `CLAUDE_CONFIG_DIR` is (each process is looked up in its own config folder).
    std::env::remove_var("CLAUDE_CONFIG_DIR");
    let mut events = state.subscribe_events();
    let block_id = first_block(&new_cat_session(&state, &temp, json!({})));
    let pid = rpc(&state, "block.inspect", json!({ "block_id": block_id }))["pid"]
        .as_i64()
        .unwrap();

    // Claude Code registered its session for its process; its log is in the project dir.
    std::fs::create_dir_all(home.join(".claude/sessions")).unwrap();
    std::fs::write(
        home.join(format!(".claude/sessions/{pid}.json")),
        json!({ "sessionId": "s-test", "cwd": "/work/demo" }).to_string(),
    )
    .unwrap();
    let project = home.join(".claude/projects/-work-demo");
    std::fs::create_dir_all(&project).unwrap();
    let log = project.join("s-test.jsonl");
    append(
        &log,
        &[
            json!({"type": "user", "isSidechain": false, "message": {"role": "user", "content": "earlier"}}),
            json!({"type": "assistant", "isSidechain": false, "message": {"id": "m0", "stop_reason": "end_turn", "content": [{"type": "text", "text": "ok"}]}}),
        ],
    );

    // Claude Code reports working (it does all through AskUserQuestion).
    cat_report(&state, &block_id, "state=working:app=claude-code");
    wait_phase(&mut events, &block_id, "working").await;

    // It asks: blocked (question) even though it reports working.
    append(
        &log,
        &[
            json!({"type": "user", "isSidechain": false, "message": {"role": "user", "content": "pick a colour"}}),
            json!({"type": "assistant", "isSidechain": false, "message": {"id": "m1", "stop_reason": "tool_use", "content": [
              {"type": "tool_use", "id": "toolu_1", "name": "AskUserQuestion", "input": {"questions": [
                  {"question": "Which colour?", "header": "Colour", "options": [{"label": "Red"}, {"label": "Blue"}], "multiSelect": false}]}}]}}),
        ],
    );
    let changed = wait_phase(&mut events, &block_id, "blocked").await;
    assert_eq!(changed["activity"]["blocked"]["kind"], json!("question"));
    assert_eq!(
        changed["activity"]["blocked"]["detail"],
        json!("ask_user_question")
    );
    assert_eq!(
        changed["activity"]["blocked"]["message"],
        json!("Which colour?")
    );
    assert_eq!(changed["activity"]["source"], json!("log"));
    assert_eq!(changed["prev"]["phase"], json!("working"));
    let debug = activity(&state, &block_id);
    assert_eq!(debug["inputs"]["rule"], json!("2d log question"), "{debug}");

    // Answered: working again.
    append(
        &log,
        &[
            json!({"type": "user", "isSidechain": false, "toolUseResult": {}, "message": {"role": "user", "content": [
            {"type": "tool_result", "tool_use_id": "toolu_1", "content": "Red"}]}}),
        ],
    );
    let changed = wait_phase(&mut events, &block_id, "working").await;
    assert_eq!(changed["activity"]["source"], json!("native"));

    // The turn ends on a failed request while Claude Code says it is idle: error, with its line.
    cat_report(&state, &block_id, "state=idle:app=claude-code");
    wait_phase(&mut events, &block_id, "idle").await;
    append(
        &log,
        &[
            json!({"type": "assistant", "isSidechain": false, "isApiErrorMessage": true, "message": {"id": "m2", "model": "<synthetic>", "stop_reason": "stop_sequence", "content": [
            {"type": "text", "text": "API Error: 529 Overloaded"}]}}),
        ],
    );
    let changed = wait_phase(&mut events, &block_id, "error").await;
    assert_eq!(
        changed["activity"]["error"],
        json!("API Error: 529 Overloaded")
    );
    assert_eq!(changed["activity"]["group"], json!("failed"));

    // The user types: acknowledged.
    rpc(
        &state,
        "block.write",
        json!({ "block_id": block_id, "data": "y" }),
    );
    wait_phase(&mut events, &block_id, "idle").await;

    std::env::remove_var("FUGUE_AGENT_HOME");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
