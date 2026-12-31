//! Long tab strips: reveal, manual scrolling, stationary edge drag and cancellation.
use super::*;
use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::WM_MOUSEWHEEL};
pub(super) fn wheel(t: LightTarget, x: f32, y: f32, delta: i16) {
    send_wheel(t, x, y, delta, WM_MOUSEWHEEL);
}
pub(super) fn send_wheel(t: LightTarget, x: f32, y: f32, delta: i16, message: u32) {
    let mut p = POINT {
        x: (x * t.scale).round() as i32,
        y: (y * t.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(t.hwnd as _, &mut p), 0);
        let pos = ((p.y as isize & 65535) << 16) | (p.x as isize & 65535);
        assert_ne!(
            PostMessageW(t.hwnd as _, message, (delta as u16 as usize) << 16, pos),
            0
        );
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
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(190);
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    wait!(360);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(t.hwnd as _);
    }
    macro_rules! shot {
        ($name:expr) => {{
            let name = format!("strip-scroll-{}", $name);
            cx.background_executor()
                .spawn(async move { capture(t.hwnd, &name) })
                .await;
        }};
    }
    let mut wires = vec![];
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
            let mut s = v.active_session().unwrap().clone();
            s.id = Uuid::new_v4();
            s.name = "Project".into();
            s.client = None;
            s.server_session_id = None;
            s.remote_host_id = None;
            s.tabs.clear();
            s.panes.clear();
            s.collapsed = false;
            for i in 1..=38 {
                let (p, wire) = TerminalPane::fixture_focus();
                wires.push(wire);
                *p.program_name.lock().unwrap() = "pwsh.exe".into();
                p.fixture_output(format!("PS C:\\Project> Task {i:02}").as_bytes());
                let mut tab = crate::model::TabModel::single(p.id);
                tab.label = Some(format!("{i:02}"));
                s.panes.insert(p.id, p);
                s.tabs.push(tab);
            }
            s.selected_tab = s.tabs[0].id;
            let ids = s.tabs.iter().map(|t| t.id).collect::<Vec<_>>();
            v.active_session = s.id;
            let old = std::mem::replace(&mut v.sessions, vec![s]);
            v.session_headers = Default::default();
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs, ids)
        })
        .unwrap();
    wait!(400);
    for vertical in [false, true] {
        if vertical {
            view.update_in(cx, |v, _, cx| {
                v.prefs.tab_style = TabStyle::Left;
                v.prefs.dark_mode = true;
                v.sessions[0].selected_tab = ids[0];
                cx.notify();
            })
            .unwrap();
            wait!(300);
        }
        let name = if vertical { "side" } else { "top" };
        let handle = inspect!(|v: &FugueWorkspace| if vertical {
            v.session_headers.scroll.clone()
        } else {
            v.tab_drag.top.clone()
        });
        let pos = || {
            -f32::from(if vertical {
                handle.offset().y
            } else {
                handle.offset().x
            })
        };
        let max = f32::from(if vertical {
            handle.max_offset().height
        } else {
            handle.max_offset().width
        });
        let bounds = handle.bounds();
        eprintln!("Scroll {name} {bounds:?}, max {max}, position {}", pos());
        assert!(max > 300. && pos().abs() < 1.);
        if !vertical {
            let available = inspect!(|v: &FugueWorkspace| v.tab_drag.available.unwrap());
            assert!(
                (available - f32::from(bounds.size.width)).abs() < 1.,
                "long track must fill {available} pt"
            );
            view.update_in(cx, |v, _, cx| {
                v.sessions[0].name = "Workspace with a long session name".into();
                cx.notify();
            })
            .unwrap();
            wait!(245);
            let narrow = f32::from(handle.bounds().size.width);
            assert!(
                narrow < available - 25.,
                "longer session name reduces viewport: {narrow}, {available}"
            );
            shot!("top-narrow");
            view.update_in(cx, |v, _, cx| {
                v.prefs.hidden_tab_buttons = vec![crate::config::TabButton::Activity];
                cx.notify();
            })
            .unwrap();
            wait!(230);
            let reclaimed = f32::from(handle.bounds().size.width) - narrow;
            assert!(
                (reclaimed - 34.).abs() < 1.5,
                "hidden toolbar button freed {reclaimed} pt"
            );
            view.update_in(cx, |v, _, cx| {
                v.sessions[0].name = "Project".into();
                v.prefs.hidden_tab_buttons.clear();
                cx.notify();
            })
            .unwrap();
            wait!(230);
            assert_eq!(bounds, handle.bounds());
        }
        shot!(format!("{name}-start"));
        if vertical {
            view.update_in(cx, |v, _, cx| {
                v.filter_query = v.sessions[0].name.clone();
                assert!(!v.filter_query.trim().is_empty());
                v.move_filter_selection(-1);
                cx.notify();
            })
            .unwrap();
            wait!(280);
            assert_eq!(
                inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
                ids[37]
            );
            assert!(
                pos() > max - 2.,
                "filtered keyboard selection is off screen"
            );
            view.update_in(cx, |v, _, cx| {
                v.move_filter_selection(1);
                v.filter_query.clear();
                cx.notify();
            })
            .unwrap();
            wait!(280);
            assert!(pos().abs() < 1.);
        }
        key!("ctrl-shift-tab");
        assert_eq!(
            inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
            ids[37]
        );
        eprintln!("Scroll {name} end {}", pos());
        assert!(pos() > max - if vertical { 2. } else { 0.5 });
        shot!(format!("{name}-end"));
        // Select from a scrolled strip, then pause without lifting. Above,
        // the ordinary reveal would move the clicked tab to the far right.
        // In the sidebar, deliberately leave its first 12 points clipped.
        let held = if vertical { ids[12] } else { ids[30] };
        let anchor = |v: &FugueWorkspace| v.close_anchors.frame(held).unwrap();
        if vertical {
            let desired = pos() + f32::from(inspect!(anchor).top() - bounds.top()) + 12.;
            assert!(desired > 0. && desired < max);
            view.update_in(cx, |v, _, cx| {
                v.scroll_tab_strip(
                    true,
                    &gpui::ScrollWheelEvent {
                        position: bounds.center(),
                        delta: gpui::ScrollDelta::Pixels(gpui::point(px(0.), px(pos() - desired))),
                        modifiers: Default::default(),
                        touch_phase: gpui::TouchPhase::Moved,
                    },
                    cx,
                );
            })
            .unwrap();
            wait!(220);
        }
        let before = pos();
        let frame = inspect!(anchor);
        let (x, y) = if vertical {
            (100., f32::from(bounds.top()) + 9.)
        } else {
            (f32::from(frame.left()) + 16., f32::from(frame.center().y))
        };
        t.expect_hit(x, y, false, cx).await;
        let window_bounds = cx.update(|w, _| w.bounds()).unwrap();
        t.send(WM_LBUTTONDOWN, x, y, true);
        wait!(200);
        t.send(WM_MOUSEMOVE, x + 3., y + 2., true);
        wait!(190);
        assert!(
            inspect!(|v: &FugueWorkspace| v.tab_input.pending()
                && v.sessions[0].selected_tab == held
                && !v.tab_drag.pressed()
                && v.hovered_tab == Some(held)),
            "lost the pressed {name} tab"
        );
        assert_eq!(inspect!(anchor), frame, "tab moved under the held pointer");
        assert_eq!(pos(), before);
        assert_eq!(cx.update(|w, _| w.bounds()).unwrap(), window_bounds);
        shot!(format!("{name}-held"));
        t.send(WM_LBUTTONUP, x + 3., y + 2., false);
        wait!(300);
        assert!(inspect!(|v: &FugueWorkspace| !v.tab_input.pending()
            && !v.tab_drag.owns_preview()
            && v.sessions[0]
                .tabs
                .iter()
                .map(|t| t.id)
                .eq(ids.iter().copied())));
        let after = inspect!(anchor);
        if vertical {
            assert!((f32::from(after.top() - bounds.top())).abs() <= 1.5);
        } else {
            assert!((f32::from(bounds.right() - after.right()) - 3.).abs() <= 1.5);
        }
        assert!(pos() < before - 8.);
        shot!(format!("{name}-released"));
        if !vertical {
            // Keep the same narrow tab under the pointer while changing
            // the content behind Close. Neither the ink nor the hit box moves.
            let id = ids[26];
            let rect = |v: &FugueWorkspace| v.close_anchors.frame(id).unwrap();
            let original = inspect!(rect);
            let x = f32::from(original.left()) + 16.;
            let y = f32::from(original.center().y);
            t.send(WM_MOUSEMOVE, 430., 260., false);
            wait!(140);
            shot!("top-close-before");
            t.send(WM_MOUSEMOVE, x, y, false);
            wait!(150);
            assert!(inspect!(|v: &FugueWorkspace| v.tab_close_visible(id)));
            shot!("top-close-title");
            view.update_in(cx, |v, _, cx| {
                v.sessions[0].tabs[26].label = Some("WWWW".into());
                cx.notify();
            })
            .unwrap();
            wait!(130);
            shot!("top-close-renamed");
            view.update_in(cx, |v, _, cx| {
                v.sessions[0].tabs[26].muted = true;
                cx.notify();
            })
            .unwrap();
            wait!(130);
            shot!("top-close-muted");
            t.send(WM_MOUSEMOVE, 430., 260., false);
            wait!(140);
            assert!(!inspect!(|v: &FugueWorkspace| v.tab_close_visible(id)));
            shot!("top-mute-restored");
            view.update_in(cx, |v, _, cx| {
                v.prefs.motion = crate::config::Motion::Snappy;
                v.prefs.bounces_tab_icons = true;
                let s = &mut v.sessions[0];
                s.tabs[26].muted = false;
                let mut a = BlockActivity::idle(0);
                a.phase = Phase::Blocked;
                a.blocked = Some(fugue_protocol::BlockedDetail {
                    kind: fugue_protocol::BlockedKind::Question,
                    detail: None,
                    message: "Waiting for your input".into(),
                });
                *s.panes[&s.tabs[26].focused_pane].activity.lock().unwrap() = Some(a);
                cx.notify();
            })
            .unwrap();
            wait!(1670);
            t.send(WM_MOUSEMOVE, x, y, false);
            wait!(150);
            assert!(inspect!(|v: &FugueWorkspace| v.tab_close_visible(id)));
            shot!("top-close-waiting");
            t.send(WM_MOUSEMOVE, 430., 260., false);
            view.update_in(cx, |v, _, cx| {
                v.prefs.motion = crate::config::Motion::Off;
                v.prefs.bounces_tab_icons = prefs.bounces_tab_icons;
                let s = &mut v.sessions[0];
                *s.panes[&s.tabs[26].focused_pane].activity.lock().unwrap() = None;
                s.tabs[26].label = Some("27".into());
                cx.notify();
            })
            .unwrap();
            wait!(190);
            assert_eq!(inspect!(rect), original);
            assert_eq!(
                inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
                held
            );
            shot!("top-close-restored");
        }
        key!("ctrl-9");
        assert_eq!(
            inspect!(|v: &FugueWorkspace| v.sessions[0].selected_tab),
            ids[37]
        );
        assert!((pos() - max).abs() <= 2.);
        key!("ctrl-shift-tab");
        let frame = inspect!(|v: &FugueWorkspace| v.close_anchors.frame(ids[36]).unwrap());
        if vertical {
            assert!(pos() > max - if vertical { 2. } else { 0.5 });
        } else {
            assert!((f32::from(bounds.right() - frame.right()) - 3.).abs() < 1.5);
        }
        key!("ctrl-tab");
        key!("ctrl-tab");
        assert!(pos().abs() < 1.);
        let cross = if vertical { 100. } else { 23. };
        let pt = |value: f32| {
            if vertical {
                (cross, value)
            } else {
                (value, cross)
            }
        };
        let (x, y) = pt(440.);
        t.send(WM_MOUSEMOVE, x, y, false);
        wheel(t, x, y, -240);
        wait!(280);
        let manual = pos();
        assert!(manual > 5.);
        // A notch is an integral number of system lines. The strip uses
        // 20 pt per line even when the terminal font or theme changes.
        if manual < max - 1. {
            assert!(
                (manual / 40. - (manual / 40.).round()).abs() < 0.01,
                "{manual}"
            );
        }
        wait!(200);
        assert_eq!(pos(), manual, "manual scroll snapped back");
        shot!(format!("{name}-wheel"));
        // GPUI projects Shift+vertical wheel onto X. Replay the projected
        // lines in both directions, then pinch over the same document.
        view.update_in(cx, |v, _, cx| {
            let mut event = gpui::ScrollWheelEvent {
                position: gpui::point(px(x), px(y)),
                ..Default::default()
            };
            event.modifiers.shift = true;
            event.delta = gpui::ScrollDelta::Lines(gpui::point(manual / 20., 0.));
            v.scroll_tab_strip(vertical, &event, cx);
            assert!(pos().abs() < 1., "lost Shift+wheel on {name}");
            event.delta = gpui::ScrollDelta::Lines(gpui::point(-manual / 20., 0.));
            v.scroll_tab_strip(vertical, &event, cx);
            assert!((pos() - manual).abs() < 1.);
            event.modifiers = gpui::Modifiers::control();
            event.delta = gpui::ScrollDelta::Pixels(gpui::point(px(0.), px(64.)));
            v.scroll_tab_strip(vertical, &event, cx);
            assert!((pos() - manual).abs() < 1., "pinch scrolled {name}");
        }).unwrap();
        wait!(140);
        shot!(format!("{name}-pinch"));
        wheel(t, x, y, 480);
        wait!(230);
        assert!(pos().abs() < 1.);
        if !vertical {
            let strip = inspect!(|v: &FugueWorkspace| v.above_strip_bounds());
            // The bottom inset has a native caption hit but still scrolls
            // the strip. A wheel over that inset must not move twice.
            let edge = f32::from(strip.bottom()) - 1.5;
            t.expect_hit(x, edge, true, cx).await;
            wheel(t, x, edge, -240);
            wait!(270);
            assert!(
                (pos() - manual).abs() < 1.,
                "missing or duplicate caption wheel"
            );
            shot!("top-caption-wheel");
            wheel(t, x, edge, 480);
            wait!(210);
            assert!(pos().abs() < 1.);
            t.expect_hit(x, y, false, cx).await;
        }
        use windows_sys::Win32::UI::WindowsAndMessaging::WM_MOUSEHWHEEL;
        send_wheel(t, x, y, 120, WM_MOUSEHWHEEL);
        wait!(190);
        if vertical {
            assert!(
                pos().abs() < 1.,
                "sideways wheel moved sidebar by {}",
                pos()
            );
        } else {
            assert!(pos() > 1., "horizontal wheel did not scroll top strip");
        }
        send_wheel(t, x, y, -120, WM_MOUSEHWHEEL);
        wait!(190);
        assert!(pos().abs() < 1.);
        // Select the last tab and browse before its first layout. The
        // measurement in the next frame must not override the gesture.
        view.update_in(cx, |v, _, cx| {
            v.sessions[0].selected_tab = ids[37];
            v.scroll_tab_strip(
                vertical,
                &gpui::ScrollWheelEvent {
                    position: gpui::point(px(x), px(y)),
                    delta: gpui::ScrollDelta::Pixels(gpui::point(px(0.), px(-86.5))),
                    modifiers: Default::default(),
                    touch_phase: gpui::TouchPhase::Moved,
                },
                cx,
            );
        })
        .unwrap();
        wait!(275);
        assert!(
            (pos() - 86.5).abs() < 1.,
            "deferred reveal displaced manual browse {}",
            pos()
        );
        view.update_in(cx, |v, _, cx| {
            v.sessions[0].selected_tab = ids[0];
            cx.notify();
        })
        .unwrap();
        wait!(240);
        assert!(
            pos().abs() < 1.,
            "a later selection must still reveal its tab"
        );
        eprintln!(
            "Scroll {name} vertical/horizontal wheel, fractional browse and reselection passed"
        );
        let center = inspect!(|v: &FugueWorkspace| v.close_anchors.frame(ids[0]).unwrap().center());
        let from = f32::from(if vertical { center.y } else { center.x });
        let (x, y) = pt(from);
        let (dx, dy) = pt(from + 9.);
        let end = f32::from(if vertical {
            bounds.bottom()
        } else {
            bounds.right()
        });
        let (ex, ey) = pt(end - 5.);
        t.send(WM_MOUSEMOVE, x, y, false);
        t.send(WM_LBUTTONDOWN, x, y, true);
        wait!(90);
        t.send(WM_MOUSEMOVE, dx, dy, true);
        wait!(90);
        t.send(WM_MOUSEMOVE, ex, ey, true);
        wait!(520);
        let edge = pos();
        eprintln!("Scroll {name} during stationary drag {edge}");
        assert!(edge > 65. && edge < 255.);
        shot!(format!("{name}-drag"));
        if vertical {
            key!("escape");
            t.send(WM_LBUTTONUP, ex, ey, false);
            wait!(280);
            assert_eq!(
                inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[0].id),
                ids[0]
            );
            assert!(
                pos().abs() < 1.,
                "cancel should reveal the original selection"
            );
            shot!("side-cancel");
        } else {
            let (mx, my) = pt(end - 104.);
            t.send(WM_MOUSEMOVE, mx, my, true);
            wait!(160);
            let stopped = pos();
            wait!(170);
            assert_eq!(pos(), stopped);
            t.send(WM_LBUTTONUP, mx, my, false);
            wait!(330);
            let index = inspect!(|v: &FugueWorkspace| v.sessions[0]
                .tabs
                .iter()
                .position(|t| t.id == ids[0])
                .unwrap());
            let expected = ((end - 104. - from + stopped) / 65.).round() as usize;
            assert_eq!(index, expected, "movement includes scrolled distance");
            shot!("top-committed");
            view.update_in(cx, |v, _, cx| {
                let tab = v.sessions[0].tabs.remove(index);
                v.sessions[0].tabs.insert(0, tab);
                cx.notify();
            })
            .unwrap();
            wait!(240);
        }
    }
    view.update_in(cx, |v, _, cx| {
        v.sessions = old;
        v.active_session = active;
        v.prefs = prefs;
        v.session_headers = Default::default();
        cx.notify();
    })
    .unwrap();
    wait!(260);
    eprintln!("Long tab strips passed reveal, wheel, edge scroll, stop, drop and cancellation");
}
