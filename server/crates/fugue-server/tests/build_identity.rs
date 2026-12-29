//! `build_identity.v1` through the server's RPC dispatch: `server.version` and `server.info`
//! say what build the running server is. A test binary runs from cargo's target directory, not
//! from an app bundle, so `build` and `revision` are null here and `executable` is this binary;
//! reading them from a bundle's `Info.plist` is covered by the module's unit tests.
#![cfg(any(unix, windows))]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::sync::Arc;

fn rpc(state: &Arc<ServerState>, method: &str) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params: json!({}) });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_server_says_what_build_it_is() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-bi-{short}"));
    let state = ServerState::new(root.join("state"), None);
    let own = std::fs::canonicalize(std::env::current_exe().unwrap()).unwrap();

    #[cfg(windows)]
    let digest = {
        use sha2::{Digest, Sha256};
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("image.bin");
        std::fs::write(&path, b"running image").unwrap();
        let image = std::fs::File::open(&path).unwrap();
        std::fs::rename(&path, root.join("previous.bin")).unwrap();
        std::fs::write(&path, b"replacement image").unwrap();
        fugue_server::build_identity::capture_daemon_image(image);
        format!("{:x}", Sha256::digest(b"running image"))
    };

    for method in ["server.version", "server.info"] {
        let reply = rpc(&state, method);
        assert!(
            reply["features"].as_array().unwrap().iter().any(|f| f == "build_identity.v1"),
            "{method} lists the feature"
        );
        #[cfg(windows)]
        assert_eq!(reply["executable_sha256"], json!(digest), "{method}: running image");
        let object = reply.as_object().unwrap();
        // Present and null outside a bundle: a client tells "not known" from "too old to say".
        assert!(object.contains_key("build") && reply["build"].is_null(), "{method}: build");
        assert!(object.contains_key("revision") && reply["revision"].is_null(), "{method}: revision");
        assert_eq!(reply["executable"], json!(own.to_string_lossy()), "{method}: executable");
    }
    let _ = std::fs::remove_dir_all(&root);
}
