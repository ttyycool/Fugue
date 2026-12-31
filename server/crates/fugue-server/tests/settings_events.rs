//! `settings.changed {area, revision}` (`settings_events.v1`): every server-level settings
//! change announces its area to every client, whoever made it, through an RPC (in-process and
//! over the local socket) or without one (the watcher). A call that changes nothing announces
//! nothing. Feishu stays off, so nothing reaches Feishu.
#![cfg(unix)]

use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::settings_events;
use fugue_server::transport::serve_local_ipc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast;

fn short_dir(tag: &str) -> PathBuf {
    let id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = PathBuf::from(format!("/tmp/fg-{tag}-{id}"));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

type Events = broadcast::Receiver<fugue_protocol::ServerEvent>;

/// The `settings.changed` events that arrive within `wait`, as `(area, revision)`.
async fn settings_events_within(rx: &mut Events, wait: Duration) -> Vec<(String, u64)> {
    let mut out = Vec::new();
    let deadline = tokio::time::Instant::now() + wait;
    while let Ok(Ok(ev)) = tokio::time::timeout_at(deadline, rx.recv()).await {
        if ev.event == settings_events::EVENT {
            out.push((
                ev.payload["area"].as_str().unwrap_or_default().to_string(),
                ev.payload["revision"].as_u64().unwrap_or_default(),
            ));
        }
    }
    out
}

/// The next `settings.changed` for `area`, failing after 5 s.
async fn next_change(rx: &mut Events, area: &str) -> u64 {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let ev = rx.recv().await.unwrap();
            if ev.event == settings_events::EVENT && ev.payload["area"] == area {
                return ev.payload["revision"].as_u64().unwrap();
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("no settings.changed for {area}"))
}

async fn local_rpc(sock: &Path, method: &str, params: Value) -> RpcResponse {
    let mut stream = tokio::net::UnixStream::connect(sock).await.unwrap();
    let req = RpcRequest { id: "l1".into(), method: method.into(), params };
    Frame::json(FrameKind::RpcRequest, 0, &req).unwrap().write_to(&mut stream).await.unwrap();
    loop {
        let frame = Frame::read_from(&mut stream).await.unwrap().unwrap();
        if frame.kind == FrameKind::RpcResponse {
            return serde_json::from_slice(&frame.payload).unwrap();
        }
    }
}

async fn start(dir: &Path) -> Arc<ServerState> {
    let state = ServerState::new(dir.to_path_buf(), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    settings_events::baseline(&state);
    state
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn every_settings_rpc_announces_its_area_once_and_only_on_a_change() {
    let dir = short_dir("se");
    let state = start(&dir).await;
    let mut rx = state.subscribe_events();
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!(settings_events::FEATURE)));

    // server: node name, LAN; the same values again announce nothing.
    rpc(&state, "server.set_config", json!({ "node_name": "build-box" }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("server".into(), 1)]);
    rpc(&state, "server.set_config", json!({ "node_name": "build-box" }));
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());

    // relay: its own area.
    rpc(&state, "server.set_config", json!({ "relay_url": "http://relay.invalid:8765", "relay_enabled": false }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("relay".into(), 1)]);

    // feishu: a server never given settings says so, then saves the ones it is given.
    assert_eq!(rpc(&state, "feishu.get_config", json!({}))["saved"], false);
    rpc(&state, "feishu.set_config", json!({ "enabled": false, "app_id": "cli_a", "app_secret": "s", "owner_open_id": "ou_x" }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("feishu".into(), 1)]);
    assert_eq!(rpc(&state, "feishu.get_config", json!({}))["saved"], true);
    // An older app's relay in its Feishu settings changes the relay too.
    rpc(&state, "feishu.set_config", json!({
        "enabled": false, "app_id": "cli_a", "app_secret": "s", "owner_open_id": "ou_x",
        "web_terminal_relay_enabled": false, "web_terminal_relay_host": "other-relay.invalid", "web_terminal_relay_port": 9000,
    }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("relay".into(), 2)]);

    // webshell: on, rotate (always), on again (nothing).
    rpc(&state, "webshell.set_enabled", json!({ "enabled": true }));
    assert_eq!(next_change(&mut rx, "webshell").await, 1);
    rpc(&state, "webshell.rotate", json!({}));
    assert_eq!(next_change(&mut rx, "webshell").await, 2);
    rpc(&state, "webshell.set_enabled", json!({ "enabled": true }));
    // The page's themes are not a setting.
    rpc(&state, "webshell.set_appearance", json!({ "themes": [], "desktop_theme_id": "x" }));
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());

    // feishu_grants: a change, then a read.
    rpc(&state, "feishu.grants.apply", json!({ "removed_ids": [], "added": [{
        "id": "g1", "granteeOpenID": "ou_bob", "granteeName": "Bob", "scope": "global", "chatID": "",
        "createdAt": 0, "expiresAt": null,
    }] }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("feishu_grants".into(), 1)]);
    rpc(&state, "feishu.grants.list", json!({}));
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());

    // remote_hosts (through `handle_rpc`, as the `control` method reaches it).
    rpc(&state, "remote_hosts.add", json!({ "name": "Devbox", "address": "http://10.9.9.9:17777" }));
    assert_eq!(next_change(&mut rx, "remote_hosts").await, 1);

    // agent_integrations: an install always announces; a dry run and a status read do not.
    let home = dir.join("home");
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    let root = home.to_string_lossy().to_string();
    rpc(&state, "agent.integrations.status", json!({ "root": root }));
    rpc(&state, "agent.integrations.install", json!({ "root": root, "agents": ["claude"], "dry_run": true }));
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());
    rpc(&state, "agent.integrations.install", json!({ "root": root, "agents": ["claude"] }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("agent_integrations".into(), 1)]);
    rpc(&state, "agent.integrations.uninstall", json!({ "root": root }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("agent_integrations".into(), 2)]);

    let revisions = rpc(&state, "settings.revisions", json!({}));
    assert_eq!(revisions["areas"]["server"], 1);
    assert_eq!(revisions["areas"]["relay"], 2);
    assert_eq!(revisions["areas"]["webshell"], 2);
    assert_eq!(revisions["areas"]["feishu"], 1);
    assert_eq!(revisions["areas"]["feishu_grants"], 1);
    assert_eq!(revisions["areas"]["agent_integrations"], 2);
    assert_eq!(revisions["areas"]["remote_hosts"], 1);
    assert_eq!(revisions["areas"]["feishu_schedules"], 0);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_local_sockets_own_handlers_announce_too() {
    let dir = short_dir("sel");
    let state = start(&dir).await;
    let mut rx = state.subscribe_events();
    let sock = dir.join("server.sock");
    let (ipc_state, ipc) = (Arc::clone(&state), sock.clone());
    tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc).await;
    });
    for _ in 0..100 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // remote_hosts.* is answered by the transport itself (tokens for local clients).
    let added = local_rpc(&sock, "remote_hosts.add", json!({ "name": "Devbox", "address": "http://10.9.9.9:17777" })).await;
    assert!(added.ok, "{:?}", added.error);
    assert_eq!(next_change(&mut rx, "remote_hosts").await, 1);
    let listed = local_rpc(&sock, "remote_hosts.list", json!({})).await;
    assert!(listed.ok);
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());

    // feishu.schedule.* runs asynchronously in the transport.
    let added = local_rpc(&sock, "feishu.schedule.add", json!({
        "name": "Morning brief",
        "trigger": { "cron": { "expression": "0 9 * * 1-5", "timeZoneID": "Asia/Shanghai" } },
        "agent": "claude",
        "workingDirectory": dir.to_string_lossy(),
        "prompt": "Summarise yesterday",
        "target": "direct",
    })).await;
    assert!(added.ok, "{:?}", added.error);
    assert_eq!(next_change(&mut rx, "feishu_schedules").await, 1);
    let id = added.result.unwrap()["task"]["id"].as_str().unwrap().to_string();
    assert!(local_rpc(&sock, "feishu.schedule.pause", json!({ "id": id })).await.ok);
    assert_eq!(next_change(&mut rx, "feishu_schedules").await, 2);
    assert!(local_rpc(&sock, "feishu.schedule.state", json!({})).await.ok);
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_watcher_announces_changes_no_settings_rpc_made() {
    let dir = short_dir("sew");
    let state = ServerState::new(dir.clone(), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    let mut rx = state.subscribe_events();
    let watcher = settings_events::spawn_watcher(&state, Duration::from_millis(100));
    // Nothing changed: the first look is a baseline, not an announcement.
    assert!(settings_events_within(&mut rx, Duration::from_millis(400)).await.is_empty());

    // Web Shell turned on by something other than `webshell.*` (e.g. `fugue web on`).
    state.feishu().web_terminal().set_web_shell_enabled(true).unwrap();
    assert_eq!(next_change(&mut rx, "webshell").await, 1);

    // A grant changed inside the Feishu bridge (a `/grant` typed in a topic).
    state.feishu().handle_grants_rpc("feishu.grants.revoke", &json!({ "all": true })).unwrap();
    state
        .feishu()
        .handle_grants_rpc("feishu.grants.apply", &json!({ "removed_ids": [], "added": [{
            "id": "g1", "granteeOpenID": "ou_bob", "granteeName": "Bob", "scope": "global", "chatID": "",
            "createdAt": 0, "expiresAt": null,
        }] }))
        .unwrap();
    assert_eq!(next_change(&mut rx, "feishu_grants").await, 1);

    // The bot's Feishu settings changed in the bridge (registration, pairing).
    let mut cfg = state.feishu().get_config();
    cfg.owner_open_id = "ou_paired".into();
    state.feishu().replace_config_quietly(cfg);
    assert_eq!(next_change(&mut rx, "feishu").await, 1);
    // Announced once.
    assert!(settings_events_within(&mut rx, Duration::from_millis(400)).await.is_empty());

    watcher.abort();
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_feishu_patch_announces_once_merges_into_the_servers_copy_and_is_kept() {
    let dir = short_dir("sep");
    let state = start(&dir).await;
    let mut rx = state.subscribe_events();
    let features = rpc(&state, "server.version", json!({}))["features"].clone();
    for feature in [
        "feishu_config_patch.v1",
        "feishu_permissions.v1",
        "feishu_card_footer_test.v1",
        "feishu_send_as_user_footer.v1",
        "feishu_personal_trigger.v1",
        "web_terminal_agents.v1",
    ] {
        assert!(features.as_array().unwrap().contains(&json!(feature)), "{feature}");
    }

    rpc(&state, "feishu.set_config", json!({
        "enabled": false, "app_id": "cli_a", "app_secret": "s",
        "bridge": { "group_mention_free": false, "default_launcher_agent": "claude" },
    }));
    assert_eq!(next_change(&mut rx, "feishu").await, 1);

    // Two clients, each naming only what it changed. The second is an older client: it also
    // names settings that are fixed now (`fugue_feishu::bridge::settings::RETIRED_KEYS`), which
    // the server takes without an error, keeps as sent and never acts on.
    rpc(&state, "feishu.update_config", json!({ "patch": { "bridge": {
        "repost_finished_turn_cards": true, "send_as_user_footer": "  🤖 AI draft  "
    } } }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("feishu".into(), 2)]);
    rpc(&state, "feishu.update_config", json!({ "patch": { "show_tools": false, "bridge": {
        "web_terminal_agents_skip_permissions": true, "user_oauth_keepalive_enabled": false, "multi_bot_policy": "actAsPrimary",
        "show_card_usage": false, "show_reply_timing": false, "auto_rename_flat_groups": false,
    } } }));
    assert_eq!(settings_events_within(&mut rx, Duration::from_millis(300)).await, vec![("feishu".into(), 3)]);
    // The same values again, the relay keys and `saved`: nothing changes, nothing is announced.
    rpc(&state, "feishu.update_config", json!({ "patch": {
        "show_tools": false, "saved": false,
        "web_terminal_relay_enabled": true, "web_terminal_relay_host": "relay.invalid",
    } }));
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());
    let cfg = rpc(&state, "feishu.get_config", json!({}));
    assert_eq!(cfg["app_id"], "cli_a");
    assert_eq!(cfg["show_tools"], false);
    assert_eq!(cfg["bridge"]["group_mention_free"], false);
    assert_eq!(cfg["bridge"]["default_launcher_agent"], "claude");
    assert_eq!(cfg["bridge"]["repost_finished_turn_cards"], true);
    assert_eq!(cfg["bridge"]["send_as_user_footer"], "🤖 AI draft");
    assert_eq!(cfg["bridge"]["web_terminal_agents_skip_permissions"], true, "an older client reads back what it wrote");
    assert_eq!(cfg["web_terminal_relay_enabled"], false, "the relay is server.set_config's");
    let acted_on = fugue_feishu::bridge::settings::BridgeSettings::from_config(&state.feishu().get_config());
    assert!(acted_on.repost_finished_turn_cards && !acted_on.group_mention_free);
    assert_eq!(state.feishu().oauth_status(None)["keepalive_enabled"], true, "the keepalive is not a switch any more");
    let bad = handle_rpc(&state, RpcRequest { id: "t".into(), method: "feishu.update_config".into(), params: json!({}) });
    assert!(!bad.ok, "a patch is required");
    for invalid in [json!("a\rb"), json!("a\0b"), json!("🤖".repeat(51)), json!(false)] {
        let bad = handle_rpc(&state, RpcRequest {
            id: "t".into(),
            method: "feishu.update_config".into(),
            params: json!({"patch":{"bridge":{"send_as_user_footer":invalid}}}),
        });
        assert!(!bad.ok);
    }
    state.shutdown_all();
    drop(state);

    // A restarted server keeps them.
    let again = start(&dir).await;
    let cfg = rpc(&again, "feishu.get_config", json!({}));
    assert_eq!(cfg["saved"], true);
    assert_eq!(cfg["bridge"]["repost_finished_turn_cards"], true);
    assert_eq!(cfg["bridge"]["send_as_user_footer"], "🤖 AI draft");
    assert_eq!(cfg["bridge"]["group_mention_free"], false);
    // The saved file holds the retired settings: it is read without an error, and a whole copy
    // that names them (`feishu.set_config`, an older client's) is taken too.
    assert_eq!(cfg["bridge"]["multi_bot_policy"], "actAsPrimary");
    let mut whole = cfg.clone();
    whole.as_object_mut().unwrap().remove("saved");
    rpc(&again, "feishu.set_config", whole);
    assert!(fugue_feishu::bridge::settings::BridgeSettings::from_config(&again.feishu().get_config()).repost_finished_turn_cards);
    again.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_permission_audit_and_footer_test_are_answered_over_the_local_socket() {
    let dir = short_dir("sea");
    let state = start(&dir).await;
    let mut rx = state.subscribe_events();
    let sock = dir.join("server.sock");
    let (ipc_state, ipc) = (Arc::clone(&state), sock.clone());
    tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc).await;
    });
    for _ in 0..100 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    // No bot yet: nothing to audit (and nothing reaches Feishu).
    let audit = local_rpc(&sock, "feishu.permissions.audit", json!({})).await;
    assert!(audit.ok, "{:?}", audit.error);
    assert_eq!(audit.result.unwrap()["status"], "unconfigured");
    let tested = local_rpc(&sock, "feishu.card_footer.test", json!({ "command": "echo ok; echo two" })).await;
    assert!(tested.ok, "{:?}", tested.error);
    assert_eq!(tested.result.unwrap(), json!({ "ok": true, "segments": ["ok", "two"] }));
    // Reads: no settings.changed.
    assert!(settings_events_within(&mut rx, Duration::from_millis(300)).await.is_empty());
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}
