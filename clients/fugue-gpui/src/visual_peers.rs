//! Exercise HWND hit testing and input routing across mirrors and independent windows.
use super::*;
use windows_sys::Win32::{
    Foundation::POINT,
    UI::{
        Input::KeyboardAndMouse::SetActiveWindow,
        WindowsAndMessaging::{GetWindowRect, SetWindowPos, SWP_NOACTIVATE},
    },
};

fn place(t: LightTarget, x: i32, y: i32, width: i32, height: i32) {
    unsafe {
        assert_ne!(
            SetWindowPos(
                t.hwnd as _,
                std::ptr::null_mut(),
                x,
                y,
                width,
                height,
                SWP_NOACTIVATE
            ),
            0
        )
    }
}
fn transfer(src: LightTarget, dst: LightTarget, x: f32, y: f32) -> (f32, f32) {
    let mut p = POINT {
        x: (x * dst.scale).round() as i32,
        y: (y * dst.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(dst.hwnd as _, &mut p), 0);
        assert_ne!(ScreenToClient(src.hwnd as _, &mut p), 0);
    }
    (p.x as f32 / src.scale, p.y as f32 / src.scale)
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
            let hwnd = $t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("peer-", $name)) })
                .await;
        }};
    }
    macro_rules! drag {
        ($t:expr,$origin:expr,$to:expr) => {{
            let p = $origin;
            let (x, y) = (f32::from(p.x), f32::from(p.y));
            $t.send(WM_MOUSEMOVE, x, y, false);
            $t.send(WM_LBUTTONDOWN, x, y, true);
            wait!(85);
            $t.send(WM_MOUSEMOVE, x + 9., y + 2., true);
            wait!(100);
            $t.send(WM_MOUSEMOVE, $to.0, $to.1, true);
            wait!(205);
        }};
    }
    wait!(400);
    let src = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(src);
    let (old_rect, work) = unsafe {
        let mut r: RECT = std::mem::zeroed();
        let mut m: MONITORINFO = std::mem::zeroed();
        m.cbSize = std::mem::size_of::<MONITORINFO>() as _;
        assert_ne!(GetWindowRect(src.hwnd as _, &mut r), 0);
        assert_ne!(
            GetMonitorInfoW(
                MonitorFromWindow(src.hwnd as _, MONITOR_DEFAULTTONEAREST),
                &mut m
            ),
            0
        );
        (r, m.rcWork)
    };
    let mut wires = vec![];
    let mut panes = vec![];
    let (old, prefs, active, first, second, review, notes) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            let active = v.active_session;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.sidebar_visible = true;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.language = Language::English;
            v.prefs.sidebar_width = 240.;
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.blink_ms = 0;
            let mut sessions = vec![];
            for (name, labels) in [
                ("Project", ["Build", "Review"]),
                ("Journal", ["Notes", "Logs"]),
            ] {
                let mut s = v.active_session().unwrap().clone();
                s.client = None;
                s.server_session_id = None;
                s.remote_host_id = None;
                s.id = Uuid::new_v4();
                s.name = name.into();
                s.tabs.clear();
                s.panes.clear();
                s.collapsed = false;
                for label in labels {
                    let (p, wire) = TerminalPane::fixture_focus();
                    *p.program_name.lock().unwrap() = "pwsh.exe".into();
                    p.fixture_output(format!("PS C:\\{name}> {label}").as_bytes());
                    let mut tab = crate::model::TabModel::single(p.id);
                    tab.label = Some(label.into());
                    s.tabs.push(tab);
                    s.panes.insert(p.id, p.clone());
                    panes.push(p);
                    wires.push(wire);
                }
                s.selected_tab = s.tabs[0].id;
                sessions.push(s);
            }
            let old = std::mem::replace(&mut v.sessions, sessions);
            v.active_session = v.sessions[0].id;
            v.sessions[0].selected_tab = v.sessions[0].tabs[1].id;
            eprintln!("Peer tabs: opening replica");
            v.open_replica(w, cx);
            cx.notify();
            (
                old,
                prefs,
                active,
                v.active_session,
                v.sessions[1].id,
                v.sessions[0].selected_tab,
                v.sessions[1].selected_tab,
            )
        })
        .unwrap();
    wait!(550);
    let main = cx.window_handle();
    let peer = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|w| w.window_id() != main.window_id())
                .find_map(|w| w.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("peer");
    let (dst, mirror) = peer
        .update(cx, |v, w, _| {
            assert_eq!(v.focused_pane().unwrap().id, panes[1].id);
            (
                LightTarget::new(w),
                v.sessions[0].panes[&panes[1].id].clone(),
            )
        })
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        // A mirror has the same two sessions. The other local session
        // should appear once, with no duplicate under Other Windows.
        let rows = v.tab_destinations(&v.sessions[0], cx);
        assert_eq!(rows, vec![(host_palette::TabDestination::Here(second), "Journal")]);
    }).unwrap();
    let _other = tile_roundtrip::FixturePointer::new(dst);
    let width = (840. * src.scale) as i32;
    let height = (580. * src.scale) as i32;
    let half = (work.right - work.left) / 2;
    eprintln!("Peer tabs: positioning windows");
    place(
        src,
        work.left + half - width - 4,
        work.top + 28,
        width,
        height,
    );
    place(dst, work.left + half + 4, work.top + 28, width, height);
    unsafe {
        SetActiveWindow(src.hwnd as _);
    }
    wait!(500);
    panes[1].fixture_confirm_size();
    wait!(250);
    let mut baseline = Vec::new();
    // No GPUI notify or synthetic input between samples. Both the active
    // and background HWND must repaint from the same PTY revision alone.
    for (step, bytes) in [
        &b""[..],
        b"\x1b7\r\n\x1b[48;2;15;185;90m                            \x1b[0m",
        b"\r\x1b[2K\x1b8",
    ].into_iter().enumerate() {
        if !bytes.is_empty() {
            panes[1].fixture_output(bytes);
            wait!(350);
        }
        for (i, target) in [src, dst].into_iter().enumerate() {
            let hwnd = target.hwnd;
            let frame = cx.background_executor().spawn(async move {
                let frame = window_pixels(hwnd);
                frame.save(FuguePreferences::config_path().with_file_name(
                    format!("mirror-output-{i}-{step}.png"))).unwrap();
                frame
            }).await;
            if step == 0 {
                baseline.push(frame);
                continue;
            }
            let start = (90. * target.scale) as u32 * frame.width();
            assert_eq!(baseline[i].dimensions(), frame.dimensions());
            let changed = baseline[i].pixels().zip(frame.pixels()).skip(start as usize)
                .filter(|(a,b)| (0..3).any(|c| a[c].abs_diff(b[c]) > 30)).count();
            eprintln!("Peer tabs: window {i} step {step} changed {changed} pixels");
            assert_eq!(changed > 1000, step == 1, "mirror step {step}, HWND {hwnd}: {changed}");
        }
    }
    eprintln!("Peer tabs: both windows repainted new and erased terminal output without input");
    peer.update(cx, |v, _, cx| {
        v.active_session = second;
        cx.notify();
    }).unwrap();
    wait!(300);
    let (origin, to) = (
        view.update_in(cx, |v, _, _| {
            let r = v.close_anchors.frame(review).unwrap();
            gpui::point(r.right() - px(46.), r.center().y)
        })
        .unwrap(),
        peer.update(cx, |v, _, _| {
            let pt = v.close_anchors.frame(notes).unwrap().center();
            transfer(src, dst, f32::from(pt.x) + 14., f32::from(pt.y))
        })
        .unwrap(),
    );
    view.update_in(cx, |v, _, cx| {
        assert!(!v.pane_drag_covered(origin, cx));
        assert!(v.pane_drag_covered(gpui::point(px(to.0), px(to.1)), cx));
    }).unwrap();
    for cancel in [true, false] {
        drag!(src, origin, to);
        let trace = view.update_in(cx, |v, _, _| {
            assert!(v.tab_drag.pressed() && v.tab_drag.destination(second).is_none());
            v.tab_drag.drop_trace()
        }).unwrap();
        peer.update(cx, |v, _, _| {
            assert_eq!(v.tab_drag.destination(second), Some(1),
                "expected {to:?} from {trace} to {}", v.tab_drag.drop_trace());
            assert_eq!(v.sessions[1].tabs.len(), 2);
        })
        .unwrap();
        if cancel {
            shot!(dst, "above");
            // A completion can present a sheet under a stationary pointer.
            // The peer cannot claim a slot or change selection under it.
            peer.update(cx, |v, _, cx| {
                v.imports.save_error(false, v.prefs.language, "Fixture import error");
                cx.notify();
            }).unwrap();
            wait!(210);
            peer.update(cx, |v, _, cx| {
                assert!(v.imports.alert(false));
                assert_eq!(v.tab_drag.destination(second), None);
                assert_eq!(v.sessions[1].selected_tab, notes);
                // The source keeps keyboard focus and mouse capture. Close
                // only the fixture alert without activating this peer.
                let escape = KeyDownEvent {
                    keystroke: gpui::Keystroke::parse("escape").unwrap(),
                    is_held: false,
                };
                assert!(v.import_key(false, &escape, cx));
            }).unwrap();
            wait!(340);
            peer.update(cx, |v, _, _| {
                assert!(!v.imports.alert(false));
                assert_eq!(v.tab_drag.destination(second), Some(1));
            }).unwrap();
            // Keep the same grip while moving from the peer's strip to
            // its terminal, then back. No tab should move until release.
            let body = transfer(src, dst, 320., 250.);
            src.send(WM_MOUSEMOVE, body.0, body.1, true);
            wait!(210);
            view.update_in(cx, |v, _, _| {
                assert!(v.tab_drag.detached());
                assert_eq!(v.sessions[0].tabs[1].id, review);
            }).unwrap();
            peer.update(cx, |v, _, _| {
                assert!(v.tab_drag.destination(second).is_none());
                assert_eq!(v.sessions[1].selected_tab, notes);
            }).unwrap();
            src.send(WM_MOUSEMOVE, to.0, to.1, true);
            wait!(210);
            view.update_in(cx, |v, _, _| assert!(!v.tab_drag.detached())).unwrap();
            peer.update(cx, |v, _, _| {
                assert_eq!(v.tab_drag.destination(second), Some(1));
            }).unwrap();
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
                .unwrap();
            wait!(100);
        }
        src.send(WM_LBUTTONUP, to.0, to.1, false);
        wait!(430);
        if cancel {
            peer.update(cx, |v, _, _| {
                assert_eq!(v.tab_drag.destination(second), None);
                assert_eq!(v.sessions[1].selected_tab, notes);
                assert_eq!(v.sessions[1].tabs.len(), 2);
            })
            .unwrap();
            shot!(dst, "cancel");
        }
    }
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.active_session, first);
        assert_eq!(v.sessions[0].tabs.len(), 1);
        assert_eq!(v.focused_pane().unwrap().id, panes[0].id);
    })
    .unwrap();
    peer.update(cx, |v, w, _| {
        assert!(w.is_window_active());
        assert_eq!(v.sessions[1].tabs[1].id, review);
        assert_eq!(v.sessions[1].selected_tab, review);
        let focused = v.focused_pane().unwrap();
        assert!(
            Arc::ptr_eq(&focused, &mirror)
                && !Arc::ptr_eq(&focused, &panes[1])
                && focused.shares_terminal(&panes[1])
        );
    })
    .unwrap();
    gpui::AnyWindowHandle::from(peer)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("k").unwrap(), cx)
        })
        .unwrap();
    wait!(180);
    for (i, p) in panes.iter().enumerate() {
        p.expect_input(&mut wires[i], if i == 1 { &[b"k"] } else { &[] });
    }
    shot!(dst, "focused");
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.dark_mode = true;
        v.sessions[0].collapsed = true;
        cx.notify();
    })
    .unwrap();
    wait!(320);
    let origin = peer
        .update(cx, |v, _, _| {
            v.close_anchors.frame(review).unwrap().center()
        })
        .unwrap();
    let y = view
        .update_in(cx, |v, _, _| {
            f32::from(v.close_anchors.frame(first).unwrap().center().y)
        })
        .unwrap();
    let back = transfer(dst, src, 191., y);
    assert!(back.0 < 0.);
    drag!(dst, origin, back);
    view.update_in(cx, |v, _, _| {
        assert!(v.sessions[0].collapsed);
        assert_eq!(v.tab_drag.destination(first), Some(1));
    })
    .unwrap();
    shot!(src, "folded");
    wait!(675);
    view.update_in(cx, |v, _, _| {
        assert!(!v.sessions[0].collapsed);
        assert_eq!(v.tab_drag.destination(first), Some(0));
    })
    .unwrap();
    shot!(src, "expanded");
    dst.send(WM_LBUTTONUP, back.0, back.1, false);
    wait!(450);
    view.update_in(cx, |v, w, _| {
        assert!(w.is_window_active());
        assert_eq!(v.sessions[0].tabs[0].id, review);
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &panes[1]));
    })
    .unwrap();
    shot!(src, "returned");
    close_peer_window(peer, cx).await;
    // Closing the background mirror must leave the live PTY in the source
    // immediately usable, without a click to reclaim keyboard focus.
    view.update_in(cx, |v, w, _| {
        assert!(w.is_window_active() && v.terminal_focus.owns(&panes[1]));
    }).unwrap();
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("r").unwrap(), cx)).unwrap();
    for (i, pane) in panes.iter().enumerate() {
        pane.expect_input(&mut wires[i], if i == 1 { &[b"r"] } else { &[] });
    }
    // Split the second session into a completely independent window.
    // Its strip must accept a tab without joining the two mirror groups.
    view.update_in(cx, |v, w, cx| {
        v.prefs.tab_style = TabStyle::Above;
        v.open_find(panes[1].id, w);
        v.insert_committed_text("Re");
        v.sessions[1].selected_tab = notes;
        v.find_bars.entry(panes[2].id).or_default().set_query("Notes");
        v.find_bars.entry(panes[3].id).or_default().set_query("Logs");
        v.present_session(second, w, cx);
        assert_eq!(v.find_bars.len(), 1);
        v.insert_committed_text("view");
        assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "Review"));
    }).unwrap();
    wait!(500);
    let independent = cx.update(|_, cx| {
        cx.windows().into_iter()
            .filter(|h| h.window_id() != main.window_id())
            .find_map(|h| h.downcast::<FugueWorkspace>())
    }).unwrap().unwrap();
    let other = independent.update(cx, |v, w, _| {
        assert_eq!(v.sessions.len(), 1);
        assert_eq!(v.active_session, second);
        assert_eq!(v.find_bars.len(), 2);
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == panes[2].id && query == "Notes"));
        v.close_find(panes[2].id);
        v.close_find(panes[3].id);
        assert_eq!(std::rc::Rc::strong_count(&v.mirrors), 1);
        LightTarget::new(w)
    }).unwrap();
    place(other, work.left + half + 4, work.top + 28, width, height);
    unsafe { SetActiveWindow(src.hwnd as _); }
    wait!(400);
    let origin = view.update_in(cx, |v, _, cx| {
        assert_eq!(v.active_session, first);
        assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "Review"));
        cx.notify();
        v.close_anchors.frame(review).unwrap().center()
    }).unwrap();
    let to = independent.update(cx, |v, _, _| {
        let row = v.close_anchors.frame(notes).unwrap();
        transfer(src, other, f32::from(row.center().x) + 12., f32::from(row.center().y))
    }).unwrap();
    for cancel in [true, false] {
        drag!(src, origin, to);
        let trace = view.update_in(cx, |v, _, _| v.tab_drag.drop_trace()).unwrap();
        independent.update(cx, |v, _, _| {
            assert_eq!(v.tab_drag.destination(second), Some(1),
                "independent {to:?} from {trace} to {}", v.tab_drag.drop_trace());
            assert_eq!(v.sessions[0].tabs.len(), 2);
        }).unwrap();
        if cancel {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
                .unwrap();
            wait!(90);
        }
        src.send(WM_LBUTTONUP, to.0, to.1, false);
        wait!(430);
        independent.update(cx, |v, _, _| {
            assert_eq!(v.tab_drag.destination(second), None);
            assert_eq!(v.sessions[0].tabs.len(), if cancel { 2 } else { 3 });
        }).unwrap();
        if cancel {
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.sessions[0].selected_tab, review);
                assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "Review"));
            }).unwrap();
        }
    }
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.sessions.len(), 1);
        assert_eq!(v.sessions[0].tabs.len(), 1);
        assert_eq!(v.focused_pane().unwrap().id, panes[0].id);
        assert!(!v.find_bars.contains_key(&panes[1].id));
    }).unwrap();
    independent.update(cx, |v, w, cx| {
        assert!(w.is_window_active());
        assert_eq!(v.sessions[0].tabs[1].id, review);
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &panes[1]));
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == panes[1].id && query == "Review"));
        v.insert_committed_text("changed");
        assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "changed"));
        v.close_find(panes[1].id);
        cx.notify();
    }).unwrap();
    wait!(160);
    gpui::AnyWindowHandle::from(independent).update(cx, |_, w, cx| {
        w.dispatch_keystroke(gpui::Keystroke::parse("j").unwrap(), cx)
    }).unwrap();
    wait!(180);
    for (i, p) in panes.iter().enumerate() {
        p.expect_input(&mut wires[i], if i == 1 { &[b"j"] } else { &[] });
    }
    // Return the same live PTY through the command palette. The matching
    // session is in the other window even when both names are identical.
    independent.update(cx, |v, _, cx| {
        v.sessions[0].name = "Project".into();
        let rows = v.tab_destinations(&v.sessions[0], cx);
        assert_eq!(rows, vec![(host_palette::TabDestination::Elsewhere(main.window_id(), first), "Project")]);
        v.open_host_page(host_palette::Kind::Move(review));
        cx.notify();
    }).unwrap();
    wait!(230);
    independent.update(cx, |v, w, cx| {
        v.host_palette_key(&gpui::Keystroke::parse("enter").unwrap(), w, cx);
        assert_eq!(v.sessions[0].tabs.len(), 2);
        assert_eq!(v.sessions[0].tabs[0].id, notes);
        assert_eq!(v.sessions[0].selected_tab, v.sessions[0].tabs[1].id);
    }).unwrap();
    wait!(300);
    let stale = view.update_in(cx, |v, w, cx| {
        assert!(w.is_window_active());
        assert_eq!(v.sessions[0].selected_tab, review);
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &panes[1]));
        let target = v.tab_destinations(&v.sessions[0], cx)[0].0;
        let anchor = v.close_anchors.frame(review).unwrap().center();
        v.open_tab_menu(first, review, anchor, w, cx);
        for key in ["end", "up", "right"] {
            v.tab_menu_key(&gpui::Keystroke::parse(key).unwrap(), w, cx);
        }
        assert!(matches!(&v.overlay, ActiveOverlay::TabMenu(m) if m.showing_destinations()));
        target
    }).unwrap();
    wait!(180);
    view.update_in(cx, |v, w, cx| {
        assert!(v.terminal_focus.owns(&panes[1]));
        v.tab_menu_key(&gpui::Keystroke::parse("enter").unwrap(), w, cx);
        assert!(!v.terminal_focus.owns(&panes[1]));
        assert_eq!(v.sessions[0].tabs.len(), 1);
    }).unwrap();
    wait!(270);
    independent.update(cx, |v, w, _| {
        assert!(!w.is_window_active(), "menu moves leave the source in front");
        assert_eq!(v.sessions[0].selected_tab, review);
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &panes[1]));
    }).unwrap();
    close_peer_window(independent, cx).await;
    view.update_in(cx, |v, w, cx| {
        assert!(w.is_window_active() && v.terminal_focus.owns(&panes[0]));
        assert!(v.tab_destinations(&v.sessions[0], cx).is_empty());
        let tab = v.sessions[0].selected_tab;
        v.move_to(tab, Some(stale), cx);
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &panes[0]));
        assert_eq!(v.sessions[0].selected_tab, tab);
        assert!(v.status_toast.take().is_some());
    }).unwrap();
    place(
        src,
        old_rect.left,
        old_rect.top,
        old_rect.right - old_rect.left,
        old_rect.bottom - old_rect.top,
    );
    view.update_in(cx, |v, w, cx| {
        v.sessions = old;
        v.active_session = active;
        v.prefs = prefs;
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    wait!(250);
    eprintln!("Peer tabs: insert, escape, return, stationary disclosure, retained mirror and exclusive PTY input passed");
}
