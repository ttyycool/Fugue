//! The launcher end to end inside the service: a new message from the owner gets the launcher
//! card (app connected or not), its pickers patch it, and submitting starts the agent with
//! `agent.launch` and turns the card into the topic's root. Feishu is a recording fake, the
//! terminals a fake bridge.

use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{anyhow, Result};
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, Frame, LayoutNode, SessionSnapshot, WindowSnapshot};
use parking_lot::Mutex;
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc};

use super::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use crate::FeishuService;
use fugue_conversations::ServerBridge;

pub(super) const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
pub(super) const BOT: &str = "ou_bot_fugue";

pub(super) struct Bridge {
    pub(super) writes: Mutex<Vec<(String, String)>>,
    sessions: Mutex<Vec<SessionSnapshot>>,
    pub(super) launches: Mutex<Vec<Value>>,
    catalog_calls: Mutex<usize>,
}

fn block(id: &str, session: &str, cwd: &str) -> BlockSnapshot {
    serde_json::from_value(json!({
        "block_id": id, "window_id": format!("window:{id}"), "session_id": session, "title": "zsh",
        "label": null, "program_name": "zsh", "cwd": cwd, "cols": 80, "rows": 24, "cell_width": 8,
        "cell_height": 16, "pid": 1, "foreground_group": 1, "starting": false, "exited": null,
        "output_seq": 0, "statuses": {}
    }))
    .unwrap()
}

fn session(id: &str, label: &str, blocks: Vec<BlockSnapshot>) -> SessionSnapshot {
    SessionSnapshot {
        session_id: id.into(),
        label: label.into(),
        cwd: "/".into(),
        active_window_id: blocks.first().map(|b| b.window_id.clone()),
        revision: 0,
        windows: blocks
            .into_iter()
            .map(|b| WindowSnapshot {
                window_id: b.window_id.clone(),
                session_id: id.into(),
                label: String::new(),
                focused_block_id: b.block_id.clone(),
                layout: LayoutNode::Terminal { block_id: b.block_id.clone() },
                floating: Vec::new(),
                zoomed_block_id: None,
                blocks: vec![b],
                activity: None,
                muted: false,
                recent_focus: Vec::new(),
            })
            .collect(),
    }
}

impl Bridge {
    pub(super) fn catalog_calls(&self) -> usize {
        *self.catalog_calls.lock()
    }

    /// The program every block runs from now on, as the detection reports it.
    pub(super) fn run_agent(&self, agent: Option<&str>) {
        for block in self.sessions.lock().iter_mut().flat_map(|s| s.windows.iter_mut()).flat_map(|w| w.blocks.iter_mut()) {
            block.agent = agent.map(str::to_string);
        }
    }
}

impl ServerBridge for Bridge {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        self.sessions.lock().clone()
    }
    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
        self.sessions
            .lock()
            .iter()
            .flat_map(|s| s.windows.iter().flat_map(|w| w.blocks.iter()))
            .find(|b| b.block_id == block_id)
            .cloned()
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> Result<BlockSnapshot> {
        Err(anyhow!("not in these tests"))
    }
    fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()> {
        self.writes.lock().push((block_id.into(), String::from_utf8_lossy(data).into_owned()));
        Ok(())
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> Result<()> {
        Ok(())
    }
    fn capture_plain(&self, _: &str, _: bool) -> Result<String> {
        Ok(String::new())
    }
    fn capture_viewport(&self, _: &str, _: bool) -> Result<String> {
        Ok(String::new())
    }
    fn capture_vt(&self, _: &str) -> Result<Vec<u8>> {
        Ok(Vec::new())
    }
    fn subscribe_raw_output(&self, _: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
        Err(anyhow!("not in these tests"))
    }
    fn launch_agent(&self, params: &Value) -> Result<Value> {
        self.launches.lock().push(params.clone());
        let session_id = match params["target"].get("session_id").and_then(Value::as_str) {
            Some(id) => id.to_string(),
            None => {
                let id = "session:new".to_string();
                let label = params["session_label"].as_str().unwrap_or("new").to_string();
                self.sessions.lock().push(session(&id, &label, Vec::new()));
                id
            }
        };
        let new_block = block("block:launched", &session_id, params["cwd"].as_str().unwrap_or("/"));
        let mut sessions = self.sessions.lock();
        let target = sessions.iter_mut().find(|s| s.session_id == session_id).unwrap();
        target.windows.push(session(&session_id, "", vec![new_block]).windows.remove(0));
        Ok(json!({ "session_id": session_id, "window_id": "window:block:launched", "block_id": "block:launched" }))
    }
    fn agent_catalog(&self, params: &Value) -> Result<Value> {
        *self.catalog_calls.lock() += 1;
        assert_eq!(params["agents"].as_array().map(|a| a.len()), Some(1), "one agent per question");
        Ok(json!({ "agents": [
            { "id": "codex", "models": [
                { "id": "gpt-6", "label": "GPT-6", "efforts": ["low", "high"], "is_default": true, "supports_fast_mode": true }
            ]},
            { "id": "claude", "models": [
                { "id": "opus", "label": "Opus", "efforts": ["high", "max"], "is_default": true, "supports_fast_mode": false }
            ]}
        ]}))
    }
}

