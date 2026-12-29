//! `fugue feishu send|chats|status` answered by a scratch server with no Terminal app: over its
//! control socket as the CLI in one of its terminals sends it (`op: "feishu"`, `block` from
//! `FUGUE_PANE`), and as the RPC `feishu.cli` the app forwards. Feishu is a recording fake.
#![cfg(unix)]

use fugue_feishu::bridge::messenger::{FeishuMessenger, MessageTarget, RecordingMessenger, Sent};
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::legacy_control::serve_legacy_control;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

async fn control(path: &std::path::Path, request: Value) -> Value {
    let stream = tokio::net::UnixStream::connect(path).await.unwrap();
    let (reader, mut writer) = stream.into_split();
    writer.write_all(format!("{request}\n").as_bytes()).await.unwrap();
    let mut line = String::new();
    BufReader::new(reader).read_line(&mut line).await.unwrap();
    serde_json::from_str(&line).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_cli_in_a_servers_terminal_sends_into_its_topic_without_the_app() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-send-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.join("state"), None);
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_send.v1")));
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        ..FeishuConfigDto::default()
    });
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);

    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    feishu.bind_block(&block_id, "oc_dm".into(), "om_root".into(), None).unwrap();

    let sock = root.join("control.sock");
    let ctrl_state = Arc::clone(&state);
    let ctrl_path = sock.clone();
    tokio::spawn(async move {
        let _ = serve_legacy_control(ctrl_state, &ctrl_path).await;
    });
    for _ in 0..50 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }

    // `fugue feishu send "Build passed" --title CI` inside the terminal.
    let reply = control(&sock, json!({ "op": "feishu", "action": "send", "block": block_id,
        "args": { "text": "Build passed", "title": "CI" } })).await;
    assert_eq!(reply["ok"], json!(true), "{reply}");
    assert_eq!(reply["delivery"], json!("thread"));
    assert_eq!(reply["reply_to"], json!("om_root"));
    assert!(recorder.sent().iter().any(|s| matches!(s, Sent::Reply { root, in_thread: true, card, .. } if root == "om_root" && card.to_string().contains("Build passed"))));

    // A file to a chat, and the refusals the CLI shows.
    let report = root.join("report.txt");
    std::fs::write(&report, "ok").unwrap();
    let reply = control(&sock, json!({ "op": "feishu", "action": "send", "block": block_id,
        "args": { "files": [report.to_string_lossy()], "chat_id": "oc_team" } })).await;
    assert_eq!(reply["ok"], json!(true), "{reply}");
    assert!(recorder.sent().iter().any(|s| matches!(s, Sent::Message { target: MessageTarget::TopLevel { receive_id, .. }, msg_type, .. } if receive_id == "oc_team" && msg_type == "file")));
    let refused = control(&sock, json!({ "op": "feishu", "action": "send", "args": {} })).await;
    assert_eq!(refused, json!({ "ok": false, "protocol": 1, "error": "Provide message text, --image, or --file" }));
    let title = control(&sock, json!({ "op": "feishu", "action": "title", "block": block_id, "args": { "title": "Nightly" } })).await;
    assert_eq!(title["ok"], json!(true), "{title}");
    assert_eq!(title["title"], json!("Nightly"));
    assert!(recorder.sent().iter().any(|s| matches!(s, Sent::Patch { message_id, card } if message_id == "om_root" && card.to_string().contains("Nightly"))));

    // status, and the RPC the app forwards to.
    let status = control(&sock, json!({ "op": "feishu", "action": "status", "block": block_id })).await;
    assert_eq!(status["current_pane_topic"]["root_message_id"], json!("om_root"));
    let forwarded = handle_rpc(&state, RpcRequest { id: "t".into(), method: "feishu.cli".into(), params: json!({}) });
    assert!(!forwarded.ok, "feishu.cli runs on the async transport path only");
    let via_rpc = fugue_server::feishu_cli::rpc(&state, &json!({ "subcommand": "send", "args": { "text": "hi", "mode": "text" }, "block_id": block_id })).await.unwrap();
    assert_eq!(via_rpc["reply"]["delivery"], json!("thread"));
    let failure = fugue_server::feishu_cli::rpc(&state, &json!({ "subcommand": "send", "args": {} })).await.unwrap();
    assert_eq!(failure["failure"]["code"], json!("bad_request"));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
