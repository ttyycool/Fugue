//! Flat groups, `/primary`, sharing a topic, the root card's buttons, top-level `/share` and
//! `/relay`, quoted messages and the owner's auto-record, against the server's handlers with a
//! fake bridge and a recording messenger. Ported from the app's FeishuBridgeFlatGroupTests,
//! FeishuBridgeSlashAndShareTests and FeishuBridgeTests (quoted/forwarded messages).

use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{anyhow, Result};
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, LayoutNode, SessionSnapshot, WindowSnapshot};
use parking_lot::Mutex;
use serde_json::{json, Value};
use tokio::sync::broadcast;

use super::group_mentions::FeishuChatBot;
use super::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use crate::im::FeishuDiscoveredChat;
use crate::FeishuService;
use fugue_conversations::ServerBridge;
use fugue_conversations::track_a::{TrackAReading, TrackASource};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const GUEST: &str = "ou_5c1d9e8f7a6b5c4d3e2f1a0b9c8d7e6f";
const BOT: &str = "ou_bot_fugue";
const GROUP: &str = "oc_group";

struct Bridge {
    sessions: Mutex<Vec<SessionSnapshot>>,
    writes: Mutex<Vec<(String, String)>>,
    launches: Mutex<Vec<Value>>,
    /// `agent_own_setup` of the agent running in the terminals.
    own_setup: Mutex<Option<bool>>,
    /// The conversations in the folder a new agent would use (`<agent>:<id>`).
    usual_folder: Mutex<Vec<String>>,
    /// The registered commands (id, agent).
    registered: Mutex<Vec<(String, String)>>,
}

fn block(id: &str, program: &str, agent: Option<&str>) -> BlockSnapshot {
    serde_json::from_value(json!({
        "block_id": id, "window_id": format!("window:{id}"), "session_id": "session:work", "title": program,
        "label": null, "program_name": program, "cwd": "/tmp", "cols": 80, "rows": 24, "cell_width": 8,
        "cell_height": 16, "pid": 10, "foreground_group": 10, "starting": false, "exited": null,
        "output_seq": 0, "statuses": {}, "agent": agent
    }))
    .unwrap()
}

impl Bridge {
    fn new(blocks: Vec<BlockSnapshot>) -> Arc<Self> {
        let windows = blocks
            .into_iter()
            .map(|b| WindowSnapshot {
                window_id: b.window_id.clone(),
                session_id: "session:work".into(),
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
            .collect::<Vec<_>>();
        Arc::new(Self {
            sessions: Mutex::new(vec![SessionSnapshot {
                session_id: "session:work".into(),
                label: "Work".into(),
                cwd: "/tmp".into(),
                active_window_id: windows.first().map(|w| w.window_id.clone()),
                revision: 0,
                windows,
            }]),
            writes: Mutex::new(Vec::new()),
            launches: Mutex::new(Vec::new()),
            own_setup: Mutex::new(None),
            usual_folder: Mutex::new(Vec::new()),
            registered: Mutex::new(Vec::new()),
        })
    }

    fn add(&self, b: BlockSnapshot) {
        let win = WindowSnapshot {
            window_id: b.window_id.clone(),
            session_id: "session:work".into(),
            label: String::new(),
            focused_block_id: b.block_id.clone(),
            layout: LayoutNode::Terminal { block_id: b.block_id.clone() },
            floating: Vec::new(),
            zoomed_block_id: None,
            blocks: vec![b],
            activity: None,
            muted: false,
            recent_focus: Vec::new(),
        };
        let mut sessions = self.sessions.lock();
        if let Some(session) = sessions.first_mut() {
            session.windows.push(win);
        }
    }

    fn update(&self, id: &str, f: impl FnOnce(&mut BlockSnapshot)) {
        let mut sessions = self.sessions.lock();
        if let Some(b) = sessions.iter_mut().flat_map(|s| s.windows.iter_mut()).flat_map(|w| w.blocks.iter_mut()).find(|b| b.block_id == id) {
            f(b);
        }
    }

    fn close(&self, id: &str) {
        for s in self.sessions.lock().iter_mut() {
            s.windows.retain(|w| w.blocks.iter().all(|b| b.block_id != id));
        }
    }

    fn writes(&self) -> Vec<String> {
        self.writes.lock().iter().map(|(_, d)| d.clone()).collect()
    }
}

impl ServerBridge for Bridge {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        self.sessions.lock().clone()
    }
    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
        self.sessions.lock().iter().flat_map(|s| s.windows.iter().flat_map(|w| w.blocks.iter())).find(|b| b.block_id == block_id).cloned()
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
    fn capture_viewport(&self, block_id: &str, _: bool) -> Result<String> {
        // The terminal shows what was typed into it, at once.
        Ok(self.writes.lock().iter().filter(|(b, _)| b == block_id).map(|(_, d)| d.as_str()).collect())
    }
    fn capture_vt(&self, _: &str) -> Result<Vec<u8>> {
        Ok(Vec::new())
    }
    fn subscribe_raw_output(&self, _: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
        Err(anyhow!("not in these tests"))
    }
    fn launch_agent(&self, params: &Value) -> Result<Value> {
        self.launches.lock().push(params.clone());
        // A registered command is typed by the server, into the bound terminal.
        let typed = params["command_id"].is_string() && params["target"]["kind"] == "block";
        assert_eq!(params["dry_run"], json!(!typed), "a bound terminal gets the command typed, not a new tab");
        let prompt = params["prompt"].as_str().map(|p| format!(" '{p}'")).unwrap_or_default();
        Ok(json!({ "agent": params["agent"], "command_line": format!("{}{prompt}", params["agent"].as_str().unwrap()) }))
    }
    fn agent_catalog(&self, _: &Value) -> Result<Value> {
        Ok(json!({ "agents": [] }))
    }
    fn agent_own_setup(&self, block_id: &str) -> Option<bool> {
        self.get_block(block_id).filter(|b| b.agent.is_some()).and(*self.own_setup.lock())
    }
    fn registered_agent_command(&self, id: &str) -> Option<String> {
        self.registered.lock().iter().find(|(known, _)| known == id).map(|(_, agent)| agent.clone())
    }
    fn usual_agent_folder_has(&self, agent: &str, session_id: &str) -> bool {
        self.usual_folder.lock().contains(&format!("{agent}:{session_id}"))
    }
}

struct Fixture {
    svc: Arc<FeishuService>,
    bridge: Arc<Bridge>,
    feishu: Arc<RecordingMessenger>,
    dir: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn fixture_with(blocks: Vec<BlockSnapshot>, layout: &str) -> Fixture {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    let dir = std::env::temp_dir().join(format!("fugue-feishu-groups-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).unwrap();
    let bridge = Bridge::new(blocks);
    let svc = FeishuService::new(dir.join("state"), bridge.clone() as Arc<dyn ServerBridge>);
    svc.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        owner_open_id: OWNER.into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        bridge: Some(json!({ "group_session_layout": layout })),
        ..FeishuConfigDto::default()
    });
    svc.runtime.write().bot_identity.bot_open_id = Some(BOT.into());
    svc.runtime.write().bot_identity.bot_name = Some("Fugue".into());
    svc.set_track_a_source(None);
    let feishu = RecordingMessenger::new();
    feishu.chats.lock().chats = vec![
        FeishuDiscoveredChat { chat_id: GROUP.into(), name: "Group".into(), chat_mode: "group".into() },
        FeishuDiscoveredChat { chat_id: "oc_team".into(), name: "Team Room".into(), chat_mode: "group".into() },
    ];
    feishu.chats.lock().group_scope = Some(true);
    svc.set_messenger(feishu.clone() as Arc<dyn FeishuMessenger>);
    Fixture { svc, bridge, feishu, dir }
}

fn flat(blocks: Vec<BlockSnapshot>) -> Fixture {
    fixture_with(blocks, "flat")
}

/// A message: `mentions` are (open id, name); `reply_to` sets root and parent.
fn message(event: &str, id: &str, sender: &str, chat_type: &str, text: &str, mentions: &[(&str, &str)], reply_to: Option<&str>) -> Value {
    let mut content = text.to_string();
    let mut list = Vec::new();
    for (i, (open_id, name)) in mentions.iter().enumerate() {
        let key = format!("@_user_{}", i + 1);
        content = format!("{key} {content}");
        list.push(json!({ "key": key, "id": { "open_id": open_id }, "name": name }));
    }
    let mut msg = json!({
        "message_id": id, "chat_id": if chat_type == "p2p" { "oc_dm" } else { GROUP }, "chat_type": chat_type,
        "message_type": "text", "content": json!({ "text": content }).to_string(), "mentions": list
    });
    if let Some(root) = reply_to {
        msg["root_id"] = json!(root);
        msg["parent_id"] = json!(root);
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "im.message.receive_v1" },
        "event": { "sender": { "sender_id": { "open_id": sender }, "sender_type": "user" }, "message": msg }
    })
}

fn group_msg(event: &str, id: &str, sender: &str, text: &str, mention: bool) -> Value {
    let mentions: &[(&str, &str)] = if mention { &[(BOT, "Fugue")] } else { &[] };
    message(event, id, sender, "group", text, mentions, None)
}

fn card_action(event: &str, message_id: &str, chat: &str, value: Value, form: Option<Value>) -> Value {
    let mut action = json!({ "value": value });
    if let Some(form) = form {
        action["form_value"] = form;
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "card.action.trigger" },
        "event": { "operator": { "open_id": OWNER }, "context": { "open_message_id": message_id, "open_chat_id": chat }, "action": action }
    })
}

async fn deliver(fx: &Fixture, payload: Value) -> Option<Value> {
    fx.svc.handle_inbound_payload(payload.to_string().as_bytes()).await
}

