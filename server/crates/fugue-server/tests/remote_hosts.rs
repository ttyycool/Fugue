//! The saved remote host list (contract C2) end to end: tokens reach clients on the local socket
//! only, never `/v1/ws`; `remote_hosts.changed` reaches every client without them; and the real
//! `fugue` CLI (`fugue-server ctl --host NAME`) resolves NAME through the local server's list,
//! or `remotes.json` when no server runs, and runs the command on that host.
#![cfg(unix)]

use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_server::transport::{build_http_router, serve_local_ipc};
use fugue_server::ServerState;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio_tungstenite::tungstenite::Message;

fn short_dir(tag: &str) -> PathBuf {
    let id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = PathBuf::from(format!("/tmp/fg-{tag}-{id}"));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// A server with its socket and an HTTP listener; `token` protects `/v1/ws`.
async fn start_server(dir: &Path, token: Option<&str>) -> (Arc<ServerState>, PathBuf, std::net::SocketAddr) {
    let state = ServerState::new(dir.to_path_buf(), None);
    state.set_auth_token(token.map(String::from));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let router = build_http_router(Arc::clone(&state));
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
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
    (state, sock, addr)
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

fn ws_rpc(id: &str, method: &str, params: Value) -> Message {
    let req = RpcRequest { id: id.into(), method: method.into(), params };
    Message::Binary(Frame::json(FrameKind::RpcRequest, 0, &req).unwrap().encode().unwrap())
}

fn cli(env: &[(&str, &Path)], args: &[&str]) -> (i32, String, String) {
    let mut cmd = std::process::Command::new(env!("CARGO_BIN_EXE_fugue-server"));
    cmd.arg("ctl").args(args).env_remove("FUGUE_PANE").env_remove("FUGUE_SOCKET").env_remove("XDG_CONFIG_HOME");
    for (k, v) in env {
        cmd.env(k, v);
        // Never discover a control socket in /tmp/fugue-<uid> (a running Fugue's): the test's dir.
        if *k == "FUGUE_REMOTES_FILE" {
            cmd.env("FUGUE_STATE_DIR", v.parent().unwrap());
        }
    }
    let out = cmd.output().unwrap();
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

async fn cli_async(env: Vec<(&'static str, PathBuf)>, args: Vec<&'static str>) -> (i32, String, String) {
    tokio::task::spawn_blocking(move || {
        let env: Vec<(&str, &Path)> = env.iter().map(|(k, v)| (*k, v.as_path())).collect();
        cli(&env, &args)
    })
    .await
    .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn tokens_stay_on_the_local_socket_and_changes_reach_every_client() {
    let dir = short_dir("rh");
    let (_state, sock, addr) = start_server(&dir, Some("server-token")).await;

    let (ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/v1/ws?token=server-token")).await.unwrap();
    let (mut ws_tx, mut ws_rx) = ws.split();
    let (frames_tx, mut frames) = tokio::sync::mpsc::unbounded_channel::<Value>();
    tokio::spawn(async move {
        while let Some(Ok(Message::Binary(data))) = ws_rx.next().await {
            let frame = Frame::decode(&data).unwrap();
            let v: Value = serde_json::from_slice(&frame.payload).unwrap();
            let _ = frames_tx.send(v);
        }
    });
    async fn next_where(rx: &mut tokio::sync::mpsc::UnboundedReceiver<Value>, pred: impl Fn(&Value) -> bool) -> Value {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let v = rx.recv().await.unwrap();
                if pred(&v) {
                    return v;
                }
            }
        })
        .await
        .expect("frame in time")
    }

    // The Terminal app adds a host over the local socket and is given its token back.
    let added = local_rpc(&sock, "remote_hosts.add", json!({"name": "Devbox", "address": "http://10.9.9.9:17777/mobile?token=HOST-SECRET"})).await;
    assert!(added.ok, "{:?}", added.error);
    let host = added.result.unwrap()["host"].clone();
    assert_eq!(host["token"], "HOST-SECRET");

    // Every client hears of it, without the token.
    let ev = next_where(&mut frames, |v| v["event"] == "remote_hosts.changed").await;
    assert_eq!(ev["payload"]["hosts"][0]["name"], "Devbox");
    assert!(!ev.to_string().contains("HOST-SECRET"));

    // Over /v1/ws: the list, resolve, and `control` → `call` carry no token.
    ws_tx.send(ws_rpc("w1", "remote_hosts.list", json!({}))).await.unwrap();
    let reply = next_where(&mut frames, |v| v["id"] == "w1").await;
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["result"]["hosts"][0]["has_token"], true);
    assert!(!reply.to_string().contains("HOST-SECRET"), "{reply}");
    ws_tx.send(ws_rpc("w2", "remote_hosts.resolve", json!({"name": "devbox"}))).await.unwrap();
    let reply = next_where(&mut frames, |v| v["id"] == "w2").await;
    assert_eq!(reply["result"]["host"]["cli_name"], "devbox");
    assert!(!reply.to_string().contains("HOST-SECRET"), "{reply}");
    ws_tx
        .send(ws_rpc("w3", "control", json!({"request": {"op": "call", "method": "remote_hosts.list"}})))
        .await
        .unwrap();
    let reply = next_where(&mut frames, |v| v["id"] == "w3").await;
    assert_eq!(reply["ok"], true, "{reply}");
    assert!(!reply.to_string().contains("HOST-SECRET"), "{reply}");

    // A remote client may rename it; the local list still has the token.
    ws_tx
        .send(ws_rpc("w4", "remote_hosts.update", json!({"id": host["id"], "name": "Renamed"})))
        .await
        .unwrap();
    let reply = next_where(&mut frames, |v| v["id"] == "w4").await;
    assert_eq!(reply["result"]["host"]["name"], "Renamed");
    let listed = local_rpc(&sock, "remote_hosts.list", json!({})).await.result.unwrap();
    assert_eq!(listed["hosts"][0]["token"], "HOST-SECRET");

    // Saved, private.
    use std::os::unix::fs::PermissionsExt;
    let mode = std::fs::metadata(dir.join("remote-hosts.json")).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_cli_runs_commands_on_a_saved_host_found_through_the_server_or_remotes_json() {
    // The other machine: a server with a token and a terminal.
    let remote_dir = short_dir("rr");
    let (remote, _remote_sock, remote_addr) = start_server(&remote_dir, Some("REMOTE-TOKEN")).await;
    let session = remote
        .create_session(Some("far".into()), Some(remote_dir.to_string_lossy().into_owned()), Some(vec!["/bin/sh".into()]), 80, 24)
        .unwrap();
    let remote_block = session.windows[0].blocks[0].block_id.clone();

    // This machine's server, which saved that host; its remotes.json is a scratch file.
    let local_dir = short_dir("rl");
    let remotes = local_dir.join("remotes.json");
    let (_local, sock, _) = start_server(&local_dir, None).await;
    let added = local_rpc(
        &sock,
        "remote_hosts.add",
        json!({"name": "Far Box", "address": format!("http://{remote_addr}"), "token": "REMOTE-TOKEN"}),
    )
    .await;
    assert!(added.ok, "{:?}", added.error);

    let env = vec![("FUGUE_SERVER_SOCKET", sock.clone()), ("FUGUE_REMOTES_FILE", remotes.clone())];
    let (code, out, err) = cli_async(env.clone(), vec!["--host", "far-box", "block", "ls"]).await;
    assert_eq!(code, 0, "{err}");
    assert!(out.contains(&remote_block), "{out}");

    let (code, out, err) = cli_async(env.clone(), vec!["hosts"]).await;
    assert_eq!(code, 0, "{err}");
    assert!(out.contains("far-box") && out.contains("(Far Box)"), "{out}");

    let (code, _, err) = cli_async(env.clone(), vec!["--host", "nowhere", "ls"]).await;
    assert_eq!(code, 1);
    assert!(err.contains("No saved host named 'nowhere'") && err.contains("saved: far-box"), "{err}");

    // A wrong token is refused by the other server.
    let bad = local_rpc(&sock, "remote_hosts.add", json!({"name": "Bad", "address": format!("http://{remote_addr}/t/abcdefgh12"), "token": "WRONG"})).await;
    assert!(bad.ok);
    let (code, _, err) = cli_async(env.clone(), vec!["--host", "bad", "ls"]).await;
    assert_eq!(code, 1);
    assert!(err.contains("Cannot reach bad"), "{err}");

    // No server here: `remotes.json` alone.
    std::fs::write(
        &remotes,
        serde_json::to_vec(&json!({"hosts": [{"name": "old", "url": format!("http://{remote_addr}/mobile?token=REMOTE-TOKEN"), "token": ""}]})).unwrap(),
    )
    .unwrap();
    let env = vec![("FUGUE_SERVER_SOCKET", local_dir.join("missing.sock")), ("FUGUE_REMOTES_FILE", remotes.clone())];
    let (code, out, err) = cli_async(env, vec!["--host", "old", "--json", "ls"]).await;
    assert_eq!(code, 0, "{err}");
    assert!(out.contains(&remote_block), "{out}");

    let _ = std::fs::remove_dir_all(&remote_dir);
    let _ = std::fs::remove_dir_all(&local_dir);
}
