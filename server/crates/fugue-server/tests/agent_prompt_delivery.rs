//! A prompt from Fugue Agents' web mode (`deckSend`) or the Feishu bridge reaching an agent's
//! terminal UI (`fugue_feishu::agent_input`), in a scratch server's real terminals.
//!
//! - Typed: a stand-in for Codex's TUI (this test binary run again, [`fake_paste_tui`]) keeps
//!   Codex's paste rule: an Enter in the same read as a burst of text, or within 120 ms of one, is
//!   a newline in the input. Busy, it gets to its input 600 ms late. The old way (text, 250 ms,
//!   Enter) then leaves the prompt in its input with a new line under it (user report
//!   2026-12-19); the new one waits for the text on the server's screen and submits it.
//! - Queued: a stand-in `codex` that records its `queue` arguments. A Codex not on the hosted
//!   app-server gets the prompt through `codex queue --thread <its thread> --message=<text>`;
//!   commands are typed; a TUI attached with `--remote` is never queued.
//!
//! No real agent runs. HOME and SHELL point at a scratch home and `/bin/sh`, so the login
//! environment `queue` runs with is the scratch one.
#![cfg(unix)]

mod stub_agent;

use fugue_feishu::agent_input::{self, Delivered, SubmitTiming};
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Codex's `PASTE_ENTER_SUPPRESS_WINDOW`.
const PASTE_ENTER_WINDOW: Duration = Duration::from_millis(120);

// MARK: - The stand-in TUI

/// Runs as the TUI when this binary is started with `FUGUE_FAKE_PASTE_TUI=1`, in a terminal set
/// raw. Each wake-up it first sleeps `FAKE_TUI_STALL_MS` (a busy TUI), then reads everything
/// waiting at once. An Enter after two or more characters of the same read, or within 120 ms of
/// such a burst, is a newline in the input; otherwise it submits the input, appending
/// `SUBMIT:<input, newlines as ⏎>` to `FAKE_TUI_RECORD`. Ctrl+U empties the input. It draws the
/// submitted prompts and its input on every read.
///
/// A bracketed paste (`ESC[200~` … `ESC[201~`) goes into the input as it is (`\r` a newline) and
/// is no burst (Codex clears its paste window after one). An Enter in the same read as a paste's
/// end is held, with what follows it, until the next read: Cursor CLI keeps what follows
/// `ESC[201~` in its chunk for its next input event.
#[test]
fn fake_paste_tui() {
    if std::env::var("FUGUE_FAKE_PASTE_TUI").ok().as_deref() != Some("1") {
        return;
    }
    let record = PathBuf::from(std::env::var("FAKE_TUI_RECORD").expect("record path"));
    let stall = Duration::from_millis(std::env::var("FAKE_TUI_STALL_MS").ok().and_then(|v| v.parse().ok()).unwrap_or(0));
    let mut input: Vec<u8> = Vec::new();
    let mut sent: Vec<String> = Vec::new();
    let mut last_burst: Option<Instant> = None;
    let mut held: Vec<u8> = Vec::new();
    const PASTE_START: &[u8] = b"\x1b[200~";
    const PASTE_END: &[u8] = b"\x1b[201~";
    let draw = |input: &[u8], sent: &[String]| {
        let mut out = String::from("\x1b[H\x1b[2J");
        for s in sent {
            out.push_str(&format!("sent: {s}\r\n"));
        }
        out.push_str("› ");
        out.push_str(&String::from_utf8_lossy(input).replace('\n', "\r\n  "));
        let mut stdout = std::io::stdout();
        let _ = stdout.write_all(out.as_bytes());
        let _ = stdout.flush();
    };
    draw(&input, &sent);
    let mut buf = vec![0u8; 65536];
    loop {
        let mut fds = libc::pollfd { fd: 0, events: libc::POLLIN, revents: 0 };
        if unsafe { libc::poll(&mut fds, 1, -1) } < 0 {
            return;
        }
        std::thread::sleep(stall);
        let n = unsafe { libc::read(0, buf.as_mut_ptr().cast(), buf.len()) };
        if n <= 0 {
            return;
        }
        let now = Instant::now();
        let mut typed_here = 0usize;
        let mut bytes: Vec<u8> = std::mem::take(&mut held);
        bytes.extend_from_slice(&buf[..n as usize]);
        let (mut i, mut in_paste, mut paste_ended) = (0usize, false, false);
        while i < bytes.len() {
            if bytes[i..].starts_with(PASTE_START) {
                (in_paste, i) = (true, i + PASTE_START.len());
                continue;
            }
            if bytes[i..].starts_with(PASTE_END) {
                (in_paste, paste_ended, i) = (false, true, i + PASTE_END.len());
                last_burst = None;
                continue;
            }
            let b = bytes[i];
            i += 1;
            if in_paste {
                input.push(if b == b'\r' { b'\n' } else { b });
                continue;
            }
            if b == b'\r' && paste_ended {
                held = bytes[i - 1..].to_vec();
                break;
            }
            match b {
                b'\r' => {
                    let paste = typed_here >= 2 || last_burst.is_some_and(|t| now.duration_since(t) < PASTE_ENTER_WINDOW);
                    if paste {
                        input.push(b'\n');
                    } else {
                        let text = String::from_utf8_lossy(&input).replace('\n', "⏎");
                        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&record).unwrap();
                        let _ = writeln!(f, "SUBMIT:{text}");
                        sent.push(text);
                        input.clear();
                    }
                }
                0x15 => input.clear(),
                b'\n' => input.push(b'\n'),
                0x03 => return,
                _ => {
                    input.push(b);
                    typed_here += 1;
                }
            }
        }
        if typed_here >= 2 {
            last_burst = Some(now);
        }
        draw(&input, &sent);
    }
}