/// Every card sent anywhere, as text.
fn cards(fx: &Fixture) -> Vec<String> {
    fx.feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Post { card, .. } | Sent::Reply { card, .. } | Sent::Patch { card, .. } => Some(card.to_string()),
            _ => None,
        })
        .collect()
}

fn posts_to(fx: &Fixture, chat: &str) -> Vec<(String, Value)> {
    fx.feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Post { receive_id, card, id, .. } if receive_id == chat => Some((id, card)),
            _ => None,
        })
        .collect()
}

fn group_of(fx: &Fixture, chat: &str) -> Option<String> {
    fx.svc.topics.read().group_binding_for_chat(chat).map(|g| g.block_id.clone())
}

// MARK: - `/bind`, `/unbind` and the picker

#[tokio::test]
async fn bind_with_a_name_binds_the_one_matching_terminal_and_says_the_next_message_starts_an_agent() {
    let fx = flat(vec![block("block:a", "zsh", None), block("block:b", "zsh", None)]);
    fx.bridge.update("block:b", |b| b.title = "deploy shell".into());
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "/bind deploy", true)).await;
    assert_eq!(group_of(&fx, GROUP).as_deref(), Some("block:b"));
    let notice = posts_to(&fx, GROUP);
    assert_eq!(notice.len(), 1, "{:?}", fx.feishu.sent());
    let text = notice[0].1.to_string();
    assert!(text.contains("Group Bound to Terminal Tab") && text.contains("Your next message starts Codex"), "{text}");
    let listed = fx.svc.handle_groups_rpc("feishu.groups.list", &json!({})).await.unwrap();
    assert_eq!(listed["groups"][0]["block_id"], json!("block:b"));
    assert_eq!(fx.svc.status().group_bindings.len(), 1);
}

#[tokio::test]
async fn bind_without_a_name_posts_the_picker_whose_submit_binds_the_group() {
    let fx = flat(vec![block("block:a", "zsh", None), block("block:c", "codex", Some("codex"))]);
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "/bind", true)).await;
    let picker = cards(&fx).into_iter().find(|c| c.contains("group_bind_submit")).expect("picker");
    assert!(picker.find("block:c").unwrap() < picker.find("block:a").unwrap(), "agents first: {picker}");
    let answer = deliver(
        &fx,
        card_action("ev2", "om_picker", GROUP, json!({ "op": "group_bind_submit", "chat": GROUP }), Some(json!({ "target_pane": "block:a" }))),
    )
    .await
    .unwrap();
    assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");
    assert_eq!(group_of(&fx, GROUP).as_deref(), Some("block:a"));
    let cancel = deliver(&fx, card_action("ev3", "om_picker2", GROUP, json!({ "op": "group_bind_cancel", "chat": GROUP }), None)).await.unwrap();
    assert!(cancel.to_string().contains("Binding cancelled."));
}

#[tokio::test]
async fn unbind_releases_the_group_and_says_so() {
    let fx = flat(vec![block("block:a", "zsh", None)]);
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "/bind", true)).await;
    deliver(&fx, card_action("ev2", "om_p", GROUP, json!({ "op": "group_bind_submit", "chat": GROUP }), Some(json!({ "target_pane": "block:a" })))).await;
    deliver(&fx, group_msg("ev3", "om_2", OWNER, "/unbind", true)).await;
    assert!(group_of(&fx, GROUP).is_none());
    assert!(cards(&fx).iter().any(|c| c.contains("Group Unbound") && c.contains("keeps running")));
    deliver(&fx, group_msg("ev4", "om_3", OWNER, "/unbind", true)).await;
    assert!(cards(&fx).iter().any(|c| c.contains("This group is not bound to a terminal tab.")));
}

// MARK: - Messages in a bound group

#[tokio::test]
async fn a_bound_group_brings_the_running_agents_topic_in_and_types_the_owners_message() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    let root = fx.svc.topics.read().binding("block:c").map(|b| b.root_message_id.clone()).expect("the topic moved into the group");
    assert!(posts_to(&fx, GROUP).iter().any(|(id, card)| *id == root && card.to_string().contains("open_share_picker")), "the root card in the group has the share button");
    // Mention-free: the group has no other bots and the app may read every message.
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "run the tests", false)).await;
    // Codex: the text, then Enter once it shows (`agent_input`; its queue is not reachable here).
    assert_eq!(fx.bridge.writes(), vec!["run the tests", "\r"]);
}

#[tokio::test]
async fn a_bound_group_with_no_agent_starts_the_agent_again_with_the_message_as_its_task() {
    let fx = flat(vec![block("block:a", "zsh", None)]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "fix the build", true)).await;
    assert_eq!(fx.bridge.writes(), vec!["codex 'fix the build'\r"]);
    let binding = fx.svc.topics.read().binding("block:a").cloned().expect("a topic for the new agent");
    assert_eq!(binding.chat_id.as_deref(), Some(GROUP));
    assert_eq!(binding.layout_for_root(&binding.root_message_id), super::topics::SessionLayout::Flat);
    // A second message while the agent starts is not typed into the shell.
    deliver(&fx, group_msg("ev2", "om_2", OWNER, "and the docs", true)).await;
    assert_eq!(fx.bridge.writes().len(), 1);
    assert!(cards(&fx).iter().any(|c| c.contains("Agent Starting")));
}

/// A group's terminal whose `agent` ran on conversation `session` (its record names it) with
/// this setup of its own, and has exited.
async fn agent_exited(agent: &str, session: Option<&str>, own_setup: Option<bool>) -> Fixture {
    let fx = flat(vec![block("block:a", agent, Some(agent))]);
    *fx.bridge.own_setup.lock() = own_setup;
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    if let Some(id) = session {
        let mut topic = fx.svc.topics.read().binding("block:a").cloned().expect("its topic");
        topic.agent_session_key = Some(format!("{agent}:{id}"));
        fx.svc.topics.write().set_binding(topic);
    }
    fx.bridge.update("block:a", |b| (b.agent, b.program_name) = (None, "zsh".into()));
    fx.svc.sync_tick().await;
    fx.feishu.clear();
    fx
}

/// The cards saying that a message was not delivered since the feed was cleared.
fn undelivered(fx: &Fixture) -> Vec<String> {
    cards(fx).into_iter().filter(|c| c.contains("Message Not Delivered")).collect()
}

/// User report 2026-12-23: Codex ran in a group's terminal with a `CODEX_HOME` of its own, a
/// company's. It exited, and the next message started the usual `codex` with that message, on a
/// personal account. An agent that had a setup of its own, or of which nobody knows, is not
/// started, and the message goes nowhere.
#[tokio::test]
async fn a_message_starts_no_agent_on_another_account_than_the_last_one() {
    for (agent, session, own_setup, usual_folder, says) in [
        ("codex", Some("t-1"), Some(true), false, Some("adding `resume t-1`")),
        ("claude", Some("c-1"), Some(true), false, Some("adding `--resume c-1`")),
        // Its conversation is there under the same id, too: it is another account's all the same.
        ("codex", Some("t-1"), Some(true), true, Some("adding `resume t-1`")),
        ("codex", None, Some(true), false, Some("Start it in the terminal")),
        ("agy", Some("a-1"), Some(true), false, Some("adding `--conversation a-1`")),
        // Nobody noted it: a topic of before, or an agent that was gone at once.
        ("codex", Some("t-1"), None, false, Some("cannot tell which account")),
        ("claude", None, None, false, Some("cannot tell which account")),
        ("agy", Some("a-1"), None, false, Some("cannot tell which account")),
        ("codex", Some("t-1"), None, true, None),
        ("claude", Some("c-1"), None, true, None),
        ("agy", Some("a-1"), None, true, None),
        // The usual one, as before.
        ("codex", Some("t-1"), Some(false), false, None),
        ("claude", None, Some(false), false, None),
        ("agy", Some("a-1"), Some(false), false, None),
        // Nothing is known of how it chooses its account.
        ("cursor", None, None, false, None),
    ] {
        let case = format!("{agent} {session:?} own_setup={own_setup:?} usual_folder={usual_folder}");
        let fx = agent_exited(agent, session, own_setup).await;
        if usual_folder {
            fx.bridge.usual_folder.lock().push(format!("{agent}:{}", session.unwrap()));
        }
        for n in 1..=2 {
            deliver(&fx, group_msg(&format!("ev{n}"), &format!("om_{n}"), OWNER, "the secret plan", n == 1)).await;
            let Some(says) = says else { break };
            assert_eq!(undelivered(&fx).len(), n, "{case}: every such message is answered: {:?}", fx.feishu.sent());
            assert!(undelivered(&fx)[0].contains(says) && undelivered(&fx)[0].contains("Reopen by Hand"), "{case}: {:?}", undelivered(&fx));
        }
        let (typed, launches) = (fx.bridge.writes().concat(), fx.bridge.launches.lock().clone());
        if says.is_none() {
            assert_eq!(typed, format!("{agent} 'the secret plan'\r"), "{case}");
            assert!(undelivered(&fx).is_empty(), "{case}");
            continue;
        }
        assert!(typed.is_empty() && launches.is_empty(), "{case}: started {launches:?}, typed {typed:?}");
        // Another command of the agent's own is a message as any other.
        deliver(&fx, group_msg("ev3", "om_3", OWNER, "/compact the secret plan", true)).await;
        assert!(fx.bridge.writes().is_empty() && fx.bridge.launches.lock().is_empty(), "{case}");
        // The user asks for a new conversation: the usual agent, told nothing of it.
        deliver(&fx, group_msg("ev4", "om_4", OWNER, "/new", true)).await;
        assert_eq!(fx.bridge.writes(), [format!("{agent}\r")], "{case}");
    }
}

