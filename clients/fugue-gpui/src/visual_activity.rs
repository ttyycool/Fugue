//! Live sidebar with two sessions, a muted tab and changing phases.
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
            wait!(150);
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    macro_rules! open {
        ($action:expr) => {{
            view.update_in(cx, |v, w, cx| {
                v.execute_command($action, w, cx);
                cx.notify()
            })
            .unwrap();
            wait!(230);
        }};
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
                .spawn(async move { capture(hwnd, concat!("activity-list-", $name)) })
                .await;
        }};
    }
    let mut wires = Vec::new();
    let mut ids = Vec::new();
    let (old, prefs, active, previous) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            let active = v.active_session;
            let previous = std::mem::take(&mut v.activity_sidebar);
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.sidebar_width = 240.;
            v.prefs.sidebar_visible = true;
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
            let mut sessions = Vec::new();
            for (name, specs) in [
                (
                    "Fugue",
                    [
                        ("Bundle", Phase::Done, 172820),
                        ("Review", Phase::Blocked, 206),
                        ("Lint", Phase::Working, 80),
                        ("Quiet", Phase::Blocked, 100),
                    ],
                ),
                (
                    "Desktop",
                    [
                        ("Build", Phase::Working, 130),
                        ("Tests", Phase::Error, 7300),
                        ("PowerShell", Phase::Idle, 3),
                        ("Publish", Phase::Done, 5),
                    ],
                ),
            ] {
                let mut s = v.active_session().unwrap().clone();
                s.id = Uuid::new_v4();
                s.name = name.to_owned();
                s.client = None;
                s.server_session_id = None;
                s.tabs.clear();
                s.panes.clear();
                s.collapsed = false;
                for (label, phase, secs) in specs {
                    let (p, wire) = TerminalPane::fixture_focus();
                    wires.push(wire);
                    *p.program_name.lock().unwrap() = "pwsh.exe".into();
                    p.fixture_output(format!("PS C:\\Workspace> {label}").as_bytes());
                    let mut a = BlockActivity::idle(0);
                    a.phase = phase;
                    a.since_ms = now - secs * 1000;
                    a.seen = true;
                    if label == "Build" {
                        a.todos = Some(preview_roundtrip::tasks(3, 7));
                    }
                    *p.activity.lock().unwrap() = Some(a);
                    let mut tab = crate::model::TabModel::single(p.id);
                    tab.label = Some(label.into());
                    tab.muted = label == "Quiet";
                    ids.push(tab.id);
                    s.panes.insert(p.id, p);
                    s.tabs.push(tab);
                }
                s.selected_tab = s.tabs[0].id;
                sessions.push(s);
            }
            let old = std::mem::replace(&mut v.sessions, sessions);
            v.active_session = v.sessions[0].id;
            v.focus_handle.focus(w);
            cx.notify();
            (old, prefs, active, previous)
        })
        .unwrap();
    macro_rules! pos {
        ($index:expr) => {
            inspect!(|v: &mut FugueWorkspace| v.close_anchors.frame(ids[$index]).unwrap().center())
        };
    }
    macro_rules! selected {
        () => {
            inspect!(|v: &mut FugueWorkspace| v.active_session().unwrap().selected_tab)
        };
    }
    macro_rules! freeze {
        ($elapsed:expr) => {{
            view.update_in(cx, |v, _, cx| {
                v.activity_sidebar.elapsed = Some($elapsed);
                cx.notify();
            })
            .unwrap();
            wait!(110);
        }};
    }
    shot!("sessions");
    let from = pos!(0);
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Snappy;
        v.activity_sidebar.elapsed = Some(0.04);
        cx.notify()
    })
    .unwrap();
    key!("ctrl-.");
    shot!("out");
    freeze!(0.114);
    shot!("glide");
    let target_during_glide = pos!(0);
    if !crate::config::reduce_motion() {
        // Reverse before a redraw can advance the old clock. The outgoing
        // frame and the reverse's first frame must share the same pill.
        view.update_in(cx, |v, w, cx| {
            v.activity_sidebar.elapsed = Some(0.);
            v.show_activity(None, w, cx);
            cx.notify();
        }).unwrap();
        shot!("reverse");
        assert_eq!(pos!(0), from);
        freeze!(0.11);
        shot!("return");
        freeze!(0.35);
        freeze!(0.114);
        key!("ctrl-.");
        // At 114 ms the gliding Bundle pill is over Build's slot.
        // The stable target owns this click, including across sessions.
        let p = pos!(4);
        assert!((f32::from(p.y) - 300.).abs() <= 2.);
        t.send(WM_MOUSEMOVE, 90., p.y.into(), false);
        wait!(120);
        assert!(inspect!(|v: &mut FugueWorkspace| v.hovered_tab != Some(ids[0])
            && v.close_controls.frame(ids[0]).is_none()));
        t.click(90., p.y.into());
        wait!(140);
        assert_eq!(selected!(), ids[4]);
        freeze!(0.35);
        shot!("crossed");
        freeze!(0.16);
        key!("ctrl-.");
        let p = pos!(1);
        t.send(WM_MOUSEMOVE, 91., p.y.into(), false);
        t.send(WM_LBUTTONDOWN, 91., p.y.into(), true);
        wait!(160);
        assert_eq!(selected!(), ids[1]);
        freeze!(0.35);
        t.send(WM_MOUSEMOVE, 94., 216., true);
        wait!(130);
        assert!(inspect!(|v: &mut FugueWorkspace| !v.tab_input.pending() && !v.tab_drag.pressed()
            && v.sessions[0].tabs.iter().map(|tab| tab.id).eq(ids[..4].iter().copied())));
        t.send(WM_LBUTTONUP, 94., 216., false);
        wait!(130);
        assert_eq!(selected!(), ids[1]);
        t.click(90., pos!(0).y.into());
        wait!(130);
        assert_eq!(selected!(), ids[0]);
        t.send(WM_MOUSEMOVE, 560., 380., false);
        freeze!(0.18);
        key!("ctrl-.");
        eprintln!("Activity reversal, crossing the selected pill and selection-only drag passed");
    } else {
        shot!("reverse");
        shot!("return");
        shot!("crossed");
    }
    freeze!(0.18);
    shot!("in");
    freeze!(0.35);
    shot!("priority");
    let to = pos!(0);
    if !crate::config::reduce_motion() {
        assert!(from.y < to.y);
        assert_eq!(target_during_glide, to);
    }
    let order = [1, 5, 2, 4, 0, 7].map(|i| pos!(i).y);
    assert!(order.windows(2).all(|pair| pair[0] < pair[1]));
    assert_eq!(f32::from(order[3] - order[2]), 46.);
    assert_eq!(f32::from(order[1] - order[0]), 78.);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .close_anchors
        .frame(ids[3])
        .is_none()
        && v.close_anchors.frame(ids[6]).is_none()));
    inspect!(|v: &mut FugueWorkspace| {
        v.activity_sidebar.elapsed = None;
        v.prefs.motion = Motion::Off;
    });
    t.send(WM_MOUSEMOVE, 55., 62., false);
    shot!("header");
    t.send(WM_MOUSEMOVE, 215., 60., false);
    shot!("disclosure");
    t.send(WM_LBUTTONDOWN, 215., 60., true);
    shot!("disclosure-held");
    t.send(WM_MOUSEMOVE, 400., 140., true);
    t.send(WM_LBUTTONUP, 400., 140., false);
    wait!(180);
    assert!(!inspect!(|v: &mut FugueWorkspace| v
        .activity_sidebar
        .collapsed[0]));
    t.send(WM_MOUSEMOVE, 215., 60., false);
    wait!(180);
    tile_roundtrip::leave_window(t);
    shot!("header-exit");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .session_headers
        .hover
        .is_none()));
    t.click(55., 62.);
    shot!("collapsed");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .activity_sidebar
        .collapsed[0]));
    assert_eq!(pos!(5).y, order[1] - px(46.));
    t.click(55., 62.);
    wait!(270);
    let point = pos!(4);
    t.send(WM_MOUSEMOVE, 92., point.y.into(), false);
    shot!("hover");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.hovered_tab),
        Some(ids[4])
    );
    wait!(830);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.tab_preview.visible()),
        Some(ids[4])
    );
    shot!("preview");
    t.send(WM_RBUTTONDOWN, 92., point.y.into(), true);
    t.send(WM_RBUTTONUP, 92., point.y.into(), false);
    shot!("menu");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::TabMenu(_)
    )));
    key!("escape");
    let y = f32::from(point.y) - 7.5;
    t.send(WM_MOUSEMOVE, 210., y, false);
    wait!(170);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.hovered_tab),
        Some(ids[4])
    );
    shot!("close-hover");
    // Cross from Build to Lint in a different session. Rendering the
    // destination under a captured pointer must not transfer the press.
    let other = inspect!(|v: &mut FugueWorkspace| v.close_controls.frame(ids[2]).unwrap().center());
    t.send(WM_LBUTTONDOWN, 210., y, true);
    t.send(WM_MOUSEMOVE, other.x.into(), other.y.into(), true);
    shot!("close-crossed");
    inspect!(|v: &mut FugueWorkspace| {
        assert_eq!(v.chrome_press, Some(ChromeControl::Command(ids[4], AppCommand::CloseTab)));
        assert!(v.tab_close_visible(ids[4]) && !v.tab_close_visible(ids[2]));
        assert!(v.tab_preview.visible().is_none());
    });
    t.send(WM_LBUTTONUP, other.x.into(), other.y.into(), false);
    shot!("close-released");
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.chrome_press.is_none() && v.close_prompt.is_none());
        assert!(v.tab_close_visible(ids[2]) && !v.tab_close_visible(ids[4]));
        assert!(v.tab_preview.visible().is_none() && !v.tab_drag.owns_preview());
        assert!(v.sessions.iter().flat_map(|s| s.tabs.iter().map(|tab| tab.id)).eq(ids.iter().copied()));
    });
    assert_eq!(selected!(), ids[0]);
    t.send(WM_MOUSEMOVE, 210., y, false);
    wait!(130);
    t.click(210., y);
    shot!("close");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.close_prompt.as_ref().map(|request| request.scope)),
        Some(CloseScope::Tab(ids[4]))
    );
    assert_eq!(selected!(), ids[0]);
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| v.close_prompt.is_none()));
    t.click(92., point.y.into());
    t.send(WM_MOUSEMOVE, 552., 402., false);
    shot!("selected");
    assert_eq!(selected!(), ids[4]);
    assert!(inspect!(|v: &mut FugueWorkspace| v.activity_shown()));
    open!(AppCommand::FocusTabFilter);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Desktop", w, cx)
    })
    .unwrap();
    shot!("filtered");
    key!("up");
    assert_eq!(selected!(), ids[5]);
    key!("up");
    assert_eq!(selected!(), ids[7]);
    key!("down");
    assert_eq!(selected!(), ids[5]);
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "no-match", w, cx)
    })
    .unwrap();
    shot!("no-match");
    key!("escape");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "Fugue", w, cx))
        .unwrap();
    key!("enter");
    assert_eq!(selected!(), ids[1]);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.filter_focused));
    open!(AppCommand::FocusTabFilter);
    key!("escape");
    key!("escape");
    key!("ctrl-shift-p");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Show Activity by Session", w, cx)
    })
    .unwrap();
    shot!("command");
    key!("enter");
    shot!("session");
    key!("ctrl-k");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::SessionSwitcher { .. }
    )));
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| v.activity_shown()));
    open!(AppCommand::TabStyleAbove);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.activity_shown()));
    key!("ctrl-.");
    assert!(inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    key!("escape");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    // Dismissing Activity with a tab press selects it but cannot lift it,
    // even after the panel has been removed from the next frame.
    let previous_tab = selected!();
    let destination = usize::from(previous_tab == ids[0]);
    let point = pos!(destination);
    let (x, y) = (f32::from(point.x), f32::from(point.y));
    let background = inspect!(|v: &mut FugueWorkspace| {
        v.active_session().unwrap().tabs[destination].focused_pane
    });
    for control in [false, true] {
        key!("ctrl-.");
        if control {
            t.control_click(x, y);
        } else {
            t.send(WM_RBUTTONDOWN, x, y, true);
            t.send(WM_RBUTTONUP, x, y, false);
        }
        wait!(130);
        assert!(inspect!(|v: &mut FugueWorkspace| {
            matches!(&v.overlay, ActiveOverlay::TabMenu(menu) if menu.pane_target() == Some(background))
                && !v.tab_drag.pressed() && !v.tab_input.pending()
        }));
        assert_eq!(selected!(), previous_tab);
        key!("escape");
        assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    }

    // The working tab must prompt only if the same tab receives the release.
    let busy = pos!(2);
    let (bx, by) = (f32::from(busy.x), f32::from(busy.y));
    for same in [false, true] {
        key!("ctrl-.");
        t.send(WM_MBUTTONDOWN, bx, by, false);
        wait!(90);
        assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
        assert!(inspect!(|v: &mut FugueWorkspace| v.close_prompt.is_none()));
        let (up_x, up_y) = if same { (bx, by) } else { (x, y) };
        t.send(WM_MBUTTONUP, up_x, up_y, false);
        wait!(110);
        assert_eq!(
            inspect!(|v: &mut FugueWorkspace| v.close_prompt.as_ref().map(|p| p.scope)),
            same.then_some(CloseScope::Tab(ids[2]))
        );
        assert_eq!(selected!(), previous_tab);
        if same {
            key!("escape");
        }
    }

    key!("ctrl-.");
    t.send(WM_MOUSEMOVE, x, y, false);
    t.send(WM_LBUTTONDOWN, x, y, true);
    wait!(110);
    assert_eq!(selected!(), ids[destination]);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.panel_open()));
    t.send(WM_MOUSEMOVE, x + 15., y + 72., true);
    wait!(110);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.tab_drag.pressed()));
    t.send(WM_LBUTTONUP, x + 15., y + 72., false);
    wait!(110);
    let original = pos!(ids.iter().position(|id| *id == previous_tab).unwrap());
    t.click(original.x.into(), original.y.into());
    wait!(110);
    assert_eq!(selected!(), previous_tab);
    open!(AppCommand::TabStyleLeft);
    shot!("restored");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.activity_sidebar.mode()),
        sidebar_activity::Mode::Session
    );
    assert!(pos!(0).y < pos!(1).y && pos!(2).y < pos!(4).y);
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.tab_style = TabStyle::Right;
        cx.notify();
    })
    .unwrap();
    wait!(150);
    let title = pos!(1);
    assert!(title.x > px(1000.));
    t.send(WM_MOUSEMOVE, title.x.into(), title.y.into(), false);
    t.send(WM_LBUTTONDOWN, title.x.into(), title.y.into(), true);
    wait!(90);
    // WorkspaceView passes no dragModel for Activity. This applies
    // both with a muted row and when every tab in the session is visible.
    assert!(inspect!(|v: &mut FugueWorkspace| !v.tab_input.pending()
        && v.close_anchors.frame(ids[3]).is_none()));
    t.send(WM_MOUSEMOVE, title.x.into(), f32::from(title.y) + 12., true);
    wait!(110);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.tab_drag.pressed()));
    t.send(WM_LBUTTONUP, title.x.into(), f32::from(title.y) + 12., false);
    wait!(120);
    view.update_in(cx, |v, _, cx| {
        v.sessions[0].tabs[3].muted = false;
        cx.notify();
    }).unwrap();
    wait!(180);
    assert!(inspect!(|v: &mut FugueWorkspace| v.close_anchors.frame(ids[3]).is_some()
        && v.close_anchors.frame(ids[6]).is_none()));
    let title = pos!(1);
    t.send(WM_MOUSEMOVE, title.x.into(), title.y.into(), false);
    t.send(WM_LBUTTONDOWN, title.x.into(), title.y.into(), true);
    wait!(110);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.tab_input.pending()));
    let next = pos!(2);
    t.send(WM_MOUSEMOVE, next.x.into(), next.y.into(), true);
    wait!(150);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.tab_drag.pressed()));
    t.send(WM_LBUTTONUP, next.x.into(), next.y.into(), false);
    wait!(180);
    assert!(inspect!(|v: &mut FugueWorkspace| !v.tab_drag.pressed()
        && v.sessions[0].tabs.iter().map(|tab| tab.id).eq(ids[..4].iter().copied())));
    t.send(WM_MOUSEMOVE, title.x.into(), title.y.into(), false);
    t.send(WM_LBUTTONDOWN, title.x.into(), title.y.into(), true);
    wait!(100);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.tab_input.pending()));
    open!(AppCommand::ShowActivityByPriority);
    view.update_in(cx, |v, _, cx| {
        v.sessions[0].tabs[3].muted = true;
        cx.notify();
    }).unwrap();
    eprintln!("Filtered drag tested with partial, complete and interrupted session slots");
    t.send(WM_MOUSEMOVE, title.x.into(), f32::from(title.y) + 48., true);
    wait!(90);
    assert!(inspect!(|v: &mut FugueWorkspace| !v.tab_input.pending() && !v.tab_drag.pressed()));
    t.send(WM_LBUTTONUP, title.x.into(), f32::from(title.y) + 48., false);
    t.send(WM_MOUSEMOVE, 552., 402., false);
    shot!("right-zh");
    assert!(pos!(1).x > px(1000.));
    view.update_in(cx, |v, _, cx| {
        let s = &v.sessions[0];
        s.panes[&s.tabs[1].focused_pane]
            .activity
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .phase = Phase::Done;
        cx.notify();
    })
    .unwrap();
    shot!("updated");
    assert!(pos!(1).y > pos!(0).y);
    view.update_in(cx, |v, _, cx| {
        for s in &v.sessions {
            for p in s.panes.values() {
                *p.activity.lock().unwrap() = None;
            }
        }
        cx.notify();
    })
    .unwrap();
    shot!("empty");
    open!(AppCommand::ToggleSidebar);
    open!(AppCommand::ShowActivityBySession);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.prefs.sidebar_visible && v.activity_shown()
    ));
    // Legacy panes report individual processes without a server summary.
    // Idle is explicit for Lint only, and has no priority header of its own.
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications.include_idle_processes = true;
        let s = &v.sessions[0];
        let report = |id: &str, state| (id.to_owned(), fugue_protocol::ProgramStatusRecord {
            id: id.to_owned(),
            state,
            kind: 0,
            progress: -1,
            app: String::new(),
            title: String::new(),
            message: String::new(),
            updated_at_ms: sidebar_activity::now_ms(),
            seen: true,
        });
        *s.panes[&s.tabs[1].focused_pane].reports.lock().unwrap() =
            Some([report("done", 2), report("working", 1)].into());
        *s.panes[&s.tabs[2].focused_pane].reports.lock().unwrap() =
            Some([report("idle", 0)].into());
        cx.notify();
    }).unwrap();
    shot!("explicit-idle");
    assert!((pos!(2).y - pos!(1).y - px(32.)).abs() < px(1.));
    // Session grouping uses ordinary tab captions. Only a priority
    // row already has a subtitle describing why the agent is waiting.
    let question = |cx: &mut gpui::AsyncWindowContext, ask: bool| {
        view.update_in(cx, |v, _, cx| {
            v.prefs.bounces_tab_icons = true;
            v.prefs.motion = if ask { Motion::Natural } else { Motion::Off };
            let s = &v.sessions[0];
            let mut reports = s.panes[&s.tabs[2].focused_pane].reports.lock().unwrap();
            let task = reports.as_mut().unwrap().get_mut("idle").unwrap();
            task.state = if ask { 3 } else { 0 };
            task.message = if ask { "Allow workspace changes?".into() } else { String::new() };
            cx.notify();
        }).unwrap();
    };
    question(cx, true);
    shot!("session-question");
    question(cx, false);
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications.include_idle_processes = false;
        cx.notify();
    }).unwrap();
    shot!("exclude-idle");
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.close_anchors.frame(ids[1]).is_some());
        assert!(v.close_anchors.frame(ids[2]).is_none());
    });
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications.include_idle_processes = true;
        cx.notify();
    }).unwrap();
    open!(AppCommand::ShowActivityByPriority);
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.close_anchors.frame(ids[1]).is_some());
        assert!(v.close_anchors.frame(ids[2]).is_none());
    });
    // The two lines have different remaining widths after reserving the
    // working dots and the age. Both must keep a distinguishing suffix.
    let suffix = |cx: &mut gpui::AsyncWindowContext, tail: &str| {
        view.update_in(cx, |v, _, cx| {
            let session = &mut v.sessions[0];
            session.tabs[1].label = Some(format!("Review workspace localization changes for release {tail}"));
            session.name = format!("Desktop engineering development workspace for release {tail}");
            cx.notify();
        }).unwrap();
    };
    suffix(cx, "MMMMMM");
    shot!("suffix-wide");
    suffix(cx, "iiiiii");
    shot!("suffix-thin");
    open!(AppCommand::TabStyleAbove);
    view.update_in(cx, |v, w, cx| {
        assert!(!v
            .palette_rows("Show Activity by", w, cx)
            .iter()
            .any(|row| matches!(
                row.target,
                palette_results::Target::Command(
                    AppCommand::ShowActivityBySession | AppCommand::ShowActivityByPriority
                )
            )));
        v.sessions = old;
        v.active_session = active;
        v.activity_sidebar = previous;
        v.prefs = prefs;
        v.prefs.save();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!("Activity groups, mute, priority, animation, folding, preview, menu, cross-session selection, filter and empty state passed");
}