pub(super) struct Fixture {
    pub(super) svc: Arc<FeishuService>,
    pub(super) bridge: Arc<Bridge>,
    pub(super) feishu: Arc<RecordingMessenger>,
    pub(super) dir: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

pub(super) fn fixture() -> Fixture {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    let dir = std::env::temp_dir().join(format!("fugue-feishu-launcher-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).unwrap();
    let repo = dir.join("repo");
    std::fs::create_dir_all(&repo).unwrap();
    let bridge = Arc::new(Bridge {
        writes: Mutex::new(Vec::new()),
        sessions: Mutex::new(vec![session(
            "session:work",
            "Work",
            vec![block("block:w1", "session:work", &repo.to_string_lossy())],
        )]),
        launches: Mutex::new(Vec::new()),
        catalog_calls: Mutex::new(0),
    });
    let svc = FeishuService::new(dir.join("state"), bridge.clone() as Arc<dyn ServerBridge>);
    svc.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        owner_open_id: OWNER.into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        ..FeishuConfigDto::default()
    });
    svc.runtime.write().bot_identity.bot_open_id = Some(BOT.into());
    let feishu = RecordingMessenger::new();
    svc.set_messenger(feishu.clone() as Arc<dyn FeishuMessenger>);
    Fixture { svc, bridge, feishu, dir }
}

pub(super) fn message(event: &str, message_id: &str, chat_type: &str, text: &str, mention_bot: bool) -> Value {
    let mut msg = json!({
        "message_id": message_id, "chat_id": if chat_type == "p2p" { "oc_dm" } else { "oc_group" },
        "chat_type": chat_type, "message_type": "text",
        "content": json!({ "text": if mention_bot { format!("@_user_1 {text}") } else { text.to_string() } }).to_string()
    });
    if mention_bot {
        msg["mentions"] = json!([{ "key": "@_user_1", "id": { "open_id": BOT }, "name": "Fugue" }]);
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "im.message.receive_v1" },
        "event": { "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" }, "message": msg }
    })
}

pub(super) fn card_action(event: &str, message_id: &str, value: Value, form: Option<Value>) -> Value {
    let mut action = json!({ "value": value });
    if let Some(form) = form {
        action["form_value"] = form;
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "card.action.trigger" },
        "event": {
            "operator": { "open_id": OWNER },
            "context": { "open_message_id": message_id, "open_chat_id": "oc_dm" },
            "action": action
        }
    })
}

pub(super) async fn deliver(fx: &Fixture, payload: Value) -> Option<Value> {
    fx.svc.handle_inbound_payload(payload.to_string().as_bytes()).await
}

fn posted_cards(fx: &Fixture) -> Vec<(String, Value, String)> {
    fx.feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Post { receive_id, card, id, .. } => Some((receive_id, card, id)),
            _ => None,
        })
        .collect()
}

fn named<'a>(v: &'a Value, name: &str) -> Option<&'a Value> {
    match v {
        Value::Object(map) if map.get("name") == Some(&json!(name)) => Some(v),
        Value::Object(map) => map.values().find_map(|c| named(c, name)),
        Value::Array(items) => items.iter().find_map(|c| named(c, name)),
        _ => None,
    }
}