/// A remote host's agent is not looked into from here, nor are its conversations on this disk:
/// that says nothing of its account, and a message starts it again as before.
#[tokio::test]
async fn a_message_starts_a_remote_hosts_agent_again() {
    for agent in ["claude", "codex", "traex"] {
        let id = "block:a@H1";
        let fx = flat(vec![block(id, agent, Some(agent))]);
        fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": id })).await.unwrap();
        fx.svc.sync_tick().await;
        fx.bridge.update(id, |b| (b.agent, b.program_name) = (None, "zsh".into()));
        fx.svc.sync_tick().await;
        fx.feishu.clear();
        deliver(&fx, group_msg("ev1", "om_1", OWNER, "go on", true)).await;
        assert_eq!(fx.bridge.writes(), [format!("{agent} 'go on'\r")], "{agent}: {:?}", fx.feishu.sent());
        assert!(undelivered(&fx).is_empty(), "{agent}");
    }
}

/// What is known of the agent outlives its topic (a tab restored twice has none): the group keeps
/// it, also over a restart. A group bound once the agent has exited is told at once.
#[tokio::test]
async fn a_group_keeps_what_is_known_of_its_terminals_last_agent() {
    let fx = agent_exited("codex", None, Some(true)).await;
    fx.svc.topics.write().prune_archived_bindings(None, Some("block:a"), None);
    assert!(fx.svc.topics.write().flush());
    fx.svc.topics.write().wait_for_saves();
    let next = FeishuService::new(fx.dir.join("state"), fx.bridge.clone() as Arc<dyn ServerBridge>);
    next.replace_config_quietly(fx.svc.get_config());
    next.runtime.write().bot_identity.bot_open_id = Some(BOT.into());
    next.set_track_a_source(None);
    next.set_messenger(fx.feishu.clone() as Arc<dyn FeishuMessenger>);
    next.handle_inbound_payload(group_msg("ev1", "om_1", OWNER, "the secret plan", true).to_string().as_bytes()).await;
    assert!(fx.bridge.writes().is_empty() && fx.bridge.launches.lock().is_empty(), "{:?}", fx.bridge.writes());
    assert_eq!(undelivered(&fx).len(), 1, "{:?}", fx.feishu.sent());

    let fx = agent_exited("codex", Some("t-1"), Some(true)).await;
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "/unbind", true)).await;
    fx.feishu.clear();
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    let told = posts_to(&fx, GROUP).pop().expect("the notice").1.to_string();
    assert!(told.contains("messages sent here are not delivered") && told.contains("resume t-1") && !told.contains("Your next message starts"), "{told}");
}

/// An agent a message started again with its registered command, and that quit before it was seen
/// running: the next message starts it the same way, and is not left to the user.
#[tokio::test]
async fn a_message_after_a_registered_command_that_quit_at_once_starts_it_again() {
    let mut running = block("block:a", "codex", Some("codex"));
    running.agent_command = serde_json::from_value(json!({ "id": "cmd_lab", "name": "codex-lab", "state": "running" })).unwrap();
    let fx = flat(vec![running]);
    *fx.bridge.own_setup.lock() = Some(true);
    fx.bridge.registered.lock().push(("cmd_lab".into(), "codex".into()));
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    fx.bridge.update("block:a", |b| (b.agent, b.agent_command, b.program_name) = (None, None, "zsh".into()));
    fx.svc.sync_tick().await;
    // Each launch is over, its agent gone again, before the next message and with no sync between.
    fx.svc.set_sync_timing(super::sync::SyncTiming { launch_grace: 0.0, ..Default::default() });
    for n in 1..=2 {
        deliver(&fx, group_msg(&format!("ev{n}"), &format!("om_{n}"), OWNER, "fix the build", true)).await;
        assert!(undelivered(&fx).is_empty(), "message {n}: {:?}", undelivered(&fx));
        let launches = fx.bridge.launches.lock().clone();
        assert_eq!(launches.iter().filter(|l| l["command_id"] == "cmd_lab" && l["prompt"] == "fix the build").count(), n, "{launches:?}");
    }
    assert!(fx.bridge.writes().is_empty(), "no usual command: {:?}", fx.bridge.writes());
}

/// What is known only after the topic was last synced (the login shell takes its time after the
/// server's start) counts, though the agent does nothing until it exits.
#[tokio::test]
async fn an_idle_agents_setup_is_noted_before_it_exits() {
    for own_setup in [true, false] {
        let fx = flat(vec![block("block:a", "codex", Some("codex"))]);
        fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
        fx.svc.sync_tick().await;
        *fx.bridge.own_setup.lock() = Some(own_setup);
        fx.svc.reconcile_group_bindings().await;
        fx.bridge.update("block:a", |b| (b.agent, b.program_name) = (None, "zsh".into()));
        fx.svc.sync_tick().await;
        fx.feishu.clear();
        deliver(&fx, group_msg("ev1", "om_1", OWNER, "the secret plan", true)).await;
        assert_eq!((fx.bridge.writes().is_empty(), undelivered(&fx).len()), (own_setup, own_setup as usize), "{own_setup}: {:?}", fx.bridge.writes());
    }
}

/// A reply in a topic whose agent has exited, in a direct chat, never starts one again.
#[tokio::test]
async fn a_reply_to_an_exited_agents_topic_starts_nothing() {
    let (fx, root) = topic_in_dm().await;
    *fx.bridge.own_setup.lock() = Some(true);
    fx.svc.sync_tick().await;
    fx.bridge.update("block:c", |b| (b.agent, b.program_name) = (None, "zsh".into()));
    let shell = fx.bridge.get_block("block:c");
    assert!(fx.svc.finalize_exited_topic("block:c", shell, true, "the test").await);
    fx.feishu.clear();
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "the secret plan", &[], Some(&root))).await;
    assert!(fx.bridge.writes().is_empty() && fx.bridge.launches.lock().is_empty(), "{:?}", fx.bridge.writes());
    assert!(cards(&fx).iter().any(|c| c.contains("can no longer receive input")), "{:?}", fx.feishu.sent());
}

#[tokio::test]
async fn a_bound_terminal_running_another_program_is_not_typed_into() {
    let fx = flat(vec![block("block:a", "zsh", None)]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    fx.bridge.update("block:a", |b| b.program_name = "vim".into());
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "hello", true)).await;
    assert!(fx.bridge.writes().is_empty());
    assert!(cards(&fx).iter().any(|c| c.contains("The terminal tab is running vim")));
}

#[tokio::test]
async fn guests_get_a_read_only_notice_once_and_granted_members_reach_the_agent() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    deliver(&fx, group_msg("ev1", "om_1", GUEST, "let me in", true)).await;
    deliver(&fx, group_msg("ev2", "om_2", GUEST, "please", true)).await;
    deliver(&fx, group_msg("ev3", "om_3", GUEST, "chatter", false)).await;
    assert!(fx.bridge.writes().is_empty());
    assert_eq!(cards(&fx).iter().filter(|c| c.contains("Read-Only Group")).count(), 1);
    // The owner grants the whole group (outside a topic: a chat grant).
    deliver(&fx, message("ev4", "om_4", OWNER, "group", "/grant all", &[(BOT, "Fugue")], None)).await;
    deliver(&fx, group_msg("ev5", "om_5", GUEST, "now?", true)).await;
    assert_eq!(fx.bridge.writes(), vec!["now?", "\r"], "{:?}", cards(&fx));
}

#[tokio::test]
async fn a_group_whose_terminal_closed_is_released_and_told() {
    let fx = flat(vec![block("block:a", "zsh", None), block("block:b", "zsh", None)]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    fx.bridge.close("block:a");
    fx.svc.reconcile_group_bindings().await;
    assert!(group_of(&fx, GROUP).is_none());
    assert!(cards(&fx).iter().any(|c| c.contains("Terminal Tab Closed")));
}

/// The conversations blocks run, as the agents' own processes tell them (no records to read).
#[derive(Default)]
struct Conversations(Mutex<std::collections::HashMap<String, String>>);

impl Conversations {
    fn set(&self, block: &str, key: &str) {
        self.0.lock().insert(block.into(), key.into());
    }
}

impl TrackASource for Conversations {
    fn read(&self, _: &BlockSnapshot, _: bool) -> Option<TrackAReading> {
        None
    }
    fn resumed_session_key(&self, block: &BlockSnapshot) -> Option<String> {
        self.0.lock().get(&block.block_id).cloned()
    }
}

/// A message reaching a group whose tab just closed, before any reconcile tick, goes to the tab
/// that already resumed the tab's conversation, and the group follows it there.
#[tokio::test]
async fn a_message_to_a_closed_tabs_group_goes_to_the_tab_that_resumed_its_conversation() {
    let fx = flat(vec![block("block:old", "claude", Some("claude"))]);
    let conversations = Arc::new(Conversations::default());
    conversations.set("block:old", "claude:s1");
    fx.svc.set_track_a_source(Some(Arc::clone(&conversations) as Arc<dyn TrackASource>));
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:old" })).await.unwrap();
    fx.svc.reconcile_group_bindings().await;
    let recorded = fx.svc.topics.read().group_binding_for_chat(GROUP).and_then(|g| g.agent_session_key.clone());
    assert_eq!(recorded.as_deref(), Some("claude:s1"));

    fx.bridge.close("block:old");
    fx.bridge.add(block("block:new", "claude", Some("claude")));
    conversations.set("block:new", "claude:s1");
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "carry on", true)).await;
    assert_eq!(group_of(&fx, GROUP).as_deref(), Some("block:new"));
    let typed: Vec<String> = fx.bridge.writes.lock().iter().filter(|(b, _)| b == "block:new").map(|(_, d)| d.clone()).collect();
    assert!(typed.iter().any(|d| d.contains("carry on")), "the message reached the new tab: {typed:?} {:?}", cards(&fx));
    assert!(cards(&fx).iter().any(|c| c.contains("Group Follows Resumed Session")));
    assert!(!cards(&fx).iter().any(|c| c.contains("Terminal Tab Closed")));
}

