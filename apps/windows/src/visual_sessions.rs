//! Session targeting, disclosure, text focus and group reorder in a real window.
use super::*;

use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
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
    let right = |x, y| {
        for msg in [WM_MOUSEMOVE, WM_RBUTTONDOWN, WM_RBUTTONUP] {
            target.send(msg, x, y, false)
        }
    };
    let down = |x, y| {
        mv(x, y);
        target.send(WM_LBUTTONDOWN, x, y, true);
    };
    let up = |x, y| target.send(WM_LBUTTONUP, x, y, false);
    macro_rules! keys {($($k:literal),+)=>{$(cx.update(|w,cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(),cx)).unwrap();wait!(60);)+};}
    macro_rules! shot {
        ($name:expr) => {{
            wait!(140);
            let name = format!("session-header-{}", $name);
            cx.background_executor()
                .spawn(async move { capture(hwnd, &name) })
                .await;
        }};
    }
    macro_rules! inspect {
        ($body:expr) => {
            view.update_in(cx, |v, _, _| ($body)(v)).unwrap()
        };
    }
    let mut wires = vec![];
    let mut panes = vec![];
    let (old, prefs, active, ids, width) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            let active = v.active_session;
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.prefs.sidebar_width = 240.;
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.blink_ms = 0;
            let mut sessions = vec![];
            for (i, name) in ["Project", "Notes", "Archive"].into_iter().enumerate() {
                let mut s = v.active_session().unwrap().clone();
                s.client = None;
                s.server_session_id = None;
                s.id = Uuid::new_v4();
                s.name = name.into();
                s.tabs.clear();
                s.panes.clear();
                s.collapsed = false;
                if i == 2 {
                    s.remote_host_id = Some(Uuid::new_v4());
                    s.remote_host_name = Some("Studio".into());
                }
                let (p, wire) = TerminalPane::fixture_focus();
                wires.push(wire);
                *p.program_name.lock().unwrap() = "pwsh.exe".into();
                *p.cwd.lock().unwrap() = std::env::current_dir().unwrap().display().to_string();
                let mut tab = crate::model::TabModel::single(p.id);
                tab.label = Some(["Build", "Review", "Logs"][i].into());
                s.selected_tab = tab.id;
                s.tabs.push(tab);
                s.panes.insert(p.id, p.clone());
                panes.push(p);
                sessions.push(s);
            }
            let ids = sessions.iter().map(|s| s.id).collect::<Vec<_>>();
            let old = std::mem::replace(&mut v.sessions, sessions);
            v.active_session = ids[0];
            cx.notify();
            (old, prefs, active, ids, f32::from(w.viewport_size().width))
        })
        .unwrap();
    wait!(350);
    macro_rules! order {
        () => {
            inspect!(|v: &FugueWorkspace| v.sessions.iter().map(|s| s.id).collect::<Vec<_>>())
        };
    }
    macro_rules! second {
        () => {
            inspect!(|v: &FugueWorkspace| v.sessions[1].name.clone())
        };
    }
    macro_rules! point_y {
        ($id:expr) => {
            inspect!(|v: &FugueWorkspace| f32::from(v.close_anchors.frame($id).unwrap().center().y))
        };
    }
    mv(600., 320.);
    shot!("idle");
    assert!((point_y!(ids[0]) - 62.).abs() <= 1.);
    assert!((point_y!(ids[1]) - 126.).abs() <= 1.);
    target.expect_hit(191., 61., false, cx).await;
    shot!("hover");
    let drag = |x, y| target.send(WM_MOUSEMOVE, x, y, true);
    // The gap between the buttons and the lower inset are outside
    // both buttons, but neither one belongs to the reorder handle.
    for (x, y) in [(203., 61.), (191., 73.)] {
        down(x, y);
        drag(x, 125.);
        wait!(95);
        assert!(!inspect!(|v: &FugueWorkspace| v.session_headers.moving()));
        up(x, 125.);
        wait!(80);
        assert_eq!(order!(), ids);
    }
    // A late primary release after capture loss must not create a tab,
    // fold the group, or commit an already lifted card's preview order.
    for (x, lift) in [(191., false), (215., false), (62., true)] {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        down(x, 61.);
        if lift { drag(x, 126.); }
        wait!(110);
        assert_eq!(inspect!(|v: &FugueWorkspace| v.session_headers.moving()), lift);
        assert_ne!(unsafe { PostMessageW(hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        up(x, if lift { 126. } else { 61. });
        wait!(140);
        assert_eq!(order!(), ids);
        assert!(inspect!(|v: &FugueWorkspace| !v.session_headers.moving()
            && !v.sessions[0].collapsed && v.sessions[0].tabs.len() == 1));
    }
    down(191., 61.);
    shot!("plus-held");
    drag(215., 61.);
    shot!("plus-cross");
    up(215., 61.);
    wait!(120);
    assert!(inspect!(
        |v: &FugueWorkspace| !v.sessions[0].collapsed && v.sessions[0].tabs.len() == 1
    ));
    down(215., 61.);
    shot!("fold-held");
    drag(215., 73.);
    shot!("fold-out");
    drag(215., 61.);
    shot!("fold-return");
    up(215., 61.);
    wait!(120);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].collapsed));
    target.click(215., 61.);
    wait!(150);

    // Both names must keep distinguishable suffixes in the same narrow
    // row. Changing just the last digit must not reflow their prefixes.
    mv(600., 320.);
    for (label, digit) in [("long", "0"), ("long-tail", "8")] {
        view.update_in(cx, |v, _, cx| {
            v.sessions[0].name =
                format!("Project deployment and continuous integration stage release-{digit}");
            v.sessions[2].name = format!("归档项目和持续集成流水线-终端{digit}");
            v.sessions[2].remote_host_name =
                Some(format!("Studio production compile machine-{digit}"));
            cx.notify();
        })
        .unwrap();
        shot!(label);
    }
    // Release at the old button while the list is being resized.
    down(191., 61.);
    wait!(90);
    view.update_in(cx, |v, _, cx| {
        v.prefs.sidebar_width = 350.;
        cx.notify();
    })
    .unwrap();
    wait!(200);
    up(191., 61.);
    wait!(120);
    assert!(inspect!(
        |v: &FugueWorkspace| !v.sessions[0].collapsed && v.sessions[0].tabs.len() == 1
    ));
    view.update_in(cx, |v, _, cx| {
        v.prefs.sidebar_width = 240.;
        v.sessions[0].name = "Project".into();
        v.sessions[2].name = "Archive".into();
        v.sessions[2].remote_host_name = Some("Studio".into());
        cx.notify();
    })
    .unwrap();
    wait!(170);
    eprintln!("Session header press, crossing, return, resize and long remote labels passed");
    down(51., 62.);
    wait!(100);
    assert!(!inspect!(|v: &FugueWorkspace| v.sessions[0].collapsed));
    up(51., 62.);
    shot!("folded");
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].collapsed));
    assert!((point_y!(ids[1]) - 94.).abs() <= 1.);
    view.update_in(cx, |v, _, cx| {
        v.filter_query = "Project".into();
        cx.notify()
    })
    .unwrap();
    wait!(190);
    right(80., 62.);
    shot!("filtered");
    keys!("home", "down", "down");
    shot!("skip");
    keys!("escape");
    target.click(215., 61.);
    wait!(165);
    assert!(inspect!(
        |v: &FugueWorkspace| v.filter_query.is_empty() && v.sessions[0].collapsed
    ));
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = crate::config::Motion::Snappy;
        cx.notify()
    })
    .unwrap();
    wait!(160);
    target.click(215., 61.);
    let mut samples = vec![];
    for _ in 0..25 {
        wait!(20);
        samples.push(point_y!(ids[1]));
    }
    assert!(
        samples.iter().any(|&y| y > 94. && y < 126.),
        "expand {samples:?}"
    );
    assert!((samples.last().unwrap() - 126.).abs() <= 1.);
    eprintln!("Header positions while expanding {samples:?}");
    right(82., 62.);
    shot!("first");
    keys!("escape");
    right(82., 190.);
    shot!("remote");
    keys!("escape");
    right(82., 126.);
    shot!("menu");
    keys!("home", "down", "enter");
    shot!("rename");
    assert!(inspect!(
        |v: &FugueWorkspace| matches!(v.overlay,ActiveOverlay::InlineSession{id,..} if id==ids[1])
    ));
    // The field begins at x=22. A click just outside its left edge
    // stays in the editor. Selecting across rows must not reorder them.
    target.click(20., 124.);
    wait!(120);
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::InlineSession { .. })));
    down(100., 124.);
    drag(10., 190.);
    wait!(100);
    assert!(inspect!(|v: &FugueWorkspace| v.palette_query.dragging()
        && v.palette_query.selected("Notes") == (0..5)
        && !v.session_headers.moving()));
    up(300., 190.);
    wait!(100);
    assert!(inspect!(|v: &FugueWorkspace| !v.palette_query.dragging()
        && v.palette_query.selected("Notes").is_empty()));
    assert_eq!(order!(), ids);
    keys!("a", "b", "escape");
    assert_eq!(second!(), "Notes");
    right(82., 126.);
    wait!(180);
    keys!("home", "down", "enter");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "项目", Some(2..2), w, cx)
    })
    .unwrap();
    keys!("enter");
    shot!("ime");
    assert_eq!(second!(), "Notes");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "项目 🦀", w, cx)
    })
    .unwrap();
    keys!("enter");
    assert_eq!(second!(), "项目 🦀");
    assert_eq!(inspect!(|v: &FugueWorkspace| v.active_session), ids[0]);
    for i in 0..3 {
        panes[i].expect_input(&mut wires[i], &[]);
    }
    keys!("x");
    panes[0].expect_input(&mut wires[0], &[b"x"]);
    // Rename borrows the same input line as Find. Cancel, commit and
    // hiding the sidebar must all restore Find with its undo stack intact.
    view.update_in(cx, |v, w, cx| {
        v.open_find(panes[0].id, w);
        v.replace_text_in_range(None, "retained", w, cx);
    })
    .unwrap();
    wait!(120);
    for key in ["escape", "enter", "hide"] {
        right(82., 126.);
        wait!(160);
        keys!("home", "down", "enter");
        assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::InlineSession { .. })));
        if key == "hide" {
            view.update_in(cx, |v, w, cx| {
                v.replace_text_in_range(None, "Hidden draft", w, cx);
                v.prefs.sidebar_visible = false;
                cx.notify();
            })
            .unwrap();
        } else {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
        }
        wait!(110);
        assert!(inspect!(|v: &FugueWorkspace| {
            matches!(&v.overlay, ActiveOverlay::Find { pane, query }
                if *pane == panes[0].id && query == "retained")
                && v.palette_query.can_undo()
                && v.palette_query.selected("retained") == (0..8)
        }));
        if key == "hide" {
            assert_eq!(second!(), "Hidden draft");
            view.update_in(cx, |v, _, cx| {
                v.prefs.sidebar_visible = true;
                cx.notify();
            })
            .unwrap();
            wait!(180);
        }
    }
    keys!("escape");
    right(82., 126.);
    wait!(150);
    keys!("home", "down", "enter", "t", "e", "s", "t");
    target.click(92., 410.);
    wait!(175);
    assert_eq!(second!(), "test");
    right(82., 126.);
    wait!(150);
    keys!("home", "down", "down", "enter");
    assert_eq!(order!(), [ids[1], ids[0], ids[2]]);
    let mut positions = vec![];
    for _ in 0..20 {
        wait!(19);
        positions.push(point_y!(ids[1]));
    }
    assert!(
        positions.iter().any(|&y| y > 62. && y < 126.),
        "reorder {positions:?}"
    );
    assert!((positions.last().unwrap() - 62.).abs() <= 1.);
    eprintln!("Reordering positions {positions:?}");
    shot!("moved");
    // Toggle again while the first animation is still running. The next
    // header must return to its own slot and the background stay inactive.
    target.click(65., 62.);
    wait!(70);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].collapsed));
    target.click(65., 62.);
    wait!(590);
    assert!(inspect!(|v: &FugueWorkspace| !v.sessions[0].collapsed && v.active_session == ids[0]));
    assert!((point_y!(ids[0]) - 126.).abs() <= 1.);
    down(65., 62.);
    drag(68., 63.);
    wait!(100);
    assert!(!inspect!(|v: &FugueWorkspace| v.session_headers.moving()));
    drag(62., 109.);
    shot!("lifted");
    assert!(inspect!(|v: &FugueWorkspace| v.session_headers.moving()));
    drag(62., 110.);
    wait!(18);
    drag(213., 110.);
    shot!("lean-right");
    wait!(625);
    shot!("level");

    // The background group's scrolling question and mute glyph belong
    // to the same rotating card. Change state without releasing the drag.
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.sessions[0].id, ids[1]);
        v.prefs.bounces_tab_icons = true;
        v.prefs.notifications = Default::default();
        let mut question = BlockActivity::idle(0);
        question.phase = Phase::Blocked;
        question.blocked = Some(fugue_protocol::BlockedDetail {
            kind: fugue_protocol::BlockedKind::Question,
            detail: None,
            message: "Review changes in this workspace before continuing the build?".into(),
        });
        *panes[1].activity.lock().unwrap() = Some(question);
        cx.notify();
    }).unwrap();
    wait!(375);
    shot!("question-start");
    wait!(1550);
    drag(213., 110.);
    wait!(18);
    drag(32., 110.);
    shot!("question-lean");
    wait!(660);
    shot!("question-level");
    view.update_in(cx, |v, _, cx| {
        v.sessions[0].tabs[0].muted = true;
        cx.notify();
    }).unwrap();
    wait!(185);
    drag(32., 110.);
    wait!(18);
    drag(213., 110.);
    shot!("muted-lean");
    wait!(660);
    shot!("muted-level");
    // Upright stems expose rotation inside the glyph. Exercise fallback
    // runs and colour emoji without changing capture or taking focus.
    let original = view.update_in(cx, |v, _, cx| {
        let size = v.prefs.sidebar_text_size.replace(16);
        let title = v.sessions[0].tabs[0].label.replace("HTTP 检查 🌐".into());
        cx.notify();
        (size, title)
    }).unwrap();
    wait!(240);
    shot!("mixed-start");
    drag(213., 110.);
    wait!(18);
    drag(32., 110.);
    shot!("mixed-left");
    wait!(660);
    drag(32., 110.);
    wait!(18);
    drag(213., 110.);
    shot!("mixed-right");
    wait!(660);
    shot!("mixed-return");
    view.update_in(cx, |v, _, cx| {
        v.prefs.sidebar_text_size = original.0;
        v.sessions[0].tabs[0].label = original.1;
        v.sessions[0].tabs[0].muted = false;
        *panes[1].activity.lock().unwrap() = None;
        cx.notify();
    }).unwrap();
    keys!("escape");
    assert!(inspect!(|v: &FugueWorkspace| v.session_headers.moving()));
    up(213., 110.);
    wait!(490);
    assert_eq!(order!(), ids);
    // The active group includes a selected tab. Its surface rotates with the card.
    down(170., 62.);
    drag(170., 80.);
    wait!(24);
    drag(24., 80.);
    shot!("lean-left");
    // Screen capture can outlive the 300 ms hold. Measure mouse-up from a
    // fresh swing so the release is independent of GPU readback latency.
    drag(170., 80.);
    wait!(670);
    drag(170., 80.);
    wait!(20);
    drag(24., 80.);
    wait!(100);
    let release = inspect!(|v: &FugueWorkspace| v.session_headers.angle());
    assert!(release < -1., "leftward release angle {release}");
    up(24., 80.);
    let mut angles = Vec::new();
    for _ in 0..27 {
        wait!(18);
        angles.push(inspect!(|v: &FugueWorkspace| v.session_headers.angle()));
    }
    eprintln!("Returning session angles {angles:?}");
    assert!(angles.iter().any(|&a| a < -0.15 && a > -2.85));
    assert!(angles.last().unwrap().abs() < 0.01);
    assert_eq!(order!(), ids);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.active_session), ids[0]);
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.pane_style = PaneStyle::Compact;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(220);
    target.expect_hit(width - 48., 50., false, cx).await;
    mv(width - 49., 50.);
    shot!("right");
    right(width - 118., 177.);
    shot!("remote-dark");
    keys!("escape");
    target.click(width - 49., 114.);
    wait!(520);
    assert!(inspect!(
        |v: &FugueWorkspace| v.active_session == ids[1] && v.sessions[1].tabs.len() == 2
    ));
    shot!("new");
    down(width - 150., 114.);
    drag(width - 150., 126.);
    wait!(20);
    drag(width - 30., 126.);
    shot!("lean-dark");
    up(width - 30., 126.);
    wait!(480);
    assert_eq!(order!(), ids);
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.pane_style = PaneStyle::Comfortable;
        v.prefs.motion = crate::config::Motion::Off;
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    wait!(320);
    let review = inspect!(|v: &FugueWorkspace| v.sessions[1].tabs[0].id);
    let build = inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[0].id);
    let row = |v: &FugueWorkspace, id| f32::from(v.close_anchors.frame(id).unwrap().center().y);
    let y = inspect!(|v: &FugueWorkspace| row(v, review));
    // Escape before the tab has lifted consumes the pending press and
    // must not send an Escape to the newly selected session's terminal.
    down(61., y);
    wait!(70);
    drag(64., y);
    wait!(100);
    view.update_in(cx, |v, _, cx| {
        assert!(!cx.has_active_drag() && !v.tab_drag.pressed());
    }).unwrap();
    keys!("escape");
    drag(167., 62.);
    wait!(90);
    view.update_in(cx, |v, _, cx| {
        assert!(!cx.has_active_drag() && !v.tab_drag.pressed());
    }).unwrap();
    up(167., 62.);
    wait!(100);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[1].tabs[0].id), review);
    panes[1].expect_input(&mut wires[1], &[]);

    // Simulate the server changing the order between the press and lift.
    // Restoring the order cannot revive a gesture from the previous layout.
    down(61., y);
    wait!(80);
    drag(64., y);
    wait!(80);
    for _ in 0..2 {
        view.update_in(cx, |v, _, cx| {
            v.sessions[1].tabs.swap(0, 1);
            cx.notify();
        }).unwrap();
        wait!(120);
    }
    drag(167., 62.);
    wait!(100);
    view.update_in(cx, |v, _, cx| {
        assert!(!cx.has_active_drag() && !v.tab_drag.pressed());
        assert_eq!(v.sessions[1].selected_tab, review);
    }).unwrap();
    up(167., 62.);
    wait!(100);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[1].tabs[0].id), review);

    // A server reorder can move the entire source group without touching
    // its tabs. Even a correction before paint must not revive the drag.
    down(61., y);
    wait!(70);
    drag(67., y);
    wait!(110);
    drag(167., 62.);
    wait!(110);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.tab_drag.destination(ids[0]), Some(0));
        assert!(cx.has_active_drag());
        v.sessions.swap(0, 1);
        assert!(v.tick_tab_drag(cx));
        v.sessions.swap(0, 1);
        assert!(v.lost_tab_source());
        cx.notify();
    }).unwrap();
    shot!("drop-revoked");
    view.update_in(cx, |v, _, cx| {
        assert!(!cx.has_active_drag() && !v.tab_drag.pressed());
        assert_eq!(v.tab_drag.destination(ids[0]), None);
    }).unwrap();
    up(167., 62.);
    wait!(100);
    assert_eq!(order!(), ids);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.sessions[1].tabs[0].id), review);

    // A chord must not finish the reorder. Cancellation, even immediately
    // followed by an up over a different session, must not transfer it.
    down(61., y);
    wait!(70);
    drag(67., y);
    wait!(110);
    drag(167., 62.);
    wait!(110);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            PostMessageW, WM_CANCELMODE, WM_MBUTTONDOWN, WM_MBUTTONUP,
        };
        for (message, mask) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(unsafe { PostMessageW(hwnd as _, message, mask, target.position(167., 62.)) }, 0);
        }
        wait!(95);
        assert!(inspect!(|v: &FugueWorkspace| v.tab_drag.hidden(review)));
        assert_ne!(unsafe { PostMessageW(hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
    }
    up(167., 62.);
    wait!(150);
    view.update_in(cx, |v, _, cx| {
        assert!(!cx.has_active_drag() && !v.tab_drag.pressed());
        assert_eq!(v.sessions[1].tabs[0].id, review);
        assert_eq!(v.sessions[0].tabs.len(), 1);
    }).unwrap();

    down(61., y);
    wait!(70);
    drag(64., y);
    wait!(100);
    assert!(!inspect!(|v: &FugueWorkspace| v.tab_drag.hidden(review)));
    drag(67., y);
    wait!(110);
    assert!(inspect!(|v: &FugueWorkspace| v.tab_drag.hidden(review)));
    drag(167., 62.);
    shot!("drop-first");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.tab_drag.destination(ids[0])),
        Some(0)
    );
    keys!("escape");
    up(167., 62.);
    wait!(160);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[1].tabs[0].id
        == review
        && !v.tab_drag.pressed()));
    // Hold the same destination across a collapsed header's disclosure.
    target.click(70., 62.);
    wait!(200);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].collapsed));
    let y = inspect!(|v: &FugueWorkspace| row(v, review));
    down(60., y);
    drag(68., y);
    wait!(95);
    drag(162., 62.);
    wait!(110);
    assert!(inspect!(
        |v: &FugueWorkspace| v.sessions[0].collapsed && v.tab_drag.destination(ids[0]) == Some(1)
    ));
    wait!(640);
    assert!(!inspect!(|v: &FugueWorkspace| v.sessions[0].collapsed));
    drag(160., 62.);
    shot!("drop-expanded");
    up(160., 62.);
    wait!(260);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[0].id
        == review
        && v.active_session == ids[0]
        && v.sessions[0].selected_tab == review));
    keys!("z");
    panes[1].expect_input(&mut wires[1], &[b"z"]);
    panes[0].expect_input(&mut wires[0], &[]);
    // Swap at the exact midpoint and verify no mutation before mouse-up.
    mv(600., 420.);
    shot!("drop-moved");
    let y = inspect!(|v: &FugueWorkspace| row(v, review));
    down(60., y);
    drag(60., y + 8.);
    wait!(90);
    drag(60., y + 25.);
    shot!("drop-swap");
    assert!(inspect!(
        |v: &FugueWorkspace| v.sessions[0].tabs[0].id == review
    ));
    up(60., y + 25.);
    wait!(180);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[0].id
        == build
        && v.sessions[0].tabs[1].id == review));
    let y = inspect!(|v: &FugueWorkspace| row(v, review));
    down(60., y);
    drag(68., y);
    wait!(100);
    drag(165., 405.);
    shot!("drop-new");
    assert!(inspect!(|v: &FugueWorkspace| v.tab_drag.new_group()));
    up(165., 405.);
    wait!(200);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions.len() == 4
        && v.active_session == v.sessions[3].id
        && v.sessions[3].tabs[0].id == review));
    let y = inspect!(|v: &FugueWorkspace| row(v, review));
    down(60., y);
    drag(67., y);
    wait!(110);
    drag(152., 100.);
    shot!("drop-last");
    up(152., 100.);
    wait!(180);
    assert_eq!(order!(), ids);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[1].id
        == review
        && v.active_session == ids[0]));
    // The remote group belongs to a different backend. Rejecting this
    // drop must return the preview without committing a move or leaving
    // the real label visible behind the returning capsule.
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Natural;
        v.tab_drag.landing_sample = Some(0.080);
        cx.notify();
    }).unwrap();
    wait!(100);
    let y = inspect!(|v: &FugueWorkspace| row(v, review));
    down(61., y);
    drag(67., y);
    wait!(120);
    drag(135., 222.);
    wait!(170);
    assert!(inspect!(|v: &FugueWorkspace| v
        .tab_drag
        .destination(ids[2])
        .is_none()
        && !v.tab_drag.detached()));
    up(135., 222.);
    wait!(140);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.sessions[0].tabs[1].id, review);
        assert!(!v.tab_drag.pressed());
        assert_eq!(v.tab_drag.hidden(review), !crate::config::reduce_motion());
        v.tab_drag.landing_sample = None;
        cx.notify();
    }).unwrap();
    wait!(500);
    assert!(inspect!(|v: &FugueWorkspace| !v.tab_drag.hidden(review)
        && v.tab_drag.preview.is_none() && v.sessions[0].tabs[1].id == review));
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.dark_mode = true;
        v.prefs.motion = crate::config::Motion::Off;
        cx.notify();
    })
    .unwrap();
    wait!(240);
    let mid = |v: &FugueWorkspace, id| f32::from(v.close_anchors.frame(id).unwrap().center().x);
    let x = inspect!(|v: &FugueWorkspace| mid(v, build));
    let right_x = inspect!(|v: &FugueWorkspace| mid(v, review));
    down(x, 23.);
    wait!(95);
    assert!(inspect!(
        |v: &FugueWorkspace| v.sessions[0].selected_tab == build
    ));
    drag(x + 6., 23.);
    wait!(80);
    drag(right_x - 12., 38.);
    shot!("drop-above");
    assert!(!inspect!(|v: &FugueWorkspace| v.tab_drag.detached()));
    drag(right_x, 180.);
    shot!("drop-window");
    assert!(inspect!(|v: &FugueWorkspace| v.tab_drag.detached()));
    keys!("escape");
    up(right_x, 180.);
    wait!(180);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[0].id
        == build
        && !v.tab_drag.pressed()));
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = crate::config::Motion::Natural;
        cx.notify();
    })
    .unwrap();
    wait!(100);
    down(x, 23.);
    drag(x + 12., 23.);
    wait!(100);
    drag(right_x - 75., 23.);
    wait!(120);
    up(right_x - 75., 23.);
    let mut settling = Vec::new();
    for _ in 0..22 {
        wait!(23);
        settling.push(inspect!(|v: &FugueWorkspace| {
            // The actual slot stays put until the lifted view reaches it.
            let frame = v.close_anchors.frame(build).unwrap();
            v.tab_drag.landing_pose(build, 0.).map_or_else(
                || mid(v, build),
                |(origin, _)| f32::from(origin.x + frame.size.width * 0.5),
            )
        }));
    }
    eprintln!("Top tab landing, target {right_x}: {settling:?}");
    if !crate::config::reduce_motion() {
        assert!(settling
            .iter()
            .any(|&pos| pos > right_x - 75. && pos < right_x - 2.));
    }
    assert!((settling.last().unwrap() - right_x).abs() < 1.);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions[0].tabs[1].id
        == build
        && v.sessions[0].selected_tab == build));
    keys!("q");
    panes[0].expect_input(&mut wires[0], &[b"q"]);
    panes[1].expect_input(&mut wires[1], &[]);
    eprintln!("Incompatible session rejected, above strip press, detached card cancellation and reorder verified");
    eprintln!("Tab drag: threshold, Escape, spring-load, insertion, reordering, new session, return and PTY focus passed");
    let incoming = view
        .update_in(cx, |v, _, cx| {
            v.prefs.tab_style = TabStyle::Right;
            v.prefs.pane_style = PaneStyle::Compact;
            v.prefs.motion = crate::config::Motion::Off;
            cx.notify();
            v.sessions[1].tabs[0].id
        })
        .unwrap();
    wait!(280);
    let y = inspect!(|v: &FugueWorkspace| row(v, incoming));
    let middle = inspect!(|v: &FugueWorkspace| (row(v, build) + row(v, review)) / 2.);
    down(width - 80., y);
    drag(width - 90., y);
    wait!(110);
    drag(width - 205., middle);
    shot!("drop-middle");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.tab_drag.destination(ids[0])),
        Some(1)
    );
    up(width - 205., middle);
    wait!(220);
    assert_eq!(order!(), [ids[0], ids[2]]);
    assert!(inspect!(|v: &FugueWorkspace| v.active_session == ids[0]
        && v.sessions[0].selected_tab == incoming
        && v.sessions[0]
            .tabs
            .iter()
            .map(|t| t.id)
            .eq([review, incoming, build])));
    eprintln!("Right sidebar: inserted between two tabs and removed only the emptied source group");

    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.pane_style = PaneStyle::Comfortable;
        v.prefs.motion = crate::config::Motion::Off;
        v.prefs.dark_mode = false;
        for i in 0..15 {
            let mut s = v.sessions[0].clone();
            s.id = Uuid::new_v4();
            s.name = format!("Session {}", i + 4);
            let (p, wire) = TerminalPane::fixture_focus();
            wires.push(wire);
            let tab = crate::model::TabModel::single(p.id);
            s.selected_tab = tab.id;
            s.tabs = vec![tab];
            s.panes.clear();
            s.panes.insert(p.id, p);
            v.sessions.push(s);
        }
        cx.notify();
    })
    .unwrap();
    wait!(230);
    down(60., 62.);
    drag(64., 788.);
    wait!(380);
    let scrolled = inspect!(|v: &FugueWorkspace| f32::from(v.session_headers.scroll.offset().y));
    keys!("escape");
    up(64., 788.);
    wait!(150);
    assert!(
        scrolled < -25.,
        "expected session autoscroll, got {scrolled}"
    );
    assert_ne!(order!()[0], ids[0]);
    assert!(order!().iter().position(|id| *id == ids[0]).unwrap() >= 10);
    eprintln!("Autoscroll moved {scrolled} points, Escape kept the drag active until mouse-up");
    view.update_in(cx, |v, _, cx| {
        v.session_headers = Default::default();
        cx.notify();
    })
    .unwrap();
    host_roundtrip::verify_session_headers(view, cx).await;
    view.update_in(cx, |v, _, cx| {
        v.sessions = old;
        v.prefs = prefs;
        v.active_session = active;
        v.session_headers = Default::default();
        v.overlay = ActiveOverlay::None;
        cx.notify();
    })
    .unwrap();
    wait!(130);
}
