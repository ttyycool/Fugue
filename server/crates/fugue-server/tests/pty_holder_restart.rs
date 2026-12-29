//! Restarting holders under the server's control (`pty_holders.restart.v1`,
//! `state/holder_restart.rs`): a handover keeps the program and everything about the terminal; a
//! respawn starts the terminal again in the same block and reopens its agent conversation; an old
//! holder can only be respawned; the bulk call can stick to outdated holders.
//!
//! Agents here are stand-ins: a link named `claude` to perl (sleeping, input raw) for the running
//! agent, and a script `claude` on the respawned shell's PATH that records how it was started.
//! No real agent CLI can run: the respawned shell's PATH holds only the scratch directory and the
//! system's.
#![cfg(unix)]

mod holder_support;
mod stub_agent;

use fugue_server::state::{HolderConfig, RestartMode};
use holder_support::*;
use serde_json::json;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

const SESSION: &str = "3f2a9c1e-7b4d-4e8a-9f10-2c3d4e5f6a7b";

fn screen(state: &Arc<fugue_server::ServerState>, block: &str) -> String {
    state.get_block(block).unwrap().format_plain(true, true).unwrap()
}

fn wait_prompt(state: &Arc<fugue_server::ServerState>, block: &str) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !screen(state, block).trim_end().ends_with('$') {
        assert!(Instant::now() < deadline, "no prompt: {:?}", screen(state, block));
        std::thread::sleep(Duration::from_millis(30));
    }
}

fn i32_of(v: &serde_json::Value) -> i32 {
    v.as_i64().unwrap() as i32
}

/// The running stand-in agent: `<dir>/agent/claude` (a link to perl, so argv[0] names Claude)
/// sleeping with its input raw, started on conversation [`SESSION`].
fn running_agent(dir: &Path) -> Vec<String> {
    let agent = dir.join("agent");
    std::fs::create_dir_all(&agent).unwrap();
    let link = agent.join("claude");
    if !link.exists() {
        std::os::unix::fs::symlink("/usr/bin/perl", &link).unwrap();
    }
    vec![
        "/bin/sh".into(),
        "-c".into(),
        "stty -icanon -echo; exec \"$0\" \"$@\"".into(),
        link.to_string_lossy().into_owned(),
        "-e".into(),
        "sleep 600".into(),
        "--".into(),
        "--resume".into(),
        SESSION.into(),
    ]
}