#[tokio::test]
async fn binding_a_group_to_another_terminal_tells_the_terminals_old_group() {
    let fx = flat(vec![block("block:a", "zsh", None)]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:a" })).await.unwrap();
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": "oc_team", "block_id": "block:a" })).await.unwrap();
    assert!(group_of(&fx, GROUP).is_none());
    assert_eq!(group_of(&fx, "oc_team").as_deref(), Some("block:a"));
    assert!(posts_to(&fx, GROUP).iter().any(|(_, c)| c.to_string().contains("Terminal Tab Moved")));
}

#[tokio::test]
async fn the_tab_menu_creates_a_group_and_binds_it() {
    let fx = flat(vec![block("block:a", "zsh", None)]);
    let created = fx.svc.handle_groups_rpc("feishu.groups.create_and_bind", &json!({ "block_id": "block:a" })).await.unwrap();
    let chat = created["chat_id"].as_str().unwrap().to_string();
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::CreateChat { owner_open_id, .. } if owner_open_id == OWNER)));
    assert_eq!(group_of(&fx, &chat).as_deref(), Some("block:a"));
    let removed = fx.svc.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": chat })).await.unwrap();
    assert_eq!(removed["removed"], json!(true));
}

// MARK: - Mention rules and `/primary`

#[tokio::test]
async fn with_another_bot_in_the_group_unmentioned_messages_wait_until_primary() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    fx.feishu.chats.lock().bots.insert(GROUP.into(), vec![FeishuChatBot::new(BOT, "Fugue"), FeishuChatBot::new("ou_other_bot", "Helper")]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "not for you", false)).await;
    assert!(fx.bridge.writes().is_empty(), "another bot is here: an @mention is needed");
    deliver(&fx, group_msg("ev2", "om_2", OWNER, "/primary", true)).await;
    assert_eq!(fx.svc.topics.read().primary_bot_override(GROUP), Some(true));
    assert!(cards(&fx).iter().any(|c| c.contains("Primary Bot") && c.contains("is now this group's primary bot")));
    deliver(&fx, group_msg("ev3", "om_3", OWNER, "now for you", false)).await;
    assert_eq!(fx.bridge.writes(), vec!["now for you", "\r"]);
    // A message naming the other bot stays that bot's.
    deliver(&fx, message("ev4", "om_4", OWNER, "group", "helper do it", &[("ou_other_bot", "Helper")], None)).await;
    assert_eq!(fx.bridge.writes().len(), 2);
    deliver(&fx, group_msg("ev5", "om_5", OWNER, "/primary auto", true)).await;
    assert_eq!(fx.svc.topics.read().primary_bot_override(GROUP), None);
}

/// A quoted reply needs no @mention, whether it quotes a card of the terminal's or a message its
/// agent sent there itself (`fugue feishu send`).
#[tokio::test]
async fn a_reply_to_a_message_the_agent_sent_reaches_it_without_a_mention() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    fx.feishu.chats.lock().bots.insert(GROUP.into(), vec![FeishuChatBot::new(BOT, "Fugue"), FeishuChatBot::new("ou_other_bot", "Helper")]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    let sent = fx.svc.handle_feishu_cli("send", &json!({ "text": "The report." }), Some("block:c")).await.unwrap();
    let report = sent["message_id"].as_str().unwrap();
    deliver(&fx, message("ev1", "om_1", OWNER, "group", "not for you", &[], Some("om_someones"))).await;
    assert!(fx.bridge.writes().is_empty(), "somebody else's message, with another bot here");
    deliver(&fx, message("ev2", "om_2", OWNER, "group", "shorter please", &[], Some(report))).await;
    assert_eq!(fx.bridge.writes().first().map(|w| w.contains("shorter please")), Some(true), "{:?}", fx.bridge.writes());
}

#[tokio::test]
async fn only_the_owner_chooses_the_primary_bot() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    deliver(&fx, group_msg("ev1", "om_1", GUEST, "/primary", true)).await;
    assert_eq!(fx.svc.topics.read().primary_bot_override(GROUP), None);
    assert!(cards(&fx).iter().any(|c| c.contains("Only the owner of this bot can choose")));
    deliver(&fx, message("ev2", "om_2", OWNER, "p2p", "/primary", &[], None)).await;
    assert!(cards(&fx).iter().any(|c| c.contains("Send /primary in a group chat")));
}

// MARK: - Sharing

/// A Codex terminal with a topic in the owner's direct messages.
async fn topic_in_dm() -> (Fixture, String) {
    let fx = fixture_with(vec![block("block:c", "codex", Some("codex"))], "topic");
    fx.svc.bind_launched_block("block:c", "session:work", String::new(), "om_dm_root".into(), Some("om_dm_card".into()), "Codex");
    (fx, "om_dm_root".into())
}

#[tokio::test]
async fn share_with_a_group_name_moves_the_topic_and_tells_the_old_root() {
    let (fx, root) = topic_in_dm().await;
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "/share Team grant", &[], Some(&root))).await;
    let new_root = fx.svc.topics.read().binding("block:c").map(|b| b.root_message_id.clone()).unwrap();
    assert_ne!(new_root, root);
    assert!(posts_to(&fx, "oc_team").iter().any(|(id, _)| *id == new_root), "root card posted to Team Room");
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Reply { root: r, card, .. } if *r == root && card.to_string().contains("Topic Migrated to Group"))));
    let grants = fx.svc.handle_grants_rpc("feishu.grants.list", &json!({})).unwrap();
    assert_eq!(grants["grants"][0]["granteeOpenID"], json!("*"), "grant: the group may talk: {grants}");
    assert_eq!(grants["grants"][0]["chatID"], json!("oc_team"));
}

#[tokio::test]
async fn the_share_picker_opens_from_the_root_card_and_shares_to_a_new_group() {
    let (fx, root) = topic_in_dm().await;
    let opened = deliver(&fx, card_action("ev1", &root, "oc_dm", json!({ "op": "open_share_picker", "block": "block:c" }), None)).await.unwrap();
    assert_eq!(opened["toast"]["content"], json!("Opened group share picker."), "{opened}");
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Reply { root: r, card, .. } if *r == root && card.to_string().contains("share_topic_submit"))));
    let shared = deliver(
        &fx,
        card_action("ev2", "om_picker", "oc_dm", json!({ "op": "share_topic_submit", "block": "block:c" }), Some(json!({ "target_chat_id": super::share::NEW_GROUP_OPTION }))),
    )
    .await
    .unwrap();
    assert_eq!(shared["toast"]["type"], json!("success"), "{shared}");
    let created = fx.feishu.sent().into_iter().find_map(|s| match s {
        Sent::CreateChat { chat_id, .. } => Some(chat_id),
        _ => None,
    });
    let binding = fx.svc.topics.read().binding("block:c").cloned().unwrap();
    assert_eq!(binding.chat_id, created);
    let cancelled = deliver(&fx, card_action("ev3", "om_picker2", "oc_dm", json!({ "op": "share_topic_cancel", "block": "block:c" }), None)).await.unwrap();
    assert!(cancelled.to_string().contains("Topic share cancelled."));
}

#[tokio::test]
async fn the_root_cards_relay_button_posts_a_relay_launcher() {
    let (fx, root) = topic_in_dm().await;
    let answer = deliver(&fx, card_action("ev1", &root, "oc_dm", json!({ "op": "open_relay_launcher", "block": "block:c" }), None)).await.unwrap();
    assert_eq!(answer["toast"]["content"], json!("Opened Agent Relay launcher in chat."), "{answer}");
    assert!(cards(&fx).iter().any(|c| c.contains("Start Agent Relay")));
    // Someone else's press is refused.
    let mut other = card_action("ev2", &root, "oc_dm", json!({ "op": "open_relay_launcher", "block": "block:c" }), None);
    other["event"]["operator"]["open_id"] = json!(GUEST);
    let refused = deliver(&fx, other).await.unwrap();
    assert_eq!(refused["toast"]["type"], json!("warning"));
}

#[tokio::test]
async fn top_level_share_and_relay_act_on_the_focused_agent() {
    let fx = fixture_with(vec![block("block:c", "codex", Some("codex"))], "topic");
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "/relay review it", &[], None)).await;
    assert!(cards(&fx).iter().any(|c| c.contains("Start Agent Relay") && c.contains("review it")));
    deliver(&fx, message("ev2", "om_2", OWNER, "p2p", "/share", &[], None)).await;
    assert!(posts_to(&fx, "oc_dm").iter().any(|(_, c)| c.to_string().contains("share_topic_submit")), "{:?}", fx.feishu.sent());
}

#[tokio::test]
async fn a_root_card_has_the_relay_and_share_buttons() {
    let (fx, _) = topic_in_dm().await;
    let binding = fx.svc.topics.read().binding("block:c").cloned().unwrap();
    fx.svc.patch_all_topic_root_cards(&binding, binding.activity_state).await;
    let patched = fx.feishu.sent().into_iter().find_map(|s| match s {
        Sent::Patch { card, .. } => Some(card.to_string()),
        _ => None,
    });
    let patched = patched.expect("root card patched");
    assert!(patched.contains("open_relay_launcher") && patched.contains("open_share_picker"), "{patched}");
}

// MARK: - Quoted and forwarded messages

#[tokio::test]
async fn a_quoted_reply_opens_the_launcher_with_the_quoted_text() {
    let fx = fixture_with(vec![block("block:a", "zsh", None)], "topic");
    fx.feishu.chats.lock().messages.insert(
        "om_quoted".into(),
        vec![json!({ "message_id": "om_quoted", "msg_type": "text", "body": { "content": json!({ "text": "the build fails on CI" }).to_string() } })],
    );
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "look into this", &[], Some("om_quoted"))).await;
    let launcher = cards(&fx).into_iter().find(|c| c.contains("launcher_submit")).expect("launcher");
    assert!(launcher.contains("the build fails on CI"), "{launcher}");
    let draft = fx.svc.launcher.draft(&posts_to(&fx, "oc_dm")[0].0).unwrap();
    assert_eq!(draft.initial_prompt, "look into this");
    assert_eq!(draft.quoted_context.as_deref(), Some("the build fails on CI"));
}

