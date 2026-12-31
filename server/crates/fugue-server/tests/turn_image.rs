//! `block.turn_image`: a client reads one image a transcript reported, by hash, from the server
//! that runs the agent (the bytes never travel with the transcript).
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(
        state,
        RpcRequest {
            id: "t".into(),
            method: method.into(),
            params,
        },
    );
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(format!("{:?}", resp.error))
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_reported_image_is_served_by_hash_and_nothing_else_is() {
    const RED_3X2: &str = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP4z8AAQQxwFgBB0gX7h/C5SAAAAABJRU5ErkJggg==";
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-img-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": temp.to_string_lossy(), "command": ["/bin/sh"], "cols": 80, "rows": 24 }),
    )
    .unwrap();
    let block_id = session["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();

    // A Claude Code log whose prompt carried an image, as the transcript parser reads it.
    let log = temp.join("session.jsonl");
    let line = format!(
        r#"{{"type":"user","message":{{"role":"user","content":[{{"type":"text","text":"[Image #1] hi"}},{{"type":"image","source":{{"type":"base64","media_type":"image/png","data":"{RED_3X2}"}}}}]}}}}"#
    );
    std::fs::write(&log, format!("{line}\n")).unwrap();
    let image = fugue_conversations::turn_images::image_in_log(
        &log,
        0,
        "/message/content/1/source/data",
        RED_3X2,
        Some("image/png"),
    )
    .unwrap();

    let served = rpc(
        &state,
        "block.turn_image",
        json!({ "block_id": block_id, "hash": image.hash }),
    )
    .unwrap();
    assert_eq!(served["media_type"], "image/png");
    assert_eq!(served["data"], RED_3X2);
    assert_eq!(served["hash"], image.hash.as_str());

    // Only images a transcript reported: any other hash (or file) is not read.
    assert!(rpc(
        &state,
        "block.turn_image",
        json!({ "block_id": block_id, "hash": "0123456789abcdef" })
    )
    .is_err());
    assert!(rpc(&state, "block.turn_image", json!({ "block_id": block_id })).is_err());
    state.shutdown_all();
    std::fs::remove_dir_all(&temp).ok();
}
