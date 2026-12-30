//! Exercise the actual Window menu, native hit tests, isolated transcript RPC
//! and a second live VT without borrowing an installed workspace's sessions.
use super::*;
// Only populate the isolated server fixture, never the checkout.
fn sample_project(root: &std::path::Path) {
    use std::os::windows::process::CommandExt;
    let git = |args: &[&str]| {
        let result = std::process::Command::new("git")
            .current_dir(root)
            .creation_flags(0x08000000)
            .args(args)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    };
    git(&["init", "--quiet", "--initial-branch=main"]);
    std::fs::create_dir_all(root.join(".git/info")).unwrap();
    std::fs::create_dir_all(root.join("app")).unwrap();
    std::fs::create_dir_all(root.join("templates")).unwrap();
    std::fs::write(root.join("templates/new.md"), "Template").unwrap();
    std::fs::write(
        root.join(".git/info/exclude"),
        "/*\n!/app/\n!/old.txt\n!/templates/\n!/notes.md\n/app/*.svg\n/app/*.md\n/app/*.bin\n",
    )
    .unwrap();
    let path = root.join("app/状态.rs");
    std::fs::write(&path, "pub fn ready() -> bool {\n    false\n}\n").unwrap();
    std::fs::write(root.join("old.txt"), "Before\n").unwrap();
    git(&["add", "--", "app/状态.rs", "old.txt"]);
    std::fs::write(
        &path,
        "pub fn ready() -> bool {\n    // 已完成\n    true\n}\n",
    )
    .unwrap();
    std::fs::remove_file(root.join("old.txt")).unwrap();
    std::fs::write(
        root.join("app/缩放.svg"),
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="840" height="420" viewBox="0 0 840 420">
        <rect width="840" height="420" rx="24" fill="#202e4a"/>
        <path d="M0 320L215 140L390 295L552 172L840 340V420H0Z" fill="#627ada"/>
        <circle cx="624" cy="96" r="48" fill="#ffce74"/>
        <path d="M0 380L164 270L354 372L525 270L660 336L840 238V420H0Z" fill="#a2e2cc"/>
    </svg>"##,
    )
    .unwrap();
    std::fs::write(root.join("app/说明.md"),"# Meridian\n\n**发布说明** · Windows\n\n- 检查文件预览\n- 保留原始缩进\n\n> Ready for review\n\n| 平台 | 状态 |\n| --- | --- |\n| Windows | Passed |\n\n\x60\x60\x60rust\nfn ready() -> bool { true }\n\x60\x60\x60\n\n[查看源文件](状态.rs:2)").unwrap();
    std::fs::write(root.join("app/预览.bin"), b"\0\xff\x02").unwrap();
    std::fs::write(root.join("notes.md"), "Hello\n").unwrap();
}

// Respond to the same RPC as a real host over the isolated duplex transport.
fn reply_todos(wire: &mut tokio::io::DuplexStream, rows: Option<serde_json::Value>) {
    use fugue_protocol::{Frame, FrameKind};
    use serde_json::{json, Value};
    crate::remote::runtime().block_on(async{
        tokio::time::timeout(Duration::from_secs(3),async{
            loop{
                let frame=Frame::read_from(wire).await.unwrap().unwrap();
                assert_ne!(frame.kind,FrameKind::PtyInput);
                if frame.kind!=FrameKind::RpcRequest{continue}
                let request:Value=serde_json::from_slice(&frame.payload).unwrap();
                if request["method"]!="block.todos"{continue}
                assert_eq!(request["params"]["block_id"],"block:focus");
                let response=if let Some(rows)=rows{
                    json!({"id":request["id"],"ok":true,"result":{"block_id":"block:focus","supported":true,"history":rows}})
                }else{json!({"id":request["id"],"ok":false,"error":"fixture unavailable"})};
                Frame::json(FrameKind::RpcResponse,frame.stream_id,&response).unwrap().write_to(wire).await.unwrap();
                break
            }
        }).await.expect("no todo request")
    })
}