#[tokio::test]
async fn a_quoted_fugue_card_of_a_running_agent_opens_a_relay_launcher() {
    const AGENT: &str = "block:0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0";
    let fx = fixture_with(vec![block(AGENT, "codex", Some("codex"))], "topic");
    let card = json!({ "elements": [{ "tag": "button", "value": { "op": "open_relay_launcher", "block": AGENT.to_lowercase() } }] });
    fx.feishu.chats.lock().messages.insert(
        "om_card".into(),
        vec![json!({ "message_id": "om_card", "msg_type": "interactive", "body": { "content": card.to_string() } })],
    );
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "continue", &[], Some("om_card"))).await;
    let relay = cards(&fx).into_iter().find(|c| c.contains("Start Agent Relay"));
    assert!(relay.is_some_and(|c| c.contains("continue")), "{:?}", fx.feishu.sent());
}

// MARK: - The owner

#[tokio::test]
async fn a_direct_message_from_the_target_records_the_owner() {
    let fx = fixture_with(vec![block("block:a", "zsh", None)], "topic");
    let mut cfg = fx.svc.get_config();
    cfg.owner_open_id.clear();
    fx.svc.replace_config_quietly(cfg);
    let before = fx.svc.status().pairing_revision;
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "hello", &[], None)).await;
    let status = fx.svc.status();
    assert_eq!(status.owner_open_id.as_deref(), Some(OWNER));
    assert!(status.pairing_revision > before);
}

#[tokio::test]
async fn an_unpaired_bot_pairs_with_its_owners_direct_messages_and_says_hello() {
    let fx = fixture_with(vec![block("block:a", "zsh", None)], "topic");
    let mut cfg = fx.svc.get_config();
    cfg.receive_id.clear();
    fx.svc.replace_config_quietly(cfg);
    let before = fx.svc.status().pairing_revision;
    deliver(&fx, message("ev1", "om_1", OWNER, "p2p", "hello", &[], None)).await;
    let cfg = fx.svc.get_config();
    assert_eq!((cfg.receive_id.as_str(), cfg.receive_id_type.as_str()), (OWNER, "open_id"));
    assert!(fx.svc.status().pairing_revision > before);
    assert!(posts_to(&fx, OWNER).iter().any(|(_, c)| c.to_string().contains("Fugue")), "the welcome card: {:?}", fx.feishu.sent());
    assert!(!cards(&fx).iter().any(|c| c.contains("launcher_submit")), "the pairing message is used up");
    // A stranger's message pairs nothing.
    let mut cfg = fx.svc.get_config();
    cfg.receive_id.clear();
    fx.svc.replace_config_quietly(cfg);
    deliver(&fx, message("ev2", "om_2", GUEST, "p2p", "hi", &[], None)).await;
    assert!(fx.svc.get_config().receive_id.is_empty());
}

#[tokio::test]
async fn a_new_owner_is_never_made_without_the_macs_user() {
    let fx = fixture_with(vec![block("block:a", "zsh", None)], "topic");
    let mut cfg = fx.svc.get_config();
    cfg.receive_id.clear();
    cfg.owner_open_id.clear();
    fx.svc.replace_config_quietly(cfg);
    deliver(&fx, message("ev1", "om_1", GUEST, "p2p", "make me the owner", &[], None)).await;
    let cfg = fx.svc.get_config();
    assert!(cfg.receive_id.is_empty() && cfg.owner_open_id.is_empty());
    assert!(fx.feishu.sent().is_empty());
}

#[tokio::test]
async fn an_owner_the_macs_user_allows_is_welcomed_once() {
    let fx = fixture_with(vec![block("block:a", "zsh", None)], "topic");
    let mut cfg = fx.svc.get_config();
    cfg.receive_id.clear();
    cfg.owner_open_id.clear();
    fx.svc.replace_config_quietly(cfg);
    // The app takes the event and asks; nothing is sent before the answer.
    let (tx, mut offered) = tokio::sync::mpsc::channel(4);
    fx.svc.subscribe_app_inbound(7, tx);
    let svc = fx.svc.clone();
    let taken = tokio::spawn(async move {
        let frame = offered.recv().await.unwrap();
        let event: Value = serde_json::from_slice(&frame.payload).unwrap();
        svc.app_inbound().claim(7, event["id"].as_str().unwrap()).unwrap();
    });
    deliver(&fx, message("ev1", "om_1", GUEST, "p2p", "hello", &[], None)).await;
    taken.await.unwrap();
    assert!(fx.feishu.sent().is_empty());

    // Someone else set in Settings is not the one who was asked about; the one allowed is.
    fx.svc.update_config(&json!({ "owner_open_id": GUEST, "receive_id": GUEST, "receive_id_type": "open_id" })).unwrap();
    for _ in 0..50 {
        if !posts_to(&fx, GUEST).is_empty() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(posts_to(&fx, GUEST).len(), 1, "the welcome card: {:?}", fx.feishu.sent());
    fx.svc.update_config(&json!({ "show_tools": false })).unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(30)).await;
    assert_eq!(posts_to(&fx, GUEST).len(), 1, "once");
}

#[tokio::test]
async fn a_topic_title_is_set_on_every_root_card() {
    let (fx, root) = topic_in_dm().await;
    let answer = fx.svc.handle_groups_rpc("feishu.topic.title", &json!({ "block_id": "block:c", "title": "  Release prep " })).await.unwrap();
    assert_eq!(answer["ok"], json!(true), "{answer}");
    assert_eq!(answer["title"], json!("Release prep"));
    assert_eq!(answer["updated_message_ids"], json!([root.clone()]));
    assert_eq!(fx.svc.topics.read().binding("block:c").unwrap().custom_topic_title.as_deref(), Some("Release prep"));
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Patch { message_id, card } if *message_id == root && card.to_string().contains("Release prep"))));
    let missing = fx.svc.handle_groups_rpc("feishu.topic.title", &json!({ "block_id": "block:none", "title": "x" })).await.unwrap();
    assert_eq!(missing["code"], json!("not_found"));
    let empty = fx.svc.handle_groups_rpc("feishu.topic.title", &json!({ "block_id": "block:c", "title": "  " })).await.unwrap();
    assert_eq!(empty["code"], json!("bad_request"));
}

#[tokio::test]
async fn pre_restart_group_bindings_survive_batched_restore_before_remaining_tabs_arrive() {
    // Simulates restart: feishu-topics.json loaded two bindings from the previous run, and
    // only the first restored tab has appeared when a reconcile tick runs.
    let fx = flat(vec![block("block:new-1", "zsh", None)]);
    {
        let mut topics = fx.svc.topics.write();
        topics.set_group_binding("oc_g1", "Group 1", "block:old-1", chrono::Utc::now());
        topics.set_group_binding("oc_g2", "Group 2", "block:old-2", chrono::Utc::now());
    }
    fx.svc.reconcile_group_bindings().await;
    assert_eq!(group_of(&fx, "oc_g1").as_deref(), Some("block:old-1"), "pre-restart binding must not be dropped during restore window");
    assert_eq!(group_of(&fx, "oc_g2").as_deref(), Some("block:old-2"), "unrestored batch binding must not be dropped during restore window");
    assert!(
        !cards(&fx).iter().any(|c| c.contains("Terminal Tab Closed")),
        "no unbind notice while tabs are restoring: {:?}",
        cards(&fx)
    );
}

