//! Feishu topic routing (`feishu_routes.v1`) against a scratch server with no Terminal app: the
//! `feishu.route.*`, `feishu.session_route.*` and `feishu.routes.*` RPCs in process and over the
//! local socket, `fugue feishu route` and `fugue window new --feishu-chat | --no-feishu-route`
//! over the control socket, the route a tab gets when it opens, and the `feishu_routes` settings
//! area. Feishu is a recording fake.
#![cfg(unix)]

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
use fugue_protocol::{FeishuConfigDto, Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_server::legacy_control::serve_legacy_control;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::transport::serve_local_ipc;
use fugue_server::{feishu_routes, settings_events, ServerState};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const TEAM: &str = "oc_team";
const SCHEDULED: &str = "oc_scheduled";

struct Scratch {
    root: PathBuf,
    state: Arc<ServerState>,
    recorder: Arc<RecordingMessenger>,
    session_id: String,
    first_block: String,
}

impl Scratch {
    fn cwd(&self) -> String {
        self.root.to_string_lossy().to_string()
    }

    /// The route of a block, as `feishu.route.status` tells it.
    fn status(&self, block_id: &str) -> Value {
        rpc(&self.state, "feishu.route.status", json!({ "block_id": block_id }))
    }

    fn tab_count(&self) -> usize {
        let sessions = rpc(&self.state, "session.list", json!({}));
        sessions["sessions"].as_array().unwrap().iter().map(|s| s["windows"].as_array().unwrap().len()).sum()
    }

    fn finish(self) {
        self.state.shutdown_all();
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn config() -> FeishuConfigDto {
    FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        // `SCHEDULED` is the scheduled tasks' own group.
        schedule: Some(json!({ "default_target": SCHEDULED })),
        ..FeishuConfigDto::default()
    }
}

/// A server with one session (one tab running `cat`); the bot is in Team Room (a topic group),
/// Ops, the scheduled tasks' group and a direct chat.
fn scratch(tag: &str) -> Scratch {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-{tag}-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.join("state"), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(config());
    let recorder = RecordingMessenger::new();
    {
        let mut chats = recorder.chats.lock();
        for (id, name, mode) in [(TEAM, "Team Room", "topic"), ("oc_ops", "Ops", "group"), (SCHEDULED, "Nightly", "group"), ("oc_direct", "Ada", "p2p")] {
            chats.names.insert(id.into(), name.into());
            chats.modes.insert(id.into(), mode.into());
        }
    }
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let session_id = session["session_id"].as_str().unwrap().to_string();
    let first_block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    settings_events::baseline(&state);
    Scratch { root, state, recorder, session_id, first_block }
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

async fn serve_control(state: &Arc<ServerState>, root: &Path) -> PathBuf {
    let sock = root.join("control.sock");
    let (ctrl_state, ctrl_path) = (Arc::clone(state), sock.clone());
    tokio::spawn(async move {
        let _ = serve_legacy_control(ctrl_state, &ctrl_path).await;
    });
    wait_for(&sock).await;
    sock
}

async fn wait_for(sock: &Path) {
    for _ in 0..100 {
        if sock.exists() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

async fn control(path: &Path, request: Value) -> Value {
    let stream = tokio::net::UnixStream::connect(path).await.unwrap();
    let (reader, mut writer) = stream.into_split();
    writer.write_all(format!("{request}\n").as_bytes()).await.unwrap();
    let mut line = String::new();
    BufReader::new(reader).read_line(&mut line).await.unwrap();
    serde_json::from_str(&line).unwrap()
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

/// The next `settings.changed` for `feishu_routes`, failing after 5 s.
async fn next_routes_change(rx: &mut tokio::sync::broadcast::Receiver<fugue_protocol::ServerEvent>) -> u64 {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let ev = rx.recv().await.unwrap();
            if ev.event == settings_events::EVENT && ev.payload["area"] == "feishu_routes" {
                return ev.payload["revision"].as_u64().unwrap();
            }
        }
    })
    .await
    .expect("no settings.changed for feishu_routes")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_tab_is_routed_read_and_cleared_over_rpc_and_from_the_cli() {
    let fx = scratch("rt-rpc");
    let state = &fx.state;
    let block = fx.first_block.clone();
    let version = rpc(state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_routes.v1")));
    assert!(block.starts_with("block:") && block[6..] == block[6..].to_uppercase(), "{block}");

    // The methods that ask Feishu answer on a live connection only; the others at once.
    for method in ["feishu.route.check", "feishu.route.set", "feishu.routes.refresh_chats"] {
        let refused = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params: json!({}) });
        assert_eq!(refused.error.as_deref(), Some(format!("{method} is only available on a live connection").as_str()));
    }
    assert_eq!(fx.status(&block), json!({ "pane_id": block[6..], "block_id": block, "state": "unrouted" }));

    let checked = feishu_routes::rpc(state, "feishu.route.check", &json!({ "chat_id": TEAM })).await.unwrap();
    assert_eq!(checked, json!({ "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }));
    // A block id in any case, with or without its prefix.
    let set = feishu_routes::rpc(state, "feishu.route.set", &json!({ "block_id": block[6..].to_lowercase(), "chat_id": TEAM })).await.unwrap();
    assert_eq!(set["state"], json!("pending"), "{set}");
    assert_eq!(set["block_id"], json!(block));
    assert_eq!(set["pane_id"], json!(block[6..]));
    assert_eq!((set["chat_id"].clone(), set["chat_name"].clone(), set["chat_mode"].clone(), set["layout"].clone()), (json!(TEAM), json!("Team Room"), json!("topic"), json!("topic")));
    assert!(recorder_is_quiet(&fx), "no agent runs in the tab, so nothing is posted yet");

    // A refusal is an answer, shaped like `feishu.cli`'s.
    let refused = feishu_routes::rpc(state, "feishu.route.set", &json!({ "block_id": block, "chat_id": "oc_direct" })).await.unwrap();
    assert_eq!(refused, json!({ "failure": { "message": "oc_direct is a direct chat, not a group", "code": "bad_request", "details": null } }));
    let refused = rpc(state, "feishu.route.status", json!({ "block_id": "block:gone" }));
    assert_eq!(refused["failure"]["code"], json!("not_found"));
    assert_eq!(refused["failure"]["message"], json!("The terminal is no longer available"));

    let listed = rpc(state, "feishu.routes.get", json!({}));
    assert_eq!((listed["configured"].clone(), listed["editable"].clone()), (json!(true), json!(true)));
    assert_eq!(listed["routes"].as_array().unwrap().len(), 1, "{listed}");
    let row = &listed["routes"][0];
    assert_eq!((row["block_id"].clone(), row["session_id"].clone(), row["state"].clone()), (json!(block), json!(fx.session_id), json!("pending")));
    assert_eq!((listed["flat"].clone(), listed["session_defaults"].clone()), (json!([]), json!([])));

    // `fugue feishu route` in the tab, `--chat`, `--clear`, and the RPC the app forwards to.
    let sock = serve_control(state, &fx.root).await;
    let shown = control(&sock, json!({ "op": "feishu", "action": "route", "block": block })).await;
    assert_eq!((shown["ok"].clone(), shown["state"].clone(), shown["chat_id"].clone()), (json!(true), json!("pending"), json!(TEAM)));
    let moved = control(&sock, json!({ "op": "feishu", "action": "route", "block": block, "args": { "chat_id": "oc_ops" } })).await;
    assert_eq!((moved["ok"].clone(), moved["chat_name"].clone(), moved["chat_mode"].clone()), (json!(true), json!("Ops"), json!("group")));
    let refused = control(&sock, json!({ "op": "feishu", "action": "route", "block": block, "args": { "chat_id": SCHEDULED } })).await;
    assert_eq!(refused["ok"], json!(false));
    assert_eq!(refused["error"], json!("Group oc_scheduled is reserved for scheduled tasks; route the tab to another group"));
    let nowhere = control(&sock, json!({ "op": "feishu", "action": "route" })).await;
    assert_eq!(nowhere["error"], json!("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK"));
    let cleared = control(&sock, json!({ "op": "feishu", "action": "route", "block": block, "args": { "clear": true } })).await;
    assert_eq!((cleared["cleared"].clone(), cleared["previous_chat_id"].clone(), cleared["state"].clone()), (json!(true), json!("oc_ops"), json!("unrouted")));
    let forwarded = fugue_server::feishu_cli::rpc(state, &json!({ "subcommand": "route", "args": { "chat_id": TEAM }, "block_id": block })).await.unwrap();
    assert_eq!(forwarded["reply"]["chat_id"], json!(TEAM), "{forwarded}");
    let forwarded = fugue_server::feishu_cli::rpc(state, &json!({ "subcommand": "route", "args": { "chat_id": "oc_missing" }, "block_id": block })).await.unwrap();
    assert_eq!(forwarded["failure"]["code"], json!("not_found"));

    // `fugue call` reaches every routing method, the ones that ask Feishu too.
    let called = control(&sock, json!({ "op": "call", "method": "feishu.route.set", "args": { "block_id": block, "chat_id": "oc_ops" } })).await;
    assert_eq!((called["ok"].clone(), called["result"]["chat_id"].clone()), (json!(true), json!("oc_ops")), "{called}");
    let called = control(&sock, json!({ "op": "call", "method": "feishu.route.clear", "args": { "block_id": block } })).await;
    assert_eq!(called["result"]["cleared"], json!(true), "{called}");

    // A session's default group: set without asking Feishu, listed, cleared.
    let default = rpc(state, "feishu.session_route.set", json!({ "session_id": fx.session_id, "chat_id": TEAM, "chat_name": "Team Room" }));
    assert_eq!(default, json!({ "session_id": fx.session_id, "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }));
    let listed = rpc(state, "feishu.routes.get", json!({}));
    assert_eq!(listed["session_defaults"], json!([{ "session_id": fx.session_id, "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }]));
    let refused = rpc(state, "feishu.session_route.set", json!({ "session_id": fx.session_id, "chat_id": SCHEDULED }));
    assert_eq!(refused["failure"]["code"], json!("conflict"));
    assert_eq!(rpc(state, "feishu.session_route.clear", json!({ "session_id": fx.session_id })), json!({ "session_id": fx.session_id }));

    // The groups to choose from, read again from Feishu.
    fx.recorder.set_chats(Some(vec![
        fugue_feishu::im::FeishuDiscoveredChat { chat_id: "oc_ops".into(), name: "Ops".into(), chat_mode: String::new() },
        fugue_feishu::im::FeishuDiscoveredChat { chat_id: TEAM.into(), name: "Team Room".into(), chat_mode: "topic".into() },
        fugue_feishu::im::FeishuDiscoveredChat { chat_id: SCHEDULED.into(), name: "Nightly".into(), chat_mode: "group".into() },
    ]));
    let refreshed = feishu_routes::rpc(state, "feishu.routes.refresh_chats", &json!({})).await.unwrap();
    assert_eq!(
        refreshed,
        json!({ "chats": [
            { "id": TEAM, "name": "Team Room", "chat_mode": "topic", "recent": true },
            { "id": "oc_ops", "name": "Ops", "chat_mode": "group", "recent": true },
        ] })
    );
    assert_eq!(rpc(state, "feishu.routes.get", json!({}))["chats"], refreshed["chats"]);
    fx.finish();
}

fn recorder_is_quiet(fx: &Scratch) -> bool {
    fx.recorder.sent().is_empty()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_new_tab_inherits_its_sessions_default_group_unless_it_opts_out() {
    let fx = scratch("rt-new");
    let state = &fx.state;
    let sid = fx.session_id.clone();
    let cat = json!(["/bin/cat"]);
    let new_tab = |method: &str, extra: Value| {
        let mut params = json!({ "session_id": sid, "cwd": fx.cwd(), "command": cat, "focus": false });
        for (key, value) in extra.as_object().unwrap() {
            params[key] = value.clone();
        }
        rpc(state, method, params)["block_id"].as_str().unwrap().to_string()
    };
    let chat_of = |block: &str| fx.status(block).get("chat_id").cloned();
    let recent = |chat: &str| {
        let listed = rpc(state, "feishu.routes.get", json!({}));
        listed["chats"].as_array().unwrap().iter().any(|c| c["id"] == json!(chat) && c["recent"] == json!(true))
    };
    state.feishu().set_discovered_chats(vec![
        fugue_feishu::im::FeishuDiscoveredChat { chat_id: TEAM.into(), name: "Team Room".into(), chat_mode: "topic".into() },
        fugue_feishu::im::FeishuDiscoveredChat { chat_id: "oc_ops".into(), name: "Ops".into(), chat_mode: "group".into() },
    ]);

    // Without a default nothing is inherited.
    assert_eq!(chat_of(&new_tab("window.new", json!({}))), None);

    rpc(state, "feishu.session_route.set", json!({ "session_id": sid, "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" }));
    assert_eq!(chat_of(&fx.first_block), None, "tabs that were already open keep their route");
    for method in ["window.new", "session.new_window"] {
        let inherited = new_tab(method, json!({}));
        let status = fx.status(&inherited);
        assert_eq!((status["chat_id"].clone(), status["chat_name"].clone(), status["chat_mode"].clone(), status["state"].clone()), (json!(TEAM), json!("Team Room"), json!("topic"), json!("pending")), "{method}");
        assert_eq!(chat_of(&new_tab(method, json!({ "feishu_route": "none" }))), None, "{method} opts out");
    }
    // A tab restored from a client's snapshot inherits too.
    assert_eq!(chat_of(&new_tab("window.new", json!({ "restored": true }))), Some(json!(TEAM)));

    // A route handed back for a restored tab: set as given, no inheritance, nothing asked of
    // Feishu, and not a recent choice.
    assert!(!recent("oc_ops"));
    let handed_back = new_tab("window.new", json!({ "restored": true, "feishu_route": { "chat_id": "oc_ops", "chat_name": "Ops", "chat_mode": "group" } }));
    let status = fx.status(&handed_back);
    assert_eq!((status["chat_id"].clone(), status["chat_name"].clone(), status["chat_mode"].clone(), status["state"].clone()), (json!("oc_ops"), json!("Ops"), json!("group"), json!("pending")));
    assert!(!recent("oc_ops") && recent(TEAM));
    let unseen = new_tab("session.new_window", json!({ "feishu_route": { "chat_id": "oc_unseen" } }));
    assert_eq!(fx.status(&unseen)["chat_name"], json!("oc_unseen"), "a group Feishu was never asked about is accepted");

    // A group that fails the local checks leaves the tab open and unrouted (not inheriting).
    let tabs = fx.tab_count();
    for refused in [
        json!({ "chat_id": "ou_someone" }),
        json!({ "chat_id": "oc_direct", "chat_mode": "p2p" }),
        json!({ "chat_id": SCHEDULED, "chat_name": "Nightly" }),
        json!({ "chat_name": "No id" }),
    ] {
        let block = new_tab("window.new", json!({ "feishu_route": refused }));
        assert_eq!(fx.status(&block)["state"], json!("unrouted"), "{refused}");
    }
    assert_eq!(fx.tab_count(), tabs + 4);
    let malformed = handle_rpc(state, RpcRequest { id: "t".into(), method: "window.new".into(), params: json!({ "session_id": sid, "feishu_route": "inherit" }) });
    assert!(!malformed.ok && fx.tab_count() == tabs + 4, "a `feishu_route` that is neither opens nothing");

    // `session.create`: a route for its first tab, a default for the session, or both.
    let first_block = |session: &Value| session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let create = |extra: Value| {
        let mut params = json!({ "label": "Restored", "cwd": fx.cwd(), "command": cat, "restored": true });
        for (key, value) in extra.as_object().unwrap() {
            params[key] = value.clone();
        }
        rpc(state, "session.create", params)
    };
    let default_of = |session: &Value| {
        let listed = rpc(state, "feishu.routes.get", json!({}));
        listed["session_defaults"].as_array().unwrap().iter().find(|d| d["session_id"] == session["session_id"]).cloned()
    };
    let both = create(json!({
        "feishu_route": { "chat_id": "oc_ops", "chat_name": "Ops" },
        "feishu_default_route": { "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" },
    }));
    assert_eq!(chat_of(&first_block(&both)), Some(json!("oc_ops")));
    assert_eq!(default_of(&both), Some(json!({ "session_id": both["session_id"], "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" })));
    let later = rpc(state, "window.new", json!({ "session_id": both["session_id"], "command": cat, "focus": false }));
    assert_eq!(chat_of(later["block_id"].as_str().unwrap()), Some(json!(TEAM)), "its later tabs inherit the default");

    let default_only = create(json!({ "feishu_default_route": { "chat_id": "oc_later", "chat_name": "Later" } }));
    assert_eq!(chat_of(&first_block(&default_only)), Some(json!("oc_later")), "the first tab inherits the default handed back");
    assert!(!recent("oc_later"));
    let opted_out = create(json!({ "feishu_route": "none", "feishu_default_route": { "chat_id": "oc_later" } }));
    assert_eq!(chat_of(&first_block(&opted_out)), None);
    assert!(default_of(&opted_out).is_some());

    let refused = create(json!({ "feishu_route": { "chat_id": "team" }, "feishu_default_route": { "chat_id": SCHEDULED } }));
    assert_eq!(fx.status(&first_block(&refused))["state"], json!("unrouted"), "the session opens all the same");
    assert_eq!(default_of(&refused), None);
    assert!(recorder_is_quiet(&fx), "none of this asked Feishu or posted anything");
    fx.finish();
}

/// The Mac app reopens a saved tab with `session.create` or `window.new`, which name its group,
/// and then splits it again with `block.split`, which does not.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_restored_tabs_splits_keep_its_group() {
    let fx = scratch("rt-restore");
    let state = &fx.state;
    let cat = json!(["/bin/cat"]);
    let restore = |method: &str, extra: Value| {
        let mut params = json!({ "command": cat, "focus": false, "restored": true, "restored_from_block_id": "block:LAST-RUN" });
        for (key, value) in extra.as_object().unwrap() {
            params[key] = value.clone();
        }
        rpc(state, method, params)
    };
    let splits_chat = |anchor: &str| {
        let split = restore("block.split", json!({ "block_id": anchor }));
        fx.status(split["block_id"].as_str().unwrap()).get("chat_id").cloned()
    };
    let group = json!({ "chat_id": TEAM, "chat_name": "Team Room", "chat_mode": "topic" });

    let session = restore("session.create", json!({ "feishu_route": group, "feishu_default_route": group }));
    assert_eq!(splits_chat(session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap()), Some(json!(TEAM)), "the session's first tab");
    let tab = |route: Value| restore("window.new", json!({ "session_id": session["session_id"], "feishu_route": route }))["block_id"].as_str().unwrap().to_string();
    assert_eq!(splits_chat(&tab(json!({ "chat_id": "oc_ops", "chat_name": "Ops" }))), Some(json!("oc_ops")), "a later tab, in a group of its own");
    assert_eq!(splits_chat(&tab(json!("none"))), None, "a tab saved without a group");
    assert!(recorder_is_quiet(&fx));
    fx.finish();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_clis_new_tab_goes_to_the_group_it_names_or_does_not_open() {
    let fx = scratch("rt-cli");
    let state = &fx.state;
    let sid = fx.session_id.clone();
    let sock = serve_control(state, &fx.root).await;
    let new = |args: Option<Value>| {
        let mut request = json!({ "op": "new", "session": sid, "cwd": fx.cwd(), "command": ["/bin/cat"], "focus": false });
        if let Some(args) = args {
            request["args"] = args;
        }
        control(&sock, request)
    };

    // `fugue window new --feishu-chat oc_team`: checked, opened, routed.
    let before = fx.tab_count();
    let routed = new(Some(json!({ "feishu_chat_id": TEAM }))).await;
    assert_eq!(routed["ok"], json!(true), "{routed}");
    let block = routed["block_id"].as_str().unwrap();
    assert_eq!(routed["feishu"]["block_id"], json!(block));
    assert_eq!((routed["feishu"]["state"].clone(), routed["feishu"]["chat_id"].clone(), routed["feishu"]["chat_name"].clone()), (json!("pending"), json!(TEAM), json!("Team Room")));
    assert_eq!(fx.status(block)["chat_id"], json!(TEAM));
    assert_eq!(fx.tab_count(), before + 1);

    // A group Fugue cannot use: no tab opens.
    for (chat, error) in [
        ("oc_direct", "oc_direct is a direct chat, not a group"),
        (SCHEDULED, "Group oc_scheduled is reserved for scheduled tasks; route the tab to another group"),
        ("team", "A Feishu group chat ID starts with oc_: team"),
    ] {
        let refused = new(Some(json!({ "feishu_chat_id": chat }))).await;
        assert_eq!(refused, json!({ "ok": false, "protocol": 1, "error": error }));
    }
    let missing = new(Some(json!({ "feishu_chat_id": "oc_missing" }))).await;
    assert!(missing["error"].as_str().unwrap().starts_with("Fugue cannot see Feishu group oc_missing: it does not exist or the bot is not in it ("), "{missing}");
    assert_eq!(fx.tab_count(), before + 1, "a refused group leaves no tab behind");

    // `args` the request does not know.
    for (args, error) in [
        (json!({ "feishu_chat": TEAM }), "new accepts only feishu_chat_id or no_feishu_route"),
        (json!({ "feishu_chat_id": "" }), "new accepts only a non-empty feishu_chat_id argument"),
        (json!({ "no_feishu_route": 1 }), "no_feishu_route must be a boolean"),
        (json!({ "feishu_chat_id": TEAM, "no_feishu_route": true }), "Choose either --feishu-chat or --no-feishu-route"),
    ] {
        let refused = new(Some(args.clone())).await;
        assert_eq!(refused, json!({ "ok": false, "protocol": 1, "error": error }), "{args}");
    }
    assert_eq!(fx.tab_count(), before + 1);

    // Without `args` the tab inherits its session's default group and the reply says so.
    let plain = new(None).await;
    assert!(plain["ok"] == json!(true) && plain.get("feishu").is_none(), "no default yet: {plain}");
    rpc(state, "feishu.session_route.set", json!({ "session_id": sid, "chat_id": "oc_ops", "chat_name": "Ops" }));
    let inherited = new(None).await;
    assert_eq!((inherited["feishu"]["chat_id"].clone(), inherited["feishu"]["state"].clone()), (json!("oc_ops"), json!("pending")), "{inherited}");
    // `--no-feishu-route`.
    let opted_out = new(Some(json!({ "no_feishu_route": true }))).await;
    assert!(opted_out["ok"] == json!(true) && opted_out.get("feishu").is_none(), "{opted_out}");
    assert_eq!(fx.status(opted_out["block_id"].as_str().unwrap())["state"], json!("unrouted"));
    // A named group wins over the default.
    let named = new(Some(json!({ "feishu_chat_id": TEAM }))).await;
    assert_eq!(named["feishu"]["chat_id"], json!(TEAM));

    // The same requests through the `control` method (`fugue --host NAME …`): the ones that
    // wait on Feishu run on a live connection.
    let request = json!({ "op": "new", "session": sid, "command": ["/bin/cat"], "focus": false, "args": { "feishu_chat_id": TEAM } });
    let sync = handle_rpc(state, RpcRequest { id: "t".into(), method: "control".into(), params: json!({ "request": request }) });
    assert_eq!(sync.error.as_deref(), Some("--feishu-chat is not available on this connection"));
    let tabs = fx.tab_count();
    let ipc = fx.root.join("server.sock");
    let (ipc_state, ipc_path) = (Arc::clone(state), ipc.clone());
    tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc_path).await;
    });
    wait_for(&ipc).await;
    let remote = local_rpc(&ipc, "control", json!({ "request": request })).await;
    assert!(remote.ok, "{:?}", remote.error);
    assert_eq!(remote.result.unwrap()["feishu"]["chat_id"], json!(TEAM));
    let mut bad = request.clone();
    bad["args"] = json!({ "feishu_chat_id": "oc_direct" });
    let remote = local_rpc(&ipc, "control", json!({ "request": bad })).await;
    assert_eq!(remote.error.as_deref(), Some("oc_direct is a direct chat, not a group"));
    assert_eq!(fx.tab_count(), tabs + 1);
    fx.finish();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_new_tab_that_cannot_be_routed_is_closed_again() {
    let fx = scratch("rt-close");
    let state = &fx.state;
    let mut flat = config();
    flat.bridge = Some(json!({ "group_session_layout": "flat" }));
    state.feishu().replace_config_quietly(flat);
    let before = fx.tab_count();
    let opened = Arc::new(parking_lot::Mutex::new(None::<String>));
    let (opener, seen, sid, cwd) = (Arc::clone(state), Arc::clone(&opened), fx.session_id.clone(), fx.cwd());
    // The tab gets a flat group between opening and routing, which routing refuses.
    let result = feishu_routes::routed_new(state, TEAM, move || {
        let block = opener.new_window(Some(&sid), None, Some(cwd), Some(vec!["/bin/cat".into()]), false, 80, 24)?;
        opener.feishu().import_app_topics(&json!({
            "defaults": { "feishuBridgeGroupBindings": { "oc_ops": { "chatID": "oc_ops", "chatName": "Ops", "paneID": &block.block_id[6..], "boundAt": 100 } } },
            "pane_blocks": { (&block.block_id[6..]): block.block_id },
        }))?;
        *seen.lock() = Some(block.block_id.clone());
        Ok(block)
    })
    .await;
    let failure = result.expect_err("routing a tab bound to a flat group is refused");
    assert_eq!(failure.code, "conflict");
    assert_eq!(
        failure.message,
        "Could not route the new tab to oc_team, so it was closed: This tab is bound to the flat group Ops (oc_ops); send /unbind there before routing it"
    );
    let block = opened.lock().clone().expect("the tab opened");
    assert_eq!(fx.tab_count(), before, "and was closed again");
    assert_eq!(rpc(state, "feishu.route.status", json!({ "block_id": block }))["failure"]["code"], json!("not_found"));
    fx.finish();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn route_changes_announce_the_feishu_routes_settings_area() {
    let fx = scratch("rt-ev");
    let state = &fx.state;
    let mut rx = state.subscribe_events();
    assert!(settings_events::AREAS.contains(&"feishu_routes"));
    assert_eq!(rpc(state, "settings.revisions", json!({}))["areas"]["feishu_routes"], json!(0));

    // Reads announce nothing; a default, an inherited route and a clear each announce once.
    rpc(state, "feishu.routes.get", json!({}));
    rpc(state, "feishu.route.status", json!({ "block_id": fx.first_block }));
    rpc(state, "feishu.session_route.set", json!({ "session_id": fx.session_id, "chat_id": TEAM, "chat_name": "Team Room" }));
    assert_eq!(next_routes_change(&mut rx).await, 1);
    rpc(state, "feishu.session_route.set", json!({ "session_id": fx.session_id, "chat_id": TEAM, "chat_name": "Team Room" }));
    let tab = rpc(state, "window.new", json!({ "session_id": fx.session_id, "command": ["/bin/cat"], "focus": false }));
    assert_eq!(next_routes_change(&mut rx).await, 2, "the same default again announced nothing; the inherited route did");
    rpc(state, "feishu.route.clear", json!({ "block_id": tab["block_id"] }));
    assert_eq!(next_routes_change(&mut rx).await, 3);

    // Over the local socket the methods that ask Feishu announce as well.
    let ipc = fx.root.join("server.sock");
    let (ipc_state, ipc_path) = (Arc::clone(state), ipc.clone());
    tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc_path).await;
    });
    wait_for(&ipc).await;
    let set = local_rpc(&ipc, "feishu.route.set", json!({ "block_id": fx.first_block, "chat_id": "oc_ops" })).await;
    assert!(set.ok, "{:?}", set.error);
    assert_eq!(set.result.unwrap()["chat_name"], json!("Ops"));
    assert_eq!(next_routes_change(&mut rx).await, 4);
    let refused = local_rpc(&ipc, "feishu.route.set", json!({ "block_id": fx.first_block, "chat_id": "oc_direct" })).await;
    assert_eq!(refused.result.unwrap()["failure"]["code"], json!("bad_request"));
    let got = local_rpc(&ipc, "feishu.routes.get", json!({})).await;
    assert_eq!(got.result.unwrap()["routes"][0]["chat_id"], json!("oc_ops"));

    // A change no RPC made (a routed tab closing) is the watcher's to announce.
    let watcher = settings_events::spawn_watcher(state, Duration::from_millis(100));
    tokio::time::sleep(Duration::from_millis(300)).await;
    state.feishu().restore_block_route(tab["block_id"].as_str().unwrap(), &fugue_feishu::bridge::routing::RouteChat {
        chat_id: TEAM.into(),
        chat_name: "Team Room".into(),
        chat_mode: None,
    }).unwrap();
    assert_eq!(next_routes_change(&mut rx).await, 5);
    watcher.abort();
    fx.finish();
}
