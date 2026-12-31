//! The Feishu streaming sync inside a scratch server (`feishu_sync.v1`), with no Terminal app: an
//! agent that starts in a real tab is auto-bound to a topic and its output streams there as Card
//! 2.0 segment cards, and a scheduled run's topic gets the same cards. Feishu is a recording fake
//! and the agents stubs (`cat` reporting as Claude Code, a script on a temp PATH), so nothing
//! reaches Feishu and no real agent runs. The agents' own records are a fake too (`Records`):
//! the cards are made from them alone, and nothing the stubs print on their screens reaches one.
#![cfg(unix)]

use fugue_conversations::dual_track::{TranscriptTurn, TranscriptTurnKind};
use fugue_conversations::track_a::{render_virtual_screen, TrackAReading, TrackASource};
use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_feishu::bridge::sync::SyncTiming;
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn config() -> FeishuConfigDto {
    FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        schedule: Some(json!({ "default_target": "direct" })),
        bridge: Some(json!({ "auto_bind_agent_panes": true })),
        ..FeishuConfigDto::default()
    }
}

/// The scheduler posts through its own messenger: the recording one behind it.
struct ScheduleFeed(Arc<RecordingMessenger>);

impl fugue_feishu::schedule::service::ScheduleMessenger for ScheduleFeed {
    fn post_card<'a>(&'a self, cfg: &'a FeishuConfigDto, receive_id: &'a str, receive_id_type: &'a str, card: &'a Value)
        -> futures_util::future::BoxFuture<'a, anyhow::Result<String>> {
        self.0.post_card(cfg, receive_id, receive_id_type, card)
    }
    fn reply_card_in_thread<'a>(&'a self, cfg: &'a FeishuConfigDto, root: &'a str, card: &'a Value)
        -> futures_util::future::BoxFuture<'a, anyhow::Result<String>> {
        FeishuMessenger::reply_card_in_thread(&*self.0, cfg, root, card)
    }
}

/// The agents' records, faked: what the server's readers give for the test's one agent.
struct Records(std::sync::Mutex<TrackAReading>);

impl Records {
    /// A conversation its agent has not written yet, as a just-started agent has it.
    fn unwritten() -> Arc<Self> {
        Arc::new(Self(std::sync::Mutex::new(TrackAReading { turns: Some(Vec::new()), ..Default::default() })))
    }

    /// The agent wrote `prompt` and its `reply` to its record.
    fn write(&self, prompt: &str, reply: &str) {
        let turn = |id: &str, kind, text: &str| TranscriptTurn {
            id: id.into(),
            kind,
            text: text.into(),
            thinking: None,
            tools: Vec::new(),
            steps: Vec::new(),
            images: Vec::new(),
        };
        let turns = vec![turn("u1", TranscriptTurnKind::User, prompt), turn("a1", TranscriptTurnKind::Assistant, reply)];
        *self.0.lock().unwrap() = TrackAReading {
            lines: render_virtual_screen(&turns, false),
            session_key: Some("claude:stub".into()),
            turns: Some(turns),
            ..Default::default()
        };
    }
}

impl TrackASource for Records {
    fn read(&self, block: &BlockSnapshot, _: bool) -> Option<TrackAReading> {
        block.exited.is_none().then(|| self.0.lock().unwrap().clone())
    }
}

fn cards_text(feishu: &RecordingMessenger) -> String {
    feishu.sent().iter().map(|s| format!("{s:?}")).collect()
}