#[tokio::test]
async fn batched_restore_migrates_metadata_spares_pending_tabs_and_still_unbinds_closed_tabs() {
    use super::topics::{SessionKeySources, TopicBinding};
    use chrono::{Duration as ChronoDuration, Utc};

    // Start with zero live blocks (app has not launched yet after reboot).
    let fx = flat(vec![]);
    let bound_at = Utc::now() - ChronoDuration::hours(5);
    {
        let mut topics = fx.svc.topics.write();
        topics.set_group_binding("oc_g1", "Group 1", "block:old-1", bound_at);
        topics.update_group_binding("oc_g1", |g| {
            g.observed_session_name = Some("obs-1".into());
            g.expected_chat_name = Some("Group 1".into());
            g.auto_rename_stopped = Some(true);
        });
        topics.set_group_binding("oc_g2", "Group 2", "block:old-2", bound_at);
        topics.update_group_binding("oc_g2", |g| {
            g.observed_session_name = Some("obs-2".into());
            g.expected_chat_name = Some("Group 2".into());
            g.auto_rename_stopped = Some(false);
        });
        topics.set_group_binding("oc_g3", "Group 3", "block:old-3", bound_at);

        // Record that old-2 previously ran Claude (no session key, idle zsh after restart).
        let mut archived = TopicBinding::new("block:old-2", "om_old_2", bound_at);
        archived.agent_name = "Claude Code".into();
        archived.agent_own_setup = Some(false);
        topics.archive_binding_for_resume(&archived, SessionKeySources::default(), true, bound_at);
    }

    let t0 = Utc::now();
    // 1. Even 10 minutes before the app launches (well past the 30 s restore window, within the
    // 15-minute no-App fallback cap), zero live blocks keeps everything and never starts the 30 s timer.
    fx.svc.reconcile_group_bindings_at(t0).await;
    fx.svc.reconcile_group_bindings_at(t0 + ChronoDuration::minutes(10)).await;
    assert_eq!(fx.svc.topics.read().group_bindings().len(), 3);
    assert!(cards(&fx).is_empty());

    // 2. Batch 1 arrives: tab 1 (plain zsh, no agent/session key) restores at t1.
    let t1 = t0 + ChronoDuration::minutes(10);
    fx.bridge.add(block("block:new-1", "zsh", None));
    fx.svc.note_restored_block_at("block:new-1", Some("block:old-1"), t1);
    fx.svc.reconcile_group_bindings_at(t1 + ChronoDuration::seconds(10)).await;

    let g1 = fx.svc.topics.read().group_binding_for_chat("oc_g1").cloned().expect("oc_g1 migrated");
    assert_eq!(g1.block_id, "block:new-1");
    assert_eq!(g1.bound_at, bound_at);
    assert_eq!(g1.observed_session_name.as_deref(), Some("obs-1"));
    assert_eq!(g1.expected_chat_name.as_deref(), Some("Group 1"));
    assert_eq!(g1.auto_rename_stopped, Some(true));
    assert_eq!(group_of(&fx, "oc_g2").as_deref(), Some("block:old-2"), "batch 2 spared");
    assert_eq!(group_of(&fx, "oc_g3").as_deref(), Some("block:old-3"), "batch 3 spared");
    assert!(cards(&fx).is_empty(), "no unbind notice during restore: {:?}", cards(&fx));

    // Inbound message to oc_g2 while batch 2 is still restoring does not unbind it.
    let mut msg_g2 = message("ev_restoring", "om_r1", OWNER, "group", "ping", &[(BOT, "Fugue")], None);
    msg_g2["event"]["message"]["chat_id"] = json!("oc_g2");
    deliver(&fx, msg_g2).await;
    assert_eq!(group_of(&fx, "oc_g2").as_deref(), Some("block:old-2"), "must not unbind while pending restore");
    assert!(posts_to(&fx, "oc_g2").is_empty());
    assert!(cards(&fx).iter().any(|c| c.contains("Terminal Tab Restoring")), "{:?}", cards(&fx));

    // 3. Batch 2 arrives 20 s later (sliding the restore grace window to t1 + 50 s).
    let t2 = t1 + ChronoDuration::seconds(20);
    fx.bridge.add(block("block:new-2", "zsh", None));
    fx.svc.note_restored_block_at("block:new-2", Some("block:old-2"), t2);
    assert_eq!(group_of(&fx, "oc_g2").as_deref(), Some("block:new-2"));

    // User genuinely closes restored tab 1 while tab 3 is still within its restore grace window:
    // tab 1 was seen live so oc_g1 unbinds immediately, while oc_g3 stays protected until t1 + 50 s.
    fx.bridge.close("block:new-1");
    fx.svc.reconcile_group_bindings_at(t1 + ChronoDuration::seconds(40)).await;
    assert!(group_of(&fx, "oc_g1").is_none(), "closed restored tab unbinds immediately");
    assert!(posts_to(&fx, "oc_g1").iter().any(|(_, c)| c.to_string().contains("Terminal Tab Closed")));
    assert_eq!(group_of(&fx, "oc_g2").as_deref(), Some("block:new-2"));
    assert_eq!(group_of(&fx, "oc_g3").as_deref(), Some("block:old-3"), "sliding grace protects batch 3");

    // Sending a message to oc_g2 now launches Claude (the previous agent of old-2) in block:new-2.
    let mut msg_launch = message("ev_launch", "om_r2", OWNER, "group", "continue work", &[(BOT, "Fugue")], None);
    msg_launch["event"]["message"]["chat_id"] = json!("oc_g2");
    deliver(&fx, msg_launch).await;
    assert_eq!(fx.bridge.writes(), vec!["claude 'continue work'\r"]);

    // 4. Once the restore grace window expires without tab 3 ever arriving, oc_g3 unbinds and notifies.
    fx.svc.reconcile_group_bindings_at(t2 + ChronoDuration::seconds(super::groups::RESTORE_GRACE_SECS + 1)).await;
    assert!(group_of(&fx, "oc_g3").is_none(), "genuinely un-restored tab eventually unbinds");
    assert!(posts_to(&fx, "oc_g3").iter().any(|(_, c)| c.to_string().contains("Terminal Tab Closed")));
    assert_eq!(group_of(&fx, "oc_g2").as_deref(), Some("block:new-2"), "healthy tab stays bound");
}

#[tokio::test]
async fn restore_migration_does_not_overwrite_a_new_tab_already_bound_to_another_group() {
    let fx = flat(vec![block("block:new-busy", "zsh", None)]);
    fx.svc.topics.write().set_group_binding("oc_old", "Old Group", "block:old-1", chrono::Utc::now());
    fx.svc
        .handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": "oc_other", "chat_name": "Other Group", "block_id": "block:new-busy" }))
        .await
        .unwrap();

    fx.svc.note_restored_block("block:new-busy", Some("block:old-1"));

    assert_eq!(group_of(&fx, "oc_other").as_deref(), Some("block:new-busy"), "existing group on new tab must not be overwritten");
    assert_eq!(group_of(&fx, "oc_old").as_deref(), Some("block:old-1"), "old group stays untouched rather than displacing oc_other");
}

#[tokio::test]
async fn single_bot_group_stays_mention_free_when_bot_identity_failed_at_boot_and_rebound() {
    // Simulates boot with unreachable network: server bot_identity stayed (None, None), while
    // the group has only this one bot and a Mac app is subscribed to app_inbound.
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    {
        let mut rt = fx.svc.runtime.write();
        rt.bot_identity.bot_open_id = None;
        rt.bot_identity.bot_name = None;
    }
    fx.feishu.chats.lock().bots.insert(GROUP.into(), vec![FeishuChatBot::new(BOT, "Fugue")]);
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    fx.svc.subscribe_app_inbound(42, tx);

    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "run the tests", false)).await;
    assert_eq!(fx.bridge.writes(), vec!["run the tests", "\r"], "single-bot group must stay mention-free even without bot_identity");
    assert!(rx.try_recv().is_err(), "flat group message must never leak to app_inbound");
    assert_eq!(fx.svc.status().inbound_forwarded, 0);

    // Rebinding the single-bot group must keep mention-free copy on the new root card.
    fx.svc.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": GROUP })).await.unwrap();
    fx.feishu.clear();
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    let root_card = posts_to(&fx, GROUP).into_iter().map(|(_, c)| c.to_string()).collect::<Vec<_>>().join("\n");
    assert!(
        root_card.contains("messages go straight to it") && !root_card.contains("@mention the bot"),
        "rebound single-bot group root card should stay mention-free: {root_card}"
    );
}

#[tokio::test]
async fn multi_bot_group_notifies_once_per_binding_keeps_separate_throttle_and_resets_on_rebind_or_roster_change() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    fx.feishu
        .chats
        .lock()
        .bots
        .insert(GROUP.into(), vec![FeishuChatBot::new(BOT, "Fugue"), FeishuChatBot::new("ou_other_bot", "Helper")]);
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    fx.svc.subscribe_app_inbound(42, tx);

    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    fx.feishu.clear();

    // 1. Owner's first plain unmentioned message in a multi-bot group does not reach the tab, does
    // not leak to app_inbound, and posts one explanation card.
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "lunch at noon?", false)).await;
    assert!(fx.bridge.writes().is_empty(), "multi-bot group still waits for @mention");
    assert!(rx.try_recv().is_err(), "server owns the bound flat group and must not forward to the app");
    assert_eq!(fx.svc.status().inbound_forwarded, 0);
    assert_eq!(cards(&fx).into_iter().filter(|c| c.contains("Mention Required")).count(), 1);

    // Separate throttle key: posting Mention Required must NOT consume the general mention-free notice throttle.
    assert!(
        fx.svc.should_post_mention_free_notice(GROUP, OWNER),
        "mention-required notice must not share throttle key with other mention-free notices"
    );

    // 2. Even after the 120s mention-free notice window resets, a second plain message on the SAME
    // binding & bot roster must NOT post another Mention Required card (at most once per binding).
    fx.svc.groups.clear_mention_free_notices_for_test();
    deliver(&fx, group_msg("ev2", "om_2", OWNER, "anyone there", false)).await;
    assert!(fx.bridge.writes().is_empty());
    assert!(rx.try_recv().is_err());
    assert_eq!(
        cards(&fx).into_iter().filter(|c| c.contains("Mention Required")).count(),
        1,
        "same binding and bot roster must never repeat Mention Required even after 120s"
    );

    // 3. A message mentioning another bot or non-owner chatter stays silent and is not forwarded.
    deliver(&fx, message("ev3", "om_3", OWNER, "group", "do something", &[("ou_other_bot", "Helper")], None)).await;
    deliver(&fx, group_msg("ev4", "om_4", GUEST, "lunch time", false)).await;
    assert!(fx.bridge.writes().is_empty());
    assert!(rx.try_recv().is_err());
    assert_eq!(cards(&fx).into_iter().filter(|c| c.contains("Mention Required")).count(), 1);

    // 4. Rebinding allows notifying once again for the new binding.
    fx.svc.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": GROUP })).await.unwrap();
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    fx.feishu.clear();
    deliver(&fx, group_msg("ev5", "om_5", OWNER, "after rebind", false)).await;
    deliver(&fx, group_msg("ev6", "om_6", OWNER, "second after rebind", false)).await;
    assert_eq!(cards(&fx).into_iter().filter(|c| c.contains("Mention Required")).count(), 1);

    // 5. Bot roster change (another bot joins) allows notifying once again.
    fx.feishu.chats.lock().bots.insert(
        GROUP.into(),
        vec![
            FeishuChatBot::new(BOT, "Fugue"),
            FeishuChatBot::new("ou_other_bot", "Helper"),
            FeishuChatBot::new("ou_ci_bot", "CI"),
        ],
    );
    fx.svc.groups.reset_roster();
    fx.feishu.clear();
    deliver(&fx, group_msg("ev7", "om_7", OWNER, "after new bot joined", false)).await;
    deliver(&fx, group_msg("ev8", "om_8", OWNER, "second after new bot joined", false)).await;
    assert_eq!(cards(&fx).into_iter().filter(|c| c.contains("Mention Required")).count(), 1);
}

