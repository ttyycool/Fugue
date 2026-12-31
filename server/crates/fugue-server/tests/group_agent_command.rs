//! A group's message after its terminal's agent has exited, when that agent ran on a registered
//! command (`agent.commands.*`). A scratch server with real terminals and login shells
//! (`own_command_home`); Feishu is a recording fake.
#![cfg(target_os = "macos")]

mod own_command_home;
mod stub_agent;

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
use fugue_feishu::bridge::sync::SyncTiming;
use fugue_protocol::FeishuConfigDto;
use own_command_home::*;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const BOT: &str = "ou_bot_fugue";
const GROUP: &str = "oc_group";
const PLAN: &str = "the plan nobody else may see";

fn group_message(n: usize, text: &str) -> Value {
    json!({
        "schema": "2.0",
        "header": { "event_id": format!("ev{n}"), "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": {
                "message_id": format!("om_{n}"), "chat_id": GROUP, "chat_type": "group", "message_type": "text",
                "content": json!({ "text": format!("@_user_1 {text}") }).to_string(),
                "mentions": [{ "key": "@_user_1", "id": { "open_id": BOT }, "name": "Fugue" }]
            }
        }
    })
}

/// The message starts the command again, with the message, also after it was itself started so.
/// When the command does not check out nothing is started and the message goes nowhere; the group
/// is told why. `/new` is no way around that while the command is registered.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_group_message_starts_the_command_its_terminals_agent_ran_on_or_nothing() {
    let home = home();
    let state = tokio::task::spawn_blocking(|| home.server("group")).await.unwrap();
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
    // A launch typed moments ago is waited for otherwise, for 8 seconds.
    feishu.set_sync_timing(SyncTiming { launch_grace: 0.5, ..SyncTiming::default() });
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    // Without a folder: only that Fugue started it tells which command it runs on.
    let lab = register(&state, json!({ "command": "codex-lab --any", "agent": "codex" }));
    let launched = rpc(&state, "agent.launch", json!({ "command_id": lab, "prompt": "hello", "target": "new_session", "cwd": home.root.to_string_lossy() }));
    let id = launched["block_id"].as_str().unwrap().to_string();
    wait_for("Codex", || (block(&state, &id)["agent"] == "codex").then_some(()));
    feishu.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "chat_name": "Group", "block_id": id })).await.expect("bind");

    let ticks = |n: usize| {
        let feishu = Arc::clone(&feishu);
        async move {
            for _ in 0..n {
                feishu.sync_tick().await;
                feishu.reconcile_group_bindings().await;
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    };
    let exits = || {
        rpc(&state, "block.write", json!({ "block_id": id, "data": "\u{3}" }));
        wait_for("Codex to exit", || (block(&state, &id).get("agent").is_none() && block(&state, &id)["foreground_group"] == block(&state, &id)["pid"]).then_some(()));
    };
    let notices = || recorder.sent().iter().map(|s| format!("{s:?}")).filter(|s| s.contains("Message Not Delivered")).collect::<Vec<_>>();
    let told = |text: &str| home.lab_args().lines().filter(|l| *l == format!("--any -- {text}")).count();

    // Twice: the one the message started is remembered like the first.
    for n in 1..=2 {
        ticks(15).await;
        exits();
        ticks(1).await;
        feishu.handle_inbound_payload(group_message(n, PLAN).to_string().as_bytes()).await;
        assert!(notices().is_empty(), "{:?}", notices());
        wait_for("Codex again", || (told(PLAN) == n && block(&state, &id)["agent_command"]["state"] == "running").then_some(()));
        assert_eq!(block(&state, &id)["agent_command"]["id"], json!(lab));
    }

    // Registered with a folder now, and the script has moved to the usual account.
    rpc(&state, "agent.commands.update", json!({ "id": lab, "config_dir": "~/.codex-lab" }));
    ticks(15).await;
    exits();
    ticks(1).await;
    home.change_lab_folder(".codex");
    let refused = |n: usize, text: &'static str, says: &'static str| {
        let (feishu, recorder, state, id) = (&feishu, &recorder, &state, &id);
        async move {
            recorder.clear();
            let before = home.lab_args();
            feishu.handle_inbound_payload(group_message(n, text).to_string().as_bytes()).await;
            tokio::time::sleep(Duration::from_millis(1500)).await;
            let sent: Vec<String> = recorder.sent().iter().map(|s| format!("{s:?}")).filter(|s| s.contains("Message Not Delivered")).collect();
            assert!(sent.len() == 1 && sent[0].contains(says), "{text}: {:?}", recorder.sent());
            assert!(!home.lab_args()[before.len()..].contains("--any --"), "started: {}", home.lab_args());
            assert!(!screen(state, id).replace('\n', "").contains("the second plan"), "typed: {}", screen(state, id));
            assert!(block(state, id).get("agent").is_none());
            assert_eq!(home.usual_started(), "", "a usual command was started");
        }
    };
    refused(3, "the second plan", "The config folder is not the registered one: ~/.codex-lab is registered, but the command uses ~/.codex.").await;
    refused(4, "/new", "The config folder is not the registered one").await;
    home.lose_lab();
    refused(5, "the second plan", "Command not found: codex-lab.").await;
    // No longer registered: an agent on an account of its own, left to the user as any other.
    rpc(&state, "agent.commands.remove", json!({ "id": lab }));
    refused(6, "the second plan", "so Fugue does not reopen it").await;
    assert!(recorder.sent().iter().any(|s| format!("{s:?}").contains(&format!("resume {THREAD}"))), "{:?}", recorder.sent());
    end(&state);
}
