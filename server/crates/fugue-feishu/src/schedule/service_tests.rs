//! The scheduler inside the server (`service.rs`) over a fake server and a recording messenger:
//! what a run launches, what it posts, the blocks it owns, the probe, tab cleanup, alerts and
//! the app's one-time hand-over. Nothing here reaches Feishu.

use super::service::{abbreviate_home, expand_user_path, is_group_chat_unavailable, ScheduleMessenger};
use crate::FeishuService;
use anyhow::{anyhow, Result};
use fugue_conversations::ServerBridge;
use fugue_protocol::{
    BlockActivity, BlockSnapshot, FeishuConfigDto, LayoutNode, Phase, SessionSnapshot, WindowSnapshot,
};
use fugue_schedules::host::ScheduleHost;
use fugue_schedules::model::{AgentActivityState, PaneActivityProbeResult, RunOutcome};
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::broadcast;

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const GROUP: &str = "oc_5ad11d72b830411d72b836c20";

#[derive(Default)]
struct FakeServer {
    sessions: Mutex<Vec<SessionSnapshot>>,
    launches: Mutex<Vec<Value>>,
    closed_windows: Mutex<Vec<String>>,
    user_input_ms: Mutex<std::collections::HashMap<String, i64>>,
    restored_at_ms: Mutex<std::collections::HashMap<String, i64>>,
    next: Mutex<u32>,
}

fn block(id: &str, window: &str, session: &str) -> BlockSnapshot {
    BlockSnapshot {
        block_id: id.to_string(),
        window_id: window.to_string(),
        session_id: session.to_string(),
        title: String::new(),
        label: None,
        program_name: "zsh".to_string(),
        cwd: "/tmp".to_string(),
        cols: 80,
        rows: 24,
        cell_width: 8,
        cell_height: 16,
        pid: 1,
        foreground_group: 1,
        starting: false,
        exited: None,
        output_seq: 0,
        statuses: Default::default(),
        activity: None,
        agent: None,
        agent_title: None,
        agent_command: None,
        own_account: false,
    }
}

fn window(window_id: &str, session_id: &str, blocks: Vec<BlockSnapshot>) -> WindowSnapshot {
    WindowSnapshot {
        window_id: window_id.to_string(),
        session_id: session_id.to_string(),
        label: String::new(),
        focused_block_id: blocks[0].block_id.clone(),
        layout: LayoutNode::Terminal { block_id: blocks[0].block_id.clone() },
        floating: Vec::new(),
        zoomed_block_id: None,
        blocks,
        activity: None,
        muted: false,
        recent_focus: Vec::new(),
    }
}

impl FakeServer {
    fn add_session(&self, session_id: &str, label: &str) -> String {
        let block_id = format!("block:{}", session_id.trim_start_matches("session:"));
        let window_id = format!("window:{}", session_id.trim_start_matches("session:"));
        self.sessions.lock().push(SessionSnapshot {
            session_id: session_id.to_string(),
            label: label.to_string(),
            cwd: "/tmp".into(),
            active_window_id: Some(window_id.clone()),
            revision: 0,
            windows: vec![window(&window_id, session_id, vec![block(&block_id, &window_id, session_id)])],
        });
        block_id
    }

    fn update_block(&self, block_id: &str, change: impl Fn(&mut BlockSnapshot)) {
        for s in self.sessions.lock().iter_mut() {
            for w in s.windows.iter_mut() {
                for b in w.blocks.iter_mut() {
                    if b.block_id == block_id {
                        change(b);
                    }
                }
            }
        }
    }
}

impl ServerBridge for FakeServer {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        self.sessions.lock().clone()
    }
    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
        self.sessions
            .lock()
            .iter()
            .flat_map(|s| s.windows.iter().flat_map(|w| w.blocks.iter()))
            .find(|b| b.block_id == block_id)
            .cloned()
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> Result<BlockSnapshot> {
        Err(anyhow!("not here"))
    }
    fn write_block(&self, _: &str, _: &[u8]) -> Result<()> {
        Ok(())
    }
    fn block_last_user_input_ms(&self, block_id: &str) -> Option<i64> {
        self.user_input_ms.lock().get(block_id).copied()
    }
    fn block_restored_at_ms(&self, block_id: &str) -> Option<i64> {
        self.restored_at_ms.lock().get(block_id).copied()
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> Result<()> {
        Ok(())
    }
    fn capture_plain(&self, _: &str, _: bool) -> Result<String> {
        Ok(String::new())
    }
    fn capture_viewport(&self, _: &str, _: bool) -> Result<String> {
        Ok(String::new())
    }
    fn capture_vt(&self, _: &str) -> Result<Vec<u8>> {
        Ok(Vec::new())
    }
    fn subscribe_raw_output(&self, _: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
        Err(anyhow!("not here"))
    }
    fn close_window(&self, window_id: &str) -> Result<()> {
        self.closed_windows.lock().push(window_id.to_string());
        for s in self.sessions.lock().iter_mut() {
            s.windows.retain(|w| w.window_id != window_id);
        }
        Ok(())
    }
    fn launch_agent(&self, params: &Value) -> Result<Value> {
        self.launches.lock().push(params.clone());
        let n = {
            let mut next = self.next.lock();
            *next += 1;
            *next
        };
        let block_id = format!("block:RUN-{n}");
        let window_id = format!("window:RUN-{n}");
        let session_id = match params["target"].as_str() {
            Some("new_session") => {
                let sid = format!("session:RUN-{n}");
                self.sessions.lock().push(SessionSnapshot {
                    session_id: sid.clone(),
                    label: params["session_label"].as_str().unwrap_or("").to_string(),
                    cwd: "/tmp".into(),
                    active_window_id: Some(window_id.clone()),
                    revision: 0,
                    windows: vec![window(&window_id, &sid, vec![block(&block_id, &window_id, &sid)])],
                });
                sid
            }
            _ => {
                let sid = params["target"]["session_id"].as_str().unwrap().to_string();
                let mut sessions = self.sessions.lock();
                let session = sessions.iter_mut().find(|s| s.session_id == sid).ok_or_else(|| anyhow!("no session"))?;
                session.windows.push(window(&window_id, &sid, vec![block(&block_id, &window_id, &sid)]));
                sid
            }
        };
        Ok(json!({ "block_id": block_id, "window_id": window_id, "session_id": session_id, "command_line": "stub" }))
    }
}

#[derive(Default)]
struct Recorder {
    posts: Mutex<Vec<(String, String, Value)>>,
    replies: Mutex<Vec<(String, Value)>>,
    /// Posts to these receive ids fail as Feishu answers for a group the bot left.
    unavailable: Mutex<Vec<String>>,
}

impl ScheduleMessenger for Recorder {
    fn post_card<'a>(&'a self, _cfg: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            if self.unavailable.lock().iter().any(|r| r == receive_id) {
                return Err(anyhow!("Feishu API error (http=400, code=230002): Bot/User can NOT be out of the chat."));
            }
            let mut posts = self.posts.lock();
            posts.push((receive_id.to_string(), receive_id_type.to_string(), card.clone()));
            Ok(format!("om_post_{}", posts.len()))
        })
    }
    fn reply_card_in_thread<'a>(&'a self, _cfg: &'a FeishuConfigDto, root: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            let mut replies = self.replies.lock();
            replies.push((root.to_string(), card.clone()));
            Ok(format!("om_reply_{}", replies.len()))
        })
    }
}

