//! How the `new` request's `args` and `feishu_route` are read, which of the server's own ways of
//! opening a tab hand it its session's default group, and that a split follows the terminal it
//! was split from (Feishu is a recording fake).

use super::*;
use crate::state::StateBridge;
use fugue_conversations::ServerBridge;
use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use std::path::PathBuf;

#[test]
fn a_new_requests_args_are_read_as_the_app_reads_them() {
    let read = |args: Value| NewRequestRoute::from_args(Some(&args)).map_err(|e| e.to_string());
    assert_eq!(NewRequestRoute::from_args(None).unwrap(), NewRequestRoute::Inherit);
    assert_eq!(NewRequestRoute::from_args(Some(&Value::Null)).unwrap(), NewRequestRoute::Inherit);
    assert_eq!(read(json!({ "feishu_chat_id": " oc_team " })), Ok(NewRequestRoute::Chat("oc_team".into())));
    assert_eq!(read(json!({ "no_feishu_route": true })), Ok(NewRequestRoute::None));
    assert_eq!(read(json!({ "no_feishu_route": false })), Ok(NewRequestRoute::Inherit));
    assert_eq!(read(json!({ "feishu_chat_id": "oc_team", "no_feishu_route": false })), Ok(NewRequestRoute::Chat("oc_team".into())));

    let only = "new accepts only feishu_chat_id or no_feishu_route";
    assert_eq!(read(json!({})), Err(only.into()));
    assert_eq!(read(json!({ "feishu_chat_id": "oc_team", "cwd": "/tmp" })), Err(only.into()));
    assert_eq!(read(json!(["oc_team"])), Err(only.into()));
    let chat = "new accepts only a non-empty feishu_chat_id argument";
    assert_eq!(read(json!({ "feishu_chat_id": "  " })), Err(chat.into()));
    assert_eq!(read(json!({ "feishu_chat_id": 7 })), Err(chat.into()));
    assert_eq!(read(json!({ "no_feishu_route": "yes" })), Err("no_feishu_route must be a boolean".into()));
    assert_eq!(
        read(json!({ "feishu_chat_id": "oc_team", "no_feishu_route": true })),
        Err("Choose either --feishu-chat or --no-feishu-route".into())
    );
}

#[test]
fn feishu_route_opts_out_names_a_group_or_is_absent() {
    let read = |params: Value| NewTabRoute::from_params(&params).map_err(|e| e.to_string());
    assert_eq!(read(json!({})), Ok(NewTabRoute::Inherit));
    assert_eq!(read(json!({ "feishu_route": null })), Ok(NewTabRoute::Inherit));
    assert_eq!(read(json!({ "feishu_route": "none" })), Ok(NewTabRoute::None));
    assert_eq!(
        read(json!({ "feishu_route": { "chat_id": "oc_team", "chat_name": " Team ", "chat_mode": "topic" } })),
        Ok(NewTabRoute::Chat(RouteChat { chat_id: "oc_team".into(), chat_name: "Team".into(), chat_mode: Some("topic".into()) }))
    );
    // A group without an id is refused when the tab opens, which leaves the tab unrouted.
    assert!(matches!(read(json!({ "feishu_route": { "chat_name": "Team" } })), Ok(NewTabRoute::Chat(chat)) if chat.chat_id.is_empty()));
    assert!(read(json!({ "feishu_route": "inherit" })).is_err());
    assert!(read(json!({ "feishu_route": 1 })).is_err());
}

/// A scratch server with a bot that only records, and its folder.
fn server_with_a_bot() -> (Arc<ServerState>, PathBuf) {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-routes-lib-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.join("state"), None);
    let feishu = state.feishu();
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: "ou_owner".into(),
        receive_id_type: "open_id".into(),
        owner_open_id: "ou_owner".into(),
        ..FeishuConfigDto::default()
    });
    feishu.set_messenger(RecordingMessenger::new() as Arc<dyn FeishuMessenger>);
    (state, root)
}

