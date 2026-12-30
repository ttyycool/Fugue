//! Exercise preview dwell, row-to-row movement and pane selection on a real HWND.
use super::*;
use fugue_protocol::{BlockedDetail, BlockedKind, TodoItem, TodoList, TodoSource, TodoStatus};
pub(super) fn tasks(done: u32, total: u32) -> TodoList {
    let samples = [
        "Read the issue",
        "Reproduce the failure",
        "Inspect the Windows client",
        "Compare window geometry",
        "Check menu state",
        "Add the missing shortcut",
        "Run targeted tests",
        "Verify both appearances",
        "Review the patch",
        "Prepare release notes",
        "Check keyboard navigation",
        "Build Windows",
        "Verify icons",
        "Finish",
    ];
    TodoList {
        done,
        total,
        items: (0..total)
            .map(|i| TodoItem {
                id: None,
                text: samples[i as usize % samples.len()].to_owned(),
                active_text: Some("Running targeted tests".into()),
                status: if i < done {
                    TodoStatus::Completed
                } else if i == done {
                    TodoStatus::InProgress
                } else {
                    TodoStatus::Pending
                },
                since_ms: 0,
            })
            .collect(),
        current: None,
        explanation: None,
        updated_ms: 0,
        source: TodoSource::CodexPlan,
        turn: 3,
        rev: 1,
    }
}
// Expose desktop space below the isolated test workspace even on a
// short monitor. Do not change the desktop resolution or the real pointer.
struct DesktopSpace {
    hwnd: isize,
    original: Option<(i32, i32)>,
}