struct Fixture {
    service: Arc<FeishuService>,
    server: Arc<FakeServer>,
    recorder: Arc<Recorder>,
    dir: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn fixture(schedule: Value) -> Fixture {
    let dir = std::env::temp_dir().join(format!("fugue-sched-svc-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).unwrap();
    let server = Arc::new(FakeServer::default());
    let service = FeishuService::new(dir.clone(), Arc::clone(&server) as Arc<dyn ServerBridge>);
    service.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        schedule: Some(schedule),
        ..FeishuConfigDto::default()
    });
    let recorder = Arc::new(Recorder::default());
    service
        .schedule_runtime()
        .unwrap()
        .host
        .set_messenger(Arc::clone(&recorder) as Arc<dyn ScheduleMessenger>);
    Fixture { service, server, recorder, dir }
}

async fn rpc(fx: &Fixture, method: &str, params: Value) -> Result<Value> {
    fx.service.handle_schedule_rpc(method, &params).await
}

fn cron_daily() -> Value {
    json!({"cron": {"expression": "0 9 * * *", "timeZoneID": "Asia/Shanghai"}})
}

#[tokio::test]
async fn a_reminder_task_posts_its_card_to_the_owner_and_completes() {
    let fx = fixture(json!({}));
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Stand-up", "trigger": cron_daily(), "prompt": "Time for stand-up", "deliveryMode": "notifyOnly", "target": "direct"
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("completed"));
    let posts = fx.recorder.posts.lock().clone();
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].0, OWNER);
    assert_eq!(posts[0].1, "open_id");
    let card = serde_json::to_string(&posts[0].2).unwrap();
    assert!(card.contains("Time for stand-up"), "{card}");
    assert!(fx.server.launches.lock().is_empty(), "a reminder starts no agent");
}

#[tokio::test]
async fn an_agent_task_starts_in_a_new_tab_and_posts_its_topic() {
    let fx = fixture(json!({"default_target": "direct"}));
    fx.server.add_session("session:MAIN", "Work");
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Nightly", "trigger": cron_daily(), "prompt": "Run the suite", "agent": "codex",
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "model": "gpt-5.2", "target": GROUP
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("dispatched"), "{run}");

    let launches = fx.server.launches.lock().clone();
    assert_eq!(launches.len(), 1);
    let launch = &launches[0];
    assert_eq!(launch["agent"], json!("codex"));
    assert_eq!(launch["model"], json!("gpt-5.2"));
    assert_eq!(launch["label"], json!("⏰ Nightly"));
    assert_eq!(launch["prompt"], json!("Run the suite"));
    assert_eq!(launch["env"]["TZ"], json!("Asia/Shanghai"), "the task's time zone reaches the agent");
    assert_eq!(launch["target"]["kind"], json!("new_window"));
    assert_eq!(launch["target"]["session_id"], json!("session:MAIN"));
    assert!(launch.get("agent_command").is_none(), "nothing of a command the task does not have");

    let posts = fx.recorder.posts.lock().clone();
    assert_eq!(posts.len(), 1, "the topic root goes to the task's group");
    assert_eq!(posts[0].0, GROUP);
    assert_eq!(posts[0].1, "chat_id");
    let replies = fx.recorder.replies.lock().clone();
    assert!(replies.is_empty(), "the run's output streams as segment cards once it prints (bridge::sync)");

    let block = run["run"]["paneID"].as_str().unwrap().to_string();
    assert_eq!(block, "block:RUN-1");
    let status = fx.service.status();
    assert!(status.server_owned_blocks.contains(&block), "the app must not open a topic for it");
    let binding = status.active_bindings.iter().find(|b| b.block_id == block).unwrap();
    assert_eq!(binding.root_message_id, "om_post_1");
    assert_eq!(binding.card_message_id, None);
    assert_eq!(binding.chat_id, GROUP);
}

#[tokio::test]
async fn a_silent_task_posts_nothing_and_its_block_is_still_the_servers() {
    let fx = fixture(json!({"use_dedicated_workspace": true, "workspace_name": "Scheduled Tasks"}));
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Quiet", "trigger": cron_daily(), "prompt": "Check the inbox", "silent": true,
        "workingDirectory": std::env::temp_dir().to_string_lossy()
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("dispatched"));
    assert!(fx.recorder.posts.lock().is_empty());
    let launch = fx.server.launches.lock()[0].clone();
    assert_eq!(launch["target"], json!("new_session"), "the dedicated workspace is made on first use");
    assert_eq!(launch["session_label"], json!("Scheduled Tasks"));
    assert_eq!(launch["focus"], json!(false));
    // The silent preamble, in English whatever the UI language, then the task's own prompt.
    assert_eq!(
        launch["prompt"],
        json!("This is a silent run: do not send progress messages. Use `fugue feishu send` to send a message only when the notification condition stated in the task is met.\n\nCheck the inbox")
    );
    let block = run["run"]["paneID"].as_str().unwrap().to_string();
    assert!(fx.service.status().server_owned_blocks.contains(&block));

    // The next run reuses the dedicated workspace.
    let _ = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    let launches = fx.server.launches.lock().clone();
    // The first run is still active: the second one is skipped as an overlap, so launch again
    // only after the first block is gone.
    assert_eq!(launches.len(), 1);
    let state = rpc(&fx, "feishu.schedule.state", json!({})).await.unwrap();
    assert_eq!(state["dedicated_workspace_session_id"], json!("session:RUN-1"));
}

#[tokio::test]
async fn a_missing_directory_fails_the_run() {
    let fx = fixture(json!({}));
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Nowhere", "trigger": cron_daily(), "prompt": "x", "workingDirectory": "/definitely/not/here"
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("failed"));
    assert!(run["run"]["detail"].as_str().unwrap().contains("/definitely/not/here"));
    assert!(fx.server.launches.lock().is_empty());
}

#[tokio::test]
async fn the_probe_follows_the_blocks_agent_and_activity() {
    let fx = fixture(json!({}));
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Probe", "trigger": cron_daily(), "prompt": "x", "silent": true,
        "workingDirectory": std::env::temp_dir().to_string_lossy()
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    fx.server.add_session("session:MAIN", "Work");
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    let block = run["run"]["paneID"].as_str().unwrap().to_string();
    let host = Arc::clone(&fx.service.schedule_runtime().unwrap().host);

    assert_eq!(host.probe_pane(&block), PaneActivityProbeResult::AwaitingAgent);
    fx.server.update_block(&block, |b| {
        b.agent = Some("claude".into());
        b.activity = Some(activity(Phase::Working));
    });
    assert_eq!(host.probe_pane(&block), PaneActivityProbeResult::Activity(AgentActivityState::Working));
    fx.server.update_block(&block, |b| b.activity = Some(activity(Phase::Done)));
    assert_eq!(host.probe_pane(&block), PaneActivityProbeResult::Finished);
    fx.server.update_block(&block, |b| b.activity = Some(BlockActivity { turn: 0, ..activity(Phase::Done) }));
    assert_eq!(host.probe_pane(&block), PaneActivityProbeResult::Activity(AgentActivityState::Done), "of no turn");
    fx.server.update_block(&block, |b| {
        b.agent = None;
        b.activity = Some(activity(Phase::Idle));
    });
    assert_eq!(host.probe_pane(&block), PaneActivityProbeResult::Activity(AgentActivityState::Exited));
    fx.server.update_block(&block, |b| b.exited = Some(0));
    assert!(matches!(host.probe_pane(&block), PaneActivityProbeResult::Unavailable { .. }));
    assert!(matches!(host.probe_pane("block:NOPE"), PaneActivityProbeResult::Unavailable { .. }));
}