// A loopback-only site keeps browser navigation deterministic and offline.
pub(super) struct LocalSite {
    pub(super) origin: String,
    requests: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    recovered: std::sync::Arc<std::sync::atomic::AtomicBool>,
    alive: std::sync::Arc<std::sync::atomic::AtomicBool>,
}
impl LocalSite {
    pub(super) fn recover(&self) {
        self.recovered
            .store(true, std::sync::atomic::Ordering::Release);
    }
    pub(super) fn start() -> Self {
        Self::loopback(1)
    }
    pub(super) fn requests(&self) -> usize {
        self.requests.load(std::sync::atomic::Ordering::Acquire)
    }
    pub(super) fn loopback(octet: u8) -> Self {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind((std::net::Ipv4Addr::new(127, 0, 0, octet), 0)).unwrap();
        let requests = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let received = requests.clone();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        listener.set_nonblocking(true).unwrap();
        let alive = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(true));
        let running = alive.clone();
        let recovered = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let available = recovered.clone();
        std::thread::spawn(move || {
            let mut held = Vec::new();
            let mut sheets = 0;
            while running.load(std::sync::atomic::Ordering::Relaxed) {
                let Ok((mut stream, _)) = listener.accept() else {
                    std::thread::sleep(std::time::Duration::from_millis(15));
                    continue;
                };
                let _ = stream.set_nonblocking(false);
                let _ = stream.set_read_timeout(Some(std::time::Duration::from_millis(300)));
                let mut request = [0; 4096];
                let Ok(size) = stream.read(&mut request) else {
                    continue;
                };
                if size > 0 {
                    received.fetch_add(1, std::sync::atomic::Ordering::Release);
                }
                if request[..size].starts_with(b"GET /slow ") {
                    // Keep the main document provisional until Stop or another navigation.
                    held.push(stream);
                    continue;
                }
                let retry = request[..size].starts_with(b"GET /retry ");
                if retry && !available.load(std::sync::atomic::Ordering::Acquire) {
                    let _=write!(stream,"HTTP/1.1 302 Found\r\nLocation: /retry\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    continue;
                }
                // Each real request gets a unique document title. A fresh navigation
                // is distinguishable from showing the original WebView again.
                let sheet;
                let (name, color, copy) = if request[..size].starts_with(b"GET /sheet ") {
                    sheets += 1;
                    sheet = format!("Sheet {sheets}");
                    (sheet.as_str(), if sheets == 1 { "#fff1d9" } else { "#eee6ff" }, "Review draft")
                } else if retry {
                    ("Restored", "#e1f3ec", "Connection restored")
                } else if request[..size].starts_with(b"GET /two ") {
                    ("Two", "#e6edff", "Package verification")
                } else {
                    ("One", "#e1f3ec", "Launch review")
                };
                let html=format!("<!doctype html><title>Meridian {name}</title><style>body{{background:{color};font:15px 'Segoe UI';color:#173543;margin:38px 24px}}section{{background:white;border-radius:12px;padding:16px;line-height:2}}a{{color:#165c94}}</style><small>MERIDIAN &nbsp; / &nbsp; {name}</small><h1>{copy}</h1><section>Windows build &middot; Passed<br>Release notes &middot; Ready</section><p><a href='/one'>Overview</a> &nbsp; <a href='/two' target='_blank'>Details</a></p>");
                let _=write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Length: {}\r\n\r\n{html}",html.len());
            }
        });
        Self {
            origin,
            requests,
            alive,
            recovered,
        }
    }
}
impl Drop for LocalSite {
    fn drop(&mut self) {
        self.alive
            .store(false, std::sync::atomic::Ordering::Relaxed);
    }
}

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($t:expr,$name:literal) => {{
            wait!(210);
            let hwnd = $t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("agents-", $name)) })
                .await;
        }};
    }
    let (server, pane) = cx
        .background_executor()
        .spawn(async { std::panic::catch_unwind(find_agent::server_pane) })
        .await
        .unwrap();
    sample_project(server.dir.path());
    let (other, mut wire) = TerminalPane::fixture_focus();
    other.fixture_output(
        "Fugue   /   workspace\r\n\r\n$ git status\r\nOn branch main\r\n".as_bytes(),
    );
    let main = view
        .update_in(cx, |v, w, cx| {
            let mut first = SessionModel::local_with_pane("Meridian".into(), pane.clone()).unwrap();
            first.tabs[0].label = Some("Launch review".into());
            let mut second =
                SessionModel::local_with_pane("Workspace".into(), other.clone()).unwrap();
            second.tabs[0].label = Some("Working tree".into());
            v.active_session = first.id;
            v.sessions = vec![first, second];
            v.local_server = None;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.focus_destination(w);
            cx.notify();
            LightTarget::new(w)
        })
        .unwrap();
    tile_roundtrip::activate(main, cx).await;
    wait!(320);
    // The standalone drag driver sends real pointer input only by explicit
    // opt-in. Hold this same workspace open and clear of popovers while it runs.
    if std::env::var_os("FUGUE_CHECK_HELD_CAPTION").is_some() {
        let marker = FuguePreferences::config_path().with_file_name("drag-request");
        std::fs::write(&marker, main.hwnd.to_string()).unwrap();
        for _ in 0..480 {
            if !marker.exists() {
                break;
            }
            wait!(100);
        }
        assert!(!marker.exists(), "caption driver did not finish");
        wait!(300);
        view.update_in(cx, |_, w, _| verify_frame(w, false, "drag-return", false))
            .unwrap();
    }
    for k in ["f10", "left", "left", "home", "down", "down", "down"] {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
            .unwrap();
    }
    shot!(main, "menu");
    view.update_in(cx, |v, w, _| {
        let ActiveOverlay::AppMenu(cat, Some(row)) = v.overlay else {
            panic!("missing Agents menu")
        };
        assert_eq!(
            v.menu_items(cat, w)[row].command,
            Some(AppCommand::OpenAgents)
        );
    })
    .unwrap();
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx))
        .unwrap();
    wait!(470);
    let handle = cx.update(|_, cx| deck::handle(cx).unwrap()).unwrap();
    let (t, width) = handle
        .update(cx, |_, w, _| {
            (LightTarget::new(w), f32::from(w.viewport_size().width))
        })
        .unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    tile_roundtrip::activate(t, cx).await;
    // Sample the transition started by the real click. Do not rely on a
    // screenshot timer racing a 140 ms animation on a busy machine.
    macro_rules! card_frame {
        ($name:literal) => {{
            let animated = handle
                .update(cx, |v, _, cx| v.sample_card($name, Some(0.5), cx))
                .unwrap();
            wait!(130);
            let hwnd = t.hwnd;
            let frame = if animated {
                concat!("agents-", $name, "-half")
            } else {
                concat!("agents-", $name, "-instant")
            };
            cx.background_executor().spawn(async move { capture(hwnd, frame) }).await;
            handle.update(cx, |v, _, cx| v.sample_card($name, None, cx)).unwrap();
        }};
    }
    macro_rules! state {
        () => {
            handle.update(cx, |v, _, _| v.snapshot()).unwrap()
        };
    }
    macro_rules! key {
        ($s:literal) => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx);
                })
                .unwrap();
            wait!(280);
        }};
    }
    for _ in 0..45 {
        if !state!().1.is_empty() {
            break;
        }
        wait!(110);
    }
    let s = state!();
    assert_eq!((s.0, s.4), (Some(pane.id), 2));
    assert!(
        s.1.iter()
            .any(|(user, text)| *user && text.contains("Check Meridian launch")),
        "{:?}",
        s.1
    );
    assert!(s
        .1
        .iter()
        .any(|(user, text)| !*user && text.contains("Meridian tests passed.")));
    assert!(s.1.iter().all(|(_, text)| !text.contains("OtherThread")));
    macro_rules! draft {
        () => {
            handle
                .update(cx, |v, _, _| v.draft_state().unwrap())
                .unwrap()
        };
    }
    macro_rules! input {
        ($text:expr) => {{
            handle
                .update(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                .unwrap();
            wait!(95);
        }};
    }
    macro_rules! running {
        () => {
            handle.update(cx, |v, _, _| v.running_state()).unwrap()
        };
    }
    macro_rules! verify_live_model {
        () => {{
            // A scratch PTY with no external agent. A pending model change may not
            // consume an existing terminal draft, and a held prompt must follow it.
            other.fixture_output("\x1b[?1049h\x1b[2J\x1b[H────────────────────────────────────\r\n› original\r\n────────────────────────────────────\r\nGPT-6-Astra medium · ~/Meridian\x1b[2;11H".as_bytes());
            wait!(485);
            handle.update(cx, |v, _, cx| v.sample_running(cx)).unwrap();
            assert_eq!(running!().0, "GPT-6-Astra");
            assert_eq!(running!().1.as_deref(), Some("medium"));
            key!("ctrl-shift-m");
            key!("ctrl-2");
            assert!(running!().2);
            shot!(t, "live-model-wait");
            other.expect_input(&mut wire, &[]);
            key!("escape");
            key!("ctrl-l");
            input!("检查切换顺序");
            key!("enter");
            assert!(running!().3);
            assert!(draft!().0.is_empty());
            assert_eq!(
                handle
                    .update(cx, |v, _, _| v.snapshot())
                    .unwrap()
                    .1
                    .last()
                    .unwrap()
                    .1,
                "检查切换顺序"
            );
            shot!(t, "live-model-hold");
            other.expect_input(&mut wire, &[]);
            let mut busy = fugue_protocol::BlockActivity::idle(0);
            busy.phase = fugue_protocol::Phase::Blocked;
            let old = other.activity.lock().unwrap().replace(busy);
            other.fixture_output(b"\x1b[2;3H\x1b[K");
            wait!(490);
            other.expect_input(&mut wire, &[]);
            *other.activity.lock().unwrap() = old;
            for _ in 0..64 {
                // Removing a held draft starts asynchronous PTY delivery. Wait
                // for the follow-up Enter frame before inspecting the stream.
                let (text, _, pending, failure) = draft!();
                if !running!().2 && !running!().3 && !pending && failure.is_none() && text.is_empty() {
                    break;
                }
                wait!(110);
            }
            assert!(
                draft!().0.is_empty() && !draft!().2 && draft!().3.is_none() && !running!().4,
                "{:?} {:?}",
                running!(),
                draft!()
            );
            other.expect_input(
                &mut wire,
                &[
                    b"/model codex --reasoning=medium",
                    b"\r",
                    "检查切换顺序".as_bytes(),
                    b"\r",
                ],
            );
            other.fixture_output("\x1b[4;1H\x1b[KGPT-5.4 medium · ~/Meridian\x1b[2;3H".as_bytes());
            wait!(500);
            assert_eq!(running!().0, "GPT-5.4");
            shot!(t, "live-model-ready");
        }};
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-editors") {
        // Take the mouse coordinates from the native IME geometry so the
        // drag exercises real hit-testing at the current display scale.
        macro_rules! selected {
            () => { handle.update(cx, |v, w, cx| v.selected_text_range(false, w, cx).unwrap().range).unwrap() };
        }
        macro_rules! drag_field {
            ($before:literal, $after:literal) => {{
                input!("ab检查xyz");
                let [a, b, c] = handle.update(cx, |v, w, cx| {
                    [1, 3, 5].map(|i| {
                        let p = v.bounds_for_range(i..i, Default::default(), w, cx).unwrap().center();
                        (f32::from(p.x), f32::from(p.y))
                    })
                }).unwrap();
                assert!(a.0 < b.0 && b.0 < c.0, "{} {a:?} {b:?} {c:?}", $before);
                shot!(t, $before);
                t.left_down(a.0, a.1);
                wait!(80);
                t.send(WM_MOUSEMOVE, b.0, b.1, true);
                wait!(120);
                assert_eq!(selected!(), 1..3, "{} move {a:?} {b:?}", $before);
                // No intervening move at c. The button-up sets the final
                // endpoint. A stray held move must not continue the drag.
                t.left_up(c.0, c.1);
                wait!(95);
                assert_eq!(selected!(), 1..5, "{} release", $before);
                t.send(WM_MOUSEMOVE, a.0, a.1, true);
                wait!(90);
                assert_eq!(selected!(), 1..5, "{} stray move", $before);
                t.send(WM_MOUSEMOVE, a.0, a.1, false);
                shot!(t, $after);
                input!("Q");
                let text = handle.update(cx, |v, w, cx| {
                    v.text_for_range(0..4, &mut None, w, cx).unwrap()
                }).unwrap();
                assert_eq!(text, "aQyz", "{}", $before);
                eprintln!("{} selection and replacement passed", $before);
            }};
        }
        key!("ctrl-d");
        key!("ctrl-k");
        drag_field!("editor-command", "editor-command-selected");
        key!("escape");
        t.click(110., 155.);
        wait!(415);
        assert_eq!(state!().0, Some(other.id));
        key!("ctrl-j");
        let height = handle.update(cx, |_, w, _| f32::from(w.viewport_size().height)).unwrap();
        t.click(420., height - 176.);
        wait!(180);
        drag_field!("editor-drawer", "editor-drawer-selected");
        key!("enter");
        other.expect_input(&mut wire, &[b"aQyz\r"]);
        key!("ctrl-j");
        t.click(240., 25.);
        wait!(380);
        assert_eq!(state!().4, 3);
        handle.update(cx, |v, _, cx| v.sample_catalog(cx)).unwrap();
        wait!(320);
        input!("Keep draft");
        let (x, y, ..) = handle.update(cx, |v, _, cx| v.header_sample(cx)).unwrap();
        t.click(x, y);
        wait!(65);
        t.click(x, y);
        wait!(230);
        assert!(handle.update(cx, |v, _, cx| v.header_sample(cx).4).unwrap());
        drag_field!("editor-header", "editor-header-selected");
        key!("escape");
        handle.update(cx, |v, _, cx| v.sample_orchestrator(cx)).unwrap();
        wait!(260);
        key!("ctrl-shift-m");
        macro_rules! model {
            () => { handle.update(cx, |v, w, _| v.model_state(w).unwrap()).unwrap() };
        }
        let (_, agent, x, y, request, _) = model!();
        assert_eq!(agent, "agy");
        assert_eq!(request["model"], "gemini-pro-orchestrator-neon");
        shot!(t, "editor-roles");
        // Select Neon for Executor, then lower only the Planner effort.
        t.click(x + 395., y + 199.);
        wait!(180);
        assert_eq!(model!().4["model"], "gemini-4-neon");
        assert_eq!(model!().4["effort"], "high");
        shot!(t, "editor-single");
        t.click(x + 331., y + 121.);
        wait!(180);
        let params = model!().4;
        assert_eq!(params["model"], "gemini-pro-orchestrator-neon");
        assert!(params["agy_settings"].as_str().unwrap().contains("Neon (Low)"));
        shot!(t, "editor-split");
        handle.update(cx, |v, _, cx| v.sample_quota(false, cx)).unwrap();
        wait!(230);
        shot!(t, "editor-neon");
        t.click(x + 395., y + 96.);
        wait!(240);
        assert_eq!(model!().4["model"], "gemini-pro-orchestrator");
        shot!(t, "editor-carbon");
        handle.update(cx, |v, _, cx| v.sample_quota(true, cx)).unwrap();
        wait!(230);
        shot!(t, "editor-reset");
        handle.update(cx, |v, _, cx| v.sample_command(false, cx)).unwrap();
        wait!(200);
        t.click(x + 23., y + 257.);
        wait!(180);
        assert_eq!(model!().1, "agy");
        key!("ctrl-1");
        wait!(200);
        let params = model!().4;
        assert_eq!(params["command_id"], "work");
        assert_eq!(params["model"], "sample-1");
        assert!(params.get("command").is_none());
        shot!(t, "editor-registered");
        handle.update(cx, |v, _, cx| v.sample_command(true, cx)).unwrap();
        wait!(260);
        shot!(t, "editor-manual");
        t.click(x + 140., y + 236.);
        wait!(160);
        input!("team-2");
        key!("enter");
        wait!(200);
        assert_eq!(model!().4["model"], "team-2");
        assert_eq!(model!().4["command_id"], "work");
        t.click(x + 132., y + 18.);
        wait!(160);
        drag_field!("editor-model", "editor-model-selected");
        key!("escape");
        wait!(290);
        handle.update(cx, |v, _, cx| v.sample_command_failure(cx)).unwrap();
        wait!(270);
        assert_eq!(draft!().0, "Keep draft");
        shot!(t, "editor-rejected");
        key!("ctrl-w");
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-model-submit") {
        t.click(110., 155.);
        wait!(415);
        assert_eq!(state!().0, Some(other.id));
        verify_live_model!();
        key!("ctrl-w");
        eprintln!("Model selection, held draft and ordered PTY submission passed");
        return;
    }
    t.expect_hit(25., 25., false, cx).await;
    t.expect_hit(106., 25., false, cx).await;
    // The editable title takes double clicks. Empty space in the same
    // header must still start a native move.
    let (title_x, title_y, ..) = handle.update(cx, |v, _, cx| v.header_sample(cx)).unwrap();
    t.expect_hit(title_x, title_y, false, cx).await;
    t.expect_hit(width - 500., 23., true, cx).await;
    macro_rules! panel {
        () => {
            handle.update(cx, |v, _, _| v.inspector_state()).unwrap()
        };
    }
    let edge = width - 436.;
    for _ in 0..65 {
        if panel!().1 >= 3 {
            break;
        }
        wait!(90);
    }
    assert!(panel!().0 && panel!().1 >= 3, "{:?}", panel!());
    assert_eq!(panel!().1, 4);
    shot!(t, "changes");
    t.click(edge + 78., 112.);
    wait!(240);
    assert_eq!(panel!().3, 1);
    shot!(t, "collapsed");
    t.click(edge + 78., 112.);
    wait!(190);
    t.click(edge + 89., 66.);
    wait!(190);
    handle
        .update(cx, |v, w, cx| v.replace_text_in_range(None, "状态", w, cx))
        .unwrap();
    wait!(145);
    assert_eq!(panel!().4, "状态");
    shot!(t, "filtered");
    key!("ctrl-k");
    key!("escape");
    assert_eq!(panel!().4, "状态");
    key!("ctrl-a");
    key!("backspace");
    assert!(panel!().4.is_empty(), "Esc must return editing to the file filter");
    key!("escape");
    t.click(edge + 133., 25.);
    wait!(460);
    assert_eq!(panel!().2, 1);
    shot!(t, "files");
    t.click(edge + 58., 144.);
    wait!(460);
    shot!(t, "folder");
    t.click(edge + 58., 144.);
    for _ in 0..35 {
        if panel!().5 > 0 {
            break;
        }
        wait!(90);
    }
    assert_eq!((panel!().2, panel!().5), (2, 5), "{:?}", panel!());
    shot!(t, "preview");
    macro_rules! file_mode {
        () => {
            handle.update(cx, |v, _, _| v.file_state()).unwrap()
        };
    }
    t.send(WM_LBUTTONDOWN, edge + 37., 99., true);
    wait!(90);
    t.send(WM_MOUSEMOVE, edge + 105., 99., true);
    wait!(110);
    t.send(WM_LBUTTONUP, edge + 105., 99., false);
    wait!(125);
    shot!(t, "file-select");
    assert!(file_mode!().2);
    assert!(handle
        .update(cx, |v, _, _| v.draft_state().unwrap().0.is_empty())
        .unwrap());
    t.click(edge + 17., 116.);
    wait!(250);
    let draft = handle
        .update(cx, |v, _, _| v.draft_state().unwrap().0)
        .unwrap();
    macro_rules! chips {
        () => {
            handle.update(cx, |v, _, _| v.chip_info()).unwrap()
        };
    }
    macro_rules! chip_click {
        ($i:expr,$close:expr) => {{
            let (x, y) = handle
                .update(cx, |v, _, _| v.chip_location($i, $close))
                .unwrap();
            t.click(x, y);
            wait!(170);
        }};
    }
    assert!(draft.is_empty(), "{draft}");
    assert_eq!(chips!().0, 1);
    assert_eq!(
        handle
            .update(cx, |v, _, _| v.outgoing_prompt())
            .unwrap()
            .as_deref(),
        Some("@app/状态.rs:L2")
    );
    shot!(t, "citation");
    chip_click!(0, true);
    assert_eq!(chips!().0, 0);
    key!("escape");
    macro_rules! open_file {
        ($index:literal,$mode:literal) => {{
            t.click(edge + 133., 25.);
            wait!(260);
            t.click(edge + 58., 144. + 27. * $index);
            for _ in 0..40 {
                wait!(90);
                if panel!().2 == 2 && file_mode!().0 == $mode {
                    break;
                }
            }
            assert_eq!((panel!().2, file_mode!().0), (2, $mode));
        }};
    }
    open_file!(2., "markdown");
    shot!(t, "file-markdown");
    macro_rules! copied {
        () => {
            handle
                .update(cx, |v, _, _| v.take_preview_copy())
                .unwrap()
                .unwrap()
        };
    }
    t.click(width - 76., 63.);
    wait!(245);
    assert_eq!(
        copied!().text().as_deref(),
        Some(
            std::fs::read_to_string(server.dir.path().join("app/说明.md"))
                .unwrap()
                .as_str()
        )
    );
    shot!(t, "copy-text");
    t.click(width - 130., 63.);
    wait!(255);
    assert_eq!(file_mode!().0, "source");
    shot!(t, "file-source");
    t.click(width - 130., 63.);
    wait!(235);
    assert_eq!(file_mode!().0, "markdown");
    open_file!(1., "picture");
    shot!(t, "file-fit");
    t.click(width - 103., 63.);
    wait!(230);
    assert!(file_mode!().1);
    shot!(t, "file-actual");
    t.click(width - 76., 63.);
    wait!(245);
    let copied_image = copied!();
    let Some(gpui::ClipboardEntry::Image(copy)) = copied_image.entries().first() else {
        panic!("missing PNG");
    };
    let png = image::load_from_memory(copy.bytes()).unwrap();
    assert_eq!((png.width(), png.height()), (840, 420));
    shot!(t, "copy-image");
    t.click(width - 103., 63.);
    wait!(210);
    assert!(!file_mode!().1);
    open_file!(3., "binary");
    shot!(t, "file-unavailable");
    t.click(width - 22., 63.);
    wait!(280);
    assert_eq!(panel!().2, 1);
    eprintln!("Agents files: source selection, line citation, Markdown, source, image fit, actual size, binary and close passed");
    t.click(edge + 43., 25.);
    wait!(210);
    for (from, to) in [(edge, edge - 44.), (edge - 44., edge)] {
        t.send(WM_MOUSEMOVE, from, 284., false);
        wait!(90);
        t.send(WM_LBUTTONDOWN, from, 284., true);
        wait!(100);
        t.send(WM_MOUSEMOVE, to, 284., true);
        wait!(95);
        t.send(WM_LBUTTONUP, to, 284., false);
        wait!(130);
        assert!((panel!().7 - (width - to)).abs() < 1.1, "{:?}", panel!());
        if to < edge {
            shot!(t, "resized");
        }
    }
    key!("ctrl-d");
    assert!(!panel!().0);
    eprintln!("Inspector: repository, fold, filter, directory, preview, line citation, resize and toggle passed");
    shot!(t, "chat");
    // Live conversations use the whole column. Only the launch card is capped at 780.
    let left = 264. + 20.;
    let right = width - 20.;
    // The directory and Git controls sit below the active composer.
    let footer = 26.;
    t.click(left + 24., 825. - footer);
    wait!(230);
    shot!(t, "attachments-menu");
    key!("up");
    shot!(t, "attachments-menu-last");
    key!("up");
    key!("right");
    handle.update(cx, |v, w, cx| {
        assert_eq!(v.add_menu_state(), (true, true, true));
        assert!(v.selected_text_range(false, w, cx).is_none());
        v.replace_and_mark_text_in_range(None, "ni", Some(2..2), w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
        v.replace_text_in_range(None, "你", w, cx);
        assert!(v.draft_state().unwrap().0.is_empty());
    }).unwrap();
    shot!(t, "attachment-changes");
    key!("left");
    assert_eq!(handle.update(cx, |v, _, _| v.add_menu_state()).unwrap(), (true, false, false));
    key!("down");
    t.click(left + 90., 711. - footer);
    wait!(260);
    assert_eq!(
        handle
            .update(cx, |v, _, _| v.draft_state().unwrap().0)
            .unwrap(),
        "/"
    );
    shot!(t, "slash");
    key!("up");
    shot!(t, "slash-last");
    key!("tab");
    assert_eq!(
        handle
            .update(cx, |v, _, _| v.draft_state().unwrap().0)
            .unwrap(),
        "/new"
    );
    t.click(left + 24., 825. - footer);
    wait!(225);
    shot!(t, "slash-disabled");
    key!("home");
    key!("enter");
    assert_eq!(
        handle.update(cx, |v, _, _| v.draft_state().unwrap().0).unwrap(),
        "/new @",
        "menu confirmation should append a mention without submitting the draft"
    );
    key!("ctrl-a");
    key!("backspace");
    key!("ctrl-l");
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "Review\n@状态", w, cx)
        })
        .unwrap();
    wait!(600);
    // Up from line two moves the insertion point even while the result
    // list is open. Down on line one must return to the mention.
    key!("up");
    handle.update(cx, |v, w, cx| {
        assert!(v.selected_text_range(false, w, cx).unwrap().range.end <= 6);
    }).unwrap();
    key!("down");
    handle.update(cx, |v, w, cx| {
        assert!(v.selected_text_range(false, w, cx).unwrap().range.start >= 7);
    }).unwrap();
    t.send(WM_MOUSEMOVE, left + 180., 686., false);
    shot!(t, "mentions");
    key!("tab");
    assert_eq!(chips!().0, 1);
    assert_eq!(
        handle
            .update(cx, |v, _, _| v.outgoing_prompt())
            .unwrap()
            .unwrap(),
        "@app/状态.rs\nReview"
    );
    shot!(t, "mention-added");
    chip_click!(0, true);
    handle
        .update(cx, |v, _, cx| {
            v.sample_files(server.dir.path(), &copied_image, cx)
        })
        .unwrap();
    for _ in 0..55 {
        wait!(90);
        if chips!().1 {
            break;
        }
    }
    assert_eq!(chips!(), (4, true, false));
    handle.update(cx, |v, w, cx| v.check_chip_thumbnails(w, cx)).unwrap();
    shot!(t, "attachments");
    chip_click!(0, false);
    assert!(chips!().2);
    shot!(t, "attachment-open");
    // 840 × 420 fits natively, so the leftmost control is Preview in sidebar.
    t.expect_hit(width - 139., 29., false, cx).await;
    t.click(width - 139., 29.);
    wait!(360);
    for _ in 0..40 {
        wait!(90);
        if !chips!().2 && panel!().0 && panel!().2 == 2 && file_mode!().0 == "picture" {
            break;
        }
    }
    assert_eq!(chips!(), (4, true, false));
    assert!(panel!().0 && panel!().2 == 2 && file_mode!().0 == "picture");
    assert!(handle.update(cx, |v, _, _| v.link_sample().0.ends_with("缩放.svg")).unwrap());
    t.click(width - 22., 63.);
    wait!(250);
    key!("ctrl-d");
    assert!(!panel!().0);
    chip_click!(3, false);
    assert!(chips!().2);
    shot!(t, "attachment-paste");
    t.click(width - 31., 29.);
    wait!(250);
    assert_eq!(chips!(), (4, true, false));
    t.click(110., 155.);
    wait!(380);
    assert_eq!(chips!().0, 0);
    t.click(110., 91.);
    wait!(420);
    assert_eq!(chips!().0, 4);
    shot!(t, "attachments-return");
    for i in (0..4).rev() {
        chip_click!(i, true);
    }
    assert_eq!(chips!().0, 0);
    handle.update(cx, |v, _, cx| v.sample_invalid_paste(cx)).unwrap();
    for _ in 0..30 {
        if chips!().1 {
            break;
        }
        wait!(90);
    }
    assert_eq!(chips!(), (1, true, true));
    shot!(t, "attachment-error");
    key!("escape");
    assert_eq!(chips!(), (1, true, false));
    chip_click!(0, true);
    assert_eq!(chips!(), (0, true, false));
    key!("ctrl-l");
    key!("ctrl-a");
    key!("backspace");
    key!("escape");
    let path = std::fs::read_dir(server.dir.path().join("sessions"))
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .find(|p| std::fs::read_to_string(p).is_ok_and(|s| s.contains("Check Meridian launch")))
        .unwrap();
    {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        for (kind, msg) in [
            ("user_message", "可以发布吗？"),
            ("agent_message", "## 发布检查\n**Meridian** 已完成构建。以下是本次检查结果。\n- 更新了状态文件\n- 保留了原有配置\n\n> 候选版本已就绪。\n\n| 项目 | 结果 |\n| --- | --- |\n| Build | Passed |\n| Tests | 35 |\n\n\x60\x60\x60rust\npub fn ready() -> bool {\n    true\n}\n\x60\x60\x60\n\n检查通过，可以发布。 \x60app/状态.rs:2:7\x60"),
        ] {
            writeln!(file,"{}",serde_json::json!({"type":"event_msg","timestamp":"2026-12-15T10:01:00Z","payload":{"type":kind,"message":msg}})).unwrap();
        }
    }
    for _ in 0..65 {
        if state!().1.iter().any(|(_, m)| m.contains("检查通过")) {
            break;
        }
        wait!(110);
    }
    assert!(
        state!()
            .1
            .iter()
            .any(|(user, m)| !*user && m.contains("检查通过")),
        "{:?}",
        state!().1
    );
    shot!(t, "updated");
    macro_rules! pos {
        ($n:expr) => {
            handle.update(cx, |v, _, _| v.reply_position($n)).unwrap()
        };
    }
    macro_rules! outgoing {
        () => {
            handle
                .update(cx, |v, _, _| v.outgoing_prompt().unwrap())
                .unwrap()
        };
    }
    let (start, y) = pos!(0);
    let (end, _) = pos!("检查通过".len());
    t.send(WM_MOUSEMOVE, start, y, false);
    wait!(210);
    shot!(t, "markdown");
    t.send(WM_LBUTTONDOWN, start, y, true);
    wait!(100);
    t.send(WM_MOUSEMOVE, end, y, true);
    wait!(100);
    t.send(WM_LBUTTONUP, end, y, false);
    shot!(t, "excerpt");
    // Quote and Copy share the trailing edge of the reply footer.
    t.click(right - 84., y + 28.);
    wait!(210);
    shot!(t, "quoted");
    assert_eq!(outgoing!(), "> Quoting part of Codex's reply:\n> 检查通过");
    t.click(right - 29., 718. - footer);
    wait!(185);
    assert_eq!(outgoing!(), "");
    key!("escape");
    let (x, y) = pos!("检查通过，可以发布。 app".len());
    t.right_click(x, y);
    wait!(180);
    key!("home");
    key!("down");
    shot!(t, "file-menu");
    key!("enter");
    assert_eq!(copied!().text().as_deref(), Some("app/状态.rs:2:7"));
    t.right_click(x, y);
    wait!(180);
    key!("escape");
    assert!(!panel!().0);
    t.click(x, y);
    for _ in 0..45 {
        if panel!().0 && panel!().2 == 2 && panel!().5 == 5 {
            break;
        }
        wait!(80);
    }
    wait!(240);
    assert!(
        panel!().0 && panel!().2 == 2 && panel!().5 == 5,
        "{:?}",
        panel!()
    );
    shot!(t, "reply-file");
    t.click(width - 22., 63.);
    wait!(220);
    assert_eq!(panel!().2, 0, "closing a link opened over Changes");
    assert_eq!(panel!().5, 0);
    key!("ctrl-d");
    eprintln!(
        "Agents replies: Markdown, text selection, quote card, removal and linked source passed"
    );
    // A selected excerpt must not be sent until moved to the receiving
    // conversation, and the original thread's input stays independent.
    let (start, y) = pos!(0);
    let (end, _) = pos!("检查通过".len());
    t.send(WM_MOUSEMOVE, start, y, false);
    wait!(170);
    t.send(WM_LBUTTONDOWN, start, y, true);
    wait!(90);
    t.send(WM_MOUSEMOVE, end, y, true);
    wait!(110);
    t.send(WM_LBUTTONUP, end, y, false);
    wait!(100);
    t.click(right - 84., y + 28.);
    wait!(200);
    assert!(outgoing!().ends_with("> 检查通过"));
    t.click(110., 155.);
    wait!(415);
    assert_eq!(state!().0, Some(other.id));
    assert_eq!(outgoing!(), "");
    shot!(t, "waiting-quote");
    t.click(right - 65., 740. - footer);
    wait!(190);
    let moved="> Quoting part of Codex's reply (from another conversation “Launch review” with Codex):\n> 检查通过";
    assert_eq!(outgoing!(), moved);
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "确认发布", w, cx)
        })
        .unwrap();
    let expected_wire = format!("{moved}\n\n确认发布");
    assert_eq!(outgoing!(), expected_wire);
    shot!(t, "moved-quote");
    other.fixture_output(b"\x1b[?2004h");
    key!("enter");
    wait!(210);
    other.expect_input(
        &mut wire,
        &[
            format!("\x1b[200~{expected_wire}\x1b[201~").as_bytes(),
            b"\r",
        ],
    );
    assert_eq!(outgoing!(), "");
    other.fixture_output(b"\x1b[?2004l");
    t.click(110., 91.);
    for _ in 0..60 {
        if state!().1.iter().any(|(_, s)| s.contains("检查通过")) {
            break;
        }
        wait!(90);
    }
    assert_eq!(outgoing!(), "");
    eprintln!("Agents quote transfer: original title, selected excerpt, single receiving PTY and cleared attachments passed");
    macro_rules! drawer {
        () => {
            handle.update(cx, |v, _, _| v.terminal_state()).unwrap()
        };
    }
    key!("ctrl-j");
    assert_eq!((drawer!().0, drawer!().1), (true, 236.));
    shot!(t, "split-terminal");
    // The palette exposes one terminal command. Opening and maximizing
    // via the drawer controls is exercised with real command input below.
    key!("ctrl-k");
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "Hide Terminal Drawer", w, cx)
        })
        .unwrap();
    wait!(160);
    key!("enter");
    wait!(230);
    assert_eq!(drawer!().1, 0.);
    assert!(!state!().3);
    t.click(106., 25.);
    wait!(480);
    assert!(!state!().2);
    shot!(t, "hidden");
    key!("ctrl-b");
    wait!(250);
    assert!(state!().2);
    key!("down");
    assert_eq!(state!().0, Some(other.id));
    assert!(state!().1.is_empty());
    other.fixture_output("Working tree clean\r\n".as_bytes());
    wait!(430);
    assert!(state!().5.contains("Working tree clean"));
    shot!(t, "terminal");
    let height = handle
        .update(cx, |_, w, _| f32::from(w.viewport_size().height))
        .unwrap()
        - footer;
    let center = (width + 264.) / 2.;
    handle
        .update(cx, |v, _, cx| {
            v.reference_line(cx);
            v.reference_line(cx);
        })
        .unwrap();
    wait!(260);
    assert_eq!(chips!().0, 1);
    assert!(draft!().0.is_empty());
    key!("enter");
    wait!(180);
    other.expect_input(&mut wire, &["@app/状态.rs:L2".as_bytes(), b"\r"]);
    assert_eq!(chips!().0, 0);
    key!("escape");
    eprintln!("Agents attachments: separate line chip, deduplication, mention, picture, clipboard, folder, preview, return, remove and send passed");
    key!("ctrl-l");
    input!("/cmp");
    shot!(t, "slash-filter");
    key!("enter");
    assert_eq!(draft!().0, "/compact");
    other.expect_input(&mut wire, &[]);
    key!("enter");
    wait!(190);
    other.expect_input(&mut wire, &[b"/compact", b"\r"]);
    assert!(draft!().0.is_empty());
    input!("/");
    handle.update(cx, |v, _, cx| v.sample_command_list(cx)).unwrap();
    macro_rules! command_thumb {
        () => { handle.update(cx, |v, _, _| v.completion_thumb()).unwrap() };
    }
    key!("up");
    let (gx, gy, offset, _) = command_thumb!();
    assert!((offset + 240.).abs() < 1.);
    t.left_down(gx, gy);
    shot!(t, "slash-grip");
    assert!(command_thumb!().3);
    t.send(WM_MOUSEMOVE, gx, gy - 135., true);
    wait!(100);
    assert!(command_thumb!().2.abs() < 1.);
    // Release outside the panel with no move at that final position.
    t.left_up(gx - 1100., gy - 59.);
    wait!(140);
    let (_, _, y, held) = command_thumb!();
    assert!(!held && (y + 120.).abs() < 2., "release y={y}, held={held}");
    let (gx, gy, _, _) = command_thumb!();
    t.left_down(gx, gy);
    wait!(100);
    t.left_up(gx, gy - 135.);
    wait!(140);
    assert!(command_thumb!().2.abs() < 1.);
    shot!(t, "slash-released");
    assert!(!command_thumb!().3);
    wait!(820);
    shot!(t, "slash-faded");
    assert_eq!(draft!().0, "/");
    key!("down");
    assert!(command_thumb!().2.abs() < 1.);
    key!("down");
    key!("escape");
    assert!(draft!().0.is_empty());
    other.expect_input(&mut wire, &[]);
    key!("escape");
    // Changes arrive via the pane's activity, independently of the transcript.
    macro_rules! todos {
        () => {
            handle.update(cx, |v, _, _| v.todo_state()).unwrap()
        };
    }
    let mut work = fugue_protocol::BlockActivity::idle(0);
    work.phase = fugue_protocol::Phase::Working;
    work.turn = 3;
    work.todos = Some(preview_roundtrip::tasks(2, 12));
    let old_tasks = other.activity.lock().unwrap().replace(work);
    wait!(440);
    assert_eq!(todos!(), Some((false, 12, None)));
    shot!(t, "todos-long");
    let mut list = preview_roundtrip::tasks(1, 4);
    list.items[1].active_text = Some("Reproducing the window issue".into());
    list.explanation =
        Some("Check both light and dark appearances before changing the frame.".into());
    let mut removed = list.items[3].clone();
    removed.status = fugue_protocol::TodoStatus::Cancelled;
    removed.text = "Hidden cancelled item".into();
    list.items.push(removed);
    other.activity.lock().unwrap().as_mut().unwrap().todos = Some(list.clone());
    wait!(425);
    assert_eq!(todos!(), Some((true, 4, None)));
    shot!(t, "todos");
    let history_x = right - 67.;
    for stage in 0..3 {
        t.click(history_x, 617. - footer);
        wait!(275);
        assert_eq!(todos!(), Some((true, 4, Some(-1))));
        if stage == 0 {
            shot!(t, "todos-loading");
        }
        let changes = match stage {
            0 => {
                let mut rows = (0..16).map(|i| serde_json::json!({
                    "text":format!("Inspect earlier change {i}"),
                    "at_ms":1766709600000i64 + i * 60000i64,
                    "to":"pending", "turn":2
                })).collect::<Vec<_>>();
                rows.extend([
                    serde_json::json!({"text":"Read the issue","at_ms":1766710800000i64,"to":"pending","turn":3}),
                    serde_json::json!({"text":"Read the issue","at_ms":1766710860000i64,"from":"pending","to":"completed","turn":3}),
                    serde_json::json!({"text":"Unrelated work","at_ms":1766710890000i64,"from":"pending","turn":3}),
                    serde_json::json!({"text":"Reproduce the failure and check the window controls at both screen scales","at_ms":1766710920000i64,"from":"pending","to":"in_progress","turn":3}),
                ]);
                Some(serde_json::Value::Array(rows))
            }
            1 => Some(serde_json::json!([])),
            _ => None,
        };
        reply_todos(&mut wire, changes);
        wait!(295);
        assert_eq!(todos!(), Some((true, 4, Some([20, 0, -2][stage]))));
        match stage {
            0 => {
                shot!(t, "todos-history");
                key!("end");
                assert_eq!(todos!(), Some((true, 4, Some(20))));
                shot!(t, "todos-history-end");
                key!("home");
                assert_eq!(todos!(), Some((true, 4, Some(20))));
                shot!(t, "todos-history-home");
            }
            1 => {
                shot!(t, "todos-empty");
            }
            _ => {
                shot!(t, "todos-failed");
            }
        }
        if stage == 0 {
            t.click(history_x, 617. - footer);
            wait!(190);
        } else {
            key!("escape");
        }
        assert_eq!(todos!(), Some((true, 4, None)));
    }
    t.click(left + 42., 617. - footer);
    wait!(250);
    assert_eq!(todos!(), Some((false, 4, None)));
    card_frame!("todos");
    shot!(t, "todos-fold");
    t.click(110., 91.);
    wait!(355);
    assert!(todos!().is_none());
    t.click(110., 155.);
    wait!(435);
    assert_eq!(todos!(), Some((false, 4, None)));
    other.activity.lock().unwrap().as_mut().unwrap().todos = Some(preview_roundtrip::tasks(4, 4));
    wait!(420);
    assert_eq!(todos!(), Some((false, 4, None)));
    shot!(t, "todos-done");
    other.activity.lock().unwrap().as_mut().unwrap().turn = 4;
    wait!(440);
    assert!(todos!().is_none());
    shot!(t, "todos-next");
    other.activity.lock().unwrap().as_mut().unwrap().todos = Some(preview_roundtrip::tasks(6, 14));
    wait!(465);
    t.click(right - 23., 716. - footer);
    wait!(295);
    assert_eq!(todos!(), Some((true, 14, None)));
    shot!(t, "todos-scroll");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify()
    })
    .unwrap();
    wait!(440);
    shot!(t, "todos-dark");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        cx.notify()
    })
    .unwrap();
    *other.activity.lock().unwrap() = old_tasks;
    wait!(445);
    assert!(todos!().is_none());
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents todos: header, history RPC, empty and failure, switch, fold, complete, next turn and long list passed");
    macro_rules! goal {
        () => {handle.update(cx, |v,_,_|v.goal_state()).unwrap()};
        ($status:expr) => {{
            other.fixture_output(format!("\x1b[2J\x1b[H────────────────────────────────────\r\n› \r\n────────────────────────────────────\r\n{}\x1b[2;3H",$status).as_bytes());
            wait!(465);
        }};
    }
    let objective = "Bring the Windows title bar and window controls in line with macOS.\nCheck the corners in both light and dark mode.\nKeep the terminal responsive during a drag.\nVerify maximize, restore and minimize on both monitors.";
    goal!("Pursuing goal (12m 30s)");
    handle
        .update(cx, |v, _, cx| v.fixture_goal(Some(objective), cx))
        .unwrap();
    wait!(260);
    assert_eq!(goal!(), Some(("active".into(), false)));
    shot!(t, "goal-active");
    key!("ctrl-l");
    input!("/cmp");
    shot!(t, "goal-command");
    key!("ctrl-enter");
    assert_eq!(draft!().0, "/compact");
    assert_eq!(goal!(), Some(("active".into(), false)));
    other.expect_input(&mut wire, &[]);
    key!("ctrl-a");
    key!("backspace");
    t.click(left + 90., 698. - footer);
    wait!(285);
    assert_eq!(goal!(), Some(("active".into(), true)));
    card_frame!("goal");
    shot!(t, "goal-expanded");
    t.click(right - 22., 645. - footer);
    wait!(280);
    assert_eq!(goal!(), Some(("active".into(), false)));
    key!("ctrl-l");
    input!("Keep this draft");
    goal!("Goal hit usage limits (/goal resume)");
    assert_eq!(goal!(), Some(("paused".into(), false)));
    shot!(t, "goal-paused");
    t.click(right - 80., 677. - footer);
    wait!(510);
    other.expect_input(&mut wire, &[b"/goal resume", b"\r"]);
    assert_eq!(draft!().0, "Keep this draft");
    goal!("Goal achieved (14m)");
    assert_eq!(goal!(), Some(("complete".into(), false)));
    shot!(t, "goal-complete");
    t.click(right - 22., 677. - footer);
    wait!(270);
    assert!(goal!().is_none());
    goal!("Goal achieved (14m)");
    assert!(goal!().is_none());
    shot!(t, "goal-dismissed");
    goal!("Goal active (2s)");
    assert_eq!(goal!(), Some(("active".into(), false)));
    goal!("Idle");
    assert!(goal!().is_none());
    handle
        .update(cx, |v, _, cx| v.fixture_goal(None, cx))
        .unwrap();
    key!("ctrl-l");
    key!("ctrl-a");
    key!("backspace");
    key!("escape");
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents goal: live footer, expand and fold, paused resume bytes, draft isolation, completion and dismiss passed");
    verify_live_model!();
    macro_rules! handoff {
        () => {
            handle.update(cx, |v, _, _| v.switch_state()).unwrap()
        };
    }
    handle
        .update(cx, |v, _, cx| v.switch_sample(1, cx))
        .unwrap();
    key!("ctrl-l");
    input!("Continue with the title bar.");
    key!("ctrl-shift-m");
    input!("长文");
    key!("ctrl-1");
    assert_eq!(
        handle
            .update(cx, |v, w, _| v.model_state(w))
            .unwrap()
            .unwrap()
            .1,
        "claude"
    );
    shot!(t, "handoff-picker");
    key!("escape");
    wait!(225);
    let (carry, edge_x, cy) = handoff!().expect("staged handoff");
    assert!(carry);
    assert!(!running!().2);
    other.expect_input(&mut wire, &[]);
    shot!(t, "handoff-on");
    macro_rules! permission {
        () => {
            handle.update(cx, |v, _, _| v.permission_state()).unwrap()
        };
    }
    let (permission_x, permission_y, _, _) = permission!();
    t.click(permission_x, permission_y);
    wait!(200);
    assert!(permission!().2);
    key!("end");
    key!("enter");
    assert_eq!(permission!().3["permission_mode"], "manual");
    assert_eq!(draft!().0, "Continue with the title bar.");
    t.click(edge_x - 58., cy);
    wait!(250);
    assert!(!handoff!().unwrap().0);
    shot!(t, "handoff-off");
    t.click(edge_x - 58., cy);
    wait!(200);
    assert!(handoff!().unwrap().0);
    key!("ctrl-l");
    key!("enter");
    let sent = crate::workspace_view::deck::Agents::failed_switch(&mut wire);
    wait!(345);
    assert_eq!(sent["model"], "opus");
    assert_eq!(sent["permission_mode"], "manual");
    let sent = sent["prompt"].as_str().unwrap();
    assert!(sent.starts_with("[Context handoff from Codex: Working tree]"));
    assert!(sent.contains("User: Check the corner radius."));
    assert!(sent.ends_with("[Current request]\nContinue with the title bar."));
    assert_eq!(draft!().0, "Continue with the title bar.");
    assert!(draft!().3.is_some());
    shot!(t, "handoff-failed");
    t.click(edge_x - 18., cy);
    wait!(280);
    assert!(handoff!().is_none());
    assert_eq!(draft!().0, "Continue with the title bar.");
    assert!(draft!().3.is_none());
    assert_eq!(running!().0, "GPT-5.4");
    shot!(t, "handoff-cancel");
    key!("ctrl-l");
    key!("ctrl-a");
    key!("backspace");
    // Escape peels off the picker, completion list and staged switch in order.
    // Cancelling a switch must preserve both the draft and keyboard focus.
    key!("ctrl-shift-m");
    input!("长文");
    key!("ctrl-1");
    key!("escape");
    wait!(225);
    assert!(handoff!().is_some() && draft!().1);
    input!("/");
    key!("escape");
    assert!(draft!().0.is_empty() && handoff!().is_some());
    let mut work = fugue_protocol::BlockActivity::idle(0);
    work.phase = fugue_protocol::Phase::Working;
    work.turn = 7;
    let before_switch = other.activity.lock().unwrap().replace(work);
    wait!(440);
    shot!(t, "handoff-working-empty");
    input!("Continue with the title bar.");
    shot!(t, "handoff-working");
    key!("escape");
    wait!(280);
    assert!(handoff!().is_none() && draft!().1);
    assert_eq!(draft!().0, "Continue with the title bar.");
    assert_eq!(running!().0, "GPT-5.4");
    other.expect_input(&mut wire, &[]);
    shot!(t, "handoff-working-cancel");
    *other.activity.lock().unwrap() = before_switch;
    wait!(440);
    shot!(t, "handoff-escape");
    key!("ctrl-a");
    key!("backspace");
    key!("escape");
    handle
        .update(cx, |v, _, cx| v.switch_sample(2, cx))
        .unwrap();
    wait!(360);
    shot!(t, "handoff-history");
    handle
        .update(cx, |v, _, cx| v.switch_sample(0, cx))
        .unwrap();
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents handoff: alternative catalog, summary, single launch, failed reply, intact draft, cancel and history passed");
    macro_rules! hosted {
        () => {
            handle.update(cx, |v, _, _| v.hosted_state()).unwrap()
        };
    }
    handle
        .update(cx, |v, _, cx| v.sample_hosted(45000, false, false, cx))
        .unwrap();
    wait!(250);
    assert_eq!(hosted!(), (true, "45%".into(), None));
    macro_rules! access {
        ($picker:expr) => {
            handle.update(cx, |v, _, _| v.access_fixture($picker)).unwrap()
        };
    }
    shot!(t, "hosted-plan");
    let plan_x = right - 72.;
    t.click(plan_x, height - 35.);
    wait!(175);
    assert!(handle.update(cx, |v, _, _| v.hosted_plan_on()).unwrap());
    t.send(WM_MOUSEMOVE, center, height - 90., false);
    shot!(t, "hosted-plan-on");
    let (access_x, access_y, _, current, inherited) = access!(false);
    assert_eq!(current, "Agent");
    assert!(inherited.get("access_mode").is_none());
    t.click(access_x, access_y);
    wait!(210);
    assert!(access!(false).2);
    shot!(t, "hosted-permissions");
    key!("home");
    key!("enter");
    let (_, _, open, label, next) = access!(false);
    assert!(!open);
    assert_eq!(label, "Agent → Read Only");
    assert_eq!(next["access_mode"], "readOnly");
    assert_eq!(next["plan"], true);
    t.send(WM_MOUSEMOVE, center, height - 90., false);
    shot!(t, "hosted-next-access");
    handle
        .update(cx, |v, _, cx| v.sample_hosted(91000, true, false, cx))
        .unwrap();
    wait!(250);
    assert_eq!(hosted!(), (false, "91%".into(), None));
    shot!(t, "hosted-gate");
    t.click(center, height - 143.);
    wait!(310);
    assert!(hosted!().0);
    card_frame!("hosted");
    shot!(t, "hosted-expanded");
    assert_eq!(access!(false).3, "Agent → Read Only");
    assert!(handle.update(cx, |v, _, _| v.hosted_plan_on()).unwrap());
    t.click(plan_x, height - 35.);
    wait!(175);
    assert!(!handle.update(cx, |v, _, _| v.hosted_plan_on()).unwrap());
    t.send(WM_MOUSEMOVE, center, height - 90., false);
    handle
        .update(cx, |v, _, cx| v.sample_hosted(91000, false, true, cx))
        .unwrap();
    wait!(205);
    key!("ctrl-l");
    shot!(t, "hosted-working");
    input!("Check the title bar.");
    shot!(t, "hosted-steer");
    key!("ctrl-a");
    key!("backspace");
    assert!(draft!().0.is_empty());
    other.expect_input(&mut wire, &[]);
    handle
        .update(cx, |v, _, cx| v.sample_hosted(91000, false, false, cx))
        .unwrap();
    key!("ctrl-shift-m");
    let (_, _, mx, my, _, _) = handle
        .update(cx, |v, w, _| v.model_state(w))
        .unwrap()
        .unwrap();
    t.click(mx + 87., my + 342.);
    wait!(250);
    assert_eq!(hosted!().2.as_deref(), Some("priority"));
    shot!(t, "hosted-speed");
    let (access_x, access_y, _, _, _) = access!(true);
    t.click(access_x, access_y);
    wait!(220);
    assert!(access!(true).2);
    input!("ignored");
    assert!(handle.update(cx, |v, w, _| v.model_state(w).unwrap().0.is_empty()).unwrap());
    shot!(t, "hosted-model-permissions");
    key!("down");
    key!("enter");
    let (_, _, open, label, next) = access!(true);
    assert!(!open);
    assert_eq!(label, "Agent");
    assert_eq!(next["access_mode"], "workspaceWrite");
    assert_eq!(next["speed"], "priority");
    assert!(handle.update(cx, |v, w, _| v.model_state(w)).unwrap().is_some());
    input!("codex");
    assert_eq!(handle.update(cx, |v, w, _| v.model_state(w).unwrap().0).unwrap(), "codex");
    key!("ctrl-a");
    key!("backspace");
    other.expect_input(&mut wire, &[]);
    t.click(mx + 35., my + 342.);
    wait!(240);
    assert_eq!(hosted!().2.as_deref(), Some("default"));
    key!("escape");
    key!("ctrl-l");
    input!("保留我的草稿");
    let buttons = height - 153.;
    handle
        .update(cx, |v, _, cx| v.sample_approval(1, cx))
        .unwrap();
    wait!(300);
    shot!(t, "approval-command");
    t.send(WM_LBUTTONDOWN, left + 32., height - 219., true);
    wait!(90);
    t.send(WM_MOUSEMOVE, left + 112., height - 219., true);
    wait!(105);
    t.send(WM_LBUTTONUP, left + 112., height - 219., false);
    wait!(120);
    assert!(handle.update(cx, |v, _, _| v.approval_selected()).unwrap());
    shot!(t, "approval-selected");
    t.click(left + 48., buttons);
    wait!(200);
    t.click(left + 155., buttons);
    wait!(200);
    shot!(t, "approval-sending");
    handle
        .update(cx, |v, _, cx| v.check_approval("accept", false, cx))
        .unwrap();
    wait!(245);
    shot!(t, "approval-failed");
    handle
        .update(cx, |v, _, cx| v.sample_approval(2, cx))
        .unwrap();
    wait!(250);
    shot!(t, "approval-file");
    t.click(left + 155., buttons);
    wait!(215);
    handle
        .update(cx, |v, _, cx| {
            v.check_approval("accept_for_session", true, cx)
        })
        .unwrap();
    wait!(245);
    shot!(t, "approval-answered");
    handle
        .update(cx, |v, _, cx| v.sample_approval(3, cx))
        .unwrap();
    wait!(265);
    shot!(t, "approval-permissions");
    t.click(left + 145., buttons);
    wait!(245);
    handle
        .update(cx, |v, _, cx| v.check_approval("cancel", true, cx))
        .unwrap();
    assert_eq!(draft!().0, "保留我的草稿");
    other.expect_input(&mut wire, &[]);
    macro_rules! answers {
        () => {
            handle.update(cx, |v, _, _| v.question_state()).unwrap()
        };
    }
    handle
        .update(cx, |v, _, cx| v.sample_questions(false, cx))
        .unwrap();
    wait!(280);
    assert_eq!(answers!().0, ["Title bar", "ok"]);
    shot!(t, "questions-default");
    t.click(left + 115., height - 314.);
    wait!(180);
    assert_eq!(answers!().0, ["Corners", "ok"]);
    t.click(left + 128., height - 267.);
    wait!(190);
    assert_eq!(answers!().1, Some(0));
    key!("enter");
    assert_eq!(answers!().2, 0);
    input!("自定义");
    assert_eq!(answers!().0, ["自定义", "ok"]);
    shot!(t, "questions-custom");
    key!("ctrl-a");
    key!("backspace");
    key!("tab");
    assert_eq!(answers!().1, Some(1));
    handle
        .update(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "jian", Some(4..4), w, cx);
            assert_eq!(v.marked_text_range(w, cx), Some(0..4));
        })
        .unwrap();
    key!("enter");
    assert_eq!(answers!().2, 0);
    shot!(t, "questions-ime");
    input!("检查缩放");
    assert_eq!(answers!().0, ["Corners", "检查缩放"]);
    t.click(110., 91.);
    wait!(390);
    assert_ne!(state!().0, Some(other.id));
    t.click(110., 155.);
    wait!(420);
    assert_eq!(state!().0, Some(other.id));
    handle
        .update(cx, |v, _, cx| v.sample_questions(true, cx))
        .unwrap();
    wait!(235);
    assert_eq!(answers!().0, ["Corners", "检查缩放"]);
    assert_eq!(draft!().0, "保留我的草稿");
    shot!(t, "questions-return");
    t.click(left + 110., height - 197.);
    wait!(155);
    assert_eq!(answers!().1, Some(1));
    key!("enter");
    assert_eq!(answers!().2, 1);
    t.click(right - 56., buttons);
    wait!(155);
    assert_eq!(answers!().2, 1);
    shot!(t, "questions-sending");
    handle
        .update(cx, |v, _, cx| v.check_questions(false, cx))
        .unwrap();
    wait!(200);
    shot!(t, "questions-failed");
    t.click(right - 56., buttons);
    wait!(245);
    handle
        .update(cx, |v, _, cx| v.check_questions(true, cx))
        .unwrap();
    wait!(210);
    shot!(t, "questions-answered");
    assert_eq!(draft!().0, "保留我的草稿");
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents questions: default choice, override, Tab, IME, switch and restore, guarded Return, failed delivery, explicit retry and independent draft passed");
    key!("ctrl-l");
    key!("ctrl-a");
    key!("backspace");
    assert!(draft!().0.is_empty());
    eprintln!("Agents approvals: command selection, profile, request instance, session scope, cancel, duplicate suppression, failure and draft passed");
    handle
        .update(cx, |v, _, cx| v.sample_hosted(-1, false, false, cx))
        .unwrap();
    wait!(255);
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents hosted: plan auto-collapse, manual override, context usage and per-thread Fast/Standard without terminal input passed");
    // All responses go to the in-memory peer. It deliberately withholds one
    // cursor acknowledgement, then redraws a different request.
    macro_rules! menu {
        ($text:expr) => {
            other.fixture_output(
                format!("\x1b[2J\x1b[H{}", $text)
                    .replace('\n', "\r\n")
                    .as_bytes(),
            )
        };
    }
    macro_rules! second {
        () => {
            handle
                .update(cx, |v, _, _| v.dialog_point())
                .unwrap()
                .expect("second PTY choice")
        };
    }
    menu!("Folder access\nD:/Meridian\n\nTrust this folder?\n\n› 1. Trust and continue\n  2. Open restricted");
    wait!(460);
    key!("ctrl-l");
    input!("保留输入");
    key!("enter");
    wait!(190);
    assert_eq!(draft!().0, "保留输入");
    other.expect_input(&mut wire, &[]);
    shot!(t, "dialog-trust");
    let (x, y) = second!();
    t.click(x, y);
    wait!(185);
    other.expect_input(&mut wire, &[b"\x1b[B"]);
    menu!("Folder access\nD:/Meridian\n\nTrust this folder?\n\n  1. Trust and continue\n› 2. Open restricted");
    wait!(325);
    other.expect_input(&mut wire, &[b"\r"]);
    shot!(t, "dialog-done");
    menu!("Hooks need review\n1 hook is new or changed.\n\n› 1. Review hooks\n  2. Trust all and continue\n  3. Continue without trusting");
    wait!(475);
    shot!(t, "dialog-hooks");
    let (x, y) = second!();
    t.click(x, y);
    wait!(945);
    other.expect_input(&mut wire, &[b"\x1b[B"]);
    shot!(t, "dialog-failed");
    menu!("Update available! 1.2 -> 1.3\n\nhttps://example.org/releases\n\n› 1. Update now\n  2. Skip\n  3. Skip until next version");
    wait!(450);
    shot!(t, "dialog-update");
    menu!("Bash command\ngit status --short\nDo you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel");
    wait!(450);
    shot!(t, "dialog-numbered");
    let (x, y) = second!();
    t.click(x, y);
    wait!(225);
    other.expect_input(&mut wire, &[b"2"]);
    assert_eq!(draft!().0, "保留输入");
    menu!("");
    wait!(380);
    macro_rules! form {
        () => {
            handle
                .update(cx, |v, _, _| v.picker_state())
                .unwrap()
                .expect("visible terminal question")
        };
    }
    // The displayed cursor on the first row is not an answer on the card.
    menu!("Question 1/2\nWhich part?\n› 1. Header\n  2. Corners\n  3. None of the above\nEnter to submit");
    wait!(455);
    assert_eq!(form!(), (false, vec![], None));
    shot!(t, "picker-empty");
    t.click(right - 52., buttons);
    wait!(150);
    other.expect_input(&mut wire, &[]);
    t.click(left + 130., height - 236.);
    wait!(180);
    assert_eq!(form!(), (true, vec![1], None));
    shot!(t, "picker-next");
    t.click(left + 132., height - 197.);
    wait!(140);
    input!("恢复位置");
    assert_eq!(form!(), (true, vec![], Some("恢复位置".into())));
    shot!(t, "picker-own");
    t.click(left + 130., height - 236.);
    wait!(160);
    assert_eq!(form!(), (true, vec![1], None));
    t.click(right - 52., buttons);
    wait!(180);
    other.expect_input(&mut wire, &[b"\x1b[B"]);
    menu!("Question 1/2\nWhich part?\n  1. Header\n› 2. Corners\n  3. None of the above\nEnter to submit");
    wait!(385);
    other.expect_input(&mut wire, &[b"\r"]);
    menu!(
        "Question 2/2\nWhich scale?\n› 1. 100%\n  2. 150%\n  3. None of the above\nEnter to submit"
    );
    wait!(465);
    assert_eq!(form!(), (false, vec![], None));
    shot!(t, "picker-last");
    t.click(right - 159., buttons);
    wait!(210);
    other.expect_input(&mut wire, &[b"\x1b"]);
    menu!("");
    wait!(290);
    handle
        .update(cx, |v, _, cx| v.sample_multi_question(cx))
        .unwrap();
    wait!(260);
    assert_eq!(form!(), (false, vec![], None));
    t.click(left + 130., height - 273.);
    wait!(140);
    t.click(left + 130., height - 236.);
    wait!(140);
    t.click(left + 130., height - 197.);
    wait!(150);
    input!("跨屏缩放");
    assert_eq!(form!(), (true, vec![0, 1], Some("跨屏缩放".into())));
    shot!(t, "picker-multi");
    key!("escape");
    handle
        .update(cx, |v, _, cx| v.sample_hosted(-1, false, false, cx))
        .unwrap();
    wait!(250);
    assert_eq!(draft!().0, "保留输入");
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents pickers: empty form, choice, custom override, next, fresh highlight, Escape, multi-select and separate draft passed");
    key!("ctrl-l");
    key!("ctrl-a");
    key!("backspace");
    assert!(draft!().0.is_empty());
    eprintln!("Agents dialogs: draft preserved, arrow acknowledgement, no Enter on missing highlight, numbered key only passed");
    // Alternate the foreground CLI on this in-memory pane only.
    let original = std::mem::replace(&mut *other.program_name.lock().unwrap(), "claude".into());
    macro_rules! live_permission {
        () => { handle.update(cx, |v, _, _| v.running_permission()).unwrap() };
    }
    macro_rules! claude_status {
        ($status:expr) => {{
            other.fixture_output(format!(
                "\x1b[2J\x1b[H────────────────────────────────────\r\n❯ \r\n────────────────────────────────────\r\n{}\x1b[2;3H",
                $status,
            ).as_bytes());
            wait!(415);
        }};
    }
    claude_status!("manual mode on (shift+tab to cycle)");
    let (button_x, button_y, _, _) = live_permission!();
    t.click(button_x, button_y);
    wait!(225);
    assert!(live_permission!().2);
    key!("up");
    key!("enter");
    assert!(live_permission!().3);
    other.expect_input(&mut wire, &[b"\x1b[Z"]);
    shot!(t, "permissions-switching");
    claude_status!("accept edits on (shift+tab to cycle)");
    other.expect_input(&mut wire, &[b"\x1b[Z"]);
    claude_status!("plan mode on (shift+tab to cycle)");
    assert!(!live_permission!().3);
    other.expect_input(&mut wire, &[]);
    shot!(t, "permissions-confirmed");
    claude_status!("Choose a response");
    let (button_x, button_y, _, _) = live_permission!();
    t.click(button_x, button_y);
    wait!(205);
    assert!(!live_permission!().2);
    other.expect_input(&mut wire, &[]);
    assert!(draft!().0.is_empty());
    let mut working = fugue_protocol::BlockActivity::idle(0);
    working.phase = fugue_protocol::Phase::Working;
    let previous = other.activity.lock().unwrap().replace(working);
    menu!("Working on the main task");
    wait!(470);
    macro_rules! side_state {
        () => {
            handle.update(cx, |v, _, _| v.side_state()).unwrap()
        };
    }
    key!("ctrl-l");
    input!("/btw What changed?");
    key!("enter");
    wait!(225);
    other.expect_input(&mut wire, &[b"/btw What changed?", b"\r"]);
    assert!(draft!().0.is_empty());
    assert_eq!(side_state!().unwrap().0, "What changed?");
    menu!("Working on the main task\n▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\n  /btw What changed?\n\n    ✻ Answering…\n\n  Esc to close");
    wait!(350);
    shot!(t, "btw-asking");
    assert!(side_state!().unwrap().2);
    menu!("Working on the main task\n▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\n  /btw What changed?\n\n    Window corners\n    Title bar\x1b[40G↓\n\n  ↑/↓ to scroll · Esc to close");
    wait!(430);
    assert!(side_state!().unwrap().3);
    shot!(t, "btw-partial");
    other.expect_input(&mut wire, &[b"\x1b[B"]);
    menu!("Working on the main task\n▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\n  /btw What changed?\n\n    Title bar\x1b[40G↑\n    Input focus\n\n  ↑/↓ to scroll · Esc to close");
    wait!(425);
    assert_eq!(
        side_state!().unwrap().1,
        "Window corners\nTitle bar\nInput focus"
    );
    input!("Keep working");
    shot!(t, "btw-answer");
    t.click(110., 91.);
    wait!(365);
    assert_eq!(state!().0, Some(pane.id));
    assert!(side_state!().is_none());
    t.click(110., 155.);
    wait!(445);
    assert_eq!(draft!().0, "Keep working");
    assert!(side_state!().unwrap().2);
    t.click(right - 97., 625. - footer);
    wait!(225);
    other.expect_input(&mut wire, &[b" "]);
    menu!("Working on the main task");
    wait!(465);
    assert!(!side_state!().unwrap().2);
    assert_eq!(
        side_state!().unwrap().1,
        "Window corners\nTitle bar\nInput focus"
    );
    shot!(t, "btw-closed");
    t.click(right - 20., 625. - footer);
    wait!(250);
    assert!(side_state!().is_none());
    assert_eq!(draft!().0, "Keep working");
    menu!("▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\n  /btw 临时问题\n\n    ✻ Answering…\n\n  Esc to close");
    wait!(410);
    assert_eq!(side_state!().unwrap().0, "临时问题");
    menu!("");
    wait!(405);
    assert!(!side_state!().unwrap().2);
    shot!(t, "btw-unanswered");
    other.expect_input(&mut wire, &[]);
    *other.program_name.lock().unwrap() = original;
    *other.activity.lock().unwrap() = previous;
    wait!(440);
    assert!(side_state!().is_none());
    assert!(draft!().0.is_empty());
    key!("ctrl-l");
    eprintln!("Agents btw: working Claude, asking, scroll overlap, pane switch, Space, dismiss, external panel and unanswered passed");
    other.fixture_output(b"\x1b[?1049l");
    key!("escape");
    eprintln!("Agents running model: footer, occupied input, blocked state, one setting before one held prompt and confirmation passed");
    other.fixture_output("\x1b[1;32mReady 已连接\x1b[0m\r\n".as_bytes());
    key!("ctrl-j");
    let top = height - 130. - 236.;
    t.click(center, height - 150.);
    wait!(180);
    input!("echo ");
    key!("ctrl-k");
    key!("escape");
    input!("中文");
    assert_eq!(drawer!().2, "echo 中文");
    assert!(draft!().0.is_empty());
    shot!(t, "direct");
    key!("enter");
    assert!(drawer!().2.is_empty());
    t.click(width - 24., height - 150.);
    wait!(180);
    other.expect_input(&mut wire, &["echo 中文\r".as_bytes(), b"\r"]);
    macro_rules! output_at {
        ($needle:expr) => {
            handle.update(cx, |v, _, _| v.drawer_sample($needle)).unwrap().unwrap()
        };
    }
    let (x1, y1, _) = output_at!("Ready 已连接");
    let (x2, y2, _) = output_at!("已连接");
    t.send(WM_MOUSEMOVE, x2, y2, false);
    t.send(WM_LBUTTONDOWN, x2, y2, true);
    wait!(80);
    t.send(WM_MOUSEMOVE, x1, y1, true);
    t.send(WM_LBUTTONUP, x1, y1, false);
    wait!(100);
    assert_eq!(output_at!("Ready 已连接").2.as_deref(), Some("Ready "));
    key!("ctrl-a");
    assert_eq!(output_at!("Ready 已连接").2.as_deref(), Some(state!().5.as_str()));
    shot!(t, "drawer-selected");
    t.click(width - 88., top + 17.);
    wait!(210);
    assert_eq!(copied!().text().as_deref(), Some(state!().5.as_str()));
    other.expect_input(&mut wire, &[]);
    t.send(WM_MOUSEMOVE, center, top, false);
    wait!(80);
    t.send(WM_LBUTTONDOWN, center, top, true);
    wait!(80);
    t.send(WM_MOUSEMOVE, center, top - 64., true);
    wait!(120);
    t.send(WM_LBUTTONUP, center, top - 64., false);
    wait!(180);
    assert!((drawer!().1 - 300.).abs() < 1.1, "{:?}", drawer!());
    shot!(t, "taller");
    t.click(width - 56., top - 64. + 17.);
    wait!(320);
    assert!(state!().3 && drawer!().1 > 600., "{:?}", drawer!());
    assert_eq!(output_at!("Ready 已连接").2.as_deref(), Some(state!().5.as_str()));
    shot!(t, "max-terminal");
    t.click(width - 56., 61.);
    wait!(305);
    assert!(!state!().3 && (drawer!().1 - 300.).abs() < 1.1);
    t.click(width - 24., top - 64. + 17.);
    wait!(320);
    assert!(!drawer!().0 && drawer!().1 == 0.);
    eprintln!(
        "Agents terminal: split, direct PTY, quick key, resize, maximize, restore and close passed"
    );
    t.click(center, height - 90.);
    wait!(230);
    assert!(draft!().1);
    // The green menu must yield to a directly delivered IME update, then
    // to candidate selection if it is reopened over the same composition.
    t.right_click(71., 25.);
    wait!(240);
    handle
        .update(cx, |v, w, cx| {
            assert!(v.layout_menu_open());
            v.replace_and_mark_text_in_range(None, "jian", Some(4..4), w, cx);
            assert!(!v.layout_menu_open());
            assert_eq!(v.marked_text_range(w, cx), Some(0..4));
        })
        .unwrap();
    wait!(175);
    t.right_click(71., 25.);
    shot!(t, "composition-menu");
    assert!(handle.update(cx, |v, _, _| v.layout_menu_open()).unwrap());
    key!("enter");
    assert!(!handle.update(cx, |v, _, _| v.layout_menu_open()).unwrap());
    key!("ctrl-k");
    handle
        .update(cx, |v, w, cx| {
            assert!(v.command_state().is_none(), "search stole IME focus");
            assert_eq!(v.marked_text_range(w, cx), Some(0..4));
        })
        .unwrap();
    key!("escape");
    assert!(draft!().1 && draft!().0.is_empty(), "{:?}", draft!());
    handle
        .update(cx, |v, w, cx| {
            assert_eq!(v.marked_text_range(w, cx), Some(0..4))
        })
        .unwrap();
    shot!(t, "composition");
    handle.update(cx, |v, w, cx| v.fixture_switch_ime_editor(w, cx)).unwrap();
    wait!(200);
    shot!(t, "composition-restored");
    t.right_click(71., 25.);
    wait!(230);
    assert!(handle.update(cx, |v, _, _| v.layout_menu_open()).unwrap());
    input!("检查一下当前目录");
    assert!(!handle.update(cx, |v, _, _| v.layout_menu_open()).unwrap());
    t.send(WM_MOUSEMOVE, center, height - 90., false);
    key!("shift-enter");
    input!("列出最近变更");
    let expected = "检查一下当前目录\n列出最近变更";
    assert_eq!(draft!().0, expected);
    shot!(t, "multiline");
    key!("enter");
    wait!(175);
    assert_eq!(
        draft!().3,
        Some(crate::terminal::agent_prompt::Failure::UnsafePaste)
    );
    assert_eq!(draft!().0, expected);
    other.expect_input(&mut wire, &[]);
    shot!(t, "retained");
    t.click(110., 91.);
    wait!(640);
    assert_eq!(state!().0, Some(pane.id));
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    wait!(390);
    assert!(draft!().0.is_empty());
    key!("ctrl-l");
    input!("/审查");
    shot!(t, "slash-dark");
    key!("tab");
    assert_eq!(draft!().0, "/review");
    key!("ctrl-a");
    input!("live");
    shot!(t, "dark");
    key!("ctrl-j");
    key!("ctrl-d");
    assert_eq!(draft!().0, "live");
    assert!((drawer!().1 - 300.).abs() < 1.1);
    shot!(t, "dark-terminal");
    key!("ctrl-d");
    key!("ctrl-j");
    key!("enter");
    for _ in 0..80 {
        if !draft!().2 && pane.agents_screen().contains("Current Meridian report") {
            break;
        }
        wait!(100);
    }
    assert_eq!(draft!().3, None, "{:?}", draft!());
    assert!(draft!().0.is_empty());
    assert!(
        pane.agents_screen().contains("Current Meridian report"),
        "{}",
        pane.agents_screen()
    );
    // The same logical line occupies multiple painted rows. A single Up
    // must recall the previous prompt and Down must restore the full draft.
    let wrapped = "保留这份草稿".repeat(20);
    input!(&wrapped);
    key!("up");
    assert_eq!(draft!().0, "live");
    key!("down");
    assert_eq!(draft!().0, wrapped);
    shot!(t, "history-wrapped");
    // A soft break has two caret positions at the same UTF-16 offset.
    // Use the platform bounds so this checks IME placement as well.
    {
        let first_y = handle
            .update(cx, |v, w, cx| {
                let r = v.bounds_for_range(0..0, Default::default(), w, cx).unwrap();
                f32::from(r.center().y)
            })
            .unwrap();
        t.left_down(right - 8., first_y);
        wait!(80);
        let end = handle
            .update(cx, |v, w, cx| {
                let range = v.selected_text_range(false, w, cx).unwrap().range;
                let rect = v.bounds_for_range(range.clone(), Default::default(), w, cx).unwrap();
                (range, rect.center())
            })
            .unwrap();
        t.send(WM_MOUSEMOVE, left + 8., first_y + 21., true);
        t.left_up(left + 8., first_y + 21.);
        wait!(95);
        assert!(end.0.is_empty() && end.0.start > 0 && end.0.start < wrapped.encode_utf16().count());
        assert!((f32::from(end.1.y) - first_y).abs() < 1. && f32::from(end.1.x) > center);
        handle
            .update(cx, |v, w, cx| {
                let range = v.selected_text_range(false, w, cx).unwrap().range;
                assert_eq!(range, end.0);
                let start = v.bounds_for_range(range, Default::default(), w, cx).unwrap().center();
                assert!((f32::from(start.y) - first_y - 21.).abs() < 1.);
                assert!(f32::from(start.x) < left + 24.);
            })
            .unwrap();
    }
    key!("ctrl-a");
    input!("第一行\n第二行");
    key!("up");
    assert_eq!(draft!().0, "第一行\n第二行");
    handle
        .update(cx, |v, w, cx| {
            let caret = v.selected_text_range(false, w, cx).unwrap().range;
            assert!(caret.is_empty() && caret.end <= 3, "Up skipped the first line");
        })
        .unwrap();
    key!("ctrl-a");
    input!("保留这份草稿");
    key!("up");
    assert_eq!(draft!().0, "live");
    key!("down");
    assert_eq!(draft!().0, "保留这份草稿");
    key!("escape");
    key!("down");
    assert_eq!(draft!().0, expected);
    other.fixture_output(b"\x1b[?2004h");
    let x = right - 25.;
    t.click(x, height - 35.);
    wait!(440);
    assert_eq!(draft!().3, None);
    assert!(draft!().0.is_empty());
    other.expect_input(
        &mut wire,
        &[format!("\x1b[200~{expected}\x1b[201~").as_bytes(), b"\r"],
    );
    key!("ctrl-l");
    input!("一\n二\n三\n四\n五\n六\n七\n八\n九\n十\n十一");
    shot!(t, "released");
    t.send(WM_MOUSEMOVE, center, height - 90., false);
    shot!(t, "expanded");
    key!("ctrl-a");
    key!("backspace");
    assert!(draft!().0.is_empty());
    key!("ctrl-z");
    assert!(draft!().0.ends_with("十一"));
    key!("escape");
    eprintln!("Agents composer: composition, multiline, failed draft, isolated RPC, keyboard history, one bracketed submit and undo passed");
    {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        let prompt="> Quoting part of Codex's reply (from another conversation “Launch review” with Codex):\n> 检查通过\n\n> 引用 Claude Code 的回复（出自本会话切换 agent 之前与 Claude Code 的对话）：\n> 构建报告\n> Windows 打包完成\n> 终端测试通过\n>\n> 代码审查已完成\n> 剩余工作是核对发布说明。\n\n请把这两条记录合并到发布说明中。";
        writeln!(file,"{}",serde_json::json!({"type":"event_msg","timestamp":"2026-12-15T10:02:00Z","payload":{"type":"user_message","message":prompt}})).unwrap();
    }
    t.click(110., 91.);
    for _ in 0..70 {
        if state!()
            .1
            .iter()
            .any(|(user, s)| *user && s.contains("两条记录"))
        {
            break;
        }
        wait!(100);
    }
    wait!(270);
    macro_rules! fold {
        () => {
            handle.update(cx, |v, _, _| v.sent_fold()).unwrap()
        };
    }
    shot!(t, "sent-quotes");
    let (count, x, y) = fold!();
    assert_eq!(count, 0);
    t.click(x, y);
    wait!(220);
    assert_eq!(fold!().0, 1);
    shot!(t, "sent-expanded");
    let (_, x, y) = fold!();
    t.click(x, y);
    wait!(220);
    assert_eq!(fold!().0, 0);
    assert_eq!(draft!().0, "保留这份草稿");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    wait!(420);
    shot!(t, "sent-light");
    let site = LocalSite::start();
    {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        writeln!(file,"{}",serde_json::json!({"type":"event_msg","timestamp":"2026-12-15T10:03:00Z","payload":{"type":"agent_message","message":format!("[Meridian Web]({}/one)",site.origin)}})).unwrap();
    }
    for _ in 0..65 {
        if state!().1.iter().any(|(_, m)| m.contains("Meridian Web")) {
            break;
        }
        wait!(100);
    }
    wait!(350);
    assert!(state!().1.iter().any(|(_, m)| m.contains("Meridian Web")));
    let (x, y) = pos!(3);
    t.right_click(x, y);
    wait!(180);
    key!("down");
    shot!(t, "web-menu");
    key!("up");
    key!("enter");
    assert_eq!(copied!().text().unwrap(), format!("{}/one", site.origin));
    t.right_click(x, y);
    wait!(180);
    key!("down");
    key!("enter");
    macro_rules! web {
        () => {
            handle.update(cx, |v, _, _| v.web_state()).unwrap()
        };
    }
    macro_rules! ready {
        ($name:literal) => {{
            for _ in 0..200 {
                if web!().is_some_and(|s| s.1 == $name && !s.4 && s.5 .0) {
                    break;
                }
                wait!(100);
            }
            let s = web!().expect("conversation link opened a preview");
            assert!(
                s.1 == $name && !s.4 && s.5 .0 && s.5 .1 >= 400 && s.5 .2 >= 670,
                "{s:?}"
            );
            wait!(280);
        }};
    }
    macro_rules! page_shot {
        ($name:literal) => {{
            shot!(t, $name);
            let path = FuguePreferences::config_path().with_file_name(concat!(
                "agents-",
                $name,
                "-page.png"
            ));
            handle
                .update(cx, |v, _, _| v.capture_browser(t.hwnd, path.clone()))
                .unwrap();
            for _ in 0..45 {
                if path.is_file() {
                    break;
                }
                wait!(90);
            }
            let page = image::open(&path).unwrap();
            let (_, width, height) = web!().unwrap().5;
            assert_eq!((page.width(), page.height()), (width as u32, height as u32));
        }};
    }
    ready!("Meridian One");
    page_shot!("web-start");
    key!("ctrl-l");
    input!(&format!("{}/two", site.origin));
    key!("enter");
    ready!("Meridian Two");
    assert!(web!().unwrap().2);
    page_shot!("web-next");
    t.click(width - 130., 63.);
    ready!("Meridian One");
    assert!(web!().unwrap().3);
    t.click(width - 103., 63.);
    ready!("Meridian Two");
    key!("ctrl-r");
    ready!("Meridian Two");
    key!("ctrl-l");
    input!("unsent search");
    assert_eq!(panel!().4, "unsent search");
    page_shot!("web-address");
    assert_eq!(
        panel!().4,
        "unsent search",
        "navigation or focus change overwrote the address before Escape"
    );
    key!("escape");
    assert_eq!(panel!().4, format!("{}/two", site.origin));
    key!("ctrl-d");
    assert!(!web!().unwrap().5 .0);
    unsafe {
        use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::*};
        let pt = POINT {
            x: ((width - 180.) * t.scale) as i32,
            y: (360. * t.scale) as i32,
        };
        assert_eq!(
            ChildWindowFromPointEx(t.hwnd as _, pt, CWP_SKIPINVISIBLE | CWP_SKIPTRANSPARENT)
                as isize,
            t.hwnd,
            "hidden preview intercepted input"
        );
    }
    key!("ctrl-d");
    ready!("Meridian Two");
    t.click(edge + 133., 25.);
    wait!(360);
    assert!(!web!().unwrap().5 .0);
    t.click(edge + 199., 25.);
    ready!("Meridian Two");
    t.click(110., 155.);
    wait!(380);
    assert!(web!().is_none());
    t.click(110., 91.);
    ready!("Meridian Two");
    assert!(web!().unwrap().2);
    page_shot!("web-return");
    t.click(width - 22., 63.);
    wait!(310);
    assert!(web!().is_none());
    assert_eq!(panel!().2, 1, "closing a webpage restores Files");
    assert_eq!(draft!().0, "保留这份草稿");
    wait!(420);
    // Open a file under app/, then leave it in source mode. The second
    // conversation has no preview and can change the shared return tab.
    t.click(edge + 58., 144.);
    wait!(410);
    open_file!(2., "markdown");
    t.click(width - 130., 63.);
    wait!(300);
    assert_eq!(file_mode!().0, "source");
    let lines = panel!().5;
    assert!(lines > 10);
    t.click(110., 155.);
    wait!(410);
    assert_eq!(state!().0, Some(other.id));
    assert_eq!((panel!().2, panel!().5), (1, 0));
    t.click(edge + 43., 25.);
    wait!(235);
    assert_eq!(panel!().2, 0);
    t.click(110., 91.);
    wait!(460);
    assert_eq!(state!().0, Some(pane.id));
    assert_eq!(
        (panel!().2, panel!().5, file_mode!().0),
        (2, lines, "source")
    );
    assert_eq!(draft!().0, "保留这份草稿");
    shot!(t, "preview-return");
    t.click(edge + 43., 25.);
    wait!(235);
    t.click(110., 155.);
    wait!(360);
    t.click(110., 91.);
    wait!(510);
    assert_eq!((panel!().2, panel!().5), (0, lines));
    shot!(t, "preview-hidden");
    t.click(edge + 199., 25.);
    wait!(255);
    assert_eq!((panel!().2, file_mode!().0), (2, "source"));
    t.click(width - 22., 63.);
    wait!(255);
    assert_eq!((panel!().2, panel!().5), (0, 0));
    shot!(t, "preview-closed");
    eprintln!("Preview ownership: isolated text and image copies, preserved source, shared tab, hidden preview and close passed");
    key!("ctrl-d");
    eprintln!("Agents web: embedded link, address, history, reload, cancel, panel, owner, close and draft passed");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    let mut blocked = fugue_protocol::BlockActivity::idle(now - 126_000);
    blocked.phase = fugue_protocol::Phase::Blocked;
    blocked.seen = false;
    let mut running = fugue_protocol::BlockActivity::idle(now - 3_700_000);
    running.phase = fugue_protocol::Phase::Working;
    let first_activity = pane.activity.lock().unwrap().replace(running);
    let second_activity = other.activity.lock().unwrap().replace(blocked);
    wait!(440);
    macro_rules! activity {
        () => {
            handle.update(cx, |v, _, _| v.activity_state()).unwrap()
        };
    }
    t.expect_hit(180., 25., false, cx).await;
    t.click(180., 25.);
    wait!(380);
    assert_eq!(activity!(), (true, 2, 2));
    shot!(t, "activity");
    t.click(68., 62.);
    wait!(425);
    assert_eq!(activity!(), (true, 2, 1));
    shot!(t, "activity-fold");
    key!("ctrl-.");
    assert_eq!(activity!(), (false, 2, 2));
    t.click(55., 62.);
    wait!(420);
    assert_eq!(activity!(), (false, 2, 1));
    shot!(t, "session-fold");
    key!("ctrl-.");
    assert_eq!(activity!(), (true, 2, 1));
    t.click(68., 62.);
    wait!(420);
    assert_eq!(activity!(), (true, 2, 2));
    key!("ctrl-.");
    assert_eq!(activity!(), (false, 2, 1));
    t.click(55., 62.);
    wait!(420);
    assert_eq!(activity!(), (false, 2, 2));
    *pane.activity.lock().unwrap() = first_activity;
    *other.activity.lock().unwrap() = second_activity;
    wait!(380);
    eprintln!("Agents menu and activity: copy original path and URL, escape, open, fold and independent group state passed");
    macro_rules! commands {
        () => {
            handle.update(cx, |v, _, _| v.command_state()).unwrap()
        };
    }
    t.expect_hit(210., 25., false, cx).await;
    t.click(210., 25.);
    wait!(350);
    // Two conversations, seven standard actions and the terminal drawer.
    assert_eq!(commands!(), Some((10, 0)));
    shot!(t, "commands");
    key!("up");
    assert_eq!(commands!(), Some((10, 9)));
    shot!(t, "commands-end");
    input!("没有这个命令");
    assert_eq!(commands!(), Some((0, 0)));
    shot!(t, "commands-empty");
    key!("enter");
    assert!(commands!().is_some());
    key!("ctrl-a");
    input!("working workspace");
    assert_eq!(commands!(), Some((1, 0)));
    shot!(t, "commands-match");
    key!("enter");
    assert_eq!(state!().0, Some(other.id));
    key!("ctrl-k");
    shot!(t, "commands-other");
    input!("Meridian launch");
    key!("enter");
    assert_eq!(state!().0, Some(pane.id));
    assert_eq!(draft!().0, "保留这份草稿");
    key!("ctrl-k");
    input!("hide sidebar");
    key!("enter");
    assert!(!state!().2);
    key!("ctrl-b");
    wait!(300);
    assert!(state!().2);
    t.expect_hit(240., 25., false, cx).await;
    t.click(240., 25.);
    wait!(340);
    assert_eq!(state!().4, 3);
    let pending = state!().0;
    assert_ne!(pending, Some(pane.id));
    handle.update(cx, |v, _, cx| v.sample_catalog(cx)).unwrap();
    wait!(320);
    input!("保留新建标签的草稿");
    assert_eq!(draft!().0, "保留新建标签的草稿");
    shot!(t, "pending-tab");
    macro_rules! picker {
        () => {
            handle.update(cx, |v, w, _| v.model_state(w)).unwrap()
        };
    }
    key!("ctrl-shift-m");
    let (_, agent, x, y, request, _) = picker!().expect("model popover");
    assert_eq!(agent, "codex");
    assert_eq!(request["model"], "astra");
    shot!(t, "models");
    t.send(WM_MOUSEMOVE, x + 100., y + 97., false);
    shot!(t, "models-hover");
    key!("ctrl-2");
    assert_eq!(picker!().unwrap().4["model"], "codex");
    t.click(x + 374., y + 115.);
    wait!(240);
    assert_eq!(picker!().unwrap().4["effort"], "high");
    t.click(x + 87., y + 342.);
    wait!(240);
    assert_eq!(picker!().unwrap().4["speed"], "priority");
    t.click(x + 242., y + 97.);
    wait!(220);
    assert_eq!(picker!().unwrap().5, 1);
    shot!(t, "models-choice");
    input!("no-such-model-987");
    shot!(t, "models-empty");
    key!("ctrl-a");
    input!("长文");
    // Rail changes preserve both the query and cross-provider shortcuts.
    t.click(x + 21., y + 22.);
    wait!(180);
    assert_eq!(picker!().unwrap().0, "长文");
    shot!(t, "models-query");
    key!("ctrl-1");
    assert_eq!(picker!().unwrap().1, "claude");
    assert_eq!(picker!().unwrap().4["model"], "opus");
    shot!(t, "models-claude");
    key!("escape");
    assert!(picker!().is_none());
    let (permission_x, permission_y, _, launch) = permission!();
    assert!(launch.get("permission_mode").is_none());
    t.click(permission_x, permission_y);
    wait!(225);
    assert!(permission!().2);
    shot!(t, "permissions-default");
    key!("up");
    shot!(t, "permissions-wrap");
    key!("escape");
    assert!(!permission!().2);
    assert!(permission!().3.get("permission_mode").is_none());
    t.click(permission_x, permission_y);
    wait!(200);
    key!("end");
    key!("up");
    key!("enter");
    assert!(!permission!().2);
    assert_eq!(permission!().3["permission_mode"], "plan");
    shot!(t, "permissions-plan");
    assert_eq!(draft!().0, "保留新建标签的草稿");
    key!("ctrl-l");
    key!("ctrl-a");
    input!("/");
    shot!(t, "slash-claude");
    input!("btw");
    key!("tab");
    wait!(260);
    assert_eq!(draft!().0, "/btw ");
    key!("ctrl-a");
    input!("保留新建标签的草稿");
    eprintln!("Agents slash: plus menu, wrap, Tab, Enter, single terminal write, escape, Chinese filter and Claude arguments passed");
    key!("ctrl-shift-m");
    let (_, _, x, y, _, _) = picker!().unwrap();
    t.click(x + 21., y + 22.);
    wait!(240);
    shot!(t, "models-favorites");
    key!("ctrl-1");
    assert_eq!(picker!().unwrap().1, "codex");
    assert!(picker!().unwrap().4.get("permission_mode").is_none());
    t.click(x - 20., y + 50.);
    wait!(330);
    assert!(picker!().is_none());
    assert_eq!(draft!().0, "保留新建标签的草稿");
    eprintln!(
        "Agents models: effort, speed, favorites, cross-agent search, dismissal and draft passed"
    );
    key!("ctrl-shift-n");
    assert_eq!(state!().4, 4);
    assert!(draft!().0.is_empty());
    shot!(t, "pending-session");
    key!("ctrl-w");
    assert_eq!(state!().0, pending);
    assert_eq!(draft!().0, "保留新建标签的草稿");
    key!("ctrl-l");
    key!("ctrl-k");
    input!("ctrl+t");
    assert_eq!(commands!(), Some((1, 0)));
    key!("escape");
    assert!(commands!().is_none());
    assert!(draft!().1, "the composer should regain focus after Esc");
    assert_eq!(draft!().0, "保留新建标签的草稿");
    key!("ctrl-w");
    assert_eq!(state!().4, 2);
    assert_eq!(state!().0, Some(pane.id));
    assert_eq!(draft!().0, "保留这份草稿");
    other.expect_input(&mut wire, &[]);
    eprintln!("Agents commands: search, wrapping, empty state, switching, sidebar, isolated pending tabs and close passed");
    t.click(110., 155.);
    wait!(395);
    assert_eq!(state!().0, Some(other.id));
    eprintln!("Agents sent cards: legacy and current headings, collapse, expansion, light and dark passed");
    // Return on the selected sidebar conversation reveals its terminal.
    assert!(!draft!().1);
    key!("enter");
    wait!(420);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(
            v.active_session().unwrap().focused_pane().unwrap().id,
            other.id
        );
        v.execute_command(AppCommand::OpenAgents, w, cx);
    })
    .unwrap();
    wait!(410);
    cx.update(|_, cx| assert_eq!(deck::handle(cx).unwrap().window_id(), handle.window_id()))
        .unwrap();
    key!("ctrl-w");
    wait!(320);
    cx.update(|_, cx| assert!(deck::handle(cx).is_none()))
        .unwrap();
    view.update_in(cx, |v, _, _| assert_eq!(v.sessions.len(), 2))
        .unwrap();
    drop(server);
    eprintln!("Agents: Window menu, caption, server refresh, role separation, VT, sidebar, appearance, reveal, reuse and close passed");
}
