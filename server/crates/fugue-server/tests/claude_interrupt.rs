//! A real Claude Code interrupted from Fugue before its answer (`fugue_conversations::interrupt`): the
//! prompt it puts back into its input box is gone before the next message, in every shape the box
//! takes, from each place that interrupts. What the user typed stays.
//!
//! Run with `FUGUE_REAL_CLAUDE_E2E=1 cargo test -p fugue-server --test claude_interrupt --
//! --ignored` (its inherited environment and account, short prompts, in a scratch folder).
//! `FUGUE_REAL_CLAUDE_COMMAND`: how it is started, a JSON array (default `["claude"]`);
//! `FUGUE_REAL_CLAUDE_FIRST_WORDS`: what its first prompt starts with, for hooks that go by it.
#![cfg(unix)]

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
use fugue_protocol::{FeishuConfigDto, Phase, RpcRequest};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_3f1d8a27c5b94e60a1d2c3b4e5f60718";
const SHAPES: [&str; 7] = ["short", "lines", "long", "very long", "one line", "pasted", "image"];

/// Runs as a Claude Code's input box when this binary is started, under the name `claude`, with
/// `FUGUE_FAKE_CLAUDE=1` in a terminal set raw: it never answers, and an interrupted prompt is
/// back in the box 200 ms later, unless it says that its answer began.
#[test]
fn fake_claude_tui() {
    use std::io::{Read, Write};
    if std::env::var("FUGUE_FAKE_CLAUDE").ok().as_deref() != Some("1") {
        return;
    }
    let (mut input, mut sent, mut running) = (String::new(), Vec::new(), None::<String>);
    let mut buf = [0u8; 4096];
    loop {
        let rule = "─".repeat(80);
        let sent_rows: String = sent.iter().map(|s| format!("sent: {s}\r\n")).collect();
        let mut out = std::io::stdout();
        let row = sent.len() + 2;
        write!(out, "\x1b[H\x1b[2J{sent_rows}{rule}\r\n❯ {input}\r\n{rule}\r\n  auto mode on\x1b[{row};3H").unwrap();
        out.flush().unwrap();
        let n = std::io::stdin().read(&mut buf).unwrap();
        assert!(n > 0, "the terminal closed");
        for &b in &buf[..n] {
            match b {
                b'\r' if input.is_empty() => {}
                b'\r' => {
                    sent.push(input.clone());
                    running = Some(std::mem::take(&mut input));
                }
                0x03 => {
                    std::thread::sleep(Duration::from_millis(200));
                    input = running.take().filter(|p| !p.contains("answered")).unwrap_or_default();
                }
                0x7f => drop(input.pop()),
                b => input.push(b as char),
            }
        }
    }
}

