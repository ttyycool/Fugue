//! The Feishu session launcher inside a scratch server (`feishu_launcher.v1`), with no Terminal
//! app: the owner's message gets the launcher card, and submitting it starts the chosen agent in
//! a real new tab with `agent.launch` and binds the topic. Feishu is a recording fake and the
//! agent a stub on a temp PATH, so nothing reaches Feishu and no real agent runs. The agent's
//! record is a fake too (`Record`): a topic's cards are made from it alone, never from the screen.
#![cfg(unix)]

use fugue_conversations::dual_track::{TranscriptTurn, TranscriptTurnKind};
use fugue_conversations::track_a::{render_virtual_screen, TrackAReading, TrackASource};
use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

/// The launched agent's own record: `prompt` and the `reply` it wrote.
struct Record(TrackAReading);

impl Record {
    fn of(prompt: &str, reply: &str) -> Arc<Self> {
        let turn = |id: &str, kind, text: &str| TranscriptTurn {
            id: id.into(),
            kind,
            text: text.into(),
            thinking: None,
            tools: Vec::new(),
            steps: Vec::new(),
            images: Vec::new(),
        };
        let turns = vec![turn("u1", TranscriptTurnKind::User, prompt), turn("a1", TranscriptTurnKind::Assistant, reply)];
        Arc::new(Self(TrackAReading {
            lines: render_virtual_screen(&turns, false),
            session_key: Some("claude:stub".into()),
            turns: Some(turns),
            ..Default::default()
        }))
    }
}

impl TrackASource for Record {
    fn read(&self, block: &BlockSnapshot, _: bool) -> Option<TrackAReading> {
        block.exited.is_none().then(|| self.0.clone())
    }
}

fn find_named<'a>(v: &'a Value, name: &str) -> Option<&'a Value> {
    match v {
        Value::Object(map) if map.get("name") == Some(&json!(name)) => Some(v),
        Value::Object(map) => map.values().find_map(|c| find_named(c, name)),
        Value::Array(items) => items.iter().find_map(|c| find_named(c, name)),
        _ => None,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_owners_message_opens_the_launcher_and_its_submit_starts_the_agent_in_a_real_tab() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-launch-{short}"));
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
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_launcher.v1")));

    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "default_launcher_agent": "claude" })),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    let mut overrides = serde_json::Map::new();
    overrides.insert("shell_command".into(), json!(["/bin/sh"]));
    overrides.insert("first_prompt_fallback_ms".into(), json!(500));
    feishu.set_launch_overrides(Some(overrides));

    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }));
    let session_id = session["session_id"].as_str().unwrap().to_string();

    // The owner writes to the bot.
    let message = json!({
        "schema": "2.0",
        "header": { "event_id": "ev1", "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": {
                "message_id": "om_hello", "chat_id": "oc_dm", "chat_type": "p2p", "message_type": "text",
                "content": json!({ "text": "Summarise the repo" }).to_string()
            }
        }
    });
    feishu.handle_inbound_payload(message.to_string().as_bytes()).await;
    let (card_id, card) = recorder
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Post { receive_id, card, id, .. } if receive_id == "oc_dm" => Some((id, card)),
            _ => None,
        })
        .expect("the launcher card");
    assert_eq!(find_named(&card, "agent_target").unwrap()["initial_option"], json!("claude"));
    assert_eq!(find_named(&card, "session_target").unwrap()["initial_option"], json!(format!("session:{session_id}")));
    assert_eq!(find_named(&card, "prompt").unwrap()["default_value"], json!("Summarise the repo"));

    // Submit.
    let submit = json!({
        "schema": "2.0",
        "header": { "event_id": "ev2", "event_type": "card.action.trigger" },
        "event": {
            "operator": { "open_id": OWNER },
            "context": { "open_message_id": card_id, "open_chat_id": "oc_dm" },
            "action": { "value": { "op": "launcher_submit" }, "form_value": { "prompt": "Summarise the repo" } }
        }
    });
    let answer = feishu.handle_inbound_payload(submit.to_string().as_bytes()).await.expect("a callback answer");
    assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");

    let status = feishu.status();
    let binding = status
        .active_bindings
        .iter()
        .find(|b| b.root_message_id == card_id)
        .expect("the topic is bound")
        .clone();
    let block = state.get_block(&binding.block_id).expect("the new tab's terminal").snapshot();
    assert_eq!(block.session_id, session_id, "a new tab of the chosen session");
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut text = String::new();
    while Instant::now() < deadline {
        text = rpc(&state, "block.capture", json!({ "block_id": binding.block_id }))["output"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        if text.contains("FAKE-CLAUDE[") && text.contains("Summarise the repo") {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(text.contains("FAKE-CLAUDE["), "the agent ran: {text}");
    assert!(text.contains("Summarise the repo"), "with the prompt: {text}");
    // The card became the topic's root, and the sync streams what the agent wrote to its record
    // inside it as Card 2.0 segment cards (`bridge::sync`). What the stub printed on its screen
    // reaches no card.
    assert!(recorder.sent().iter().any(|s| matches!(s, Sent::Patch { message_id, .. } if *message_id == card_id)));
    feishu.set_track_a_source(Some(Record::of("Summarise the repo", "RECORDED: three crates and a Swift app.") as Arc<dyn TrackASource>));
    let streamed = |s: &Sent| matches!(s, Sent::Reply { root, in_thread: true, card, .. } if *root == card_id && card["schema"] == json!("2.0") && card.to_string().contains("RECORDED: three crates"));
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        feishu.sync_tick().await;
        if recorder.sent().iter().any(streamed) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(recorder.sent().iter().any(streamed), "{:?}", recorder.sent());
    assert!(
        !recorder.sent().iter().any(|s| matches!(s, Sent::Reply { card, .. } if card.to_string().contains("FAKE-CLAUDE"))),
        "the screen is never copied to a card: {:?}",
        recorder.sent()
    );
    assert!(status.server_owned_blocks.contains(&binding.block_id));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