fn segment_replies(feishu: &RecordingMessenger) -> Vec<(String, String)> {
    feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Reply { root, card, in_thread: true, .. } if card["schema"] == json!("2.0") => Some((root, card.to_string())),
            _ => None,
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agent_in_a_real_tab_is_auto_bound_and_its_record_streams_as_segment_cards() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-sync-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.join("state"), None);
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("feishu_sync.v1")));
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(config());
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    let records = Records::unwritten();
    feishu.set_track_a_source(Some(Arc::clone(&records) as Arc<dyn TrackASource>));
    feishu.set_sync_timing(SyncTiming { auto_bind_delay: 0.0, min_patch_interval: 0.0, ..SyncTiming::default() });

    // An "agent": `cat`, which writes back what it is sent, reporting itself as Claude Code (its
    // hook status record) and printing on its screen. It reads raw input, as an agent's terminal
    // UI does: the server names no agent before that.
    let session = rpc(
        &state,
        "session.create",
        json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"], "cols": 100, "rows": 30 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().expect("the tab's block").to_string();
    rpc(&state, "block.write", json!({ "block_id": block_id, "data": "\u{1b}]7501;state=working:app=claude-code\u{7}\n" }));
    rpc(&state, "block.write", json!({ "block_id": block_id, "data": "STUB-SCREEN banner, model picker, anything.\n" }));

    // The server finds the agent, then a sync pass opens its topic.
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        feishu.sync_tick().await;
        if !segment_replies(&recorder).is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let block = state.get_block(&block_id).expect("the tab").snapshot();
    assert_eq!(block.agent.as_deref(), Some("claude"), "the stub counts as an agent: {block:?}");
    let posts: Vec<(String, String, Value)> = recorder
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Post { receive_id, id, card, .. } => Some((receive_id, id, card)),
            _ => None,
        })
        .collect();
    assert_eq!(posts.len(), 1, "one topic root: {posts:?}");
    assert_eq!(posts[0].0, OWNER, "posted to the owner's chat");
    assert!(posts[0].2.to_string().contains("Claude Code"));
    let replies = segment_replies(&recorder);
    assert!(!replies.is_empty(), "a segment card in the topic");
    assert_eq!(replies[0].0, posts[0].1, "in the root's thread");
    let status = feishu.status();
    let binding = status.active_bindings.iter().find(|b| b.block_id == block_id).expect("bound");
    assert_eq!(binding.root_message_id, posts[0].1);

    // What the agent writes to its record reaches the topic as Card 2.0 segments. (The write to
    // the block is only what makes the sync look at it again.)
    records.write("say hi", "Hi from the agent's record.");
    rpc(&state, "block.write", json!({ "block_id": block_id, "data": "STUB-SCREEN more output.\n" }));
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut streamed = String::new();
    while Instant::now() < deadline {
        feishu.sync_tick().await;
        streamed = cards_text(&recorder);
        if streamed.contains("Hi from the agent's record.") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(streamed.contains("Hi from the agent's record."), "{streamed}");
    assert!(!streamed.contains("STUB-SCREEN"), "the screen is never copied to a card: {streamed}");

    // The topics are kept in the server's directory (written on the store's own thread).
    feishu.wait_for_topic_saves();
    assert!(root.join("state").join("feishu-topics.json").exists());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// `codex update`, `claude --version`, `claude mcp list`: an agent's program that runs and opens
/// no terminal UI is no agent's session. It is not named the block's agent, so no client lists
/// it as a conversation, and it gets no Feishu topic. The same program is the block's agent as
/// soon as its terminal UI is open, also when that is a moment after the process started.
///
/// The agent is `claude` as the server sees it: a link of that name (to `sleep`). Nothing real
/// runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agents_program_gets_a_topic_only_once_its_terminal_ui_is_open() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-tui-{short}"));
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::os::unix::fs::symlink("/bin/sleep", bin.join("claude")).unwrap();
    let claude = bin.join("claude").display().to_string();

    let state = ServerState::new(root.join("state"), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(config());
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_track_a_source(Some(Records::unwritten() as Arc<dyn TrackASource>));
    feishu.set_sync_timing(SyncTiming { auto_bind_delay: 0.0, min_patch_interval: 0.0, ..SyncTiming::default() });
    let block_of = |session: &Value| session["windows"][0]["blocks"][0]["block_id"].as_str().expect("the tab's block").to_string();
    let agent_of = |block_id: &str| {
        let block = state.get_block(block_id).expect("the tab").snapshot();
        (block.agent.clone(), block.activity.as_ref().and_then(|a| a.agent.as_ref().map(|id| id.as_str().to_string())))
    };
    let screen = |block_id: &str| rpc(&state, "block.capture", json!({ "block_id": block_id }))["output"].as_str().unwrap_or_default().to_string();

    // 1. The program as a tab's own command, opening no terminal UI (`claude update`).
    let plain = block_of(&rpc(
        &state,
        "session.create",
        json!({ "label": "Update", "cwd": root.to_string_lossy(), "command": [claude, "60"], "cols": 100, "rows": 30 }),
    ));
    let no_agent = |blocks: &[&String]| {
        for block in blocks {
            assert_eq!(agent_of(block), (None, None), "a command that opens no terminal UI is no agent");
        }
    };

    // From a shell's prompt, where the shell's line editor reads raw input before the command
    // and again after it: in `sh` and in `zsh`.
    let shells: Vec<Vec<&str>> = [vec!["/bin/sh"], vec!["/bin/zsh", "-f"]].into_iter().filter(|s| std::path::Path::new(s[0]).exists()).collect();
    let mut sessions = Vec::new();
    for shell in shells {
        let typed = block_of(&rpc(
            &state,
            "session.create",
            json!({ "label": shell[0], "cwd": root.to_string_lossy(), "command": shell, "cols": 100, "rows": 30 }),
        ));

        // 2. The program opening no terminal UI. `DONE` is the shell's, once the command ended.
        rpc(&state, "block.write", json!({ "block_id": typed, "data": format!("{claude} 2; printf 'DO%s\\n' NE\n") }));
        let deadline = Instant::now() + Duration::from_secs(20);
        let started = Instant::now();
        while Instant::now() < deadline && !(screen(&typed).contains("DONE") && started.elapsed() > Duration::from_secs(4)) {
            feishu.sync_tick().await;
            no_agent(&[&plain, &typed]);
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(screen(&typed).contains("DONE"), "the command ran and ended: {}", screen(&typed));
        assert!(recorder.sent().is_empty() || !sessions.is_empty(), "and nothing went to Feishu: {:?}", recorder.sent());
        assert!(!feishu.status().active_bindings.iter().any(|b| b.block_id == typed || b.block_id == plain));

        // 3. The program again from that prompt, opening its terminal UI a second after it
        //    started (a helper in its process group turns line input and echo off, as the UI
        //    would).
        rpc(
            &state,
            "block.write",
            json!({
                "block_id": typed,
                "data": format!("sh -c '(sleep 1; printf \"UI-%s\" NEXT; stty -icanon -echo </dev/tty; printf \"UI-%s\" OPEN) & exec {claude} 60'\n"),
            }),
        );
        let deadline = Instant::now() + Duration::from_secs(20);
        let mut named = None;
        while Instant::now() < deadline {
            // Read in this order: the mark is on the screen before the mode changes.
            let (agent, activity_agent) = agent_of(&typed);
            let marked = screen(&typed).contains("UI-NEXT");
            if !marked {
                assert_eq!(agent, None, "the process runs, its terminal UI is not open yet");
            }
            if agent.is_some() {
                named = Some((agent, activity_agent));
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(named, Some((Some("claude".to_string()), Some("claude".to_string()))), "screen: {}", screen(&typed));
        sessions.push(typed);
    }

    // The sessions are auto-bound to topics; the command that never opened a terminal UI is not.
    let bound = || {
        let mut blocks: Vec<String> = feishu.status().active_bindings.iter().map(|b| b.block_id.clone()).collect();
        blocks.sort();
        blocks
    };
    sessions.sort();
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline && bound() != sessions {
        feishu.sync_tick().await;
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(bound(), sessions, "one topic for each session, none for the rest");
    no_agent(&[&plain]);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_scheduled_runs_topic_streams_segment_cards() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-syncsched-{short}"));
    let home = root.join("home");
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    let stub = bin.join("claude");
    std::fs::write(&stub, "#!/bin/sh\nprintf 'FAKE-CLAUDE ran the nightly suite: all green.\\n'\nsleep 30\n").unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));

    let state = ServerState::new(root.join("state"), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto { bridge: Some(json!({ "auto_bind_agent_panes": false })), ..config() });
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    let records = Records::unwritten();
    feishu.set_track_a_source(Some(Arc::clone(&records) as Arc<dyn TrackASource>));
    feishu.set_sync_timing(SyncTiming { min_patch_interval: 0.0, ..SyncTiming::default() });
    let runtime = feishu.schedule_runtime().expect("the scheduler is set up");
    runtime.host.set_messenger(Arc::new(ScheduleFeed(Arc::clone(&recorder))));
    let mut overrides = serde_json::Map::new();
    overrides.insert("shell_command".into(), json!(["/bin/sh"]));
    overrides.insert("first_prompt_fallback_ms".into(), json!(500));
    runtime.host.set_launch_overrides(Some(overrides));
    rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh"] }));

    let added = feishu
        .handle_schedule_rpc(
            "feishu.schedule.add",
            &json!({
                "name": "Nightly",
                "trigger": { "cron": { "expression": "0 9 * * 1-5", "timeZoneID": "Asia/Shanghai" } },
                "agent": "claude",
                "workingDirectory": root.to_string_lossy(),
                "prompt": "Run the suite",
                "target": "direct",
            }),
        )
        .await
        .unwrap();
    let task_id = added["task"]["id"].as_str().unwrap().to_string();
    let run = feishu.handle_schedule_rpc("feishu.schedule.run", &json!({ "id": task_id })).await.unwrap();
    assert_eq!(run["run"]["outcome"], json!("dispatched"), "{run}");
    let block_id = run["run"]["paneID"].as_str().unwrap().to_string();
    let topic_root = feishu
        .status()
        .active_bindings
        .iter()
        .find(|b| b.block_id == block_id)
        .map(|b| b.root_message_id.clone())
        .expect("the run's topic");

    // The stub prints its line on the screen; the run's reply is what it writes to its record.
    let deadline = Instant::now() + Duration::from_secs(15);
    while Instant::now() < deadline && !rpc(&state, "block.capture", json!({ "block_id": block_id }))["output"].as_str().unwrap_or("").contains("FAKE-CLAUDE") {
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    records.write("Run the suite", "The nightly suite ran: 42 passed.");
    rpc(&state, "block.write", json!({ "block_id": block_id, "data": "\n" }));
    let streamed = || -> bool { cards_text(&recorder).contains("42 passed") };
    while Instant::now() < deadline {
        feishu.sync_tick().await;
        if streamed() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(streamed(), "{:?}", recorder.sent());
    assert!(!cards_text(&recorder).contains("FAKE-CLAUDE"), "the screen is never copied to a card: {:?}", recorder.sent());
    let cards = segment_replies(&recorder);
    assert!(!cards.is_empty() && cards.iter().all(|(root, _)| *root == topic_root), "Card 2.0 segments inside the run's topic: {cards:?}");
    let posts = recorder.sent().iter().filter(|s| matches!(s, Sent::Post { .. })).count();
    assert_eq!(posts, 1, "the run's root only: a scheduled run is never auto-bound a second time");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