#[tokio::test]
async fn a_new_message_gets_the_launcher_card_with_the_agents_models() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_hello", "p2p", "fix the flaky test", false)).await;
    let posts = posted_cards(&fx);
    assert_eq!(posts.len(), 1, "{:?}", fx.feishu.sent());
    let (receive_id, card, _) = &posts[0];
    assert_eq!(receive_id, "oc_dm", "posted in the chat the message came from");
    assert_eq!(named(card, "prompt").unwrap()["default_value"], json!("fix the flaky test"));
    assert_eq!(named(card, "session_target").unwrap()["initial_option"], json!("session:session:work"));
    assert_eq!(named(card, "agent_target").unwrap()["initial_option"], json!("codex"));
    let models: Vec<&str> = named(card, "model_target").unwrap()["options"]
        .as_array()
        .unwrap()
        .iter()
        .map(|o| o["value"].as_str().unwrap())
        .collect();
    assert_eq!(models, vec!["default", "gpt-6", "__custom__"]);
    assert_eq!(*fx.bridge.catalog_calls.lock(), 1);
}

/// A file or voice message sent as a reply to a message outside any topic is a new task about it.
#[tokio::test]
async fn a_file_sent_as_a_reply_outside_a_topic_gets_the_launcher_card() {
    let fx = fixture();
    let mut msg = message("ev1", "om_file", "p2p", "", false);
    msg["event"]["message"]["message_type"] = json!("file");
    msg["event"]["message"]["content"] = json!(json!({ "file_key": "file_1", "file_name": "crash.log" }).to_string());
    msg["event"]["message"]["parent_id"] = json!("om_other");
    msg["event"]["message"]["root_id"] = json!("om_other");
    fx.feishu.set_resource(
        "om_file",
        "file_1",
        Ok(super::media::ResourceBody { content_type: "text/plain".into(), bytes: b"panic".to_vec() }),
    );
    deliver(&fx, msg).await;
    let posts = posted_cards(&fx);
    assert_eq!(posts.len(), 1, "{:?}", fx.feishu.sent());
    let prompt = named(&posts[0].1, "prompt").unwrap()["default_value"].as_str().unwrap().to_string();
    assert!(prompt.contains("crash.log"), "{prompt}");
}

/// The drafts live in memory: a launcher card posted before the server restarted is the server's all
/// the same, with a fresh draft, and never the app's.
#[tokio::test]
async fn a_launcher_card_the_server_no_longer_remembers_is_still_its_own() {
    let fx = fixture();
    let (tx, mut rx) = mpsc::channel::<Frame>(8);
    fx.svc.subscribe_app_inbound(41, tx);

    let pick = card_action("ev1", "om_old_card", json!({ "op": "launcher_select_agent", "option": "claude" }), None);
    let answer = deliver(&fx, pick).await.unwrap();
    assert_eq!(answer["toast"]["content"], json!("Updated Agent selection."), "{answer}");
    let cancel = card_action("ev2", "om_other_old_card", json!({ "op": "launcher_cancel" }), None);
    let answer = deliver(&fx, cancel).await.unwrap();
    assert_eq!(answer["toast"]["content"], json!("Cancelled"), "{answer}");
    assert!(rx.try_recv().is_err(), "offered to the app too");
}

#[tokio::test]
async fn with_the_app_connected_the_owners_new_message_is_still_the_servers() {
    let fx = fixture();
    let (tx, mut rx) = mpsc::channel::<Frame>(8);
    fx.svc.subscribe_app_inbound(7, tx);
    deliver(&fx, message("ev1", "om_hello", "p2p", "/new", false)).await;
    assert!(rx.try_recv().is_err(), "the app is not offered it");
    assert_eq!(posted_cards(&fx).len(), 1);
    // `/auth` is the server's too (`bridge::user_oauth`): answered here, never offered.
    deliver(&fx, message("ev2", "om_auth", "p2p", "/auth", false)).await;
    assert!(rx.try_recv().is_err(), "the app is not offered /auth");
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Reply { card, .. } if card.to_string().contains("User OAuth"))));
}

#[tokio::test]
async fn groups_open_the_launcher_only_when_the_bot_is_mentioned_and_not_in_the_apps_groups() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_g1", "group", "hello all", false)).await;
    assert!(posted_cards(&fx).is_empty(), "group chatter is left alone");
    deliver(&fx, message("ev2", "om_g2", "group", "start please", true)).await;
    let posts = posted_cards(&fx);
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].0, "oc_group");
    assert_eq!(named(&posts[0].1, "prompt").unwrap()["default_value"], json!("start please"));

    fx.svc.set_app_flat_groups(vec!["oc_group".into()]);
    deliver(&fx, message("ev3", "om_g3", "group", "another", true)).await;
    assert_eq!(posted_cards(&fx).len(), 1, "a group the app binds to a tab is the app's");
}

