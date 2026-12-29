//! Commands of the user's own registered for their agents (`agent.commands.*`), in a scratch
//! server with real terminals and login shells (`own_command_home`).
#![cfg(target_os = "macos")]

#[allow(dead_code)]
mod holder_support;
mod own_command_home;
mod stub_agent;

use own_command_home::*;
use serde_json::{json, Value};

type Server = std::sync::Arc<fugue_server::ServerState>;

/// For the terminals of a test.
fn runtime() -> tokio::runtime::EnterGuard<'static> {
    static RUNTIME: std::sync::OnceLock<tokio::runtime::Runtime> = std::sync::OnceLock::new();
    RUNTIME.get_or_init(|| tokio::runtime::Runtime::new().unwrap()).enter()
}

/// The tests share one home, and change its commands.
static ONE_AT_A_TIME: parking_lot::Mutex<()> = parking_lot::Mutex::new(());

#[test]
fn a_check_says_what_a_command_starts_and_changes_nothing() {
    let _one = ONE_AT_A_TIME.lock();
    let home = home();
    home.reset();
    let state = home.server("check");
    // As in the form, before it is saved: the folder is what it was read to be.
    let check = |params: Value| rpc(&state, "agent.commands.check", params);
    let lab = check(json!({ "command": "codex-lab --profile team", "agent": "codex" }));
    assert_eq!(lab, json!({
        "code": null, "message": null, "details": null, "agent": "codex", "agent_name": "Codex", "version": "0.180.0",
        "config_dir": "~/.codex-lab", "models": 2
    }));
    assert!(home.lab_args().contains("--profile team debug models"), "{}", home.lab_args());
    // The agent is not picked yet.
    assert_eq!(check(json!({ "command": "codex-lab", "agent": "" }))["config_dir"], "~/.codex-lab");

    for (command, agent, folder, code, found) in [
        ("codex-alias", "codex", "~/.codex-lab/", None, Some("~/.codex-lab")),
        ("claude-function", "claude", "~/.claude-work", None, Some("~/.claude-work")),
        ("codex-lab", "codex", "~/.codex", Some("agent_command_config_dir"), Some("~/.codex-lab")),
        ("codex-lab", "claude", "", Some("agent_command_other_agent"), Some("~/.codex-lab")),
        ("codex-refuses", "codex", "", Some("agent_command_did_not_start"), None),
        ("codex-nowhere", "codex", "", Some("agent_command_missing"), None),
    ] {
        let said = check(json!({ "command": command, "agent": agent, "config_dir": folder }));
        assert_eq!((said["code"].as_str(), said["config_dir"].as_str()), (code, found), "{command} as {agent}: {said}");
        assert_eq!(said["message"].is_string(), code.is_some());
        assert_eq!(said["models"].is_number(), found.is_some(), "{command} as {agent}: {said}");
    }
    // Another login shell.
    for (shell, command) in [("/bin/bash", "codex-alias"), ("/bin/sh", "codex-lab")] {
        std::env::set_var("SHELL", shell);
        let said = check(json!({ "command": command, "agent": "codex", "config_dir": "~/.codex-lab" }));
        assert_eq!((&said["code"], &said["models"]), (&json!(null), &json!(2)), "{shell}: {said}");
        assert_eq!(check(json!({ "command": "codex-nowhere", "agent": "codex" }))["code"], "agent_command_missing", "{shell}");
    }
    std::env::set_var("SHELL", "/bin/zsh");
    assert!(rpc(&state, "agent.commands.list", json!({}))["commands"].as_array().unwrap().is_empty());
    assert_eq!(home.usual_started(), "", "a usual command was started");
}

