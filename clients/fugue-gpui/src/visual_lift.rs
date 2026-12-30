//! Hold actual GPUI tab drags at measured points along the capsule-to-card spring.
use super::*;
use crate::chrome::DOT_SAMPLE;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let hwnd = target.hwnd;
    let (pane, mut first) = TerminalPane::fixture_focus();
    let (other, mut second) = TerminalPane::fixture_focus();
    let (split, mut third) = TerminalPane::fixture_focus();
    let mut s = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let id = s.selected_tab;
    s.tabs[0].label = Some("Review".into());
    s.tabs.push(crate::model::TabModel::single(other.id));
    s.panes.insert(other.id, other.clone());
    for p in [&pane, &other] {
        *p.cwd.lock().unwrap() = "/work/fugue".into();
        let mut a = BlockActivity::idle(0);
        a.phase = Phase::Working;
        *p.activity.lock().unwrap() = Some(a);
    }
    pane.fixture_output(
        b"Reviewing changes\r\n  src/chrome.rs\r\n  src/workspace.rs\r\n\r\nRun tests\r\n\x1b[48;2;226;30;78m                      \x1b[0m\r\n\x1b[48;2;18;166;112m                      \x1b[0m\r\nReady ",
    );
    let (prefs, active, old) = view
        .update_in(cx, |v, w, cx| {
            let old = std::mem::replace(&mut v.sessions, vec![s]);
            let active = std::mem::replace(&mut v.active_session, v.sessions[0].id);
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.language = Language::English;
            v.prefs.motion = Motion::Natural;
            v.prefs.sidebar_width = 240.;
            v.prefs.sidebar_visible = true;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.fill_tabs = false;
            v.prefs.blink_ms = 0;
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (prefs, active, old)
        })
        .unwrap();
    macro_rules! shot {
        ($name:literal) => {{
            view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
            wait(240).await;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("lift-", $name)) })
                .await;
        }};
    }
    macro_rules! state {
        ($expanded:expr) => {{
            wait(190).await;
            view.update_in(cx, |v, _, _| {
                assert!(
                    v.tab_drag.hidden(id),
                    "source must stay hidden while lifting"
                );
                assert_eq!(v.tab_drag.detached(), $expanded);
                assert_eq!(v.active_session().unwrap().selected_tab, id);
            })
            .unwrap();
        }};
    }
    target.send(WM_MOUSEMOVE, 430., 260., false);
    wait(530).await;
    DOT_SAMPLE.set(Some(0));
    shot!("first");
    DOT_SAMPLE.set(Some(300_000_000));
    shot!("second");
    DOT_SAMPLE.set(Some(600_000_000));
    shot!("third");
    view.update_in(cx, |v, _, _| v.prefs.motion = Motion::Off)
        .unwrap();
    shot!("paused");
    view.update_in(cx, |v, _, _| v.prefs.motion = Motion::Natural)
        .unwrap();
    for style in [TabStyle::Above, TabStyle::Left, TabStyle::Right] {
        let sidebar = style.is_sidebar();
        let right = style == TabStyle::Right;
        if sidebar {
            view.update_in(cx, |v, _, cx| {
                v.prefs.tab_style = style;
                if right {
                    v.prefs.pane_style = PaneStyle::Compact;
                    v.prefs.motion = Motion::Off;
                    let s = &mut v.sessions[0];
                    let t = &mut s.tabs[0];
                    t.layout = t.layout.split_leaf(pane.id, crate::model::SplitAxis::Columns, split.id);
                    s.panes.insert(split.id, split.clone());
                    split.fixture_output(b"Release window\r\n\x1b[48;2;30;65;224m                    \x1b[0m\r\nWaiting");
                }
                cx.notify()
            })
            .unwrap();
            wait(540).await;
            if right {
                shot!("split-source");
            }
        }
        let center = view
            .update_in(cx, |v, _, _| v.close_anchors.frame(id).unwrap().center())
            .unwrap();
        let (x, y) = (f32::from(center.x), f32::from(center.y));
        target.send(WM_MOUSEMOVE, x, y, false);
        if !sidebar {
            shot!("hover");
            // Drag a close press off the row. A release outside must give the
            // trailing slot back to the dots without another pointer move.
            let close = view.update_in(cx, |v, _, _| {
                v.close_controls.frame(id).unwrap().center()
            }).unwrap();
            target.send(WM_MOUSEMOVE, close.x.into(), close.y.into(), false);
            wait(80).await;
            target.send(WM_LBUTTONDOWN, close.x.into(), close.y.into(), true);
            wait(90).await;
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.chrome_press, Some(ChromeControl::Command(id, AppCommand::CloseTab)));
            }).unwrap();
            target.send(WM_MOUSEMOVE, x, y + 65., true);
            wait(90).await;
            target.send(WM_LBUTTONUP, x, y + 65., false);
            wait(140).await;
            view.update_in(cx, |v, _, _| {
                assert!(v.chrome_press.is_none() && v.hovered_tab.is_none());
                assert!(v.close_prompt.is_none() && !v.tab_drag.owns_preview());
                assert_eq!(v.sessions[0].tabs.len(), 2);
            }).unwrap();
            cx.background_executor()
                .spawn(async move { capture(hwnd, "lift-close-cancelled") })
                .await;
            target.send(WM_MOUSEMOVE, x, y, false);
            wait(90).await;
        }
        target.send(WM_LBUTTONDOWN, x, y, true);
        wait(90).await;
        let (dx, dy) = if sidebar { (0., 12.) } else { (24., 0.) };
        target.send(WM_MOUSEMOVE, x + dx, y + dy, true);
        wait(120).await;
        target.send(WM_MOUSEMOVE, x + dx, y + dy, true);
        state!(false);
        if right {
            shot!("split-capsule");
        } else if sidebar {
            shot!("side-capsule");
        } else {
            shot!("top-capsule");
            let empty = view.update_in(cx, |v, _, _| {
                let end = v.above_strip_bounds().right() - px(8.);
                assert!(end > v.tab_drag.top.bounds().right());
                f32::from(end)
            }).unwrap();
            target.send(WM_MOUSEMOVE, empty, y, true);
            state!(false);
            target.send(WM_MOUSEMOVE, x + dx, y, true);
            state!(false);
        }
        view.update_in(cx, |v, _, _| {
            v.tab_drag.lift_sample = (!right).then_some(0.5)
        })
        .unwrap();
        if right {
            // Simulate a failed PrintWindow before the first detached paint.
            // The header remains visible, without a synthetic plain-text grid.
            view.update_in(cx, |v, _, cx| {
                let drag = v.tab_drag.preview.clone().unwrap();
                drag.update(cx, |d, _| d.fail_capture());
            }).unwrap();
        }
        target.send(WM_MOUSEMOVE, 640., 340., true);
        state!(true);
        if right {
            shot!("split-unavailable");
            target.send(WM_MOUSEMOVE, x, y, true);
            state!(false);
            target.send(WM_MOUSEMOVE, 640., 340., true);
            state!(true);
        }
        if !right {
            if sidebar {
                shot!("side-half");
            } else {
                shot!("top-half");
            }
        }
        view.update_in(cx, |v, _, cx| {
            v.tab_drag.lift_sample = None;
            cx.notify()
        })
        .unwrap();
        wait(460).await;
        if right {
            shot!("split-card");
            // A busy sibling still drives the strip, but not the lifted pane.
            *pane.activity.lock().unwrap() = Some(BlockActivity::idle(0));
            *split.activity.lock().unwrap() = other.activity.lock().unwrap().clone();
            view.update_in(cx, |v, _, _| {
                let s = &v.sessions[0];
                assert!(v.tab_status(s, &s.tabs[0]).working());
                assert!(!v.lift_caption(s, &s.tabs[0]).working);
            }).unwrap();
            *pane.activity.lock().unwrap() = other.activity.lock().unwrap().clone();
            *split.activity.lock().unwrap() = None;
            pane.fixture_output(b"\r\n\x1b[48;2;200;30;210m   Updated output     \x1b[0m\r\n");
            split.fixture_output(b"\r\n\x1b[48;2;20;180;200m    New output      \x1b[0m\r\n");
            shot!("split-output");
            target.send(WM_MOUSEMOVE, x, y, true);
            state!(false);
            target.send(WM_MOUSEMOVE, 640., 340., true);
            state!(true);
            shot!("split-again");
        } else if sidebar {
            shot!("side-card");
        } else {
            shot!("top-card");
        }
        // The lifted pane is still observed after mouse-down. Keep the
        // terminal snapshot fixed while the command and its detail change.
        if !right {
            let mut run = fugue_protocol::AgentCommandRun {
                id: "cmd_studio".into(),
                name: "Studio".into(),
                agent: Some("codex".into()),
                state: "running".into(),
                ..Default::default()
            };
            for failed in [false, true] {
                if failed {
                    run.state = "failed".into();
                }
                pane.sample_run(Some(&run));
                view.update_in(cx, |v, _, _| {
                    let s = &v.sessions[0];
                    let words = v.lift_caption(s, &s.tabs[0]);
                    assert_eq!(words.title, "Studio");
                    assert_eq!(words.detail, if failed { "Not started" } else { "Review" });
                    assert_eq!(words.reveal_detail, sidebar);
                }).unwrap();
                match (sidebar, failed) {
                    (false, false) => shot!("top-command"),
                    (false, true) => shot!("top-failure"),
                    (true, false) => shot!("side-command"),
                    (true, true) => shot!("side-failure"),
                }
            }
            pane.sample_run(None);
            view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
            wait(140).await;
        }
        let mut held_panel = None;
        // Move the same grip through both client edges. Print only our
        // own preview HWND, even if the desktop underneath is occupied.
        if right || !sidebar {
            use windows_sys::Win32::{
                Foundation::{POINT, RECT},
                Graphics::Gdi::ClientToScreen,
                UI::{Input::KeyboardAndMouse::GetCapture, WindowsAndMessaging::*},
            };
            let (width, height) = if right { (272., 234.) } else { (328., 228.) };
            let mut previous = None;
            for edge in [1320., -40.] {
                target.send(WM_MOUSEMOVE, edge, 340., true);
                wait(480).await;
                let panel = view
                    .update_in(cx, |v, _, cx| {
                        eprintln!("Desktop drag x={edge}: active={} capture={} foreground={} source={} held={} dragging={}",v.window_active,unsafe{GetCapture() as isize},unsafe{GetForegroundWindow() as isize}, hwnd,v.tab_drag.pressed(),cx.has_active_drag());
                        let p = v
                            .tab_drag
                            .preview
                            .as_ref()
                            .unwrap()
                            .read(cx)
                            .panel_handle(cx)
                            .expect("desktop preview");
                        assert!(v.tab_drag.detached());
                        unsafe {
                            assert_eq!(GetCapture() as isize, hwnd, "preview took the mouse");
                            assert_eq!(GetWindow(p as _, GW_OWNER) as isize, hwnd);
                            assert_ne!(IsWindowVisible(p as _), 0);
                            let styles = GetWindowLongPtrW(p as _, GWL_EXSTYLE) as u32;
                            let flags = WS_EX_NOACTIVATE
                                | WS_EX_TOOLWINDOW
                                | WS_EX_TRANSPARENT
                                | WS_EX_LAYERED;
                            assert_eq!(styles & flags, flags);
                            assert_ne!(GetForegroundWindow() as isize, p);
                            assert_eq!(
                                SendMessageW(p as _, WM_NCHITTEST, 0, 0),
                                HTTRANSPARENT as isize
                            );
                            let mut grip = POINT {
                                x: (edge * target.scale).round() as i32,
                                y: (340. * target.scale).round() as i32,
                            };
                            assert_ne!(ClientToScreen(hwnd as _, &mut grip), 0);
                            let mut r: RECT = std::mem::zeroed();
                            assert_ne!(GetWindowRect(p as _, &mut r), 0);
                            eprintln!(
                                "Desktop card x={edge} grip=({},{}) center=({},{}) frame={}x{}",
                                grip.x,
                                grip.y,
                                (r.left + r.right) / 2,
                                (r.top + r.bottom) / 2,
                                r.right - r.left,
                                r.bottom - r.top
                            );
                            assert!(
                                ((r.left + r.right) / 2 - grip.x).abs() <= 2
                                    && ((r.top + r.bottom) / 2 - grip.y).abs() <= 2
                            );
                            let scale =
                                windows_sys::Win32::UI::HiDpi::GetDpiForWindow(p as _) as f32 / 96.;
                            assert!(
                                ((r.right - r.left) as f32 - (width + 40.) * scale).abs() <= 2.
                                    && ((r.bottom - r.top) as f32 - (height + 40.) * scale).abs()
                                        <= 2.
                            );
                        }
                        p
                    })
                    .unwrap();
                if let Some(last) = previous {
                    assert_eq!(panel, last, "one panel per gesture");
                }
                previous = Some(panel);
                let name = match (right, edge > 0.) {
                    (true, true) => "lift-desktop-split-right",
                    (true, false) => "lift-desktop-split-left",
                    (false, true) => "lift-desktop-top-right",
                    (false, false) => "lift-desktop-top-left",
                };
                cx.background_executor()
                    .spawn(async move { capture(panel, name) })
                    .await;
                // Reverse twice before the next frame. A delayed desktop
                // update must not show another copy after coming inside.
                for x in [640., edge, 640.] {
                    target.send(WM_MOUSEMOVE, x, 340., true);
                }
                wait(250).await;
                unsafe {
                    assert_eq!(GetCapture() as isize, hwnd);
                    assert_eq!(IsWindowVisible(panel as _), 0, "duplicate card on return");
                }
            }
            held_panel = previous;
        }
        target.send(WM_MOUSEMOVE, x, y, true);
        state!(false);
        wait(530).await;
        if right {
            shot!("split-return");
        } else if sidebar {
            shot!("side-return");
        } else {
            shot!("top-return");
        }
        if !right && !crate::config::reduce_motion() {
            let freeze = |v: &mut FugueWorkspace, elapsed: f32, expanded: bool| {
                v.tab_drag.landing_sample = Some(elapsed);
                if expanded {
                    v.tab_drag.lift_sample = Some(1. - Motion::Natural.progress(elapsed, false));
                }
            };
            if !sidebar {
                target.send(WM_MOUSEMOVE, 640., 340., true);
                state!(true);
                wait(600).await;
                view.update_in(cx, |v, _, _| freeze(v, 0., true)).unwrap();
                cx.update(|w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)
                })
                .unwrap();
                target.send(WM_LBUTTONUP, 640., 340., false);
                shot!("escape-start");
                view.update_in(cx, |v, _, _| {
                    assert!(!v.tab_drag.pressed() && v.tab_drag.hidden(id));
                    freeze(v, 0.080, true);
                })
                .unwrap();
                shot!("escape-flight");
                view.update_in(cx, |v, _, cx| {
                    v.tab_drag.landing_sample = None;
                    v.tab_drag.lift_sample = None;
                    cx.notify();
                })
                .unwrap();
                wait(560).await;
                shot!("escape-landed");
                view.update_in(cx, |v, _, _| {
                    assert!(v.tab_drag.preview.is_none());
                    assert_eq!(v.sessions[0].tabs[0].id, id);
                })
                .unwrap();
            } else {
                // Let the capsule extend beyond the sidebar. The return
                // belongs above the terminal, not inside the clipped list.
                target.send(WM_MOUSEMOVE, x + 60., y + 7., true);
                state!(false);
                shot!("release-held");
                view.update_in(cx, |v, _, _| freeze(v, 0., false)).unwrap();
                target.send(WM_LBUTTONUP, x + 60., y + 7., false);
                shot!("release-start");
                view.update_in(cx, |v, _, _| {
                    assert!(v.tab_drag.hidden(id) && !v.tab_drag.pressed());
                    freeze(v, 0.080, false);
                })
                .unwrap();
                shot!("release-flight");
                target.send(WM_MOUSEMOVE, x, y, false);
                wait(80).await;
                view.update_in(cx, |v, _, _| {
                    assert!(v.tab_drag.owns_preview());
                    assert!(v.hovered_tab.is_none(), "no close button during landing");
                    assert!(v.tab_preview.visible().is_none());
                }).unwrap();
                target.send(WM_LBUTTONDOWN, x, y, true);
                wait(110).await;
                view.update_in(cx, |v, _, _| {
                    assert!(
                        v.tab_drag.preview.is_none(),
                        "second press retires the prior preview"
                    );
                    v.tab_drag.landing_sample = None;
                })
                .unwrap();
                target.send(WM_LBUTTONUP, x, y, false);
                shot!("release-repressed");
            }
        } else {
            target.send(WM_LBUTTONUP, x, y, false);
            wait(90).await;
            view.update_in(cx, |v, _, _| assert!(v.tab_drag.preview.is_none()))
                .unwrap();
            if right {
                shot!("split-landed");
            }
        }
        wait(200).await;
        if let Some(p) = held_panel {
            assert_eq!(
                unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsWindow(p as _) },
                0,
                "released panel leaked"
            );
        }
        view.update_in(cx, |v, _, _| {
            assert!(!v.tab_drag.pressed());
            let s = v.active_session().unwrap();
            assert_eq!((s.selected_tab, s.tabs.len()), (id, 2));
        })
        .unwrap();
    }
    // PaneDragChip freezes the header at lift, unlike a live tab card.
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.pane_style = PaneStyle::Comfortable;
        pane.sample_run(Some(&fugue_protocol::AgentCommandRun {
            id: "cmd_studio".into(),
            name: "Studio".into(),
            state: "running".into(),
            ..Default::default()
        }));
        *pane.label.lock().unwrap() = Some("Review".into());
        cx.notify();
    }).unwrap();
    wait(520).await;
    target.send(WM_MOUSEMOVE, 56., 64., false);
    wait(95).await;
    target.send(WM_LBUTTONDOWN, 56., 64., true);
    wait(80).await;
    target.send(WM_MOUSEMOVE, 740., 340., true);
    shot!("pane-command");
    view.update_in(cx, |v, _, _| assert_eq!(v.pane_drag.dragging(), Some(pane.id))).unwrap();
    pane.sample_run(None);
    *pane.label.lock().unwrap() = Some("Updated".into());
    shot!("pane-updated");
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)).unwrap();
    target.send(WM_LBUTTONUP, 740., 340., false);
    wait(280).await;
    view.update_in(cx, |v, _, _| {
        assert!(!v.pane_drag.pressed());
        assert_eq!(v.sessions[0].tabs[0].layout.pane_ids(), [pane.id, split.id]);
    }).unwrap();
    DOT_SAMPLE.set(None);
    pane.expect_input(&mut first, &[]);
    other.expect_input(&mut second, &[]);
    split.expect_input(&mut third, &[]);
    view.update_in(cx, |v, _, cx| {
        v.prefs = prefs;
        v.sessions = old;
        v.active_session = active;
        cx.notify();
    })
    .unwrap();
    println!("Tab lift: Escape, re-press, motion off, frozen split and three empty PTY streams");
}