fn activity(phase: Phase) -> BlockActivity {
    let mut a = BlockActivity::idle(0);
    a.phase = phase;
    a.source = fugue_protocol::Source::Native;
    a.turn = 1;
    a
}

#[tokio::test]
async fn an_idle_tab_closes_only_when_it_is_alone_in_its_tab_and_others_exist() {
    let fx = fixture(json!({}));
    let main = fx.server.add_session("session:MAIN", "Work");
    let host = Arc::clone(&fx.service.schedule_runtime().unwrap().host);
    assert!(!host.close_tab(&main).await, "the only tab never closes");
    fx.server.add_session("session:OTHER", "Other");
    fx.server.update_block(&main, |b| b.activity = Some(activity(Phase::Working)));
    assert!(!host.close_tab(&main).await, "a working tab stays");
    fx.server.update_block(&main, |b| b.activity = Some(activity(Phase::Done)));
    let snapshot = host.inspect_tab(&main).unwrap();
    assert_eq!(snapshot.pane_count_in_tab, 1);
    assert_eq!(snapshot.activity_state, Some(AgentActivityState::Done));
    assert!(host.close_tab(&main).await);
    assert_eq!(fx.server.closed_windows.lock().clone(), vec!["window:MAIN".to_string()]);
    assert!(host.inspect_tab(&main).is_none());
}

#[tokio::test]
async fn an_alert_for_a_group_the_bot_left_goes_to_the_owner() {
    let fx = fixture(json!({}));
    fx.recorder.unavailable.lock().push(GROUP.into());
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Failing", "trigger": cron_daily(), "prompt": "x", "target": GROUP, "workingDirectory": "/definitely/not/here"
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    // The default threshold is 3 failures in a row.
    for _ in 0..3 {
        let _ = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    }
    let posts = fx.recorder.posts.lock().clone();
    assert_eq!(posts.len(), 1, "one failure alert: {posts:?}");
    assert_eq!(posts[0].0, OWNER, "the group refused it, so the owner gets it");
    let card = serde_json::to_string(&posts[0].2).unwrap();
    assert!(card.contains("Failing"));
}

#[tokio::test]
async fn the_apps_tasks_are_taken_once_with_their_panes_mapped() {
    let fx = fixture(json!({}));
    fx.server.add_session("session:MAIN", "Work");
    let app_task = json!({
        "id": "6F1C2B8E-0A4C-4F3D-9A0E-2E6E3C9F7A11", "name": "Imported", "state": "active",
        "trigger": {"interval": {"minutes": 30}}, "prompt": "hello", "createdAt": "2026-12-01T01:00:00Z",
        "updatedAt": "2026-12-01T01:00:00Z"
    });
    let pane = "0C7B2C44-9B0D-4C9B-8B87-7A5D0C1E2F33";
    let payload = json!({
        "tasks": [app_task],
        "runs": [{"id": "r1", "taskID": "6F1C2B8E-0A4C-4F3D-9A0E-2E6E3C9F7A11", "taskName": "Imported",
                  "startedAt": "2026-12-01T01:00:00Z", "finishedAt": "2026-12-01T01:00:01Z",
                  "triggerKind": "scheduled", "outcome": "dispatched", "paneID": pane}],
        "active_runs": [{"runID": "r1", "taskID": "6F1C2B8E-0A4C-4F3D-9A0E-2E6E3C9F7A11", "taskName": "Imported",
                         "paneID": pane, "startedAt": "2026-12-01T01:00:00Z"}],
        "settled_tabs": [],
        "calendar_state": {},
        "pane_blocks": { pane: "block:MAIN" },
        "custom_calendars": "{\"calendars\":{}}",
        "dedicated_workspace_session_id": "session:MAIN"
    });
    let reply = rpc(&fx, "feishu.schedule.import", payload.clone()).await.unwrap();
    assert_eq!(reply["imported"], json!(true), "{reply}");
    let state = rpc(&fx, "feishu.schedule.state", json!({})).await.unwrap();
    assert_eq!(state["tasks"][0]["id"], json!("6F1C2B8E-0A4C-4F3D-9A0E-2E6E3C9F7A11"));
    assert_eq!(state["runs"][0]["paneID"], json!("block:MAIN"));
    assert_eq!(state["dedicated_workspace_session_id"], json!("session:MAIN"));
    let rt = fx.service.schedule_runtime().unwrap();
    assert_eq!(rt.engine.active_runs()[0].pane_id.as_deref(), Some("block:MAIN"));
    assert!(fx.dir.join("feishu-work-calendars.json").exists());
    assert!(fx.service.status().server_owned_blocks.contains(&"block:MAIN".to_string()));

    let again = rpc(&fx, "feishu.schedule.import", payload).await.unwrap();
    assert_eq!(again["imported"], json!(false), "the server's own data wins");
}

#[tokio::test]
async fn updates_take_the_apps_patch_shape() {
    let fx = fixture(json!({}));
    let added = rpc(&fx, "feishu.schedule.add", json!({"name": "Patch me", "trigger": cron_daily(), "prompt": "x"})).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    let updated = rpc(&fx, "feishu.schedule.update", json!({"id": id, "patch": {
        "name": "Patched", "precondition": {"set": {"script": "exit 0", "enabled": false}},
        "tabIdleCloseHours": {"set": 1.5}, "missedAlert": false
    }})).await.unwrap();
    assert_eq!(updated["task"]["name"], json!("Patched"));
    assert_eq!(updated["task"]["precondition"], json!({"script": "exit 0", "enabled": false}));
    assert_eq!(updated["task"]["tabIdleCloseHours"], json!(1.5));
    assert_eq!(updated["task"]["missedAlert"], json!(false));
    let cleared = rpc(&fx, "feishu.schedule.update", json!({"id": "Patched", "patch": {
        "precondition": "clear", "tabIdleCloseHours": "clear"
    }})).await.unwrap();
    assert!(cleared["task"].get("precondition").is_none());
    assert!(cleared["task"].get("tabIdleCloseHours").is_none());
    let paused = rpc(&fx, "feishu.schedule.pause", json!({"id": id})).await.unwrap();
    assert_eq!(paused["task"]["state"], json!("paused"));
    let deleted = rpc(&fx, "feishu.schedule.delete", json!({"id": id})).await.unwrap();
    assert_eq!(deleted["task"]["id"], json!(id));
    assert!(rpc(&fx, "feishu.schedule.update", json!({"id": id, "patch": {"name": "x"}})).await.is_err());
}