#[tokio::test]
async fn bot_identity_recovers_on_long_connection_reconnect_and_clears_provisional_roster() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    {
        let mut rt = fx.svc.runtime.write();
        rt.bot_identity.bot_open_id = None;
        rt.bot_identity.bot_name = None;
    }
    fx.feishu
        .chats
        .lock()
        .bots
        .insert(GROUP.into(), vec![FeishuChatBot::new(BOT, "Fugue"), FeishuChatBot::new("ou_other_bot", "Helper")]);

    // While identity is unknown, multi-bot lookup includes both bots as provisional.
    let initial = fx.svc.bot_roster().other_bots(GROUP).await.unwrap();
    assert_eq!(initial.len(), 2);

    // Network comes back and long connection connects: server retries fetch_bot_identity and
    // clears the provisional roster cache.
    fx.feishu.chats.lock().bot_identity = Some(crate::im::FeishuBotIdentity {
        bot_name: Some("Fugue".into()),
        bot_open_id: Some(BOT.into()),
        avatar_url: None,
    });
    fx.svc.on_long_connection_state("connected".into(), None);
    for _ in 0..50 {
        if fx.svc.status().bot_open_id.as_deref() == Some(BOT) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(fx.svc.status().bot_open_id.as_deref(), Some(BOT));
    assert_eq!(fx.svc.status().bot_name.as_deref(), Some("Fugue"));
    let filtered = fx.svc.bot_roster().other_bots(GROUP).await.unwrap();
    assert_eq!(filtered, vec![FeishuChatBot::new("ou_other_bot", "Helper")]);
}

#[tokio::test]
async fn restarted_single_bot_group_rebinds_and_delivers_unmentioned_message_after_restore() {
    let fx = flat(vec![]);
    {
        let mut rt = fx.svc.runtime.write();
        rt.bot_identity.bot_open_id = None;
        rt.bot_identity.bot_name = None;
    }
    fx.feishu.chats.lock().group_scope = None;
    fx.feishu.chats.lock().bots.insert(GROUP.into(), vec![FeishuChatBot::new(BOT, "Fugue")]);
    fx.svc.topics.write().set_group_binding(GROUP, "Team", "block:old-1", chrono::Utc::now());

    // App restores the tab with a new block id and subscribes to app_inbound.
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    fx.svc.subscribe_app_inbound(55, tx);
    fx.bridge.add(block("block:new-1", "codex", Some("codex")));
    fx.svc.note_restored_block("block:new-1", Some("block:old-1"));

    // Owner sends an unmentioned message after restart: delivered directly to block:new-1.
    deliver(&fx, group_msg("ev_post_reboot", "om_post_reboot", OWNER, "resume tasks", false)).await;
    assert_eq!(fx.bridge.writes(), vec!["resume tasks", "\r"]);
    assert!(rx.try_recv().is_err(), "never forwarded to app");
    assert!(!cards(&fx).iter().any(|c| c.contains("Terminal Tab Closed")));
    assert!(!fx.svc.group_scope_missing(), "receiving an unmentioned group message proves group_scope");
}

/// In a group where the bot takes messages without an @mention, so it does the owner's commands.
#[tokio::test]
async fn an_unmentioned_auth_command_is_answered_where_the_bot_needs_no_mention() {
    let fx = fixture_with(vec![], "topic");
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    fx.svc.subscribe_app_inbound(44, tx);
    deliver(&fx, group_msg("ev1", "om_1", OWNER, "/auth status", false)).await;
    assert!(cards(&fx).iter().any(|c| c.contains("User OAuth")), "{:?}", fx.feishu.sent());
    assert!(rx.try_recv().is_err(), "offered to the app too");

    // Mention-free turned off: the command is not for this bot.
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "group_session_layout": "topic", "group_mention_free": false }));
    fx.svc.replace_config_quietly(cfg);
    fx.feishu.clear();
    let msg = group_msg("ev2", "om_2", OWNER, "/auth status", false).to_string();
    let Some(crate::inbound::FeishuInboundEvent::Message(msg)) = crate::inbound::parse_inbound_payload(msg.as_bytes()) else { panic!("a message") };
    assert!(!fx.svc.takes_unmentioned_command(&msg).await);
}

#[tokio::test]
async fn mention_free_disabled_stays_silent_and_still_accepts_mentions() {
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "group_session_layout": "flat", "group_mention_free": false }));
    fx.svc.replace_config_quietly(cfg);
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    fx.svc.subscribe_app_inbound(43, tx);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:c" })).await.unwrap();
    fx.feishu.clear();

    deliver(&fx, group_msg("ev1", "om_1", OWNER, "plain message", false)).await;
    deliver(&fx, group_msg("ev2", "om_2", OWNER, "second plain message", false)).await;
    assert!(fx.bridge.writes().is_empty());
    assert!(rx.try_recv().is_err(), "still owned by server, never leaked to app");
    let notices: Vec<String> = cards(&fx).into_iter().filter(|c| c.contains("Mention Required")).collect();
    assert!(notices.is_empty(), "mention-free disabled must stay silent, got: {notices:?}");

    deliver(&fx, group_msg("ev3", "om_3", OWNER, "with mention", true)).await;
    assert_eq!(fx.bridge.writes(), vec!["with mention", "\r"]);
}