// MARK: - Helpers

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

/// A scratch root with a home, HOME and SHELL pointed at it (`/bin/sh`: a quick login shell that
/// reads nothing of the user's). Short: Unix socket paths must stay short.
fn scratch(name: &str) -> PathBuf {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-{name}-{short}"));
    std::fs::create_dir_all(root.join("home")).unwrap();
    std::env::set_var("HOME", root.join("home"));
    std::env::set_var("SHELL", "/bin/sh");
    root
}

fn wait_for<T>(what: &str, secs: u64, mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn screen(state: &Arc<ServerState>, block_id: &str) -> String {
    rpc(state, "block.capture", json!({ "block_id": block_id }))["output"].as_str().unwrap_or_default().to_string()
}

fn first_block(session: &Value) -> String {
    session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string()
}

// MARK: - Typed

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_late_tui_takes_a_paced_enter_as_a_newline_and_the_new_path_submits() {
    let root = scratch("typed");
    let record = root.join("tui-record.txt");
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let exe = std::env::current_exe().unwrap();
    let script = format!(
        "stty raw -echo; exec /usr/bin/env FUGUE_FAKE_PASTE_TUI=1 FAKE_TUI_RECORD='{}' FAKE_TUI_STALL_MS=600 '{}' fake_paste_tui --exact --nocapture --test-threads=1 --quiet",
        record.display(),
        exe.display()
    );
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", script], "cols": 100, "rows": 30 }));
    let block_id = first_block(&session);
    wait_for("the stand-in's input line", 15, || screen(&state, &block_id).contains("› ").then_some(()));
    let bridge = Arc::clone(state.feishu().web_terminal().bridge());
    let prompt = "fix the flaky build and run the tests";

    // The old way: the text, 250 ms, Enter. The TUI reads both at once: a newline, nothing sent.
    let old = {
        let (bridge, id) = (Arc::clone(&bridge), block_id.clone());
        tokio::task::spawn_blocking(move || {
            bridge.write_block(&id, prompt.as_bytes()).unwrap();
            std::thread::sleep(Duration::from_millis(250));
            bridge.write_block(&id, b"\r").unwrap();
        })
    };
    old.await.unwrap();
    std::thread::sleep(Duration::from_millis(1500));
    assert!(!record.exists(), "the paced Enter submitted: {:?}", std::fs::read_to_string(&record));
    let shown = screen(&state, &block_id);
    assert!(shown.contains(&format!("› {prompt}\n")), "the prompt sits in the input with a new line under it: {shown:?}");

    // Emptied, then the new way: Enter once the text shows and the screen is still.
    bridge.write_block(&block_id, b"\x15").unwrap();
    wait_for("the input emptied", 10, || screen(&state, &block_id).trim_end().ends_with('›').then_some(()));
    let snap = bridge.get_block(&block_id).unwrap();
    let (b, text) = (Arc::clone(&bridge), prompt.to_string());
    let started = Instant::now();
    let delivered = tokio::task::spawn_blocking(move || agent_input::deliver_prompt(b.as_ref(), &snap, &text)).await.unwrap().unwrap();
    assert_eq!(delivered, Delivered::Typed { shown: true });
    assert!(started.elapsed() >= Duration::from_millis(600), "Enter waited for the late TUI: {:?}", started.elapsed());
    let lines = wait_for("the prompt submitted", 10, || std::fs::read_to_string(&record).ok().filter(|t| !t.is_empty()));
    assert_eq!(lines, format!("SUBMIT:{prompt}\n"), "submitted whole, no newline added");

    // A prompt of several lines keeps its own newlines and is still submitted once.
    let snap = bridge.get_block(&block_id).unwrap();
    let b = Arc::clone(&bridge);
    let typed = tokio::task::spawn_blocking(move || agent_input::type_and_submit(b.as_ref(), &snap.block_id, "first line\nsecond line", &SubmitTiming::for_text("x")))
        .await
        .unwrap()
        .unwrap();
    assert!(typed.shown);
    wait_for("the second prompt", 10, || std::fs::read_to_string(&record).ok().filter(|t| t.lines().count() == 2));
    assert_eq!(std::fs::read_to_string(&record).unwrap().lines().last(), Some("SUBMIT:first line⏎second line"));
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// Fugue Agents' desktop and Feishu reach typed delivery through `block.submit_prompt` (listed in
/// `server.version`'s features), while the CLI's `legacy_control` `send` stays fire-and-forget
/// (aligned with Ghostty's `input text`: paste-encoded per DEC mode 2004, returning immediately).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_desktop_and_the_cli_submit_through_the_server() {
    let root = scratch("submit");
    let record = root.join("tui-record.txt");
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let features = rpc(&state, "server.version", json!({}))["features"].clone();
    assert!(features.as_array().unwrap().contains(&json!(fugue_server::rpc::SUBMIT_PROMPT_FEATURE)), "{features}");
    let exe = std::env::current_exe().unwrap();
    let script = format!(
        "stty raw -echo; exec /usr/bin/env FUGUE_FAKE_PASTE_TUI=1 FAKE_TUI_RECORD='{}' FAKE_TUI_STALL_MS=600 '{}' fake_paste_tui --exact --nocapture --test-threads=1 --quiet",
        record.display(),
        exe.display()
    );
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", script], "cols": 100, "rows": 30 }));
    let block_id = first_block(&session);
    wait_for("the stand-in's input line", 15, || screen(&state, &block_id).contains("› ").then_some(()));
    let submitted = |n: usize| {
        wait_for("the prompt submitted", 10, || std::fs::read_to_string(&record).ok().filter(|t| t.lines().count() == n));
        std::fs::read_to_string(&record).unwrap().lines().last().unwrap().to_string()
    };

    // The desktop's call (blocking: on the blocking pool, as the transport runs it).
    let (s, id) = (Arc::clone(&state), block_id.clone());
    let reply = tokio::task::spawn_blocking(move || rpc(&s, "block.submit_prompt", json!({ "block_id": id, "text": "review the diff" })))
        .await
        .unwrap();
    assert_eq!(reply["submitted"], json!(true), "{reply}");
    assert_eq!(reply["shown"], json!(true), "{reply}");
    assert_eq!(submitted(1), "SUBMIT:review the diff");
    // A slash command keeps its trailing space (it closes Cursor's and Antigravity's list).
    let (s, id) = (Arc::clone(&state), block_id.clone());
    tokio::task::spawn_blocking(move || rpc(&s, "block.submit_prompt", json!({ "block_id": id, "text": "/compact " }))).await.unwrap();
    assert_eq!(submitted(2), "SUBMIT:/compact ");
    // `bracketed` (the Terminal app's Feishu bridge for a program that asked for it): one paste,
    // its lines kept together, submitted once.
    let (s, id) = (Arc::clone(&state), block_id.clone());
    tokio::task::spawn_blocking(move || rpc(&s, "block.submit_prompt", json!({ "block_id": id, "text": "two\nlines", "bracketed": true }))).await.unwrap();
    assert_eq!(submitted(3), "SUBMIT:two⏎lines");
    // Nothing to type is refused, and nothing is sent.
    let resp = handle_rpc(&state, RpcRequest { id: "t".into(), method: "block.submit_prompt".into(), params: json!({ "block_id": block_id, "text": "  " }) });
    assert!(!resp.ok);

    // `legacy_control` `send` stays fire-and-forget (aligned with Ghostty's `input text`):
    // it returns immediately without waiting on the screen even if an older caller passes `args.submit`.
    let started = Instant::now();
    let reply = fugue_server::legacy_control::run_request_waiting(
        &state,
        json!({ "op": "send", "block": block_id, "text": "run the linter", "args": { "submit": true } }),
    )
    .await
    .unwrap();
    assert!(reply.get("submitted").is_none(), "legacy send does not run blocking submit: {reply}");
    assert_eq!(reply["written"], json!("run the linter".len()));
    assert!(started.elapsed() < Duration::from_millis(500), "legacy send must return immediately: {:?}", started.elapsed());
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// `legacy_control` `send` aligns with Ghostty's `input text`: encodes text via `libghostty-vt`'s
/// paste encoder according to the terminal's live DEC mode 2004 state, and returns immediately.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn legacy_send_uses_ghostty_paste_encoding_per_terminal_mode() {
    let root = scratch("legacy-paste");
    let captured = root.join("stdin.bin");
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let script = format!(
        "stty raw -echo; printf '\\033[?2004hREADY\\n'; exec cat > '{}'",
        captured.display()
    );
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", script], "cols": 80, "rows": 24 }),
    );
    let block_id = first_block(&session);
    wait_for("mode 2004 ready", 10, || screen(&state, &block_id).contains("READY").then_some(()));

    let started = Instant::now();
    let reply = fugue_server::legacy_control::run_request(
        &state,
        json!({ "op": "send", "block": block_id, "text": "line1\nline2" }),
    )
    .unwrap();
    assert_eq!(reply["written"], json!(11));
    assert!(started.elapsed() < Duration::from_millis(500), "send must not block: {:?}", started.elapsed());

    fugue_server::legacy_control::run_request(
        &state,
        json!({ "op": "send-key", "block": block_id, "text": "enter" }),
    )
    .unwrap();

    let expected = b"\x1b[200~line1\nline2\x1b[201~\r".to_vec();
    let got = wait_for("bracketed paste + enter bytes", 10, || {
        std::fs::read(&captured).ok().filter(|b| b.len() >= expected.len())
    });
    assert_eq!(got, expected);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// `block.submit_prompt` without an explicit `bracketed` flag (what Fugue Agents sends) auto-detects
/// DEC mode 2004 on the live terminal, wraps via Ghostty's paste encoder, and still waits for the
/// busy TUI to render the prompt before pressing Enter.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn submit_prompt_auto_detects_mode_2004_and_waits_for_busy_tui() {
    let root = scratch("auto-2004");
    let record = root.join("tui-record.txt");
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let exe = std::env::current_exe().unwrap();
    // Enable DEC mode 2004 before starting the busy stand-in TUI (like Claude Code / Codex / Cursor).
    let script = format!(
        "stty raw -echo; printf '\\033[?2004h'; exec /usr/bin/env FUGUE_FAKE_PASTE_TUI=1 FAKE_TUI_RECORD='{}' FAKE_TUI_STALL_MS=600 '{}' fake_paste_tui --exact --nocapture --test-threads=1 --quiet",
        record.display(),
        exe.display()
    );
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", script], "cols": 100, "rows": 30 }),
    );
    let block_id = first_block(&session);
    wait_for("the stand-in's input line", 15, || screen(&state, &block_id).contains("› ").then_some(()));
    assert!(state.get_block(&block_id).unwrap().bracketed_paste(), "terminal must have mode 2004 active");

    // Omit `bracketed`: server auto-detects mode 2004 -> Ghostty paste-encodes the multiline text
    // (including stripping embedded ESC to space) and waits for the 600ms-stalled TUI before Enter.
    let (s, id) = (Arc::clone(&state), block_id.clone());
    let started = Instant::now();
    let reply = tokio::task::spawn_blocking(move || {
        rpc(&s, "block.submit_prompt", json!({ "block_id": id, "text": "first\nsecond\u{1b}ok" }))
    })
    .await
    .unwrap();
    assert_eq!(reply["submitted"], json!(true), "{reply}");
    assert_eq!(reply["shown"], json!(true), "{reply}");
    assert!(started.elapsed() >= Duration::from_millis(600), "Enter waited for the late TUI: {:?}", started.elapsed());

    let recorded = wait_for("auto-bracketed prompt submitted", 10, || {
        std::fs::read_to_string(&record).ok().filter(|t| !t.is_empty())
    });
    assert_eq!(recorded, "SUBMIT:first⏎second ok\n");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// The Web Shell's Compose box sent with Return (`submitInput`, the page's `pasteText`): the server