impl DesktopSpace {
    fn below(t: LightTarget) -> Self {
        use windows_sys::Win32::{
            Foundation::RECT,
            Graphics::Gdi::{GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST},
            UI::WindowsAndMessaging::*,
        };
        let mut space = Self { hwnd: t.hwnd, original: None };
        unsafe {
            let mut work: MONITORINFO = std::mem::zeroed();
            work.cbSize = std::mem::size_of_val(&work) as u32;
            let mut rect: RECT = std::mem::zeroed();
            let hwnd = t.hwnd as _;
            assert_ne!(GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut work), 0);
            assert_ne!(GetWindowRect(hwnd, &mut rect), 0);
            let shift = rect.bottom + (130. * t.scale).ceil() as i32 - work.rcWork.bottom;
            if shift > 0 {
                space.original = Some((rect.left, rect.top));
                assert_ne!(SetWindowPos(hwnd, std::ptr::null_mut(), rect.left, rect.top - shift, 0, 0,
                    SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE), 0);
            }
        }
        space
    }
}
impl Drop for DesktopSpace {
    fn drop(&mut self) {
        use windows_sys::Win32::UI::WindowsAndMessaging::*;
        if let Some((x, y)) = self.original {
            unsafe {
                SetWindowPos(self.hwnd as _, std::ptr::null_mut(), x, y, 0, 0,
                    SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
            }
        }
    }
}

// Open the real Move Tab to menu with enough local destinations to exceed
// the viewport. No command is committed and the fixtures share one PTY.
pub(super) async fn long_menu(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let hwnd = view.update_in(cx, |v, w, cx| {
        v.prefs.language = Language::English;
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.dark_mode = false;
        let mut source = v.active_session().unwrap().clone();
        source.client = None;
        source.remote_host_id = None;
        source.server_session_id = None;
        let tab = crate::model::TabModel::single(source.focused_pane().unwrap().id);
        source.selected_tab = tab.id;
        source.tabs = vec![tab];
        v.sessions = vec![source.clone()];
        for i in 1..=48 {
            let mut session = source.clone();
            session.id = uuid::Uuid::new_v4();
            session.name = format!("Workspace {i:02}");
            v.sessions.push(session);
        }
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
        own_handle(w)
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(400)).await;
    view.update_in(cx, |v, w, cx| {
        let tab = v.active_session().unwrap().selected_tab;
        v.open_tab_menu(v.active_session, tab, gpui::point(px(180.), px(60.)), w, cx);
    }).unwrap();
    for (keys, name) in [
        ("end up right end", "menu-scroll-bottom"),
        ("left right", "menu-scroll-reopened"),
        ("up", "menu-scroll-wrapped"),
        ("home down", "menu-scroll-second"),
    ] {
        // No intervening paint between opening a branch and pressing End.
        for key in keys.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
        }
        cx.background_executor().timer(Duration::from_millis(270)).await;
        view.update_in(cx, |v, _, _| {
            assert!(matches!(&v.overlay, ActiveOverlay::TabMenu(m) if m.showing_destinations()));
        }).unwrap();
        cx.background_executor().spawn(async move { capture(hwnd, name) }).await;
    }
    let epoch = view.update_in(cx, |v, _, _| v.focused_pane().unwrap().input_epoch()).unwrap();
    let keys = |cx: &mut gpui::AsyncWindowContext, sequence: &str| {
        for k in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx)).unwrap();
        }
    };
    keys(cx, "w w");
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::TabMenu(m) = &v.overlay else { panic!("destination menu closed") };
        assert_eq!(m.selected_title(), Some("Workspace 04"));
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(180)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "menu-scroll-cycle") }).await;
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Workspace 42", w, cx);
        let ActiveOverlay::TabMenu(m) = &v.overlay else { panic!("destination menu closed") };
        assert_eq!(m.selected_title(), Some("Workspace 42"));
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(180)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "menu-scroll-typed") }).await;
    keys(cx, "left m o");
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::TabMenu(m) = &v.overlay else { panic!("tab menu closed") };
        // Both move-left and move-right are disabled on a single tab.
        assert_eq!(m.selected_title(), Some("Move Tab to"));
    }).unwrap();
    keys(cx, "escape");
    view.update_in(cx, |v, w, cx| {
        let pane = v.focused_pane().unwrap().id;
        v.open_pane_menu(pane, gpui::point(px(120.), px(70.)), w, cx);
    }).unwrap();
    keys(cx, "r e s");
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::PaneMenu(m) = &v.overlay else { panic!("header menu closed") };
        assert_eq!(m.selected_title(), Some("Reset Terminal"));
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(180)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "menu-type-header") }).await;
    keys(cx, "escape");
    view.update_in(cx, |v, w, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        let pane = v.focused_pane().unwrap();
        v.open_terminal_menu(&pane, gpui::point(px(120.), px(70.)), w, cx);
        v.replace_text_in_range(None, "重置", w, cx);
        let ActiveOverlay::PaneMenu(m) = &v.overlay else { panic!("terminal menu closed") };
        assert_eq!(m.selected_title(), Some("重置终端"));
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(180)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "menu-type-terminal") }).await;
    keys(cx, "escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.remember_menu_find();
        v.overlay = ActiveOverlay::AppMenu(AppMenuCategory::File, None);
        cx.notify();
    }).unwrap();
    keys(cx, "n n n");
    view.update_in(cx, |v, w, _| {
        let ActiveOverlay::AppMenu(cat, Some(i)) = v.overlay else { panic!("no File menu selection") };
        assert_eq!(v.menu_items(cat, w)[i].command, Some(AppCommand::NewTab));
        assert_eq!(v.focused_pane().unwrap().input_epoch(), epoch);
        assert_eq!(v.active_session().unwrap().tabs.len(), 1);
    }).unwrap();
    keys(cx, "escape");

    // Hold only the transition being inspected. Layout and keyboard input
    // still go through the real window, including clipping the final row.
    macro_rules! shot {
        ($name:literal) => {{
            cx.background_executor().timer(Duration::from_millis(220)).await;
            cx.background_executor().spawn(async move { capture(hwnd, $name) }).await;
        }};
    }
    let half = Some(Duration::from_millis(50));
    view.update_in(cx, |v, w, cx| {
        v.prefs.motion = Motion::Natural;
        let tab = v.active_session().unwrap().selected_tab;
        v.open_tab_menu(v.active_session, tab, gpui::point(px(180.), px(60.)), w, cx);
        v.menu_motion.sample = half;
    }).unwrap();
    keys(cx, "end up");
    shot!("menu-motion-opening");
    view.update_in(cx, |v, _, cx| {
        v.menu_motion.sample = None;
        cx.notify();
    }).unwrap();
    shot!("menu-motion-open");
    view.update_in(cx, |v, _, _| v.menu_motion.sample = half).unwrap();
    keys(cx, "right end");
    shot!("menu-motion-child");
    view.update_in(cx, |v, _, cx| {
        v.menu_motion.sample = None;
        cx.notify();
    }).unwrap();
    shot!("menu-motion-full");
    view.update_in(cx, |v, _, cx| {
        v.dismiss_app_menu(true);
        v.menu_motion.sample = half;
        cx.notify();
    }).unwrap();
    shot!("menu-motion-closing");
    view.update_in(cx, |v, w, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!(v.terminal_is_target(w));
        let pane = v.focused_pane().unwrap().id;
        v.open_pane_menu(pane, gpui::point(px(120.), px(70.)), w, cx);
        v.menu_motion.sample = half;
    }).unwrap();
    keys(cx, "r e s");
    shot!("menu-motion-pane");
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Off;
        cx.notify();
    }).unwrap();
    shot!("menu-motion-off");
    keys(cx, "escape");
    shot!("menu-motion-gone");
    view.update_in(cx, |v, w, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!(v.terminal_is_target(w));
        assert_eq!(v.focused_pane().unwrap().input_epoch(), epoch);
    }).unwrap();

    // Send client-coordinate moves only to the fixture HWND. The actual
    // pointer can remain on the user's desktop without interrupting travel.
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    macro_rules! over {
        ($x:expr, $y:expr, $wait:expr) => {{
            target.send(WM_MOUSEMOVE, $x, $y, false);
            cx.background_executor().timer(Duration::from_millis($wait)).await;
        }};
    }
    for right in [true, false] {
        let (anchor, parent, crossing, child) = if right {
            (180., 280., 425., 590.)
        } else {
            (1130., 1190., 1034., 879.)
        };
        view.update_in(cx, |v, w, cx| {
            let tab = v.active_session().unwrap().selected_tab;
            v.open_tab_menu(v.active_session, tab, gpui::point(px(anchor), px(60.)), w, cx);
            let ActiveOverlay::TabMenu(m) = &mut v.overlay else { panic!("missing tab menu") };
            m.fixture_groups(v.prefs.language);
            cx.notify();
        }).unwrap();
        cx.background_executor().timer(Duration::from_millis(180)).await;
        // Go from Move Tab to across Bind to Feishu Group and into the
        // fifth destination. The pointer then repeats the route and stops.
        over!(parent, 261., 380);
        over!(crossing, 152., 50);
        over!(child, 123., 220);
        if right {
            shot!("menu-aim-right");
        } else {
            shot!("menu-aim-left");
        }
        over!(parent, 261., 100);
        over!(crossing, 152., 540);
        keys(cx, "home");
        if right {
            shot!("menu-aim-dwell");
        } else {
            shot!("menu-aim-dwell-left");
        }
        keys(cx, "escape escape");
    }

    view.update_in(cx, |v, w, cx| {
        v.sidebar_menu(&gpui::MouseDownEvent {
            position: gpui::point(px(140.), px(90.)),
            button: gpui::MouseButton::Right,
            ..Default::default()
        }, w, cx);
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(180)).await;
    over!(275., 166., 370); // Customize View
    over!(450., 200., 370); // Color Scheme
    over!(557., 225., 50);  // across Tab Style
    over!(725., 259., 240); // Dark
    shot!("menu-aim-detail");
    over!(275., 166., 350);
    shot!("menu-aim-return");
    keys(cx, "escape escape");
    view.update_in(cx, |v, w, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!(v.terminal_is_target(w));
        assert_eq!(v.focused_pane().unwrap().input_epoch(), epoch);
        assert_eq!(v.active_session().unwrap().tabs.len(), 1);
    }).unwrap();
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
    wait!(450);
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let hwnd = target.hwnd;
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(hwnd as _);
    }
    let mv = |x, y| target.send(WM_MOUSEMOVE, x, y, false);
    mv(550., 300.);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(130);
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("tab-preview-", $name)) })
                .await;
        }};
    }
    let mut wires = Vec::new();
    let (old, prefs, ids, panes) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.prefs.max_tab_icons = 3;
            v.prefs.blink_ms = 0;
            v.prefs.tab_icon_color = crate::config::TabIconColor::Always;
            let s = v.active_session_mut().unwrap();
            let old = s.clone();
            s.name = "Project".into();
            s.client = None;
            s.server_session_id = None;
            s.tabs.clear();
            s.panes.clear();
            let mut panes = Vec::new();
            for (idx, name) in ["pwsh.exe", "codex.exe", "claude", "python3", "node"]
                .into_iter()
                .enumerate()
            {
                let (p, wire) = TerminalPane::fixture_focus();
                wires.push(wire);
                *p.program_name.lock().unwrap() = name.into();
                *p.cwd.lock().unwrap() = if idx == 2 {
                    r"D:\Projects\Fugue\clients\desktop\workspace\ui\notifications".into()
                } else {
                    r"D:\Projects\Fugue".into()
                };
                let mut a = BlockActivity::idle(0);
                a.turn = 3;
                if idx == 1 {
                    a.phase = Phase::Working;
                    a.todos = Some(tasks(6, 14));
                }
                if idx == 2 {
                    a.phase = Phase::Blocked;
                    a.blocked = Some(BlockedDetail {
                        kind: BlockedKind::Question,
                        detail: None,
                        message: "Ready to continue?".into(),
                    });
                }
                if idx == 3 {
                    a.phase = Phase::Error;
                    a.error = Some("Tests failed".into());
                }
                *p.activity.lock().unwrap() = Some(a);
                if idx != 2 {
                    s.tabs.push(crate::model::TabModel::single(p.id));
                }
                s.panes.insert(p.id, p.clone());
                panes.push(p);
            }
            s.tabs[1].label = Some("Windows parity".into());
            s.tabs[1].layout =
                s.tabs[1]
                    .layout
                    .split_leaf(panes[1].id, SplitAxis::Columns, panes[2].id);
            let ids = s.tabs.iter().map(|t| t.id).collect::<Vec<_>>();
            s.selected_tab = ids[0];
            v.focus_handle.focus(w);
            cx.notify();
            (old, prefs, ids, panes)
        })
        .unwrap();
    let visible = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.tab_preview.visible())
            .unwrap()
    };
    let update = |cx: &mut gpui::AsyncWindowContext, op: &dyn Fn(&mut FugueWorkspace)| {
        view.update_in(cx, |v, _, cx| {
            op(v);
            cx.notify();
        })
        .unwrap()
    };
    wait!(350);
    // Right-click a background split without changing the keyboard target.
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
    let right = |x, y| {
        for msg in [WM_MOUSEMOVE, WM_RBUTTONDOWN, WM_RBUTTONUP] {
            target.send(msg, x, y, false)
        }
    };
    let key = |cx: &mut gpui::AsyncWindowContext, k: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
            .unwrap();
    };
    macro_rules! menu_shot {
        ($name:literal) => {{
            wait!(185);
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("tab-menu-", $name)) })
                .await;
        }};
    }
    // An interrupted drag must neither mute nor select the background tab.
    let cancel = || target.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
    target.control_down(110., 123.);
    wait!(175);
    mv(190., 165.);
    wait!(110);
    update(cx, &|v| assert!(matches!(&v.overlay, ActiveOverlay::TabMenu(m)
        if m.selected_title() == Some("Mute Tab"))));
    cancel();
    target.left_up(190., 165.);
    wait!(180);
    update(cx, &|v| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        let s = v.active_session().unwrap();
        assert!(!s.tabs[1].muted);
        assert_eq!(s.selected_tab, ids[0]);
    });

    // Release Control before the mouse. The original physical button
    // should still commit the highlighted command on the background tab.
    target.control_down(110., 123.);
    wait!(175);
    mv(190., 165.);
    menu_shot!("control-drag");
    target.left_up(190., 165.);
    wait!(180);
    update(cx, &|v| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        let s = v.active_session().unwrap();
        assert!(s.tabs[1].muted);
        assert_eq!(s.selected_tab, ids[0]);
    });

    // Keyboard navigation cancels the opening right drag, even if the
    // mouse is released over the newly highlighted item.
    mv(110., 123.);
    target.send(WM_RBUTTONDOWN, 110., 123., false);
    wait!(180);
    mv(190., 165.);
    wait!(90);
    key(cx, "home");
    key(cx, "down");
    cancel();
    target.send(WM_RBUTTONUP, 190., 165., false);
    menu_shot!("key-takeover");
    update(cx, &|v| {
        assert!(matches!(&v.overlay, ActiveOverlay::TabMenu(m) if m.selected_title() == Some("Unmute Tab")));
        assert!(v.active_session().unwrap().tabs[1].muted);
    });
    // A subsequent primary press can slide from Rename to Unmute.
    target.left_down(190., 140.);
    mv(190., 165.);
    wait!(85);
    target.left_up(190., 165.);
    wait!(190);
    update(cx, &|v| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        let s = v.active_session().unwrap();
        assert!(!s.tabs[1].muted);
        assert_eq!(s.selected_tab, ids[0]);
    });
    right(110., 123.);
    menu_shot!("split");
    update(cx, &|v| {
        assert!(
            matches!(v.overlay, ActiveOverlay::TabMenu(_)),
            "right click on a sidebar tab"
        );
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
    });
    mv(232., 249.);
    wait!(280);
    menu_shot!("destinations");
    update(cx, &|v| {
        assert!(matches!(&v.overlay,ActiveOverlay::TabMenu(m) if m.showing_destinations()))
    });
    key(cx, "left");
    key(cx, "home");
    key(cx, "down");
    menu_shot!("selected");
    key(cx, "enter");
    update(cx, &|v| {
        let s = v.active_session().unwrap();
        assert_eq!(s.selected_tab, ids[0]);
        assert!(s.tabs[1].muted);
    });
    wait!(200);
    right(110., 123.);
    menu_shot!("muted");
    target.click(190., 165.);
    wait!(180);
    update(cx, &|v| assert!(!v.active_session().unwrap().tabs[1].muted));
    right(110., 123.);
    wait!(150);
    key(cx, "home");
    key(cx, "enter");
    wait!(150);
    update(cx, &|v| {
        assert!(
            matches!(v.overlay,ActiveOverlay::Value{page:ValuePage::Tab(tab),..} if tab==ids[1])
        );
        v.insert_committed_text("Review");
    });
    key(cx, "ctrl-a");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "核对", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
    })
    .unwrap();
    menu_shot!("ime");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "核对", w, cx);
        assert!(matches!(&v.overlay,ActiveOverlay::Value{text,..} if text=="核对"));
    })
    .unwrap();
    key(cx, "ctrl-z");
    key(cx, "end");
    update(cx, &|v| {
        assert!(matches!(&v.overlay,ActiveOverlay::Value{text,..} if text=="Review"))
    });
    menu_shot!("rename");
    key(cx, "enter");
    update(cx, &|v| {
        let s = v.active_session().unwrap();
        assert_eq!(s.selected_tab, ids[0]);
        assert_eq!(s.tabs[1].label.as_deref(), Some("Review"));
    });
    wait!(200);
    right(110., 123.);
    wait!(160);
    key(cx, "end");
    key(cx, "up");
    key(cx, "enter");
    menu_shot!("close-pane");
    update(cx, &|v| {
        assert!(
            matches!(v.close_prompt.as_ref().map(|r|r.scope),Some(CloseScope::Pane(id)) if id==panes[1].id)
        );
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
    });
    key(cx, "escape");
    wait!(230);
    right(110., 91.);
    wait!(175);
    key(cx, "home");
    key(cx, "down");
    key(cx, "down");
    menu_shot!("first");
    key(cx, "escape");
    wait!(160);
    mv(110., 123.);
    target.send(WM_RBUTTONDOWN, 110., 123., false);
    wait!(180);
    mv(181., 199.);
    wait!(140);
    target.send(WM_RBUTTONUP, 181., 199., false);
    menu_shot!("moved");
    update(cx, &|v| {
        let s = v.active_session().unwrap();
        assert_eq!(
            s.tabs[0].id, ids[1],
            "right drag release moves the target up"
        );
        assert_eq!(s.selected_tab, ids[0]);
    });
    mv(700., 300.);
    key(cx, "ctrl-shift-pageup");
    wait!(220);
    update(cx, &|v| {
        let s = v.active_session_mut().unwrap();
        assert_eq!(s.tabs[0].id, ids[0], "shortcut restores order");
        s.tabs[1].label = Some("Windows parity".into());
        v.filter_query = "Windows".into();
    });
    wait!(280);
    right(110., 91.);
    menu_shot!("filter");
    update(cx, &|v| {
        assert!(matches!(&v.overlay,ActiveOverlay::TabMenu(m) if !m.can_shift()))
    });
    key(cx, "escape");
    update(cx, &|v| {
        v.filter_query.clear();
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
    });
    wait!(270);
    right(1170., 187.);
    wait!(210);
    key(cx, "end");
    key(cx, "up");
    key(cx, "right");
    menu_shot!("right");
    update(cx, &|v| {
        assert!(matches!(&v.overlay,ActiveOverlay::TabMenu(m) if m.showing_destinations()))
    });
    key(cx, "escape");
    menu_shot!("dark");
    target.click(700., 410.);
    wait!(230);
    update(cx, &|v| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
    });
    wait!(310);
    // The narrow gap after the traffic lights moves the window on a
    // primary drag. A native caption right click still opens the strip menu.
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{HTCAPTION, WM_NCRBUTTONDOWN, WM_NCRBUTTONUP};
        target.expect_hit(79., 23., true, cx).await;
        let pos = cursor_roundtrip::screen_point(target, 79., 23.);
        unsafe {
            SendMessageW(hwnd as _, WM_NCRBUTTONDOWN, HTCAPTION as _, pos);
            SendMessageW(hwnd as _, WM_NCRBUTTONUP, HTCAPTION as _, pos);
        }
        wait!(175);
        key(cx, "home");
        key(cx, "down");
        menu_shot!("caption");
        update(cx, &|v| {
            assert!(matches!(&v.overlay, ActiveOverlay::TabMenu(m) if m.selected_title() == Some("New Session")));
            assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
        });
        key(cx, "escape");
        wait!(180);
    }
    let center = view
        .update_in(cx, |v, _, _| {
            v.close_anchors.frame(ids[1]).unwrap().center()
        })
        .unwrap();
    right(center.x.into(), center.y.into());
    menu_shot!("above");
    update(cx, &|v| {
        if let ActiveOverlay::TabMenu(m) = &mut v.overlay {
            m.fixture_groups(v.prefs.language)
        }
    });
    wait!(190);
    key(cx, "home");
    key(cx, "down");
    key(cx, "down");
    key(cx, "down");
    key(cx, "right");
    menu_shot!("groups");
    key(cx, "down");
    menu_shot!("group-choice");
    key(cx, "escape");
    update(cx, &|v| {
        assert!(matches!(v.overlay, ActiveOverlay::TabMenu(_)))
    });
    key(cx, "escape");
    mv(700., 350.);
    update(cx, &|v| v.prefs.tab_style = TabStyle::Left);
    wait!(370);
    eprintln!("Tab menu right-click, hover, keys, mute, rename, close, drag-release move and filtering passed");
    mv(110., 91.);
    wait!(300);
    assert_eq!(visible(cx), None);
    shot!("pending");
    tile_roundtrip::leave_window(target);
    wait!(475);
    assert_eq!(visible(cx), None);
    update(cx, &|v| assert_eq!(v.hovered_tab, None));
    shot!("left-window");
    mv(110., 91.);
    wait!(300);
    assert_eq!(visible(cx), None);
    update(cx, &|v| assert_eq!(v.hovered_tab, Some(ids[0])));
    shot!("reentered");
    wait!(450);
    assert_eq!(visible(cx), Some(ids[0]));
    shot!("shell");
    // Enter the split after the shell's linger, during the outgoing fade.
    // Wait for the actual transition rather than assuming a frame rate.
    mv(740., 410.);
    let start = std::time::Instant::now();
    loop {
        let fading = view.update_in(cx, |v, _, _| v.tab_preview.fading_tab()).unwrap();
        if fading == Some(ids[0]) {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(2), "missing preview fade");
        wait!(10);
    }
    mv(110., 123.);
    loop {
        let (over, fading) = view.update_in(cx, |v, _, cx| {
            let fading = v.tab_preview.fading_tab();
            if v.hovered_tab == Some(ids[1]) && fading == Some(ids[0]) {
                // Simulate a layout pass that dropped the outgoing row.
                // Keep the next anchor intact and send no more mouse moves.
                v.close_anchors.forget_frame(ids[0]);
                cx.notify();
            }
            (v.hovered_tab, fading)
        }).unwrap();
        if over == Some(ids[1]) {
            assert_eq!(fading, Some(ids[0]), "new dwell cut off the old card");
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(2), "missing split hover");
        wait!(8);
    }
    shot!("fade-gap");
    assert_eq!(visible(cx), None);
    wait!(670);
    assert_eq!(visible(cx), Some(ids[1]));
    shot!("fade-resumed");
    update(cx, &|v| assert_eq!(v.active_session().unwrap().selected_tab, ids[0]));
    mv(110., 91.);
    wait!(130);
    assert_eq!(visible(cx), Some(ids[0]));
    eprintln!("The split kept its dwell after the fading card lost its anchor");
    // Ordinary input dismisses the card without swallowing the key.
    key(cx, "q");
    wait!(130);
    assert_eq!(visible(cx), None);
    panes[0].expect_input(&mut wires[0], &[b"q"]);
    mv(111., 91.);
    wait!(810);
    assert_eq!(visible(cx), Some(ids[0]));
    // A workspace click skips the gap/linger delay, even for a
    // non-interactive, title-only card.
    target.click(700., 410.);
    wait!(130);
    assert_eq!(visible(cx), None);
    mv(110., 91.);
    wait!(810);
    assert_eq!(visible(cx), Some(ids[0]));
    // Change status sources under an open card without moving the mouse.
    let record = |id: &str, state, message: &str| {
        (
            id.to_owned(),
            fugue_protocol::ProgramStatusRecord {
                id: id.into(),
                state,
                kind: 0,
                app: "agent".into(),
                progress: -1,
                message: message.into(),
                title: String::new(),
                updated_at_ms: 123,
                seen: false,
            },
        )
    };
    update(cx, &|_| {
        *panes[0].reports.lock().unwrap() = Some([record("", 0, "")].into());
    });
    shot!("report-idle");
    update(cx, &|_| {
        *panes[0].reports.lock().unwrap() = Some(
            [
                record("build", 1, "Building"),
                record("review", 3, "Approve build"),
            ]
            .into(),
        );
        *panes[0].activity.lock().unwrap() = None;
    });
    shot!("report-legacy");
    for phase in [Phase::Working, Phase::Done, Phase::Error] {
        update(cx, &|_| {
            let mut a = BlockActivity::idle(0);
            a.phase = phase;
            *panes[0].activity.lock().unwrap() = Some(a);
        });
        match phase {
            Phase::Working => shot!("report-server"),
            Phase::Done => shot!("report-done"),
            Phase::Error => shot!("report-error"),
            _ => unreachable!(),
        }
        assert_eq!(visible(cx), Some(ids[0]));
    }
    update(cx, &|v| {
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
        *panes[0].reports.lock().unwrap() = None;
        *panes[0].activity.lock().unwrap() = Some(BlockActivity::idle(0));
    });
    shot!("report-clear");
    assert_eq!(visible(cx), Some(ids[0]));
    eprintln!(
        "Live card followed explicit idle, process, server, done, failed and cleared reports"
    );
    // A title-only card loses its listener when the last status goes away.
    update(cx, &|_| {
        *panes[0].reports.lock().unwrap() = Some([record("", 0, "Ready")].into());
    });
    wait!(160);
    mv(300., 112.);
    wait!(550);
    assert_eq!(visible(cx), Some(ids[0]));
    // A disappearing process row must not pass its mouse-down to a
    // replacement row for the same pane, even inside the linger interval.
    target.left_down(300., 112.);
    wait!(100);
    update(cx, &|v| {
        assert!(matches!(v.chrome_press, Some(ChromeControl::PreviewPane(_, id)) if id == panes[0].id));
        *panes[0].reports.lock().unwrap() = None;
    });
    wait!(100);
    update(cx, &|v| {
        assert!(v.chrome_press.is_none());
        *panes[0].reports.lock().unwrap() = Some([record("", 0, "Ready")].into());
    });
    wait!(90);
    target.left_up(300., 112.);
    wait!(65);
    assert_eq!(visible(cx), Some(ids[0]), "replacement row inherited a press");
    mv(301., 112.);
    wait!(100);
    update(cx, &|_| *panes[0].reports.lock().unwrap() = None);
    wait!(580);
    assert_eq!(
        visible(cx),
        None,
        "card stuck after the only row disappeared"
    );
    shot!("report-left");
    mv(110., 91.);
    wait!(860);
    assert_eq!(visible(cx), Some(ids[0]));
    eprintln!("Title-only card dismissed after losing the hovered process row");
    // No mouse messages while swapping rows or moving Close under the
    // pointer. The card must follow the visible row without selecting it.
    let swap = |v: &mut FugueWorkspace| v.active_session_mut().unwrap().tabs.swap(0, 1);
    update(cx, &swap);
    wait!(180);
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|v| {
        assert_eq!(v.hovered_tab, Some(ids[1]));
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
    });
    shot!("layout-swap");
    update(cx, &swap);
    wait!(180);
    assert_eq!(visible(cx), Some(ids[0]));
    mv(180., 91.);
    wait!(120);
    update(cx, &|v| v.prefs.sidebar_width = 208.);
    wait!(600);
    assert_eq!(visible(cx), None);
    update(cx, &|v| assert_eq!(v.hovered_tab, Some(ids[0])));
    shot!("layout-close");
    update(cx, &|v| v.prefs.sidebar_width = 240.);
    wait!(860);
    assert_eq!(visible(cx), None, "layout armed a new preview");
    shot!("layout-still");
    mv(181., 91.);
    wait!(240);
    assert_eq!(visible(cx), None);
    wait!(610);
    assert_eq!(visible(cx), Some(ids[0]));
    shot!("layout-resumed");
    eprintln!("Stationary pointer followed swapped rows, close slot, quiet resize and fresh dwell");
    mv(110., 123.);
    wait!(145);
    assert_eq!(visible(cx), Some(ids[1]));
    shot!("todos");
    let set_plan = |done, total| {
        let mut plan = tasks(done, total);
        if let Some(active) = plan.items.get_mut(done as usize) {
            active.active_text = Some("  \n\t ".into());
        }
        panes[1].activity.lock().unwrap().as_mut().unwrap().todos = Some(plan);
    };
    update(cx, &|_| set_plan(0, 100));
    shot!("plan-empty");
    update(cx, &|_| set_plan(1, 100));
    shot!("plan-first");
    mv(300., 274.);
    wait!(550);
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|_| set_plan(1, 1));
    wait!(550);
    assert_eq!(visible(cx), None, "card stuck after the plan shrank");
    shot!("plan-left");
    update(cx, &|_| {
        panes[1].activity.lock().unwrap().as_mut().unwrap().todos = Some(tasks(6, 14));
    });
    mv(110., 123.);
    wait!(865);
    assert_eq!(visible(cx), Some(ids[1]));
    eprintln!(
        "Long plan kept its first progress cap and dismissed after shrinking past the pointer"
    );
    mv(280., 130.);
    wait!(550);
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|v| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
    });
    shot!("dark");
    update(cx, &|_| {
        panes[1].activity.lock().unwrap().as_mut().unwrap().todos = Some(tasks(3, 3));
    });
    shot!("complete");
    update(cx, &|v| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        panes[1].activity.lock().unwrap().as_mut().unwrap().turn = 4;
    });
    shot!("split");
    // Force a hard wrap without changing the hovered row. The second
    // line should end in dots and push both pane buttons down together.
    let long_title = "H".repeat(112);
    update(cx, &|v| {
        v.active_session_mut().unwrap().tabs[1].label = Some(long_title.clone());
    });
    shot!("long-title");
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|v| {
        let tab = &mut v.active_session_mut().unwrap().tabs[1];
        assert_eq!(tab.label.as_ref(), Some(&long_title));
        tab.label = Some("Windows parity".into());
    });
    // A non-agent OSC title hides the path only in the compact header.
    // Keep the pointer still while changing which side needs the space.
    let previous = panes[2].activity.lock().unwrap().clone();
    update(cx, &|v| {
        *panes[1].label.lock().unwrap() = Some("Package release artifacts for QA".into());
        *panes[2].program_name.lock().unwrap() = "vim".into();
        panes[2].fixture_output(b"\x1b]2;Notes\x07");
        assert_eq!(panes[2].program_title(), "Notes");
        assert!(panes[2].title_directory().is_empty());
        let mut a = BlockActivity::idle(0);
        a.phase = Phase::Error;
        a.error = Some("Waiting for the build to finish before retry".into());
        *panes[2].activity.lock().unwrap() = Some(a);
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
    });
    shot!("balanced");
    update(cx, &|_| {
        *panes[1].label.lock().unwrap() = Some("处理 Windows 客户端的编译输出和通知".into());
        *panes[2].label.lock().unwrap() = Some("Review the settings controls and retry installation".into());
    });
    shot!("overflow");
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|_| {
        *panes[1].label.lock().unwrap() = None;
        *panes[2].label.lock().unwrap() = None;
        *panes[2].program_name.lock().unwrap() = "claude".into();
        panes[2].fixture_output(b"\x1b]2;\x07");
        *panes[2].activity.lock().unwrap() = previous.clone();
    });
    tile_roundtrip::leave_window(target);
    wait!(150);
    assert_eq!(visible(cx), Some(ids[1]));
    wait!(440);
    assert_eq!(visible(cx), None);
    shot!("left-card");
    // Enter directly through the close slot before its glyph is painted.
    mv(212., 123.);
    wait!(850);
    assert_eq!(visible(cx), None);
    update(cx, &|v| assert_eq!(v.hovered_tab, Some(ids[1])));
    shot!("close-slot");
    mv(110., 123.);
    wait!(870);
    assert_eq!(visible(cx), Some(ids[1]));
    mv(300., 188.);
    shot!("row");
    // Move within the same rectangular hitbox, crossing the 5 pt arc.
    mv(240., 173.);
    shot!("row-corner");
    target.left_down(240., 173.);
    target.left_up(300., 188.);
    target.left_down(300., 188.);
    target.left_up(240., 173.);
    wait!(140);
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|v| {
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0]);
        assert!(v.chrome_press.is_none());
    });
    mv(300., 188.);
    use windows_sys::Win32::UI::WindowsAndMessaging::WM_MBUTTONUP;
    target.send(WM_LBUTTONDOWN, 300., 188., true);
    wait!(100);
    target.send(WM_MBUTTONUP, 300., 188., true);
    target.send(WM_RBUTTONUP, 300., 188., true);
    wait!(140);
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|v| {
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0])
    });
    target.send(WM_MOUSEMOVE, 300., 150., true);
    target.send(WM_LBUTTONUP, 300., 150., false);
    wait!(140);
    assert_eq!(visible(cx), Some(ids[1]));
    update(cx, &|v| {
        assert_eq!(v.active_session().unwrap().selected_tab, ids[0])
    });
    eprintln!("Preview ignored secondary releases and primary release on another row");
    target.click(300., 188.);
    wait!(300);
    view.update_in(cx, |v, _, _| {
        let s = v.active_session().unwrap();
        assert_eq!(s.selected_tab, ids[1], "card selects its tab");
        assert_eq!(
            s.active_tab().unwrap().focused_pane,
            panes[2].id,
            "second preview row targets second pane"
        );
        assert!(v.tab_preview.visible().is_none());
    })
    .unwrap();
    shot!("focused");
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("a").unwrap(), cx))
        .unwrap();
    panes[2].expect_input(&mut wires[2], &[b"a"]);
    panes[1].expect_input(&mut wires[1], &[]);
    panes[0].expect_input(&mut wires[0], &[]);
    eprintln!("Only the second preview pane received keyboard input");
    // An ordinary repeat press preserves zoom. Activating that same pane
    // from the preview is an explicit tab selection and restores the split.
    key(cx, "ctrl-shift-enter");
    wait!(180);
    target.click(110., 123.);
    wait!(150);
    update(cx, &|v| {
        let tab = v.active_session().unwrap().active_tab().unwrap();
        assert_eq!(tab.zoomed_pane, Some(panes[2].id));
    });
    mv(111., 123.);
    wait!(830);
    assert_eq!(visible(cx), Some(ids[1]));
    target.click(300., 188.);
    wait!(210);
    update(cx, &|v| {
        let tab = v.active_session().unwrap().active_tab().unwrap();
        assert_eq!(tab.focused_pane, panes[2].id);
        assert_eq!(tab.zoomed_pane, None);
        assert!(v.tab_preview.visible().is_none());
    });
    mv(105., 155.);
    wait!(850);
    shot!("error");
    mv(800., 400.);
    wait!(160);
    assert_eq!(visible(cx), Some(ids[2]));
    wait!(430);
    assert_eq!(visible(cx), None);
    shot!("dismissed");
    mv(110., 123.);
    wait!(200);
    // First physical pixel inside the 22 pt hit area, outside the 20 pt circle.
    let hit = view
        .update_in(cx, |v, _, _| v.close_controls.frame(ids[1]).unwrap())
        .unwrap();
    let edge = (f32::from(hit.left()) * target.scale).ceil() / target.scale;
    mv(edge, hit.center().y.into());
    wait!(900);
    assert_eq!(visible(cx), None, "the close button owns its tooltip");
    update(cx, &|v| assert_eq!(v.tips.visible(), Some(AppCommand::CloseTab)));
    shot!("close-tip");
    right(110., 123.);
    wait!(220);
    update(cx, &|v| {
        assert!(matches!(v.overlay, ActiveOverlay::TabMenu(_)));
        assert!(v.tips.visible_control().is_none());
    });
    key(cx, "escape");
    wait!(160);
    mv(110., 123.);
    wait!(830);
    assert_eq!(
        visible(cx),
        Some(ids[1]),
        "leaving the close button restores the card"
    );
    mv(800., 400.);
    wait!(500);
    update(cx, &|v| v.prefs.tab_style = TabStyle::Right);
    wait!(250);
    mv(1155., 123.);
    wait!(870);
    shot!("right");
    assert_eq!(visible(cx), Some(ids[1]));
    mv(800., 400.);
    wait!(550);
    update(cx, &|v| v.prefs.tab_style = TabStyle::Above);
    wait!(350);
    let center = view
        .update_in(cx, |v, _, _| {
            v.close_anchors.frame(ids[1]).unwrap().center()
        })
        .unwrap();
    mv(center.x.into(), center.y.into());
    wait!(850);
    shot!("above");
    assert_eq!(visible(cx), Some(ids[1]));
    tile_roundtrip::leave_window(target);
    wait!(580);
    assert_eq!(visible(cx), None);
    update(cx, &|v| assert_eq!(v.hovered_tab, None));
    shot!("above-left");
    mv(center.x.into(), center.y.into());
    wait!(860);
    assert_eq!(visible(cx), Some(ids[1]));
    target.click(center.x.into(), center.y.into());
    wait!(210);
    assert_eq!(visible(cx), None);
    // Move the background split to its own session and back. Replacing the
    // panes with fresh terminals here would lose the running agents.
    update(cx, &|v| {
        v.active_session_mut().unwrap().selected_tab = ids[0]
    });
    wait!(250);
    right(center.x.into(), center.y.into());
    wait!(165);
    for k in ["end", "up", "up", "right", "enter"] {
        key(cx, k)
    }
    wait!(340);
    let only = view
        .update_in(cx, |v, _, _| {
            let s = v.active_session().unwrap();
            assert_ne!(s.id, old.id);
            assert_eq!(s.selected_tab, ids[1]);
            assert_eq!(s.tabs.len(), 1);
            assert_eq!(s.cwd, *panes[2].cwd.lock().unwrap());
            assert!(std::sync::Arc::ptr_eq(&s.panes[&panes[2].id], &panes[2]));
            assert_eq!(
                v.sessions
                    .iter()
                    .find(|s| s.id == old.id)
                    .unwrap()
                    .selected_tab,
                ids[0]
            );
            v.close_anchors.frame(ids[1]).unwrap().center()
        })
        .unwrap();
    menu_shot!("new-session");
    right(only.x.into(), only.y.into());
    wait!(215);
    for k in ["end", "up", "up", "right"] {
        key(cx, k)
    }
    menu_shot!("return");
    key(cx, "enter");
    wait!(340);
    update(cx, &|v| {
        let s = v.active_session().unwrap();
        assert_eq!(s.id, old.id);
        assert_eq!(s.selected_tab, ids[1]);
        assert_eq!(s.tabs.len(), 4);
        assert_eq!(s.active_tab().unwrap().focused_pane, panes[2].id);
        assert!(std::sync::Arc::ptr_eq(&s.panes[&panes[1].id], &panes[1]));
    });
    key(cx, "down");
    panes[2].expect_input(&mut wires[2], &[b"\x1b[B"]);
    panes[1].expect_input(&mut wires[1], &[]);
    eprintln!("Moving the background split to a new session and back preserved both terminals and keyboard focus");
    mv(530., 315.);
    {
        use windows_sys::Win32::{
            Foundation::RECT,
            UI::{Input::KeyboardAndMouse::GetActiveWindow, WindowsAndMessaging::*},
        };
        let _space = DesktopSpace::below(target);
        let mut filler_wires = Vec::new();
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_width = 240.;
            v.tab_preview.clear();
            let s = v.active_session_mut().unwrap();
            let i = s.tabs.iter().position(|tab| tab.id == ids[1]).unwrap();
            let mut split = s.tabs.remove(i);
            split.focus(panes[1].id);
            s.selected_tab = ids[0];
            while s.tabs.len() < 20 {
                let (pane, wire) = TerminalPane::fixture_focus();
                filler_wires.push(wire);
                s.tabs.push(crate::model::TabModel::single(pane.id));
                s.panes.insert(pane.id, pane);
            }
            s.tabs.push(split);
            panes[1].activity.lock().unwrap().as_mut().unwrap().todos = Some(tasks(6, 14));
            cx.notify();
        }).unwrap();
        wait!(350);
        let row = view.update_in(cx, |v, _, _| v.close_anchors.frame(ids[1]).unwrap()).unwrap();
        mv(104., row.center().y.into());
        wait!(1050);
        let panel = view.update_in(cx, |v, _, _| v.tab_preview.popup.hwnd()).unwrap()
            .expect("the lower split should extend below the workspace");
        let popup = LightTarget { hwnd: panel, scale: target.scale };
        let _panel_pointer = tile_roundtrip::FixturePointer::new(popup);
        let height = unsafe {
            let mut workspace: RECT = std::mem::zeroed();
            let mut rect: RECT = std::mem::zeroed();
            assert_ne!(GetWindowRect(hwnd as _, &mut workspace), 0);
            assert_ne!(GetWindowRect(panel as _, &mut rect), 0);
            assert!(rect.bottom > workspace.bottom + (13. * target.scale) as i32);
            assert_eq!(GetWindow(panel as _, GW_OWNER) as isize, hwnd);
            assert_eq!(GetActiveWindow() as isize, hwnd);
            let hit = |x: i32, y: i32| {
                let point = ((y as u16 as usize) << 16) | x as u16 as usize;
                SendMessageW(panel as _, WM_NCHITTEST, 0, point as isize)
            };
            assert_eq!(hit(rect.left + 2, rect.top + 2), HTTRANSPARENT as isize);
            assert_eq!(hit((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2), HTCLIENT as isize);
            (rect.bottom - rect.top) as f32 / target.scale
        };
        tile_roundtrip::leave_window(target);
        popup.send(WM_MOUSEMOVE, 70., height - 37., false);
        wait!(560);
        assert_eq!(visible(cx), Some(ids[1]), "crossing HWNDs cancelled a hovered card");
        cx.background_executor().spawn(async move { capture(panel, "tab-preview-desktop") }).await;
        // 13 pt shadow + 5 pt inset, then the last pane's lower left corner.
        popup.left_down(19., height - 19.);
        popup.left_up(70., height - 37.);
        popup.left_down(70., height - 37.);
        popup.left_up(19., height - 19.);
        wait!(120);
        assert_eq!(visible(cx), Some(ids[1]));
        update(cx, &|v| assert_eq!(v.active_session().unwrap().selected_tab, ids[0]));
        popup.send(WM_LBUTTONDOWN, 70., height - 74., true);
        popup.send(WM_MOUSEMOVE, 70., height - 37., true);
        wait!(480);
        assert_eq!(visible(cx), Some(ids[1]), "a held row press expired inside the card");
        popup.send(WM_LBUTTONUP, 70., height - 37., false);
        wait!(110);
        update(cx, &|v| assert_eq!(v.active_session().unwrap().selected_tab, ids[0]));
        popup.click(70., height - 37.);
        wait!(320);
        update(cx, &|v| {
            assert_eq!(v.active_session().unwrap().selected_tab, ids[1]);
            assert_eq!(v.focused_pane().unwrap().id, panes[2].id);
            assert!(v.tab_preview.popup.hwnd().is_none());
        });
        assert_eq!(unsafe { GetActiveWindow() } as isize, hwnd);
        key(cx, "a");
        panes[2].expect_input(&mut wires[2], &[b"a"]);
        panes[1].expect_input(&mut wires[1], &[]);
        eprintln!("Owned card crossed the workspace, ignored mixed pane releases and returned typing to the selected pane");
    }
    mv(530., 315.);
    view.update_in(cx, |v, _, cx| {
        *v.active_session_mut().unwrap() = old;
        v.prefs = prefs;
        v.tab_preview.clear();
        cx.notify()
    })
    .unwrap();
    wait!(240);
    eprintln!("Program tiles, preview dwell, immediate switch, todo updates, card crossing, pane selection, linger and dismissal passed");
}