#[tokio::test]
async fn restore_migration_does_not_steal_group_from_still_live_old_block() {
    // Review issue 2 (probe A): if old_block is still alive, a duplicate restore / bad client
    // passing restored_from_block_id must NOT move the group off the live block.
    let fx = flat(vec![block("block:live-old", "codex", Some("codex")), block("block:dup-new", "zsh", None)]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:live-old" })).await.unwrap();

    fx.svc.note_restored_block("block:dup-new", Some("block:live-old"));

    assert_eq!(
        group_of(&fx, GROUP).as_deref(),
        Some("block:live-old"),
        "group binding must stay on old block while old block is still alive"
    );
}

#[tokio::test]
async fn restoring_notice_is_throttled_for_unmentioned_messages_and_mentions_unbind() {
    // Review issue 3 (probe D): multiple unmentioned messages while pending restore must only
    // post one throttled card, and the copy must tell the user they can /unbind.
    let fx = flat(vec![]);
    fx.svc.topics.write().set_group_binding(GROUP, "Team", "block:old-1", chrono::Utc::now());

    deliver(&fx, group_msg("ev_r1", "om_r1", OWNER, "hello 1", false)).await;
    deliver(&fx, group_msg("ev_r2", "om_r2", OWNER, "hello 2", false)).await;
    deliver(&fx, group_msg("ev_r3", "om_r3", OWNER, "hello 3", false)).await;

    let restoring: Vec<String> = cards(&fx).into_iter().filter(|c| c.contains("Terminal Tab Restoring")).collect();
    assert_eq!(restoring.len(), 1, "unmentioned messages while restoring must be throttled: {restoring:?}");
    assert!(restoring[0].contains("/unbind"), "restoring notice must explain how to /unbind: {}", restoring[0]);
    assert_eq!(group_of(&fx, GROUP).as_deref(), Some("block:old-1"));

    // Owner can immediately escape the restoring state by sending /unbind.
    deliver(&fx, group_msg("ev_r4", "om_r4", OWNER, "/unbind", false)).await;
    assert!(group_of(&fx, GROUP).is_none(), "/unbind must work even while tab is pending restore");
}

#[tokio::test]
async fn non_restored_tab_does_not_start_restore_grace_or_drop_pre_restart_binding() {
    // Review issue 4 (probe B): a non-restored tab created by a schedule/CLI/launcher before the
    // Mac app restores must NOT start the 30 s grace countdown or drop pre-restart bindings.
    use chrono::{Duration as ChronoDuration, Utc};

    let fx = flat(vec![block("block:sched-1", "zsh", None)]);
    fx.svc.topics.write().set_group_binding(GROUP, "Team", "block:old-1", Utc::now() - ChronoDuration::hours(2));

    let t0 = Utc::now();
    fx.svc.reconcile_group_bindings_at(t0).await;
    fx.svc.reconcile_group_bindings_at(t0 + ChronoDuration::seconds(super::groups::RESTORE_GRACE_SECS + 10)).await;
    assert_eq!(
        group_of(&fx, GROUP).as_deref(),
        Some("block:old-1"),
        "non-restored tab must never start restore grace or drop pre-restart binding"
    );
    assert!(!cards(&fx).iter().any(|c| c.contains("Terminal Tab Closed")));

    // Later the app restores the tab -> binding migrates cleanly.
    let t_restore = t0 + ChronoDuration::seconds(super::groups::RESTORE_GRACE_SECS + 20);
    fx.bridge.add(block("block:new-1", "zsh", None));
    fx.svc.note_restored_block_at("block:new-1", Some("block:old-1"), t_restore);
    assert_eq!(group_of(&fx, GROUP).as_deref(), Some("block:new-1"));

    // Once restore evidence arrives (app connects), a genuinely un-restored pre-restart binding
    // is released after RESTORE_GRACE_SECS.
    fx.svc.topics.write().set_group_binding("oc_never", "Never Restored", "block:old-gone", Utc::now() - ChronoDuration::hours(2));
    fx.svc.reconcile_group_bindings_at(t_restore + ChronoDuration::seconds(super::groups::RESTORE_GRACE_SECS + 1)).await;
    assert!(group_of(&fx, "oc_never").is_none(), "after restore evidence + grace expiry, un-restored binding releases");
}

#[tokio::test]
async fn ensure_bot_identity_loaded_is_single_flight_and_backs_off_after_failure() {
    // Review issue 5: concurrent calls share one HTTP lookup, and a failure backs off so each
    // message does not stall or spam /bot/v3/info.
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    {
        let mut rt = fx.svc.runtime.write();
        rt.bot_identity.bot_open_id = None;
        rt.bot_identity.bot_name = None;
    }
    {
        let mut chats = fx.feishu.chats.lock();
        chats.bot_identity = None; // fail lookup
        chats.bot_identity_delay = Some(std::time::Duration::from_millis(60));
    }

    // Concurrent calls share a single in-flight request.
    let ((), (), ()) = tokio::join!(
        fx.svc.ensure_bot_identity_loaded(),
        fx.svc.ensure_bot_identity_loaded(),
        fx.svc.ensure_bot_identity_loaded(),
    );
    assert_eq!(fx.feishu.chats.lock().bot_identity_calls, 1, "concurrent callers must share one single-flight lookup");

    // Subsequent call right after failure hits backoff and makes 0 HTTP requests.
    fx.svc.ensure_bot_identity_loaded().await;
    assert_eq!(fx.feishu.chats.lock().bot_identity_calls, 1, "failed lookup must back off before retrying");

    // Long-connection reconnect clears backoff and loads identity once network recovers.
    {
        let mut chats = fx.feishu.chats.lock();
        chats.bot_identity_delay = None;
        chats.bot_identity = Some(crate::im::FeishuBotIdentity {
            bot_name: Some("Fugue".into()),
            bot_open_id: Some(BOT.into()),
            avatar_url: None,
        });
    }
    fx.svc.on_long_connection_state("connected".into(), None);
    for _ in 0..50 {
        if fx.svc.status().bot_open_id.as_deref() == Some(BOT) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(fx.svc.status().bot_open_id.as_deref(), Some(BOT));
}

#[tokio::test]
async fn seen_live_blocks_prunes_closed_unrelated_tabs_on_reconcile() {
    // Review issue 6: seen_live_blocks must not grow without bound as unrelated tabs open and close.
    let fx = flat(vec![block("block:bound", "codex", Some("codex"))]);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": GROUP, "block_id": "block:bound" })).await.unwrap();

    for i in 0..20 {
        let id = format!("block:ephemeral-{i}");
        fx.bridge.add(block(&id, "zsh", None));
    }
    fx.svc.reconcile_group_bindings().await;
    assert!(fx.svc.groups.seen_live_blocks_len_for_test() >= 21);

    for i in 0..20 {
        fx.bridge.close(&format!("block:ephemeral-{i}"));
    }
    fx.svc.reconcile_group_bindings().await;
    assert_eq!(
        fx.svc.groups.seen_live_blocks_len_for_test(),
        1,
        "closed unrelated tabs must be pruned from seen_live_blocks"
    );
}

#[tokio::test]
async fn reconcile_runtime_preserves_group_scope_unless_app_id_changes() {
    // Review issue 7: saving Feishu settings with the same app_id must NOT clear group_scope.
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    fx.svc.note_group_scope_observed();
    assert!(!fx.svc.group_scope_missing());

    // Saving config with the same app_id calls reconcile_runtime -> group_scope stays intact.
    let _ = fx.svc.update_config(&json!({ "enabled": false }));
    fx.svc.reconcile_runtime();
    assert!(!fx.svc.group_scope_missing(), "saving settings for the same bot must preserve group_scope");

    // Switching to a different app_id clears group_scope.
    let _ = fx.svc.update_config(&json!({ "app_id": "cli_other_bot" }));
    fx.svc.reconcile_runtime();
    assert!(fx.svc.group_scope_missing(), "switching bot app_id must clear group_scope");
}

#[tokio::test]
async fn aborted_bot_identity_leader_does_not_wedge_single_flight_and_followers_see_identity() {
    // Review2 issue 3 (probe A): aborting the leader mid-flight must never leave `in_flight`
    // wedged, and followers returning from `ensure_bot_identity_loaded` must already observe
    // `has_bot_identity() == true`.
    let fx = flat(vec![block("block:c", "codex", Some("codex"))]);
    {
        let mut rt = fx.svc.runtime.write();
        rt.bot_identity.bot_open_id = None;
        rt.bot_identity.bot_name = None;
    }
    {
        let mut chats = fx.feishu.chats.lock();
        chats.bot_identity = None; // slow failing lookup
        chats.bot_identity_delay = Some(std::time::Duration::from_millis(80));
    }

    // 1. Leader starts and is aborted mid-flight while the lookup fails.
    let svc_leader = Arc::clone(&fx.svc);
    let leader = tokio::spawn(async move {
        svc_leader.ensure_bot_identity_loaded().await;
    });
    tokio::time::sleep(std::time::Duration::from_millis(15)).await;
    leader.abort();
    let _ = leader.await;

    // Wait for the underlying slow failure to settle, then restore network + trigger reconnect.
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    {
        let mut chats = fx.feishu.chats.lock();
        chats.bot_identity_delay = None;
        chats.bot_identity = Some(crate::im::FeishuBotIdentity {
            bot_name: Some("Fugue".into()),
            bot_open_id: Some(BOT.into()),
            avatar_url: None,
        });
    }
    fx.svc.on_long_connection_state("connected".into(), None);
    for _ in 0..50 {
        if fx.svc.has_bot_identity() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert_eq!(
        fx.svc.status().bot_open_id.as_deref(),
        Some(BOT),
        "aborted leader must not leave single-flight wedged on subsequent reconnect"
    );

    // 2. Concurrent leader + follower on a slow succeeding fetch where leader is aborted mid-flight:
    // the follower must see `has_bot_identity() == true` immediately on return, with only 1 HTTP call.
    {
        let mut rt = fx.svc.runtime.write();
        rt.bot_identity.bot_open_id = None;
        rt.bot_identity.bot_name = None;
    }
    let calls_before = fx.feishu.chats.lock().bot_identity_calls;
    fx.feishu.chats.lock().bot_identity_delay = Some(std::time::Duration::from_millis(80));

    let svc_a = Arc::clone(&fx.svc);
    let leader2 = tokio::spawn(async move {
        svc_a.ensure_bot_identity_loaded().await;
    });
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    let svc_b = Arc::clone(&fx.svc);
    let follower = tokio::spawn(async move {
        svc_b.ensure_bot_identity_loaded().await;
        assert!(
            svc_b.has_bot_identity(),
            "follower must observe bot_identity already written upon ensure_bot_identity_loaded return"
        );
        assert_eq!(svc_b.status().bot_open_id.as_deref(), Some(BOT));
    });
    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    leader2.abort();
    let _ = leader2.await;
    follower.await.expect("follower assertion failed");
    assert_eq!(
        fx.feishu.chats.lock().bot_identity_calls - calls_before,
        1,
        "leader and follower must share one single-flight request"
    );
}

#[tokio::test]
async fn pre_restart_binding_releases_after_no_app_fallback_cap_and_uses_30s_window_when_app_connects() {
    // Review2 issue 4 (probe C): without any Terminal App connection or restore RPC (e.g.
    // ADE-only / headless / remote server), pre-restart bindings release after the fallback cap
    // instead of staying stuck in "Terminal Tab Restoring" forever.
    use chrono::{Duration as ChronoDuration, Utc};

    // Part 1: no App ever connects, only an unrelated tab exists.
    let fx = flat(vec![block("block:sched-only", "zsh", None)]);
    let t0 = Utc::now();
    fx.svc.topics.write().set_group_binding(GROUP, "Team", "block:old-headless", t0 - ChronoDuration::hours(2));

    fx.svc.reconcile_group_bindings_at(t0).await;
    assert_eq!(group_of(&fx, GROUP).as_deref(), Some("block:old-headless"));

    // Still spared 1 second before the 15-minute fallback cap.
    let just_before_cap = t0 + ChronoDuration::minutes(15) - ChronoDuration::seconds(1);
    fx.svc.reconcile_group_bindings_at(just_before_cap).await;
    assert_eq!(
        group_of(&fx, GROUP).as_deref(),
        Some("block:old-headless"),
        "pre-restart binding must be spared until the no-App fallback cap elapses"
    );
    assert!(fx.svc.is_group_binding_pending_restore("block:old-headless", just_before_cap));

    // At the 15-minute fallback cap: binding is released and "Terminal Tab Closed" is posted.
    let at_cap = t0 + ChronoDuration::minutes(15);
    assert!(!fx.svc.is_group_binding_pending_restore("block:old-headless", at_cap));
    fx.svc.reconcile_group_bindings_at(at_cap).await;
    assert!(group_of(&fx, GROUP).is_none(), "pre-restart binding must release after no-App fallback cap");
    assert!(
        cards(&fx).iter().any(|c| c.contains("Terminal Tab Closed")),
        "releasing expired pre-restart binding must notify the group"
    );

    // Part 2: App connects before the 15-minute cap -> reverts to the 30-second sliding window.
    let fx2 = flat(vec![block("block:sched-only-2", "zsh", None)]);
    fx2.svc.topics.write().set_group_binding(GROUP, "Team", "block:old-app", t0 - ChronoDuration::hours(2));
    fx2.svc.reconcile_group_bindings_at(t0).await;

    let app_connected_at = t0 + ChronoDuration::minutes(5);
    fx2.svc.note_app_connected_for_restore(app_connected_at);
    fx2.svc.reconcile_group_bindings_at(app_connected_at + ChronoDuration::seconds(20)).await;
    assert_eq!(
        group_of(&fx2, GROUP).as_deref(),
        Some("block:old-app"),
        "binding must stay spared inside the 30s window after App connects"
    );
    fx2.svc.reconcile_group_bindings_at(app_connected_at + ChronoDuration::seconds(31)).await;
    assert!(
        group_of(&fx2, GROUP).is_none(),
        "once App connects, un-restored binding must release after the 30s sliding window"
    );
}
