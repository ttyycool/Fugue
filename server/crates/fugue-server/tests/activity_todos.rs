//! An agent's to-do list (`activity.todos`) end to end: Claude Code's log tail reads a
//! `TodoWrite`, the block's activity carries the list, `block.activity_changed` says the list
//! changed and what its progress was, and `block.todos` returns the list with the history of its
//! items' status changes. Antigravity's `update_steps`, read from the transcript of the
//! conversation whose presence lock the process holds, reaches the activity the same way.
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
    let temp = PathBuf::from(format!("/tmp/fg-todos-{short_id}"));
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

/// An OSC 7501 report written through `cat`, which writes back what is typed.
fn cat_report(state: &Arc<ServerState>, block_id: &str, osc: &str) {
    rpc(
        state,
        "block.write",
        json!({ "block_id": block_id, "data": format!("\u{1b}]7501;{osc}\u{7}\n") }),
    );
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

fn todo_write(id: &str, todos: &[(&str, &str)]) -> Value {
    json!({"type": "assistant", "isSidechain": false, "message": {"id": format!("m-{id}"), "stop_reason": "tool_use",
        "content": [{"type": "tool_use", "id": id, "name": "TodoWrite", "input": {"todos":
            todos.iter().map(|(c, s)| json!({"content": c, "status": s, "activeForm": format!("Doing: {c}")})).collect::<Vec<_>>()}}]}})
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn claude_codes_todo_list_reaches_the_activity_and_block_todos() {
    let (state, temp) = temp_state();
    let version = rpc(&state, "server.version", json!({}));
    assert!(
        version["features"]
            .as_array()
            .unwrap()
            .contains(&json!("activity.todos")),
        "{version}"
    );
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
    let shell = rpc(&state, "block.todos", json!({ "block_id": block_id }));
    assert_eq!(shell["supported"], json!(false), "{shell}");
    assert!(shell.get("todos").is_none());

    std::fs::create_dir_all(home.join(".claude/sessions")).unwrap();
    std::fs::write(
        home.join(format!(".claude/sessions/{pid}.json")),
        json!({ "sessionId": "s-todos", "cwd": "/work/todos" }).to_string(),
    )
    .unwrap();
    let project = home.join(".claude/projects/-work-todos");
    std::fs::create_dir_all(&project).unwrap();
    let log = project.join("s-todos.jsonl");
    append(
        &log,
        &[
            json!({"type": "user", "isSidechain": false, "message": {"role": "user", "content": "do three things"}}),
            todo_write(
                "toolu_1",
                &[
                    ("One", "in_progress"),
                    ("Two", "pending"),
                    ("Three", "pending"),
                ],
            ),
        ],
    );
    // The block runs Claude Code once it reports as Claude Code.
    cat_report(&state, &block_id, "state=working:app=claude-code");
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["todos"]["total"] == json!(3)
    })
    .await;
    assert_eq!(changed["todos_changed"], json!(true));
    assert_eq!(
        changed["activity"]["todos"]["source"],
        json!("claude_todowrite")
    );
    assert_eq!(changed["activity"]["todos"]["current"], json!("Doing: One"));
    assert_eq!(changed["activity"]["todos"]["done"], json!(0));

    append(
        &log,
        &[todo_write(
            "toolu_2",
            &[
                ("One", "completed"),
                ("Two", "in_progress"),
                ("Three", "pending"),
            ],
        )],
    );
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["todos"]["done"] == json!(1)
    })
    .await;
    assert_eq!(changed["todos_changed"], json!(true));
    assert_eq!(changed["prev"]["todos"], json!({"done": 0, "total": 3}));
    assert_eq!(
        changed["activity"]["phase"],
        json!("working"),
        "a list change alone keeps the phase"
    );

    let todos = rpc(&state, "block.todos", json!({ "block_id": block_id }));
    assert_eq!(todos["supported"], json!(true));
    assert_eq!(todos["agent"], json!("claude"));
    assert_eq!(todos["todos"]["items"][0]["status"], json!("completed"));
    let history = todos["history"].as_array().unwrap();
    assert_eq!(history.len(), 2, "{todos}");
    assert_eq!(history[0]["text"], json!("One"));
    assert_eq!(history[0]["from"], json!("in_progress"));
    assert_eq!(history[0]["to"], json!("completed"));

    // A phase change without a list change does not say the list changed.
    cat_report(&state, &block_id, "state=done:app=claude-code");
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["phase"] == json!("done")
    })
    .await;
    assert!(changed.get("todos_changed").is_none(), "{changed}");
    assert_eq!(
        changed["activity"]["todos"]["done"],
        json!(1),
        "the list stays after the turn"
    );

    std::env::remove_var("FUGUE_AGENT_HOME");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}

