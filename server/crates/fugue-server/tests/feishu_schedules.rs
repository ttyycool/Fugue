//! The Feishu scheduler inside a scratch server (`feishu_schedules.v1`): a scheduled run starts
//! its agent in a real tab with `agent.launch` (the task's time zone as `TZ`), posts its topic and
//! binds it, with no Terminal app. Feishu is a recording fake and the agent a stub on a temp
//! PATH, so nothing reaches Feishu and no real agent runs.
#![cfg(unix)]

use anyhow::Result;
use fugue_feishu::schedule::service::ScheduleMessenger;
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn screen(state: &Arc<ServerState>, block_id: &str) -> String {
    rpc(state, "block.capture", json!({ "block_id": block_id }))["output"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

#[derive(Default)]
struct Recorder {
    posts: Mutex<Vec<(String, Value)>>,
    replies: Mutex<Vec<(String, Value)>>,
}

impl ScheduleMessenger for Recorder {
    fn post_card<'a>(&'a self, _: &'a FeishuConfigDto, receive_id: &'a str, _: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            let mut posts = self.posts.lock();
            posts.push((receive_id.to_string(), card.clone()));
            Ok(format!("om_root_{}", posts.len()))
        })
    }
    fn reply_card_in_thread<'a>(&'a self, _: &'a FeishuConfigDto, root: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            let mut replies = self.replies.lock();
            replies.push((root.to_string(), card.clone()));
            Ok(format!("om_card_{}", replies.len()))
        })
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_scheduled_run_starts_its_agent_in_a_real_tab_and_posts_its_topic() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-sched-{short}"));
    let home = root.join("home");
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    let stub = bin.join("claude");
    std::fs::write(&stub, "#!/bin/sh\nprintf 'FAKE-CLAUDE[%s] TZ=%s\\n' \"$*\" \"$TZ\"\n").unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));

    let state = ServerState::new(root.join("state"), None);
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_schedules.v1")));

    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        schedule: Some(json!({ "default_target": "direct" })),
        ..FeishuConfigDto::default()
    });
    let runtime = feishu.schedule_runtime().expect("the scheduler is set up");
    let recorder = Arc::new(Recorder::default());
    runtime.host.set_messenger(Arc::clone(&recorder) as Arc<dyn ScheduleMessenger>);
    // The tab's shell: plain sh with the stub PATH (never the user's own shell and rc files).
    let mut overrides = serde_json::Map::new();
    overrides.insert("shell_command".into(), json!(["/bin/sh"]));
    overrides.insert("first_prompt_fallback_ms".into(), json!(500));
    runtime.host.set_launch_overrides(Some(overrides));

    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }));
    let session_id = session["session_id"].as_str().unwrap().to_string();

    let added = feishu
        .handle_schedule_rpc(
            "feishu.schedule.add",
            &json!({
                "name": "Morning brief",
                "trigger": { "cron": { "expression": "0 9 * * 1-5", "timeZoneID": "Asia/Shanghai" } },
                "agent": "claude",
                "workingDirectory": root.to_string_lossy(),
                "prompt": "Summarise yesterday",
                "target": "direct",
            }),
        )
        .await
        .unwrap();
    let task_id = added["task"]["id"].as_str().unwrap().to_string();
    assert!(added["task"]["nextRunAt"].is_string(), "the next run is planned: {added}");

    let run = feishu
        .handle_schedule_rpc("feishu.schedule.run", &json!({ "id": task_id }))
        .await
        .unwrap();
    assert_eq!(run["run"]["outcome"], json!("dispatched"), "{run}");
    let block_id = run["run"]["paneID"].as_str().unwrap().to_string();

    // A new tab in the existing session, labelled as the app labelled it, running the agent.
    let block = state.get_block(&block_id).expect("the run's terminal").snapshot();
    assert_eq!(block.session_id, session_id);
    let snapshot = rpc(&state, "server.state", json!({}));
    let label = snapshot["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|s| s["windows"].as_array().unwrap().iter())
        .find(|w| w["window_id"] == json!(block.window_id))
        .map(|w| w["label"].as_str().unwrap_or_default().to_string());
    assert_eq!(label.as_deref(), Some("⏰ Morning brief"));
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut text = String::new();
    while Instant::now() < deadline {
        text = screen(&state, &block_id);
        if text.contains("FAKE-CLAUDE[") && text.contains("TZ=Asia/Shanghai") {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(text.contains("FAKE-CLAUDE["), "the agent ran: {text}");
    assert!(text.contains("Summarise yesterday"), "with the task's prompt: {text}");
    assert!(text.contains("TZ=Asia/Shanghai"), "in the task's time zone: {text}");

    // The topic: its root to the owner, bound to the terminal. Its output streams into it as
    // segment cards from the sync (`tests/feishu_sync.rs`), not from the dispatch.
    let posts = recorder.posts.lock().clone();
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].0, OWNER);
    let root_card = serde_json::to_string(&posts[0].1).unwrap();
    assert!(root_card.contains("Morning brief"), "{root_card}");
    assert!(recorder.replies.lock().is_empty());
    let status = feishu.status();
    assert!(status.server_owned_blocks.contains(&block_id));
    let binding = status.active_bindings.iter().find(|b| b.block_id == block_id).expect("bound");
    assert_eq!(binding.root_message_id, "om_root_1");
    assert_eq!(binding.card_message_id, None);

    // The tasks and runs are kept in the server's persistent directory, private.
    let tasks_file = root.join("state").join("feishu-schedules.json");
    assert!(tasks_file.exists());
    assert_eq!(std::fs::metadata(&tasks_file).unwrap().permissions().mode() & 0o777, 0o600);
    let state_reply = feishu.handle_schedule_rpc("feishu.schedule.state", &json!({})).await.unwrap();
    assert_eq!(state_reply["runs"][0]["outcome"], json!("dispatched"));
    assert!(state_reply["revision"].as_u64().unwrap() > 1);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_cli_requests_answer_as_the_apps_local_control_did() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = PathBuf::from(format!("/tmp/fg-schedcli-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.clone(), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        owner_open_id: OWNER.into(),
        schedule: Some(json!({ "default_target": "direct" })),
        ..FeishuConfigDto::default()
    });
    let added = feishu
        .handle_schedule_rpc(
            "feishu.schedule.cli",
            &json!({ "subcommand": "schedule.add", "args": {
                "name": "Weekly", "cron": "0 17 * * 5", "time_zone": "Asia/Shanghai", "prompt": "Write the report"
            }}),
        )
        .await;
    let list = feishu
        .handle_schedule_rpc("feishu.schedule.cli", &json!({ "subcommand": "schedule.list", "args": {} }))
        .await
        .unwrap();
    let tasks = list["tasks"].as_array().unwrap();
    assert_eq!(tasks.len(), 1, "add answered {added:?}");
    assert_eq!(tasks[0]["name"], json!("Weekly"));
    assert_eq!(tasks[0]["time_zone"], json!("Asia/Shanghai"));
    let missing = feishu
        .handle_schedule_rpc("feishu.schedule.cli", &json!({ "subcommand": "schedule.show", "args": { "id": "nope" } }))
        .await
        .unwrap_err()
        .to_string();
    assert!(missing.starts_with("No scheduled task matched"), "{missing}");
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restored_schedule_tabs_and_workspace_rebind_and_ignore_non_user_output() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = PathBuf::from(format!("/tmp/fg-schedrest-{short}"));
    std::fs::create_dir_all(&root).unwrap();

    let t0 = chrono::Utc::now() - chrono::Duration::minutes(30);
    let old_session_id = "session:OLD-SCHED-WS";
    let old_block_id = "block:OLD-SCHED-TAB";
    std::fs::write(
        root.join("feishu-schedule-workspace.json"),
        json!({ "dedicated_session_id": old_session_id }).to_string(),
    )
    .unwrap();
    std::fs::write(
        root.join("feishu-schedule-settled-tabs.json"),
        json!([{
            "runID": "run-restored-1",
            "taskID": "task-restored-1",
            "rootMessageID": "om_old_root_1",
            "paneID": old_block_id,
            "outcome": "completed",
            "settledAt": t0.to_rfc3339(),
            "lastActivityAt": t0.to_rfc3339(),
            "missingSince": (t0 + chrono::Duration::minutes(10)).to_rfc3339()
        }])
        .to_string(),
    )
    .unwrap();

    let state = ServerState::new(root.clone(), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        owner_open_id: OWNER.into(),
        schedule: Some(json!({
            "default_target": "direct",
            "use_dedicated_workspace": true,
            "workspace_name": "Scheduled Tasks",
            "tab_idle_close_hours": 1.0
        })),
        ..FeishuConfigDto::default()
    });

    // Open a normal user workspace so the scheduled tab is not the only tab.
    let _main = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-i"] }));

    // Restore the renamed dedicated workspace and its tab using restored_from_session_id + restored_from_block_id.
    let restored = rpc(&state, "session.create", json!({
        "label": "Custom Dedicated Name",
        "cwd": root.to_string_lossy(),
        "command": ["/bin/sh", "-i"],
        "restored": true,
        "restored_from_session_id": old_session_id,
        "restored_from_block_id": old_block_id
    }));
    let new_session_id = restored["session_id"].as_str().unwrap().to_string();
    let new_block_id = restored["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Dedicated workspace status follows the restored session ID even when renamed.
    let defaults = feishu
        .handle_schedule_rpc("feishu.schedule.cli", &json!({ "subcommand": "schedule.defaults", "args": {} }))
        .await
        .unwrap();
    assert_eq!(defaults["defaults"]["dedicated_workspace_open"], json!(true), "{defaults}");
    assert_eq!(defaults["defaults"]["dedicated_workspace_id"], json!(new_session_id), "{defaults}");

    // Settled tab migrated to new_block_id and cleared missing_since while preserving t0.
    let rt = feishu.schedule_runtime().unwrap();
    let tabs = rt.engine.settled_tabs();
    assert_eq!(tabs.len(), 1);
    assert_eq!(tabs[0].pane_id, new_block_id);
    assert!(tabs[0].missing_since.is_none());
    assert_eq!(tabs[0].last_activity_at.timestamp(), t0.timestamp());

    // Terminal focus report (non-user input) and raw PTY output do NOT advance last_activity_at.
    let block_actor = state.get_block(&new_block_id).unwrap();
    block_actor.write_user_input(&state, b"\x1b[I").unwrap(); // focus-in report: not typed
    // Automated/raw write: not user input. `:` runs in the shell itself; another program would keep
    // the tab busy, which does count.
    block_actor.write_input(b": status redraw\n").unwrap();
    let tick_now = chrono::Utc::now() + chrono::Duration::seconds(2);
    rt.engine.evaluate_idle_tab_cleanup(Some(tick_now)).await;
    assert_eq!(rt.engine.settled_tabs().len(), 1);
    assert_eq!(rt.engine.settled_tabs()[0].last_activity_at.timestamp(), t0.timestamp());

    // Genuine user input via block.write DOES advance last_activity_at and prevents closing at t0 + 1h.
    let _ = rpc(&state, "block.write", json!({ "block_id": new_block_id, "data": ":\r" }));
    tokio::time::sleep(Duration::from_millis(100)).await;
    let after_input = chrono::Utc::now() + chrono::Duration::seconds(2);
    rt.engine.evaluate_idle_tab_cleanup(Some(after_input)).await;
    let moved_at = rt.engine.settled_tabs()[0].last_activity_at;
    assert!(moved_at > t0, "genuine user input must advance last_activity_at");

    // Still stays open before moved_at + 1h, then closes once moved_at + 1h passes.
    rt.engine.evaluate_idle_tab_cleanup(Some(moved_at + chrono::Duration::minutes(30))).await;
    assert!(state.get_block(&new_block_id).is_some());
    rt.engine.evaluate_idle_tab_cleanup(Some(moved_at + chrono::Duration::hours(1) + chrono::Duration::seconds(1))).await;
    assert!(state.get_block(&new_block_id).is_none(), "idle settled tab must close after 1h without genuine usage");
    assert!(rt.engine.settled_tabs().is_empty());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn settled_tab_with_busy_foreground_command_is_kept_while_idle_shell_closes() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = PathBuf::from(format!("/tmp/fg-schedbusy-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.clone(), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        owner_open_id: OWNER.into(),
        schedule: Some(json!({
            "default_target": "direct",
            "use_dedicated_workspace": true,
            "workspace_name": "Scheduled Tasks",
            "tab_idle_close_hours": 1.0
        })),
        ..FeishuConfigDto::default()
    });

    // Keep an unrelated user workspace open so scheduled tabs are eligible to close.
    let _main = rpc(&state, "session.create", json!({
        "label": "Work",
        "cwd": root.to_string_lossy(),
        "command": ["/bin/sh", "-i"]
    }));

    // 1. Continuous-output command (reviewer probe B).
    let loop_res = rpc(&state, "session.create", json!({
        "label": "Build Watch",
        "cwd": root.to_string_lossy(),
        "command": ["/bin/sh", "-c", "while :; do echo building...; sleep 0.2; done"]
    }));
    let loop_block = loop_res["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();

    // 2. Silent long-running command.
    let sleep_res = rpc(&state, "session.create", json!({
        "label": "Long Sleep",
        "cwd": root.to_string_lossy(),
        "command": ["/bin/sleep", "60"]
    }));
    let sleep_block = sleep_res["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();

    // 3. Stdin-blocking non-shell command (simulating an open editor / REPL).
    let cat_res = rpc(&state, "session.create", json!({
        "label": "Open Editor",
        "cwd": root.to_string_lossy(),
        "command": ["/bin/cat"]
    }));
    let cat_block = cat_res["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();

    // 4. Plain idle interactive shell sitting at its prompt.
    let shell_res = rpc(&state, "session.create", json!({
        "label": "Idle Shell",
        "cwd": root.to_string_lossy(),
        "command": ["/bin/sh", "-i"]
    }));
    let shell_block = shell_res["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();

    // Let spawned processes exec and the continuous-output loop produce output.
    tokio::time::sleep(std::time::Duration::from_millis(450)).await;

    let rt = feishu.schedule_runtime().unwrap();
    let t0 = chrono::Utc::now() - chrono::Duration::hours(2);
    for (run_id, task_id, block_id) in [
        ("run-loop", "task-loop", &loop_block),
        ("run-sleep", "task-sleep", &sleep_block),
        ("run-cat", "task-cat", &cat_block),
        ("run-shell", "task-shell", &shell_block),
    ] {
        rt.engine.track_settled_tab(fugue_feishu::schedule::model::ScheduleSettledTab::new(
            run_id,
            task_id,
            None,
            block_id,
            fugue_feishu::schedule::model::RunOutcome::Completed,
            t0,
            Some(t0),
            None,
        ));
    }

    let now = chrono::Utc::now() + chrono::Duration::hours(2);
    rt.engine.evaluate_idle_tab_cleanup(Some(now)).await;

    assert!(
        state.get_block(&loop_block).is_some(),
        "tab running a continuous-output command must stay open past idle hours"
    );
    assert!(
        state.get_block(&sleep_block).is_some(),
        "tab running a silent long command (sleep) must stay open past idle hours"
    );
    assert!(
        state.get_block(&cat_block).is_some(),
        "tab running a non-shell interactive command must stay open past idle hours"
    );
    assert!(
        state.get_block(&shell_block).is_none(),
        "idle interactive shell tab must still close past idle hours"
    );

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