#[test]
fn the_models_are_the_ones_the_command_lists() {
    let _one = ONE_AT_A_TIME.lock();
    let home = home();
    home.reset();
    let state = home.server("models");
    let id = register(&state, json!({ "command": "codex-lab", "agent": "codex", "name": "Lab" }));
    let listed = rpc(&state, "agent.commands.models", json!({ "id": id }));
    assert_eq!((&listed["models_state"], &listed["display_name"], &listed["shows_quota"]), (&json!("ok"), &json!("Lab"), &json!(false)), "{listed}");
    let ids = |listed: &Value| listed["models"].as_array().unwrap().iter().map(|m| m["id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(ids(&listed), ["lab-large", "lab-small"]);

    // It lists none: no other list stands in, neither the built-in one nor the usual command's.
    std::fs::write(home.home.join("lab-models"), "not signed in").unwrap();
    assert_eq!(ids(&rpc(&state, "agent.commands.models", json!({ "id": id }))), ["lab-large", "lab-small"], "kept");
    let none = rpc(&state, "agent.commands.models", json!({ "id": id, "refresh": true }));
    assert_eq!((&none["models_state"], &none["models_error"], &none["models"]), (&json!("failed"), &json!("agent_command_no_models"), &json!([])), "{none}");
    home.lose_lab();
    let gone = rpc(&state, "agent.commands.models", json!({ "id": id, "refresh": true }));
    assert_eq!((&gone["models_state"], &gone["models_error"]), (&json!("failed"), &json!("agent_command_missing")), "{gone}");
    assert!(gone["message"].as_str().unwrap().contains("codex-lab"), "{gone}");
    assert_eq!(home.usual_started(), "", "a usual command was started");
}

/// A launch in a new session of the home's folder, and the new terminal.
fn launch(state: &Server, params: Value) -> Result<String, String> {
    let mut launch = json!({ "target": "new_session", "cwd": home().root.to_string_lossy(), "first_prompt_fallback_ms": 8000 });
    launch.as_object_mut().unwrap().extend(params.as_object().unwrap().clone());
    call(state, "agent.launch", launch).map(|launched| launched["block_id"].as_str().unwrap().to_string())
}

fn wait_running(state: &Server, id: &str, agent: &str) -> Value {
    wait_for(&format!("{agent} in {id}"), || Some(block(state, id)).filter(|b| b["agent"] == agent && b["agent_command"]["state"] != "starting"))
}

fn terminals(state: &Server) -> usize {
    state.snapshot().sessions.iter().flat_map(|s| &s.windows).map(|w| w.blocks.len()).sum()
}

#[test]
fn a_launch_starts_the_registered_command_with_the_prompt_and_the_terminal_remembers_it() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let state = home.server("launch");
    let lab = register(&state, json!({ "command": "codex-lab --profile team", "agent": "codex", "name": "Lab", "config_dir": "~/.codex-lab" }));
    let id = launch(&state, json!({ "command_id": lab, "model": "lab-large", "prompt": "the plan nobody else may see" })).unwrap();
    let running = wait_running(&state, &id, "codex");
    assert_eq!(running["agent_command"], json!({ "id": lab, "name": "Lab", "state": "running", "agent": "codex" }));
    assert_eq!(running["own_account"], true);
    let args = home.lab_args();
    // Looked at first, without the prompt; then started as always, with it.
    let started: Vec<&str> = args.lines().collect();
    assert_eq!(started, ["--profile team app-server", "--profile team -m lab-large -- the plan nobody else may see"]);

    // Renamed: at once, everywhere. Its agent over: the terminal is any terminal again.
    rpc(&state, "agent.commands.update", json!({ "id": lab, "name": "Laboratory" }));
    wait_for("the new name", || (block(&state, &id)["agent_command"]["name"] == "Laboratory").then_some(()));
    // Its agent is in another folder than what is registered (now): it does not count as this
    // command's, nor as the usual one's.
    rpc(&state, "agent.commands.update", json!({ "id": lab, "config_dir": "~/.codex-other" }));
    wait_for("the other folder", || block(&state, &id).get("agent_command").is_none().then_some(()));
    assert_eq!(block(&state, &id)["own_account"], true);
    assert_eq!(rpc(&state, "agent.resume_by_hand", json!({ "block_id": id })), json!({ "block_id": id, "by_hand": true, "command_id": null }));
    rpc(&state, "agent.commands.update", json!({ "id": lab, "config_dir": "~/.codex-lab" }));
    wait_for("the command again", || (block(&state, &id)["agent_command"]["state"] == "running").then_some(()));
    rpc(&state, "block.write", json!({ "block_id": id, "data": "\u{3}" }));
    wait_for("the end of it", || block(&state, &id).get("agent_command").is_none().then_some(()));

    // What a client words an error with.
    home.change_lab_folder(".codex");
    let refused = fugue_server::rpc::handle_rpc(&state, fugue_protocol::RpcRequest {
        id: "e".into(), method: "agent.launch".into(), params: json!({ "command_id": lab, "target": "new_session" }),
    });
    assert_eq!(refused.error_data, Some(json!({ "code": "agent_command_config_dir", "registered": "~/.codex-lab", "found": "~/.codex" })));
    home.change_lab_folder(".codex-lab");

    // Registered without a folder: started as it is.
    let alias = register(&state, json!({ "command": "codex-alias", "agent": "codex" }));
    let id = launch(&state, json!({ "command_id": alias, "prompt": "hello" })).unwrap();
    assert_eq!(wait_running(&state, &id, "codex")["agent_command"]["name"], "codex-alias");
    // Removed: what it started is not reopened with another command.
    rpc(&state, "agent.commands.remove", json!({ "id": alias }));
    wait_for("the removal", || block(&state, &id).get("agent_command").is_none().then_some(()));
    assert_eq!(rpc(&state, "agent.resume_by_hand", json!({ "block_id": id }))["by_hand"], true);
    assert!(launch(&state, json!({ "command_id": alias })).unwrap_err().starts_with("agent_command_not_registered: "));
    assert_eq!(home.usual_started(), "", "a usual command was started");
    end(&state);
}

/// Gone, on another account than the registered one, or another agent: no terminal, nothing
/// started, and the prompt goes nowhere.
#[test]
fn a_launch_that_does_not_check_out_starts_nothing_and_gives_the_prompt_to_nobody() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let state = home.server("refused");
    let lab = register(&state, json!({ "command": "codex-lab", "agent": "codex", "config_dir": "~/.codex-lab" }));
    let unchecked = register(&state, json!({ "command": "codex-lab --any", "agent": "codex" }));
    let wrong = register(&state, json!({ "command": "claude-function", "agent": "codex", "config_dir": "~/.claude-work" }));
    let refused = |id: &str, code: &str| {
        for dry_run in [false, true] {
            let error = launch(&state, json!({ "command_id": id, "prompt": "the plan nobody may see", "dry_run": dry_run })).unwrap_err();
            assert!(error.starts_with(&format!("{code}: ")), "{error}");
        }
        assert_eq!(terminals(&state), 0);
        assert!(!home.lab_args().contains("the plan nobody may see"), "{}", home.lab_args());
        assert_eq!(home.usual_started(), "", "a usual command was started");
        assert!(!state.state_dir.join("launch-prompts").exists(), "the prompt was written down");
    };
    refused(&wrong, "agent_command_other_agent");
    // The script uses the usual account now.
    home.change_lab_folder(".codex");
    refused(&lab, "agent_command_config_dir");
    home.lose_lab();
    refused(&lab, "agent_command_missing");
    refused(&unchecked, "agent_command_missing");
}