/// `<dir>/bin/claude`: what the respawned shell finds for `claude`. It writes its arguments to
/// `<dir>/resumed-args`, then becomes the sleeping stand-in again.
fn resumable_agent_on_path(dir: &Path) {
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let script = bin.join("claude");
    std::fs::write(
        &script,
        format!(
            "#!/bin/sh\necho \"$@\" > {}\nstty -icanon -echo\nexec {} -e 'sleep 600' -- \"$@\"\n",
            dir.join("resumed-args").display(),
            dir.join("agent/claude").display()
        ),
    )
    .unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// A server whose respawned terminals run `/bin/sh` with only the scratch `bin` and the system's
/// directories on PATH.
fn server(dir: &Path, cap_version: Option<u32>) -> Arc<fugue_server::ServerState> {
    let state = server_with_holders(dir);
    state.enable_pty_holders(config(dir, cap_version));
    state
}

fn config(dir: &Path, cap_version: Option<u32>) -> HolderConfig {
    let mut config = HolderConfig::new(server_exe());
    config.cap_version = cap_version;
    config.respawn_command = Some(vec![
        "/usr/bin/env".into(),
        format!("PATH={}:/usr/bin:/bin", dir.join("bin").display()),
        "/bin/sh".into(),
    ]);
    config
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_handover_keeps_the_program_and_everything_about_the_terminal() {
    let scratch = Scratch::new("hov");
    let dir = scratch.dir.clone();
    let state = server(&dir, None);
    let block = new_session(&state, &dir, &["/bin/sh"]);
    type_text(&state, &block, "echo before-''handover\n");
    wait_screen(&state, &block, "before-handover", Duration::from_secs(10));
    let child = i32_of(&block_json(&state, &block)["pid"]);
    let old = holder_of(&state, &block).unwrap();
    assert_eq!(old["protocol"], json!(2));
    let old_holder = i32_of(&old["holder_pid"]);

    let done = rpc(&state, "block.restart_holder", json!({ "block_id": block, "mode": "handover" }));
    assert_eq!(done["done"], json!("handover"), "{done}");
    assert_eq!(i32_of(&done["child_pid"]), child);
    let new_holder = i32_of(&done["holder_pid"]);
    assert_ne!(new_holder, old_holder);
    assert!(wait_gone(old_holder, Duration::from_secs(5)), "the old holder exits");
    std::thread::sleep(Duration::from_millis(200));
    assert!(alive(child), "the program survives its holder's restart");
    assert_eq!(i32_of(&block_json(&state, &block)["pid"]), child);
    let now = holder_of(&state, &block).unwrap();
    assert_eq!(now["adopted"], json!(true), "{now}");
    assert_eq!(scratch.holder_pids(), vec![new_holder]);

    // The same terminal: its screen, then input, output, resize, the foreground group and the
    // terminal's mode, and the exit (whose code a successor cannot know).
    assert!(screen(&state, &block).contains("before-handover"));
    type_text(&state, &block, "echo after-''handover\n");
    wait_screen(&state, &block, "after-handover", Duration::from_secs(10));
    wait_prompt(&state, &block);
    state.get_block(&block).unwrap().resize(91, 26, 9, 20).unwrap();
    type_text(&state, &block, "stty size\n");
    wait_screen(&state, &block, "26 91", Duration::from_secs(10));
    let claude = stand_in_claude(&dir, 600);
    type_text(&state, &block, &format!("{} -c '{}' {} 600\n", claude[0], claude[2], claude[3]));
    wait_block(&state, &block, "the stand-in agent", Duration::from_secs(10), |b| b["agent"] == json!("claude"));
    type_text(&state, &block, "\x03");
    wait_block(&state, &block, "the agent to end", Duration::from_secs(10), |b| b["agent"].is_null());
    type_text(&state, &block, "exit 4\n");
    let b = wait_block(&state, &block, "the exit", Duration::from_secs(10), |b| !b["exited"].is_null());
    assert_eq!(b["exited"], json!(-1), "not the parent: the code is unknown");
    assert!(wait_gone(child, Duration::from_secs(3)));
    scratch.assert_no_holders(Duration::from_secs(5));
    state.shutdown_all();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_respawn_keeps_the_block_and_resumes_its_agent_conversation() {
    let scratch = Scratch::new("rsp");
    let dir = scratch.dir.clone();
    resumable_agent_on_path(&dir);
    let state = server(&dir, None);
    let agent = running_agent(&dir);
    let block = new_session(&state, &dir, &agent.iter().map(String::as_str).collect::<Vec<_>>());
    rpc(&state, "block.rename", json!({ "block_id": block, "label": "kept label" }));
    wait_block(&state, &block, "the stand-in agent", Duration::from_secs(10), |b| b["agent"] == json!("claude"));
    let before = block_json(&state, &block);
    let old_pid = i32_of(&before["pid"]);
    let old_holder = i32_of(&holder_of(&state, &block).unwrap()["holder_pid"]);
    let mut events = state.subscribe_events();

    let done = rpc(&state, "block.restart_holder", json!({ "block_id": block, "mode": "respawn" }));
    assert_eq!(done["done"], json!("respawn"), "{done}");
    // The old program's end is not the block's: clients hear the restart, never an exit.
    let mut names = Vec::new();
    while let Ok(ev) = events.try_recv() {
        if ev.block_id.as_deref() == Some(block.as_str()) {
            names.push(ev.event.clone());
        }
    }
    assert!(names.iter().any(|n| n == "block.holder_restarted"), "{names:?}");
    assert!(!names.iter().any(|n| n == "terminal.child_exited"), "the replaced program's exit reached clients: {names:?}");
    assert!(block_json(&state, &block)["exited"].is_null());
    assert_eq!(done["resumed"]["agent"], json!("claude"), "{done}");
    assert_eq!(done["resumed"]["session_id"], json!(SESSION));
    assert_eq!(done["resumed"]["command_line"], json!(format!("claude --resume {SESSION}")));
    assert!(wait_gone(old_pid, Duration::from_secs(3)), "the old program ended");
    assert!(wait_gone(old_holder, Duration::from_secs(3)), "and its holder");

    // Same block, window, session and label; a new program in a new holder.
    let after = block_json(&state, &block);
    for key in ["block_id", "window_id", "session_id", "label"] {
        assert_eq!(after[key], before[key], "{key}");
    }
    assert_ne!(i32_of(&after["pid"]), old_pid);
    // The resume command was typed at the new shell's prompt and started the stand-in on the
    // same conversation, which is the block's agent again.
    let deadline = Instant::now() + Duration::from_secs(10);
    let args = loop {
        if let Ok(text) = std::fs::read_to_string(dir.join("resumed-args")) {
            break text;
        }
        assert!(Instant::now() < deadline + Duration::from_secs(5), "the resume command did not run: {:?}", screen(&state, &block));
        std::thread::sleep(Duration::from_millis(50));
    };
    assert_eq!(args.trim(), format!("--resume {SESSION}"));
    wait_block(&state, &block, "the resumed agent", Duration::from_secs(10), |b| b["agent"] == json!("claude"));
    assert_eq!(scratch.holder_pids().len(), 1);
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// A Codex that kept its account and conversations in a folder of its own (`CODEX_HOME`, set for it
/// alone) is not reopened with the usual one: its terminal only shows how to. One in the usual
/// folder is, whether the variable names that folder or is not set.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_respawn_never_reopens_a_codex_on_another_account() {
    let scratch = Scratch::new("acc");
    let dir = scratch.dir.clone();
    let (bin, started) = (dir.join("bin"), dir.join("codex-args"));
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(bin.join("codex"), format!("#!/bin/sh\necho \"$@\" >> {}\n", started.display())).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(bin.join("codex"), std::fs::Permissions::from_mode(0o755)).unwrap();
    let home = dir.join("home");
    std::fs::create_dir_all(&home).unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("SHELL", "/bin/sh");
    std::env::remove_var("CODEX_HOME");
    let codex = stub_agent::link(&dir.join("agent"), "codex");
    let state = server(&dir, None);
    let (own, usual) = (dir.join("own"), home.join(".codex"));
    for (thread, folder, by_hand) in [
        ("01a2b3c4-0000-4000-8000-000000000001", Some(own.as_path()), true),
        ("01a2b3c4-0000-4000-8000-000000000002", None, false),
        ("01a2b3c4-0000-4000-8000-000000000003", Some(usual.as_path()), false),
    ] {
        let block = new_session(&state, &dir, &["/bin/sh"]);
        wait_prompt(&state, &block);
        let vars: Vec<(&str, &Path)> = folder.map(|f| ("CODEX_HOME", f)).into_iter().collect();
        type_text(&state, &block, &format!("{}\n", stub_agent::line(&codex, thread, &vars)));
        wait_block(&state, &block, "Codex", Duration::from_secs(10), |b| b["agent"] == json!("codex"));
        wait_screen(&state, &block, "STUB READY", Duration::from_secs(10));
        // The login shell's own variables are read in the background.
        std::thread::sleep(Duration::from_millis(1500));
        let answer = rpc(&state, "agent.resume_by_hand", json!({ "block_id": block }));
        let done = rpc(&state, "block.restart_holder", json!({ "block_id": block, "mode": "respawn" }));
        assert_eq!(done["resumed"]["session_id"], json!(thread), "{done}");
        let deadline = Instant::now() + Duration::from_secs(if by_hand { 7 } else { 10 });
        let ran = || std::fs::read_to_string(&started).unwrap_or_default().contains(thread);
        while Instant::now() < deadline && !ran() {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(ran(), !by_hand, "{folder:?}: Codex started: {:?}", std::fs::read_to_string(&started));
        assert_eq!((&done["resumed"]["manual"], &answer["by_hand"]), (&json!(by_hand), &json!(by_hand)), "{folder:?}: {done}");
        if by_hand {
            wait_screen(&state, &block, &format!("resume {thread}"), Duration::from_secs(5));
        }
    }
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_holder_too_old_to_hand_over_is_respawned_and_the_bulk_call_can_keep_to_outdated_ones() {
    let scratch = Scratch::new("old2");
    let dir = scratch.dir.clone();
    // A holder speaking protocol 1 (before handovers), then a current one.
    let state = server(&dir, Some(1));
    let old_block = new_session(&state, &dir, &["/bin/cat"]);
    state.enable_pty_holders(config(&dir, None));
    let new_block = new_session(&state, &dir, &["/bin/cat"]);
    let old = holder_of(&state, &old_block).unwrap();
    let new = holder_of(&state, &new_block).unwrap();
    assert_eq!((old["protocol"].clone(), old["outdated"].clone()), (json!(1), json!(true)), "{old}");
    assert_eq!((new["protocol"].clone(), new["outdated"].clone()), (json!(2), json!(false)), "{new}");

    // It cannot hand over…
    let refused = fugue_server::rpc::handle_rpc(
        &state,
        fugue_protocol::RpcRequest { id: "h".into(), method: "block.restart_holder".into(), params: json!({ "block_id": old_block, "mode": "handover" }) },
    );
    assert!(!refused.ok && refused.error.as_ref().is_some_and(|e| e.contains("too old")), "{:?}", refused.error);
    // …so the bulk call (auto) respawns it, and leaves the current one alone.
    let new_child = i32_of(&new["child_pid"]);
    let new_holder = i32_of(&new["holder_pid"]);
    let results = rpc(&state, "server.restart_holders", json!({ "mode": "auto", "only_outdated": true }));
    let results = results["results"].as_array().unwrap().clone();
    let of = |b: &str| results.iter().find(|r| r["block_id"] == json!(b)).cloned().unwrap_or_else(|| panic!("{b} not in {results:?}"));
    assert_eq!(of(&old_block)["done"], json!("respawn"), "{results:?}");
    assert!(of(&new_block)["skipped"].is_string(), "{results:?}");
    assert_eq!(holder_of(&state, &old_block).unwrap()["protocol"], json!(2), "a current holder now");
    let new_now = holder_of(&state, &new_block).unwrap();
    assert_eq!((i32_of(&new_now["child_pid"]), i32_of(&new_now["holder_pid"])), (new_child, new_holder), "untouched");
    let _ = RestartMode::Auto;
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// `outdated` follows the holder code: a holder of other code (its fingerprint differs) is
/// outdated, one of the same code is not, whatever the binaries' revisions.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_holder_is_outdated_when_its_code_differs() {
    let scratch = Scratch::new("fp");
    let dir = scratch.dir.clone();
    let state = server(&dir, None);
    let same = new_session(&state, &dir, &["/bin/cat"]);
    let mut other = config(&dir, None);
    other.fingerprint_override = Some("0123456789abcdef".into());
    state.enable_pty_holders(other);
    let changed = new_session(&state, &dir, &["/bin/cat"]);
    let mut identical = config(&dir, None);
    identical.fingerprint_override = Some(fugue_pty::holder::FINGERPRINT.into());
    state.enable_pty_holders(identical);
    let explicit_same = new_session(&state, &dir, &["/bin/cat"]);

    let info = rpc(&state, "server.info", json!({}));
    assert_eq!(info["pty_holders"]["fingerprint"], json!(fugue_pty::holder::FINGERPRINT));
    let of = |b: &str| holder_of(&state, b).unwrap();
    assert_eq!((of(&same)["fingerprint"].clone(), of(&same)["outdated"].clone()), (json!(fugue_pty::holder::FINGERPRINT), json!(false)));
    assert_eq!((of(&changed)["fingerprint"].clone(), of(&changed)["outdated"].clone()), (json!("0123456789abcdef"), json!(true)));
    assert_eq!(of(&explicit_same)["outdated"], json!(false));
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// An update moves the running app aside and deletes it (Sparkle). The holders it left behind
/// have the same code, but macOS no longer finds the app they answer for and refuses their
/// programs every permission: they are outdated, new terminals start in a holder of the app in
/// place, and the unattended handover moves the running programs there.
#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn holders_of_an_app_an_update_moved_aside_are_outdated_and_new_terminals_do_not_join_them() {
    let scratch = Scratch::new("app");
    let dir = scratch.dir.clone();
    let (app, aside) = (dir.join("app"), dir.join("aside"));
    let install = || {
        std::fs::create_dir_all(&app).unwrap();
        std::fs::copy(server_exe(), app.join("fugue-server")).unwrap();
    };
    install();
    let state = fugue_server::ServerState::new(dir.clone(), None);
    state.enable_pty_holders(HolderConfig::new(app.join("fugue-server")));
    let before = new_session(&state, &dir, &["/bin/cat"]);
    let of = |b: &str| holder_of(&state, b).unwrap();
    let (old, child) = (i32_of(&of(&before)["holder_pid"]), i32_of(&of(&before)["child_pid"]));
    assert_eq!(of(&before)["outdated"], json!(false));

    // Aside, not deleted yet; the next app not in place: nothing to hand over to.
    std::fs::rename(&app, &aside).unwrap();
    assert_eq!(of(&before)["outdated"], json!(false));
    install();
    assert_eq!(of(&before)["outdated"], json!(true));
    std::fs::remove_dir_all(&aside).unwrap();
    assert_eq!(of(&before)["outdated"], json!(true));

    let after = new_session(&state, &dir, &["/bin/cat"]);
    let new = i32_of(&of(&after)["holder_pid"]);
    assert_ne!(new, old, "a new terminal does not join the holder left behind");
    assert_eq!(of(&after)["outdated"], json!(false));

    let results = rpc(&state, "server.restart_holders", json!({ "mode": "handover", "only_outdated": true }));
    let rows = results["results"].as_array().unwrap().clone();
    let row = |b: &str| rows.iter().find(|r| r["block_id"] == json!(b)).cloned().unwrap();
    assert_eq!(row(&before)["done"], json!("handover"), "{results}");
    assert!(row(&after)["skipped"].is_string(), "{results}");
    let now = of(&before);
    assert_eq!((i32_of(&now["holder_pid"]), i32_of(&now["child_pid"])), (new, child), "same program, the new host");
    assert_eq!(now["outdated"], json!(false));
    assert!(wait_gone(old, Duration::from_secs(5)), "the host left behind exits with its last terminal");
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// What an updater can run unattended after every update: `server.restart_holders {mode:
/// "handover", only_outdated: true}` hands over only outdated holders that can hand over, and
/// says per block why it left the others alone; it never respawns.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unattended_handover_of_outdated_holders_never_respawns() {
    let scratch = Scratch::new("una");
    let dir = scratch.dir.clone();
    // Outdated and too old to hand over (protocol 1).
    let state = server(&dir, Some(1));
    let old_protocol = new_session(&state, &dir, &["/bin/cat"]);
    // Outdated by its code, able to hand over.
    let mut other = config(&dir, None);
    other.fingerprint_override = Some("0123456789abcdef".into());
    state.enable_pty_holders(other);
    let old_code = new_session(&state, &dir, &["/bin/cat"]);
    // Up to date.
    state.enable_pty_holders(config(&dir, None));
    let current = new_session(&state, &dir, &["/bin/cat"]);
    let pids = |b: &str| {
        let h = holder_of(&state, b).unwrap();
        (i32_of(&h["holder_pid"]), i32_of(&h["child_pid"]))
    };
    let before: Vec<(i32, i32)> = [&old_protocol, &old_code, &current].iter().map(|b| pids(b)).collect();

    let results = rpc(&state, "server.restart_holders", json!({ "mode": "handover", "only_outdated": true }));
    let results = results["results"].as_array().unwrap().clone();
    let of = |b: &str| results.iter().find(|r| r["block_id"] == json!(b)).cloned().unwrap_or_else(|| panic!("{b} not in {results:?}"));
    let r = of(&old_protocol);
    assert!(r["skipped"].as_str().is_some_and(|s| s.contains("too old")), "{r}");
    assert_eq!(of(&old_code)["done"], json!("handover"), "{results:?}");
    assert!(of(&current)["skipped"].as_str().is_some_and(|s| s.contains("up to date")), "{results:?}");
    // Nobody's program changed; only the outdated, capable holder is a new one.
    assert_eq!(pids(&old_protocol), before[0], "never respawned");
    assert_eq!(pids(&current), before[2]);
    let (holder, child) = pids(&old_code);
    assert_eq!(child, before[1].1);
    assert_ne!(holder, before[1].0);
    assert_eq!(holder_of(&state, &old_code).unwrap()["outdated"], json!(false), "the successor runs this binary's holder code");
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_batch_handover_moves_every_program_to_one_successor() {
    let scratch = Scratch::new("batch");
    let state = server(&scratch.dir, None);
    let blocks: Vec<_> = (0..4).map(|_| new_session(&state, &scratch.dir, &["/bin/cat"])).collect();
    let before: Vec<_> = blocks.iter().map(|b| holder_of(&state, b).unwrap()).collect();
    let old = i32_of(&before[0]["holder_pid"]);
    assert!(before.iter().all(|h| h["holder_pid"] == old));

    let results = rpc(&state, "server.restart_holders", json!({ "mode": "handover" }));
    let rows = results["results"].as_array().unwrap();
    assert_eq!(rows.len(), blocks.len());
    assert!(rows.iter().all(|r| r["done"] == "handover"), "{results}");
    let next = i32_of(&rows[0]["holder_pid"]);
    assert_ne!(next, old);
    assert!(wait_gone(old, Duration::from_secs(5)));
    for (block, was) in blocks.iter().zip(before) {
        let now = holder_of(&state, block).unwrap();
        assert_eq!(now["holder_pid"], next);
        assert_eq!(now["child_pid"], was["child_pid"]);
        type_text(&state, block, "after-handover\n");
        wait_screen(&state, block, "after-handover", Duration::from_secs(5));
    }
    let added = new_session(&state, &scratch.dir, &["/bin/cat"]);
    assert_eq!(holder_of(&state, &added).unwrap()["holder_pid"], next);
    assert_eq!(scratch.holder_pids(), vec![next]);
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(5));
}
