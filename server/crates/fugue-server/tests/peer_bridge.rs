//! `control` and the peer bridge end to end: a WebSocket client registers as peer `mac` (as
//! Fugue Agents does), and the real `fugue` CLI (`fugue-server ctl`) reaches both this server's
//! terminals and the peer's.
#![cfg(unix)]

use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_server::legacy_control::serve_legacy_control;
use fugue_server::transport::{build_http_router, serve_local_ipc};
use fugue_server::ServerState;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio_tungstenite::tungstenite::Message;

fn rpc_frame(id: &str, method: &str, params: Value) -> Message {
    let req = RpcRequest { id: id.into(), method: method.into(), params };
    Message::Binary(Frame::json(FrameKind::RpcRequest, 0, &req).unwrap().encode().unwrap())
}

/// The CLI with this test's server: `server.sock` (registry, peers) and, beside it, the control
/// socket (`control.sock`) the commands go to; never a running Fugue's.
fn cli(socket: &PathBuf, args: &[&str]) -> (i32, String, String) {
    let dir = socket.parent().unwrap();
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_fugue-server"))
        .arg("ctl")
        .args(args)
        .env("FUGUE_SERVER_SOCKET", socket)
        .env("FUGUE_SOCKET", dir.join("control.sock"))
        .env("FUGUE_STATE_DIR", dir)
        .env("FUGUE_REMOTES_FILE", dir.join("remotes.json"))
        .env_remove("FUGUE_PANE")
        .output()
        .unwrap();
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

async fn cli_async(socket: PathBuf, args: Vec<&'static str>) -> (i32, String, String) {
    tokio::task::spawn_blocking(move || cli(&socket, &args)).await.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_cli_reaches_local_terminals_and_a_registered_peer() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-p-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let ipc_path = temp.join("server.sock");

    let state = ServerState::new(temp.clone(), None);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let router = build_http_router(Arc::clone(&state));
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    let ipc_state = Arc::clone(&state);
    let ipc = ipc_path.clone();
    tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc).await;
    });
    let control_state = Arc::clone(&state);
    let control_path = temp.join("control.sock");
    let control = control_path.clone();
    tokio::spawn(async move {
        let _ = serve_legacy_control(control_state, &control).await;
    });
    for _ in 0..50 {
        if ipc_path.exists() && control_path.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    let session = state
        .create_session(
            Some("peer-test".into()),
            Some(temp.to_string_lossy().into_owned()),
            Some(vec!["/bin/sh".into()]),
            80,
            24,
        )
        .unwrap();
    let block_id = session.windows[0].blocks[0].block_id.clone();

    // The local server through the CLI: `control` runs the same ops as the control socket.
    let (code, out, err) = cli_async(ipc_path.clone(), vec!["block", "ls"]).await;
    assert_eq!(code, 0, "{err}");
    assert!(out.contains(&block_id), "{out}");
    let (code, _, err) = cli_async(ipc_path.clone(), vec!["send", "-b", Box::leak(block_id.clone().into_boxed_str()), "--enter", "echo PEER_LOCAL_OK"]).await;
    assert_eq!(code, 0, "{err}");
    let mut seen = false;
    for _ in 0..50 {
        let (_, out, _) = cli_async(ipc_path.clone(), vec!["capture", "-b", Box::leak(block_id.clone().into_boxed_str())]).await;
        if out.matches("PEER_LOCAL_OK").count() >= 2 {
            seen = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(seen, "the shell never echoed the text sent through the CLI");

    // No peer yet.
    let (code, _, err) = cli_async(ipc_path.clone(), vec!["--host", "mac", "ls"]).await;
    assert_eq!(code, 1);
    assert!(err.contains("No saved host named 'mac'"), "{err}");

    // A WebSocket client registers as `mac` and answers requests, as Fugue Agents does.
    let (ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/v1/ws")).await.unwrap();
    let (mut ws_tx, mut ws_rx) = ws.split();
    ws_tx.send(rpc_frame("r1", "peer.register", json!({"name": "mac"}))).await.unwrap();
    let received = Arc::new(parking_lot::Mutex::new(Vec::<Value>::new()));
    let seen_requests = Arc::clone(&received);
    let (registered_tx, registered_rx) = tokio::sync::oneshot::channel::<bool>();
    tokio::spawn(async move {
        let mut registered_tx = Some(registered_tx);
        while let Some(Ok(Message::Binary(data))) = ws_rx.next().await {
            let frame = Frame::decode(&data).unwrap();
            match frame.kind {
                FrameKind::RpcResponse => {
                    let resp: RpcResponse = serde_json::from_slice(&frame.payload).unwrap();
                    if resp.id == "r1" {
                        if let Some(tx) = registered_tx.take() {
                            let _ = tx.send(resp.ok);
                        }
                    }
                }
                FrameKind::Event => {
                    let v: Value = serde_json::from_slice(&frame.payload).unwrap();
                    if v["event"] != "peer.request" {
                        continue;
                    }
                    let id = v["id"].as_str().unwrap().to_string();
                    let request = v["request"].clone();
                    seen_requests.lock().push(request.clone());
                    let reply = match request["op"].as_str() {
                        Some("list") => json!({"id": id, "ok": true, "result": {"sessions": [{
                            "session_id": "session:M", "windows": [{"window_id": "window:M", "label": "mac-tab",
                            "blocks": [{"block_id": "block:M", "title": "claude"}]}]}]}}),
                        Some("capture") => json!({"id": id, "ok": true, "result": {"text": "mac screen\n\n"}}),
                        Some("send") | Some("send-key") => json!({"id": id, "ok": true, "result": {}}),
                        _ => json!({"id": id, "ok": false, "error": "this Mac does not allow that"}),
                    };
                    ws_tx.send(rpc_frame("reply", "peer.reply", reply)).await.unwrap();
                }
                _ => {}
            }
        }
    });
    assert!(tokio::time::timeout(Duration::from_secs(5), registered_rx).await.unwrap().unwrap());

    let (code, out, _) = cli_async(ipc_path.clone(), vec!["peers"]).await;
    assert_eq!((code, out.as_str()), (0, "mac\n"));
    let (code, out, err) = cli_async(ipc_path.clone(), vec!["--host", "mac", "block", "ls"]).await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(out, "block:M  claude\n");
    let (code, out, _) = cli_async(ipc_path.clone(), vec!["--host", "mac", "capture", "-b", "block:M", "--trim"]).await;
    assert_eq!((code, out.as_str()), (0, "mac screen\n"));
    let (code, _, err) = cli_async(ipc_path.clone(), vec!["--host", "mac", "send", "-b", "block:M", "--enter", "hi"]).await;
    assert_eq!(code, 0, "{err}");
    let (code, _, err) = cli_async(ipc_path.clone(), vec!["--host", "mac", "whoami"]).await;
    assert_eq!(code, 1);
    assert!(err.contains("does not allow"), "{err}");

    let sent = received.lock().clone();
    // `--enter`: sends the text and then Return as its own key press (aligned with Ghostty's
    // `input text` + `send key "enter"`, fire-and-forget without blocking on screen polling).
    let at = sent
        .iter()
        .position(|r| r == &json!({"op": "send", "block": "block:M", "text": "hi"}))
        .expect("send");
    assert_eq!(sent.get(at + 1), Some(&json!({"op": "send-key", "block": "block:M", "text": "enter"})), "{sent:?}");
    assert!(
        sent.iter().all(|r| r.get("block").map_or(true, |b| b != &json!(block_id))),
        "a peer request must not carry this machine's terminal"
    );

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
