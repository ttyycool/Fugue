//! fugue-server holds the only Feishu connection; while the Mac app is connected it takes the
//! inbound events over its own connection (`feishu.subscribe_inbound` / `feishu.inbound_claim`),
//! and the server types a reply into a terminal only when no app took it.
#![cfg(unix)]

use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_server::transport::serve_local_ipc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::UnixStream;

async fn send_rpc<W: AsyncWrite + Unpin>(writer: &mut W, id: &str, method: &str, params: Value) {
    let req = RpcRequest { id: id.into(), method: method.into(), params };
    Frame::json(FrameKind::RpcRequest, 0, &req)
        .unwrap()
        .write_to(writer)
        .await
        .unwrap();
}

/// The next frame that is an RPC answer to `id` or a `feishu.inbound` event; others are skipped.
async fn next_relevant<R: AsyncRead + Unpin>(reader: &mut R, id: Option<&str>) -> Value {
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(10), Frame::read_from(reader))
            .await
            .expect("a frame in time")
            .unwrap()
            .expect("the connection is open");
        match frame.kind {
            FrameKind::RpcResponse if id.is_some() => {
                let resp: RpcResponse = serde_json::from_slice(&frame.payload).unwrap();
                if Some(resp.id.as_str()) == id {
                    return serde_json::to_value(resp).unwrap();
                }
            }
            FrameKind::Event if id.is_none() => {
                let v: Value = serde_json::from_slice(&frame.payload).unwrap();
                if v["event"] == "feishu.inbound" {
                    return v;
                }
            }
            _ => {}
        }
    }
}

fn reply_in_topic(event_id: &str, message_id: &str, root: &str, text: &str) -> Value {
    json!({
        "schema": "2.0",
        "header": {
            "event_id": event_id,
            "create_time": "1765162355000",
            "event_type": "im.message.receive_v1",
            "tenant_key": "2ed263bf32cf1651",
            "app_id": "cli_test_app"
        },
        "event": {
            "sender": {
                "sender_id": { "open_id": "ou_owner", "union_id": "on_owner", "user_id": "u1" },
                "sender_type": "user",
                "tenant_key": "2ed263bf32cf1651"
            },
            "message": {
                "message_id": message_id,
                "root_id": root,
                "parent_id": root,
                "create_time": "1765162355000",
                "chat_id": "oc_p2p",
                "chat_type": "p2p",
                "message_type": "text",
                "content": json!({ "text": text }).to_string(),
                "mentions": []
            }
        }
    })
}

async fn screen_contains(state: &Arc<ServerState>, block_id: &str, needle: &str) -> bool {
    for _ in 0..40 {
        if let Some(block) = state.get_block(block_id) {
            if block.format_plain(true, true).unwrap_or_default().contains(needle) {
                return true;
            }
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    false
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_app_takes_a_reply_while_connected_and_the_server_types_it_once_the_app_is_gone() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-fwd-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let ipc_path = temp.join("server.sock");
    let state = ServerState::new(temp.clone(), None);
    let ipc_state = Arc::clone(&state);
    let ipc = ipc_path.clone();
    tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc).await;
    });
    for _ in 0..50 {
        if ipc_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // The 设计 tab: `cat` shows on screen whatever is typed into it.
    let session = state
        .create_session(Some("设计".into()), Some("/tmp".into()), Some(vec!["/bin/cat".into()]), 80, 24)
        .unwrap();
    let block_id = session.windows[0].blocks[0].block_id.clone();
    state.feishu().set_topic_routes(vec![fugue_protocol::FeishuTopicRouteDto {
        block_id: block_id.clone(),
        message_ids: vec!["om_design_root".into()],
    }]);

    // The app connects and takes the inbound events.
    let stream = UnixStream::connect(&ipc_path).await.unwrap();
    let (mut reader, mut writer) = stream.into_split();
    send_rpc(&mut writer, "s1", "feishu.subscribe_inbound", json!({})).await;
    let subscribed = next_relevant(&mut reader, Some("s1")).await;
    assert_eq!(subscribed["ok"], true, "{subscribed}");
    assert!(state.feishu().status().app_inbound_connected);

    let payload = reply_in_topic("ev1", "om_r1", "om_design_root", "APP_TAKES_THIS");
    let feishu = Arc::clone(state.feishu());
    let raw = payload.to_string();
    let delivery = tokio::spawn(async move { feishu.handle_inbound_payload(raw.as_bytes()).await });
    let offered = next_relevant(&mut reader, None).await;
    assert_eq!(offered["kind"], "message");
    assert_eq!(offered["payload"], payload);
    send_rpc(&mut writer, "c1", "feishu.inbound_claim", json!({ "id": offered["id"] })).await;
    let claimed = next_relevant(&mut reader, Some("c1")).await;
    assert_eq!(claimed["ok"], true, "{claimed}");
    delivery.await.unwrap();
    assert!(
        !screen_contains(&state, &block_id, "APP_TAKES_THIS").await,
        "the server typed a reply the app took"
    );
    // A second claim of the same event is refused.
    send_rpc(&mut writer, "c2", "feishu.inbound_claim", json!({ "id": offered["id"] })).await;
    assert_eq!(next_relevant(&mut reader, Some("c2")).await["ok"], false);

    // The app quits: the server types replies in its topics itself.
    drop(reader);
    drop(writer);
    for _ in 0..50 {
        if !state.feishu().status().app_inbound_connected {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(!state.feishu().status().app_inbound_connected);
    state
        .feishu()
        .handle_inbound_payload(reply_in_topic("ev2", "om_r2", "om_design_root", "SERVER_TYPES_THIS").to_string().as_bytes())
        .await;
    assert!(screen_contains(&state, &block_id, "SERVER_TYPES_THIS").await);
    let status = state.feishu().status();
    assert_eq!((status.inbound_forwarded, status.inbound_server_handled), (1, 1));

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