fn agy_steps(step_index: u64, steps: Value) -> Value {
    json!({"step_index": step_index, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
           "created_at": "2026-12-19T08:00:00Z",
           "tool_calls": [{"name": "view_file", "args": {"AbsolutePath": "/work/demo/a.go"}},
                          {"name": "update_steps", "args": {"steps": steps}}]})
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_antigravity_blocks_steps_reach_the_activity_and_follow_the_transcript() {
    let (state, temp) = temp_state();
    let data = temp.join("home/.gemini/antigravity-cli");
    let conversation = "6f1c2d3e-4a5b-4c6d-8e7f-0a1b2c3d4e5f";
    std::fs::create_dir_all(data.join("presence")).unwrap();
    let lock = data.join(format!("presence/{conversation}.lock"));
    std::fs::write(&lock, "").unwrap();
    let logs = data.join(format!("brain/{conversation}/.system_generated/logs"));
    std::fs::create_dir_all(&logs).unwrap();
    let transcript = logs.join("transcript_full.jsonl");
    append(
        &transcript,
        &[
            json!({"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
                   "content": "<USER_REQUEST>\ntidy the loader\n</USER_REQUEST>"}),
            agy_steps(
                1,
                json!([{"status": "in_progress", "title": "Read the loader"},
                       {"title": "Split the parser"},
                       {"status": "pending", "title": "Run the tests"}]),
            ),
        ],
    );
    // A stand-in named `agy` (sleep, not the real CLI) that reads its input raw, as agy's terminal
    // UI does, and holds the conversation's presence lock open, as agy does.
    let bin = temp.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let agy = bin.join("agy");
    std::os::unix::fs::symlink("/bin/sleep", &agy).unwrap();
    let mut events = state.subscribe_events();
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "cols": 80, "rows": 24, "command": [
            "/bin/sh", "-c", "exec 3<\"$1\"; stty -icanon -echo; exec \"$0\" 3600",
            agy.to_string_lossy(), lock.to_string_lossy()] }),
    );
    let block_id = first_block(&session);

    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["todos"]["total"] == json!(3)
    })
    .await;
    assert_eq!(changed["activity"]["agent"], json!("agy"), "{changed}");
    assert_eq!(changed["todos_changed"], json!(true));
    let todos = &changed["activity"]["todos"];
    assert_eq!(todos["source"], json!("agy_steps"));
    assert_eq!(todos["done"], json!(0));
    assert_eq!(todos["current"], json!("Read the loader"));
    assert_eq!(todos["items"][1]["status"], json!("pending"));

    // The next update, as the compact transcript writes it (steps as a JSON string), is followed.
    append(
        &transcript,
        &[agy_steps(
            2,
            json!(r#"[{"status":"done","title":"Read the loader"},{"status":"in_progress","title":"Split the parser"},{"status":"skipped","title":"Run the tests"}]"#),
        )],
    );
    let changed = wait_event(&mut events, &block_id, "block.activity_changed", |p| {
        p["activity"]["todos"]["done"] == json!(1)
    })
    .await;
    assert_eq!(changed["todos_changed"], json!(true));
    assert_eq!(changed["prev"]["todos"], json!({"done": 0, "total": 3}));
    assert_eq!(changed["activity"]["todos"]["total"], json!(2), "a skipped step is cancelled");
    assert_eq!(
        changed["activity"]["todos"]["current"],
        json!("Split the parser")
    );

    let todos = rpc(&state, "block.todos", json!({ "block_id": block_id }));
    assert_eq!(todos["supported"], json!(true), "{todos}");
    assert_eq!(todos["agent"], json!("agy"));
    assert_eq!(todos["history"].as_array().unwrap().len(), 3, "{todos}");
    let activity = rpc(
        &state,
        "block.activity",
        json!({ "block_id": block_id, "debug": true }),
    );
    assert_eq!(activity["activity"]["todos"]["done"], json!(1), "{activity}");
    assert_eq!(activity["inputs"]["todos"]["items"], json!(3), "{activity}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