/// The command is there, but no agent comes of it. Without a folder that shows only once it is
/// started: the terminal says so, and the usual command is not tried.
#[test]
fn a_command_that_ends_without_an_agent_is_said_to_have_failed() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let state = home.server("fails");
    let id = register(&state, json!({ "command": "codex-refuses", "agent": "codex" }));
    let terminal = launch(&state, json!({ "command_id": id, "prompt": "hello" })).unwrap();
    let failed = wait_for("the failure", || Some(block(&state, &terminal)["agent_command"].clone()).filter(|run| run["state"] == "failed"));
    assert_eq!((&failed["id"], &failed["code"]), (&json!(id), &json!("agent_command_did_not_start")), "{failed}");
    assert!(screen(&state, &terminal).contains("no such profile"));
    // Until the next command there.
    rpc(&state, "block.write", json!({ "block_id": terminal, "data": "true\r" }));
    wait_for("the next command", || block(&state, &terminal).get("agent_command").is_none().then_some(()));
    assert_eq!(home.usual_started(), "", "a usual command was started");
    end(&state);
}

/// Started by hand: told by the kind of agent and its folder, when exactly one command is
/// registered with them. Never by what was typed.
#[test]
fn an_agent_started_by_hand_is_told_by_its_folder_alone() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let state = home.server("by-hand");
    let type_in = |line: &str| {
        let session = rpc(&state, "session.create", json!({ "cwd": home.root.to_string_lossy() }));
        let id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        wait_for("the prompt", || screen(&state, &id).contains('%').then_some(()));
        rpc(&state, "block.write", json!({ "block_id": id, "data": format!("{line}\r") }));
        id
    };
    let own_account = |id: &str| wait_for("its account", || block(&state, id).get("own_account").cloned());
    // Not filled in, it is not known.
    let lab = register(&state, json!({ "command": "codex-lab", "agent": "codex" }));
    let by_hand = type_in("codex-lab");
    wait_running(&state, &by_hand, "codex");
    assert_eq!(own_account(&by_hand), true);
    assert!(block(&state, &by_hand).get("agent_command").is_none());
    assert_eq!(rpc(&state, "agent.resume_by_hand", json!({ "block_id": by_hand }))["by_hand"], true);
    // Filled in, it is; with a second command for the same folder it could be either.
    let known = || block(&state, &by_hand)["agent_command"]["id"].clone();
    rpc(&state, "agent.commands.update", json!({ "id": lab, "config_dir": "~/.codex-lab/" }));
    wait_for("the command", || (known() == json!(lab)).then_some(()));
    let second = register(&state, json!({ "command": "codex-alias", "agent": "codex", "config_dir": "~/.codex-lab" }));
    wait_for("the doubt", || known().is_null().then_some(()));
    rpc(&state, "agent.commands.remove", json!({ "id": second }));
    wait_for("the command again", || (known() == json!(lab)).then_some(()));
    // Another kind of agent in the same folder is not it.
    rpc(&state, "agent.commands.update", json!({ "id": lab, "agent": "claude" }));
    wait_for("another agent", || known().is_null().then_some(()));

    // The usual folder is the usual command's as well: nothing changes for its agents.
    register(&state, json!({ "command": "codex-tui", "agent": "codex", "config_dir": "~/.codex" }));
    let usual = type_in("codex-tui");
    wait_running(&state, &usual, "codex");
    std::thread::sleep(std::time::Duration::from_millis(1500));
    assert!(block(&state, &usual).get("agent_command").is_none() && block(&state, &usual).get("own_account").is_none(), "{}", block(&state, &usual));
    assert_eq!(rpc(&state, "agent.resume_by_hand", json!({ "block_id": usual }))["by_hand"], false);
    end(&state);
}

