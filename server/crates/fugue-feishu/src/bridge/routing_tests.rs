//! Topic routing against the service with a fake bridge and a recording messenger. Ported from
//! the app's FeishuPaneRouteTests (the routes, their topics, the checks, the session defaults).

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use chrono::{TimeZone, Utc};
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, LayoutNode, SessionSnapshot, WindowSnapshot};
use parking_lot::Mutex;
use serde_json::{json, Value};
use tokio::sync::broadcast;

use super::RouteChat;
use crate::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use crate::bridge::sync::SyncTiming;
use crate::bridge::topics::SessionLayout;
use crate::im::{FeishuChatInfo, FeishuDiscoveredChat};
use crate::FeishuService;
use fugue_conversations::ServerBridge;

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const BLOCK: &str = "block:a";
const WORK: &str = "session:work";
const TEAM: &str = "oc_team";
const SCHEDULED: &str = "oc_scheduled";

struct Bridge {
    sessions: Mutex<Vec<SessionSnapshot>>,
}

fn block(id: &str, session: &str, agent: Option<&str>) -> BlockSnapshot {
    let program = agent.unwrap_or("zsh");
    serde_json::from_value(json!({
        "block_id": id, "window_id": format!("window:{id}"), "session_id": session, "title": program,
        "label": null, "program_name": program, "cwd": "/tmp", "cols": 80, "rows": 24, "cell_width": 8,
        "cell_height": 16, "pid": 10, "foreground_group": 10, "starting": false, "exited": null,
        "output_seq": 0, "statuses": {}, "agent": agent
    }))
    .unwrap()
}

impl Bridge {
    fn add_session(&self, id: &str) {
        self.sessions.lock().push(SessionSnapshot {
            session_id: id.into(),
            label: id.trim_start_matches("session:").into(),
            cwd: "/tmp".into(),
            active_window_id: None,
            revision: 0,
            windows: Vec::new(),
        });
    }

    fn add(&self, block: BlockSnapshot) {
        let mut sessions = self.sessions.lock();
        let session = sessions.iter_mut().find(|s| s.session_id == block.session_id).expect("the block's session");
        session.windows.push(WindowSnapshot {
            window_id: block.window_id.clone(),
            session_id: block.session_id.clone(),
            label: String::new(),
            focused_block_id: block.block_id.clone(),
            layout: LayoutNode::Terminal { block_id: block.block_id.clone() },
            floating: Vec::new(),
            zoomed_block_id: None,
            blocks: vec![block],
            activity: None,
            muted: false,
            recent_focus: Vec::new(),
        });
    }

    fn update(&self, id: &str, f: impl FnOnce(&mut BlockSnapshot)) {
        let mut sessions = self.sessions.lock();
        if let Some(b) = sessions.iter_mut().flat_map(|s| s.windows.iter_mut()).flat_map(|w| w.blocks.iter_mut()).find(|b| b.block_id == id) {
            f(b);
            b.output_seq += 1;
        }
    }

    fn close(&self, id: &str) {
        for s in self.sessions.lock().iter_mut() {
            s.windows.retain(|w| w.blocks.iter().all(|b| b.block_id != id));
        }
    }

