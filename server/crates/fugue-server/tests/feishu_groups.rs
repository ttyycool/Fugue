//! Flat groups inside a scratch server (`feishu_groups.v1`), with no Terminal app: the tab
//! menu's RPC binds a group to a real terminal, the owner's group message starts the agent in
//! that terminal (the command `agent.launch` builds, typed into its idle shell) and opens the
//! group's flat topic, and `/unbind` releases the group. Feishu is a recording fake and the
//! agent a stub on a temp PATH, so nothing reaches Feishu and no real agent runs.
#![cfg(unix)]

use fugue_conversations::track_a::{TrackAReading, TrackASource};
use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, RpcRequest};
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

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_bound_group_starts_the_agent_in_its_terminal_and_unbind_releases_it() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-groups-{short}"));
    let home = root.join("home");
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    let stub = bin.join("claude");
    std::fs::write(&stub, "#!/bin/sh\nprintf 'FAKE-CLAUDE[%s]\\n' \"$*\"\n").unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));

    let state = ServerState::new(root.join("state"), None);
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_groups.v1")));

    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "default_launcher_agent": "claude", "group_session_layout": "flat" })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_track_a_source(None);

    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }));
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();

    // The tab menu binds the group to the idle terminal.
    feishu
        .handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "chat_name": "Group", "block_id": block_id }))
        .await
        .expect("bind");
    let status = feishu.status();
    assert_eq!(status.group_bindings.len(), 1);
    assert_eq!(status.group_bindings[0].block_id, block_id);
    assert!(
        recorder.sent().iter().any(|s| matches!(s, Sent::Post { receive_id, card, .. } if receive_id == GROUP && card.to_string().contains("Group Bound to Terminal Tab"))),
        "{:?}",
        recorder.sent()
    );

    // Wait for the shell's prompt, then the owner's message starts the agent in that terminal.
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        let block = state.get_block(&block_id).unwrap().snapshot();
        if block.pid > 0 && !block.program_name.is_empty() && block.foreground_group == block.pid {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    feishu.handle_inbound_payload(group_message("ev1", "om_1", "Summarise the repo").to_string().as_bytes()).await;
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut text = String::new();
    while Instant::now() < deadline {
        text = rpc(&state, "block.capture", json!({ "block_id": block_id }))["output"].as_str().unwrap_or_default().to_string();
        if text.contains("FAKE-CLAUDE[") && text.contains("Summarise the repo") {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(text.contains("FAKE-CLAUDE[") && text.contains("Summarise the repo"), "the agent ran with the message: {text}\n{:?}", recorder.sent());
    let binding = feishu.status().active_bindings.into_iter().find(|b| b.block_id == block_id).expect("the group's topic");
    assert!(
        recorder.sent().iter().any(|s| matches!(s, Sent::Post { receive_id, id, .. } if receive_id == GROUP && *id == binding.root_message_id)),
        "the root card is a message in the group"
    );

    // `/unbind` releases the group; the terminal keeps running.
    feishu.handle_inbound_payload(group_message("ev2", "om_2", "/unbind").to_string().as_bytes()).await;
    assert!(feishu.status().group_bindings.is_empty());
    assert!(state.get_block(&block_id).is_some());
    assert!(recorder.sent().iter().any(|s| matches!(s, Sent::Post { card, .. } if card.to_string().contains("Group Unbound"))));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restored_tabs_migrate_flat_group_bindings_via_create_window_and_split_rpcs() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-rebind-{short}"));
    let state_dir = root.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let old_first = format!("block:{}", uuid::Uuid::new_v4().to_string().to_uppercase());
    let old_second = format!("block:{}", uuid::Uuid::new_v4().to_string().to_uppercase());
    let old_split = format!("block:{}", uuid::Uuid::new_v4().to_string().to_uppercase());
    let bound_at = "2026-12-20T08:00:00Z";
    std::fs::write(
        state_dir.join("feishu-topics.json"),
        json!({
            "format": "fugue-feishu-topics-v1",
            "groupBindings": {
                "oc_first": {
                    "chatID": "oc_first",
                    "chatName": "First Group",
                    "blockID": old_first,
                    "boundAt": bound_at,
                    "observedSessionName": "first-obs",
                    "expectedChatName": "First Group",
                    "autoRenameStopped": true
                },
                "oc_second": {
                    "chatID": "oc_second",
                    "chatName": "Second Group",
                    "blockID": old_second,
                    "boundAt": bound_at,
                    "observedSessionName": "second-obs",
                    "expectedChatName": "Second Group",
                    "autoRenameStopped": false
                },
                "oc_split": {
                    "chatID": "oc_split",
                    "chatName": "Split Group",
                    "blockID": old_split,
                    "boundAt": bound_at,
                    "observedSessionName": "split-obs",
                    "expectedChatName": "Split Group"
                }
            }
        })
        .to_string(),
    )
    .unwrap();

    let state = ServerState::new(state_dir.clone(), None);
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_groups.rebind.v1")));

    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "default_launcher_agent": "claude", "group_session_layout": "flat" })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_track_a_source(None);

    let session = rpc(
        &state,
        "session.create",
        json!({
            "label": "Work",
            "cwd": root.to_string_lossy(),
            "command": ["/bin/cat"],
            "restored": true,
            "restored_from_block_id": old_first
        }),
    );
    let session_id = session["session_id"].as_str().unwrap().to_string();
    let new_first = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();

    // A reconcile tick runs between batches before window.new and block.split arrive.
    feishu.reconcile_group_bindings().await;
    assert!(recorder.sent().is_empty(), "reconcile must not drop yet-unrestored batches: {:?}", recorder.sent());

    let win = rpc(
        &state,
        "window.new",
        json!({
            "session_id": session_id,
            "cwd": root.to_string_lossy(),
            "command": ["/bin/cat"],
            "restored": true,
            "restored_from_block_id": old_second
        }),
    );
    let new_second = win["block_id"].as_str().unwrap().to_string();

    feishu.reconcile_group_bindings().await;
    let split = rpc(
        &state,
        "block.split",
        json!({
            "block_id": new_second,
            "direction": "right",
            "cwd": root.to_string_lossy(),
            "command": ["/bin/cat"],
            "restored": true,
            "restored_from_block_id": old_split
        }),
    );
    let new_split = split["block_id"].as_str().unwrap().to_string();

    // Older clients omitting `restored_from_block_id` continue to work without error.
    let _legacy_win = rpc(
        &state,
        "window.new",
        json!({
            "session_id": session_id,
            "cwd": root.to_string_lossy(),
            "command": ["/bin/cat"],
            "restored": true
        }),
    );

    let groups: std::collections::HashMap<String, String> =
        feishu.status().group_bindings.into_iter().map(|g| (g.chat_id, g.block_id)).collect();
    assert_eq!(groups.get("oc_first").map(String::as_str), Some(new_first.as_str()));
    assert_eq!(groups.get("oc_second").map(String::as_str), Some(new_second.as_str()));
    assert_eq!(groups.get("oc_split").map(String::as_str), Some(new_split.as_str()));
    assert!(recorder.sent().is_empty(), "no unbind or bind spam on restore: {:?}", recorder.sent());

    // Persisted metadata (boundAt, observedSessionName, expectedChatName, autoRenameStopped) is preserved.
    feishu.wait_for_topic_saves();
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(state_dir.join("feishu-topics.json")).unwrap()).unwrap();
    let saved_first = &saved["groupBindings"]["oc_first"];
    assert_eq!(saved_first["blockID"], json!(new_first));
    assert_eq!(saved_first["boundAt"], json!("2026-12-20T08:00:00Z"));
    assert_eq!(saved_first["observedSessionName"], json!("first-obs"));
    assert_eq!(saved_first["expectedChatName"], json!("First Group"));
    assert_eq!(saved_first["autoRenameStopped"], json!(true));

    // Closing a genuinely restored tab still unbinds it and notifies the group at once.
    rpc(&state, "block.close", json!({ "block_id": new_second }));
    feishu.reconcile_group_bindings().await;
    let remaining: std::collections::HashMap<String, String> =
        feishu.status().group_bindings.into_iter().map(|g| (g.chat_id, g.block_id)).collect();
    assert_eq!(remaining.get("oc_first").map(String::as_str), Some(new_first.as_str()));
    assert!(!remaining.contains_key("oc_second"), "closed tab must unbind");
    assert_eq!(remaining.get("oc_split").map(String::as_str), Some(new_split.as_str()));
    assert!(
        recorder.sent().iter().any(|s| matches!(s, Sent::Post { receive_id, card, .. } if receive_id == "oc_second" && card.to_string().contains("Terminal Tab Closed"))),
        "closed tab notifies its group: {:?}",
        recorder.sent()
    );

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn external_group_bind_announces_feishu_routes_change_and_delivers_unmentioned_message() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-extbind-{short}"));
    let state_dir = root.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let state = ServerState::new(state_dir, None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "default_launcher_agent": "claude", "group_session_layout": "flat", "group_mention_free": true })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    recorder.chats.lock().group_scope = Some(true);
    recorder.chats.lock().bots.insert(GROUP.into(), vec![fugue_feishu::bridge::group_mentions::FeishuChatBot::new(BOT, "Fugue")]);
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_track_a_source(None);

    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let before_rev = rpc(&state, "settings.revisions", json!({}))["areas"]["feishu_routes"].as_u64().unwrap();

    // Another client binds the group directly on the server via feishu.groups.bind.
    feishu
        .handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "chat_name": "Team", "block_id": block_id }))
        .await
        .expect("bind");
    fugue_server::settings_events::after_rpc(&state, "feishu.groups.bind", &json!({}));
    let after_rev = rpc(&state, "settings.revisions", json!({}))["areas"]["feishu_routes"].as_u64().unwrap();
    assert!(after_rev > before_rev, "feishu.groups.bind must bump feishu_routes revision so apps refresh bindings");

    // Unmentioned owner message in the single-bot group must be handled by the server even before
    // bot_identity was fetched (e.g., network unavailable at boot).
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    feishu.subscribe_app_inbound(99, tx);
    let unmentioned = json!({
        "schema": "2.0",
        "header": { "event_id": "ev_unmentioned_1", "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": {
                "message_id": "om_unmentioned_1", "chat_id": GROUP, "chat_type": "group", "message_type": "text",
                "content": json!({ "text": "hello bound tab" }).to_string(),
                "mentions": []
            }
        }
    });
    feishu.handle_inbound_payload(unmentioned.to_string().as_bytes()).await;
    assert!(rx.try_recv().is_err(), "server must handle bound flat group message instead of forwarding to app");
    assert_eq!(feishu.status().inbound_forwarded, 0);
    assert_eq!(feishu.status().inbound_server_handled, 1);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// The conversations the scratch server's terminals run, as the agents' own processes would tell
