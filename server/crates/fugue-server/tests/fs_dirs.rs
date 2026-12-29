//! `fs.*` (feature `fs.dirs`) and `require_cwd` through the server's RPC dispatch, against a
//! scratch server state with HOME pointed at a temp folder: `~` is that home, folders are made
//! and listed there, the folders sessions start in come back from `fs.recent_dirs`, and
//! `require_cwd` refuses a missing folder while a request without it still starts in home.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::sync::Arc;

fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(resp.error.unwrap_or_default())
    }
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    call(state, method, params).unwrap_or_else(|e| panic!("{method} failed: {e}"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn folders_on_a_scratch_server() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-fs-{short}"));
    let home = root.join("home");
    std::fs::create_dir_all(home.join("projects/fugue")).unwrap();
    std::fs::create_dir_all(home.join("projects/.cache")).unwrap();
    std::fs::create_dir_all(home.join("projects/web")).unwrap();
    // The only environment change in this test binary.
    std::env::set_var("HOME", &home);
    std::env::remove_var("CODEX_HOME");
    let home_s = home.to_string_lossy().to_string();
    let state = ServerState::new(root.join("state"), None);

    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().iter().any(|f| f == "fs.dirs"));

    // `~` is this server's home.
    let info = rpc(&state, "fs.dir_info", json!({ "path": "~/projects/fugue/" }));
    assert_eq!(info, json!({ "path": format!("{home_s}/projects/fugue"), "exists": true, "is_dir": true, "readable": true }));
    let missing = rpc(&state, "fs.dir_info", json!({ "path": "~/projects/new-app" }));
    assert_eq!(missing["exists"], false);
    assert_eq!(missing["path"], json!(format!("{home_s}/projects/new-app")));
    assert!(call(&state, "fs.dir_info", json!({})).is_err());

    // Completion.
    let listed = rpc(&state, "fs.list_dirs", json!({ "path": "~/projects", "prefix": "f" }));
    assert_eq!(listed["dirs"], json!(["fugue"]));
    assert_eq!(rpc(&state, "fs.list_dirs", json!({ "path": "~/projects" }))["dirs"], json!(["fugue", "web"]));
    assert_eq!(rpc(&state, "fs.list_dirs", json!({ "path": "~/projects", "prefix": "." }))["dirs"], json!([".cache"]));
    // Files only when asked (a remote host's Insert Path).
    assert!(rpc(&state, "fs.list_dirs", json!({ "path": "~/projects" })).get("files").is_none());
    std::fs::write(home.join("projects/readme.md"), "x").unwrap();
    let both = rpc(&state, "fs.list_dirs", json!({ "path": "~/projects", "files": true }));
    assert_eq!((both["dirs"].clone(), both["files"].clone()), (json!(["fugue", "web"]), json!(["readme.md"])));

    // require_cwd: refused, and nothing started.
    let err = call(&state, "session.create", json!({ "cwd": format!("{home_s}/projects/new-app"), "require_cwd": true, "command": ["/bin/sh"] })).unwrap_err();
    assert_eq!(err, format!("cwd_missing: {home_s}/projects/new-app"));
    let err = call(&state, "agent.launch", json!({ "agent": "claude", "target": "new_session", "cwd": "~/projects/new-app", "require_cwd": true, "shell_command": ["/bin/sh"] })).unwrap_err();
    assert!(err.starts_with("cwd_missing: "), "{err}");
    assert_eq!(state.snapshot().sessions.len(), 0, "nothing started");

    // Without it a missing folder still starts in home, as other clients expect.
    let fallback = rpc(&state, "session.create", json!({ "cwd": format!("{home_s}/projects/new-app"), "command": ["/bin/sh"] }));
    assert_eq!(fallback["cwd"], json!(home_s));

    // Made, then started there with require_cwd (`~` expanded by the server).
    let made = rpc(&state, "fs.make_dir", json!({ "path": "~/projects/new-app/src" }));
    assert_eq!(made["is_dir"], true);
    let created = rpc(&state, "session.create", json!({ "cwd": "~/projects/new-app/src", "require_cwd": true, "command": ["/bin/sh"] }));
    assert_eq!(created["cwd"], json!(format!("{home_s}/projects/new-app/src")));
    let sid = created["session_id"].as_str().unwrap().to_string();
    let tab = rpc(&state, "window.new", json!({ "session_id": sid, "cwd": format!("{home_s}/projects/web"), "require_cwd": true, "command": ["/bin/sh"] }));
    assert_eq!(tab["cwd"], json!(format!("{home_s}/projects/web")));
    let err = call(&state, "window.new", json!({ "session_id": sid, "cwd": "/no/such/dir", "require_cwd": true })).unwrap_err();
    assert!(err.starts_with("cwd_missing: "), "{err}");

    // Recent: the live terminals' folders, each once, existing only; kept after they close.
    let recent = rpc(&state, "fs.recent_dirs", json!({ "limit": 10 }));
    let paths: Vec<String> = recent["dirs"].as_array().unwrap().iter().map(|d| d["path"].as_str().unwrap().to_string()).collect();
    assert!(paths.contains(&format!("{home_s}/projects/new-app/src")), "{paths:?}");
    assert!(paths.contains(&format!("{home_s}/projects/web")), "{paths:?}");
    let unique: std::collections::HashSet<&String> = paths.iter().collect();
    assert_eq!(unique.len(), paths.len(), "each once: {paths:?}");
    rpc(&state, "session.destroy", json!({ "session_id": sid }));
    let fid = fallback["session_id"].as_str().unwrap().to_string();
    rpc(&state, "session.destroy", json!({ "session_id": fid }));
    std::fs::remove_dir_all(home.join("projects/web")).unwrap();
    let after = rpc(&state, "fs.recent_dirs", json!({}));
    let paths: Vec<String> = after["dirs"].as_array().unwrap().iter().map(|d| d["path"].as_str().unwrap().to_string()).collect();
    assert!(paths.contains(&format!("{home_s}/projects/new-app/src")), "kept after its session closed: {paths:?}");
    assert!(!paths.contains(&format!("{home_s}/projects/web")), "a removed folder is left out: {paths:?}");
    assert!(root.join("state").join("recent-dirs.json").exists());

    let _ = std::fs::remove_dir_all(&root);
}
