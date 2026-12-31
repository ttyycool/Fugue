//! The Web Shell's Feishu menu items and the rest of Relay to Agent, on a scratch server:
//! - Bind to Feishu Group (a chat, New Group), Unbind from Feishu Group, Bind & Stream to Feishu
//!   and Unbind from Feishu, for owner pages only (a Feishu link's page gets neither the state
//!   nor the actions). Feishu is the bridge's recording fake, so nothing reaches Feishu.
//! - Return Findings to the relay partner (same tab and another tab) and Compare Claude Code &
//!   Codex Side-by-Side. The agents are stubs on a temporary PATH; no real agent runs.
#![cfg(unix)]

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_feishu::im::FeishuDiscoveredChat;
use fugue_feishu::web_terminal::page_id;
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::Duration;

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

fn cookie_value(resp: &reqwest::Response) -> String {
    let set_cookie = resp.headers().get("set-cookie").and_then(|v| v.to_str().ok()).unwrap_or("");
    set_cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap_or_default()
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

async fn wait_capture(state: &Arc<ServerState>, block: &str, needle: &str) {
    for _ in 0..200 {
        let out = rpc(state, "block.capture", json!({ "block_id": block }));
        if out["output"].as_str().unwrap_or("").contains(needle) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let out = rpc(state, "block.capture", json!({ "block_id": block }));
    panic!("{needle} never reached {block}: {}", out["output"].as_str().unwrap_or(""));
}

fn window_blocks(state: &Arc<ServerState>, session: &str, block: &str) -> Vec<Value> {
    let view = rpc(state, "session.view", json!({ "session_id": session }));
    view["windows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|w| w["blocks"].as_array().unwrap().iter().any(|b| b["block_id"] == json!(block)))
        .map(|w| w["blocks"].as_array().unwrap().clone())
        .unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_web_shell_menus_bind_feishu_groups_stream_topics_and_return_relays() {
    // Agent stubs first: the server reads which agents are installed from PATH.
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-wfr-{short}"));
    let home = root.join("home");
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    for agent in ["claude", "codex", "cursor-agent"] {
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
    let cwd = root.to_string_lossy().to_string();
    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": cwd, "command": ["/bin/sh"] }));
    let session_id = session["session_id"].as_str().unwrap().to_string();
    let a = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let page = page_id(&a);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let owner = cookie_value(&http().get(&url).send().await.unwrap());
    assert!(!owner.is_empty());

    // Without a configured bridge the page offers no Feishu items.
    assert!(nav_tree(&base, &page, &owner).await.get("feishu").is_none());

    // A bot configured for flat group chats, posting to the recording fake.
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "group_session_layout": "flat" })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    let chat = |id: &str, name: &str| FeishuDiscoveredChat { chat_id: id.into(), name: name.into(), chat_mode: "group".into() };
    recorder.set_chats(Some(vec![chat("oc_team", "Team"), chat("oc_ops", "Ops")]));
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_track_a_source(None);

    // The menu opens: the chats are refreshed (as the app's menu does) and listed.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "feishuChats" })).await;
    assert_eq!(status, 200, "{body}");
    let tree = nav_tree(&base, &page, &owner).await;
    let info = &tree["feishu"];
    assert_eq!((info["groups"].as_bool(), info["stream"].as_bool()), (Some(true), Some(true)), "{info}");
    assert_eq!(info["chats"], json!([{ "id": "oc_team", "name": "Team" }, { "id": "oc_ops", "name": "Ops" }]));
    assert_eq!(info["groupBindings"], json!({}));

    // Bind to Feishu Group ▸ Team: the tab's pane is bound; the menu shows it checked.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "feishuBindGroup", "pane": page, "chat": "oc_team", "name": "Team" })).await;
    assert_eq!(status, 200, "{body}");
    let info = nav_tree(&base, &page, &owner).await["feishu"].clone();
    assert_eq!(info["groupBindings"][&page], json!({ "chat": "oc_team", "name": "Team" }), "{info}");
    // Unbind from Feishu Group.
    let (status, _) = nav_post(&base, &page, &owner, json!({ "action": "feishuUnbindGroup", "chat": "oc_team" })).await;
    assert_eq!(status, 200);
    assert_eq!(nav_tree(&base, &page, &owner).await["feishu"]["groupBindings"], json!({}));
    // Bind to Feishu Group ▸ New Group: a group made for the tab, bound to it.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "feishuNewGroup", "pane": page })).await;
    assert_eq!(status, 200, "{body}");
    let created = recorder.sent().into_iter().find_map(|s| match s {
        Sent::CreateChat { chat_id, .. } => Some(chat_id),
        _ => None,
    });
    let created = created.expect("no group was created");
    assert_eq!(nav_tree(&base, &page, &owner).await["feishu"]["groupBindings"][&page]["chat"], json!(created));
    nav_post(&base, &page, &owner, json!({ "action": "feishuUnbindGroup", "chat": created })).await;

    // A Feishu link's page: no Feishu state, and the actions are refused.
    let link = rpc(&state, "feishu.create_web_link", json!({ "block_id": a, "workspace": true }));
    let link_url = link["url"].as_str().unwrap().replace("http://127.0.0.1:0", &base);
    let guest = cookie_value(&http().get(&link_url).send().await.unwrap());
    assert!(!guest.is_empty());
    assert!(nav_tree(&base, &page, &guest).await.get("feishu").is_none());
    let (status, _) = nav_post(&base, &page, &guest, json!({ "action": "feishuBindGroup", "pane": page, "chat": "oc_ops" })).await;
    assert_eq!(status, 403);

    // Bind & Stream to Feishu: a shell is refused with the app's words; an agent's pane gets a
    // topic (its card posted), and Unbind from Feishu ends it.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "feishuSync", "pane": page })).await;
    assert_eq!((status, body["key"].as_str()), (409, Some("Only coding agent panes are synced to Feishu.")), "{body}");
    // An agent's pane (the server names its agent from its reports while a program, not a shell,
    // runs in it).
    let agent = rpc(&state, "window.new", json!({ "session_id": session_id, "cwd": cwd, "command": ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"] }))["block_id"].as_str().unwrap().to_string();
    let agent_page = page_id(&agent);
    // It reports as Claude Code does (its hook's status mark, echoed by `cat`).
    rpc(&state, "block.write", json!({ "block_id": agent, "data": "\u{1b}]7501;state=working:app=claude-code\u{7}\n" }));
    for _ in 0..100 {
        if rpc(&state, "block.inspect", json!({ "block_id": agent }))["agent"] == json!("claude") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(rpc(&state, "block.inspect", json!({ "block_id": agent }))["agent"], json!("claude"));
    let posts_before = recorder.sent().iter().filter(|s| matches!(s, Sent::Post { .. })).count();
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "feishuSync", "pane": agent_page })).await;
    assert_eq!(status, 200, "{body}");
    assert!(recorder.sent().iter().filter(|s| matches!(s, Sent::Post { .. })).count() > posts_before, "no card was posted");
    assert_eq!(nav_tree(&base, &page, &owner).await["feishu"]["topics"], json!([agent_page.clone()]));
    let (status, _) = nav_post(&base, &page, &owner, json!({ "action": "feishuUnbind", "pane": agent_page })).await;
    assert_eq!(status, 200);
    assert_eq!(nav_tree(&base, &page, &owner).await["feishu"]["topics"], json!([]));
    rpc(&state, "block.close", json!({ "block_id": agent }));

    // Relay to Claude Code in a split; the two panes are each other's relay partner.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "relayReturn", "pane": page })).await;
    assert_eq!((status, body["error"].as_str()), (409, Some("partner")), "no relay yet: {body}");
    wait_agents_installed(&base, &page, &owner).await;
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "relay", "pane": page, "target": "claude", "disposition": "splitRight" })).await;
    assert_eq!(status, 200, "{body}");
    let b = body["focusPane"].as_str().unwrap().to_string();
    let relays = nav_tree(&base, &page, &owner).await["relays"].clone();
    assert_eq!(relays[&page], json!(b));
    assert_eq!(relays[&b], json!(page));

    // Return Findings from the split: its partner is in the same tab and runs a shell (no agent to
    // detect, and the shell's label names none), so it gets the default target's (Codex's) command
    // line with the findings prompt, as the app does.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "relayReturn", "pane": b })).await;
    assert_eq!((status, body["focusPane"].as_str()), (200, Some(page.as_str())), "{body}");
    wait_capture(&state, &a, "FAKE-codex[").await;
    let typed = rpc(&state, "block.capture", json!({ "block_id": a }))["output"].as_str().unwrap_or("").replace('\n', "");
    assert!(typed.contains("Apply the review findings and verification"), "{typed}");

    // Relay into a new tab, then Return Findings from there: the partner is in another tab, the
    // page is sent to it.
    let d = rpc(&state, "window.new", json!({ "session_id": session_id, "cwd": cwd, "command": ["/bin/sh"] }))["block_id"].as_str().unwrap().to_string();
    let d_page = page_id(&d);
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "relay", "pane": d_page, "target": "codex", "disposition": "newTab" })).await;
    assert_eq!(status, 200, "{body}");
    let c = body["pane"].as_str().unwrap().to_string();
    assert!(body["ticket"].as_str().is_some_and(|t| !t.is_empty()), "{body}");
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "relayReturn", "pane": c, "instruction": "fix the flaky test" })).await;
    assert_eq!((status, body["pane"].as_str()), (200, Some(d_page.as_str())), "{body}");
    wait_capture(&state, &d, "FAKE-codex[").await;

    // Compare Claude Code & Codex Side-by-Side from a shell: Claude Code then Codex, both split
    // right of it with the role's badge.
    let e = rpc(&state, "window.new", json!({ "session_id": session_id, "cwd": cwd, "command": ["/bin/sh"] }))["block_id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "relayCompare", "pane": page_id(&e), "role": "reviewAndTest" })).await;
    assert_eq!(status, 200, "{body}");
    let blocks = window_blocks(&state, &session_id, &e);
    let labels: Vec<String> = blocks.iter().filter_map(|b| b["label"].as_str().map(String::from)).collect();
    assert_eq!(blocks.len(), 3, "{blocks:?}");
    assert!(labels.iter().any(|l| l.starts_with("Claude Code · ")), "{labels:?}");
    assert!(labels.iter().any(|l| l.starts_with("Codex · ")), "{labels:?}");
    let relays = nav_tree(&base, &page, &owner).await["relays"].clone();
    assert!(relays[page_id(&e)].is_string(), "{relays}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// The launch list names the stub agents once the server has read its catalog.
async fn wait_agents_installed(base: &str, page: &str, token: &str) {
    for _ in 0..100 {
        let tree = nav_tree(base, page, token).await;
        let ids: Vec<String> = tree["launch"].as_array().map(|l| l.iter().filter_map(|e| e["id"].as_str().map(String::from)).collect()).unwrap_or_default();
        if ["claude", "codex", "cursor"].iter().all(|a| ids.iter().any(|i| i == a)) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("the stub agents were never listed");
}