/// pastes the text as the box does (bracketed here: the stand-in turned bracketed paste on, as
/// agents and shells do) and presses Return once it shows. The box's old way (the paste, Return
/// 50 ms later) reaches the busy stand-in in one read: Return is held, as Cursor CLI holds it,
/// until the next key comes.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_web_shells_compose_return_submits_through_the_server() {
    let root = scratch("compose");
    let record = root.join("tui-record.txt");
    let state = ServerState::new(root.join("state"), None);
    state.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    state.start_http_listener().await.unwrap();
    let base = state.http_base_url().expect("the HTTP listener's address");
    rpc(&state, "server.set_config", json!({ "codex_app_server": false }));
    let exe = std::env::current_exe().unwrap();
    let script = format!(
        "stty raw -echo; printf '\\033[?2004h'; exec /usr/bin/env FUGUE_FAKE_PASTE_TUI=1 FAKE_TUI_RECORD='{}' FAKE_TUI_STALL_MS=600 '{}' fake_paste_tui --exact --nocapture --test-threads=1 --quiet",
        record.display(),
        exe.display()
    );
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", script], "cols": 100, "rows": 30 }));
    let block_id = first_block(&session);
    let page = fugue_feishu::web_terminal::page_id(&block_id);
    wait_for("the stand-in's input line", 15, || screen(&state, &block_id).contains("› ").then_some(()));
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let http = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap();
    let cookie = http.get(&url).send().await.unwrap().headers().get("set-cookie").and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
    let token = cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap_or_default();
    let nav = format!("{base}/s/{page}/nav");
    let tree: Value = http.get(&nav).header("X-Fugue-Token", &token).send().await.unwrap().json().await.unwrap();
    assert_eq!(tree["tree"]["submitInput"], json!(true), "the tree says the server submits");
    let records = || std::fs::read_to_string(&record).map(|t| t.lines().map(String::from).collect::<Vec<_>>()).unwrap_or_default();

    // The box's old way: the bracketed paste, then Return 50 ms later, read together.
    let bridge = Arc::clone(state.feishu().web_terminal().bridge());
    bridge.write_block(&block_id, b"\x1b[200~run the tests\x1b[201~").unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    bridge.write_block(&block_id, b"\r").unwrap();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert!(records().is_empty(), "the old Return was held: {:?}", records());
    // It goes only with the next key (here Ctrl+U, which then empties nothing).
    bridge.write_block(&block_id, b"\x15").unwrap();
    wait_for("the held Return", 10, || (records().len() == 1).then_some(()));
    assert_eq!(records(), ["SUBMIT:run the tests"]);

    // The new way: the server pastes, waits for the screen, presses Return.
    let post = |body: Value| {
        let (http, nav, token) = (http.clone(), nav.clone(), token.clone());
        async move {
            let resp = http.post(&nav).header("X-Fugue-Token", &token).json(&body).send().await.unwrap();
            (resp.status().as_u16(), resp.json::<Value>().await.unwrap_or(Value::Null))
        }
    };
    let (status, body) = post(json!({ "action": "submitInput", "pane": page, "text": "fix the lint", "bracketed": true })).await;
    assert_eq!((status, body["sent"].clone()), (200, json!(true)), "{body}");
    wait_for("the Compose prompt submitted", 10, || (records().len() == 2).then_some(()));
    assert_eq!(records()[1], "SUBMIT:fix the lint");
    // Several lines stay one paste and are submitted once.
    let (status, _) = post(json!({ "action": "submitInput", "pane": page, "text": "line one\nline two", "bracketed": true })).await;
    assert_eq!(status, 200);
    wait_for("the two lines submitted", 10, || (records().len() == 3).then_some(()));
    assert_eq!(records()[2], "SUBMIT:line one⏎line two");
    // Nothing to send is refused.
    assert_eq!(post(json!({ "action": "submitInput", "pane": page, "text": "\u{1b}" })).await.0, 400);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

