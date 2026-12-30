//! A program started through a link is named as the app names it (`ProgramIconCatalog.
//! programName`): the kernel calls it by the file it runs, argv[0] by the link, and argv[0] wins
//! only when the app knows that name and not the file's. On Linux argv[0] always names it: most
//! commands there are links (`python3` to `python3.12`, `vim` to `vim.basic`).
#![cfg(any(target_os = "macos", target_os = "linux"))]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn block(state: &Arc<ServerState>, block_id: &str) -> Value {
    let snap = rpc(state, "server.state", json!({}));
    snap["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|s| s["windows"].as_array().unwrap().iter())
        .flat_map(|w| w["blocks"].as_array().unwrap().iter())
        .find(|b| b["block_id"] == json!(block_id))
        .cloned()
        .unwrap_or_else(|| panic!("{block_id} not in {snap}"))
}

/// Not a test: what `fgsleeper`, a copy of this binary, runs.
#[test]
#[ignore]
fn sleeper() {
    std::thread::sleep(Duration::from_secs(30));
}

/// Runs `link args…` in a new session and waits until the server names its program `expected`.
fn named(state: &Arc<ServerState>, cwd: &Path, link: &Path, args: &[&str], expected: &str) -> Value {
    let command: Vec<String> = std::iter::once(link.to_string_lossy().into_owned()).chain(args.iter().map(|a| a.to_string())).collect();
    let session = rpc(
        state,
        "session.create",
        json!({ "cwd": cwd.to_string_lossy(), "command": command, "cols": 80, "rows": 24 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let b = block(state, &block_id);
        if b["program_name"] == json!(expected) {
            return b;
        }
        assert!(Instant::now() < deadline, "expected {expected}: {b}");
        std::thread::sleep(Duration::from_millis(150));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn programs_started_through_a_link_are_named_by_argv0_when_only_it_is_known() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-link-{short_id}"));
    std::fs::create_dir_all(temp.join("a")).unwrap();
    std::fs::create_dir_all(temp.join("b")).unwrap();
    let sleep = ["/bin/sleep", "/usr/bin/sleep"].into_iter().find(|p| Path::new(p).exists()).expect("sleep");
    // A file the app does not know (`fgsleeper`), started as `python3`: Python.
    let unknown = temp.join("fgsleeper");
    std::fs::copy(std::env::current_exe().unwrap(), &unknown).unwrap();
    std::os::unix::fs::symlink(&unknown, temp.join("a/python3")).unwrap();
    // `sleep`, which the app knows, started as `python3`: still sleep, but for Linux.
    std::os::unix::fs::symlink(sleep, temp.join("b/python3")).unwrap();

    let state = ServerState::new(temp.clone(), None);
    let b = named(&state, &temp, &temp.join("a/python3"), &["sleeper", "--exact", "--ignored"], "python3");
    assert_eq!(b["title"], json!("python3"), "the title a new program gets is the name shown: {b}");
    std::thread::sleep(Duration::from_millis(700));
    let again = block(&state, b["block_id"].as_str().unwrap());
    assert!(again["exited"].is_null() && again["program_name"] == json!("python3"), "still running as python3: {again}");
    named(&state, &temp, &temp.join("b/python3"), &["30"], if cfg!(target_os = "linux") { "python3" } else { "sleep" });
    for s in rpc(&state, "server.state", json!({}))["sessions"].as_array().unwrap() {
        let _ = handle_rpc(&state, RpcRequest { id: "t".into(), method: "session.destroy".into(), params: json!({ "session_id": s["session_id"] }) });
    }
    let _ = std::fs::remove_dir_all(&temp);
}