/// The settings page saves every field it shows, and the agent command is not one of them.
#[tokio::test]
async fn an_edit_in_the_settings_keeps_the_agent_command_and_the_launch_gets_it() {
    let fx = fixture(json!({"default_target": "direct"}));
    fx.server.add_session("session:MAIN", "Work");
    let cwd = std::env::temp_dir().to_string_lossy().to_string();
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Own", "trigger": cron_daily(), "prompt": "x", "agent": "claude", "agentCommand": "claude-work --profile team", "workingDirectory": cwd
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    assert_eq!(added["task"]["agentCommand"], json!("claude-work --profile team"));
    let edited = rpc(&fx, "feishu.schedule.update", json!({"id": id, "patch": {
        "name": "Own, edited", "prompt": "y", "agent": "claude", "workingDirectory": cwd, "trigger": cron_daily(), "target": "inherit",
        "deliveryMode": "launchAgent", "silent": false, "missedAlert": true, "model": "team model/v2", "effort": "", "calendarID": "",
        "calendarDayType": "workday", "titleTemplate": ""
    }})).await.unwrap();
    assert_eq!(edited["task"]["name"], json!("Own, edited"));
    assert_eq!(edited["task"]["agentCommand"], json!("claude-work --profile team"));

    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("dispatched"), "{run}");
    let launch = fx.server.launches.lock()[0].clone();
    assert_eq!(launch["agent"], json!("claude"));
    assert_eq!(launch["agent_command"], json!("claude-work --profile team"));
    assert_eq!(launch["model"], json!("team model/v2"));
}

#[test]
fn group_errors_and_paths() {
    assert!(is_group_chat_unavailable("Feishu API error (http=400, code=232011): x") == false);
    assert!(is_group_chat_unavailable("Feishu API error (http=400, code=230002): x"));
    assert!(is_group_chat_unavailable("bot is NOT in chat"));
    assert_eq!(expand_user_path("~", "/home/me"), "/home/me");
    assert_eq!(PathBuf::from(expand_user_path("~/src", "/home/me")), PathBuf::from("/home/me/src"));
    assert_eq!(expand_user_path("/abs", "/home/me"), "/abs");
    assert_eq!(abbreviate_home("/home/me/src", "/home/me"), "~/src");
    assert_eq!(abbreviate_home("/home/meet", "/home/me"), "/home/meet");
    let _ = RunOutcome::Completed;
}

/// A direct message as Feishu's long connection delivers it.
fn dm_payload(event_id: &str, message_id: &str, sender: &str, text: &str) -> Value {
    json!({
        "schema": "2.0",
        "header": {"event_id": event_id, "token": "", "create_time": "1765162355000",
                   "event_type": "im.message.receive_v1", "tenant_key": "t", "app_id": "cli_test"},
        "event": {
            "sender": {"sender_id": {"open_id": sender}, "sender_type": "user", "tenant_key": "t"},
            "message": {
                "message_id": message_id, "root_id": "", "parent_id": "", "create_time": "1765162355000",
                "chat_id": "oc_dm_chat", "chat_type": "p2p", "message_type": "text",
                "content": json!({"text": text}).to_string(), "mentions": []
            }
        }
    })
}

#[tokio::test]
async fn the_owners_schedule_command_is_the_servers_even_with_the_app_connected() {
    let fx = fixture(json!({}));
    rpc(&fx, "feishu.schedule.add", json!({"name": "Listed", "trigger": cron_daily(), "prompt": "x"})).await.unwrap();
    let (tx, mut app) = tokio::sync::mpsc::channel(16);
    fx.service.subscribe_app_inbound(77, tx);

    let payload = dm_payload("ev_sched_1", "om_sched_1", OWNER, "/schedule list");
    fx.service.handle_inbound_payload(payload.to_string().as_bytes()).await;
    assert!(app.try_recv().is_err(), "the app is never offered /schedule");
    let posts = fx.recorder.posts.lock().clone();
    assert_eq!(posts.len(), 1, "one list card");
    assert_eq!(posts[0].0, "oc_dm_chat");
    assert_eq!(posts[0].1, "chat_id");
    assert!(serde_json::to_string(&posts[0].2).unwrap().contains("Listed"));

    // In a group whose messages need no @mention the command needs none either.
    let mut in_group = dm_payload("ev_sched_3", "om_sched_3", OWNER, "/schedule list");
    in_group["event"]["message"]["chat_type"] = json!("group");
    in_group["event"]["message"]["chat_id"] = json!("oc_team");
    fx.service.handle_inbound_payload(in_group.to_string().as_bytes()).await;
    assert!(app.try_recv().is_err(), "the app is never offered /schedule");
    let posts = fx.recorder.posts.lock().clone();
    assert_eq!(posts.len(), 2, "one more list card");

    // Someone else's `/schedule` is not the scheduler's: it goes the usual way (to the app).
    let stranger = dm_payload("ev_sched_2", "om_sched_2", "ou_stranger", "/schedule delete Listed");
    let handled = tokio::spawn({
        let service = Arc::clone(&fx.service);
        async move { service.handle_inbound_payload(stranger.to_string().as_bytes()).await }
    });
    let offered = tokio::time::timeout(std::time::Duration::from_secs(2), app.recv()).await;
    assert!(matches!(offered, Ok(Some(_))), "the stranger's message is offered to the app");
    handled.abort();
    assert_eq!(fx.recorder.posts.lock().len(), 2);
    assert!(fx.service.schedule_runtime().unwrap().engine.find_task("Listed").is_some());
}

#[tokio::test]
async fn schedule_lists_name_the_groups_the_bot_knows() {
    let fx = fixture(json!({ "default_target": "direct" }));
    fx.service.set_discovered_chats(vec![crate::im::FeishuDiscoveredChat {
        chat_id: "oc_daily_digest_group".into(),
        name: "晨报专用群".into(),
        chat_mode: "group".into(),
    }]);
    rpc(&fx, "feishu.schedule.add", json!({
        "name": "Digest", "trigger": cron_daily(), "agent": "claude", "workingDirectory": "~",
        "prompt": "x", "target": "oc_daily_digest_group"
    }))
    .await
    .unwrap();
    let msg = crate::inbound::FeishuInboundMessage {
        message_id: "om_list".into(),
        chat_id: "oc_dm".into(),
        chat_type: "p2p".into(),
        sender_open_id: OWNER.into(),
        sender_type: "user".into(),
        message_type: "text".into(),
        text: "/schedule list".into(),
        ..Default::default()
    };
    fx.service.handle_schedule_message(msg, "list".into()).await;
    let posted = serde_json::to_string(&fx.recorder.posts.lock().clone()).unwrap();
    assert!(posted.contains("晨报专用群"), "the group shows by its name: {posted}");
}

/// `materializeSilentScheduledTopic`: a silent run posts no topic until its agent first sends
/// to it with `fugue feishu send`; then the topic is posted, bound, and the message goes in it.
#[tokio::test]
async fn a_silent_runs_first_send_posts_its_topic_and_goes_inside_it() {
    let fx = fixture(json!({"default_target": "direct"}));
    fx.server.add_session("session:MAIN", "Work");
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Quiet", "trigger": cron_daily(), "prompt": "Check the inbox", "silent": true,
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "target": "direct"
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    let block = run["run"]["paneID"].as_str().unwrap().to_string();
    assert!(fx.recorder.posts.lock().is_empty());
    let feishu = crate::bridge::messenger::RecordingMessenger::new();
    fx.service.set_messenger(feishu.clone());

    // A top-level send does not open the topic.
    let top = fx.service.handle_feishu_cli("send", &json!({"text": "fyi", "top_level": true}), Some(&block)).await.unwrap();
    assert_eq!(top["delivery"], json!("top_level"));
    assert!(fx.recorder.posts.lock().is_empty());

    let sent = fx.service.handle_feishu_cli("send", &json!({"text": "Inbox: 3 new"}), Some(&block)).await.unwrap();
    let posts = fx.recorder.posts.lock().clone();
    assert_eq!(posts.len(), 1, "the topic root, once");
    assert_eq!(posts[0].0, OWNER);
    assert!(serde_json::to_string(&posts[0].2).unwrap().contains("Quiet"));
    assert_eq!(sent["delivery"], json!("thread"));
    assert_eq!(sent["reply_to"], json!("om_post_1"));
    let status = fx.service.status();
    let binding = status.active_bindings.iter().find(|b| b.block_id == block).expect("bound");
    assert_eq!(binding.root_message_id, "om_post_1");
    assert!(status.server_owned_blocks.contains(&block));
    let runs = rpc(&fx, "feishu.schedule.state", json!({})).await.unwrap();
    assert_eq!(runs["runs"][0]["messageID"], json!("om_post_1"), "{runs}");

    let again = fx.service.handle_feishu_cli("send", &json!({"text": "more"}), Some(&block)).await.unwrap();
    assert_eq!(again["reply_to"], json!("om_post_1"));
    assert_eq!(fx.recorder.posts.lock().len(), 1);
}