#[tokio::test]
async fn someone_else_never_gets_the_launcher() {
    let fx = fixture();
    let mut payload = message("ev1", "om_x", "p2p", "hello", false);
    payload["event"]["sender"]["sender_id"]["open_id"] = json!("ou_stranger");
    deliver(&fx, payload).await;
    assert!(posted_cards(&fx).is_empty());
}

#[tokio::test]
async fn picking_an_agent_patches_the_card_with_its_models() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_hello", "p2p", "hi", false)).await;
    let card_id = posted_cards(&fx)[0].2.clone();
    let answer = deliver(&fx, card_action("ev2", &card_id, json!({ "op": "launcher_select_agent" }), None)).await;
    // The select's chosen option arrives beside the value.
    assert_eq!(answer.as_ref().unwrap()["toast"]["type"], json!("info"));
    let mut payload = card_action("ev3", &card_id, json!({ "op": "launcher_select_agent" }), None);
    payload["event"]["action"]["option"] = json!("claude");
    let answer = deliver(&fx, payload).await.unwrap();
    let card = &answer["card"]["data"];
    assert_eq!(named(card, "agent_target").unwrap()["initial_option"], json!("claude"));
    let efforts: Vec<&str> = named(card, "effort").unwrap()["options"]
        .as_array()
        .unwrap()
        .iter()
        .map(|o| o["value"].as_str().unwrap())
        .collect();
    assert_eq!(efforts, vec!["default", "high", "max"]);
    assert!(named(card, "fast_mode").is_none(), "Opus here has no fast mode");
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Patch { message_id, .. } if *message_id == card_id)));
}

#[tokio::test]
async fn submitting_starts_the_agent_in_a_new_tab_and_turns_the_card_into_the_topic() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_hello", "p2p", "fix it", false)).await;
    let card_id = posted_cards(&fx)[0].2.clone();
    let form = json!({ "launcher_form": { "prompt": "fix it now", "model": "gpt-6", "effort": "high", "fast_mode": true } });
    let answer = deliver(&fx, card_action("ev2", &card_id, json!({ "op": "launcher_submit" }), Some(form)))
        .await
        .unwrap();
    assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");
    assert_eq!(answer["toast"]["content"], json!("Started Codex in Work"));

    let launches = fx.bridge.launches.lock().clone();
    assert_eq!(launches.len(), 1);
    let p = &launches[0];
    assert_eq!(p["agent"], json!("codex"));
    assert_eq!(p["target"], json!({ "kind": "new_window", "session_id": "session:work" }));
    assert_eq!(p["model"], json!("gpt-6"));
    assert_eq!(p["effort"], json!("high"));
    assert_eq!(p["fast_mode"], json!(true));
    assert_eq!(p["prompt"], json!("fix it now"));
    assert_eq!(p["label"], json!("Codex"));
    assert!(p["cwd"].as_str().unwrap().ends_with("repo"));

    // The launcher card became the root card; the agent's output streams into its thread as
    // segment cards once it prints (`bridge::sync`), so nothing is posted there yet.
    let sent = fx.feishu.sent();
    assert!(sent.iter().any(|s| matches!(s, Sent::Patch { message_id, card } if *message_id == card_id && card.to_string().contains("Codex"))));
    assert!(!sent.iter().any(|s| matches!(s, Sent::Reply { root, .. } if *root == card_id)));
    // The topic is the server's: a reply in it is typed into the new tab.
    let status = fx.svc.status();
    let binding = status.active_bindings.iter().find(|b| b.block_id == "block:launched").expect("bound");
    assert_eq!(binding.root_message_id, card_id);
    assert!(status.server_owned_blocks.contains(&"block:launched".to_string()));
}

