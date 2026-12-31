//! `agent.*` (feature `agent_launch.v1`) against a scratch server state: the catalog finds stub
//! agents in a temp home, `agent.launch` makes sessions, tabs and splits and types the agent's
//! command at the shell's prompt, and integrations install into a temp home only.
//!
//! The process environment (HOME, PATH) is pointed at a temp folder holding stub agents, so no
//! real agent CLI on this machine is ever run.
#![cfg(unix)]

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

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

fn stub(dir: &Path, name: &str, body: &str) {
    let p = dir.join(name);
    std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn screen(state: &Arc<ServerState>, block_id: &str) -> String {
    rpc(state, "block.capture", json!({ "block_id": block_id }))["output"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

fn wait_for_screen(state: &Arc<ServerState>, block_id: &str, needle: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let text = screen(state, block_id);
        if text.contains(needle) || Instant::now() > deadline {
            return text;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

struct Scratch {
    root: PathBuf,
    home: PathBuf,
}

/// A temp home with stub `claude` and `codex` in `~/.local/bin` (searched before the system
/// folders), HOME and PATH pointed there. Short paths: Unix socket paths must stay short.
fn scratch() -> Scratch {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-agent-{short}"));
    let home = root.join("home");
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    stub(&bin, "claude", r#"printf 'FAKE-CLAUDE[%s]\n' "$@""#);
    stub(
        &bin,
        "codex",
        r#"if [ "$*" = "debug models" ]; then echo '{"models":[{"slug":"gate-one","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}],"default_reasoning_level":"medium"},{"slug":"gate-two"}]}'; elif [ "$1" = debug ]; then echo '{"models":[{"slug":"stub-gpt","display_name":"Stub GPT","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}],"service_tiers":[{"id":"priority","name":"Fast","description":"2x speed"}],"default_service_tier":null}]}'; else printf 'FAKE-CODEX[%s]\n' "$@"; fi"#,
    );
    stub(&bin, "cursor-agent", r#"printf 'FAKE-CURSOR[%s]\n' "$@""#);
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));
    Scratch { root, home }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn catalog_launch_and_integrations_on_a_scratch_server() {
    let scratch = scratch();
    let state = ServerState::new(scratch.root.join("state"), None);

    // Advertised.
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().iter().any(|f| f == "agent_launch.v1"));
    assert!(version["features"].as_array().unwrap().iter().any(|f| f == "agent_launch.cursor_prompt.v1"));
    assert!(version["features"].as_array().unwrap().iter().any(|f| f == "agent_launch.claude_prompt.v1"));
    for agent in ["codex", "traex", "agy"] {
        let feature = format!("agent_launch.{agent}_prompt.v1");
        assert!(version["features"].as_array().unwrap().iter().any(|f| f == feature.as_str()), "{feature}");
    }

    // The catalog finds the stubs and reads codex's models from it.
    let catalog = rpc(&state, "agent.catalog", json!({ "agents": ["codex", "claude", "agy"], "refresh": true }));
    let agents = catalog["agents"].as_array().unwrap();
    let entry = |id: &str| agents.iter().find(|a| a["id"] == id).unwrap().clone();
    let codex = entry("codex");
    assert_eq!(codex["installed"], true);
    assert!(codex["executable"].as_str().unwrap().ends_with("/.local/bin/codex"));
    assert_eq!(codex["models_live"], true);
    assert_eq!(codex["models"][0]["id"], "stub-gpt");
    assert_eq!(codex["models"][0]["efforts"], json!(["low", "high"]));
    // Its service tiers: the model picker's speeds (Fast is `priority`).
    assert_eq!(codex["models"][0]["speeds"], json!([{ "id": "priority", "name": "Fast", "description": "2x speed" }]));
    assert_eq!(codex["models"][0]["default_speed"], Value::Null);
    assert_eq!(codex["permission_modes"][1]["args"], json!(["--dangerously-bypass-approvals-and-sandbox"]));
    // The stub claude answers no model list: the built-in one, marked not live.
    let claude = entry("claude");
    assert_eq!(claude["installed"], true);
    assert_eq!(claude["models_live"], false);
    assert_eq!(claude["models"][0]["id"], "claude-opus-5-6");
    assert_eq!(claude["models"][1]["id"], "claude-sonnet-5-6");
    assert_eq!(claude["permission_modes"].as_array().unwrap().len(), 6);
    assert_eq!(entry("agy")["installed"], false);
    assert!(call(&state, "agent.catalog", json!({ "agents": ["nope"] })).is_err());
    assert!(call(&state, "agent.catalog", json!({ "agents": ["opencode"] })).is_err(), "no longer supported");

    // A dry run builds the line only. By default Codex runs directly in the interactive terminal
    // shell (no `--remote` / hosted app-server args), while TRAE stays on the hosted app-server.
    let dry = rpc(
        &state,
        "agent.launch",
        json!({ "agent": "codex", "dry_run": true, "model": "gpt-5.4", "effort": "high", "permission_mode": "bypass", "skip_update_check": true, "prompt": "hi", "prompt_delivery": "inline", "shell": "posix" }),
    );
    assert!(dry.get("app_server").is_none(), "{dry}");
    assert_eq!(
        dry["command_line"],
        "codex -c check_for_update_on_startup=false -m gpt-5.4 -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox -- 'hi '"
    );
    // A speed picked for a new Codex conversation: its tier on the command line (still terminal mode).
    let fast = rpc(&state, "agent.launch", json!({ "agent": "codex", "dry_run": true, "model": "stub-gpt", "speed": "priority", "shell": "posix" }));
    assert!(fast.get("app_server").is_none(), "{fast}");
    assert_eq!(fast["command_line"], "codex -m stub-gpt -c 'service_tier=\"priority\"'");
    // A resume line built for a restored Codex pane stays in terminal mode by default (no `--remote`
    // or `-C`), keeping skip_update_check, bypass and resume id.
    let resume = rpc(
        &state,
        "agent.launch",
        json!({ "agent": "codex", "dry_run": true, "resume_id": "thread-9", "permission_mode": "bypass", "skip_update_check": true, "cwd": "/tmp/my work", "shell": "posix" }),
    );
    assert!(resume.get("app_server").is_none(), "{resume}");
    assert_eq!(
        resume["command_line"],
        "codex -c check_for_update_on_startup=false resume --dangerously-bypass-approvals-and-sandbox thread-9"
    );
    // TRAE stays attached to its hosted app-server; other agents are never attached.
    let traex = rpc(&state, "agent.launch", json!({ "agent": "traex", "dry_run": true, "resume_id": "t-2", "cwd": "~/w", "shell": "posix" }));
    let traex_endpoint = traex["app_server"].as_str().expect("TRAE attached").to_string();
    assert!(traex_endpoint.starts_with("ws://127.0.0.1:"), "{traex}");
    assert_eq!(traex["argv"].as_array().unwrap()[1..5], [json!("--remote"), json!(traex_endpoint), json!("--remote-auth-token-env"), json!("FUGUE_APP_SERVER_TOKEN")]);
    let home_w = format!("{}/w", scratch.home.to_string_lossy());
    assert_eq!(traex["argv"][6], json!(home_w), "{traex}");
    let claude_dry = rpc(&state, "agent.launch", json!({ "agent": "claude", "dry_run": true, "resume_id": "c-1", "shell": "posix" }));
    assert!(claude_dry.get("app_server").is_none() && !claude_dry["command_line"].as_str().unwrap().contains("--remote"), "{claude_dry}");
    let ps = rpc(&state, "agent.launch", json!({ "agent": "claude", "dry_run": true, "prompt": "it's", "prompt_delivery": "inline", "shell": "powershell" }));
    assert_eq!(ps["command_line"], "claude -- 'it''s'");
    // "Grok Build" is Cursor's CLI, started as `cursor-agent` (or its `agent` link); a program
    // named `grok` is not an agent the server starts.
    let grok_build = rpc(&state, "agent.launch", json!({ "agent": "Grok Build", "dry_run": true, "shell": "posix" }));
    assert_eq!(grok_build["agent"], "cursor");
    assert!(matches!(grok_build["argv"][0].as_str(), Some("cursor-agent" | "agent")), "{grok_build}");
    assert!(call(&state, "agent.launch", json!({ "agent": "grok", "dry_run": true, "prompt": "x" })).is_err());
    assert!(call(&state, "agent.launch", json!({ "agent": "codex", "dry_run": true, "permission_mode": "plan" })).is_err());

    // Codex's config names another provider now: a model of the one before gives way to one this
    // one has. Not a name no provider listed, nor where another config or a conversation decides.
    let codex_home = scratch.home.join(".codex");
    std::fs::create_dir_all(&codex_home).unwrap();
    let line = |more: Value| {
        let mut params = json!({ "agent": "codex", "dry_run": true, "model": "stub-gpt", "shell": "posix" });
        params.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        let dry = rpc(&state, "agent.launch", params);
        (dry["command_line"].as_str().unwrap().to_string(), dry["model_replaced"].clone())
    };
    assert_eq!(line(json!({})), ("codex -m stub-gpt".into(), Value::Null));
    std::fs::write(codex_home.join("config.toml"), "model_provider = \"gate\"\n[model_providers.gate]\nname = \"Gate\"\n").unwrap();
    let replaced = json!({ "asked": "stub-gpt", "used": "gate-one" });
    assert_eq!(line(json!({})), ("codex -m gate-one".into(), replaced.clone()));
    assert_eq!(line(json!({ "effort": "high", "speed": "priority" })), ("codex -m gate-one -c 'model_reasoning_effort=\"medium\"'".into(), replaced.clone()));
    assert_eq!(line(json!({ "effort": "low", "fast_mode": true })), ("codex -m gate-one -c 'model_reasoning_effort=\"low\"'".into(), replaced));
    for (more, starts) in [
        (json!({ "model": "gate-two" }), "codex -m gate-two"),
        (json!({ "model": "my-own" }), "codex -m my-own"),
        (json!({ "agent_command": "codex-work" }), "codex-work -m stub-gpt"),
        (json!({ "resume_id": "thread-9" }), "codex resume -m stub-gpt"),
        (json!({ "env": { "CODEX_HOME": "/tmp/other" } }), "CODEX_HOME='/tmp/other' codex -m stub-gpt"),
    ] {
        let (command, replaced) = line(more);
        assert!(command.starts_with(starts) && replaced.is_null(), "{command} {replaced}");
    }
    std::fs::remove_file(codex_home.join("config.toml")).unwrap();
    assert_eq!(state.snapshot().sessions.len(), 0, "a dry run makes nothing");

    // A new session: the command is typed into its shell (no prompt marker from /bin/sh, so the
    // fallback types it), with the prompt read from a private file.
    let cwd = scratch.root.to_string_lossy().to_string();
    let sh = json!(["/bin/sh"]);
    let launched = rpc(
        &state,
        "agent.launch",
        json!({
            "agent": "claude", "cwd": cwd, "target": "new_session", "session_label": "agents", "label": "Claude · work",
            "model": "opus", "permission_mode": "plan", "prompt": "fix the 'bug'\nplease",
            "shell_command": sh, "first_prompt_fallback_ms": 300
        }),
    );
    let sid = launched["session_id"].as_str().unwrap().to_string();
    let first_block = launched["block_id"].as_str().unwrap().to_string();
    let line = launched["command_line"].as_str().unwrap();
    assert!(line.starts_with("claude --model opus --allow-dangerously-skip-permissions --permission-mode plan -- \"$(/bin/cat '"), "{line}");
    let prompt_file = line.split('\'').nth(1).unwrap();
    assert!(prompt_file.starts_with(&scratch.root.join("state/launch-prompts").to_string_lossy().to_string()));
    assert_eq!(std::fs::metadata(prompt_file).unwrap().permissions().mode() & 0o777, 0o600);
    let text = wait_for_screen(&state, &first_block, "please]");
    assert!(text.contains("FAKE-CLAUDE[--model]") && text.contains("FAKE-CLAUDE[plan]"), "{text}");
    assert!(text.contains("FAKE-CLAUDE[plan]\nFAKE-CLAUDE[--]\nFAKE-CLAUDE[fix the 'bug'"), "{text}");
    let session = rpc(&state, "session.view", json!({ "session_id": sid }));
    assert_eq!(session["label"], "agents");
    assert_eq!(session["windows"][0]["label"], "Claude · work");
    // Interrupted before its answer, it is known as the prompt Claude Code puts back.
    let bridge = state.feishu().web_terminal().bridge();
    assert_eq!(bridge.last_prompt(&first_block).unwrap().recent().last().unwrap(), "fix the 'bug'\nplease");

    // Cursor gets its first prompt after `--`: one argument, whatever it holds, never an option
    // or one of its commands (Fugue Agents' new Cursor conversations).
    let cursor = rpc(
        &state,
        "agent.launch",
        json!({
            "agent": "cursor", "cwd": cwd, "target": { "kind": "new_window", "session_id": sid },
            "permission_mode": "bypass", "prompt": "--help 'me'\n@src/a.rs 你好",
            "shell_command": sh, "first_prompt_fallback_ms": 300
        }),
    );
    assert!(cursor["command_line"].as_str().unwrap().starts_with("cursor-agent --yolo -- \"$(/bin/cat '"), "{cursor}");
    let text = wait_for_screen(&state, cursor["block_id"].as_str().unwrap(), "你好]");
    assert!(text.contains("FAKE-CURSOR[--yolo]\nFAKE-CURSOR[--]\nFAKE-CURSOR[--help 'me'"), "{text}");
    assert!(text.contains("@src/a.rs 你好]"), "{text}");
    let word = rpc(
        &state,
        "agent.launch",
        json!({
            "agent": "cursor", "cwd": cwd, "target": { "kind": "new_window", "session_id": sid },
            "prompt": " status ", "shell_command": sh, "first_prompt_fallback_ms": 300
        }),
    );
    let text = wait_for_screen(&state, word["block_id"].as_str().unwrap(), "FAKE-CURSOR[status ]");
    assert!(text.contains("FAKE-CURSOR[--]\nFAKE-CURSOR[status ]"), "{text}");
    // Claude Code the same (Fugue Agents' new Claude conversations): `claude -- update` would
    // update it, `claude -p` would print and exit.
    for (prompt, arrives) in [(" update ", "FAKE-CLAUDE[update ]"), ("-p hi", "FAKE-CLAUDE[-p hi]")] {
        let claude = rpc(
            &state,
            "agent.launch",
            json!({
                "agent": "claude", "cwd": cwd, "target": { "kind": "new_window", "session_id": sid },
                "prompt": prompt, "shell_command": sh, "first_prompt_fallback_ms": 300
            }),
        );
        let text = wait_for_screen(&state, claude["block_id"].as_str().unwrap(), arrives);
        assert!(text.contains(&format!("FAKE-CLAUDE[--]\n{arrives}")), "{text}");
    }

    // Codex and Antigravity too (Fugue Agents' new conversations of every agent):
    // each stub prints the arguments it got, the prompt always one argument and only the prompt.
    let bin = scratch.root.join("home/.local/bin");
    stub(&bin, "agy", r#"printf 'FAKE-AGY[%s]\n' "$@""#);
    for (agent, prompt, arrives) in [
        ("codex", " exec ", "FAKE-CODEX[--]\nFAKE-CODEX[exec ]"),
        ("codex", "-p 'q'\n看看", "FAKE-CODEX[--]\nFAKE-CODEX[-p 'q'\n看看]"),
        ("agy", "-p login", "FAKE-AGY[-i]\nFAKE-AGY[-p login]"),
    ] {
        let launched = rpc(
            &state,
            "agent.launch",
            json!({
                "agent": agent, "cwd": cwd, "target": { "kind": "new_window", "session_id": sid },
                "prompt": prompt, "shell_command": sh, "first_prompt_fallback_ms": 300
            }),
        );
        let last = arrives.rsplit('\n').next().unwrap();
        let text = wait_for_screen(&state, launched["block_id"].as_str().unwrap(), last);
        assert!(text.contains(arrives), "{agent} {prompt:?}: {text}");
    }

    // A new tab in that session, resuming a Codex conversation in terminal mode by default.
    let tab = rpc(
        &state,
        "agent.launch",
        json!({
            "agent": "codex", "cwd": cwd, "target": { "kind": "new_window", "session_id": sid }, "label": "Codex",
            "resume_id": "thread-1", "resume_args": ["-m", "gpt-5.4"], "skip_permissions": true,
            "skip_update_check": true,
            "shell_command": sh, "first_prompt_fallback_ms": 300
        }),
    );
    assert_eq!(tab["session_id"], sid);
    assert!(tab.get("app_server").is_none(), "{tab}");
    assert_eq!(
        tab["command_line"],
        "codex -c check_for_update_on_startup=false resume -m gpt-5.4 --dangerously-bypass-approvals-and-sandbox thread-1"
    );
    let text = wait_for_screen(&state, tab["block_id"].as_str().unwrap(), "FAKE-CODEX[thread-1]");
    assert!(text.contains("FAKE-CODEX[resume]") && !text.contains("FAKE-CODEX[--remote]"), "{text}");

    // A split beside the first terminal.
    let split = rpc(
        &state,
        "agent.launch",
        json!({
            "agent": "codex", "target": { "kind": "split", "block_id": first_block, "direction": "down" },
            "label": "reviewer", "skip_update_check": true, "shell_command": sh, "first_prompt_fallback_ms": 300
        }),
    );
    assert_eq!(split["window_id"], launched["window_id"]);
    let text = wait_for_screen(&state, split["block_id"].as_str().unwrap(), "FAKE-CODEX[check_for_update_on_startup=false]");
    assert!(text.contains("FAKE-CODEX[check_for_update_on_startup=false]"), "{text}");
    let view = rpc(&state, "session.view", json!({ "session_id": sid }));
    let blocks = view["windows"][0]["blocks"].as_array().unwrap();
    assert_eq!(blocks.len(), 2);
    assert!(blocks.iter().any(|b| b["label"] == "reviewer"));

    // Bad targets fail before anything is made.
    let before = state.snapshot().sessions.len();
    assert!(call(&state, "agent.launch", json!({ "agent": "codex", "target": "new_window" })).is_err());
    assert!(call(&state, "agent.launch", json!({ "agent": "codex", "target": { "kind": "split", "block_id": "block:nope" }, "shell_command": sh })).is_err());
    assert_eq!(state.snapshot().sessions.len(), before);

    // Integrations: in the temp home only, with the Terminal's CLI and with the server's own.
    std::fs::create_dir_all(scratch.home.join(".claude")).unwrap();
    let root = scratch.home.to_string_lossy().to_string();
    let status = rpc(&state, "agent.integrations.status", json!({ "root": root, "cli": "/Applications/Fugue.app/Contents/Resources/bin/fugue" }));
    assert_eq!(status["scope"], "user");
    let claude_status = status["harnesses"].as_array().unwrap().iter().find(|h| h["id"] == "claude").unwrap().clone();
    assert_eq!(claude_status["detected"], true);
    assert_eq!(claude_status["items"][0]["state"], "missing");
    assert_eq!(status["turn_hooks"].as_array().unwrap().len(), 4);
    let installed = rpc(
        &state,
        "agent.integrations.install",
        json!({ "root": root, "cli": "/Applications/Fugue.app/Contents/Resources/bin/fugue", "agents": ["claude"], "session_naming": true }),
    );
    assert_eq!(installed["action"], "install");
    let claude_after = installed["status"]["harnesses"].as_array().unwrap().iter().find(|h| h["id"] == "claude").unwrap().clone();
    assert_eq!(claude_after["items"][0]["state"], "current");
    assert_eq!(claude_after["items"][1]["state"], "current");
    assert_eq!(claude_after["session_naming"], true);
    // Read with the server's own CLI, the Terminal's install is out of date (another command).
    let other = rpc(&state, "agent.integrations.status", json!({ "root": root }));
    let claude_other = other["harnesses"].as_array().unwrap().iter().find(|h| h["id"] == "claude").unwrap().clone();
    assert_eq!(claude_other["items"][1]["state"], "outdated");
    let hooks = rpc(&state, "agent.integrations.install", json!({ "root": root, "component": "turn_hooks", "agents": ["claude"] }));
    assert!(hooks["lines"][0].as_str().unwrap().starts_with("Claude Code: Stop hook installed"));
    let removed = rpc(&state, "agent.integrations.uninstall", json!({ "root": root, "cli": "/Applications/Fugue.app/Contents/Resources/bin/fugue" }));
    assert_eq!(removed["action"], "remove");
    assert!(!scratch.home.join(".claude/skills/fugue").exists());
    assert!(call(&state, "agent.integrations.install", json!({ "root": "relative/dir" })).is_err());
    assert!(call(&state, "agent.integrations.uninstall", json!({ "root": root, "force": true })).is_err());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&scratch.root);
}

/// With hosting off (or a server without it) a dry run's line is the plain command, as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn dry_runs_stay_unattached_when_hosting_is_off() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-dryoff-{short}"));
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let dry = rpc(&state, "agent.launch", json!({ "agent": "codex", "dry_run": true, "resume_id": "thread-9", "cwd": "/tmp/w", "shell": "posix" }));
    assert!(dry.get("app_server").is_none(), "{dry}");
    assert_eq!(dry["argv"][1], "resume", "{dry}");
    assert!(!dry["command_line"].as_str().unwrap().contains("--remote"), "{dry}");
    let traex = rpc(&state, "agent.launch", json!({ "agent": "traex", "dry_run": true, "resume_id": "thread-9", "cwd": "/tmp/w", "shell": "posix" }));
    assert!(traex.get("app_server").is_none(), "{traex}");
    assert!(!traex["command_line"].as_str().unwrap().contains("--remote"), "{traex}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// Turning `codex_hosted_app_server` on attaches Codex launches and resumes to the hosted
/// app-server (`--remote`); turning it back off returns Codex to direct terminal mode without
/// affecting TRAE.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn codex_hosted_switch_toggles_remote_attachment() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-codexsw-{short}"));
    let state = ServerState::new(root.join("state"), None);

    // Default: Codex unattached, TRAE attached.
    let codex_default = rpc(
        &state,
        "agent.launch",
        json!({ "agent": "codex", "dry_run": true, "model": "gpt-5.4", "effort": "high", "skip_update_check": true, "permission_mode": "bypass", "prompt": "hi", "prompt_delivery": "inline", "shell": "posix" }),
    );
    assert!(codex_default.get("app_server").is_none(), "{codex_default}");
    assert!(!codex_default["command_line"].as_str().unwrap().contains("--remote"), "{codex_default}");
    let traex_default = rpc(&state, "agent.launch", json!({ "agent": "traex", "dry_run": true, "resume_id": "t-1", "shell": "posix" }));
    let traex_endpoint = traex_default["app_server"].as_str().expect("TRAE hosted by default").to_string();

    // Enable Codex hosted mode.
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    let codex_hosted = rpc(
        &state,
        "agent.launch",
        json!({ "agent": "codex", "dry_run": true, "resume_id": "thread-9", "permission_mode": "bypass", "skip_update_check": true, "cwd": "/tmp/my work", "shell": "posix" }),
    );
    let codex_endpoint = codex_hosted["app_server"].as_str().expect("Codex hosted when opted in").to_string();
    assert_ne!(codex_endpoint, traex_endpoint);
    assert_eq!(
        codex_hosted["command_line"],
        format!("codex --remote {codex_endpoint} --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -C '/tmp/my work' -c check_for_update_on_startup=false resume --dangerously-bypass-approvals-and-sandbox thread-9")
    );

    // A command of the user's own runs its own account or gateway: never on the hosted
    // app-server, which runs the agent's usual CLI.
    for (agent, line) in [
        ("codex", "codex-work --profile team -m team-model -- 'fix it'"),
        ("traex", "codex-work --profile team -m team-model -- 'fix it'"),
    ] {
        let own = rpc(
            &state,
            "agent.launch",
            json!({ "agent": agent, "agent_command": "codex-work --profile team", "dry_run": true, "model": "team-model", "prompt": "fix it", "prompt_delivery": "inline", "shell": "posix" }),
        );
        assert!(own.get("app_server").is_none(), "{own}");
        assert_eq!(own["command_line"], line);
    }
    let refused = call(&state, "agent.launch", json!({ "agent": "codex", "agent_command": "codex-work; true", "dry_run": true }));
    assert!(refused.is_err(), "{refused:?}");

    // Disable Codex hosted mode again: returns to terminal mode while TRAE stays hosted.
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": false }));
    let codex_back = rpc(
        &state,
        "agent.launch",
        json!({ "agent": "codex", "dry_run": true, "resume_id": "thread-9", "permission_mode": "bypass", "skip_update_check": true, "cwd": "/tmp/my work", "shell": "posix" }),
    );
    assert!(codex_back.get("app_server").is_none(), "{codex_back}");
    assert_eq!(
        codex_back["command_line"],
        "codex -c check_for_update_on_startup=false resume --dangerously-bypass-approvals-and-sandbox thread-9"
    );
    // The terminal of a Codex ended, and Codex's own background process (this test's, here) still
    // has its conversation open: the line joins that process, which any `-c` would prevent, and
    // stays off a hosted app-server, which would find the conversation locked as well.
    let thread = "01a25e98-f090-7c9c-bb16-d264e1234567";
    let codex_home = root.join("codex-home");
    std::fs::create_dir_all(codex_home.join("app-server-daemon")).unwrap();
    std::fs::create_dir_all(codex_home.join("thread-writer-locks")).unwrap();
    std::fs::write(codex_home.join("app-server-daemon/daemon.pid"), format!("{{\"pid\": {}}}", std::process::id())).unwrap();
    let restored = json!({
        "agent": "codex", "dry_run": true, "resume_id": thread, "permission_mode": "bypass", "skip_update_check": true,
        "resume_args": ["-c", "check_for_update_on_startup=false", "--yolo"], "shell": "posix",
        "env": { "CODEX_HOME": codex_home.to_string_lossy() }
    });
    let line = |state: &Arc<ServerState>| {
        let built = rpc(state, "agent.launch", restored.clone());
        (built["command_line"].as_str().unwrap().split_once(" codex ").unwrap().1.to_string(), built["app_server"].clone())
    };
    assert!(line(&state).0.starts_with("-c check_for_update_on_startup=false resume "), "{:?}", line(&state));
    let lock = std::fs::File::create(codex_home.join(format!("thread-writer-locks/{thread}.lock"))).unwrap();
    assert_eq!(line(&state), (format!("resume --yolo {thread}"), Value::Null));
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true }));
    assert_eq!(line(&state), (format!("resume --yolo {thread}"), Value::Null));
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": false }));
    drop(lock);
    assert!(line(&state).0.starts_with("-c check_for_update_on_startup=false resume "), "{:?}", line(&state));

    let traex_after = rpc(&state, "agent.launch", json!({ "agent": "traex", "dry_run": true, "resume_id": "t-1", "shell": "posix" }));
    assert!(traex_after["app_server"].as_str().is_some(), "{traex_after}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn the_cli_answers_hooks_without_a_server() {
    let exe = env!("CARGO_BIN_EXE_fugue-server");
    let run = |args: &[&str]| {
        let out = std::process::Command::new(exe)
            .args(args)
            .env_remove("FUGUE_SERVER_SOCKET")
            .env_remove("FUGUE_PANE")
            .env_remove("FUGUE_BLOCK")
            .stdin(std::process::Stdio::null())
            .output()
            .unwrap();
        (out.status.code(), String::from_utf8_lossy(&out.stdout).into_owned())
    };
    let (code, out) = run(&["ctl", "__internal", "session-start", "--agent", "cursor", "--feature-session-naming=false", "#", "fugue-managed-session-start-v1"]);
    assert_eq!((code, out.trim()), (Some(0), "{}"));
    let (code, out) = run(&["ctl", "__internal", "session-start", "--agent", "claude", "--feature-session-naming=true"]);
    assert_eq!((code, out.trim()), (Some(0), ""));
    let (code, out) = run(&["ctl", "__internal", "agent-hook", "--agent", "agy", "--event", "Stop"]);
    assert_eq!((code, out.trim()), (Some(0), "{\"decision\":\"stop\"}"));
    let (code, out) = run(&["ctl", "__internal", "skill", "--feature-session-naming=false"]);
    assert_eq!(code, Some(0));
    assert!(out.contains("Usage: fugue COMMAND"), "{out}");
}

/// `agent.resume_by_hand`: the answer for a block whose program is no Claude Code is no, and the
/// feature says the server can be asked; an unknown block is refused.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resume_by_hand_answers_for_a_block() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-byhand-{short}"));
    let state = ServerState::new(root.join("state"), None);
    let info = rpc(&state, "server.info", json!({}));
    assert!(info["features"].as_array().unwrap().iter().any(|f| f == "agent_resume_by_hand.v1"), "{info}");
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": ["/bin/cat"] }));
    let block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let answer = rpc(&state, "agent.resume_by_hand", json!({ "block_id": block }));
    assert_eq!(answer["by_hand"], json!(false), "{answer}");
    assert!(call(&state, "agent.resume_by_hand", json!({ "block_id": "block:missing" })).is_err());
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