#[tokio::test]
async fn failed_topic_card_closes_empty_tab_and_tracks_started_agent_tab() {
    let fx = fixture(json!({"default_target": "direct", "tab_idle_close_hours": 2.0}));
    fx.server.add_session("session:MAIN", "Work");
    fx.recorder.unavailable.lock().push(OWNER.to_string());
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Brief", "trigger": cron_daily(), "prompt": "Summarize",
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "target": "direct"
    })).await.unwrap();
    let id = added["task"]["id"].as_str().unwrap().to_string();

    // Case 1: empty shell (agent has not started) when topic card fails -> close the leaked tab.
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("failed"));
    assert_eq!(fx.server.closed_windows.lock().len(), 1, "failed dispatch with no started agent must close its newly opened tab");
    assert!(run["run"]["paneID"].is_null(), "closed failed tab should not linger as an open paneID");
    assert!(fx.service.schedule_runtime().unwrap().engine.settled_tabs().is_empty());

    // Case 2: if a failed dispatch already has a running/started agent, keep the tab and track it in settled_tabs.
    // Simulate a started agent during dispatch by failing post_card after launch_agent when the block already runs claude.
    struct StartedAgentMessenger {
        server: Arc<FakeServer>,
    }
    impl ScheduleMessenger for StartedAgentMessenger {
        fn post_card<'a>(&'a self, _cfg: &'a FeishuConfigDto, _receive_id: &'a str, _receive_id_type: &'a str, _card: &'a Value)
            -> BoxFuture<'a, Result<String>> {
            let server = Arc::clone(&self.server);
            Box::pin(async move {
                // Before the card request fails (e.g. network timeout), the agent has already started in the new block.
                for s in server.sessions.lock().iter_mut() {
                    for w in s.windows.iter_mut() {
                        for b in w.blocks.iter_mut() {
                            if b.block_id.starts_with("block:RUN-") {
                                b.agent = Some("claude".into());
                                b.program_name = "claude".into();
                                b.activity = Some(activity(Phase::Working));
                            }
                        }
                    }
                }
                Err(anyhow!("network timeout"))
            })
        }
        fn reply_card_in_thread<'a>(&'a self, _cfg: &'a FeishuConfigDto, _root: &'a str, _card: &'a Value)
            -> BoxFuture<'a, Result<String>> {
            Box::pin(async { Err(anyhow!("network timeout")) })
        }
    }
    fx.service.schedule_runtime().unwrap().host.set_messenger(Arc::new(StartedAgentMessenger {
        server: Arc::clone(&fx.server),
    }));
    let before_closed = fx.server.closed_windows.lock().len();
    let run2 = rpc(&fx, "feishu.schedule.run", json!({"id": id})).await.unwrap();
    assert_eq!(run2["run"]["outcome"], json!("failed"));
    assert_eq!(fx.server.closed_windows.lock().len(), before_closed, "must NOT close a tab whose agent already started");
    let kept_pane = run2["run"]["paneID"].as_str().expect("kept paneID").to_string();
    let settled = fx.service.schedule_runtime().unwrap().engine.settled_tabs();
    assert_eq!(settled.len(), 1, "kept failed-dispatch tab must enter settled_tabs for idle auto-close");
    assert_eq!(settled[0].pane_id, kept_pane);
}

#[tokio::test]
async fn idle_timer_ignores_status_bar_output_ticks_and_keeps_busy_or_followed_up_tabs_open() {
    let fx = fixture(json!({"default_target": "direct", "tab_idle_close_hours": 1.0}));
    fx.server.add_session("session:MAIN", "Work");
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Digest", "trigger": cron_daily(), "prompt": "Summarize",
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "target": "direct"
    })).await.unwrap();
    let task_id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": task_id})).await.unwrap();
    let block_id = run["run"]["paneID"].as_str().unwrap().to_string();
    let rt = fx.service.schedule_runtime().unwrap();

    // Agent works and settles 30 minutes ago (within the 1h idle window).
    let t_now = chrono::DateTime::from_timestamp_millis(chrono::Utc::now().timestamp_millis()).unwrap();
    let t0 = t_now - chrono::Duration::minutes(30);
    fx.server.update_block(&block_id, |b| {
        b.agent = Some("claude".into());
        b.program_name = "claude".into();
        let mut act = activity(Phase::Working);
        act.turn = 1;
        act.since_ms = t0.timestamp_millis();
        b.activity = Some(act);
    });
    rt.engine.evaluate_active_runs(Some(t0)).await;
    fx.server.update_block(&block_id, |b| {
        let mut act = activity(Phase::Done);
        act.turn = 1;
        act.since_ms = t0.timestamp_millis();
        b.activity = Some(act);
    });
    rt.engine.evaluate_active_runs(Some(t0)).await;
    assert_eq!(rt.engine.settled_tabs().len(), 1);
    assert_eq!(rt.engine.settled_tabs()[0].last_activity_at, t0);

    // 1. Status-bar / redraw PTY output advances output_seq while phase is Idle(turn=0) ->
    // MUST NOT advance last_activity_at.
    let t_tick = t_now + chrono::Duration::seconds(2);
    fx.server.update_block(&block_id, |b| {
        b.output_seq = 500;
        let mut act = activity(Phase::Idle);
        act.turn = 0;
        act.since_ms = t_now.timestamp_millis();
        b.activity = Some(act);
    });
    rt.engine.evaluate_idle_tab_cleanup(Some(t_tick)).await;
    assert_eq!(rt.engine.settled_tabs().len(), 1);
    assert_eq!(
        rt.engine.settled_tabs()[0].last_activity_at,
        t0,
        "status-bar output ticks and idle turn=0 must not advance last_activity_at"
    );

    // 2. While the agent is actively working (e.g. a new turn), the tab MUST stay open even past t0 + 1h.
    let t_busy = t0 + chrono::Duration::hours(2);
    fx.server.update_block(&block_id, |b| {
        let mut act = activity(Phase::Working);
        act.turn = 2;
        act.since_ms = t_tick.timestamp_millis();
        b.activity = Some(act);
    });
    rt.engine.evaluate_idle_tab_cleanup(Some(t_busy)).await;
    assert!(fx.server.closed_windows.lock().is_empty(), "a busy tab must never be closed");
    assert_eq!(rt.engine.settled_tabs().len(), 1);

    // 3. When the new turn finishes at t_turn_done, baseline advances to t_turn_done.
    let t_turn_done = t_busy + chrono::Duration::minutes(10);
    fx.server.update_block(&block_id, |b| {
        let mut act = activity(Phase::Done);
        act.turn = 2;
        act.since_ms = t_turn_done.timestamp_millis();
        b.activity = Some(act);
    });
    rt.engine.evaluate_idle_tab_cleanup(Some(t_turn_done + chrono::Duration::minutes(5))).await;
    assert!(fx.server.closed_windows.lock().is_empty());
    assert_eq!(rt.engine.settled_tabs()[0].last_activity_at, t_turn_done);

    // 4. Genuine user input / Feishu follow-up resets idle timer and keeps the tab open.
    let t_followup = t_turn_done + chrono::Duration::minutes(50);
    fx.server.user_input_ms.lock().insert(block_id.clone(), t_followup.timestamp_millis());
    rt.engine.evaluate_idle_tab_cleanup(Some(t_turn_done + chrono::Duration::hours(1) + chrono::Duration::seconds(5))).await;
    assert!(fx.server.closed_windows.lock().is_empty(), "recently followed-up tab must stay open");
    assert_eq!(rt.engine.settled_tabs()[0].last_activity_at, t_followup);

    // 5. After another 1h with only status-bar output_seq ticks -> closes cleanly!
    fx.server.update_block(&block_id, |b| b.output_seq = 900);
    rt.engine.evaluate_idle_tab_cleanup(Some(t_followup + chrono::Duration::hours(1) + chrono::Duration::seconds(1))).await;
    assert_eq!(fx.server.closed_windows.lock().len(), 1, "idle tab with only status-bar redraws must close at threshold");
    assert!(rt.engine.settled_tabs().is_empty());
}

