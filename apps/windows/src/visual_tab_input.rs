//! Tab shortcut hold, selection and native middle-click lifetime.
use super::*;
use windows_sys::Win32::UI::WindowsAndMessaging::{WM_CANCELMODE, WM_MBUTTONDOWN, WM_MBUTTONUP};
// Reply after the next input has already reached the other pane.
pub(super) fn acknowledge_close(wire: &mut tokio::io::DuplexStream) {
    use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
    crate::remote::runtime().block_on(async {
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let frame = Frame::read_from(&mut *wire).await.unwrap().unwrap();
                if frame.kind != FrameKind::RpcRequest {
                    continue;
                }
                let request: RpcRequest = serde_json::from_slice(&frame.payload).unwrap();
                // Terminal title refresh can precede the close on the same stream.
                if request.method == "block.inspect" {
                    continue;
                }
                assert_eq!(request.method, "block.close");
                let ack = RpcResponse::ok(request.id, serde_json::json!({"ok":true}));
                Frame::new(FrameKind::RpcResponse, 0, serde_json::to_vec(&ack).unwrap())
                    .write_to(&mut *wire)
                    .await
                    .unwrap();
                break;
            }
        })
        .await
        .unwrap();
    });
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
                .spawn(async move { capture(hwnd, concat!("tab-input-", $name)) })
                .await;
        }};
    }
    macro_rules! ctrl {
        ($held:expr) => {{
            // Send only to this fixture HWND and restore the UI thread's
            // keyboard state before returning to the event pump.
            use windows_sys::Win32::UI::{
                Input::KeyboardAndMouse::{
                    GetKeyboardState, SetKeyboardState, VK_CONTROL, VK_LCONTROL,
                },
                WindowsAndMessaging::{SendMessageW, WM_KEYDOWN, WM_KEYUP},
            };
            let mut saved = [0u8; 256];
            unsafe {
                assert_ne!(GetKeyboardState(saved.as_mut_ptr()), 0);
                let mut state = saved;
                for vk in [VK_CONTROL, VK_LCONTROL] {
                    state[vk as usize] = if $held { 0x80 } else { 0 };
                }
                assert_ne!(SetKeyboardState(state.as_ptr()), 0);
                SendMessageW(
                    t.hwnd as _,
                    if $held { WM_KEYDOWN } else { WM_KEYUP },
                    VK_CONTROL as usize,
                    1,
                );
                assert_ne!(SetKeyboardState(saved.as_ptr()), 0);
            }
        }};
    }
    let mut wires = vec![];
    let mut panes = vec![];
    let (old, active, prefs, ids) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            let active = v.active_session;
            v.prefs.tab_style = TabStyle::Above;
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
            for (name, n) in [("Project", 11), ("Journal", 2)] {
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
                        let mut activity = BlockActivity::idle(sidebar_activity::now_ms() - 120_000);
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
    let hints = |v: &FugueWorkspace| {
        v.sessions
            .iter()
            .flat_map(|s| s.tabs.iter().map(|tab| v.tab_hint(s.id, tab.id)))
            .collect::<Vec<_>>()
    };
    let center = |v: &FugueWorkspace, id| {
        let p = v.close_anchors.frame(id).unwrap().center();
        (f32::from(p.x), f32::from(p.y))
    };
    // At integral scale the first column belongs to both the native
    // inset and the first label in GPUI. The label wins even there.
    let first = inspect!(|v: &FugueWorkspace| v.close_anchors.frame(ids[0]).unwrap());
    let left = f32::from(first.left());
    let y = f32::from(first.center().y);
    t.expect_hit(left - 1.5, y, true, cx).await;
    t.expect_hit((left * t.scale).ceil() / t.scale, y, false, cx).await;
    // The narrow native caption inset belongs to the strip background,
    // not the session title or the first tab. Both gestures open New Tab.
    for control in [false, true] {
        if control {
            t.control_click(left - 1.5, y);
        } else {
            t.right_click(left - 1.5, y);
        }
        wait!(150);
        key!("home");
        assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay, ActiveOverlay::TabMenu(menu)
            if menu.pane_target().is_none() && menu.selected_title() == Some("New Tab"))));
        key!("escape");
    }
    let title = f32::from(first.center().x);
    t.expect_hit(title, y, false, cx).await;

    // A title can lift its tab, but crossing into the blank title bar
    // while held must never hand the gesture to the native window.
    let frame = cx.update(|w, _| w.bounds()).unwrap();
    t.send(WM_LBUTTONDOWN, title, y, true);
    t.send(WM_MOUSEMOVE, title + 2., y, true);
    wait!(100);
    assert!(inspect!(|v: &FugueWorkspace| v.tab_input.pending() && !v.tab_drag.pressed()));
    t.send(WM_MOUSEMOVE, title + 10., y, true);
    t.send(WM_MOUSEMOVE, title + 18., y, true);
    wait!(140);
    assert!(inspect!(|v: &FugueWorkspace| v.tab_drag.pressed() && !v.tab_drag.detached()));
    t.send(WM_MOUSEMOVE, left - 1.5, y, true);
    wait!(100);
    assert_eq!(cx.update(|w, _| w.bounds()).unwrap(), frame);
    key!("escape");
    t.send(WM_MOUSEMOVE, title + 24., y, true);
    t.send(WM_LBUTTONUP, title + 24., y, false);
    wait!(160);
    assert_eq!(cx.update(|w, _| w.bounds()).unwrap(), frame);
    assert!(inspect!(|v: &FugueWorkspace| !v.tab_drag.pressed() && !v.tab_input.pending()
        && v.sessions[0].selected_tab == ids[0]
        && v.sessions[0].tabs.iter().map(|tab| tab.id).eq(ids[..11].iter().copied())));

    // A click on the exposed rear tile must not activate it. The caption
    // and the overlapping front tile both target the focused pane.
    let (rear, _wire) = TerminalPane::fixture_focus();
    let (original, icon_limit) = view.update_in(cx, |v, _, cx| {
        let icon_limit = std::mem::replace(&mut v.prefs.max_tab_icons, 2);
        let s = &mut v.sessions[0];
        s.panes.insert(rear.id, rear.clone());
        let tab = &mut s.tabs[0];
        let original = tab.clone();
        tab.split_at(panes[0].id, crate::model::Direction::Right, rear.id, Uuid::new_v4());
        tab.focus(panes[0].id);
        cx.notify();
        (original, icon_limit)
    }).unwrap();
    wait!(180);
    for (dx, pane) in [(35.5, rear.id), (28., panes[0].id), (49., panes[0].id)] {
        use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
        for msg in [WM_MOUSEMOVE, WM_RBUTTONDOWN, WM_RBUTTONUP] {
            t.send(msg, left + dx, y, false);
        }
        wait!(130);
        assert!(inspect!(|v: &FugueWorkspace| {
            matches!(&v.overlay, ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(pane))
                && v.sessions[0].tabs[0].focused_pane == panes[0].id
        }));
        key!("escape");
    }
    view.update_in(cx, |v, _, cx| {
        v.sessions[0].tabs[0] = original;
        v.sessions[0].panes.remove(&rear.id);
        v.prefs.max_tab_icons = icon_limit;
        cx.notify();
    }).unwrap();
    t.send(WM_MOUSEMOVE, 620., 360., false);
    wait!(160);
    let none = vec![None; 13];
    let expected = vec![
        Some(1),
        Some(2),
        Some(3),
        Some(4),
        Some(5),
        Some(6),
        Some(7),
        Some(8),
        None,
        None,
        Some(9),
        None,
        None,
    ];
    ctrl!(true);
    wait!(55);
    assert_eq!(inspect!(hints), none);
    ctrl!(false);
    wait!(220);
    assert_eq!(inspect!(hints), none);
    shot!("tap");
    ctrl!(true);
    wait!(260);
    assert_eq!(inspect!(hints), expected);
    shot!("above");
    key!("ctrl-9");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
        ids[10]
    );
    assert_eq!(inspect!(hints), expected);
    shot!("last");
    key!("ctrl-2");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
        ids[1]
    );
    let (x, y) = inspect!(|v: &FugueWorkspace| center(v, ids[2]));
    t.send(WM_MOUSEMOVE, x, y, false);
    wait!(160);
    let mut hover = expected.clone();
    hover[2] = None;
    assert_eq!(inspect!(hints), hover);
    shot!("hover");
    t.click(x, y);
    wait!(190);
    assert_eq!(inspect!(hints), none);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
        ids[2]
    );
    ctrl!(false);
    // Reflow from a second window can arrive while this window still
    // holds capture. A move after the change must not lift the old row.
    t.send(WM_LBUTTONDOWN, x, y, true);
    wait!(90);
    view.update_in(cx, |v, _, cx| {
        assert!(v.tab_input.pending());
        let button = crate::config::TabButton::Activity;
        if v.prefs.hidden_tab_buttons.contains(&button) {
            v.prefs.hidden_tab_buttons.retain(|b| *b != button);
        } else {
            v.prefs.hidden_tab_buttons.push(button);
        }
        cx.notify();
    }).unwrap();
    wait!(100);
    t.send(WM_MOUSEMOVE, x + 36., y, true);
    wait!(90);
    assert!(inspect!(|v: &FugueWorkspace| !v.tab_input.pending() && !v.tab_drag.pressed()));
    t.send(WM_LBUTTONUP, x + 36., y, false);
    view.update_in(cx, |v, _, cx| {
        v.prefs.hidden_tab_buttons = prefs.hidden_tab_buttons.clone();
        cx.notify();
    }).unwrap();
    wait!(140);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab), ids[2]);
    // At the common edge the selected tab owns the overlap. The next
    // tab must not take a press or complete a pending middle click here.
    let edge = inspect!(|v: &FugueWorkspace| {
        let selected = v.close_anchors.frame(ids[2]).unwrap();
        let next = v.close_anchors.frame(ids[3]).unwrap();
        let shared = (f32::from(next.left()) * t.scale).ceil() / t.scale;
        assert!(shared < f32::from(selected.right()), "{selected:?} {next:?}");
        shared
    });
    t.send(WM_MOUSEMOVE, edge, y, false);
    wait!(170);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.hovered_tab), Some(ids[2]));
    shot!("edge");
    t.click(edge, y);
    wait!(150);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab), ids[2]);
    let (next, _) = inspect!(|v: &FugueWorkspace| center(v, ids[3]));
    t.send(WM_MBUTTONDOWN, next, y, false);
    wait!(90);
    t.send(WM_MBUTTONUP, edge, y, false);
    wait!(140);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs.len() == 11 && v.close_prompt.is_none()));
    // Context clicks on a background tab's Close button belong to the
    // tab. Neither gesture may select, arm Close or start a tab lift.
    let close = inspect!(|v: &FugueWorkspace| v.close_controls.frame(ids[3]).unwrap().center());
    let (cx0, cy0) = (f32::from(close.x), f32::from(close.y));
    for control in [false, true] {
        t.send(WM_MOUSEMOVE, cx0, cy0, false);
        wait!(120);
        assert!(inspect!(|v: &FugueWorkspace| v.tab_close_visible(ids[3])));
        if control {
            t.control_click(cx0, cy0);
        } else {
            t.right_click(cx0, cy0);
        }
        wait!(160);
        key!("home");
        assert!(inspect!(|v: &FugueWorkspace| {
            matches!(&v.overlay, ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(panes[3].id)
                && menu.selected_title() == Some("Rename Tab…"))
                && !v.tab_drag.pressed() && !v.tab_input.pending()
                && v.chrome_press.is_none() && v.close_prompt.is_none()
                && v.sessions[0].selected_tab == ids[2] && v.sessions[0].tabs.len() == 11
        }));
        if control { shot!("menu-control"); } else { shot!("menu-right"); }
        key!("escape");
    }
    // Drag from the space immediately before Close, across the label.
    // Neither a selection, a reorder nor a close should result.
    let margin = inspect!(|v: &FugueWorkspace| f32::from(v.close_controls.frame(ids[3]).unwrap().left()) - 1.5);
    t.send(WM_MOUSEMOVE, margin, y, false);
    wait!(120);
    t.send(WM_LBUTTONDOWN, margin, y, true);
    t.send(WM_MOUSEMOVE, margin - 32., y, true);
    wait!(100);
    assert!(inspect!(|v: &FugueWorkspace| !v.tab_drag.pressed() && v.sessions[0].selected_tab == ids[2]));
    t.send(WM_LBUTTONUP, margin - 32., y, false);
    wait!(100);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[3].id == ids[3] && v.close_prompt.is_none()));
    t.send(WM_MOUSEMOVE, edge, y, false);
    wait!(100);
    // A busy terminal exposes the exact requested tab without closing it.
    let mut working = BlockActivity::idle(0);
    working.phase = Phase::Working;
    *panes[2].activity.lock().unwrap() = Some(working);
    // A queued release can follow WM_CANCELMODE before GPUI redraws.
    // The same coordinates on a new press must still allow a normal close.
    t.send(WM_MBUTTONDOWN, edge, y, false);
    wait!(90);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tab_input.middle_tab()), Some(ids[2]));
    t.send(WM_CANCELMODE, 0., 0., false);
    t.send(WM_MBUTTONUP, edge, y, false);
    wait!(150);
    assert!(inspect!(|v: &FugueWorkspace| v.close_prompt.is_none() && v.tab_input.middle_tab().is_none()
        && v.sessions[0].selected_tab == ids[2] && v.sessions[0].tabs.len() == 11));
    shot!("edge-cancelled");
    t.send(WM_MBUTTONDOWN, edge, y, false);
    wait!(100);
    t.send(WM_MBUTTONUP, edge, y, false);
    wait!(240);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.close_prompt.as_ref().map(|r| r.scope)),
        Some(CloseScope::Tab(ids[2]))
    );
    shot!("edge-confirm");
    key!("escape");
    *panes[2].activity.lock().unwrap() = None;
    t.click(edge + 2., y);
    wait!(170);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab), ids[3]);
    t.click(x, y);
    wait!(180);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab), ids[2]);
    eprintln!("Shared edge hover, exclusive click, canceled middle release and busy confirmation passed");
    let (x1, y1) = inspect!(|v: &FugueWorkspace| center(v, ids[0]));
    t.send(WM_MBUTTONDOWN, x1, y1, false);
    wait!(90);
    t.send(WM_MBUTTONUP, x, y, false);
    wait!(150);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs.len()), 11);
    t.send(WM_MOUSEMOVE, 620., 360., false);
    // A five-icon preference set in the top strip survives entering the
    // sidebar. Its two rear tiles have distinct context-menu targets.
    let extra: Vec<_> = (0..4).map(|_| TerminalPane::fixture_focus()).collect();
    let (saved, limit) = view.update_in(cx, |v, _, cx| {
        let limit = std::mem::replace(&mut v.prefs.max_tab_icons, 5);
        let session = &mut v.sessions[0];
        let tab = &mut session.tabs[0];
        let saved = tab.clone();
        // Five columns force a 1580 pt minimum and permanently widen the
        // shared window. Keep all five icon targets in two rows instead.
        use crate::model::Direction::{Down, Right};
        let first = tab.focused_pane;
        let second = extra[0].0.id;
        let splits = [(first, Down), (first, Right), (second, Right), (second, Right)];
        for ((p, _), (target, direction)) in extra.iter().zip(splits) {
            session.panes.insert(p.id, p.clone());
            tab.split_at(target, direction, p.id, Uuid::new_v4());
        }
        v.prefs.dark_mode = true;
        v.prefs.tab_style = TabStyle::Left;
        cx.notify();
        (saved, limit)
    })
    .unwrap();
    wait!(320);
    let (bounds, order) = inspect!(|v: &FugueWorkspace| {
        let tab = &v.sessions[0].tabs[0];
        let slot = v.badge_slot(Some(tab), true);
        assert_eq!((slot.count, slot.width), (5, 41.));
        (v.close_anchors.frame(tab.id).unwrap(), tab.icon_panes(slot.count))
    });
    for (dx, index, control) in [(39.5, 3, false), (45.5, 4, false), (45.5, 4, true)] {
        let (x, y) = (f32::from(bounds.left()) + dx, f32::from(bounds.center().y));
        if control { t.control_click(x, y); } else { t.right_click(x, y); }
        wait!(130);
        assert!(inspect!(|v: &FugueWorkspace| {
            matches!(&v.overlay, ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(order[index]))
                && v.sessions[0].selected_tab == ids[2]
                && v.sessions[0].tabs[0].focused_pane == order[0]
        }));
        key!("escape");
    }
    view.update_in(cx, |v, _, cx| {
        v.sessions[0].tabs[0] = saved;
        for (p, _) in &extra {
            v.sessions[0].panes.remove(&p.id);
        }
        v.prefs.max_tab_icons = limit;
        cx.notify();
    }).unwrap();
    // Matching a whole session does not enable the reorder monitor.
    // A release outside the original filtered button cancels its action.
    view.update_in(cx, |v, _, cx| {
        v.filter_query = "Project".into();
        cx.notify();
    }).unwrap();
    wait!(190);
    let check_idle = |v: &FugueWorkspace| {
        !v.tab_drag.pressed() && !v.tab_input.pending()
            && v.focused_pane().unwrap().id == panes[2].id
            && v.sessions[0].tabs.iter().map(|tab| tab.id).eq(ids[..11].iter().copied())
            && v.sessions[1].tabs.iter().map(|tab| tab.id).eq(ids[11..].iter().copied())
    };
    let (fx, fy) = inspect!(|v: &FugueWorkspace| {
        assert_eq!(v.tab_drag.sidebar_order, ids[..11]);
        center(v, ids[0])
    });
    t.control_click(fx, fy);
    wait!(155);
    assert!(inspect!(check_idle));
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(panes[0].id) && !menu.can_shift())));
    key!("escape");
    assert!(inspect!(|v: &FugueWorkspace| v.filter_query == "Project"));
    t.send(WM_MOUSEMOVE, fx, fy, false);
    wait!(80);
    t.send(WM_LBUTTONDOWN, fx, fy, true);
    t.send(WM_MOUSEMOVE, fx, fy+12., true);
    t.send(WM_MOUSEMOVE, fx, fy+74., true);
    wait!(130);
    assert!(inspect!(check_idle));
    shot!("filtered-held");
    t.send(WM_LBUTTONUP, fx, fy+74., false);
    wait!(100);
    assert!(inspect!(check_idle));
    t.send(WM_MOUSEMOVE, fx, fy, false);
    t.send(WM_LBUTTONDOWN, fx, fy, true);
    wait!(100);
    assert!(inspect!(check_idle));
    t.send(WM_LBUTTONUP, fx, fy, false);
    wait!(190);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id), panes[0].id);
    shot!("filtered-click");
    let (x, y) = inspect!(|v: &FugueWorkspace| center(v, ids[2]));
    t.click(x, y);
    wait!(150);
    assert!(inspect!(check_idle));
    let mut other = BlockActivity::idle(sidebar_activity::now_ms() - 60_000);
    other.phase = Phase::Working;
    *panes[12].activity.lock().unwrap() = Some(other);
    for mode in [sidebar_activity::Mode::Session, sidebar_activity::Mode::Priority] {
        view.update_in(cx, |v, w, cx| {
            v.filter_query.clear();
            v.show_activity(Some(mode), w, cx);
            cx.notify();
        }).unwrap();
        wait!(200);
        let (x, y) = inspect!(|v: &FugueWorkspace| {
            assert_eq!(v.tab_drag.sidebar_order, ids[11..]);
            center(v, ids[11])
        });
        t.control_click(x, y);
        wait!(150);
        assert!(inspect!(check_idle));
        assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
            ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(panes[11].id))));
        key!("escape");
        t.send(WM_MOUSEMOVE, x, y, false);
        wait!(80);
        t.send(WM_LBUTTONDOWN, x, y, true);
        t.send(WM_MOUSEMOVE, x + 18., y, true);
        t.send(WM_MOUSEMOVE, x + 240., y, true);
        wait!(130);
        assert!(inspect!(check_idle));
        if mode == sidebar_activity::Mode::Session {
            shot!("activity-session");
        } else {
            shot!("activity-priority");
        }
        t.send(WM_LBUTTONUP, x + 240., y, false);
        wait!(120);
        assert!(inspect!(check_idle));
        assert_eq!(cx.update(|w, _| w.bounds()).unwrap(), frame);
    }
    *panes[12].activity.lock().unwrap() = None;
    view.update_in(cx, |v, w, cx| v.show_activity(None, w, cx)).unwrap();
    eprintln!("Filtered release, all matching rows and both activity groupings passed");
    t.send(WM_MOUSEMOVE, 620., 360., false);
    wait!(210);
    ctrl!(true);
    wait!(260);
    assert_eq!(inspect!(hints), expected);
    shot!("left");
    ctrl!(false);
    wait!(130);
    assert_eq!(inspect!(hints), none);
    let (a, b) = inspect!(|v: &FugueWorkspace| center(v, ids[11]));
    t.send(WM_MOUSEMOVE, a, b, false);
    wait!(810);
    t.send(WM_MBUTTONDOWN, a, b, false);
    wait!(100);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tab_input.middle_tab()), Some(ids[11]));
    // Return to the very same coordinates after a shared preference change.
    for width in [278., 240.] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.sidebar_width = width;
            cx.notify();
        }).unwrap();
        wait!(145);
    }
    assert!(inspect!(|v: &FugueWorkspace| v.tab_input.middle_tab().is_none()));
    t.send(WM_MBUTTONUP, a, b, false);
    wait!(130);
    assert!(inspect!(|v: &FugueWorkspace| v.close_prompt.is_none()
        && v.sessions[1].tabs.len() == 2 && v.focused_pane().unwrap().id == panes[2].id));
    t.send(WM_MBUTTONDOWN, a, b, false);
    wait!(130);
    assert!(inspect!(|v: &FugueWorkspace| v.close_prompt.is_none()));
    shot!("pressed");
    t.send(WM_MBUTTONUP, a, b, false);
    wait!(250);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.close_prompt.as_ref().unwrap().scope),
        CloseScope::Tab(ids[11])
    );
    shot!("confirm");
    key!("escape");
    assert!(inspect!(|v: &FugueWorkspace| v.close_prompt.is_none()));
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.pane_style = PaneStyle::Compact;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    wait!(340);
    ctrl!(true);
    wait!(240);
    assert_eq!(inspect!(hints), expected);
    shot!("right");
    ctrl!(false);
    let (a, b) = inspect!(|v: &FugueWorkspace| center(v, ids[12]));
    // Commit a command twice to prove the inactive session owns it and
    // the right sidebar preserves both the active tab and keyboard focus.
    for muted in [true, false] {
        t.control_click(a, b);
        wait!(145);
        key!("home");
        key!("down");
        assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
            ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(panes[12].id)
                && menu.selected_title() == Some(if muted { "Mute Tab" } else { "Unmute Tab" }))));
        key!("enter");
        assert!(inspect!(check_idle));
        assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[1].tabs[1].muted), muted);
    }
    eprintln!("Tab context clicks preserved the close target, filter, activity group and inactive session");
    t.send(WM_MOUSEMOVE, a, b, false);
    t.send(WM_MBUTTONDOWN, a, b, false);
    wait!(110);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tab_input.middle_tab()), Some(ids[12]));
    unsafe {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetCapture, ReleaseCapture};
        assert_eq!(GetCapture(), t.hwnd as _);
        assert_ne!(ReleaseCapture(), 0);
    }
    t.send(WM_MBUTTONUP, a, b, false);
    wait!(155);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[1].tabs.len() == 2
        && v.tab_input.middle_tab().is_none() && v.close_prompt.is_none()
        && v.focused_pane().unwrap().id == panes[2].id));
    shot!("right-cancelled");
    t.send(WM_MBUTTONDOWN, a, b, false);
    wait!(110);
    let released = std::time::Instant::now();
    t.send(WM_MBUTTONUP, a, b, false);
    wait!(230);
    assert!(inspect!(
        |v: &FugueWorkspace| v.sessions[1].tabs.len() == 1 && v.sessions[1].tabs[0].id == ids[11]
    ));
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        panes[2].id
    );
    key!("k");
    panes[2].expect_input(&mut wires[2], &[b"k"]);
    panes[10].expect_input(&mut wires[10], &[]);
    let elapsed = released.elapsed();
    assert!(
        elapsed < Duration::from_secs(2),
        "blocked UI on unacknowledged close: {elapsed:?}"
    );
    eprintln!("Received keyboard input after middle release in {elapsed:?}, including 375 ms of wait, no RPC response");
    acknowledge_close(&mut wires[12]);
    shot!("closed");
    // The active group is now in the middle. Closing the only tab of
    // the last group must not select a neighbour or destroy our PTY.
    view.update_in(cx, |v, _, cx| {
        let mut third = v.sessions[0].clone();
        third.id = Uuid::new_v4();
        third.name = "Archive".into();
        let (p, wire) = TerminalPane::fixture_focus();
        let tab = crate::model::TabModel::single(p.id);
        third.selected_tab = tab.id;
        third.tabs = vec![tab];
        third.panes.clear();
        third.panes.insert(p.id, p);
        wires.push(wire);
        v.sessions.insert(0, third);
        cx.notify();
    })
    .unwrap();
    wait!(240);
    let (x, y) = inspect!(|v: &FugueWorkspace| center(v, ids[11]));
    t.send(WM_MOUSEMOVE, x, y, false);
    t.send(WM_MBUTTONDOWN, x, y, false);
    t.send(WM_MBUTTONUP, x, y, false);
    wait!(180);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.close_prompt.as_ref().unwrap().scope),
        CloseScope::Tab(ids[11])
    );
    view.update_in(cx, |v, w, cx| v.confirm_close(w, cx))
        .unwrap();
    wait!(240);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions.len()), 2);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        panes[2].id
    );
    key!("q");
    panes[2].expect_input(&mut wires[2], &[b"q"]);
    acknowledge_close(&mut wires[11]);
    shot!("retained");
    t.send(WM_MOUSEMOVE, 610., 320., false);
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Above;
        cx.notify();
    })
    .unwrap();
    wait!(280);
    ctrl!(true);
    wait!(240);
    assert_eq!(inspect!(hints).iter().flatten().count(), 9);
    key!("ctrl-shift-tab");
    ctrl!(false);
    assert!(inspect!(hints).iter().all(Option::is_none));
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        panes[1].id
    );
    let (x, y) = inspect!(|v: &FugueWorkspace| center(v, ids[8]));
    view.update_in(cx, |v, w, cx| {
        v.open_find(panes[1].id, w);
        v.insert_committed_text("Task");
        cx.notify();
    }).unwrap();
    key!("left");
    let (active_x, active_y) = inspect!(|v: &FugueWorkspace| center(v, ids[1]));
    t.click(active_x, active_y);
    wait!(140);
    t.send(WM_LBUTTONDOWN, active_x, active_y, true);
    wait!(95);
    assert!(inspect!(|v: &FugueWorkspace| v.tab_input.pending()));
    key!("escape");
    t.send(WM_MOUSEMOVE, active_x + 16., active_y, true);
    t.send(WM_LBUTTONUP, active_x + 16., active_y, false);
    wait!(125);
    assert!(inspect!(|v: &FugueWorkspace| !v.tab_drag.pressed() && !v.tab_input.pending()));
    shot!("find-cancelled");
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find { pane, query } if *pane == panes[1].id && query == "Task"
            && v.palette_query.selected(query) == (3..3))));
    t.send(WM_MOUSEMOVE, x, y, false);
    wait!(160);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.hovered_tab), Some(ids[8]));
    t.send(WM_MBUTTONDOWN, x, y, false);
    wait!(100);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tab_input.middle_tab()), Some(ids[8]));
    view.update_in(cx, |v, w, cx| {
        v.open_tab_menu(v.active_session, ids[8], gpui::point(px(x), px(y)), w, cx);
        assert!(matches!(v.overlay, ActiveOverlay::TabMenu(_)));
    }).unwrap();
    wait!(120);
    key!("escape");
    t.send(WM_MBUTTONUP, x, y, false);
    wait!(125);
    assert!(inspect!(|v: &FugueWorkspace| v.tab_input.middle_tab().is_none()
        && v.active_session().unwrap().tabs.iter().any(|tab| tab.id == ids[8])
        && matches!(&v.overlay, ActiveOverlay::Find { pane, query } if *pane == panes[1].id && query == "Task")));
    t.send(WM_MOUSEMOVE, x, y, false);
    t.send(WM_MBUTTONDOWN, x, y, false);
    wait!(100);
    t.send(WM_MBUTTONUP, x, y, false);
    wait!(200);
    assert!(inspect!(|v: &FugueWorkspace| v
        .active_session()
        .unwrap()
        .tabs
        .iter()
        .all(|tab| tab.id != ids[8])));
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find { pane, query } if *pane == panes[1].id && query == "Task"
            && v.palette_query.selected(query) == (3..3))));
    view.update_in(cx, |v, _, cx| {
        v.insert_committed_text("!");
        assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "Tas!k"));
        cx.notify();
    }).unwrap();
    panes[1].expect_input(&mut wires[1], &[]);
    key!("escape");
    key!("m");
    panes[1].expect_input(&mut wires[1], &[b"m"]);
    acknowledge_close(&mut wires[8]);

    // Closing the middle session should bring back Project at the same
    // index, including Find. Closing the last one falls back to Project.
    let (pipe, _server) = tokio::io::duplex(8192);
    let (client, _notifications) = crate::remote::FugueClient::from_async_stream(pipe, None, None);
    for (slot, from_peer) in [(1, false), (2, false), (1, true), (2, true)] {
        let (temporary, _wire) = TerminalPane::fixture_focus();
        let session = SessionModel::local_with_pane("Temporary".into(), temporary).unwrap();
        view.update_in(cx, |v, w, cx| {
            let project = v.active_session;
            v.open_find(panes[1].id, w);
            v.insert_committed_text("Project");
            v.blur_find();
            let id = session.id;
            v.sessions.insert(slot, session);
            v.active_session = id;
            if from_peer {
                let sid = format!("session:{id}");
                v.sessions[slot].client = Some(client.clone());
                v.sessions[slot].server_session_id = Some(sid.clone());
                let event = fugue_protocol::ServerEvent {
                    seq: slot as u64,
                    event: "session.closed".into(),
                    session_id: Some(sid),
                    window_id: None,
                    block_id: None,
                    payload: serde_json::json!({}),
                };
                let change = session_sync::Change::new(std::sync::Arc::downgrade(&client), event).unwrap();
                v.structures.note(change, &v.sessions);
                assert!(v.sync_structure(cx));
            } else {
                v.request_close(CloseScope::Session(id), w, cx);
            }
            assert_eq!(v.active_session, project);
            assert_eq!(v.sessions.len(), 2);
            assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
                if *pane == panes[1].id && query == "Project"
                    && v.palette_query.selected(query) == (0..7)));
            v.close_find(panes[1].id);
        }).unwrap();
    }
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
    eprintln!("Tab input passed tap, hold, Ctrl+9, hover, release mismatch, busy prompt, background close and PTY focus");
}