/// `block.write` with `interrupt`, as Fugue Agents' Stop sends it, and a message right after it;
/// then Ctrl+C typed in the terminal itself, which stays the terminal's own.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_interrupt_over_rpc_deletes_the_prompt_that_comes_back() {
    let root = std::fs::canonicalize("/tmp").unwrap().join(format!("fg-stop-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
    std::fs::create_dir_all(root.join("home")).unwrap();
    std::env::set_var("HOME", root.join("home"));
    std::env::set_var("SHELL", "/bin/sh");
    let claude = root.join("claude");
    std::os::unix::fs::symlink(std::env::current_exe().unwrap(), &claude).unwrap();
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let script = format!("stty raw -echo; export FUGUE_FAKE_CLAUDE=1; exec '{}' fake_claude_tui --exact --nocapture --test-threads=1 --quiet", claude.display());
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", script], "cols": 80, "rows": 24 }));
    let id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let screen = || rpc(&state, "block.format", json!({ "block_id": id, "format": "viewport" }))["output"].as_str().unwrap().to_string();
    let until = |what: &str, ok: &dyn Fn() -> bool| {
        let deadline = Instant::now() + Duration::from_secs(20);
        while !ok() {
            assert!(Instant::now() < deadline, "{what}, screen:\n{}", screen());
            std::thread::sleep(Duration::from_millis(50));
        }
    };
    tokio::task::block_in_place(|| {
        until("Claude Code is there", &|| screen().contains('❯') && state.get_block(&id).unwrap().snapshot().agent.as_deref() == Some("claude"));
        rpc(&state, "block.submit_prompt", json!({ "block_id": id, "text": "the old task" }));
        rpc(&state, "block.write", json!({ "block_id": id, "data": "\x03", "interrupt": true }));
        // Fugue Agents says so before it sends one: no input of the terminal's.
        rpc(&state, "block.prompt_sent", json!({ "block_id": id, "text": "the new one" }));
        rpc(&state, "block.submit_prompt", json!({ "block_id": id, "text": "the new one" }));
        until("the new one alone", &|| screen().contains("sent: the new one\n"));
        rpc(&state, "block.write", json!({ "block_id": id, "data": "\x03" }));
        std::thread::sleep(Duration::from_millis(1000));
        assert!(screen().contains("❯ the new one"), "{}", screen());

        // The user types the same words after the interrupt of a prompt whose answer began.
        rpc(&state, "block.write", json!({ "block_id": id, "data": "\x7f".repeat(20) }));
        rpc(&state, "block.submit_prompt", json!({ "block_id": id, "text": "answered" }));
        rpc(&state, "block.write", json!({ "block_id": id, "data": "\x03", "interrupt": true }));
        rpc(&state, "block.write", json!({ "block_id": id, "data": "answered" }));
        std::thread::sleep(Duration::from_millis(1000));
        assert!(screen().contains("❯ answered"), "{}", screen());
    });
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

async fn pause(ms: u64) {
    tokio::time::sleep(Duration::from_millis(ms)).await;
}

struct Rig {
    root: PathBuf,
    state: Arc<ServerState>,
    block_id: String,
    page: (reqwest::Client, String, String),
    events: std::sync::atomic::AtomicU32,
}

impl Rig {
    async fn start(name: &str) -> Option<Self> {
        Self::start_with(name, None, 80).await
    }

    /// With `first`, as `agent.launch` starts one with a first prompt, which is left running.
    async fn start_with(name: &str, first: Option<&str>, cols: u16) -> Option<Self> {
        if std::env::var("FUGUE_REAL_CLAUDE_E2E").ok().as_deref() != Some("1") {
            return None;
        }
        let root = std::fs::canonicalize("/tmp").unwrap().join(format!("fg-{name}-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
        let work = root.join("work");
        std::fs::create_dir_all(&work).unwrap();
        let state = ServerState::new(root.join("state"), None);
        state.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
        state.start_http_listener().await.unwrap();
        let feishu = Arc::clone(state.feishu());
        feishu.replace_config_quietly(FeishuConfigDto {
            enabled: true,
            app_id: "cli_test".into(),
            app_secret: "secret".into(),
            receive_id: OWNER.into(),
            receive_id_type: "open_id".into(),
            owner_open_id: OWNER.into(),
            bridge: Some(json!({ "auto_bind_agent_panes": false })),
            ..FeishuConfigDto::default()
        });
        feishu.set_messenger(RecordingMessenger::new() as Arc<dyn FeishuMessenger>);
        let mut command: Value = std::env::var("FUGUE_REAL_CLAUDE_COMMAND").map_or(json!(["claude"]), |c| serde_json::from_str(&c).unwrap());
        if let Some(first) = first {
            command.as_array_mut().unwrap().extend([json!("--"), json!(first)]);
        }
        let session = rpc(&state, "session.create", json!({ "cwd": work.to_string_lossy(), "command": command, "cols": cols, "rows": 24 }));
        let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        feishu.bind_block(&block_id, "oc_dm".into(), "om_root".into(), None).unwrap();
        let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
        let http = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).no_proxy().build().unwrap();
        let cookie = http.get(&url).send().await.unwrap().headers().get("set-cookie").and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
        let token = cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap_or_default();
        let nav = format!("{}/s/{}/nav", state.http_base_url().unwrap(), fugue_feishu::web_terminal::page_id(&block_id));
        let rig = Self { root, state, block_id, page: (http, nav, token), events: Default::default() };
        if let Some(first) = first {
            rig.state.feishu().web_terminal().bridge().last_prompt(&rig.block_id).unwrap().set(first);
            rig.until("its first turn", 60, || rig.working() && rig.box_text().is_some_and(|t| t.is_empty())).await;
            pause(500).await;
            return Some(rig);
        }
        rig.until("its input box", 60, || rig.box_text().is_some_and(|t| t.is_empty())).await;
        pause(2000).await;
        let before = std::env::var("FUGUE_REAL_CLAUDE_FIRST_WORDS").unwrap_or_default();
        rig.submit(&format!("{before}这是输入框测试。之后每条消息都只回复一个字“好”，不用任何工具。现在回复“好”。"), false).await;
        rig.idle().await;
        Some(rig)
    }

    async fn until(&self, what: &str, secs: u64, mut ok: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(secs);
        while !ok() {
            assert!(Instant::now() < deadline, "timed out waiting for {what}, screen:\n{}", self.screen());
            pause(60).await;
        }
    }

    fn screen(&self) -> String {
        rpc(&self.state, "block.format", json!({ "block_id": self.block_id, "format": "viewport" }))["output"].as_str().unwrap_or("").to_string()
    }

    /// The rows between the box's rules, whatever they say.
    fn box_text(&self) -> Option<String> {
        let screen = self.screen();
        let rows: Vec<&str> = screen.lines().collect();
        let rules: Vec<usize> = (0..rows.len()).filter(|&i| rows[i].trim().starts_with("───")).collect();
        let (top, bottom) = (rules.get(rules.len().checked_sub(2)?)?, rules.last()?);
        Some(rows[top + 1..*bottom].join("\n").replace(['❯', '\u{a0}'], " ").trim().to_string())
    }

    fn working(&self) -> bool {
        self.state.get_block(&self.block_id).unwrap().snapshot().activity.is_some_and(|a| a.phase == Phase::Working)
    }

    async fn idle(&self) {
        pause(700).await;
        self.until("Claude Code to rest", 90, || !self.working() && self.box_text().is_some_and(|t| t.is_empty())).await;
    }

    fn write(&self, params: Value) {
        let mut params = params;
        params["block_id"] = json!(self.block_id);
        rpc(&self.state, "block.write", params);
    }

    async fn submit(&self, text: &str, bracketed: bool) {
        let mut params = json!({ "block_id": self.block_id, "text": text });
        if bracketed {
            params["bracketed"] = json!(true);
        }
        let state = Arc::clone(&self.state);
        tokio::task::spawn_blocking(move || rpc(&state, "block.submit_prompt", params)).await.unwrap();
    }

    async fn page(&self, body: Value) {
        let (http, nav, token) = &self.page;
        let mut body = body;
        body["action"] = json!("deckSend");
        body["pane"] = json!(fugue_feishu::web_terminal::page_id(&self.block_id));
        let sent: Value = http.post(nav).header("X-Fugue-Token", token).json(&body).send().await.unwrap().json().await.unwrap();
        assert_eq!(sent["sent"], json!(true), "{sent}");
    }

    async fn feishu(&self, text: &str) {
        let n = self.events.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let payload = json!({
            "schema": "2.0",
            "header": { "event_id": format!("ev{n}"), "event_type": "im.message.receive_v1" },
            "event": { "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" }, "message": {
                "message_id": format!("om_{n}"), "root_id": "om_root", "parent_id": "om_root", "chat_id": "oc_dm", "chat_type": "p2p",
                "message_type": "text", "content": json!({ "text": text }).to_string() } }
        });
        self.state.feishu().handle_inbound_payload(payload.to_string().as_bytes()).await;
    }

    /// Starts a prompt of this shape and leaves it running.
    async fn begin(&self, shape: &str) {
        let line = |i: usize| format!("第 {i} 行：旧任务，从 1 数到 300");
        let lines = |n: usize| (1..=n).map(line).collect::<Vec<_>>().join("\n");
        let text = match shape {
            "short" => "旧任务：从 1 数到 300，每行一个数字".to_string(),
            "lines" => lines(3),
            "long" | "pasted" => lines(12),
            "very long" => lines(41),
            "one line" => (1..40).map(|i| format!("{i}. 旧任务从一数到三百 without stopping，")).collect(),
            _ => {
                let image = self.root.join("red.png");
                std::fs::write(&image, include_bytes!("data/red.png")).unwrap();
                self.write(json!({ "data": format!("\x1b[200~{}\x1b[201~", image.display()) }));
                self.until("the image's token", 10, || self.box_text().is_some_and(|t| t.contains("[Image #"))).await;
                " 旧任务：图里是什么颜色，再从 1 数到 300".to_string()
            }
        };
        self.submit(&text, shape == "pasted").await;
        pause(800).await;
    }

    fn prompts(&self) -> Vec<String> {
        let transcript = rpc(&self.state, "block.deck_transcript", json!({ "block_id": self.block_id }));
        transcript["turns"].as_array().into_iter().flatten().filter(|t| t["kind"] == "user").filter_map(|t| t["text"].as_str().map(String::from)).collect()
    }

    /// The next prompt Claude Code got is `text` alone.
    async fn got_alone(&self, text: &str, what: &str) {
        self.until(&format!("{what}: the message"), 30, || self.prompts().last().is_some_and(|p| p.contains(text))).await;
        assert_eq!(self.prompts().last().unwrap(), text, "{what}");
        eprintln!("{what}: alone");
        self.idle().await;
    }

    fn end(self) {
        self.state.shutdown_all();
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// Each shape twice: the next message 3 s after the interrupt, and right after it.
async fn every_shape(from: &str) {
    let Some(rig) = Rig::start(from).await else { return };
    for (i, shape) in SHAPES.iter().enumerate() {
        for at_once in [false, true] {
            rig.begin(shape).await;
            let what = format!("{from}, {shape}, {}", if at_once { "at once" } else { "3 s later" });
            let text = format!("新消息 {i}{}：只回复“好”", if at_once { "b" } else { "a" });
            match from {
                "desktop" => rig.write(json!({ "data": "\x03", "interrupt": true })),
                "page" => rig.page(json!({ "text": "\x03", "raw": true })).await,
                _ if at_once => rig.feishu(&format!("/esc {text}")).await,
                _ => rig.feishu("/esc").await,
            }
            if !at_once {
                pause(3000).await;
                assert_eq!(rig.box_text().as_deref(), Some(""), "{what}");
            }
            match from {
                "desktop" => rig.submit(&text, false).await,
                "page" => rig.page(json!({ "text": text, "clear": true })).await,
                _ if at_once => {}
                _ => rig.feishu(&text).await,
            }
            rig.got_alone(&text, &what).await;
        }
    }
    rig.end();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn interrupted_from_the_desktop() {
    every_shape("desktop").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn interrupted_from_the_page() {
    every_shape("page").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn interrupted_from_feishu() {
    every_shape("feishu").await;
}

/// The user's own text stays, and nothing is typed where nothing came back.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn what_the_user_typed_stays() {
    let Some(rig) = Rig::start("draft").await else { return };
    let bridge = Arc::clone(rig.state.feishu().web_terminal().bridge());
    for key in ["\x03", "\x1b"] {
        // Half a line typed in the terminal while it works.
        rig.begin("short").await;
        rig.write(json!({ "data": "打了一半的字" }));
        rig.until("the draft", 5, || rig.box_text().is_some_and(|t| t == "打了一半的字")).await;
        rig.write(json!({ "data": key, "interrupt": true }));
        pause(3000).await;
        // Claude Code may put the prompt after it.
        assert!(rig.box_text().unwrap().starts_with("打了一半的字"), "{key:?}: {}", rig.screen());
        rig.write(json!({ "data": "\x7f".repeat(60) }));
        rig.idle().await;

        // Interrupted in the terminal itself: no one asked for the prompt to go.
        rig.begin("short").await;
        rig.write(json!({ "data": key }));
        pause(3000).await;
        assert!(rig.box_text().unwrap().starts_with("旧任务"), "{key:?}: {}", rig.screen());
        rig.write(json!({ "data": "\x7f".repeat(40) }));
        rig.idle().await;

        // Text of an answer is out: nothing comes back, and only the interrupt's key is typed.
        rig.submit("这一条例外：不要用工具，写一篇 800 字的短文介绍海洋，直接写正文。", false).await;
        rig.until("some of the answer", 60, || rig.screen().contains('⏺') && rig.screen().matches('海').count() > 6).await;
        rig.write(json!({ "data": key, "interrupt": true }));
        let typed = bridge.block_last_user_input_ms(&rig.block_id);
        pause(3000).await;
        assert_eq!(rig.box_text().as_deref(), Some(""), "{key:?}");
        assert_eq!(bridge.block_last_user_input_ms(&rig.block_id), typed, "{key:?}: something else was typed");
        rig.idle().await;

        // The same words typed by the user right after such an interrupt.
        let words = "例外：不用工具，写一篇 800 字的短文介绍森林，直接写正文。";
        rig.submit(words, false).await;
        rig.until("some of the answer", 60, || rig.screen().contains('⏺') && rig.screen().matches('林').count() > 6).await;
        rig.write(json!({ "data": key, "interrupt": true }));
        // Read together with the text, Esc would be Alt.
        pause(300).await;
        rig.write(json!({ "data": words }));
        pause(3000).await;
        assert!(rig.box_text().unwrap().starts_with("例外"), "{key:?}: {}", rig.screen());
        rig.write(json!({ "data": "\x7f".repeat(60) }));
        eprintln!("{key:?}: what the user typed stays, nothing typed after an answer began");
        rig.idle().await;
    }
    rig.end();
}

/// With a message queued behind the one that is interrupted, Claude Code runs it next, or (Esc, at
/// times) puts it into its box unrun. It is never deleted: it ran, or it is there.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn a_queued_message_is_not_lost() {
    queued_behind_an_interrupted_one("queue", 80).await;
}

/// So in a narrow window, which cuts the box's hint that there is a queue.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn a_queued_message_is_not_lost_in_a_narrow_window() {
    queued_behind_an_interrupted_one("narrow", 30).await;
}

async fn queued_behind_an_interrupted_one(name: &str, cols: u16) {
    let Some(rig) = Rig::start_with(name, None, cols).await else { return };
    for i in 0..4 {
        let key = if i % 2 == 0 { "\x03" } else { "\x1b" };
        rig.begin("short").await;
        let queued = format!("排队的消息 {i}：只回复“好”");
        rig.submit(&queued, false).await;
        pause(if i > 1 { 1500 } else { 0 }).await;
        let hint = rig.box_text();
        rig.write(json!({ "data": key, "interrupt": true }));
        pause(6000).await;
        let joined = |text: String| text.split_whitespace().collect::<String>();
        let (ran, there) = (rig.prompts().contains(&queued), rig.box_text().is_some_and(|t| joined(t) == joined(queued.clone())));
        assert!(ran || there, "{key:?}: {}", rig.screen());
        eprintln!("{key:?}, queued, the box showed {hint:?}: {}", if ran { "it ran" } else { "it is in the box" });
        rig.write(json!({ "data": "\x7f".repeat(60) }));
        rig.idle().await;
    }
    rig.end();
}

/// A session's first prompt, given on the command line, comes back like any other.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Claude Code and uses its account"]
async fn a_first_prompt_from_the_command_line() {
    let first = std::env::var("FUGUE_REAL_CLAUDE_FIRST_WORDS").unwrap_or_default() + "旧任务：从 1 数到 300，每行一个数字，不用工具";
    let Some(rig) = Rig::start_with("first", Some(&first), 80).await else { return };
    rig.write(json!({ "data": "\x03", "interrupt": true }));
    pause(3000).await;
    assert_eq!(rig.box_text().as_deref(), Some(""), "{}", rig.screen());
    rig.submit("新消息：只回复“好”", false).await;
    rig.got_alone("新消息：只回复“好”", "first prompt").await;
    rig.end();
}
