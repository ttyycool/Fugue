//! Relays the Mac app starts reach the server (`relay.note`, feature `relay.v1`) and join the Web
//! Shell's own: the tree's `relays` names both panes' partner, the page's Return Findings works
//! for them, and every relay kept (the app's or a page's) goes to clients as `relay.noted`.
//! The agents are stubs on a temporary PATH; no real agent runs.
#![cfg(unix)]

use fugue_feishu::web_terminal::page_id;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::Duration;

fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(format!("{:?}", resp.error))
    }
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    call(state, method, params).unwrap_or_else(|e| panic!("{method} failed: {e}"))
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

async fn nav_post(base: &str, page: &str, token: &str, body: Value) -> (u16, Value) {
    let resp = http().post(format!("{base}/s/{page}/nav")).header("X-Fugue-Token", token).json(&body).send().await.unwrap();
    let status = resp.status().as_u16();
    (status, resp.json().await.unwrap_or(Value::Null))
}

async fn nav_tree(base: &str, page: &str, token: &str) -> Value {
    let tree: Value = http().get(format!("{base}/s/{page}/nav")).header("X-Fugue-Token", token).send().await.unwrap().json().await.unwrap();
    tree["tree"].clone()
}

/// The next `relay.noted` event's (session, payload).
async fn next_noted(events: &mut tokio::sync::broadcast::Receiver<fugue_protocol::ServerEvent>) -> (Option<String>, Value) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let event = tokio::time::timeout_at(deadline, events.recv()).await.expect("no relay.noted").expect("events closed");
        if event.event == "relay.noted" {
            return (event.session_id, event.payload);
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_apps_relays_join_the_web_shells_and_every_relay_reaches_clients() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-rn-{short}"));
    let home = root.join("home");
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    for agent in ["claude", "codex"] {
        let stub = bin.join(agent);
        let script = format!(
            "#!/bin/sh\ncase \"$1\" in --version|-v|version) echo 1.0.0; exit 0;; esac\nprintf 'FAKE-{agent}[%s]\\n' \"$*\" | head -c 60; echo\nwhile :; do sleep 1; done\n"
        );
        std::fs::write(&stub, script).unwrap();
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));
    std::env::set_var("ZDOTDIR", &home);
    std::env::set_var("HISTFILE", "/dev/null");

    let state = ServerState::new(root.join("state"), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    state.start_http_listener().await.unwrap();
    let base = state.http_base_url().unwrap();
    let features = rpc(&state, "server.info", json!({}))["features"].clone();
    assert!(features.as_array().unwrap().contains(&json!("relay.v1")), "{features}");

    let cwd = root.to_string_lossy().to_string();
    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": cwd, "command": ["/bin/sh"] }));
    let session_id = session["session_id"].as_str().unwrap().to_string();
    let a = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let b = rpc(&state, "block.split", json!({ "block_id": a, "direction": "right", "cwd": cwd, "command": ["/bin/sh"] }))["block_id"].as_str().unwrap().to_string();
    let (page_a, page_b) = (page_id(&a), page_id(&b));
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let resp = http().get(&url).send().await.unwrap();
    let set_cookie = resp.headers().get("set-cookie").and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
    let owner = set_cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap_or_default();
    assert!(!owner.is_empty());
    assert_eq!(nav_tree(&base, &page_a, &owner).await["relays"], json!({}));

    // The app relays from A (Claude Code) to B: its record, with the pane ids as bare UUIDs.
    let mut events = state.subscribe_events();
    let id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let bare = |block: &str| block.trim_start_matches("block:").to_string();
    let record = json!({
        "id": id, "timestamp": "2026-12-14T08:00:00.000Z",
        "sourceBlockId": bare(&a), "targetBlockId": bare(&b),
        "sourceAgentLabel": "Claude Code", "targetHarness": "codex", "role": "reviewAndTest",
        "disposition": "splitRight", "customInstruction": "check the parser", "packetPath": ".fugue/relay/handoff-1-abc.md",
    });
    let kept = rpc(&state, "relay.note", record.clone());
    assert_eq!((kept["sourceBlockId"].as_str(), kept["targetBlockId"].as_str()), (Some(a.as_str()), Some(b.as_str())), "{kept}");
    assert_eq!(kept["id"].as_str().map(str::to_uppercase), Some(id.clone()));
    let (noted_session, noted) = next_noted(&mut events).await;
    assert_eq!(noted_session.as_deref(), Some(session_id.as_str()));
    assert_eq!(noted, kept);

    // The page sees the partners, and the same record again replaces the first.
    let relays = nav_tree(&base, &page_a, &owner).await["relays"].clone();
    assert_eq!((relays[&page_a].as_str(), relays[&page_b].as_str()), (Some(page_b.as_str()), Some(page_a.as_str())), "{relays}");
    rpc(&state, "relay.note", record.clone());
    assert_eq!(next_noted(&mut events).await.1["id"], kept["id"]);
    let listed = rpc(&state, "relay.list", json!({ "session_id": session_id }))["relays"].clone();
    assert_eq!(listed.as_array().map(Vec::len), Some(1), "{listed}");
    assert_eq!(listed[0]["role"], json!("reviewAndTest"));
    assert_eq!(rpc(&state, "relay.list", json!({ "session_id": "session:nope" }))["relays"], json!([]));

    // Unknown panes and malformed records are refused.
    let mut gone = record.clone();
    gone["targetBlockId"] = json!(uuid::Uuid::new_v4().to_string());
    assert!(call(&state, "relay.note", gone).unwrap_err().contains("block not found"));
    let mut bad = record.clone();
    bad["targetHarness"] = json!("nobody");
    assert!(call(&state, "relay.note", bad).unwrap_err().contains("invalid relay record"));

    // Return Findings from B on the page: A runs a shell, and the record's label (a display name)
    // names no agent the app's parser reads, so A gets the default target's (Codex's) command line
    // with the findings prompt, as in the app.
    let (status, body) = nav_post(&base, &page_b, &owner, json!({ "action": "relayReturn", "pane": page_b })).await;
    assert_eq!((status, body["focusPane"].as_str()), (200, Some(page_a.as_str())), "{body}");
    let mut typed = String::new();
    for _ in 0..200 {
        typed = rpc(&state, "block.capture", json!({ "block_id": a }))["output"].as_str().unwrap_or("").replace('\n', "");
        if typed.contains("FAKE-codex[") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(typed.contains("FAKE-codex[") && typed.contains("Apply the review findings"), "{typed}");

    // The page's own relay (the return) reached clients too: the app takes it from the event.
    let (noted_session, noted) = next_noted(&mut events).await;
    assert_eq!(noted_session.as_deref(), Some(session_id.as_str()));
    assert_eq!((noted["sourceBlockId"].as_str(), noted["targetBlockId"].as_str()), (Some(b.as_str()), Some(a.as_str())), "{noted}");
    assert_eq!((noted["role"].as_str(), noted["disposition"].as_str()), (Some("continueTask"), Some("siblingPane")));
    let listed = rpc(&state, "relay.list", json!({}))["relays"].clone();
    assert_eq!(listed.as_array().map(Vec::len), Some(2), "{listed}");
    assert_eq!(listed[0]["id"], noted["id"], "newest first");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