/// A launcher opened from a quoted or forwarded message (`draft.quoted_context`) starts the agent
/// with the context ahead of the instructions, in English whatever the UI language.
#[tokio::test]
async fn a_quoted_message_starts_the_agent_with_its_context_in_english() {
    for (typed, expected) in [
        ("look into it", "[Quoted/forwarded Feishu context]\n线上出现 OOM 告警\n\n[Task instructions]\nlook into it"),
        ("", "[Quoted/forwarded Feishu context]\n线上出现 OOM 告警\n\nRead the context above, then analyze it and handle it."),
    ] {
        let fx = fixture();
        deliver(&fx, message("ev1", "om_hello", "p2p", "x", false)).await;
        let card_id = posted_cards(&fx)[0].2.clone();
        let mut draft = fx.svc.launcher.draft(&card_id).expect("draft");
        draft.quoted_context = Some("线上出现 OOM 告警".into());
        fx.svc.launcher.store(draft);
        let form = json!({ "launcher_form": { "prompt": typed } });
        let answer = deliver(&fx, card_action("ev2", &card_id, json!({ "op": "launcher_submit" }), Some(form))).await.unwrap();
        assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");
        assert_eq!(fx.bridge.launches.lock()[0]["prompt"], json!(expected));
    }
}

#[tokio::test]
async fn a_new_session_needs_an_existing_directory() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_hello", "p2p", "x", false)).await;
    let card_id = posted_cards(&fx)[0].2.clone();
    let mut pick = card_action("ev2", &card_id, json!({ "op": "launcher_select_session" }), None);
    pick["event"]["action"]["option"] = json!("new_session");
    let answer = deliver(&fx, pick).await.unwrap();
    assert!(named(&answer["card"]["data"], "custom_cwd").is_some());
    let form = json!({ "launcher_form": { "custom_cwd": "/no/such/dir", "session_name": "Fresh" } });
    let answer = deliver(&fx, card_action("ev3", &card_id, json!({ "op": "launcher_submit" }), Some(form))).await.unwrap();
    assert_eq!(answer["toast"]["type"], json!("warning"));
    assert!(fx.bridge.launches.lock().is_empty());

    let repo = fx.dir.join("repo").to_string_lossy().into_owned();
    let form = json!({ "launcher_form": { "custom_cwd": repo, "session_name": "Fresh" } });
    let answer = deliver(&fx, card_action("ev4", &card_id, json!({ "op": "launcher_submit" }), Some(form))).await.unwrap();
    assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");
    let p = fx.bridge.launches.lock()[0].clone();
    assert_eq!(p["target"], json!("new_session"));
    assert_eq!(p["session_label"], json!("Fresh"));
    assert_eq!(p["prompt"], json!("x"), "the message's text is the first prompt");
}

#[tokio::test]
async fn a_custom_model_must_be_a_safe_id_and_cancel_closes_the_card() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_hello", "p2p", "x", false)).await;
    let card_id = posted_cards(&fx)[0].2.clone();
    let form = json!({ "launcher_form": { "model": "__custom__", "custom_model": "bad;id" } });
    let answer = deliver(&fx, card_action("ev2", &card_id, json!({ "op": "launcher_submit" }), Some(form))).await.unwrap();
    assert_eq!(answer["toast"]["content"], json!("Invalid custom model ID."));
    let answer = deliver(&fx, card_action("ev3", &card_id, json!({ "op": "launcher_cancel" }), None)).await.unwrap();
    assert_eq!(answer["toast"]["content"], json!("Cancelled"));
    assert!(answer["card"]["data"].to_string().contains("Session creation cancelled."));
    assert!(fx.bridge.launches.lock().is_empty());
}

#[tokio::test]
async fn only_the_owner_may_press_the_launchers_buttons() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_hello", "p2p", "x", false)).await;
    let card_id = posted_cards(&fx)[0].2.clone();
    let mut press = card_action("ev2", &card_id, json!({ "op": "launcher_submit" }), None);
    press["event"]["operator"]["open_id"] = json!("ou_stranger");
    let answer = deliver(&fx, press).await.unwrap();
    assert_eq!(answer["toast"]["type"], json!("warning"));
    assert!(fx.bridge.launches.lock().is_empty());
}

#[tokio::test]
async fn the_servers_commands_answer_and_launch_shows_the_launcher() {
    let fx = fixture();
    deliver(&fx, message("ev1", "om_s", "p2p", "/sessions", false)).await;
    assert!(fx.feishu.texts().iter().any(|t| t.contains("Work")), "{:?}", fx.feishu.texts());
    deliver(&fx, message("ev2", "om_l", "p2p", "/launch", false)).await;
    assert_eq!(posted_cards(&fx).len(), 1);
}