/// The terminal starts again (a server's restart that could not keep it): its conversation is
/// reopened with the command it ran on, or not at all.
#[test]
fn a_conversation_is_reopened_with_the_command_it_ran_on_or_not_at_all() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let state = home.server("restart");
    let lab = register(&state, json!({ "command": "codex-lab --profile team", "agent": "codex", "name": "Lab", "config_dir": "~/.codex-lab" }));
    let again = |id: &str| rpc(&state, "block.restart_holder", json!({ "block_id": id, "mode": "respawn" }))["resumed"].clone();
    let resumed = |id: &str, times: usize| {
        let line = format!("resume {THREAD}");
        wait_for("the conversation", || (home.lab_args().lines().filter(|l| l.ends_with(&line)).count() == times).then_some(()));
        assert_eq!(wait_running(&state, id, "codex")["agent_command"]["id"], json!(lab));
    };
    let id = launch(&state, json!({ "command_id": lab, "prompt": "hello" })).unwrap();
    wait_running(&state, &id, "codex");
    let said = again(&id);
    assert_eq!((&said["command_id"], &said["session_id"], &said["manual"]), (&json!(lab), &json!(THREAD), &json!(false)), "{said}");
    resumed(&id, 1);
    // The next time, too; and one started by hand in the registered folder.
    again(&id);
    resumed(&id, 2);
    let session = rpc(&state, "session.create", json!({ "cwd": home.root.to_string_lossy() }));
    let by_hand = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    wait_for("the prompt", || screen(&state, &by_hand).contains('%').then_some(()));
    rpc(&state, "block.write", json!({ "block_id": by_hand, "data": "codex-lab\r" }));
    wait_running(&state, &by_hand, "codex");
    assert_eq!(rpc(&state, "agent.resume_by_hand", json!({ "block_id": by_hand })), json!({ "block_id": by_hand, "by_hand": true, "command_id": lab }));
    again(&by_hand);
    resumed(&by_hand, 3);

    // A client brings a tab back: into a terminal just made, whose shell is still starting.
    let session = rpc(&state, "session.create", json!({ "cwd": home.root.to_string_lossy(), "restored": true }));
    let restored = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    rpc(&state, "agent.launch", json!({ "command_id": lab, "resume_id": THREAD, "wait": false, "target": { "kind": "block", "block_id": restored } }));
    assert_eq!(block(&state, &restored)["agent_command"]["state"], "starting");
    resumed(&restored, 4);

    // The command changed its account, then is gone: the terminal says why, and starts nothing.
    let said_so = std::cell::Cell::new(0);
    let stays = |code: &str| {
        let failed = wait_for(code, || Some(block(&state, &id)["agent_command"].clone()).filter(|run| run["state"] == "failed" && run["code"] == code));
        assert_eq!((&failed["id"], &failed["agent"], &failed["resume_id"]), (&json!(lab), &json!("codex"), &json!(THREAD)), "{failed}");
        let said = match code {
            "agent_command_missing" => json!({ "word": "codex-lab" }),
            _ => json!({ "registered": "~/.codex-lab", "found": "~/.codex" }),
        };
        assert_eq!(failed["details"], said);
        wait_for("the reason", || screen(&state, &id).replace('\n', "").contains(&format!("resume {THREAD}")).then_some(()));
        std::thread::sleep(std::time::Duration::from_millis(700));
        assert_eq!(block(&state, &id)["agent_command"]["state"], "failed", "still said once the line was printed");
        said_so.set(said_so.get() + 1);
        assert_eq!(screen(&state, &id).matches("Fugue").count(), said_so.get(), "said once each time: {}", screen(&state, &id));
        assert!(block(&state, &id).get("agent").is_none());
        assert_eq!(home.lab_args().lines().filter(|l| l.contains("resume")).count(), 4, "{}", home.lab_args());
    };
    home.change_lab_folder(".codex");
    again(&id);
    stays("agent_command_config_dir");
    // A client tries again in the same terminal, where the shell has long been at its prompt.
    let retry = || rpc(&state, "agent.launch", json!({ "command_id": lab, "resume_id": THREAD, "wait": false, "target": { "kind": "block", "block_id": id } }));
    home.lose_lab();
    assert_eq!(retry()["block_id"], json!(id));
    stays("agent_command_missing");
    home.reset();
    retry();
    resumed(&id, 1);
    assert!(call(&state, "agent.launch", json!({ "command_id": lab, "target": { "kind": "block", "block_id": id } })).unwrap_err().contains("running something else"));

    // Removed from the list: left to the user, as before there was one.
    rpc(&state, "agent.commands.remove", json!({ "id": lab }));
    let said = again(&id);
    assert_eq!((&said["manual"], &said["command_id"]), (&json!(true), &json!(null)), "{said}");
    wait_for("how to reopen it", || screen(&state, &id).replace('\n', "").contains(&format!("resume {THREAD}")).then_some(()));
    assert_eq!(home.usual_started(), "", "a usual command was started");
    end(&state);
}