// MARK: - Queued

/// A `codex` that records `queue`'s arguments (and says it queued the message), else becomes a
/// TUI: input raw, its thread's writer lock held open as Codex holds it, running as a process the
/// kernel names `codex` (perl through a link of that name) whose argv[0] is this script and whose
/// arguments are the ones it got.
fn stub_codex(root: &Path, thread: &str) -> (PathBuf, PathBuf) {
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let real = root.join("real");
    std::fs::create_dir_all(&real).unwrap();
    std::os::unix::fs::symlink("/usr/bin/perl", real.join("codex")).unwrap();
    let locks = root.join("home/.codex/thread-writer-locks");
    std::fs::create_dir_all(&locks).unwrap();
    let lock = locks.join(format!("{thread}.lock"));
    std::fs::write(&lock, b"").unwrap();
    let rec = root.join("queue-args.txt");
    let stub = bin.join("codex");
    std::fs::write(
        &stub,
        format!(
            "#!/bin/bash\nif [ \"$1\" = queue ]; then\n  printf '%s\\n' \"$@\" >> '{rec}'\n  echo \"Queued message for thread $3\"\n  exit 0\nfi\nstty raw -echo\nexec 3<'{lock}'\nexec -a \"$0\" '{perl}' -e 'sleep 3600' -- \"$@\"\n",
            rec = rec.display(),
            lock = lock.display(),
            perl = real.join("codex").display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    (stub, rec)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_codex_not_on_the_hosted_app_server_gets_prompts_through_its_queue() {
    if !Path::new("/usr/bin/perl").exists() {
        eprintln!("skipped: the stand-in TUI needs /usr/bin/perl");
        return;
    }
    let root = scratch("queue");
    let thread = "01a2b3c4-0000-4000-8000-00000000cafe";
    let (stub, rec) = stub_codex(&root, thread);
    let state = ServerState::new(root.join("state"), None);
    // A Codex typed by hand, or restored by an older build: on its own, not attached.
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": [stub.to_string_lossy(), "resume", thread] }));
    let block_id = first_block(&session);
    let bridge = Arc::clone(state.feishu().web_terminal().bridge());
    let snap = wait_for("the tab to run Codex", 15, || bridge.get_block(&block_id).filter(|b| b.agent.as_deref() == Some("codex")));

    let send = |text: &'static str| {
        let (b, s) = (Arc::clone(&bridge), snap.clone());
        tokio::task::spawn_blocking(move || agent_input::deliver_prompt(b.as_ref(), &s, text))
    };
    assert!(bridge.block_last_user_input_ms(&block_id).is_none());
    assert_eq!(send("fix the build").await.unwrap().unwrap(), Delivered::Queued);
    assert!(bridge.block_last_user_input_ms(&block_id).is_some());
    assert_eq!(send("--help is a prompt here").await.unwrap().unwrap(), Delivered::Queued);
    let args: Vec<String> = std::fs::read_to_string(&rec).unwrap().lines().map(String::from).collect();
    assert_eq!(
        args,
        ["queue", "--thread", thread, "--message=fix the build", "queue", "--thread", thread, "--message=--help is a prompt here"],
        "the stand-in's queue arguments"
    );
    // The TUI's own commands and Codex's shell escape are typed into it.
    assert!(matches!(send("/model").await.unwrap().unwrap(), Delivered::Typed { .. }));
    assert!(matches!(send("!ls").await.unwrap().unwrap(), Delivered::Typed { .. }));
    assert_eq!(std::fs::read_to_string(&rec).unwrap().lines().count(), 8, "nothing more was queued");

    // With Codex hosting explicitly on, a Codex started by Fugue runs attached (`--remote`): never this queue.
    rpc(&state, "server.set_config", json!({ "codex_app_server": true, "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    let attached = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": [stub.to_string_lossy(), "resume", thread] }));
    let attached_id = first_block(&attached);
    wait_for("the attached tab to run Codex", 15, || bridge.get_block(&attached_id).filter(|b| b.agent.as_deref() == Some("codex")));
    assert_eq!(bridge.queue_agent_prompt(&attached_id, "hello").unwrap(), false);
    assert_eq!(std::fs::read_to_string(&rec).unwrap().lines().count(), 8);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// The queue is the one of the folder the TUI keeps its account and conversations in, which may be
/// its own (`CODEX_HOME`): with the usual one, the message would be handed to another account.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_is_queued_in_the_folder_of_the_codex_it_is_for() {
    let root = scratch("qhome");
    let thread = "01a2b3c4-0000-4000-8000-00000000f00d";
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let (rec, tui) = (root.join("queued"), stub_agent::link(&root.join("real"), "codex"));
    let stub = bin.join("codex");
    let script = format!(
        "#!/bin/bash\nif [ \"$1\" = queue ]; then\n  echo \"${{CODEX_HOME-unset}} $4\" >> '{}'\n  echo \"Queued message for thread $3\"\n  exit 0\nfi\nexec -a \"$0\" '{}' {}\n",
        rec.display(),
        tui.display(),
        stub_agent::TUI.join(" ")
    );
    std::fs::write(&stub, script).unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let bridge = Arc::clone(state.feishu().web_terminal().bridge());
    let own = root.join("own");
    for (vars, folder) in [(vec![format!("CODEX_HOME={}", own.display())], own.display().to_string()), (vec![], "unset".to_string())] {
        let mut command = vec!["/usr/bin/env".to_string(), format!("{}={thread}", stub_agent::THREAD)];
        command.extend(vars);
        command.push(stub.display().to_string());
        let block_id = first_block(&rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": command })));
        let snap = wait_for("the tab to run Codex", 15, || bridge.get_block(&block_id).filter(|b| b.agent.as_deref() == Some("codex")));
        wait_for("its screen", 15, || screen(&state, &block_id).contains("STUB READY").then_some(()));
        let _ = std::fs::remove_file(&rec);
        let (b, s) = (Arc::clone(&bridge), snap.clone());
        let sent = tokio::task::spawn_blocking(move || agent_input::deliver_prompt(b.as_ref(), &s, "for this account only")).await.unwrap().unwrap();
        assert_eq!(sent, Delivered::Queued);
        assert_eq!(std::fs::read_to_string(&rec).unwrap(), format!("{folder} --message=for this account only\n"));
    }
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

// MARK: - Waiting on the user

/// A Codex not on the hosted app-server whose rollout holds an async question nobody answered
/// (`request_user_input_async`): the tab waits on the user (blocked, a question, its title) until
/// the reply is in the rollout. The rollout is found as the server finds Codex's (the thread lock
/// the TUI holds open, then `sessions/…/rollout-…-<thread>.jsonl`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unanswered_async_question_puts_a_codex_tab_waiting_on_the_user() {
    if !Path::new("/usr/bin/perl").exists() {
        eprintln!("skipped: the stand-in TUI needs /usr/bin/perl");
        return;
    }
    let root = scratch("ask");
    let thread = "01a2b3c4-0000-4000-8000-0000000a5a5a";
    let (stub, _) = stub_codex(&root, thread);
    let day = root.join("home/.codex/sessions/2026/12/19");
    std::fs::create_dir_all(&day).unwrap();
    let rollout = day.join(format!("rollout-2026-12-19T10-00-00-{thread}.jsonl"));
    let ask = json!({ "type": "response_item", "payload": { "type": "function_call", "name": "request_user_input_async", "call_id": "call_ask",
        "arguments": json!({ "questions": [{ "title": "Keep the old API around?", "options": ["Yes", "No"] }] }).to_string() } });
    std::fs::write(&rollout, format!("{}\n{ask}\n", json!({ "type": "session_meta", "payload": { "id": thread } }))).unwrap();
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": [stub.to_string_lossy(), "resume", thread] }));
    let block_id = first_block(&session);
    let activity = |state: &Arc<ServerState>| rpc(state, "block.activity", json!({ "block_id": block_id }))["activity"].clone();
    let blocked = wait_for("the tab waiting on the user", 20, || Some(activity(&state)).filter(|a| a["phase"] == "blocked"));
    assert_eq!(blocked["blocked"]["kind"], "question", "{blocked}");
    assert_eq!(blocked["blocked"]["message"], "Keep the old API around?", "{blocked}");

    let reply = fugue_agents::codex_ask::reply_text("call_ask", &[(0, "Keep the old API around?", "No")]);
    let user = json!({ "type": "event_msg", "payload": { "type": "item_completed", "item": { "type": "UserMessage", "id": "u1", "content": [{ "type": "text", "text": reply }] } } });
    let mut f = std::fs::OpenOptions::new().append(true).open(&rollout).unwrap();
    writeln!(f, "{user}").unwrap();
    drop(f);
    wait_for("the question answered", 20, || Some(activity(&state)).filter(|a| a["phase"] != "blocked"));
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
