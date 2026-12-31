//! Check the editor, result row, title RPC and the first subsequent terminal key.
use super::*;
use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};

async fn reply(wire: &mut tokio::io::DuplexStream, method: &str, name: &str, ok: bool) {
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let f = Frame::read_from(&mut *wire).await.unwrap().unwrap();
            if f.kind != FrameKind::RpcRequest {
                continue;
            }
            let request: RpcRequest = serde_json::from_slice(&f.payload).unwrap();
            if request.method == "block.inspect" {
                continue;
            }
            assert_eq!(request.method, method);
            assert_eq!(request.params["label"], name);
            let response = if ok {
                RpcResponse::ok(request.id, serde_json::json!({}))
            } else {
                RpcResponse::err(request.id, "Title rejected")
            };
            Frame::new(
                FrameKind::RpcResponse,
                0,
                serde_json::to_vec(&response).unwrap(),
            )
            .write_to(&mut *wire)
            .await
            .unwrap();
            return;
        }
    })
    .await
    .unwrap();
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
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(145);
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    wait!(400);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(t.hwnd as _);
    }
    t.send(WM_MOUSEMOVE, 620., 360., false);
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }

    macro_rules! edit {
        ($command:ident,$text:expr) => {{
            view.update_in(cx, |v, w, cx| {
                v.execute_command(AppCommand::$command, w, cx);
                if !$text.is_empty() {
                    v.replace_text_in_range(None, $text, w, cx);
                }
                cx.notify();
            })
            .unwrap();
            wait!(225);
        }};
    }
    let (p, mut wire) = TerminalPane::fixture_focus();
    *p.program_name.lock().unwrap() = "pwsh.exe".into();
    p.fixture_output(b"PS C:\\Project> Ready");
    let (pipe, mut remote) = tokio::io::duplex(16384);
    let (client, _messages) = crate::remote::FugueClient::from_async_stream(pipe, None, None);
    let (sessions, active, prefs) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.blink_ms = 0;
            let active = v.active_session;
            let mut session = v.active_session().unwrap().clone();
            session.id = Uuid::new_v4();
            session.name = "regression".into();
            session.client = Some(client);
            session.server_session_id = None;
            session.remote_host_id = None;
            session.collapsed = false;
            let mut tab = crate::model::TabModel::single(p.id);
            tab.server_window_id = Some("window:fixture".into());
            session.selected_tab = tab.id;
            session.tabs = vec![tab];
            session.panes.clear();
            session.panes.insert(p.id, p.clone());
            v.active_session = session.id;
            let old = std::mem::replace(&mut v.sessions, vec![session]);
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs)
        })
        .unwrap();
    wait!(320);
    let clear = |v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None);
    let text = |v: &FugueWorkspace| v.overlay.query_line().unwrap().to_string();
    let tab = |v: &FugueWorkspace| v.sessions[0].tabs[0].label.clone();
    use crate::palette_options::Setting;
    macro_rules! pref {
        ($page:ident,$text:expr) => {{
            view.update_in(cx, |v, w, cx| {
                v.execute_command(AppCommand::Preference(Setting::$page), w, cx);
                if !$text.is_empty() {
                    v.replace_text_in_range(None, $text, w, cx);
                }
                cx.notify();
            })
            .unwrap();
            wait!(190);
        }};
    }
    macro_rules! replace_query {
        ($text:expr) => {{
            key!("ctrl-a");
            view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                .unwrap();
            wait!(185);
        }};
    }
    let selection = |v: &FugueWorkspace| match &v.overlay {
        ActiveOverlay::Value { selected, .. } => *selected,
        _ => panic!("expected an open preference page"),
    };
    edit!(CursorBlink, "");
    shot!("palette-blink");
    key!("up");
    assert_eq!(inspect!(selection), 3);
    shot!("metric-wrap");
    key!("down");
    assert_eq!(inspect!(selection), 0);
    t.send(WM_MOUSEMOVE, 530., 210., false);
    wait!(170);
    assert_eq!(inspect!(selection), 2);
    shot!("metric-hover");
    key!("up");
    assert_eq!(inspect!(selection), 1);
    key!("enter");
    assert!(inspect!(clear));
    assert_eq!(FuguePreferences::load().blink_ms, 250);
    edit!(CursorBlink, "");
    assert_eq!(inspect!(selection), 1);
    shot!("picker-current");
    key!("escape");
    edit!(CursorBlink, "0.5 ms");
    key!("enter");
    assert_eq!(inspect!(text), "0.5 ms");
    shot!("metric-invalid");
    replace_query!("650 ms");
    key!("ctrl-z");
    assert_eq!(inspect!(text), "0.5 ms");
    key!("ctrl-shift-z");
    assert_eq!(inspect!(text), "650 ms");
    shot!("metric-custom");
    t.click(695., 150.);
    wait!(210);
    assert!(inspect!(clear));
    let saved = FuguePreferences::load();
    assert!(saved.custom_blink);
    assert_eq!(saved.blink_ms, 650);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    edit!(CursorBlink, "");
    shot!("metric-dark");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "慢", Some(1..1), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..1));
    })
    .unwrap();
    wait!(150);
    shot!("metric-ime");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "慢", w, cx))
        .unwrap();
    wait!(180);
    shot!("metric-filter");
    key!("enter");
    assert!(inspect!(clear));
    assert_eq!(FuguePreferences::load().blink_ms, 750);
    assert!(!FuguePreferences::load().custom_blink);
    edit!(CursorBlink, "off");
    key!("enter");
    let paused = FuguePreferences::load();
    assert_eq!(paused.blink_ms, 0);
    assert_eq!(paused.paused_blink_ms, Some(750));
    pref!(Spacing, "-50%");
    shot!("metric-spacing");
    key!("enter");
    let saved = FuguePreferences::load();
    assert!(saved.typography.percent);
    assert_eq!(saved.typography.spacing, -50.);
    pref!(Vertical, "48.5 pt");
    key!("enter");
    assert_eq!(inspect!(text), "48.5 pt");
    replace_query!("12.5 pt");
    shot!("metric-padding");
    key!("enter");
    assert_eq!(FuguePreferences::load().behavior.vertical, 12.5);
    pref!(Height, "25.5%");
    key!("enter");
    assert_eq!(FuguePreferences::load().typography.line_adjustment, 25.5);
    pref!(Spacing, "2 px");
    key!("enter");
    assert!(!FuguePreferences::load().typography.percent);
    pref!(Horizontal, "0 pt");
    key!("enter");
    assert_eq!(FuguePreferences::load().behavior.horizontal, 0.);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.prefs.typography = prefs.typography.clone();
        v.prefs.behavior = prefs.behavior.clone();
        cx.notify();
    })
    .unwrap();
    pref!(Animation, "");
    key!("up");
    assert!(inspect!(selection) > 0);
    replace_query!("Natural");
    assert_eq!(inspect!(selection), 0);
    key!("enter");
    assert!(FuguePreferences::load().motion == crate::config::Motion::Natural);
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = crate::config::Motion::Off;
        cx.notify();
    })
    .unwrap();
    key!("w");
    p.expect_input(&mut wire, &[b"w"]);
    eprintln!("Blink interval, hover, wrap, Chinese IME, checked state, numeric limits, persisted units and filtered command passed");
    edit!(RenameSession, "");
    shot!("palette-rename-session");
    key!("enter");
    assert_eq!(inspect!(text), "");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "会话", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
    })
    .unwrap();
    wait!(160);
    shot!("value-marked");
    key!("enter");
    assert_eq!(inspect!(text), "");
    t.click(340., 340.);
    wait!(210);
    assert!(inspect!(clear));
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].name.clone()),
        "会话"
    );
    edit!(RenamePane, "");
    shot!("palette-rename-pane");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "build logs", w, cx)
    })
    .unwrap();
    wait!(150);
    shot!("value-pane");
    let start = std::time::Instant::now();
    t.click(613., 158.);
    wait!(180);
    assert!(inspect!(clear));
    assert_eq!(p.display_title(), "build logs");
    key!("k");
    p.expect_input(&mut wire, &[b"k"]);
    assert!(start.elapsed() < Duration::from_secs(2));
    crate::remote::runtime().block_on(reply(&mut remote, "block.rename", "build logs", true));
    edit!(RenamePane, "");
    key!("ctrl-z");
    assert_eq!(inspect!(text), "");
    key!("enter");
    assert!(p.label.lock().unwrap().is_none());
    crate::remote::runtime().block_on(reply(&mut remote, "block.rename", "", false));
    wait!(280);
    assert_eq!(p.display_title(), "build logs");
    view.update_in(cx, |v, _, cx| {
        v.status_toast = None;
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    edit!(RenameTab, "日志");
    shot!("value-tab-zh");
    key!("enter");
    assert_eq!(inspect!(tab).as_deref(), Some("日志"));
    edit!(RenameTab, "运行");
    key!("enter");
    crate::remote::runtime().block_on(reply(&mut remote, "window.rename", "日志", false));
    wait!(220);
    assert_eq!(inspect!(tab).as_deref(), Some("运行"));
    crate::remote::runtime().block_on(reply(&mut remote, "window.rename", "运行", true));
    view.update_in(cx, |v, _, cx| {
        v.status_toast = None;
        cx.notify();
    })
    .unwrap();
    edit!(RenameTab, "");
    shot!("value-tab-reset");
    key!("enter");
    assert_eq!(inspect!(tab), None);
    crate::remote::runtime().block_on(reply(&mut remote, "window.rename", "", true));
    edit!(RenamePane, &"中".repeat(129));
    key!("enter");
    assert_eq!(inspect!(text).chars().count(), 129);
    shot!("value-limit");
    key!("escape");
    assert_eq!(inspect!(text), "");
    key!("backspace");
    assert!(inspect!(clear));
    assert_eq!(p.display_title(), "build logs");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        cx.notify();
    })
    .unwrap();
    edit!(SetFontSize, "");
    shot!("palette-font-size-empty");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "1499", w, cx))
        .unwrap();
    key!("enter");
    shot!("palette-font-size-invalid");
    key!("ctrl-a");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "14.5 pt", w, cx)
    })
    .unwrap();
    wait!(180);
    shot!("value-points");
    key!("enter");
    assert!(inspect!(clear));
    assert_eq!(inspect!(|v: &FugueWorkspace| v.prefs.font_size), 14.5);
    assert_eq!(FuguePreferences::load().font_size, 14.5);
    key!("ctrl-shift-p");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "rename pane", w, cx)
    })
    .unwrap();
    wait!(170);
    key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::Value {
            page: ValuePage::Pane(_),
            ..
        }
    )));
    key!("backspace");
    assert_eq!(inspect!(text), "rename pane");
    key!("escape");
    key!("escape");
    assert!(inspect!(clear));
    key!("q");
    p.expect_input(&mut wire, &[b"q"]);

    // Sample the transition as the window really draws it, including key
    // routing while a closing snapshot is still on screen.
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.palette_transition.progress()),
        0.
    );
    for opening in [true, false] {
        if opening {
            view.update_in(cx, |v, w, cx| {
                v.prefs.motion = crate::config::Motion::Snappy;
                v.execute_command(AppCommand::RenamePane, w, cx);
                cx.notify();
            })
            .unwrap();
        } else {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
                .unwrap();
        }
        let mut frames = vec![];
        let mut typed = false;
        for _ in 0..24 {
            wait!(10);
            let alpha = inspect!(|v: &FugueWorkspace| v.palette_transition.progress());
            frames.push(alpha);
            if !opening && !typed && (alpha < 1. || crate::config::reduce_motion()) {
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("m").unwrap(), cx))
                    .unwrap();
                typed = true;
            }
        }
        assert!(frames
            .windows(2)
            .all(|f| if opening { f[1] >= f[0] } else { f[1] <= f[0] }));
        if !crate::config::reduce_motion() {
            assert!(
                frames.iter().any(|&a| a > 0. && a < 1.),
                "missing intermediate frame: {frames:?}"
            );
        }
        assert_eq!(frames.last().copied(), Some(if opening { 1. } else { 0. }));
        eprintln!("Palette value transition opening={opening} {frames:?}");
    }
    assert!(inspect!(clear));
    p.expect_input(&mut wire, &[b"m"]);
    view.update_in(cx, |v, w, cx| {
        v.prefs = prefs;
        v.prefs.save();
        v.sessions = sessions;
        v.active_session = active;
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    wait!(230);
    eprintln!("Palette value pages passed IME, invalid input, click, undo, delayed reply, stale rejection, default title, fractional points and terminal focus");
}
