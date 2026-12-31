//! Files and images sent to the bot, inside a scratch server with no Terminal app: a file the
//! owner replies in a topic is downloaded and its path typed into the topic's real terminal, and
//! a new image opens the launcher with the image in its prompt. Feishu is a recording fake that
//! serves the resources, so nothing reaches Feishu.
#![cfg(unix)]

use fugue_feishu::bridge::media::ResourceBody;
use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn message(event_id: &str, message_id: &str, root: Option<&str>, msg_type: &str, content: Value) -> Value {
    let mut msg = json!({
        "message_id": message_id, "chat_id": "oc_dm", "chat_type": "p2p", "message_type": msg_type,
        "content": content.to_string()
    });
    if let Some(root) = root {
        msg["root_id"] = json!(root);
        msg["parent_id"] = json!(root);
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event_id, "event_type": "im.message.receive_v1" },
        "event": { "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" }, "message": msg }
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_file_reaches_the_topics_terminal_and_an_image_opens_the_launcher() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-media-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.join("state"), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);

    // A real tab running `cat`, bound to a topic.
    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().expect("the session's block").to_string();
    feishu.bind_block(&block_id, "oc_dm".into(), "om_root".into(), None).unwrap();

    recorder.set_resource("om_file", "file_v3_notes", Ok(ResourceBody { content_type: "text/plain".into(), bytes: b"hello notes".to_vec() }));
    let file = message("ev1", "om_file", Some("om_root"), "file", json!({ "file_key": "file_v3_notes", "file_name": "notes.txt" }));
    feishu.handle_inbound_payload(file.to_string().as_bytes()).await;
    assert_eq!(recorder.fetched_resources(), vec!["om_file/file_v3_notes"]);

    let deadline = Instant::now() + Duration::from_secs(10);
    let mut text = String::new();
    while Instant::now() < deadline {
        text = rpc(&state, "block.capture", json!({ "block_id": block_id }))["output"].as_str().unwrap_or_default().to_string();
        if text.contains("notes.txt]") {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(text.contains("Please inspect this attachment:"), "{text}");
    // The terminal wraps the long path: read it from the text without line breaks.
    let joined: String = text.lines().map(str::trim_end).collect();
    let start = joined.find("[Attached file (notes.txt): ").expect("the attachment line") + "[Attached file (notes.txt): ".len();
    let path = &joined[start..start + joined[start..].find(']').unwrap()];
    assert_eq!(std::fs::read(path).unwrap(), b"hello notes", "the typed path holds the file");
    assert!(path.contains("feishu-media"), "in the server's media directory: {path}");

    // A new image from the owner: the launcher card, the image in its prompt.
    recorder.set_resource("om_img", "img_v3_x", Ok(ResourceBody { content_type: "image/png".into(), bytes: vec![0x89, 0x50, 0x4E, 0x47] }));
    feishu.handle_inbound_payload(message("ev2", "om_img", None, "image", json!({ "image_key": "img_v3_x" })).to_string().as_bytes()).await;
    let card = recorder
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Post { receive_id, card, .. } if receive_id == "oc_dm" => Some(card.to_string()),
            _ => None,
        })
        .expect("the launcher card");
    assert!(card.contains("Please inspect this image: ") && card.contains(".png"), "{card}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