/// The next server takes the terminals over: it knows the command of one registered without a
/// folder, which nothing else tells, and reopens its conversation with it.
#[test]
fn the_next_server_knows_the_command_a_terminal_was_started_with() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let dir = home.root.join("hand");
    let first = holder_support::server_with_holders(&dir);
    let lab = register(&first, json!({ "command": "codex-lab --any", "agent": "codex" }));
    let id = launch(&first, json!({ "command_id": lab, "prompt": "hello" })).unwrap();
    wait_running(&first, &id, "codex");
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(first);

    let second = holder_support::server_with_holders(&dir);
    assert_eq!(second.restore_terminals()["adopted"], json!(1));
    let kept = json!({ "id": lab, "name": "codex-lab --any", "state": "running", "agent": "codex" });
    assert_eq!(block(&second, &id)["agent_command"], kept);
    std::thread::sleep(std::time::Duration::from_millis(1500));
    assert_eq!(block(&second, &id)["agent_command"], kept, "after it has looked at the agent itself");
    let said = rpc(&second, "block.restart_holder", json!({ "block_id": id, "mode": "respawn" }));
    assert_eq!(said["resumed"]["command_id"], json!(lab), "{said}");
    wait_for("the conversation", || home.lab_args().contains(&format!("--any resume {THREAD}")).then_some(()));
    assert_eq!(home.usual_started(), "", "a usual command was started");
    end(&second);
}

