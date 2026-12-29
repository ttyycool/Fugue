//! The Mac app tells fugue-server which terminal each of its Feishu topics streams, so a reply
//! in that topic is typed there (and never into some other terminal).
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(
        state,
        RpcRequest {
            id: "t".into(),
            method: method.into(),
            params,
        },
    );
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_apps_topic_routes_are_kept_and_counted() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-routes-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);

    assert_eq!(
        rpc(&state, "feishu.status", json!({}))["topic_route_count"],
        0
    );

    let reply = rpc(
        &state,
        "feishu.set_topic_routes",
        json!({ "routes": [
            { "block_id": "18A73DD7-66C5-4FB3-8620-6715D1154955",
              "message_ids": ["om_root", "om_card", " "] },
            { "block_id": "block:3817AAD7-A128-471C-8BA9-D36FAF1EC2E3",
              "message_ids": ["om_shop_root"] }
        ] }),
    );
    assert_eq!(reply["topic_route_count"], 3);
    assert_eq!(
        rpc(&state, "feishu.status", json!({}))["topic_route_count"],
        3
    );

    // The app sends all of its routes each time: an empty list clears them.
    let cleared = rpc(&state, "feishu.set_topic_routes", json!({ "routes": [] }));
    assert_eq!(cleared["topic_route_count"], 0);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