/// them (the terminals here run `/bin/cat`; no agent and no record is read).
#[derive(Default)]
struct Conversations(std::sync::Mutex<std::collections::HashMap<String, String>>);

impl Conversations {
    fn set(&self, block: &str, key: &str) {
        self.0.lock().unwrap().insert(block.into(), key.into());
    }
}

impl TrackASource for Conversations {
    fn read(&self, _: &BlockSnapshot, _: bool) -> Option<TrackAReading> {
        None
    }
    fn resumed_session_key(&self, block: &BlockSnapshot) -> Option<String> {
        self.0.lock().unwrap().get(&block.block_id).cloned()
    }
}

/// The user's case on a real server: a bound tab closes, and its agent conversation is resumed
/// in a window opened afterwards. The group follows it there, and the move is saved.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_closed_tabs_group_follows_its_conversation_into_a_new_window() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-follow-{short}"));
    let state_dir = root.join("state");
    std::fs::create_dir_all(&state_dir).unwrap();

    let state = ServerState::new(state_dir.clone(), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "default_launcher_agent": "claude", "group_session_layout": "flat" })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    let conversations = Arc::new(Conversations::default());
    feishu.set_track_a_source(Some(Arc::clone(&conversations) as Arc<dyn TrackASource>));
    const KEY: &str = "claude:0f6b8c1e-2d3a-4b5c-9e7f-1a2b3c4d5e6f";

    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let session_id = session["session_id"].as_str().unwrap().to_string();
    let old_block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    // Another tab keeps the session open; it runs no agent conversation.
    rpc(&state, "window.new", json!({ "session_id": session_id, "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    feishu
        .handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "chat_name": "Group", "block_id": old_block }))
        .await
        .expect("bind");
    conversations.set(&old_block, KEY);
    feishu.reconcile_group_bindings().await;
    recorder.clear();

    // The tab closes: the group is released and told it follows a resumed session.
    rpc(&state, "block.close", json!({ "block_id": old_block }));
    feishu.reconcile_group_bindings().await;
    assert!(feishu.status().group_bindings.is_empty(), "the closed tab's group is released");
    assert!(
        recorder.sent().iter().any(|s| matches!(s, Sent::Post { receive_id, card, .. }
            if receive_id == GROUP && card.to_string().contains("Terminal Tab Closed") && card.to_string().contains("within 24 hours"))),
        "{:?}",
        recorder.sent()
    );
    feishu.wait_for_topic_saves();
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(state_dir.join("feishu-topics.json")).unwrap()).unwrap();
    assert_eq!(saved["detachedGroupBindings"][GROUP]["binding"]["agentSessionKey"], json!(KEY), "{saved}");

    // A window opened later resumes the conversation: the group follows it.
    let win = rpc(&state, "window.new", json!({ "session_id": session_id, "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let new_block = win["block_id"].as_str().unwrap().to_string();
    conversations.set(&new_block, KEY);
    feishu.reconcile_group_bindings().await;
    let groups = feishu.status().group_bindings;
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0].block_id, new_block);
    assert!(
        recorder.sent().iter().any(|s| matches!(s, Sent::Post { receive_id, card, .. }
            if receive_id == GROUP && card.to_string().contains("Group Follows Resumed Session"))),
        "{:?}",
        recorder.sent()
    );
    feishu.wait_for_topic_saves();
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(state_dir.join("feishu-topics.json")).unwrap()).unwrap();
    assert_eq!(saved["groupBindings"][GROUP]["blockID"], json!(new_block));
    assert_eq!(saved["groupBindings"][GROUP]["agentSessionKey"], json!(KEY));
    assert!(saved.get("detachedGroupBindings").is_none(), "the record is taken: {saved}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
