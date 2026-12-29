//! Why there is no quota, on a new machine and after the login changed: a scratch server with real
//! terminals, the integration it installs into a scratch home, and its status line run as Claude
//! Code runs it. The agents are stand-ins (`stub_agent`).
//! In a file of its own: it changes the process's HOME.
#![cfg(unix)]

mod stub_agent;

use fugue_cli::statusline::{self, Snapshot};
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn wait(what: &str, done: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(15);
    while !done() {
        assert!(Instant::now() < deadline, "timed out: {what}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// What a client is told of `agent`: the reason, or the first window's percentage.
fn quota(state: &Arc<ServerState>, agent: &str) -> Value {
    let all = rpc(state, "agent.quota", json!({}));
    let of = &all["quotas"][agent];
    match of["windows"].as_array().and_then(|w| w.first()) {
        Some(window) => window["used_percent"].clone(),
        None => of["unavailable"].clone(),
    }
}

/// Runs the status line in the home's Claude Code settings, in terminal `block`.
fn show_status_line(state: &Arc<ServerState>, home: &Path, block: &str, session: &str, tokens: u64) -> String {
    let settings: Value = serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap()).unwrap();
    let mut shell = Command::new("/bin/sh")
        .args(["-c", settings["statusLine"]["command"].as_str().unwrap()])
        .env("FUGUE_PANE", block)
        .env("FUGUE_STATUSLINE_DIR", &state.statusline_dir)
        .env_remove("FUGUE_CLI")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let report = json!({ "session_id": session, "context_window": { "total_input_tokens": tokens, "context_window_size": 200_000 } });
    shell.stdin.take().unwrap().write_all(report.to_string().as_bytes()).unwrap();
    String::from_utf8(shell.wait_with_output().unwrap().stdout).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_missing_quota_says_why_and_another_login_ends_the_old_numbers() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::path::PathBuf::from(format!("/tmp/fg-login-{short}"));
    let home = root.join("home");
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    std::fs::create_dir_all(home.join(".gemini/antigravity-cli")).unwrap();
    let before = json!({ "statusLine": { "type": "command", "command": "wc -c | tr -d ' '" } });
    std::fs::write(home.join(".claude/settings.json"), before.to_string()).unwrap();
    let fugue = root.join("fugue");
    std::fs::write(&fugue, format!("#!/bin/sh\nexec '{}' ctl \"$@\"\n", env!("CARGO_BIN_EXE_fugue-server"))).unwrap();
    std::fs::set_permissions(&fugue, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("SHELL", "/bin/sh");
    std::env::remove_var("CODEX_HOME");
    std::env::remove_var("CLAUDE_CONFIG_DIR");

    // A new machine: Codex needs nothing, the other two their status lines.
    let state = ServerState::new(root.join("state"), None);
    assert_eq!((quota(&state, "codex"), quota(&state, "claude"), quota(&state, "agy")), (json!("no_reading"), json!("not_connected"), json!("not_connected")));
    let integration = json!({ "root": home.to_string_lossy(), "cli": fugue.to_string_lossy() });
    // "Let agents name tabs" writes the skill and hooks again, and no status line.
    let mut naming = integration.clone();
    naming["component"] = json!("session");
    rpc(&state, "agent.integrations.install", naming);
    assert_eq!(quota(&state, "claude"), json!("not_connected"));
    rpc(&state, "agent.integrations.install", integration.clone());
    assert_eq!((quota(&state, "claude"), quota(&state, "agy")), (json!("no_reading"), json!("no_reading")));

    // A login with a plan was used an hour ago.
    let hour_ago = chrono::Utc::now().timestamp_millis() - 3_600_000;
    let report = json!({ "rate_limits": { "seven_day": { "used_percentage": 42, "resets_at": hour_ago / 1000 + 86_400 } } });
    let old = Snapshot::parse(report.to_string().as_bytes(), Some("claude"), hour_ago).unwrap();
    statusline::write_account_if_changed(&old, &state.statusline_dir, 0).unwrap();
    assert_eq!(quota(&state, "claude"), json!(42.0));

    let claude = stub_agent::link(&root.join("run"), "claude");
    let start = |vars: &[(&str, &Path)]| {
        let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }));
        let id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        let block = || state.get_block(&id).unwrap().snapshot();
        wait("the shell", || block().pid > 0 && block().foreground_group == block().pid);
        rpc(&state, "block.write", json!({ "block_id": id, "data": format!("{}\r", stub_agent::line(&claude, "t", vars)) }));
        wait("Claude Code", || block().agent.as_deref() == Some("claude") && block().own_account != vars.is_empty());
        id
    };
    let answer = |block: &str, session: &str| {
        // The user's own status line shows what it did, whatever Fugue reads.
        for tokens in [0, 1_200] {
            let shown = show_status_line(&state, &home, block, session, tokens);
            assert!(shown.trim().parse::<usize>().is_ok_and(|n| n > 50), "{shown:?}");
        }
    };
    // An account of its own (a registered command's folder) says nothing about the usual one.
    let other = home.join(".claude-other");
    let own = start(&[("CLAUDE_CONFIG_DIR", other.as_path())]);
    answer(&own, "own");
    assert_eq!(quota(&state, "claude"), json!(42.0));
    // The usual one, started again on an API key: nothing until it answers, then no plan.
    let usual = start(&[]);
    show_status_line(&state, &home, &usual, "usual", 0);
    assert_eq!(quota(&state, "claude"), json!(42.0));
    answer(&usual, "usual");
    assert_eq!(quota(&state, "claude"), json!("no_plan"));
    state.shutdown_all();

    // Also after its terminal is closed and the server started again.
    std::fs::remove_dir_all(statusline::pane_directory(&state.statusline_dir, &statusline::normalized_pane_key(&usual).unwrap())).unwrap();
    let again = ServerState::new(root.join("state"), None);
    assert_eq!(quota(&again, "claude"), json!("no_plan"));

    rpc(&again, "agent.integrations.uninstall", integration);
    let settings: Value = serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap()).unwrap();
    assert_eq!(settings, before);
    assert_eq!(quota(&again, "agy"), json!("not_connected"));
    again.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