#[tokio::test]
async fn restored_settled_tab_and_dedicated_workspace_follow_new_ids_after_restart() {
    let fx = fixture(json!({
        "default_target": "direct",
        "use_dedicated_workspace": true,
        "workspace_name": "Scheduled Tasks",
        "tab_idle_close_hours": 1.0
    }));
    fx.server.add_session("session:MAIN", "Work");
    let rt = fx.service.schedule_runtime().unwrap();

    // Seed a pre-reboot settled tab (with a root_message_id whose topic is no longer linked to the task)
    // and a pre-reboot dedicated workspace id that is no longer open.
    let t0 = chrono::Utc::now() - chrono::Duration::hours(2);
    rt.engine.track_settled_tab(fugue_schedules::model::ScheduleSettledTab::new(
        "run-pre-reboot",
        "task-pre-reboot",
        Some("om_old_root".into()),
        "block:OLD-TAB",
        RunOutcome::Failed,
        t0,
        Some(t0),
        Some(t0 + chrono::Duration::minutes(5)),
    ));
    let ws_path = fx.dir.join("feishu-schedule-workspace.json");
    std::fs::write(&ws_path, r#"{"dedicated_session_id":"session:OLD-WS"}"#).unwrap();

    // Simulate restart restoring the dedicated workspace and its tab under new IDs.
    let new_block = fx.server.add_session("session:NEW-WS", "Scheduled Tasks");
    fx.service.note_restored_session("session:NEW-WS", Some("session:OLD-WS"), "Scheduled Tasks");
    fx.service.note_restored_block(&new_block, Some("block:OLD-TAB"));

    let tabs = rt.engine.settled_tabs();
    assert_eq!(tabs.len(), 1);
    assert_eq!(tabs[0].pane_id, new_block, "settled tab must migrate from old block id to restored block id");
    assert!(tabs[0].missing_since.is_none(), "migrated settled tab must clear missing_since");
    assert_eq!(tabs[0].last_activity_at, t0, "migrated settled tab must preserve pre-reboot last_activity_at");

    // Dedicated workspace status must recognize the restored open workspace and heal its id.
    let ws_status = rt.host.dedicated_workspace_status();
    assert!(ws_status.is_open, "restored dedicated workspace must report open: {ws_status:?}");
    assert_eq!(ws_status.session_id.as_deref(), Some("session:NEW-WS"));

    // Dispatching two tasks concurrently must reuse session:NEW-WS without creating duplicate workspaces.
    let added_a = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Job A", "trigger": cron_daily(), "prompt": "A",
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "target": "direct"
    })).await.unwrap();
    let added_b = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Job B", "trigger": cron_daily(), "prompt": "B",
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "target": "direct"
    })).await.unwrap();
    let id_a = added_a["task"]["id"].as_str().unwrap().to_string();
    let id_b = added_b["task"]["id"].as_str().unwrap().to_string();
    let (res_a, res_b) = tokio::join!(
        rpc(&fx, "feishu.schedule.run", json!({"id": id_a})),
        rpc(&fx, "feishu.schedule.run", json!({"id": id_b})),
    );
    assert_eq!(res_a.unwrap()["run"]["outcome"], json!("dispatched"));
    assert_eq!(res_b.unwrap()["run"]["outcome"], json!("dispatched"));
    let sched_sessions: Vec<_> = fx
        .server
        .sessions
        .lock()
        .iter()
        .filter(|s| s.label == "Scheduled Tasks")
        .map(|s| s.session_id.clone())
        .collect();
    assert_eq!(sched_sessions, vec!["session:NEW-WS".to_string()], "must not create duplicate dedicated workspaces");
}

#[tokio::test]
async fn scheduled_topic_survives_slow_shell_startup_past_sync_launch_grace() {
    let fx = fixture(json!({"default_target": "direct"}));
    fx.server.add_session("session:MAIN", "Work");
    let feishu = crate::bridge::messenger::RecordingMessenger::new();
    fx.service.set_messenger(feishu);
    // Use 0s launch_grace to simulate shell startup taking longer than the normal 8s grace window.
    fx.service.set_sync_timing(crate::bridge::sync::SyncTiming {
        launch_grace: 0.0,
        min_patch_interval: 0.0,
        ..Default::default()
    });
    let added = rpc(&fx, "feishu.schedule.add", json!({
        "name": "Radar", "trigger": cron_daily(), "prompt": "Scan",
        "workingDirectory": std::env::temp_dir().to_string_lossy(), "target": "direct"
    })).await.unwrap();
    let task_id = added["task"]["id"].as_str().unwrap().to_string();
    let run = rpc(&fx, "feishu.schedule.run", json!({"id": task_id})).await.unwrap();
    let block_id = run["run"]["paneID"].as_str().unwrap().to_string();
    assert!(fx.service.topics.read().binding(&block_id).is_some());

    // Shell is still booting (program_name = "zsh", no agent detected yet) when sync_tick runs past launch_grace.
    fx.service.sync_tick().await;
    assert!(
        fx.service.topics.read().binding(&block_id).is_some(),
        "scheduled topic must not be torn down by sync launch_grace while its active run is awaiting agent startup"
    );
    let rt = fx.service.schedule_runtime().unwrap();
    assert_eq!(rt.host.probe_pane(&block_id), PaneActivityProbeResult::AwaitingAgent);
}

