//! Exercise editing in a real Codex composer with no account and no model
//! requests. Only the disposable terminal receives keys. Never send Return.
use super::*;
use windows_sys::Win32::UI::{
    Input::KeyboardAndMouse::{MapVirtualKeyW, MAPVK_VK_TO_VSC, VK_BACK, VK_LEFT},
    WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
};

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
    macro_rules! until {
        ($label:literal, $test:expr) => {{
            let start = std::time::Instant::now();
            while !($test) {
                assert!(start.elapsed() < Duration::from_secs(14), $label);
                wait!(75);
            }
            eprintln!("Draft passed {}", $label);
        }};
    }
    let exe = std::env::var("FUGUE_TEST_CODEX").unwrap();
    let mut server = host_roundtrip::Sandbox::new();
    let cwd = server.dir.path().join("Editing");
    std::fs::create_dir(&cwd).unwrap();
    // The capture path can be arbitrarily long. Codex appends a socket
    // path under CODEX_HOME, which must fit in sockaddr_un even on Windows.
    let capture_dir = std::path::PathBuf::from(std::env::var_os("FUGUE_GPUI_DEV_DIR").unwrap());
    let suffix = r"\.tmpXXXXXX\app-server-control\app-server-control.sock";
    let home = tempfile::tempdir_in(if capture_dir.to_string_lossy().len() + suffix.len() < 108 {
        &capture_dir
    } else {
        server.dir.path()
    }).unwrap();
    let config = format!(
        r#"check_for_update_on_startup = false
model = "gpt-5.4"
model_provider = "fixture"
sandbox_mode = "read-only"
[model_providers.fixture]
name = "Fugue offline"
base_url = "http://127.0.0.1:1/v1"
wire_api = "responses"
requires_openai_auth = false
[projects.{}]
trust_level = "trusted"
"#,
        serde_json::to_string(&cwd).unwrap()
    );
    std::fs::write(home.path().join("config.toml"), config).unwrap();
    let client = server.start_isolated(true);
    // Keep this disposable CLI in the PTY on versions that support it.
    // Older versions run in-process by default and reject --no-daemon.
    let program = format!(
        "$env:CODEX_HOME='{}'; $cli='{}'; $opts=@('--no-alt-screen'); \
         if (& $cli --help | Select-String -SimpleMatch -Quiet -Pattern '--no-daemon') {{ $opts+='--no-daemon' }}; \
         1..120 | ForEach-Object {{ [Console]::WriteLine(\"history-row-$_\") }}; & $cli @opts",
        home.path().to_string_lossy().replace('\'',"''"), exe.replace('\'',"''")
    );
    let snap: fugue_protocol::SessionSnapshot = serde_json::from_value(
        client
            .call_rpc(
                "session.create",
                serde_json::json!({
                    "label":"Draft", "cwd":cwd,"cols":110,"rows":32,
                    "command":["powershell.exe","-NoLogo","-NoProfile","-Command",program]
                }),
            )
            .unwrap(),
    )
    .unwrap();
    let session = SessionModel::from_server_snapshot(&snap, client.clone()).unwrap();
    let session_id = session.id;
    let pane = session.focused_pane().unwrap();
    let (target, old) = view
        .update_in(cx, |v, w, cx| {
            let old = v.active_session;
            v.active_session = session.id;
            v.sessions.push(session);
            w.activate_window();
            v.focus_handle.focus(w);
            cx.notify();
            (LightTarget::new(w), old)
        })
        .unwrap();
    let key = |vk: u16| unsafe {
        let scan = MapVirtualKeyW(vk.into(), MAPVK_VK_TO_VSC) as isize;
        let down = 1 | (scan << 16) | if vk == VK_LEFT { 1 << 24 } else { 0 };
        for (msg, flags) in [(WM_KEYDOWN, down), (WM_KEYUP, down | (3 << 30))] {
            assert_ne!(PostMessageW(target.hwnd as _, msg, vk.into(), flags), 0);
        }
    };
    let contains = |s: &str| pane.search(s).total() > 0;
    macro_rules! shot {
        ($name:literal) => {{
            wait!(270);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    until!(
        "Codex composer ready",
        contains("OpenAI Codex") && contains("? for shortcuts") && pane.history().range > 20
    );
    assert!(client.supports_agent_meta());
    until!("Codex title and foreground program", pane.program_title() == "Codex"
        && *pane.program_name.lock().unwrap() == "codex");
    tile_roundtrip::activate(target, cx).await;
    until!(
        "draft focus",
        view.update_in(cx, |v, _, _| v.terminal_focus.owns(&pane))
            .unwrap()
    );
    for &vk in b"FUGUE123" {
        key(vk.into());
        wait!(42);
    }
    until!("native input echoed", contains("fugue123"));
    shot!("pty-draft");
    key(VK_LEFT);
    key(VK_BACK);
    until!("edit before final digit", contains("fugue13"));
    let mirror = pane.mirror();
    mirror.scroll_to(17);
    let reader = mirror.history().offset;
    strip_scroll::wheel(target, 320., 310., 360);
    until!("wheel moved into scrollback", pane.history().offset > 0);
    view.update_in(cx, |_, _, _| pane.scroll_to(usize::MAX))
        .unwrap();
    wait!(200);
    shot!("pty-draft-history");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "zhongwen", Some(8..8), w, cx);
        assert!(
            v.terminal_ime_layout(w).is_some(),
            "candidate anchor before repaint"
        );
        assert_eq!(pane.history().offset, 0);
        assert_eq!(mirror.history().offset, reader);
        assert!(!v.blink.hidden());
    })
    .unwrap();
    shot!("pty-draft-marked");
    assert!(!contains("zhongwen"), "preedit was sent to the PTY");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "中文", w, cx))
        .unwrap();
    until!("Chinese IME inserted once", contains("fugue1中文3"));
    let chord = |cx: &mut gpui::AsyncWindowContext, name: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(name).unwrap(), cx))
            .unwrap()
    };
    chord(cx, "ctrl-t");
    until!(
        "another tab owns input",
        view.update_in(cx, |v, _, _| v
            .focused_pane()
            .is_some_and(|p| p.id != pane.id))
            .unwrap()
    );
    chord(cx, "ctrl-1");
    until!(
        "restored the same terminal",
        view.update_in(cx, |v, _, _| v.terminal_focus.owns(&pane)
            && v.ime_preedit.is_none())
            .unwrap()
    );
    key(b'Z' as u16);
    until!(
        "tab preserved unsent text and caret",
        contains("fugue1中文z3")
    );
    shot!("pty-draft-restored");
    let output = client
        .call_rpc(
            "block.format",
            serde_json::json!({"block_id":pane.block_id,"format":"viewport","trim":true}),
        )
        .unwrap();
    assert_eq!(
        output["output"]
            .as_str()
            .unwrap()
            .matches("fugue1中文z3")
            .count(),
        1
    );
    // Keep Find open across replacement. A new stream can reuse both
    // the block UUID and its content revision. The match is in history,
    // so recomputing its count alone would leave it invisible.
    chord(cx, "ctrl-f");
    let query = "history-row-15";
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, query, w, cx)).unwrap();
    until!("Find revealed the offscreen row", view.update_in(cx, |v, _, _| {
        v.find_bars.get(&pane.id).is_some_and(|b| b.count() == "Match 1 of 1"
            && b.search.screen == pane.search_screen()) && pane.history().offset > 0
    }).unwrap());
    assert_eq!(mirror.history().offset, reader);
    shot!("pty-draft-find");
    drop(mirror);

    // Break just the disposable workspace pipe. Rejoin through the normal
    // subscription worker without launching another CLI or retyping the draft.
    client.disconnect();
    let pipe = server.pipe.clone();
    let remote_id = snap.session_id.clone();
    let (client, replacement) = cx.background_executor().spawn(async move {
        let (client, _) = crate::remote::runtime()
            .block_on(FugueClient::connect_windows_pipe(&pipe)).unwrap();
        client.fetch_info().unwrap();
        let snapshot = serde_json::from_value(client.call_rpc(
            "session.view", serde_json::json!({"session_id":remote_id}),
        ).unwrap()).unwrap();
        (client, snapshot)
    }).await;
    let previous = view.update_in(cx, |v, _, cx| {
        let previous = v.local_server.replace(client.clone());
        v.structures.rejoin(&client, session_id, replacement);
        cx.notify();
        previous
    }).unwrap();
    until!("rejoined the same Codex draft", view.update_in(cx, |v, _, _| {
        v.focused_pane().is_some_and(|p| {
            p.id == pane.id && !p.shares_terminal(&pane) && p.stream_connected()
                && p.search("fugue1中文z3").total() > 0
        })
    }).unwrap());
    let resumed = view.update_in(cx, |v, _, _| v.focused_pane().unwrap()).unwrap();
    assert_ne!(pane.search_screen(), resumed.search_screen());
    until!("Find revealed the replacement grid", view.update_in(cx, |v, _, _| {
        matches!(&v.overlay, ActiveOverlay::Find { pane: id, query: text } if *id == pane.id && text == query)
            && v.find_bars.get(&pane.id).is_some_and(|b| b.count() == "Match 1 of 1"
                && b.search.screen == resumed.search_screen())
            && resumed.history().offset > 0
    }).unwrap());
    // Deliver a late program change in the same event as a refresh.
    // A painted match must not disappear for even one render or jump
    // to a different row as the transcript provider comes and goes.
    view.update_in(cx, |v, _, cx| {
        let original = resumed.program_name.lock().unwrap().clone();
        let offset = resumed.history().offset;
        for program in ["powershell", "codex", "powershell", &original] {
            *resumed.program_name.lock().unwrap() = program.to_owned();
            v.refresh_find(&resumed, cx);
            assert_eq!(v.find_bars[&pane.id].count(), "Match 1 of 1");
            assert_eq!(resumed.history().offset, offset);
        }
        cx.notify();
    }).unwrap();
    eprintln!("Late shell and Codex reports kept the current match and scroll position");
    // Wait for the actual rendered match, including the native compositor.
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        wait!(120);
        let hwnd = target.hwnd;
        let frame = cx.background_executor().spawn(async move { window_pixels(hwnd) }).await;
        let orange = frame.enumerate_pixels().filter(|(x, y, p)| {
            *x < frame.width() / 7 && *y > frame.height() / 10 && *y < frame.height() / 5
                && p[0].abs_diff(231) < 12 && p[1].abs_diff(180) < 12 && p[2].abs_diff(113) < 12
        }).take(220).count();
        if orange == 220 {
            frame.save(FuguePreferences::config_path()
                .with_file_name("pty-draft-find-rejoined.png")).unwrap();
            break;
        }
        assert!(std::time::Instant::now() < deadline, "Find never painted the restored match");
    }
    // Confirm the current draft is still searchable before returning focus.
    chord(cx, "ctrl-f");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "fugue1中文z3", w, cx)).unwrap();
    until!("Find returned to the draft", view.update_in(cx, |v, _, _| {
        v.find_bars[&pane.id].count() == "Match 1 of 1" && resumed.history().offset < 10
    }).unwrap());
    shot!("pty-draft-find-live");
    chord(cx, "escape");
    until!("restored keyboard ownership", view.update_in(cx, |v, _, _| {
        v.terminal_focus.owns(&resumed) && !v.find_bars.contains_key(&pane.id)
    }).unwrap());
    chord(cx, "ctrl-end");
    until!("back to the live footer", resumed.history().offset == 0);
    shot!("pty-draft-rejoined");
    let before = resumed.input_epoch();
    key(b'Q' as u16);
    until!("first key after rejoin", resumed.search("fugue1中文zq3").total() > 0);
    shot!("pty-draft-live");
    let output = client.call_rpc("block.format", serde_json::json!({
        "block_id":pane.block_id, "format":"viewport", "trim":true
    })).unwrap();
    let viewport = output["output"].as_str().unwrap();
    let echoed = resumed.search("fugue1中文zq3").total();
    let sent = resumed.input_epoch() - before;
    let rows = viewport.matches("fugue1中文zq3").count();
    eprintln!("Draft after Q: {sent} input events, {echoed} local matches, {rows} server matches");
    assert!(!resumed.exit.finished() && !viewport.contains("Unsent draft:"),
        "Codex exited while editing the draft");
    assert_eq!((sent, echoed, rows), (1, 1, 1));
    assert!(client.supports_agent_meta());
    assert_eq!(*resumed.program_name.lock().unwrap(), "codex");
    assert_eq!(resumed.program_title(), "Codex");
    let directory = resumed.title_directory();
    assert!(!directory.is_empty());
    let rename = |label: &str| {
        client.call_rpc("block.rename", serde_json::json!({
            "block_id":pane.block_id, "label":label
        })).unwrap();
    };
    rename("构建日志");
    until!("independent pane label", resumed.display_title() == "构建日志");
    assert_eq!(resumed.title_directory(), directory);
    view.update_in(cx, |v, _, _| {
        let session = v.active_session().unwrap();
        assert_eq!(session.active_tab().unwrap().display_title(&session.panes), "Codex");
    }).unwrap();
    shot!("pty-draft-pane-name");
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().active_tab_mut().unwrap().label = Some("Release".into());
        cx.notify();
    }).unwrap();
    assert_eq!(resumed.display_title(), "构建日志");
    shot!("pty-draft-tab-name");
    rename("");
    until!("default pane title restored", resumed.display_title() == "Codex");
    view.update_in(cx, |v, _, cx| {
        let session = v.active_session_mut().unwrap();
        assert_eq!(session.active_tab().unwrap().display_title(&session.panes), "Release");
        session.active_tab_mut().unwrap().label = None;
        cx.notify();
    }).unwrap();
    assert_eq!(resumed.title_directory(), directory);
    shot!("pty-draft-reset-name");
    view.update_in(cx, |v, _, cx| {
        v.local_server = previous;
        let i = v
            .sessions
            .iter()
            .position(|s| s.server_session_id.as_ref() == Some(&snap.session_id))
            .unwrap();
        v.sessions.remove(i).detach_all();
        v.active_session = old;
        cx.notify();
    })
    .unwrap();
    client.destroy_session(&snap.session_id);
    client
        .call_rpc("server.shutdown", serde_json::json!({}))
        .unwrap();
    client.disconnect();
    server.wait_for_exit();
}
