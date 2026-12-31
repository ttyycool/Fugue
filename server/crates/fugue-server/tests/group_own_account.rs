//! A group's message after its terminal's agent has exited, when that agent ran on an account of
//! its own. A scratch server with real terminals; Feishu is a recording fake, the running Codex
//! a stand-in (`stub_agent`), and the `codex` on the PATH only writes down how it was started.
//! In a file of its own: it changes the process's HOME.
#![cfg(unix)]

mod stub_agent;

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const BOT: &str = "ou_bot_fugue";
const GROUP: &str = "oc_group";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn group_message(event: &str, id: &str, text: &str) -> Value {
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": {
                "message_id": id, "chat_id": GROUP, "chat_type": "group", "message_type": "text",
                "content": json!({ "text": format!("@_user_1 {text}") }).to_string(),
                "mentions": [{ "key": "@_user_1", "id": { "open_id": BOT }, "name": "Fugue" }]
            }
        }
    })
}

/// Codex ran in a group's terminal on another account (its own `CODEX_HOME`) and has exited. A
/// message there starts no Codex, which would run on the usual account, and the message goes
/// nowhere; the group is told how to go on. After a Codex on the usual account it starts one.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_group_message_never_starts_an_agent_on_another_account_than_the_last_one() {
    const THREAD: &str = "01a2b3c4-0000-4000-8000-00000000beef";
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::path::PathBuf::from(format!("/tmp/fg-account-{short}"));
    let (home, bin, started) = (root.join("home"), root.join("home/.local/bin"), root.join("started"));
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(bin.join("codex"), format!("#!/bin/sh\nprintf '%s|' \"$@\" >> '{}'\n", started.display())).unwrap();
    std::fs::set_permissions(bin.join("codex"), std::fs::Permissions::from_mode(0o755)).unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("SHELL", "/bin/sh");
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));
    std::env::remove_var("CODEX_HOME");
    let codex = stub_agent::link(&root.join("run"), "codex");

    let state = ServerState::new(root.join("state"), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "default_launcher_agent": "codex", "group_session_layout": "flat" })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);

    let wait = |what: &str, done: &dyn Fn() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(15);
        while !done() {
            assert!(Instant::now() < deadline, "timed out: {what}");
            std::thread::sleep(Duration::from_millis(50));
        }
    };
    for (n, own_account) in [true, false].into_iter().enumerate() {
        let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }));
        let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        let block = || state.get_block(&block_id).unwrap().snapshot();
        wait("the shell", &|| block().pid > 0 && block().foreground_group == block().pid);
        let own = root.join("own");
        let vars: &[(&str, &std::path::Path)] = if own_account { &[("CODEX_HOME", own.as_path())] } else { &[] };
        rpc(&state, "block.write", json!({ "block_id": block_id, "data": format!("{}\r", stub_agent::line(&codex, THREAD, vars)) }));
        wait("Codex", &|| block().agent.as_deref() == Some("codex"));
        feishu.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "chat_name": "Group", "block_id": block_id })).await.expect("bind");
        for _ in 0..15 {
            feishu.sync_tick().await;
            feishu.reconcile_group_bindings().await;
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        rpc(&state, "block.write", json!({ "block_id": block_id, "data": "\u{3}" }));
        wait("Codex to exit", &|| block().agent.is_none() && block().foreground_group == block().pid);
        feishu.sync_tick().await;
        recorder.clear();

        feishu.handle_inbound_payload(group_message(&format!("ev{n}"), &format!("om_{n}"), "the plan nobody may see").to_string().as_bytes()).await;
        let notices = || recorder.sent().iter().map(|s| format!("{s:?}")).filter(|s| s.contains("Message Not Delivered")).collect::<Vec<_>>();
        if own_account {
            std::thread::sleep(Duration::from_secs(2));
            assert!(!started.exists(), "Codex was started: {:?}", std::fs::read_to_string(&started));
            let screen = rpc(&state, "block.capture", json!({ "block_id": block_id }))["output"].to_string();
            assert!(!screen.contains("the plan nobody may see"), "typed into the terminal: {screen}");
            assert_eq!(notices().len(), 1, "{:?}", recorder.sent());
            assert!(notices()[0].contains(&format!("resume {THREAD}")), "{:?}", notices());
        } else {
            wait("Codex started again", &|| started.exists());
            assert!(std::fs::read_to_string(&started).unwrap().contains("the plan nobody may see"));
            assert!(notices().is_empty(), "{:?}", notices());
        }
    }
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
