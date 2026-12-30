//! Native hit testing, hold gestures and menu navigation in an isolated dev window.
use super::*;
use crate::config::{PaneButton, TabButton};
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
            let name = format!("toolbar-{}", $name);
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
    macro_rules! count {
        () => {
            inspect!(|v: &FugueWorkspace| v.active_session().unwrap().tabs.len())
        };
    }
    macro_rules! menu {
        () => {
            inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::TabMenu(_)))
        };
    }
    let (prefs, old, width) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.prefs.blink_ms = 0;
            v.prefs.show_pane_headers = true;
            v.prefs.hidden_tab_buttons.clear();
            v.prefs.hidden_pane_buttons.clear();
            let s = v.active_session_mut().unwrap();
            let old = s.clone();
            s.client = None;
            s.server_session_id = None;
            s.name = "Project".into();
            cx.notify();
            (prefs, old, f32::from(w.viewport_size().width))
        })
        .unwrap();
    wait!(330);
    let initial = count!();
    for x in [107., 156., 186., 216.] {
        target.expect_hit(x, 25., false, cx).await;
    }
    shot!("hover");
    wait!(790);
    shot!("tip");
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tips.visible()), Some(AppCommand::NewTab));
    tile_roundtrip::leave_window(target);
    wait!(170);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tips.visible()), None);
    mv(186., 25.);
    wait!(210);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tips.visible()), Some(AppCommand::OpenCommandPalette));
    shot!("tip-warm");
    keys!("escape");
    wait!(760);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.tips.visible()), None);
    shot!("tip-dismissed");
    let cancel = || target.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
    // Use the palette for the longer visual sequence. It has no hold
    // deadline, but shares its press tracking with the New Tab button.
    down(186., 25.);
    shot!("pressed");
    target.send(WM_MOUSEMOVE, 340., 84., true);
    shot!("press-outside");
    target.send(WM_MOUSEMOVE, 186., 25., true);
    shot!("press-return");
    cancel();
    up(186., 25.);
    wait!(175);
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)));
    mv(186., 25.);
    shot!("press-cancel");
    down(216., 25.);
    wait!(80);
    cancel();
    wait!(390);
    assert!(!menu!(), "cancelled press opened a delayed menu");
    up(216., 25.);
    wait!(150);
    assert_eq!(count!(), initial);
    down(216., 25.);
    wait!(80);
    keys!("escape");
    wait!(355);
    up(216., 25.);
    wait!(130);
    assert!(!menu!() && count!() == initial);
    // Cancel after the original press has transferred to the menu.
    // Queue up before the async cancellation has had time to repaint.
    down(216., 25.);
    wait!(480);
    assert!(menu!());
    target.send(WM_MOUSEMOVE, 250., 56., true);
    wait!(120);
    cancel();
    up(250., 56.);
    wait!(225);
    assert!(!menu!() && count!() == initial, "cancelled hold selected a row");
    down(216., 25.);
    wait!(485);
    assert!(menu!());
    keys!("home");
    cancel();
    up(250., 56.);
    wait!(180);
    assert!(menu!() && count!() == initial, "keyboard menu lost ownership");
    keys!("escape");
    wait!(145);
    eprintln!("Toolbar press returned, cancelled before/after dwell and preserved keyboard takeover");
    down(216., 25.);
    wait!(90);
    assert_eq!(count!(), initial);
    assert!(!menu!());
    up(245., 50.);
    wait!(140);
    assert_eq!(count!(), initial);
    down(216., 25.);
    target.send(WM_MOUSEMOVE, 253., 55., true);
    wait!(450);
    up(216., 25.);
    wait!(120);
    assert!(!menu!());
    assert_eq!(count!(), initial);
    down(216., 25.);
    wait!(490);
    assert!(menu!());
    shot!("hold");
    up(216., 25.);
    wait!(120);
    assert!(menu!());
    assert_eq!(count!(), initial);
    keys!("end", "escape");
    assert!(!menu!());
    down(216., 25.);
    wait!(80);
    unsafe {
        use windows_sys::Win32::UI::WindowsAndMessaging::PostMessageW;
        let pos = target.position(216., 25.);
        assert_ne!(PostMessageW(hwnd as _, WM_RBUTTONDOWN, 3, pos), 0);
        assert_ne!(PostMessageW(hwnd as _, WM_RBUTTONUP, 1, pos), 0);
    }
    up(216., 25.);
    wait!(380);
    assert!(!menu!());
    assert_eq!(count!(), initial + 1);
    down(216., 25.);
    wait!(470);
    target.send(WM_MOUSEMOVE, 250., 56., true);
    wait!(150);
    up(250., 56.);
    wait!(380);
    assert!(!menu!());
    assert_eq!(count!(), initial + 2);
    // Cancel a context drag directly over the checked Activity command.
    // Its delayed release must not toggle the preference.
    mv(186., 25.);
    target.send(WM_RBUTTONDOWN, 186., 25., false);
    wait!(175);
    assert!(menu!());
    mv(266., 42.);
    shot!("context-drag");
    cancel();
    target.send(WM_RBUTTONUP, 266., 42., false);
    wait!(180);
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)
        && v.prefs.hidden_tab_buttons.is_empty()));
    shot!("context-cancel");
    right(186., 25.);
    wait!(150);
    assert!(menu!());
    shot!("buttons");
    keys!("home", "enter");
    assert!(inspect!(
        |v: &FugueWorkspace| v.prefs.hidden_tab_buttons == [TabButton::Activity]
    ));
    right(186., 25.);
    wait!(150);
    keys!("home", "down", "enter");
    right(216., 25.);
    wait!(150);
    keys!("end", "enter");
    assert!(inspect!(|v: &FugueWorkspace| v
        .prefs
        .hidden_tab_buttons
        .len()
        == 3));
    mv(590., 350.);
    shot!("hidden");
    right(107., 25.);
    wait!(140);
    // Hover through Customize View and Tab Buttons without keyboard selection.
    mv(232., 195.);
    wait!(290);
    mv(468., 338.);
    wait!(290);
    mv(661., 338.);
    shot!("restore");
    target.click(661., 338.);
    wait!(175);
    assert!(inspect!(|v: &FugueWorkspace| v
        .prefs
        .hidden_tab_buttons
        .len()
        == 2));
    right(80., 520.);
    wait!(170);
    assert!(menu!());
    keys!("end", "right", "end", "right");
    shot!("panes");
    keys!("enter");
    assert!(inspect!(
        |v: &FugueWorkspace| v.prefs.hidden_pane_buttons == [PaneButton::SplitRight]
    ));
    view.update_in(cx, |v, _, cx| {
        v.prefs.hidden_tab_buttons.clear();
        v.prefs.show_pane_headers = false;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify()
    })
    .unwrap();
    wait!(170);
    right(107., 25.);
    wait!(150);
    keys!("end", "right", "end", "right", "enter");
    assert!(menu!());
    shot!("disabled");
    keys!("escape", "escape", "escape");
    for (name, style, compact, size, overflow) in [
        ("standard-227", TabStyle::Left, false, 227., None),
        ("standard-226", TabStyle::Left, false, 226., Some(172.)),
        ("standard-197", TabStyle::Left, false, 197., Some(143.)),
        ("standard-196", TabStyle::Left, false, 196., Some(172.)),
        ("standard-167", TabStyle::Left, false, 167., Some(143.)),
        ("compact-215", TabStyle::Left, true, 215., None),
        ("compact-214", TabStyle::Left, true, 214., Some(164.)),
        ("compact-185", TabStyle::Left, true, 185., Some(135.)),
        ("compact-184", TabStyle::Left, true, 184., Some(164.)),
        ("right", TabStyle::Right, false, 167., None),
        ("above", TabStyle::Above, false, 240., None),
    ] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = style;
            v.prefs.sidebar_width = size;
            v.prefs.pane_style = if compact {
                PaneStyle::Compact
            } else {
                PaneStyle::Comfortable
            };
            v.prefs.show_pane_headers = true;
            v.prefs.hidden_pane_buttons.clear();
            v.prefs.language = Language::English;
            v.prefs.dark_mode = compact;
            cx.notify()
        })
        .unwrap();
        wait!(180);
        let y = if compact { 19. } else { 25. };
        if let Some(x) = overflow {
            target.expect_hit(x, y, false, cx).await;
            target.click(x, y);
            wait!(160);
            assert!(menu!(), "{}", name);
            shot!(name);
            keys!("escape");
        } else {
            let x = match style {
                TabStyle::Left => size - if compact { 20. } else { 24. },
                TabStyle::Right => width - size + 24.,
                TabStyle::Above => width - 23.,
            };
            target.expect_hit(x, y, false, cx).await;
            down(x, y);
            wait!(480);
            up(x, y);
            wait!(110);
            assert!(menu!(), "{}", name);
            shot!(name);
            keys!("escape");
        }
    }
    assert_eq!(count!(), initial + 2);
    right(width - 170., 23.);
    wait!(170);
    assert!(menu!());
    // Change both layout settings through the menu. Reopen from the new
    // sidebar and from the shorter compact titlebar to check the live state.
    keys!("end", "right", "home", "down", "down", "right");
    shot!("styles-tabs");
    keys!("end");
    shot!("styles-tabs-right");
    keys!("enter");
    wait!(240);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.prefs.tab_style), TabStyle::Right);
    right(width - 25., 25.);
    wait!(170);
    keys!("end", "right", "home", "down", "down", "right");
    shot!("styles-sidebar");
    keys!("home", "enter");
    wait!(240);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.prefs.tab_style), TabStyle::Above);
    right(width - 170., 23.);
    wait!(170);
    keys!("end", "right", "home", "down", "down", "down", "right");
    shot!("styles-panes");
    keys!("end", "enter");
    wait!(240);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.prefs.pane_style), PaneStyle::Compact);
    right(width - 170., 20.);
    wait!(170);
    keys!("end", "right", "home", "down", "down", "down", "right");
    shot!("styles-panes-compact");
    keys!("home", "enter");
    wait!(240);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.prefs.pane_style), PaneStyle::Comfortable);
    right(width - 170., 23.);
    wait!(170);
    keys!("end", "right", "home", "down", "right", "end");
    shot!("scheme");
    keys!("enter");
    assert!(inspect!(
        |v: &FugueWorkspace| !v.prefs.follow_system && v.prefs.dark_mode
    ));
    target.click(width - 91., 23.);
    wait!(160);
    assert!(inspect!(|v: &FugueWorkspace| v.activity_shown()));
    shot!("active");
    target.click(width - 91., 23.);
    wait!(160);
    assert!(!inspect!(|v: &FugueWorkspace| v.activity_shown()));
    target.click(width - 57., 23.);
    wait!(190);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::CommandPalette { .. }
    )));
    keys!("escape");
    // A palette dims the workspace below the lights. A single click still
    // reaches the yellow button and dismisses the transient panel.
    keys!("ctrl-shift-p");
    wait!(200);
    let yellow = 46.;
    target.expect_hit(yellow, 23., false, cx).await;
    target.click(yellow, 23.);
    wait!(280);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{IsIconic, ShowWindowAsync, SW_RESTORE};
        assert_ne!(unsafe { IsIconic(hwnd as _) }, 0, "palette intercepted minimize");
        unsafe { ShowWindowAsync(hwnd as _, SW_RESTORE); }
        wait!(430);
        assert_eq!(unsafe { IsIconic(hwnd as _) }, 0);
    }
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)));
    for (name, compact) in [("right-hidden", false), ("compact-right-hidden", true)] {
        view.update_in(cx, |v, w, cx| {
            v.prefs.tab_style = TabStyle::Right;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = if compact {PaneStyle::Compact} else {PaneStyle::Comfortable};
            v.prefs.dark_mode = compact;
            v.execute_command(AppCommand::OpenCommandPalette, w, cx);
            cx.notify()
        }).unwrap();
        wait!(260);
        let (x, y) = if compact { (width - 19., 19.) } else { (width - 25., 25.) };
        assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::CommandPalette { .. })));
        mv(560., 330.);
        shot!(if compact { "compact-right-palette" } else { "right-palette" });
        target.expect_hit(x, y, false, cx).await;
        target.click(x, y);
        wait!(240);
        assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)
            && !v.prefs.sidebar_visible && v.sidebar_fraction == 0.), "sidebar click through palette");
        target.expect_hit(x, y, false, cx).await;
        mv(x - 65., y);
        shot!(name);
        target.click(x, y);
        wait!(250);
        assert!(inspect!(|v: &FugueWorkspace| v.prefs.sidebar_visible && v.sidebar_fraction == 1.));
    }
    eprintln!("Palette clicks reached minimize and both right sidebar toggle sizes");
    // Use identical selected and inactive labels so the path tint can be
    // compared independently of the terminal program and user profile.
    mv(600., 440.);
    let mut wires = Vec::new();
    view.update_in(cx, |v, _, cx| {
        v.prefs.sidebar_visible = true;
        v.prefs.sidebar_width = 240.;
        v.prefs.pane_style = PaneStyle::Comfortable;
        v.prefs.hidden_tab_buttons.clear();
        let s = v.active_session_mut().unwrap();
        s.tabs.clear();
        s.panes.clear();
        for label in [None, None, Some("Project".to_owned()), Some("█".repeat(60))] {
            let (pane, wire) = TerminalPane::fixture_focus();
            wires.push(wire);
            *pane.program_name.lock().unwrap() = "pwsh.exe".into();
            *pane.cwd.lock().unwrap() = r"D:\Projects\Fugue\clients\desktop".into();
            let mut tab = crate::model::TabModel::single(pane.id);
            tab.label = label;
            s.tabs.push(tab);
            s.panes.insert(pane.id, pane);
        }
        s.selected_tab = s.tabs[0].id;
        cx.notify()
    })
    .unwrap();
    for (name, dark, size, style) in [
        ("caption-light", false, None, TabStyle::Left),
        ("caption-dark", true, None, TabStyle::Left),
        ("caption-large", false, Some(15), TabStyle::Left),
        ("caption-above", false, None, TabStyle::Above),
    ] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = style;
            v.prefs.sidebar_text_size = size;
            v.prefs.dark_mode = dark;
            cx.notify()
        })
        .unwrap();
        wait!(165);
        shot!(name);
    }
    // A preference change between mouse down and mouse up must not route
    // the old split action, discard marked text or obscure the first row.
    let pane = view.update_in(cx, |v, w, cx| {
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.sidebar_text_size = None;
        v.prefs.show_pane_headers = true;
        v.prefs.hidden_pane_buttons.clear();
        v.prefs.motion = Motion::Off;
        v.focus_handle.focus(w);
        let pane = v.focused_pane().unwrap();
        pane.fixture_output(b"First terminal row remains visible");
        cx.notify();
        pane
    }).unwrap();
    shot!("header-right");
    let split_x = width - 240. - 114.;
    target.ensure_active(cx).await;
    // Interrupt a Control-click before release, with no further motion.
    target.control_down(150., 25.);
    wait!(170);
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::PaneMenu(_))));
    cancel();
    wait!(180);
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)));
    up(200., 42.);
    wait!(120);
    assert!(inspect!(|v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)));
    // Test the title, native window caption and split control separately.
    // The last press would otherwise split the pane on mouse up.
    let mut expected = None;
    for (x, control) in [(150., false), (150., true), (560., true), (split_x, true)] {
        mv(x, 25.);
        wait!(110);
        if control {
            target.control_click(x, 25.);
        } else {
            target.right_click(x, 25.);
        }
        wait!(160);
        view.update_in(cx, |v, w, _| {
            assert!(w.is_window_active(), "window lost activation during header context click");
            let ActiveOverlay::PaneMenu(menu) = &v.overlay else {
                panic!("header context click at {x} (control={control}) did not open a pane menu");
            };
            let labels = menu.header_labels();
            assert_eq!(labels[0], "Rename Pane…");
            assert_eq!(&labels, expected.get_or_insert_with(|| labels.clone()));
            assert!(v.pane_drag.action.is_none() && !v.pane_drag.pressed());
            assert_eq!(v.focused_pane().unwrap().id, pane.id);
            assert_eq!(v.active_session().unwrap().active_tab().unwrap().pane_ids().len(), 1);
        }).unwrap();
        keys!("escape");
        wait!(150);
    }
    eprintln!("Right and Control clicks matched over pane title, caption and split button");
    mv(split_x, 25.);
    wait!(110);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.pane_drag.button), Some((pane.id, AppCommand::SplitColumns)));
    down(split_x, 25.);
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "pin", Some(3..3), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..3));
        v.execute_command(AppCommand::TogglePaneHeaders, w, cx);
        cx.notify();
    }).unwrap();
    wait!(165);
    up(split_x, 25.);
    wait!(100);
    view.update_in(cx, |v, w, cx| {
        assert!(!v.prefs.show_pane_headers);
        assert_eq!(v.focused_pane().unwrap().id, pane.id);
        assert_eq!(v.active_session().unwrap().active_tab().unwrap().pane_ids().len(), 1);
        assert!(v.pane_drag.header.is_none() && v.pane_drag.button.is_none() && !v.pane_drag.pressed());
        assert_eq!(v.marked_text_range(w, cx), Some(0..3));
        v.replace_text_in_range(None, "拼", w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
        cx.notify();
    }).unwrap();
    pane.expect_input(&mut wires[0], &["拼".as_bytes()]);
    mv(600., 460.);
    for (name, side, visible, compact) in [
        ("header-right-off", TabStyle::Right, true, false),
        ("header-compact-off", TabStyle::Left, false, true),
        ("header-left-off", TabStyle::Left, true, false),
    ] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = side;
            v.prefs.sidebar_visible = visible;
            v.prefs.pane_style = if compact { PaneStyle::Compact } else { PaneStyle::Comfortable };
            cx.notify();
        }).unwrap();
        shot!(name);
        let top = inspect!(|v: &FugueWorkspace| v.pane_metrics[&pane.id].lock().unwrap().origin_y);
        if visible && side == TabStyle::Left {
            assert!(top < 25., "{name}: {top}");
        } else {
            assert!(top >= 35., "{name}: {top}");
            let center = if compact { 19. } else { 25. };
            target.expect_hit(center, center, false, cx).await;
            target.expect_hit(340., center, true, cx).await;
        }
    }
    eprintln!("Header visibility retained composition and rejected a stale split click");
    view.update_in(cx, |v, _, cx| {
        *v.active_session_mut().unwrap() = old;
        v.prefs = prefs;
        v.prefs.save();
        v.overlay = ActiveOverlay::None;
        cx.notify()
    })
    .unwrap();
    wait!(120);
}