/// A program that waits for input until its terminal ends.
fn waiting() -> Vec<String> {
    vec![if cfg!(windows) { "cmd.exe" } else { "/bin/cat" }.to_string()]
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_tabs_someone_opens_inherit_the_sessions_default_group() {
    let (state, root) = server_with_a_bot();
    let feishu = Arc::clone(state.feishu());
    let cat = || Some(waiting());
    let cwd = root.to_string_lossy().to_string();
    let session = state.create_session(Some("Work".into()), Some(cwd.clone()), cat(), 80, 24).unwrap();
    let sid = session.session_id.clone();
    let first = session.windows[0].blocks[0].block_id.clone();
    let chat = RouteChat { chat_id: "oc_team".into(), chat_name: "Team Room".into(), chat_mode: None };
    feishu.set_session_default_route(&sid, &chat, true).unwrap();
    let routed = |block_id: &str| feishu.route_status_if_routed(block_id).map(|s| s["chat_id"].clone());
    assert_eq!(routed(&first), None, "the default is for tabs opened from now on");

    let bridge = StateBridge(Arc::clone(&state));
    // The Web Shell's new tab.
    let web_tab = bridge.new_tab(&sid, None).unwrap();
    assert_eq!(routed(&web_tab.block_id), Some(json!("oc_team")));
    // Feishu's own `/new` and launcher tabs post where they were asked for.
    let slash_new = bridge.create_block(Some(&sid), Some(&cwd), cat(), None).unwrap();
    assert_eq!(routed(&slash_new.block_id), None);

    // An agent launched from Deck or the Web Shell opens someone's tab; the launcher card and a
    // scheduled run opt out.
    let launch = |extra: Value| {
        let mut params = json!({
            "agent": "claude", "cwd": cwd, "target": { "kind": "new_window", "session_id": sid },
            "shell_command": waiting(), "focus": false, "first_prompt_fallback_ms": 50,
        });
        for (key, value) in extra.as_object().unwrap() {
            params[key] = value.clone();
        }
        bridge.launch_agent(&params).unwrap()["block_id"].as_str().unwrap().to_string()
    };
    assert_eq!(routed(&launch(json!({}))), Some(json!("oc_team")));
    assert_eq!(routed(&launch(json!({ "feishu_route": "none" }))), None);
    let handed_back = launch(json!({ "feishu_route": { "chat_id": "oc_ops", "chat_name": "Ops" } }));
    assert_eq!(routed(&handed_back), Some(json!("oc_ops")));

    // Plain `new_window` (what every path above builds on) routes nothing by itself.
    let plain = state.new_window(Some(&sid), None, Some(cwd.clone()), cat(), false, 80, 24).unwrap();
    assert_eq!(routed(&plain.block_id), None);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// A terminal added beside `anchor` in each way there is: the way and the new block's group.
fn split_in_every_way(state: &Arc<ServerState>, anchor: &str) -> Vec<(&'static str, Option<Value>)> {
    let bridge = StateBridge(Arc::clone(state));
    let rpc = |method: &str, params: Value| {
        let answer = crate::rpc::handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
        assert!(answer.ok, "{method} failed: {:?}", answer.error);
        answer.result.unwrap()["block_id"].as_str().unwrap().to_string()
    };
    let cat = json!(waiting());
    let opened = [
        ("block.split", rpc("block.split", json!({ "block_id": anchor, "command": cat }))),
        ("session.new_split", rpc("session.new_split", json!({ "block_id": anchor, "command": cat }))),
        ("fugue split", rpc("control", json!({ "request": { "op": "split", "block": anchor, "command": cat } }))),
        (
            "agent.launch",
            rpc("agent.launch", json!({
                "agent": "claude", "target": { "kind": "split", "block_id": anchor }, "shell_command": cat, "first_prompt_fallback_ms": 50,
            })),
        ),
        ("Web Shell", bridge.split_block(anchor, "right").unwrap().block_id),
        // The app's New Floating Pane is a split it then floats; this is the other clients'.
        ("block.new_floating", rpc("block.new_floating", json!({ "block_id": anchor, "command": cat }))),
    ];
    opened
        .into_iter()
        .map(|(way, block)| (way, state.feishu().route_status_if_routed(&block).map(|s| s["chat_id"].clone())))
        .collect()
}

const WAYS_TO_SPLIT: [&str; 6] = ["block.split", "session.new_split", "fugue split", "agent.launch", "Web Shell", "block.new_floating"];

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_split_goes_to_the_group_of_the_terminal_it_was_split_from() {
    let (state, root) = server_with_a_bot();
    let cat = || Some(waiting());
    let session = state.create_session(Some("Work".into()), None, cat(), 80, 24).unwrap();
    let default = RouteChat { chat_id: "oc_team".into(), chat_name: "Team Room".into(), chat_mode: None };
    state.feishu().set_session_default_route(&session.session_id, &default, true).unwrap();

    let tab = StateBridge(Arc::clone(&state)).new_tab(&session.session_id, None).unwrap();
    assert_eq!(split_in_every_way(&state, &tab.block_id), WAYS_TO_SPLIT.map(|way| (way, Some(json!("oc_team")))));

    // The terminal's own group, not its session's default.
    let ops = RouteChat { chat_id: "oc_ops".into(), chat_name: "Ops".into(), chat_mode: Some("topic".into()) };
    let elsewhere = state.new_window(Some(&session.session_id), None, None, cat(), false, 80, 24).unwrap();
    apply_to_new_tab(&state, &elsewhere, &NewTabRoute::Chat(ops), false);
    let split = state.split_block(&elsewhere.block_id, "down", 0.5, None, cat(), None, false).unwrap();
    let status = state.feishu().route_status(&split.block_id);
    assert_eq!(
        (&status["chat_id"], &status["chat_name"], &status["chat_mode"], &status["state"]),
        (&json!("oc_ops"), &json!("Ops"), &json!("topic"), &json!("pending"))
    );

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_split_of_a_terminal_without_a_group_has_none_either() {
    let (state, root) = server_with_a_bot();
    let session = state.create_session(Some("Work".into()), None, Some(waiting()), 80, 24).unwrap();
    let first = session.windows[0].blocks[0].block_id.clone();
    assert_eq!(split_in_every_way(&state, &first), WAYS_TO_SPLIT.map(|way| (way, None)));

    // Nor does it pick up a default its session got after the terminal opened.
    let default = RouteChat { chat_id: "oc_team".into(), chat_name: "Team Room".into(), chat_mode: None };
    state.feishu().set_session_default_route(&session.session_id, &default, true).unwrap();
    assert_eq!(split_in_every_way(&state, &first), WAYS_TO_SPLIT.map(|way| (way, None)));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