    fn close_session(&self, id: &str) {
        self.sessions.lock().retain(|s| s.session_id != id);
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
    fn write_block(&self, _: &str, _: &[u8]) -> Result<()> {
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

fn config(bridge: Value) -> FeishuConfigDto {
    FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        owner_open_id: OWNER.into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        bridge: Some(bridge),
        // `SCHEDULED` is the scheduled tasks' own group.
        schedule: Some(json!({ "default_target": SCHEDULED })),
        ..FeishuConfigDto::default()
    }
}

/// One session (`WORK`) with `blocks`; the bot is in the groups Team Room (a topic group), Ops
/// and the scheduled tasks' group, and in a direct chat.
fn fixture_with(blocks: Vec<BlockSnapshot>, bridge_settings: Value) -> Fixture {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    let dir = std::env::temp_dir().join(format!("fugue-feishu-routes-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).unwrap();
    let bridge = Arc::new(Bridge { sessions: Mutex::new(Vec::new()) });
    bridge.add_session(WORK);
    for b in blocks {
        bridge.add(b);
    }
    let svc = FeishuService::new(dir.join("state"), bridge.clone() as Arc<dyn ServerBridge>);
    svc.replace_config_quietly(config(bridge_settings));
    svc.set_track_a_source(None);
    svc.set_sync_timing(SyncTiming {
        min_patch_interval: 0.0,
        send_retry_delays: [Duration::ZERO; 3],
        auto_bind_delay: 0.0,
        ..SyncTiming::default()
    });
    let feishu = RecordingMessenger::new();
    {
        let mut chats = feishu.chats.lock();
        for (id, name, mode) in [(TEAM, "Team Room", "topic"), ("oc_ops", "Ops", "group"), (SCHEDULED, "Nightly", "group"), ("oc_direct", "Ada", "p2p")] {
            chats.names.insert(id.into(), name.into());
            chats.modes.insert(id.into(), mode.into());
        }
        chats.group_scope = Some(true);
    }
    svc.set_messenger(feishu.clone() as Arc<dyn FeishuMessenger>);
    Fixture { svc, bridge, feishu, dir }
}

fn fixture(blocks: Vec<BlockSnapshot>) -> Fixture {
    fixture_with(blocks, json!({}))
}

fn team() -> FeishuChatInfo {
    FeishuChatInfo { chat_id: TEAM.into(), name: "Team Room".into(), chat_mode: Some("topic".into()) }
}

fn posts(fx: &Fixture) -> Vec<(String, String)> {
    fx.feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Post { receive_id, id, .. } => Some((receive_id, id)),
            _ => None,
        })
        .collect()
}

fn route_chat(fx: &Fixture, block_id: &str) -> Option<String> {
    fx.svc.topics.read().pane_route(block_id).map(|r| r.chat_id.clone())
}

async fn failure(fx: &Fixture, method: &str, params: Value) -> (String, String) {
    let err = fx.svc.handle_routes_rpc(method, &params).await.expect_err("the request is refused");
    (err.code.to_string(), err.message)
}

// MARK: - A route and its topic

#[tokio::test]
async fn a_route_waits_for_the_agent_then_its_topic_opens_in_the_group_as_a_topic() {
    // Groups are flat and auto-binding is off: neither changes where a routed tab's topic opens.
    let fx = fixture_with(vec![block(BLOCK, WORK, None)], json!({ "group_session_layout": "flat", "auto_bind_agent_panes": false }));
    let set = fx.svc.handle_routes_rpc("feishu.route.set", &json!({ "block_id": "a", "chat_id": TEAM })).await.unwrap();
    assert_eq!(set["state"], json!("pending"), "{set}");
    assert_eq!(set["pane_id"], json!("a"));
    assert_eq!(set["block_id"], json!(BLOCK));
    assert_eq!(set["chat_id"], json!(TEAM));
    assert_eq!(set["chat_name"], json!("Team Room"));
    assert_eq!(set["chat_mode"], json!("topic"));
    assert_eq!(set["layout"], json!("topic"));
    assert!(set["routed_at"].as_str().is_some_and(|d| d.ends_with('Z')), "{set}");
    assert!(set.get("topic").is_none() && set.get("root_message_id").is_none());

    fx.svc.sync_tick().await;
    assert!(posts(&fx).is_empty(), "no agent runs in the tab yet");

    fx.bridge.update(BLOCK, |b| b.agent = Some("claude".into()));
    fx.svc.sync_tick().await;
    let sent = posts(&fx);
    assert_eq!(sent.len(), 1, "{:?}", fx.feishu.sent());
    assert_eq!(sent[0].0, TEAM, "the topic opens in the route's group, not the default target");
    let binding = fx.svc.topics.read().binding(BLOCK).cloned().expect("a topic");
    assert_eq!(binding.root_message_id, sent[0].1);
    assert_eq!(binding.layout_for_root(&binding.root_message_id), SessionLayout::Topic, "a topic even though groups are flat");
    assert_eq!(binding.chat_type_for_root(&binding.root_message_id), Some("group"));

    let status = fx.svc.handle_routes_rpc("feishu.route.status", &json!({ "block_id": BLOCK })).await.unwrap();
    assert_eq!(status["state"], json!("bound"), "{status}");
    assert_eq!(status["root_message_id"], json!(sent[0].1));
    assert_eq!(status["topic"], json!({ "root_message_id": sent[0].1, "layout": "topic", "chat_id": TEAM, "chat_type": "group" }));
}

#[tokio::test]
async fn an_unrouted_tab_gets_no_topic_while_auto_binding_is_off() {
    let fx = fixture_with(
        vec![block(BLOCK, WORK, Some("claude")), block("block:b", WORK, Some("claude"))],
        json!({ "auto_bind_agent_panes": false }),
    );
    fx.svc.topics.write().set_pane_route(TEAM, "Team Room", Some("topic"), BLOCK, Utc::now(), true);
    fx.svc.sync_tick().await;
    assert_eq!(posts(&fx).iter().map(|(to, _)| to.as_str()).collect::<Vec<_>>(), vec![TEAM]);
    assert!(fx.svc.topics.read().binding("block:b").is_none(), "only the routed tab opens a topic");
}

#[tokio::test]
async fn routing_a_tab_whose_agent_runs_opens_its_topic_at_once() {
    let fx = fixture(vec![block(BLOCK, WORK, Some("claude"))]);
    let set = fx.svc.route_block(BLOCK, &team()).await.unwrap();
    assert_eq!(set["state"], json!("bound"), "{set}");
    assert_eq!(posts(&fx).iter().map(|(to, _)| to.as_str()).collect::<Vec<_>>(), vec![TEAM]);
    assert!(set.get("warning").is_none());
}

#[tokio::test]
async fn a_topic_that_cannot_open_yet_is_a_warning_and_the_route_stays() {
    let fx = fixture(vec![block(BLOCK, WORK, Some("claude"))]);
    fx.feishu.fail_sends_after(Some(0));
    let set = fx.svc.route_block(BLOCK, &team()).await.unwrap();
    assert_eq!(set["state"], json!("pending"), "{set}");
    let warning = set["warning"].as_str().expect("a warning");
    assert!(warning.starts_with("The topic did not open yet (") && warning.ends_with("); Fugue tries again on its next pass"), "{warning}");
    assert_eq!(route_chat(&fx, BLOCK).as_deref(), Some(TEAM));
}

#[tokio::test]
async fn a_flat_group_binding_wins_over_a_route() {
    let fx = fixture_with(vec![block(BLOCK, WORK, Some("claude"))], json!({ "group_session_layout": "flat" }));
    {
        let mut topics = fx.svc.topics.write();
        topics.set_pane_route(TEAM, "Team Room", Some("topic"), BLOCK, Utc::now(), true);
        topics.set_group_binding("oc_ops", "Ops", BLOCK, Utc::now());
    }
    fx.svc.sync_tick().await;
    let sent = posts(&fx);
    assert!(!sent.is_empty() && sent.iter().all(|(to, _)| to == "oc_ops"), "the flat group gets the session: {sent:?}");
    let binding = fx.svc.topics.read().binding(BLOCK).cloned().unwrap();
    assert_eq!(binding.layout_for_root(&binding.root_message_id), SessionLayout::Flat);
    assert_eq!(fx.svc.route_status(BLOCK)["state"], json!("pending"), "the route waits; the topic is not in its group");

    let (code, message) = failure(&fx, "feishu.route.set", json!({ "block_id": BLOCK, "chat_id": TEAM })).await;
    assert_eq!(code, "conflict");
    assert_eq!(message, "This tab is bound to the flat group Ops (oc_ops); send /unbind there before routing it");
}

#[tokio::test]
async fn routing_a_live_tab_moves_its_topic_and_keeps_the_old_one() {
    let fx = fixture(vec![block(BLOCK, WORK, Some("codex"))]);
    fx.svc.bind_launched_block(BLOCK, WORK, String::new(), "om_dm_root".into(), Some("om_dm_card".into()), "Codex");
    let moved = fx.svc.handle_routes_rpc("feishu.route.set", &json!({ "block_id": BLOCK, "chat_id": TEAM })).await.unwrap();
    let new_root = fx.svc.topics.read().binding(BLOCK).map(|b| b.root_message_id.clone()).unwrap();
    assert_ne!(new_root, "om_dm_root");
    assert!(posts(&fx).contains(&(TEAM.to_string(), new_root.clone())), "a new root in the group: {:?}", fx.feishu.sent());
    assert!(
        fx.feishu.sent().iter().any(|s| matches!(s, Sent::Reply { root, card, .. } if root == "om_dm_root" && card.to_string().contains("Topic Migrated to Group"))),
        "the old topic says where the session went: {:?}",
        fx.feishu.sent()
    );
    assert_eq!(moved["state"], json!("bound"), "{moved}");
    assert_eq!(moved["root_message_id"], json!(new_root));
    assert_eq!(moved["previous_root_message_id"], json!("om_dm_root"));
    let binding = fx.svc.topics.read().binding(BLOCK).cloned().unwrap();
    assert!(binding.all_root_message_ids().contains(&"om_dm_root".to_string()), "the old topic stays a root of the tab");

    // Routed there already: nothing moves again.
    fx.feishu.clear();
    let again = fx.svc.handle_routes_rpc("feishu.route.set", &json!({ "block_id": BLOCK, "chat_id": TEAM })).await.unwrap();
    assert!(posts(&fx).is_empty());
    assert!(again.get("previous_root_message_id").is_none(), "{again}");
    assert_eq!(again["root_message_id"], json!(new_root));
}

#[tokio::test]
async fn a_move_that_fails_restores_the_previous_route() {
    let fx = fixture(vec![block(BLOCK, WORK, Some("codex"))]);
    fx.svc.bind_launched_block(BLOCK, WORK, String::new(), "om_dm_root".into(), Some("om_dm_card".into()), "Codex");
    let earlier = Utc.timestamp_opt(1_800_000_000, 0).unwrap();
    fx.svc.topics.write().set_pane_route("oc_ops", "Ops", Some("group"), BLOCK, earlier, true);
    fx.feishu.fail_sends_after(Some(0));

    let (code, message) = failure(&fx, "feishu.route.set", json!({ "block_id": BLOCK, "chat_id": TEAM })).await;
    assert_eq!(code, "internal_error");
    assert_eq!(
        message,
        "Could not move the tab's live topic into oc_team: the tab stayed busy or Feishu refused the card. Nothing changed; try again"
    );
    let route = fx.svc.topics.read().pane_route(BLOCK).cloned().expect("the previous route");
    assert_eq!((route.chat_id.as_str(), route.chat_name.as_str(), route.routed_at), ("oc_ops", "Ops", earlier));
    assert_eq!(fx.svc.topics.read().binding(BLOCK).map(|b| b.root_message_id.clone()).as_deref(), Some("om_dm_root"));

    // Without a previous route the tab is unrouted again.
    fx.svc.topics.write().remove_pane_route(BLOCK);
    let (code, _) = failure(&fx, "feishu.route.set", json!({ "block_id": BLOCK, "chat_id": TEAM })).await;
    assert_eq!(code, "internal_error");
    assert_eq!(route_chat(&fx, BLOCK), None);
}

#[tokio::test]
async fn clearing_a_route_leaves_the_topic_and_reports_what_was_cleared() {
    let fx = fixture(vec![block(BLOCK, WORK, Some("claude"))]);
    fx.svc.route_block(BLOCK, &team()).await.unwrap();
    let root = fx.svc.topics.read().binding(BLOCK).map(|b| b.root_message_id.clone()).unwrap();

    let cleared = fx.svc.handle_routes_rpc("feishu.route.clear", &json!({ "block_id": BLOCK })).await.unwrap();
    assert_eq!(cleared["cleared"], json!(true), "{cleared}");
    assert_eq!(cleared["previous_chat_id"], json!(TEAM));
    assert_eq!(cleared["state"], json!("unrouted"));
    assert_eq!(cleared["topic"]["root_message_id"], json!(root), "the topic stays where it is");
    assert!(cleared.get("chat_id").is_none());

    let again = fx.svc.handle_routes_rpc("feishu.route.clear", &json!({ "block_id": BLOCK })).await.unwrap();
    assert_eq!(again["cleared"], json!(false));
    assert!(again.get("previous_chat_id").is_none());

    let (code, message) = failure(&fx, "feishu.route.clear", json!({ "block_id": "block:gone" })).await;
    assert_eq!((code.as_str(), message.as_str()), ("not_found", "The terminal is no longer available"));
    let (code, _) = failure(&fx, "feishu.route.status", json!({ "block_id": "block:gone" })).await;
    assert_eq!(code, "not_found");
    let (code, message) = failure(&fx, "feishu.route.status", json!({})).await;
    assert_eq!((code.as_str(), message.as_str()), ("bad_request", "block_id required"));
}

// MARK: - The checks

#[tokio::test]
async fn groups_fugue_cannot_use_are_refused_without_falling_back_to_the_default_target() {
    let fx = fixture(vec![block(BLOCK, WORK, Some("claude"))]);
    let set = |chat: &str| json!({ "block_id": BLOCK, "chat_id": chat });

    let (code, message) = failure(&fx, "feishu.route.set", set("ou_someone")).await;
    assert_eq!((code.as_str(), message.as_str()), ("bad_request", "A Feishu group chat ID starts with oc_: ou_someone"));

    let (code, message) = failure(&fx, "feishu.route.set", set("oc_missing")).await;
    assert_eq!(code, "not_found");
    assert!(message.starts_with("Fugue cannot see Feishu group oc_missing: it does not exist or the bot is not in it ("), "{message}");

    let (code, message) = failure(&fx, "feishu.route.check", json!({ "chat_id": "oc_direct" })).await;
    assert_eq!((code.as_str(), message.as_str()), ("bad_request", "oc_direct is a direct chat, not a group"));

    let (code, message) = failure(&fx, "feishu.route.set", set(SCHEDULED)).await;
    assert_eq!(code, "conflict");
    assert_eq!(message, "Group oc_scheduled is reserved for scheduled tasks; route the tab to another group");

    let mut off = config(json!({}));
    off.enabled = false;
    fx.svc.replace_config_quietly(off);
    let (code, message) = failure(&fx, "feishu.route.set", set(TEAM)).await;
    assert_eq!(code, "permission_denied");
    assert_eq!(message, "The Feishu bridge is off or not configured, so no topic can open in oc_team");

    assert_eq!(route_chat(&fx, BLOCK), None, "no refused request leaves a route");
    assert!(fx.feishu.sent().is_empty(), "and nothing was posted anywhere");
}

#[tokio::test]
async fn a_check_answers_what_feishu_says_about_the_group_and_a_failure_has_the_rpc_shape() {
    let fx = fixture(vec![block(BLOCK, WORK, None)]);
    let checked = fx.svc.handle_routes_rpc("feishu.route.check", &json!({ "chat_id": " oc_team " })).await.unwrap();
    assert_eq!(checked, json!({ "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }));

    let refused = fx.svc.handle_routes_rpc("feishu.route.check", &json!({ "chat_id": "team" })).await.unwrap_err();
    assert_eq!(
        refused.rpc_value(),
        json!({ "failure": { "message": "A Feishu group chat ID starts with oc_: team", "code": "bad_request", "details": null } })
    );

    let (code, message) = failure(&fx, "feishu.route.set", json!({ "block_id": "block:gone", "chat_id": TEAM })).await;
    assert_eq!((code.as_str(), message.as_str()), ("not_found", "The terminal is no longer available"));
}

#[tokio::test]
async fn the_cli_routes_clears_and_reports_the_tab_it_runs_in() {
    let fx = fixture(vec![block(BLOCK, WORK, None)]);
    let err = fx.svc.handle_feishu_cli("route", &json!({}), None).await.unwrap_err();
    assert_eq!((err.code, err.message.as_str()), ("bad_request", "No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK"));

    let unrouted = fx.svc.handle_feishu_cli("route", &json!({}), Some("a")).await.unwrap();
    assert_eq!(unrouted, json!({ "pane_id": "a", "block_id": BLOCK, "state": "unrouted" }));
    let routed = fx.svc.handle_feishu_cli("route", &json!({ "chat_id": TEAM }), Some(BLOCK)).await.unwrap();
    assert_eq!(routed["state"], json!("pending"));
    assert_eq!(fx.svc.handle_feishu_cli("route", &json!({}), Some(BLOCK)).await.unwrap()["chat_id"], json!(TEAM));
    let cleared = fx.svc.handle_feishu_cli("route", &json!({ "clear": true }), Some(BLOCK)).await.unwrap();
    assert_eq!(cleared["cleared"], json!(true));

    let err = fx.svc.handle_feishu_cli("route", &json!({}), Some("block:gone")).await.unwrap_err();
    assert_eq!(err.code, "not_found");
    let err = fx.svc.handle_feishu_cli("route", &json!({ "chat_id": "oc_missing" }), Some(BLOCK)).await.unwrap_err();
    assert_eq!(err.code, "not_found");
}

// MARK: - Closed tabs

#[tokio::test]
async fn a_route_ends_with_its_tab_and_a_default_with_its_session() {
    let fx = fixture(vec![block(BLOCK, WORK, None), block("block:b", WORK, None)]);
    fx.bridge.add_session("session:other");
    fx.bridge.add(block("block:o", "session:other", None));
    let chat = RouteChat { chat_id: TEAM.into(), chat_name: "Team Room".into(), chat_mode: None };
    fx.svc.set_session_default_route("session:other", &chat, true).unwrap();
    fx.svc.route_block(BLOCK, &team()).await.unwrap();
    fx.svc.route_block("block:b", &team()).await.unwrap();

    fx.bridge.close(BLOCK);
    fx.bridge.close_session("session:other");
    fx.svc.reconcile_pane_routes();
    assert_eq!(route_chat(&fx, BLOCK), None, "the closed tab's route is gone");
    assert_eq!(route_chat(&fx, "block:b").as_deref(), Some(TEAM));
    assert!(fx.svc.topics.read().session_default_route("session:other").is_none(), "the closed session's default is gone");

    // Before any terminal exists nothing is dropped: they may not be open again yet.
    fx.bridge.close("block:b");
    fx.svc.reconcile_pane_routes();
    assert_eq!(route_chat(&fx, "block:b").as_deref(), Some(TEAM));
}

// MARK: - Session defaults

#[tokio::test]
async fn a_new_tab_inherits_its_sessions_default_group() {
    let fx = fixture(vec![block(BLOCK, WORK, None), block("block:b", WORK, None), block("block:c", WORK, None)]);
    assert!(!fx.svc.apply_inherited_default_route(WORK, BLOCK, true), "no default yet");

    let set = fx
        .svc
        .handle_routes_rpc("feishu.session_route.set", &json!({ "session_id": "work", "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }))
        .await
        .unwrap();
    assert_eq!(set, json!({ "session_id": WORK, "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }));
    assert!(fx.feishu.sent().is_empty());

    assert!(fx.svc.apply_inherited_default_route(WORK, BLOCK, true));
    let route = fx.svc.topics.read().pane_route(BLOCK).cloned().unwrap();
    assert_eq!((route.chat_id.as_str(), route.chat_name.as_str(), route.chat_mode.as_deref()), (TEAM, "Team Room", Some("topic")));
    assert_eq!(fx.svc.route_status(BLOCK)["state"], json!("pending"));

    // A tab that already has a route, or a flat group, keeps it.
    fx.svc.topics.write().set_pane_route("oc_ops", "Ops", None, "block:b", Utc::now(), true);
    assert!(!fx.svc.apply_inherited_default_route(WORK, "block:b", true));
    assert_eq!(route_chat(&fx, "block:b").as_deref(), Some("oc_ops"));
    fx.svc.replace_config_quietly(config(json!({ "group_session_layout": "flat" })));
    fx.svc.topics.write().set_group_binding("oc_ops", "Ops", "block:c", Utc::now());
    assert!(!fx.svc.apply_inherited_default_route(WORK, "block:c", true));
    assert_eq!(route_chat(&fx, "block:c"), None);

    let cleared = fx.svc.handle_routes_rpc("feishu.session_route.clear", &json!({ "session_id": WORK })).await.unwrap();
    assert_eq!(cleared, json!({ "session_id": WORK }));
    fx.svc.topics.write().remove_pane_route(BLOCK);
    assert!(!fx.svc.apply_inherited_default_route(WORK, BLOCK, true), "the default is cleared");
}

#[tokio::test]
async fn a_default_is_not_inherited_while_the_bridge_is_off_or_its_group_is_reserved() {
    let fx = fixture(vec![block(BLOCK, WORK, None)]);
    let chat = RouteChat { chat_id: TEAM.into(), chat_name: String::new(), chat_mode: None };
    fx.svc.set_session_default_route(WORK, &chat, true).unwrap();

    let mut off = config(json!({}));
    off.enabled = false;
    fx.svc.replace_config_quietly(off);
    assert!(!fx.svc.apply_inherited_default_route(WORK, BLOCK, true), "the bridge is off");
    let mut unconfigured = config(json!({}));
    unconfigured.app_secret = String::new();
    fx.svc.replace_config_quietly(unconfigured);
    assert!(!fx.svc.apply_inherited_default_route(WORK, BLOCK, true), "no credentials");

    // The group became the scheduled tasks' own after it was chosen.
    fx.svc.replace_config_quietly(config(json!({})));
    fx.svc.topics.write().set_session_default_route(WORK, Some((SCHEDULED, "Nightly", None)));
    assert!(!fx.svc.apply_inherited_default_route(WORK, BLOCK, true), "reserved for scheduled tasks");
    assert_eq!(route_chat(&fx, BLOCK), None);

    // A default without a name shows its id.
    fx.svc.topics.write().set_session_default_route(WORK, Some((TEAM, "", None)));
    assert!(fx.svc.apply_inherited_default_route(WORK, BLOCK, true));
    assert_eq!(fx.svc.topics.read().pane_route(BLOCK).map(|r| r.chat_name.clone()).as_deref(), Some(TEAM));
}

#[tokio::test]
async fn a_session_default_is_checked_without_asking_feishu() {
    let fx = fixture(vec![block(BLOCK, WORK, None)]);
    let set = |params: Value| failure(&fx, "feishu.session_route.set", params);
    let (code, message) = set(json!({ "session_id": WORK, "chat_id": "ou_someone" })).await;
    assert_eq!((code.as_str(), message.as_str()), ("bad_request", "A Feishu group chat ID starts with oc_: ou_someone"));
    let (code, message) = set(json!({ "session_id": WORK, "chat_id": "oc_direct", "chat_mode": "p2p" })).await;
    assert_eq!((code.as_str(), message.as_str()), ("bad_request", "oc_direct is a direct chat, not a group"));
    let (code, _) = set(json!({ "session_id": WORK, "chat_id": SCHEDULED })).await;
    assert_eq!(code, "conflict");
    let (code, message) = set(json!({ "session_id": "session:gone", "chat_id": TEAM })).await;
    assert_eq!((code.as_str(), message.as_str()), ("not_found", "No matching live session"));
    let (code, message) = set(json!({ "session_id": WORK })).await;
    assert_eq!((code.as_str(), message.as_str()), ("bad_request", "chat_id required"));
    let (code, _) = failure(&fx, "feishu.session_route.clear", json!({ "session_id": "session:gone" })).await;
    assert_eq!(code, "not_found");
    assert!(fx.svc.topics.read().session_default_routes().is_empty());

    // A group Feishu was never asked about is accepted: the check is local.
    let set = fx.svc.handle_routes_rpc("feishu.session_route.set", &json!({ "session_id": WORK, "chat_id": "oc_unseen" })).await.unwrap();
    assert_eq!(set, json!({ "session_id": WORK, "chat_id": "oc_unseen", "chat_name": "oc_unseen" }));
    assert!(fx.svc.topics.read().recent_route_date("oc_unseen").is_some(), "a default just chosen is a recent group");
}

#[tokio::test]
async fn a_route_handed_back_for_a_restored_tab_is_set_without_feishu_and_is_not_recent() {
    let fx = fixture(vec![block(BLOCK, WORK, None), block("block:b", WORK, None)]);
    let chat = RouteChat::from_json(&json!({ "chat_id": "oc_unseen", "chat_name": "Unseen", "chat_mode": "topic" })).unwrap();
    fx.svc.restore_block_route(BLOCK, &chat).unwrap();
    let route = fx.svc.topics.read().pane_route(BLOCK).cloned().unwrap();
    assert_eq!((route.chat_id.as_str(), route.chat_name.as_str(), route.chat_mode.as_deref()), ("oc_unseen", "Unseen", Some("topic")));
    assert!(fx.svc.topics.read().recent_route_date("oc_unseen").is_none(), "restoring is nobody's fresh choice");

    for (chat, code) in [
        (json!({ "chat_id": "ou_someone" }), "bad_request"),
        (json!({ "chat_id": "oc_direct", "chat_mode": "p2p" }), "bad_request"),
        (json!({ "chat_id": SCHEDULED }), "conflict"),
    ] {
        let err = fx.svc.restore_block_route("block:b", &RouteChat::from_json(&chat).unwrap()).unwrap_err();
        assert_eq!(err.code, code, "{chat}");
    }
    assert_eq!(route_chat(&fx, "block:b"), None);
    assert!(RouteChat::from_json(&json!({ "chat_name": "No id" })).is_none());

    // A restored session's default is not a recent choice either, and its tabs inherit quietly.
    let default = RouteChat { chat_id: "oc_ops".into(), chat_name: "Ops".into(), chat_mode: None };
    fx.svc.set_session_default_route(WORK, &default, false).unwrap();
    assert!(fx.svc.apply_inherited_default_route(WORK, "block:b", false));
    assert_eq!(route_chat(&fx, "block:b").as_deref(), Some("oc_ops"));
    assert!(fx.svc.topics.read().recent_route_date("oc_ops").is_none());
    assert!(fx.feishu.sent().is_empty());
}

// MARK: - What a client shows

fn chat(id: &str, name: &str, mode: &str) -> FeishuDiscoveredChat {
    FeishuDiscoveredChat { chat_id: id.into(), name: name.into(), chat_mode: mode.into() }
}

#[tokio::test]
async fn the_groups_to_choose_from_leave_out_direct_and_reserved_chats_and_put_topic_and_recent_first() {
    let fx = fixture(vec![block(BLOCK, WORK, None)]);
    fx.svc.set_discovered_chats(vec![
        chat("oc_beta", "beta", "group"),
        chat("oc_alpha", "Alpha", "group"),
        chat("oc_gamma", "Gamma", ""),
        chat(TEAM, "Team Room", "topic"),
        chat("oc_direct", "Ada", "p2p"),
        chat(SCHEDULED, "Nightly", "group"),
        chat("ou_someone", "Not a chat", "group"),
        chat("oc_alpha", "Alpha again", "group"),
    ]);
    fx.svc.topics.write().record_recent_route_chat("oc_gamma", Utc::now());
    let listed = fx.svc.routable_topic_chats();
    assert_eq!(
        listed,
        vec![
            json!({ "id": TEAM, "name": "Team Room", "chat_mode": "topic", "recent": false }),
            json!({ "id": "oc_gamma", "name": "Gamma", "recent": true }),
            json!({ "id": "oc_alpha", "name": "Alpha", "chat_mode": "group", "recent": false }),
            json!({ "id": "oc_beta", "name": "beta", "chat_mode": "group", "recent": false }),
        ]
    );
}

#[tokio::test]
async fn refreshing_the_groups_asks_feishu_for_the_modes_it_does_not_know() {
    let fx = fixture(vec![block(BLOCK, WORK, None)]);
    let mut listed = vec![chat("oc_known", "Known", "group"), chat("oc_direct", "Ada", "")];
    {
        let mut chats = fx.feishu.chats.lock();
        for n in 0..22 {
            let id = format!("oc_room_{n:02}");
            chats.names.insert(id.clone(), format!("Room {n:02}"));
            chats.modes.insert(id.clone(), "topic".into());
            listed.push(chat(&id, &format!("Room {n:02}"), ""));
        }
    }
    fx.feishu.set_chats(Some(listed));
    let reply = fx.svc.handle_routes_rpc("feishu.routes.refresh_chats", &json!({})).await.unwrap();
    assert!(reply.get("error").is_none(), "{reply}");
    let chats = reply["chats"].as_array().unwrap();
    assert!(chats.iter().all(|c| c["id"] != json!("oc_direct")), "a chat Feishu calls p2p is left out: {reply}");
    assert_eq!(chats.len(), 23);
    assert_eq!(chats.iter().filter(|c| c["chat_mode"] == json!("topic")).count(), 19, "one refresh asks about 20 chats: {reply}");
    assert_eq!(chats.iter().filter(|c| c.get("chat_mode").is_none()).count(), 3);
    assert!(chats[..19].iter().all(|c| c["chat_mode"] == json!("topic")), "topic groups come first");

    // The next refresh learns the rest and keeps what it knows.
    let reply = fx.svc.handle_routes_rpc("feishu.routes.refresh_chats", &json!({})).await.unwrap();
    assert_eq!(reply["chats"].as_array().unwrap().iter().filter(|c| c["chat_mode"] == json!("topic")).count(), 22, "{reply}");

    fx.feishu.set_chats(None);
    let failed = fx.svc.handle_routes_rpc("feishu.routes.refresh_chats", &json!({})).await.unwrap();
    assert_eq!(failed["error"], json!("listing chats failed"));
    assert_eq!(failed["chats"].as_array().unwrap().len(), 23, "the groups known so far stay listed");

    let mut unconfigured = config(json!({}));
    unconfigured.app_id = String::new();
    fx.svc.replace_config_quietly(unconfigured);
    let reply = fx.svc.handle_routes_rpc("feishu.routes.refresh_chats", &json!({})).await.unwrap();
    assert_eq!(
        reply,
        json!({ "chats": [], "error": "Connect a Feishu bot above to configure session default groups and tab topic routing." })
    );
}

#[tokio::test]
async fn the_snapshot_lists_routes_flat_groups_session_defaults_and_groups() {
    let fx = fixture_with(
        vec![block(BLOCK, WORK, Some("claude")), block("block:b", WORK, None), block("block:c", WORK, None)],
        json!({ "group_session_layout": "flat" }),
    );
    fx.svc.set_discovered_chats(vec![chat(TEAM, "Team Room", "topic")]);
    let before = fx.svc.routes_fingerprint_source();
    fx.svc.route_block(BLOCK, &team()).await.unwrap();
    let bound = fx.svc.routes_fingerprint_source();
    assert_ne!(before, bound);
    let restored = RouteChat { chat_id: "oc_ops".into(), chat_name: "Ops".into(), chat_mode: None };
    fx.svc.restore_block_route("block:b", &restored).unwrap();
    assert_ne!(bound, fx.svc.routes_fingerprint_source(), "a route handed back counts as a change");
    fx.svc.topics.write().set_group_binding("oc_flat", "Flat", "block:c", Utc::now());
    fx.svc.set_session_default_route(WORK, &RouteChat { chat_id: TEAM.into(), chat_name: "Team Room".into(), chat_mode: None }, true).unwrap();
    // A route whose tab is gone is not shown.
    fx.svc.topics.write().set_pane_route(TEAM, "Team Room", None, "block:gone", Utc::now(), false);

    let got = fx.svc.handle_routes_rpc("feishu.routes.get", &json!({})).await.unwrap();
    assert_eq!(got["configured"], json!(true));
    assert_eq!(got["editable"], json!(true));
    let root = fx.svc.topics.read().binding(BLOCK).map(|b| b.root_message_id.clone()).unwrap();
    let routes = got["routes"].as_array().unwrap();
    assert_eq!(routes.len(), 2, "{got}");
    assert_eq!(routes[0]["block_id"], json!(BLOCK));
    assert_eq!(routes[0]["session_id"], json!(WORK));
    assert_eq!(routes[0]["chat_id"], json!(TEAM));
    assert_eq!(routes[0]["chat_name"], json!("Team Room"));
    assert_eq!(routes[0]["chat_mode"], json!("topic"));
    assert_eq!(routes[0]["state"], json!("bound"));
    assert_eq!(routes[0]["root_message_id"], json!(root));
    assert!(routes[0]["routed_at"].as_str().is_some_and(|d| chrono::DateTime::parse_from_rfc3339(d).is_ok()));
    assert_eq!(routes[1]["block_id"], json!("block:b"));
    assert_eq!(routes[1]["state"], json!("pending"));
    assert!(routes[1].get("root_message_id").is_none() && routes[1].get("chat_mode").is_none());
    assert_eq!(got["flat"], json!([{ "block_id": "block:c", "chat_id": "oc_flat", "chat_name": "Flat" }]));
    assert_eq!(got["session_defaults"], json!([{ "session_id": WORK, "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }]));
    assert_eq!(got["chats"], json!([{ "id": TEAM, "name": "Team Room", "chat_mode": "topic", "recent": true }]));

    // With the bridge off the routes can be read, not edited; without credentials neither.
    let mut off = config(json!({}));
    off.enabled = false;
    fx.svc.replace_config_quietly(off);
    let got = fx.svc.handle_routes_rpc("feishu.routes.get", &json!({})).await.unwrap();
    assert_eq!((got["configured"].clone(), got["editable"].clone()), (json!(true), json!(false)));
    assert_eq!(got["flat"], json!([]), "groups are not flat any more");
    let mut unconfigured = config(json!({}));
    unconfigured.app_secret = String::new();
    fx.svc.replace_config_quietly(unconfigured);
    let got = fx.svc.handle_routes_rpc("feishu.routes.get", &json!({})).await.unwrap();
    assert_eq!((got["configured"].clone(), got["editable"].clone()), (json!(false), json!(false)));
}

#[test]
fn the_routing_methods_are_told_apart_by_whether_they_ask_feishu() {
    for method in ["feishu.route.check", "feishu.route.set", "feishu.routes.refresh_chats"] {
        assert!(super::handles(method) && super::waits_on_feishu(method), "{method}");
    }
    for method in ["feishu.route.clear", "feishu.route.status", "feishu.session_route.set", "feishu.session_route.clear", "feishu.routes.get"] {
        assert!(super::handles(method) && !super::waits_on_feishu(method), "{method}");
    }
    assert!(!super::handles("feishu.cli") && !super::handles("feishu.groups.list"));
    assert_eq!(super::FEATURE, "feishu_routes.v1");
}