#[tokio::test]
async fn idle_cleanup_keeps_busy_foreground_processes_and_unreported_agents_but_closes_idle_shell_and_quiescent_agent() {
    let fx = fixture(json!({"default_target": "direct", "tab_idle_close_hours": 1.0}));
    fx.server.add_session("session:MAIN", "Work");
    let rt = fx.service.schedule_runtime().unwrap();

    let t0 = chrono::Utc::now() - chrono::Duration::hours(2);
    let now = chrono::Utc::now() + chrono::Duration::hours(2);

    // Helper to create a tracked settled tab and configure its block metadata.
    let make_tab = |sid: &str, run_id: &str, setup: &dyn Fn(&mut BlockSnapshot)| -> String {
        let block_id = fx.server.add_session(sid, sid);
        fx.server.update_block(&block_id, setup);
        rt.engine.track_settled_tab(fugue_schedules::model::ScheduleSettledTab::new(
            run_id,
            "task-fg",
            None,
            &block_id,
            RunOutcome::Completed,
            t0,
            Some(t0),
            None,
        ));
        block_id
    };

    // (a) Continuous-output command under shell (e.g. npm run dev / build watch).
    let dev_block = make_tab("session:DEV", "run-dev", &|b| {
        b.program_name = "npm".into();
        b.pid = 100;
        b.foreground_group = 200;
        b.output_seq = 900;
    });
    // (b) Silent long-running command (e.g. sleep).
    let sleep_block = make_tab("session:SLEEP", "run-sleep", &|b| {
        b.program_name = "sleep".into();
        b.pid = 101;
        b.foreground_group = 201;
    });
    // (c) Open editor (vim), even if stale Done activity from an earlier agent lingers.
    let vim_block = make_tab("session:VIM", "run-vim", &|b| {
        b.program_name = "vim".into();
        b.pid = 102;
        b.foreground_group = 202;
        b.agent = None;
        b.activity = Some(activity(Phase::Done));
    });
    // (d1) Recognized agent with NO reported status (`activity == None`, `statuses` empty).
    let unreported_none_block = make_tab("session:UNREP1", "run-unrep-none", &|b| {
        b.program_name = "claude".into();
        b.agent = Some("claude".into());
        b.pid = 103;
        b.foreground_group = 203;
        b.activity = None;
    });
    // (d2) Recognized agent with only default ActivityMachine initial Idle (`Source::Process`, `turn == 0`).
    let unreported_default_block = make_tab("session:UNREP2", "run-unrep-default", &|b| {
        b.program_name = "codex".into();
        b.agent = Some("codex".into());
        b.pid = 104;
        b.foreground_group = 204;
        b.activity = Some(BlockActivity::idle(t0.timestamp_millis()));
    });
    // (e) Shell running a foreground child process group (shell not holding foreground).
    let child_pgrp_block = make_tab("session:SUB", "run-sub", &|b| {
        b.program_name = "zsh".into();
        b.pid = 105;
        b.foreground_group = 205;
    });
    // (f1) Recognized agent explicitly Idle (`Source::Native`) whose status bar keeps emitting PTY output.
    let idle_agent_block = make_tab("session:AGENT_IDLE", "run-agent-idle", &|b| {
        b.program_name = "claude".into();
        b.agent = Some("claude".into());
        b.pid = 106;
        b.foreground_group = 206;
        b.output_seq = 12_345;
        let mut act = activity(Phase::Idle);
        act.turn = 0;
        b.activity = Some(act);
    });
    // (f2) Recognized agent explicitly Done whose status bar keeps emitting PTY output.
    let done_agent_block = make_tab("session:AGENT_DONE", "run-agent-done", &|b| {
        b.program_name = "claude".into();
        b.agent = Some("claude".into());
        b.pid = 107;
        b.foreground_group = 207;
        b.output_seq = 54_321;
        b.activity = Some(activity(Phase::Done));
    });
    // (g) Plain idle interactive shell at prompt.
    let idle_shell_block = make_tab("session:SHELL", "run-shell", &|b| {
        b.program_name = "zsh".into();
        b.pid = 108;
        b.foreground_group = 108;
    });

    // Verify inspect_tab flags before evaluation.
    for busy in [
        &dev_block,
        &sleep_block,
        &vim_block,
        &unreported_none_block,
        &unreported_default_block,
        &child_pgrp_block,
    ] {
        let snap = rt.host.inspect_tab(busy).expect("live snapshot");
        assert!(snap.has_busy_foreground_process, "{busy} must report has_busy_foreground_process");
        assert!(!rt.host.close_tab(busy).await, "close_tab must refuse busy foreground {busy}");
    }
    for closable in [&idle_agent_block, &done_agent_block, &idle_shell_block] {
        let snap = rt.host.inspect_tab(closable).expect("live snapshot");
        assert!(!snap.has_busy_foreground_process, "{closable} must NOT report has_busy_foreground_process");
    }

    rt.engine.evaluate_idle_tab_cleanup(Some(now)).await;

    for kept in [
        &dev_block,
        &sleep_block,
        &vim_block,
        &unreported_none_block,
        &unreported_default_block,
        &child_pgrp_block,
    ] {
        assert!(fx.server.get_block(kept).is_some(), "{kept} must stay open");
        let entry = rt.engine.settled_tabs().into_iter().find(|t| t.pane_id == *kept).expect("tracked");
        assert_eq!(entry.last_activity_at, now, "busy foreground {kept} must advance baseline to now");
    }
    for closed in [&idle_agent_block, &done_agent_block, &idle_shell_block] {
        assert!(fx.server.get_block(closed).is_none(), "{closed} must close on schedule");
    }
}

// MARK: - How a run ends

/// The agent of a run in its terminal: its reports, read by the server's own rules, at these many
/// seconds after the run began.
struct RunAgent<'a> {
    fx: &'a Fixture,
    machine: fugue_agents::machine::ActivityMachine,
    block: String,
    task: Value,
    began: chrono::DateTime<chrono::Utc>,
}

const IDLE: i32 = 0;
const WORKING: i32 = 1;
const DONE: i32 = 2;
const BLOCKED: i32 = 3;

impl<'a> RunAgent<'a> {
    async fn run(fx: &'a Fixture) -> Self {
        if fx.server.list_sessions().is_empty() {
            fx.server.add_session("session:MAIN", "Work");
        }
        let added = rpc(fx, "feishu.schedule.add", json!({
            "name": "Quick", "trigger": cron_daily(), "prompt": "say hello", "workingDirectory": std::env::temp_dir().to_string_lossy()
        })).await.unwrap();
        let task = added["task"]["id"].clone();
        let run = rpc(fx, "feishu.schedule.run", json!({ "id": task })).await.unwrap();
        assert_eq!(run["run"]["outcome"], json!("dispatched"), "{run}");
        // What it does is then in the past: the look at an idle agent goes by the clock.
        let began = chrono::Utc::now() - chrono::Duration::seconds(600);
        let machine = fugue_agents::machine::ActivityMachine::new(began.timestamp_millis(), false);
        Self { fx, machine, block: run["run"]["paneID"].as_str().unwrap().to_string(), task, began }
    }
    fn ms(&self, at: i64) -> i64 {
        self.began.timestamp_millis() + at * 1000
    }
    fn signal(&mut self, signal: fugue_agents::machine::Signal, at: i64) {
        self.machine.apply(signal, self.ms(at));
        let activity = self.machine.activity().clone();
        self.fx.server.update_block(&self.block, |b| {
            b.agent = activity.agent.as_ref().map(|a| a.as_str().to_string());
            b.activity = Some(activity.clone());
        });
    }
    fn appears(&mut self, at: i64) {
        let process = fugue_agents::detect::ProcessFacts { program_name: "claude".into(), foreground_group: 7, entered_tui: Some(true), ..Default::default() };
        self.signal(fugue_agents::machine::Signal::Process(process), at);
    }
    fn reports(&mut self, state: i32, message: &str, at: i64) {
        self.reports_beside(state, message, &[], at);
    }
    /// The same while these commands of its run in the background.
    fn reports_beside(&mut self, state: i32, message: &str, shells: &[&str], at: i64) {
        let record = |id: &str, state: i32, message: &str| fugue_protocol::ProgramStatusRecord {
            id: id.into(), state, kind: 0, progress: -1, app: "claude-code".into(), message: message.into(), title: String::new(), updated_at_ms: self.ms(at), seen: false,
        };
        let mut records = std::collections::BTreeMap::from([(String::new(), record("", state, message))]);
        records.extend(shells.iter().map(|id| (id.to_string(), record(id, WORKING, ""))));
        self.signal(fugue_agents::machine::Signal::Records(records), at);
    }
    /// The scheduler looks, `at` seconds after the run was dispatched; what the run is then.
    async fn look(&self, service: &Arc<FeishuService>, at: i64) -> String {
        let when = chrono::Utc::now() + chrono::Duration::seconds(at);
        service.schedule_runtime().unwrap().engine.evaluate_active_runs(Some(when)).await;
        let state = service.handle_schedule_rpc("feishu.schedule.state", &json!({})).await.unwrap();
        let run = state["runs"].as_array().unwrap().iter().find(|r| r["taskID"] == self.task).unwrap().clone();
        run["outcome"].as_str().unwrap().to_string()
    }
}

