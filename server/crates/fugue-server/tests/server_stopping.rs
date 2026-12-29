//! `server.stopping` (`server_stopping.v1`): as the server begins to stop, every connected client
//! hears it before any terminal ends, so the Terminal can save the agents still running in them
//! and knows the ones it then sees end were ended by the server.
#![cfg(unix)]

use fugue_protocol::{Frame, FrameKind, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::state::{STOPPING_EVENT, STOPPING_FEATURE};
use fugue_server::transport::serve_local_ipc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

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

/// The payload of the next `server.stopping` event frame on `stream`, failing after 5 s.
async fn next_stopping(stream: &mut tokio::net::UnixStream) -> Value {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let frame = Frame::read_from(stream).await.unwrap().expect("the connection stays open");
            if frame.kind != FrameKind::Event {
                continue;
            }
            let event: Value = serde_json::from_slice(&frame.payload).unwrap();
            if event["event"] == STOPPING_EVENT {
                return event["payload"].clone();
            }
        }
    })
    .await
    .expect("no server.stopping")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stopping_server_tells_its_clients_before_its_terminals_end() {
    let dir = short_dir("ss");
    let state = ServerState::new(dir.clone(), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!(STOPPING_FEATURE)));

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
    let mut client = tokio::net::UnixStream::connect(&sock).await.unwrap();
    // Once its first call is answered the connection is served, and so hears events.
    let req = RpcRequest { id: "v".into(), method: "server.version".into(), params: json!({}) };
    Frame::json(FrameKind::RpcRequest, 0, &req).unwrap().write_to(&mut client).await.unwrap();
    while Frame::read_from(&mut client).await.unwrap().unwrap().kind != FrameKind::RpcResponse {}

    // Without terminals there is nothing to wait for.
    assert!(!state.announce_stopping());
    assert_eq!(next_stopping(&mut client).await["block_count"], 0);

    rpc(&state, "session.create", json!({ "label": "s", "cwd": "/tmp", "command": ["/bin/sh"] }));
    assert!(state.announce_stopping(), "a server with terminals waits for its clients");
    assert_eq!(next_stopping(&mut client).await["block_count"], 1);
    // The announcement ends nothing: the terminal is still there for the clients to save.
    let listed = rpc(&state, "session.list", json!({}));
    assert_eq!(listed["sessions"].as_array().unwrap().len(), 1);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}