/// Antigravity keeps its account and conversations where its options say. All that holds for a
/// Codex in a folder of its own holds for it, and what it says is read from there.
#[test]
fn an_antigravity_is_known_by_the_folder_its_options_name() {
    let _one = ONE_AT_A_TIME.lock();
    let _runtime = runtime();
    let home = home();
    home.reset();
    let state = home.server("agy");
    let check = |command: &str, folder: &str| rpc(&state, "agent.commands.check", json!({ "command": command, "agent": "agy", "config_dir": folder }));
    assert_eq!(check("agy-lab", ""), json!({
        "code": null, "message": null, "details": null, "agent": "agy", "agent_name": "Antigravity", "version": "1.6.3",
        "config_dir": "~/.gemini-lab", "models": 1
    }));
    for (command, folder, code, found) in [
        ("agy-late", "~/.gemini-lab/", None, "~/.gemini-lab"),
        ("agy-lab", "~/.gemini", Some("agent_command_config_dir"), "~/.gemini-lab"),
        ("agy-tui", "", None, "~/.gemini"),
    ] {
        let said = check(command, folder);
        assert_eq!((said["code"].as_str(), said["config_dir"].as_str()), (code, Some(found)), "{command}: {said}");
    }
    let compared = rpc(&state, "agent.commands.list", json!({}))["config_dir_checked"].clone();
    assert_eq!(compared, json!(["claude", "codex", "traex", "agy"]), "not Cursor's");

    // The same conversation id in the usual folder, where another account said something else.
    for (folder, title) in [(".gemini", "The usual one"), (".gemini-lab", "The lab's")] {
        let data = home.home.join(folder).join("antigravity-cli");
        std::fs::create_dir_all(&data).unwrap();
        let titles = format!(
            "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, preview TEXT, parent_conversation_id TEXT);
             INSERT INTO conversation_summaries VALUES ('{}', '{}', '', '');",
            stub_agent::AGY, title.replace('\'', "''")
        );
        assert!(std::process::Command::new("/usr/bin/sqlite3").arg(data.join("conversation_summaries.db")).arg(titles).status().unwrap().success());
    }
    let type_in = |line: &str| {
        let session = rpc(&state, "session.create", json!({ "cwd": home.root.to_string_lossy() }));
        let id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        wait_for("the prompt", || screen(&state, &id).contains('%').then_some(()));
        rpc(&state, "block.write", json!({ "block_id": id, "data": format!("{line}\r") }));
        wait_running(&state, &id, "agy");
        id
    };
    let reads = |id: &str, folder: &str, title: &str| {
        let own = |said: &str| said.contains(&format!("Said in {folder}."));
        wait_for("its conversation", || own(&rpc(&state, "block.transcript", json!({ "block_id": id })).to_string()).then_some(()));
        // A Feishu card's text.
        use fugue_feishu::bridge::sync::track_a::{AgentFilesTrackA, TrackASource};
        let card = format!("{:?}", AgentFilesTrackA.read(&state.get_block(id).unwrap().snapshot(), false).unwrap());
        assert!(own(&card), "{card}");
        wait_for("its title", || (block(&state, id)["agent_title"] == title).then_some(()));
    };
    let again = |id: &str| rpc(&state, "block.restart_holder", json!({ "block_id": id, "mode": "respawn" }))["resumed"].clone();
    let by_hand = |id: &str| rpc(&state, "agent.resume_by_hand", json!({ "block_id": id }))["by_hand"].clone();

    // The usual one: nothing of its own, and reopened with the usual command, as before.
    let usual = type_in("agy-tui");
    reads(&usual, ".gemini", "The usual one");
    std::thread::sleep(std::time::Duration::from_millis(1500));
    assert!(block(&state, &usual).get("own_account").is_none() && block(&state, &usual).get("agent_command").is_none());
    assert_eq!(by_hand(&usual), false);
    assert_eq!(again(&usual)["manual"], false);
    wait_for("the usual command", || (home.usual_started() == format!("agy --conversation {}\n", stub_agent::AGY)).then_some(()));

    // In the lab's folder: nobody else's to reopen, until the command is registered.
    let typed = type_in("agy-late");
    reads(&typed, ".gemini-lab", "The lab's");
    wait_for("its account", || (block(&state, &typed)["own_account"] == true).then_some(()));
    assert_eq!(by_hand(&typed), true);
    let lab = register(&state, json!({ "command": "agy-lab", "agent": "agy", "config_dir": "~/.gemini-lab" }));
    wait_for("the command", || (block(&state, &typed)["agent_command"]["id"] == json!(lab)).then_some(()));
    let said = again(&typed);
    assert_eq!((&said["command_id"], &said["session_id"], &said["manual"]), (&json!(lab), &json!(stub_agent::AGY), &json!(false)), "{said}");
    wait_for("the conversation", || home.lab_args().contains(&format!("--conversation {}", stub_agent::AGY)).then_some(()));
    wait_running(&state, &typed, "agy");
    rpc(&state, "agent.commands.remove", json!({ "id": lab }));
    assert_eq!(again(&typed)["manual"], true);
    wait_for("how to reopen it", || screen(&state, &typed).replace('\n', "").contains(&format!("adding --conversation {}", stub_agent::AGY)).then_some(()));

    // Launched with it; not once it uses another folder than the registered one.
    let lab = register(&state, json!({ "command": "agy-lab", "agent": "agy", "config_dir": "~/.gemini-lab" }));
    let launched = launch(&state, json!({ "command_id": lab, "prompt": "hello" })).unwrap();
    assert_eq!(wait_running(&state, &launched, "agy")["agent_command"]["state"], "running");
    let count = terminals(&state);
    std::fs::write(home.home.join("lab-gemini"), ".gemini").unwrap();
    let refused = launch(&state, json!({ "command_id": lab, "prompt": "the secret plan" })).unwrap_err();
    assert!(refused.starts_with("agent_command_config_dir: ") && refused.contains("~/.gemini-lab"), "{refused}");
    assert_eq!(terminals(&state), count);
    assert_eq!(home.usual_started().lines().count(), 1, "a usual command was started: {}", home.usual_started());
    end(&state);
}