/// The scheduler looks every 15 seconds. An agent that had done its work by the first look was
/// never seen at it, and its run stayed "running" for as long as a run may take (4 hours).
#[tokio::test]
async fn a_run_done_between_two_looks_is_completed() {
    let fx = fixture(json!({}));
    let mut agent = RunAgent::run(&fx).await;
    agent.appears(1);
    agent.reports(WORKING, "Thinking", 2);
    agent.reports(DONE, "", 6);
    assert_eq!(agent.look(&fx.service, 15).await, "completed");

    // The user typed in its terminal by then, which clears the "done".
    let mut agent = RunAgent::run(&fx).await;
    agent.appears(1);
    agent.reports(WORKING, "Thinking", 2);
    agent.reports(DONE, "", 6);
    agent.signal(fugue_agents::machine::Signal::Acknowledge, 8);
    assert_eq!(agent.machine.activity().phase, Phase::Idle);
    assert_eq!(agent.look(&fx.service, 15).await, "completed");

    // It asked for an approval on the way.
    let mut agent = RunAgent::run(&fx).await;
    agent.appears(1);
    for (state, at) in [(WORKING, 2), (BLOCKED, 3), (WORKING, 5), (DONE, 9)] {
        agent.reports(state, "", at);
    }
    assert_eq!(agent.look(&fx.service, 15).await, "completed");
}

/// An agent that has not begun is not done, however long it takes and whatever it asks first; one
/// that never comes has failed.
#[tokio::test]
async fn a_run_whose_agent_has_not_begun_is_not_completed() {
    let fx = fixture(json!({}));
    let agent = RunAgent::run(&fx).await;
    assert_eq!(agent.look(&fx.service, 30).await, "dispatched");
    assert_eq!(agent.look(&fx.service, 46).await, "failed", "no agent came");

    for asks_first in [false, true] {
        let mut agent = RunAgent::run(&fx).await;
        agent.appears(1);
        agent.reports(IDLE, "", 1);
        if asks_first {
            // Whether it may work in this folder: answered, and idle until it takes the prompt.
            agent.reports(BLOCKED, "", 2);
            assert_eq!(agent.look(&fx.service, 5).await, "dispatched");
            agent.reports(IDLE, "", 6);
        }
        for at in [15, 30, 60, 300] {
            assert_eq!(agent.look(&fx.service, at).await, "dispatched", "asks_first={asks_first} at {at}");
        }
        agent.reports(WORKING, "Thinking", 310);
        agent.reports(DONE, "", 314);
        assert_eq!(agent.look(&fx.service, 315).await, "completed", "asks_first={asks_first}");
    }
}

/// An agent idle since just now may be about to begin (a sign of work while it starts is no turn
/// yet): it is done at the next look, if it still is.
#[tokio::test]
async fn an_agent_idle_since_just_now_is_looked_at_again() {
    let fx = fixture(json!({}));
    let mut agent = RunAgent::run(&fx).await;
    agent.appears(1);
    agent.reports(WORKING, "Loading", 2);
    let now = 600;
    agent.reports(IDLE, "", now - 1);
    assert_eq!(agent.look(&fx.service, 15).await, "dispatched");
    agent.reports(WORKING, "Thinking", now);
    assert_eq!(agent.look(&fx.service, 30).await, "dispatched");
    agent.reports(DONE, "", now);
    assert_eq!(agent.look(&fx.service, 45).await, "completed");
}

/// A long run as before: it goes on while the agent works, waits for an approval, or has left a
/// command running.
#[tokio::test]
async fn a_long_run_ends_when_its_agent_does() {
    let fx = fixture(json!({}));
    let mut agent = RunAgent::run(&fx).await;
    agent.appears(1);
    for (state, message, at) in
        [(WORKING, "Thinking", 2), (WORKING, "Running tests", 100), (BLOCKED, "", 200), (WORKING, "Thinking", 300), (WORKING, "1 shell still running", 400), (WORKING, "Thinking", 500)]
    {
        agent.reports(state, message, at);
        assert_eq!(agent.look(&fx.service, at).await, "dispatched", "{message} at {at}");
    }
    // A command it started runs on: it reports back once that is over.
    for (state, message, at) in [(WORKING, "1 shell still running", 550), (WORKING, "Thinking", 600), (DONE, "", 650), (IDLE, "", 700)] {
        agent.reports_beside(state, message, &["b1"], at);
        assert_eq!(agent.look(&fx.service, at).await, "dispatched", "{message} at {at}, state {state}");
    }
    agent.reports(WORKING, "", 750);
    agent.reports(DONE, "", 755);
    assert_eq!(agent.look(&fx.service, 760).await, "completed");
}

/// The server was started again while a run went on: the next one follows it to its end, also
/// when the agent had begun and finished before it looked.
#[tokio::test]
async fn a_run_goes_on_over_a_restart() {
    for finished_meanwhile in [false, true] {
        let fx = fixture(json!({}));
        let mut agent = RunAgent::run(&fx).await;
        agent.appears(1);
        if !finished_meanwhile {
            agent.reports(WORKING, "Thinking", 2);
            assert_eq!(agent.look(&fx.service, 15).await, "dispatched");
        }
        fx.service.topics.write().flush();
        fx.service.topics.write().wait_for_saves();
        let next = FeishuService::new(fx.dir.clone(), Arc::clone(&fx.server) as Arc<dyn ServerBridge>);
        next.replace_config_quietly(fx.service.get_config());
        next.schedule_runtime().unwrap().host.set_messenger(Arc::clone(&fx.recorder) as Arc<dyn ScheduleMessenger>);
        if finished_meanwhile {
            agent.reports(WORKING, "Thinking", 16);
            agent.reports(DONE, "", 20);
        }
        next.schedule_runtime().unwrap().engine.reconcile_on_startup(None).await;
        if !finished_meanwhile {
            assert_eq!(agent.look(&next, 30).await, "dispatched");
            agent.reports(DONE, "", 40);
        }
        assert_eq!(agent.look(&next, 45).await, "completed", "finished_meanwhile={finished_meanwhile}");
    }
}
