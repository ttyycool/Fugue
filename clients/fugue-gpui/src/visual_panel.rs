//! Horizontal activity with split panes, child processes and keyboard navigation.
use super::*;
use windows_sys::Win32::UI::WindowsAndMessaging::{WM_MBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP};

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
            wait!(150);
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    wait!(430);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(t.hwnd as _);
    }
    t.send(WM_MOUSEMOVE, 560., 380., false);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(185);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("activity-panel-", $name)) })
                .await;
        }};
    }
    let mut wires = Vec::new();
    let mut panes = Vec::new();
    let (old, prefs, active) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            let active = v.active_session;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.blink_ms = 0;
            v.prefs.motion = Motion::Off;
            v.prefs.follow_system = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            v.prefs.shortcuts = Default::default();
            v.prefs.notifications = Default::default();
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_millis() as i64;
            let mut s = v.active_session().unwrap().clone();
            s.id = Uuid::new_v4();
            s.name = "Desktop".into();
            s.client = None;
            s.server_session_id = None;
            s.tabs.clear();
            s.panes.clear();
            s.collapsed = false;
            for (i, (name, phase, sec)) in [
                ("PowerShell", Phase::Idle, 5),
                ("Bundle", Phase::Done, 180125),
                ("Review changes", Phase::Blocked, 210),
                ("Tests", Phase::Error, 7360),
                ("Build", Phase::Working, 130),
                ("Release", Phase::Done, 4),
            ]
            .into_iter()
            .enumerate()
            {
                let (p, wire) = TerminalPane::fixture_focus();
                wires.push(wire);
                *p.program_name.lock().unwrap() = if i == 2 {
                    "codex".into()
                } else {
                    "pwsh.exe".into()
                };
                p.fixture_output(format!("PS C:\\Workspace> {name}").as_bytes());
                let mut a = BlockActivity::idle(0);
                a.phase = phase;
                a.since_ms = now - sec * 1000;
                a.seen = true;
                if i == 4 {
                    a.todos = Some(preview_roundtrip::tasks(3, 7));
                }
                if i == 2 {
                    *p.reports.lock().unwrap() = Some(std::collections::BTreeMap::from([(
                        String::new(),
                        fugue_protocol::ProgramStatusRecord {
                            id: String::new(),
                            state: 3,
                            kind: 0,
                            progress: 0,
                            app: "codex".into(),
                            message: String::new(),
                            title: name.into(),
                            updated_at_ms: now - 210000,
                            seen: true,
                        },
                    )]));
                }
                *p.activity.lock().unwrap() = Some(a);
                if i != 2 {
                    let mut tab = crate::model::TabModel::single(p.id);
                    tab.label = Some(name.into());
                    s.tabs.push(tab);
                }
                s.panes.insert(p.id, p.clone());
                panes.push(p);
            }
            s.tabs[1].layout =
                s.tabs[1]
                    .layout
                    .split_leaf(panes[1].id, SplitAxis::Columns, panes[2].id);
            s.selected_tab = s.tabs[0].id;
            let (background, wire) = TerminalPane::fixture_focus();
            wires.push(wire);
            let mut remote = BlockActivity::idle(0);
            remote.phase = Phase::Blocked;
            *background.activity.lock().unwrap() = Some(remote);
            let other = SessionModel::local_with_pane("Other".into(), background).unwrap();
            v.active_session = s.id;
            let old = std::mem::replace(&mut v.sessions, vec![s, other]);
            v.focus_handle.focus(w);
            cx.notify();
            (old, prefs, active)
        })
        .unwrap();
    macro_rules! count {
        () => {
            inspect!(|v: &mut FugueWorkspace| v.activity_panel.anchors.len())
        };
    }
    macro_rules! selected {
        () => {
            inspect!(|v: &mut FugueWorkspace| v.activity_panel.selected.clone())
        };
    }
    let owners = inspect!(|v: &mut FugueWorkspace| {
        let session = v.active_session().unwrap();
        panes.iter().map(|p| session.tabs.iter()
            .find(|tab| tab.pane_ids().contains(&p.id)).unwrap().id).collect::<Vec<_>>()
    });
    macro_rules! row {
        ($i:expr) => {
            activity_panel::Id::Process(owners[$i], panes[$i].id, String::new())
        };
    }
    macro_rules! pos {
        ($i:expr) => {
            inspect!(|v: &mut FugueWorkspace| {
                let key = v.activity_panel.anchors[&row!($i)];
                v.tab_preview.rows.frame(key).unwrap().center()
            })
        };
    }
    macro_rules! edit {
        ($text:literal) => {{
            key!("ctrl-a");
            view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                .unwrap();
            wait!(120);
        }};
    }
    wait!(260);
    // The filter borrows the keyboard, not the current pane's Find line.
    key!("ctrl-f");
    edit!("retained");
    key!("ctrl-.");
    assert!(inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    edit!("Review");
    key!("ctrl-j");
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.panel_open());
        assert_eq!(v.activity_panel.query, "Review");
        assert!(!v.terminal_focus.active());
    });
    panes[0].expect_input(&mut wires[0], &[]);
    let end = inspect!(|v: &mut FugueWorkspace| {
        v.palette_query.platform_bounds(&v.activity_panel.query, 6..6).unwrap().center()
    });
    let x = f32::from(end.x) + 6.;
    let y = f32::from(end.y);
    t.send(WM_MOUSEMOVE, x, y, false);
    t.send(WM_LBUTTONDOWN, x, y, true);
    t.send(WM_MOUSEMOVE, x - 10., y, true);
    t.send(WM_LBUTTONUP, 40., y, false);
    wait!(100);
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.panel_open() && !v.palette_query.dragging());
        assert_eq!(v.palette_query.selected(&v.activity_panel.query), 0..6);
    });
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Snappy;
        cx.notify();
    }).unwrap();
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        v.activity_panel.elapsed = Some(0.025);
        cx.notify();
    }).unwrap();
    wait!(85);
    inspect!(|v: &mut FugueWorkspace| {
        assert!(!v.panel_open());
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == panes[0].id && query == "retained"));
        assert_eq!(v.palette_query.selected("retained"), 0..8);
        assert!(v.palette_query.can_undo());
    });
    key!("z");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find { query, .. } if query == "z")));
    panes[0].expect_input(&mut wires[0], &[]);
    key!("escape");
    view.update_in(cx, |v, _, cx| {
        v.activity_panel.elapsed = None;
        v.prefs.motion = Motion::Off;
        cx.notify();
    }).unwrap();
    wait!(120);
    key!("ctrl-.");
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Snappy;
        v.activity_panel.elapsed = Some(0.025);
        cx.notify();
    })
    .unwrap();
    shot!("opening");
    view.update_in(cx, |v, _, cx| {
        v.activity_panel.elapsed = Some(0.15);
        cx.notify();
    })
    .unwrap();
    wait!(100);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        assert!(!v.panel_open());
        v.activity_panel.elapsed = Some(0.025);
        cx.notify();
    })
    .unwrap();
    shot!("closing");
    key!("j");
    panes[0].expect_input(&mut wires[0], &[b"j"]);
    // Reopen during the fade. The first frame starts at the outgoing opacity.
    view.update_in(cx, |v, w, cx| {
        v.toggle_activity_panel(w);
        v.activity_panel.elapsed = Some(0.);
        cx.notify();
    })
    .unwrap();
    shot!("reopened");
    key!("escape");
    wait!(180);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    shot!("departed");
    eprintln!("Esc returned terminal input during fade, reopened continuously and released the outgoing panel");
    key!("ctrl-.");
    view.update_in(cx, |v, _, cx| {
        v.activity_panel.elapsed = None;
        v.prefs.motion = Motion::Off;
        cx.notify();
    })
    .unwrap();
    shot!("grouped");
    assert!(!inspect!(|v: &mut FugueWorkspace| v
        .activity_panel
        .filter_focused));
    assert_eq!(count!(), 5);
    assert_eq!(selected!(), Some(row!(2)));
    key!("up");
    assert_eq!(selected!(), Some(row!(2)));
    key!("down");
    key!("down");
    assert_eq!(selected!(), Some(row!(4)));
    shot!("progress");
    // Preserve selection by id while the chosen job moves ahead of the failed group.
    view.update_in(cx, |_, _, cx| {
        panes[4].activity.lock().unwrap().as_mut().unwrap().phase = Phase::Blocked;
        cx.notify();
    })
    .unwrap();
    shot!("changed");
    assert_eq!(selected!(), Some(row!(4)));
    assert!(pos!(4).y < pos!(3).y);
    view.update_in(cx, |_, _, cx| {
        panes[4].activity.lock().unwrap().as_mut().unwrap().phase = Phase::Working;
        cx.notify();
    })
    .unwrap();
    wait!(185);
    // The process and pane survive a tab replacement. The old ID must
    // not accept Enter between the model change and the next redraw.
    let old_anchor = inspect!(|v: &mut FugueWorkspace| v.activity_panel.anchors[&row!(4)]);
    let replacement = Uuid::new_v4();
    view.update_in(cx, |v, w, cx| {
        v.sessions[0].tabs[3].id = replacement;
        assert!(v.panel_key(&gpui::Keystroke::parse("enter").unwrap(), w, cx));
        assert!(v.panel_open() && v.focused_pane().unwrap().id == panes[0].id);
        cx.notify();
    }).unwrap();
    shot!("retabbed");
    assert_eq!(selected!(), Some(row!(2)));
    view.update_in(cx, |v, _, cx| {
        let new_row = activity_panel::Id::Process(replacement, panes[4].id, String::new());
        assert!(!v.activity_panel.anchors.contains_key(&row!(4)));
        assert_ne!(v.activity_panel.anchors[&new_row], old_anchor);
        v.sessions[0].tabs[3].id = owners[4];
        cx.notify();
    }).unwrap();
    wait!(185);
    let point = pos!(2);
    let y = f32::from(point.y);
    let x = f32::from(point.x);
    t.send(WM_MOUSEMOVE, x, y, false);
    shot!("hover");
    assert_eq!(selected!(), Some(row!(2)));
    // The arrow key wins until actual pointer motion, even in the same row.
    key!("down");
    assert_eq!(selected!(), Some(row!(3)));
    shot!("keyboard-held");
    t.send(WM_MOUSEMOVE, x + 1., y, false);
    wait!(150);
    assert_eq!(selected!(), Some(row!(2)));
    // No pointer events while Build replaces Review at the same position.
    let swap = |cx: &mut gpui::AsyncWindowContext, swapped| {
        view.update_in(cx, |_, _, cx| {
            let (a, b) = if swapped {
                (Phase::Working, Phase::Blocked)
            } else {
                (Phase::Blocked, Phase::Working)
            };
            panes[2].activity.lock().unwrap().as_mut().unwrap().phase = a;
            panes[4].activity.lock().unwrap().as_mut().unwrap().phase = b;
            cx.notify();
        })
        .unwrap();
    };
    swap(cx, true);
    wait!(875);
    assert_eq!(selected!(), Some(row!(4)));
    inspect!(|v: &mut FugueWorkspace| {
        assert_eq!(v.activity_panel.hover, Some(row!(4)));
        assert_eq!(
            v.tab_preview.visible(),
            Some(v.active_session().unwrap().tabs[3].id)
        );
        assert_eq!(v.focused_pane().unwrap().id, panes[0].id);
    });
    shot!("pointer-reordered");
    swap(cx, false);
    wait!(200);
    assert_eq!(selected!(), Some(row!(2)));
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.tab_preview.visible()),
        Some(inspect!(|v: &mut FugueWorkspace| v
            .active_session()
            .unwrap()
            .tabs[1]
            .id))
    );
    shot!("pointer-return");
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        t.send(WM_LBUTTONDOWN, x, y, true);
        wait!(80);
        assert!(inspect!(|v: &mut FugueWorkspace| v.chrome_press.is_some()));
        assert_ne!(unsafe { PostMessageW(t.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        t.send(WM_LBUTTONUP, x, y, false);
        wait!(120);
        inspect!(|v: &mut FugueWorkspace| {
            assert!(v.chrome_press.is_none() && v.panel_open());
            assert_eq!(v.focused_pane().unwrap().id, panes[0].id);
        });
    }
    t.send(WM_LBUTTONDOWN, x, y, true);
    wait!(80);
    t.send(WM_MBUTTONUP, x, y, true);
    t.send(WM_RBUTTONUP, x, y, true);
    wait!(125);
    assert!(inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    t.send(WM_LBUTTONUP, x, f32::from(pos!(3).y), false);
    wait!(125);
    assert!(inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.focused_pane().unwrap().id),
        panes[0].id
    );
    eprintln!("Live reports retargeted the stationary pointer and preview without stealing keyboard selection or accepting mixed releases");
    // Cross-row release changed the pointer position. Return to Review
    // before testing WM_MOUSELEAVE separately.
    t.send(WM_MOUSEMOVE, x, y, false);
    wait!(160);
    assert_eq!(selected!(), Some(row!(2)));
    tile_roundtrip::leave_window(t);
    wait!(800);
    inspect!(|v: &mut FugueWorkspace| {
        assert_eq!(v.tab_preview.visible(), None);
        assert!(v.activity_panel.hover.is_none());
    });
    assert_eq!(selected!(), Some(row!(2)));
    shot!("left-window");
    t.send(WM_MOUSEMOVE, x, y, false);
    wait!(860);
    shot!("preview");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .tab_preview
        .visible()
        .is_some()));
    t.send(WM_MOUSEMOVE, x + 128., y, false);
    wait!(920);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.tips.visible()),
        Some(AppCommand::ClosePane)
    );
    shot!("close-tip");
    capture_tip_popup(view, cx, "activity-panel-close-tip").await;
    t.click(x + 128., y);
    shot!("close");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.close_prompt.as_ref().map(|r| r.scope)),
        Some(CloseScope::Pane(panes[2].id))
    );
    key!("escape");
    t.send(WM_MOUSEMOVE, 625., 433., false);
    key!("b");
    key!("u");
    shot!("match");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.activity_panel.query.clone()),
        "bu"
    );
    assert_eq!(count!(), 2);
    assert!(inspect!(|v: &mut FugueWorkspace| v.activity_filter_active()));
    key!("ctrl-a");
    shot!("selection");
    view.update_in(cx, |v, w, cx| {
        let old = v.fixture_copy.replace("unknown".into());
        v.paste_clipboard(w, cx);
        v.fixture_copy = old;
        assert_eq!(v.activity_panel.query, "unknown");
        assert!(v.paste_prompt.is_none());
    }).unwrap();
    panes[0].expect_input(&mut wires[0], &[]);
    shot!("none");
    assert_eq!(count!(), 0);
    // A filter commit and Return may reach the window together, while
    // the previous frame still has no selection.
    key!("ctrl-a");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "review", w, cx);
        assert!(v.activity_panel.selected.is_none());
        assert!(v.panel_key(&gpui::Keystroke::parse("enter").unwrap(), w, cx));
        assert!(!v.panel_open() && v.focused_pane().unwrap().id == panes[2].id);
        cx.notify();
    }).unwrap();
    eprintln!("Replaced tab rejected a stale process and same-frame filter submission selected Review");
    shot!("chosen");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.activity_shown()));
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.focused_pane().unwrap().id),
        panes[2].id
    );
    key!("k");
    panes[2].expect_input(&mut wires[2], &[b"k"]);
    panes[0].expect_input(&mut wires[0], &[]);
    key!("ctrl-.");
    assert_eq!(count!(), 5);
    let filter_y = f32::from(pos!(5).y) + 43.;
    assert!(!inspect!(
        |v: &mut FugueWorkspace| v.activity_filter_active()
    ));
    t.click(x, filter_y);
    wait!(150);
    assert!(inspect!(|v: &mut FugueWorkspace| v.activity_filter_active()));
    t.send(WM_RBUTTONDOWN, x, filter_y, true);
    t.send(WM_RBUTTONUP, x, filter_y, false);
    shot!("options");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .activity_panel
        .menu
        .is_some()));
    assert!(!inspect!(
        |v: &mut FugueWorkspace| v.activity_filter_active()
    ));
    // A middle release cannot commit the first option while left is held.
    t.send(WM_LBUTTONDOWN, x, filter_y + 17., true);
    wait!(90);
    t.send(WM_MBUTTONUP, x, filter_y + 17., true);
    wait!(130);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .activity_panel
        .menu
        .is_some()));
    t.send(WM_LBUTTONUP, x, filter_y + 43., false);
    wait!(120);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .prefs
        .notifications
        .include_idle_processes
        && v.activity_panel.menu.is_some()));
    t.send(WM_MOUSEMOVE, x + 1., filter_y + 17., false);
    wait!(140);
    key!("down");
    key!("enter");
    shot!("rolled");
    assert_eq!(count!(), 4);
    assert!(!inspect!(|v: &mut FugueWorkspace| v
        .prefs
        .notifications
        .show_processes_in_activity));
    // The grouped row keeps the same tab ID and geometry when its most
    // urgent pane changes. Neither a close nor a select may cross owners.
    for dx in [128., 0.] {
        t.send(WM_MOUSEMOVE, x + dx, y, false);
        wait!(170);
        assert!(inspect!(|v: &mut FugueWorkspace| v
            .activity_panel
            .hover
            .is_some()));
        t.send(WM_LBUTTONDOWN, x + dx, y, true);
        wait!(120);
        view.update_in(cx, |_, _, cx| {
            panes[1].activity.lock().unwrap().as_mut().unwrap().phase = Phase::Blocked;
            panes[2].activity.lock().unwrap().as_mut().unwrap().phase = Phase::Done;
            cx.notify();
        })
        .unwrap();
        wait!(180);
        t.send(WM_LBUTTONUP, x + dx, y, false);
        wait!(175);
        inspect!(|v: &mut FugueWorkspace| {
            assert!(v.close_prompt.is_none());
            assert!(v.panel_open());
            assert_eq!(v.focused_pane().unwrap().id, panes[2].id);
            assert_eq!(v.active_session().unwrap().panes.len(), 6);
        });
        if dx > 0. {
            shot!("close-replaced");
        } else {
            shot!("row-replaced");
        }
        view.update_in(cx, |_, _, cx| {
            panes[1].activity.lock().unwrap().as_mut().unwrap().phase = Phase::Done;
            panes[2].activity.lock().unwrap().as_mut().unwrap().phase = Phase::Blocked;
            cx.notify();
        })
        .unwrap();
        wait!(180);
    }
    t.click(x, y);
    wait!(220);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.focused_pane().unwrap().id),
        panes[2].id
    );
    eprintln!("Grouped row ignored replaced pane for both close and select, then accepted the next normal click");
    t.send(WM_MOUSEMOVE, 570., 350., false);
    key!("ctrl-.");
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications.show_processes_in_activity = true;
        let mut reports = std::collections::BTreeMap::new();
        for i in 0..8 {
            let id = if i == 0 {
                String::new()
            } else {
                format!("job-{i}")
            };
            reports.insert(
                id.clone(),
                fugue_protocol::ProgramStatusRecord {
                    id,
                    state: if i == 0 { 0 } else { 1 },
                    kind: 0,
                    progress: 0,
                    app: "task".into(),
                    message: String::new(),
                    title: if i == 0 {
                        "等待资源".into()
                    } else {
                        format!("Worker {i}")
                    },
                    updated_at_ms: sidebar_activity::now_ms(),
                    seen: true,
                },
            );
        }
        *panes[0].reports.lock().unwrap() = Some(reports);
        cx.notify();
    })
    .unwrap();
    shot!("many");
    assert_eq!(count!(), 13);
    for _ in 0..15 {
        key!("down");
    }
    shot!("last");
    assert_eq!(selected!(), Some(row!(5)));
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .activity_panel
        .scroll
        .offset()
        .y
        < px(-120.)));
    // The selected process moves from the last group to the first and back.
    for phase in [Phase::Blocked, Phase::Done] {
        view.update_in(cx, |_, _, cx| {
            panes[5].activity.lock().unwrap().as_mut().unwrap().phase = phase;
            cx.notify();
        })
        .unwrap();
        wait!(180);
        if phase == Phase::Blocked {
            shot!("reordered");
        }
        assert_eq!(selected!(), Some(row!(5)));
        assert!((px(77.)..=px(395.)).contains(&pos!(5).y));
    }
    // Retain the bottom selection when the popover has less than 360 pt for rows.
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetWindowRect, SetWindowPos, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOZORDER,
    };
    let mut original = RECT {
        left: 0,
        top: 0,
        right: 0,
        bottom: 0,
    };
    unsafe {
        assert_ne!(GetWindowRect(t.hwnd as _, &mut original), 0);
    }
    let size = |width, height| unsafe {
        assert_ne!(
            SetWindowPos(
                t.hwnd as _,
                std::ptr::null_mut(),
                0,
                0,
                width,
                height,
                SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOZORDER
            ),
            0
        );
    };
    size(
        (780. * t.scale).round() as i32,
        (360. * t.scale).round() as i32,
    );
    wait!(350);
    shot!("short");
    let viewport = cx.update(|w, _| w.viewport_size()).unwrap();
    assert!(viewport.height < px(455.));
    let bottom = pos!(5).y;
    assert!(bottom + px(68.) < viewport.height && bottom > viewport.height - px(100.));
    t.click(
        f32::from(viewport.width) - 190.,
        f32::from(viewport.height) - 30.,
    );
    wait!(130);
    assert!(inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    size(
        original.right - original.left,
        original.bottom - original.top,
    );
    wait!(360);
    view.update_in(cx, |v, w, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        v.replace_and_mark_text_in_range(None, "deng", Some(4..4), w, cx);
    })
    .unwrap();
    shot!("marked");
    assert!(inspect!(|v: &mut FugueWorkspace| v.activity_filter_active()));
    assert_eq!(count!(), 13);
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "等待", w, cx))
        .unwrap();
    shot!("filtered-zh");
    assert_eq!(count!(), 1);
    t.send(WM_RBUTTONDOWN, x, y + 43., true);
    t.send(WM_RBUTTONUP, x, y + 43., false);
    shot!("options-zh");
    key!("enter");
    assert!(!inspect!(|v: &mut FugueWorkspace| v
        .prefs
        .notifications
        .include_idle_processes));
    assert_eq!(count!(), 0);
    key!("escape");
    key!("ctrl-.");
    view.update_in(cx, |_, _, cx| {
        for p in &panes {
            *p.activity.lock().unwrap() = None;
            *p.reports.lock().unwrap() = None;
        }
        cx.notify();
    })
    .unwrap();
    shot!("empty-zh");
    assert_eq!(count!(), 0);
    t.click(585., 412.);
    wait!(220);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.activity_shown()));
    // Only the unfocused half of the split is reporting. Changing its
    // pane label must not rename the process or redirect Enter.
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        v.prefs.notifications.show_processes_in_activity = false;
        let s = v.active_session_mut().unwrap();
        assert!(s.focus_in_tab(owners[2], panes[2].id));
        s.tabs[1].label = None;
        *panes[1].reports.lock().unwrap() = Some([(
            String::new(),
            fugue_protocol::ProgramStatusRecord {
                id: String::new(),
                state: 3,
                kind: 0,
                progress: 0,
                app: String::new(),
                message: String::new(),
                title: String::new(),
                updated_at_ms: sidebar_activity::now_ms(),
                seen: true,
            },
        )].into());
        cx.notify();
    }).unwrap();
    key!("ctrl-.");
    shot!("reporting-split");
    assert_eq!(count!(), 1);
    assert_eq!(selected!(), Some(activity_panel::Id::Tab(owners[1])));
    view.update_in(cx, |_, _, cx| {
        *panes[1].label.lock().unwrap() = Some("Workspace pane header only".into());
        cx.notify();
    }).unwrap();
    shot!("renamed-split");
    // The row advertises the registered command, but its hover card
    // continues to describe the two actual processes.
    t.send(WM_MOUSEMOVE, 1100., 104., false);
    wait!(850);
    shot!("process-card");
    assert!(inspect!(|v: &mut FugueWorkspace| v.tab_preview.visible().is_some()));
    let mut run = fugue_protocol::AgentCommandRun {
        id: "cmd_studio".into(),
        name: "Studio".into(),
        agent: Some("codex".into()),
        state: "starting".into(),
        ..Default::default()
    };
    for name in ["Studio", "Build", ""] {
        run.name = name.into();
        panes[1].sample_run((!name.is_empty()).then_some(&run));
        view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
        match name {
            "Studio" => shot!("command-studio"),
            "Build" => shot!("command-build"),
            _ => shot!("command-cleared"),
        }
        assert_eq!(selected!(), Some(activity_panel::Id::Tab(owners[1])));
        assert!(inspect!(|v: &mut FugueWorkspace| v.tab_preview.visible().is_some()));
    }
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.focused_pane().unwrap().id), panes[2].id);
    key!("enter");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.focused_pane().unwrap().id), panes[1].id);
    key!("g");
    panes[1].expect_input(&mut wires[1], &[b"g"]);
    panes[2].expect_input(&mut wires[2], &[]);
    view.update_in(cx, |v, w, cx| {
        v.sessions = old;
        v.active_session = active;
        v.prefs = prefs;
        v.prefs.save();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!("Horizontal activity grouping, process records, scrolling, preview, close scope, filtering, IME and pane focus passed");
}
