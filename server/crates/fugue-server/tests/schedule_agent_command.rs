//! A scheduled task that starts its agent with a command of the user's own (`agentCommand`), in
//! real login shells: an alias, a function and a script of a temp home, none of them named after
//! an agent, on a PATH without the agent itself. The program they run is a stub that enters a
//! terminal UI and reports its turn; Feishu is a recording fake.
#![cfg(target_os = "macos")]

use anyhow::Result;
use fugue_feishu::schedule::service::ScheduleMessenger;
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

#[derive(Default)]
struct Recorder(Mutex<Vec<String>>);

impl ScheduleMessenger for Recorder {
    fn post_card<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, _: &'a str, card: &'a Value) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            let mut posts = self.0.lock();
            posts.push(card.to_string());
            Ok(format!("om_root_{}", posts.len()))
        })
    }
    fn reply_card_in_thread<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, _: &'a Value) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Ok("om_card".into()) })
    }
}

fn script(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// Writes down how it was started, draws a terminal UI, works, and ends its turn, or quits
/// (`--dies`) in the middle of it. Its reports name an app nobody knows.
const STUB: &str = r#"
open(my $out, '>', "$ENV{HOME}/ran" . $ARGV[0]) or die;
print $out join("\n", "TZ=$ENV{TZ}", "PROFILE=$ENV{ACME_PROFILE}", @ARGV);
close $out;
system('stty', 'raw', '-echo');
$| = 1;
print "ACME\e]7501;state=working:app=acme\a";
sleep 2;
exit 3 if $ARGV[0] eq '--dies';
print "\e]7501;state=done:app=acme\a";
sleep 60;
"#;

/// The prompt mark is what Fugue's shell integration draws.
const ZSHRC: &str = r#"
PS1=$'%{\e]133;A\a%}%# '
path=($HOME/bin $path)
alias acme-alias='ACME_PROFILE=alias acme --alias'
acme-function() { ACME_PROFILE=function acme --function "$@" }
"#;
const BASHRC: &str = r#"
PS1='\[\e]133;A\a\]\$ '
PATH="$HOME/bin:$PATH"
alias acme-alias='ACME_PROFILE=alias acme --bash-alias'
"#;

/// Something the user opens, or a script asks with: raw input, and no word of an agent.
const FULL_SCREEN: &str = r#"
system('stty', 'raw', '-echo');
$| = 1;
print "FULL SCREEN";
sleep $ARGV[0];
system('stty', 'sane');
"#;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_task_starts_its_agent_with_the_users_alias_function_or_script() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-own-{short}"));
    let home = root.join("home");
    let bin = home.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(home.join("acme.pl"), STUB).unwrap();
    std::fs::write(home.join(".zshrc"), ZSHRC).unwrap();
    std::fs::write(home.join(".bashrc"), BASHRC).unwrap();
    script(&bin.join("acme"), "#!/bin/sh\nexec /usr/bin/perl \"$HOME/acme.pl\" \"$@\"\n");
    // A wrapper that does not `exec` stays in front of what it runs.
    script(&bin.join("acme-script"), "#!/bin/bash\nexport ACME_PROFILE=script\nacme --script \"$@\"\nexit $?\n");
    script(&bin.join("acme-refuses"), "#!/bin/sh\necho 'no such profile' >&2\nexit 1\n");
    // One that has the user pick something first, and then takes a moment.
    script(&bin.join("acme-picks"), "#!/bin/sh\n/usr/bin/perl \"$HOME/full-screen.pl\" 1\nsleep 1\nacme --picked \"$@\"\n");
    std::fs::write(home.join("full-screen.pl"), FULL_SCREEN).unwrap();
    script(&bin.join("acme-slow"), "#!/bin/sh\nsleep 4\nacme --slow \"$@\"\n");
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", "/usr/bin:/bin");
    std::env::remove_var("ZDOTDIR");

    let state = ServerState::new(root.join("state"), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        schedule: Some(json!({ "default_target": "direct", "failure_alert_threshold": 1 })),
        ..FeishuConfigDto::default()
    });
    let runtime = feishu.schedule_runtime().expect("the scheduler is set up");
    let recorder = Arc::new(Recorder::default());
    runtime.host.set_messenger(Arc::clone(&recorder) as Arc<dyn ScheduleMessenger>);
    let shell = |argv: Value| {
        let mut overrides = serde_json::Map::new();
        overrides.insert("shell_command".into(), argv);
        overrides.insert("first_prompt_fallback_ms".into(), json!(8000));
        runtime.host.set_launch_overrides(Some(overrides));
    };
    let created = handle_rpc(&state, RpcRequest {
        id: "t".into(),
        method: "session.create".into(),
        params: json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }),
    });
    assert!(created.ok, "{:?}", created.error);

    // Starts a run of a task with this command: the task and the run's terminal.
    let start = |command: &'static str| {
        let (feishu, root) = (&feishu, &root);
        async move {
            let added = feishu
                .handle_schedule_rpc("feishu.schedule.add", &json!({
                    "name": command, "agent": "claude", "agentCommand": command, "model": "team model/v2", "prompt": "Summarise yesterday's work",
                    "trigger": { "cron": { "expression": "0 9 * * 1-5", "timeZoneID": "Asia/Shanghai" } },
                    "workingDirectory": root.to_string_lossy(), "target": "direct",
                }))
                .await
                .unwrap();
            let id = added["task"]["id"].clone();
            let started = feishu.handle_schedule_rpc("feishu.schedule.run", &json!({ "id": id })).await.unwrap();
            assert_eq!(started["run"]["outcome"], json!("dispatched"), "{started}");
            (id, started["run"]["paneID"].as_str().unwrap().to_string())
        }
    };
    // Follows it to its end: its outcome, what the run says, and the agent seen in its terminal.
    let follow = |(id, block_id): (Value, String)| {
        let (feishu, state) = (&feishu, &state);
        async move {
            let deadline = Instant::now() + Duration::from_secs(25);
            let mut agent = None;
            loop {
                tokio::time::sleep(Duration::from_millis(100)).await;
                if let Some(block) = state.get_block(&block_id) {
                    agent = agent.or(block.snapshot().agent);
                }
                runtime.engine.evaluate_active_runs(None).await;
                let reply = feishu.handle_schedule_rpc("feishu.schedule.state", &json!({})).await.unwrap();
                let run = reply["runs"].as_array().unwrap().iter().find(|r| r["taskID"] == id).unwrap().clone();
                if run["outcome"] != json!("dispatched") || Instant::now() > deadline {
                    return (run["outcome"].as_str().unwrap().to_string(), run["detail"].as_str().unwrap_or("").to_string(), agent);
                }
            }
        }
    };
    let run = |command: &'static str| async move { follow(start(command).await).await };
    let ran = |name: &str| std::fs::read_to_string(home.join(format!("ran{name}"))).unwrap_or_else(|e| format!("did not run: {e}"));

    let zsh = json!(["/bin/zsh", "-il"]);
    shell(zsh.clone());
    for (command, name, profile) in [
        ("acme-alias --profile team", "--alias", "alias"),
        ("acme-function --profile team", "--function", "function"),
        ("acme-script --profile team", "--script", "script"),
        ("ACME_PROFILE=\"in line -x\" ~/bin/acme --path --profile 'team'", "--path", "in line -x"),
    ] {
        let (outcome, detail, agent) = run(command).await;
        assert_eq!(
            ran(name),
            format!("TZ=Asia/Shanghai\nPROFILE={profile}\n{name}\n--profile\nteam\n--model\nteam model/v2\n--\nSummarise yesterday's work"),
            "{command}"
        );
        // Known by the task's agent, though nothing the program says names it, and followed to
        // the end of its turn.
        assert_eq!((outcome.as_str(), agent.as_deref()), ("completed", Some("claude")), "{command}: {detail}");
    }
    // It is done before the scheduler looks for the first time (it does every 15 seconds).
    let quick = start("acme --quick").await;
    let is_done = || state.get_block(&quick.1).unwrap().snapshot().activity.is_some_and(|a| a.phase == fugue_protocol::Phase::Done);
    for _ in 0..500 {
        if is_done() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(is_done());
    let (outcome, detail, _) = follow(quick).await;
    assert_eq!(outcome, "completed", "{detail}");

    shell(json!(["/bin/bash", "-i"]));
    let (outcome, detail, _) = run("acme-alias --bash").await;
    assert_eq!(ran("--bash-alias").lines().nth(1), Some("PROFILE=alias"));
    assert_eq!(outcome, "completed", "{detail}");

    // One that quits in the middle of its turn failed, and so did one that never started: the
    // owner is told of each.
    shell(zsh);
    let alerts = || recorder.0.lock().iter().filter(|card| card.contains("Failed") || card.contains("失败")).count();
    assert_eq!(alerts(), 0);
    let (outcome, _, agent) = run("acme --dies").await;
    assert_eq!((outcome.as_str(), agent.as_deref()), ("failed", Some("claude")));
    let mut config = runtime.engine.config();
    config.agent_startup_timeout = 3.0;
    runtime.engine.set_config(config);
    for command in ["acme-not-installed --profile team", "acme-refuses"] {
        let (outcome, detail, agent) = run(command).await;
        assert_eq!((outcome.as_str(), agent), ("failed", None), "{command}: {detail}");
    }
    assert_eq!(alerts(), 3, "{:#?}", recorder.0.lock());

    // The user looks after one that never started and opens an editor in its terminal: that is
    // no agent, and the run still fails for want of one. In Fugue's own zsh and bash integration,
    // in a zsh that only marks its prompts and in a bash that marks nothing.
    let integration = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../shared/resources/ShellIntegration")).unwrap();
    let integrated = home.join("integrated");
    std::fs::create_dir_all(&integrated).unwrap();
    std::fs::write(integrated.join(".zshrc"), format!("path=($HOME/bin $path)\nsource '{}/startup.zsh'\n", integration.display())).unwrap();
    std::fs::write(integrated.join("bashrc"), format!("PATH=\"$HOME/bin:$PATH\"\nPS1='$ '\nsource '{}/startup.bash'\n", integration.display())).unwrap();
    std::fs::write(home.join("plain.bashrc"), "PATH=\"$HOME/bin:$PATH\"\nPS1='$ '\n").unwrap();
    let path = |p: std::path::PathBuf| p.to_string_lossy().into_owned();
    let mut config = runtime.engine.config();
    config.agent_startup_timeout = 9.0;
    runtime.engine.set_config(config);
    let mut runs = Vec::new();
    for (name, argv, opens_after_ms) in [
        ("zsh integration", json!(["/usr/bin/env", format!("ZDOTDIR={}", path(integrated.clone())), "/bin/zsh", "-il"]), 300),
        ("bash integration", json!(["/bin/bash", "--rcfile", path(integrated.join("bashrc")), "-i"]), 300),
        ("zsh with prompt marks", json!(["/bin/zsh", "-il"]), 3500),
        ("bash without marks", json!(["/bin/bash", "--rcfile", path(home.join("plain.bashrc")), "-i"]), 3500),
    ] {
        shell(argv);
        runs.push((name, start("acme-not-installed").await, opens_after_ms));
    }
    let taken_over = runs.into_iter().map(|(name, run, opens_after_ms)| {
        let (state, follow) = (&state, &follow);
        async move {
            let block = state.get_block(&run.1).unwrap();
            let shows = |text: &'static str| {
                let block = Arc::clone(&block);
                async move {
                    for _ in 0..400 {
                        if block.format_plain(true, false).unwrap().contains(text) {
                            return;
                        }
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                    panic!("{name}: no {text:?} in {}", block.format_plain(true, false).unwrap());
                }
            };
            shows("not found").await;
            tokio::time::sleep(Duration::from_millis(opens_after_ms)).await;
            block.write_user_input(state, b"/usr/bin/perl ~/full-screen.pl 60\r").unwrap();
            shows("FULL SCREEN").await;
            (name, follow(run).await)
        }
    });
    shell(json!(["/bin/zsh", "-il"]));
    let picks = async { ("picks first", follow(start("acme-picks").await).await) };
    let (taken_over, picked) = tokio::join!(futures_util::future::join_all(taken_over), picks);
    for (name, (outcome, detail, agent)) in taken_over {
        assert_eq!((outcome.as_str(), agent.as_deref()), ("failed", None), "{name}: {detail}");
        assert_eq!(detail, fugue_conversations::i18n::l("Agent did not start."), "{name}");
    }
    let (_, (outcome, detail, agent)) = picked;
    assert_eq!((outcome.as_str(), agent.as_deref()), ("completed", Some("claude")), "{detail}");

    // The agent is known however long its shell and its command take. What was last seen in front
    // when the command is typed is a step of the shell's own startup, and a prompt theme draws the
    // prompt again on Return, marks and all.
    let slow_function = "acme-slow-function() { /bin/sleep 4; acme --slow-function \"$@\" }\n";
    let own_marks = format!("path=($HOME/bin $path)\nsource '{}/startup.zsh'\n{slow_function}", integration.display());
    std::fs::write(integrated.join(".zshrc"), &own_marks).unwrap();
    let slow_start = "/bin/sleep 0.7\n";
    // It is busy in the shell itself first, as one that loads a version manager is.
    let busy_function = "acme-busy-function() { local end=$((SECONDS + 2)); while ((SECONDS < end)); do :; done; acme --busy-function \"$@\"; }\n";
    let drawn_again = "zle-line-finish() { zle reset-prompt }\nzle -N zle-line-finish\n";
    // It says where it is on Return, too, and began elsewhere.
    let says_where = "cd \"$HOME\"\nzle-line-finish() { print -n \"\\e]7;file://$HOME\\a\"; zle reset-prompt }\nzle -N zle-line-finish\n";
    let with_marks = json!(["/usr/bin/env", format!("ZDOTDIR={}", path(integrated.clone())), "/bin/zsh", "-il"]);
    std::fs::write(home.join("slow.bashrc"), format!("{BASHRC}{busy_function}{slow_start}")).unwrap();
    let slow_bash = json!(["/bin/bash", "--rcfile", path(home.join("slow.bashrc")), "-i"]);
    let mut runs = Vec::new();
    for (name, zshrc, argv, command) in [
        ("A: slow start, prompt drawn again", format!("{own_marks}{drawn_again}{slow_start}"), json!(["/bin/zsh", "-il"]), "acme --a"),
        ("B: prompt drawn again", format!("{own_marks}{drawn_again}"), json!(["/bin/zsh", "-il"]), "acme --b"),
        ("slow start, folder and prompt said again", format!("{ZSHRC}{slow_start}{says_where}"), json!(["/bin/zsh", "-il"]), "acme --d"),
        ("C: slow start", format!("{own_marks}{slow_start}"), json!(["/bin/zsh", "-il"]), "acme --c"),
        ("slow start, not found", format!("{ZSHRC}{slow_start}"), json!(["/bin/zsh", "-il"]), "acme-not-installed"),
        ("slow start in bash, busy function", String::new(), slow_bash, "acme-busy-function"),
        ("slow script", format!("{ZSHRC}{slow_function}"), json!(["/bin/zsh", "-il"]), "acme-slow"),
        ("slow function", format!("{ZSHRC}{slow_function}"), json!(["/bin/zsh", "-il"]), "acme-slow-function"),
        ("slow script, own marks", String::new(), with_marks.clone(), "acme-slow --marks"),
        ("slow function, own marks", String::new(), with_marks, "acme-slow-function --marks"),
    ] {
        if !zshrc.is_empty() {
            std::fs::write(home.join(".zshrc"), zshrc).unwrap();
        }
        shell(argv);
        let run = start(command).await;
        // Its shell has read its files once the command is typed.
        for _ in 0..400 {
            if state.get_block(&run.1).unwrap().format_plain(true, true).unwrap().contains(command) {
                break;
            }
            runtime.engine.evaluate_active_runs(None).await;
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        runs.push((name, run));
    }
    let slow = runs.into_iter().map(|(name, run)| {
        let follow = &follow;
        async move { (name, follow(run).await) }
    });
    let results: Vec<(&str, String, Option<String>)> =
        futures_util::future::join_all(slow).await.into_iter().map(|(name, (outcome, _, agent))| (name, outcome, agent)).collect();
    let right = |(name, outcome, agent): &(&str, String, Option<String>)| match name.ends_with("not found") {
        true => outcome == "failed" && agent.is_none(),
        false => outcome == "completed" && agent.as_deref() == Some("claude"),
    };
    assert!(results.iter().all(right), "{results:#?}");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
