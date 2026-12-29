//! `agent.launch {trust_folder}` against stand-ins that ask whether their folder is trusted: the
//! server answers with the keys the user would press, the agent does not count as waiting
//! meanwhile, and without it the question is the user's.
//!
//! HOME and PATH are pointed at a temp folder holding the stand-ins, so no real agent CLI is run.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Claude Code's screen, "No, exit" highlighted as it does: ↑/↓ move, Enter answers. `DEAF`: no
/// key does anything.
const CLAUDE: &str = r#"
$| = 1; system("/bin/stty", "-icanon", "-echo", "min", "1");
my $yes = 0;
sub draw {
  print "\e[H\e[2J Accessing workspace:\n\n /work\n\n Quick safety check: Is this a project you created or one you trust?\n\n";
  print $yes ? "   No, exit\n ❯ Yes, I trust this folder\n" : " ❯ No, exit\n   Yes, I trust this folder\n";
  print "\n Enter to confirm · Esc to cancel\n";
}
draw();
while (sysread(STDIN, my $key, 8)) {
  next if $ENV{DEAF};
  if ($key eq "\e[B") { $yes = 1; draw(); } elsif ($key eq "\e[A") { $yes = 0; draw(); } elsif ($key =~ /[\r\n]/) { last; }
}
print "\e[H\e[2J";
exit 1 unless $yes;
print "TRUSTED\n"; sleep 600;
"#;

/// Cursor's, whose options have keys of their own; this folder has MCP servers.
const CURSOR: &str = r#"
$| = 1; system("/bin/stty", "-icanon", "-echo", "min", "1");
print "\e[H\e[2J Workspace Trust Required\n\n Do you trust the contents of this directory?\n\n";
print " ▶ [a] Trust this workspace\n   [w] Trust this workspace, but don't enable all MCP servers\n   [q] Quit\n";
sysread(STDIN, my $key, 8);
print "\e[H\e[2JPICKED[$key]\n"; sleep 600;
"#;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let answer = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(answer.ok, "{method}: {:?}", answer.error);
    answer.result.unwrap()
}

fn screen(state: &Arc<ServerState>, block: &str) -> String {
    rpc(state, "block.capture", json!({ "block_id": block }))["output"].as_str().unwrap_or_default().to_string()
}

fn activity(state: &Arc<ServerState>, block: &str) -> Value {
    rpc(state, "block.activity", json!({ "block_id": block }))["activity"].take()
}

/// The phases the block goes through until `done` holds.
async fn phases_until(state: &Arc<ServerState>, block: &str, done: impl Fn(&str, &Value) -> bool) -> Vec<String> {
    let started = Instant::now();
    let mut seen: Vec<String> = Vec::new();
    loop {
        let activity = activity(state, block);
        let phase = activity["phase"].as_str().unwrap_or_default().to_string();
        if seen.last() != Some(&phase) {
            seen.push(phase);
        }
        let text = screen(state, block);
        if done(&text, &activity) {
            return seen;
        }
        assert!(started.elapsed() < Duration::from_secs(30), "{seen:?} {activity}\n{text}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_launch_that_trusts_its_folder_is_not_asked() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-trust-{short}"));
    let (bin, real) = (root.join("home/.local/bin"), root.join("real"));
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&real).unwrap();
    // The process is named after the agent: a link to perl.
    for (name, body) in [("claude", CLAUDE), ("cursor-agent", CURSOR)] {
        let (path, program, script) = (bin.join(name), real.join(name), real.join(format!("{name}.pl")));
        std::os::unix::fs::symlink("/usr/bin/perl", &program).unwrap();
        std::fs::write(&script, body).unwrap();
        std::fs::write(&path, format!("#!/bin/sh\nexec '{}' '{}'\n", program.display(), script.display())).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    std::env::set_var("HOME", root.join("home"));
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));
    let state = ServerState::new(root.join("state"), None);
    let features = rpc(&state, "server.version", json!({}))["features"].clone();
    assert!(features.as_array().unwrap().iter().any(|f| f == "agent_launch.trust_folder.v1"));
    let launch = |agent: &str, more: Value| {
        let mut params = json!({ "agent": agent, "cwd": root.to_string_lossy(), "shell_command": ["/bin/sh"], "first_prompt_fallback_ms": 300 });
        params.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        rpc(&state, "agent.launch", params)["block_id"].as_str().unwrap().to_string()
    };

    // Not asked for: the question stands, and is the user's.
    let asked = launch("claude", json!({}));
    let phases = phases_until(&state, &asked, |_, activity| activity["phase"] == "blocked").await;
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert!(screen(&state, &asked).contains("❯ No, exit"), "{phases:?} {}", screen(&state, &asked));

    let trusted = launch("claude", json!({ "trust_folder": true }));
    let phases = phases_until(&state, &trusted, |text, _| text.contains("TRUSTED")).await;
    tokio::time::sleep(Duration::from_millis(600)).await;
    let after = activity(&state, &trusted);
    assert!(!phases.contains(&"blocked".to_string()) && after["phase"] != "blocked", "{phases:?} {after}");

    // The folder, not every MCP server in it.
    let cursor = launch("cursor", json!({ "trust_folder": true }));
    phases_until(&state, &cursor, |text, _| text.contains("PICKED[w]")).await;

    // One that takes no answer is the user's after all.
    let deaf = launch("claude", json!({ "trust_folder": true, "env": { "DEAF": "1" } }));
    phases_until(&state, &deaf, |_, activity| activity["phase"] == "blocked").await;

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
