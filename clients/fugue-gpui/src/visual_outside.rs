//! Native presses through transient palettes and the first subsequent PTY byte.
use super::*;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    WM_MBUTTONDOWN, WM_MBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP,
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
                .spawn(async move { capture(hwnd, concat!("outside-", $name)) })
                .await;
        }};
    }
    let mut wires = vec![];
    let mut panes = vec![];
    let (old, active, prefs, ids) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            let active = v.active_session;
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.language = Language::English;
            v.prefs.blink_ms = 0;
            let mut sessions = vec![];
            let mut ids = vec![];
            for (name, n) in [("Project", 2), ("Journal", 1)] {
                let mut s = v.active_session().unwrap().clone();
                s.id = Uuid::new_v4();
                s.name = name.into();
                s.client = None;
                s.server_session_id = None;
                s.remote_host_id = None;
                s.tabs.clear();
                s.panes.clear();
                s.collapsed = false;
                for i in 1..=n {
                    let (p, wire) = TerminalPane::fixture_focus();
                    wires.push(wire);
                    *p.program_name.lock().unwrap() = "pwsh.exe".into();
                    p.fixture_output(format!("PS C:\\{name}> Task {i:02}").as_bytes());
                    let mut tab = crate::model::TabModel::single(p.id);
                    tab.label = Some(format!("{i:02}"));
                    if name == "Journal" && i == 1 {
                        let mut activity = BlockActivity::idle(0);
                        activity.phase = Phase::Working;
                        *p.activity.lock().unwrap() = Some(activity);
                    }
                    ids.push(tab.id);
                    s.panes.insert(p.id, p.clone());
                    s.tabs.push(tab);
                    panes.push(p);
                }
                s.selected_tab = s.tabs[0].id;
                sessions.push(s);
            }
            v.active_session = sessions[0].id;
            let old = std::mem::replace(&mut v.sessions, sessions);
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs, ids)
        })
        .unwrap();
    wait!(340);
    let center = |v: &FugueWorkspace, id| {
        let p = v.close_anchors.frame(id).unwrap().center();
        (f32::from(p.x), f32::from(p.y))
    };

    let selected = |v: &FugueWorkspace| v.active_session().unwrap().selected_tab;
    let clear = |v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None);
    let palette = |v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::CommandPalette { .. });
    let switcher = |v: &FugueWorkspace| {
        matches!(
            v.overlay,
            ActiveOverlay::SessionSwitcher { anchor: None, .. }
        )
    };
    let (x, y) = inspect!(|v: &FugueWorkspace| center(v, ids[1]));
    let (a, b) = inspect!(|v: &FugueWorkspace| center(v, ids[2]));
    key!("ctrl-shift-p");
    assert!(inspect!(palette));
    for (down, up) in [
        (WM_RBUTTONDOWN, WM_RBUTTONUP),
        (WM_MBUTTONDOWN, WM_MBUTTONUP),
    ] {
        t.send(WM_MOUSEMOVE, 600., 112., false);
        t.send(down, 600., 112., false);
        t.send(up, 600., 112., false);
        wait!(140);
        assert!(inspect!(palette));
    }
    panes[0].expect_input(&mut wires[0], &[]);
    shot!("inside");
    t.send(WM_MOUSEMOVE, x, y, false);
    t.send(WM_LBUTTONDOWN, x, y, true);
    wait!(170);
    assert!(inspect!(clear));
    t.send(WM_LBUTTONUP, x, y, false);
    wait!(210);
    assert_eq!(inspect!(selected), ids[1]);
    key!("k");
    panes[1].expect_input(&mut wires[1], &[b"k"]);
    panes[0].expect_input(&mut wires[0], &[]);
    shot!("selected");
    key!("ctrl-k");
    assert!(inspect!(switcher));
    t.send(WM_MOUSEMOVE, a, b, false);
    t.send(WM_RBUTTONDOWN, a, b, false);
    t.send(WM_RBUTTONUP, a, b, false);
    wait!(230);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::TabMenu(_)
    )));
    assert_eq!(inspect!(selected), ids[1]);
    shot!("context");
    key!("escape");
    key!("ctrl-shift-p");
    assert!(inspect!(palette));
    t.send(WM_MOUSEMOVE, a, b, false);
    t.send(WM_MBUTTONDOWN, a, b, false);
    wait!(130);
    t.send(WM_MBUTTONUP, a, b, false);
    wait!(200);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.close_prompt.as_ref().unwrap().scope),
        CloseScope::Tab(ids[2])
    );
    assert_eq!(inspect!(selected), ids[1]);
    shot!("confirm");
    key!("escape");
    key!("ctrl-k");
    assert!(inspect!(switcher));
    // Use the toolbar's own palette button. The original outside listener
    // must not dismiss the newly opened palette on release.
    let width = cx
        .update(|w, _| f32::from(w.viewport_size().width))
        .unwrap();
    t.click(186., 25.);
    wait!(230);
    assert!(inspect!(palette));
    key!("escape");
    // A delayed reply from the original session must not block the other PTY.
    let (client, mut reply) = tokio::io::duplex(8192);
    let (client, _notifications) =
        crate::remote::FugueClient::from_async_stream(client, None, None);
    view.update_in(cx, |v, w, cx| {
        v.sessions[0].client = Some(client);
        v.sessions[0].server_session_id = Some("session:fixture".into());
        v.execute_command(AppCommand::RenameSession, w, cx);
        v.replace_text_in_range(None, &"中".repeat(129), w, cx);
        cx.notify();
    })
    .unwrap();
    wait!(190);
    t.click(x, y);
    wait!(170);
    assert!(inspect!(clear));
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].name.clone()),
        "Project"
    );
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::RenameSession, w, cx);
        v.replace_text_in_range(None, "Lab", w, cx);
        cx.notify();
    })
    .unwrap();
    wait!(180);
    let pressed = std::time::Instant::now();
    t.click(a, b);
    wait!(250);
    assert!(inspect!(clear));
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].name.clone()),
        "Lab"
    );
    assert_eq!(inspect!(selected), ids[2]);
    panes[2].fixture_output(b"   live update");
    wait!(160);
    shot!("rename");
    key!("q");
    panes[2].expect_input(&mut wires[2], &[b"q"]);
    panes[1].expect_input(&mut wires[1], &[]);
    assert!(
        pressed.elapsed() < Duration::from_secs(3),
        "rename blocked the terminal"
    );
    crate::remote::runtime().block_on(async {
        use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let f = Frame::read_from(&mut reply).await.unwrap().unwrap();
                if f.kind != FrameKind::RpcRequest {
                    continue;
                }
                let rpc: RpcRequest = serde_json::from_slice(&f.payload).unwrap();
                if rpc.method != "session.set_label" {
                    continue;
                }
                assert_eq!(rpc.params["label"], "Lab");
                assert_eq!(rpc.params["session_id"], "session:fixture");
                let error = RpcResponse::err(rpc.id, "Fixture declined rename");
                Frame::new(
                    FrameKind::RpcResponse,
                    0,
                    serde_json::to_vec(&error).unwrap(),
                )
                .write_to(&mut reply)
                .await
                .unwrap();
                break;
            }
        })
        .await
        .unwrap();
    });
    wait!(340);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].name.clone()),
        "Project"
    );
    assert_eq!(inspect!(selected), ids[2]);
    view.update_in(cx, |v, _, cx| {
        v.status_toast = None;
        v.sessions[0].client = None;
        v.sessions[0].server_session_id = None;
        v.prefs.tab_style = TabStyle::Above;
        cx.notify();
    })
    .unwrap();
    wait!(230);
    key!("ctrl-k");
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::SessionSwitcher {
            anchor: Some(_),
            ..
        }
    )));
    t.click(width - 57., 23.);
    wait!(200);
    assert!(
        inspect!(clear),
        "native-style popover should consume outside press"
    );
    key!("z");
    panes[2].expect_input(&mut wires[2], &[b"z"]);
    view.update_in(cx, |v, w, cx| {
        v.sessions = old;
        v.active_session = active;
        v.prefs = prefs;
        v.tab_input = Default::default();
        v.session_headers = Default::default();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    wait!(220);
    eprintln!("Outside input passed panel shielding, left/right/middle, toolbar, rename, popover and PTY focus");
}
