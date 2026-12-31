//! Exercise checked rows, delayed folder results and nested keyboard navigation.
use super::*;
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
        ($name:expr) => {{
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }

    macro_rules! open {
        ($cmd:expr) => {{
            view.update_in(cx, |v, w, cx| {
                v.execute_command($cmd, w, cx);
                cx.notify();
            })
            .unwrap();
            wait!(290);
        }};
    }
    let base = tempfile::tempdir().unwrap();
    const FOLDERS: usize = 60;
    for n in 1..=FOLDERS {
        std::fs::create_dir(base.path().join(format!("folder{n}"))).unwrap();
    }
    std::fs::create_dir(base.path().join("项目 01")).unwrap();
    let (p, mut wire) = TerminalPane::fixture_focus();
    *p.program_name.lock().unwrap() = "pwsh.exe".into();
    p.fixture_output(b"PS C:\\Project> Ready");
    *p.cwd.lock().unwrap() = base.path().to_string_lossy().into_owned();
    let (sessions, active, prefs) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.notifications.policies[Status::Blocked as usize].tone = Tone::Warning;
            let active = v.active_session;
            let mut session = v.active_session().unwrap().clone();
            session.id = Uuid::new_v4();
            session.name = "regression".into();
            session.client = None;
            session.server_session_id = None;
            session.remote_host_id = None;
            session.collapsed = false;
            let tab = crate::model::TabModel::single(p.id);
            session.selected_tab = tab.id;
            session.tabs = vec![tab];
            session.panes.clear();
            session.panes.insert(p.id, p.clone());
            v.active_session = session.id;
            let old = std::mem::replace(&mut v.sessions, vec![session]);
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs)
        })
        .unwrap();
    wait!(320);
    let clear = |v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None);
    let text = |v: &FugueWorkspace| v.overlay.query_line().unwrap().to_string();
    macro_rules! replace_query {
        ($text:expr) => {{
            key!("ctrl-a");
            view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                .unwrap();
            wait!(185);
        }};
    }

    // Record in the live window while checking all PTY frames up to the first
    // key after dismissal. No editing or recording chord should reach the shell.
    let recording = |v: &FugueWorkspace| v.palette_editor.busy();
    let filter = |v: &FugueWorkspace| v.palette_editor.filter.clone();
    let choice = |v: &FugueWorkspace| v.palette_editor.selected;
    let binding = |v: &FugueWorkspace| v.prefs.shortcuts.display(AppCommand::NewTab, "");
    open!(AppCommand::OpenCommandPalette);
    // Keep the first button under the pointer while a live refresh changes
    // its command. Even if it changes back, the old press has expired.
    let still_root = |v: &FugueWorkspace| {
        assert!(matches!(&v.overlay,ActiveOverlay::CommandPalette {query, selected:0} if query.is_empty()));
        assert_eq!(v.active_session().unwrap().tabs.len(),1);
    };
    t.send(WM_MOUSEMOVE, 560., 160., false);
    wait!(130);
    // Keep the palette open as terminal output changes underneath it.
    // Two bands expose channel swaps and distinguish local blur from a
    // single tint taken from the whole window.
    for (name, dark, reversed) in [
        ("palette-material-light", false, false),
        ("palette-material-reversed", false, true),
        ("palette-material-dark", true, true),
        ("palette-material-clear", false, false),
    ] {
        let mut output = String::from("\x1b[0m\x1b[2J\x1b[H");
        if name.ends_with("clear") {
            output.push_str("PS C:\\Project> Ready");
        } else {
            for row in 1..=30 {
                let color = if (row <= 10) ^ reversed { "235;35;55" } else { "20;65;225" };
                output.push_str(&format!("\x1b[{row};1H\x1b[48;2;{color}m\x1b[2K"));
            }
            output.push_str("\x1b[0m\x1b[H");
        }
        p.fixture_output(output.as_bytes());
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = dark;
            still_root(v);
            cx.notify();
        }).unwrap();
        wait!(260);
        shot!(name);
    }
    println!("Palette material: live light, swapped background, dark and cleared terminal");
    let count_rows = |label: &str, long: bool| {
        let (total, visible) = palette_results::ROW_COUNTS.get();
        if total == 0 {
            println!("Palette rows {label}: eager");
        } else {
            println!("Palette rows {label}: {visible} visible of {total} deferred");
        }
        if long {
            assert!(total > 40 && (1..=16).contains(&visible), "{label} {total} {visible}");
        } else {
            assert_eq!((total, visible), (0, 0));
        }
    };
    count_rows("root", true);
    shot!("palette-press-idle");
    t.send(WM_LBUTTONDOWN, 560., 160., true);
    wait!(150);
    shot!("palette-press-held");
    t.send(WM_MOUSEMOVE, 560., 181., true);
    wait!(150);
    shot!("palette-press-out");
    t.send(WM_MOUSEMOVE, 560., 160., true);
    wait!(150);
    shot!("palette-press-return");
    t.send(WM_LBUTTONUP, 560., 181., false);
    wait!(140);
    inspect!(still_root);
    // A native cancellation and a delayed release can reach GPUI in the
    // same turn. The row must not run, even before the next redraw.
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        t.send(WM_MOUSEMOVE, 560., 160., false);
        t.send(WM_LBUTTONDOWN, 560., 160., true);
        wait!(100);
        inspect!(|v: &FugueWorkspace| assert!(v.palette_transition.holding(0)));
        assert_ne!(unsafe { PostMessageW(t.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        t.send(WM_LBUTTONUP, 560., 160., false);
        wait!(120);
        inspect!(still_root);
        inspect!(|v: &FugueWorkspace| assert!(!v.palette_transition.holding(0)));
    }
    // Leave the pressed row behind while scrolling all the way down.
    // The replacement under the stationary pointer must not run on release.
    t.send(WM_MOUSEMOVE, 560., 160., false);
    t.send(WM_LBUTTONDOWN, 560., 160., true);
    wait!(100);
    view.update_in(cx, |v,_,cx| {
        assert!(v.palette_transition.holding(0));
        v.menu_scroll.scroll_to_bottom();
        cx.notify();
    }).unwrap();
    wait!(175);
    shot!("palette-scroll-held");
    t.send(WM_LBUTTONUP, 560., 160., false);
    wait!(145);
    inspect!(still_root);
    view.update_in(cx, |v,_,cx| {
        assert!(!v.palette_transition.holding(0));
        assert!(v.menu_scroll.offset().y < px(-500.));
        v.menu_scroll.set_offset(gpui::point(px(0.), px(0.)));
        cx.notify();
    }).unwrap();
    wait!(180);
    shot!("palette-scroll-return");
    count_rows("returned", true);
    // Invalidate the down synchronously, even when two editor changes
    // restore the same text and same row identity before a single redraw.
    t.send(WM_MOUSEMOVE, 560., 160., false);
    t.send(WM_LBUTTONDOWN, 560., 160., true);
    wait!(140);
    view.update_in(cx, |v, _, cx| {
        assert!(v.palette_transition.holding(0));
        v.insert_committed_text("zzqx");
        assert!(!v.palette_transition.holding(0));
        v.palette_query.focus("zzqx", true);
        v.insert_committed_text("");
        assert!(matches!(&v.overlay, ActiveOverlay::CommandPalette { query, .. } if query.is_empty()));
        cx.notify();
    }).unwrap();
    t.send(WM_LBUTTONUP, 560., 160., false);
    wait!(180);
    inspect!(still_root);
    eprintln!("Palette query round trip cancelled the active press before repaint");
    for restore in [false, true] {
        t.send(WM_MOUSEMOVE, 560., 160., false);
        t.send(WM_LBUTTONDOWN, 560., 160., true);
        wait!(140);
        view.update_in(cx, |v,w,cx| {
            assert!(v.prefs.pinned_palette_commands.is_empty());
            v.prefs.pinned_palette_commands = vec!["newTab".into()];
            assert_eq!(v.palette_rows("",w,cx)[0].target, palette_results::Target::Command(AppCommand::NewTab));
            cx.notify();
        }).unwrap();
        wait!(180);
        if restore {
            view.update_in(cx, |v,_,cx| {
                v.prefs.pinned_palette_commands.clear();
                cx.notify();
            }).unwrap();
            wait!(140);
        } else {
            shot!("palette-press-replaced");
        }
        t.send(WM_LBUTTONUP, 560., 160., false);
        wait!(160);
        inspect!(still_root);
        view.update_in(cx, |v,_,cx| {
            v.prefs.pinned_palette_commands.clear();
            cx.notify();
        }).unwrap();
        wait!(150);
    }
    t.send(WM_MOUSEMOVE, 620., 360., false);
    wait!(140);
    eprintln!("Palette press: drag out, return, cancel, row replacement and restoration passed");
    replace_query!("New Tab");
    key!("ctrl-enter");
    assert!(inspect!(recording));
    shot!("binding-direct");
    key!("escape");
    assert!(inspect!(
        |v: &FugueWorkspace| matches!(&v.overlay,ActiveOverlay::CommandPalette{query,selected:0} if query=="New Tab")
    ));
    shot!("binding-return");
    key!("escape");
    key!("escape");
    assert!(inspect!(clear));
    open!(AppCommand::ChangeShortcut);
    let count =
        inspect!(|v: &FugueWorkspace| v.prefs.shortcuts.matches("", v.prefs.language, true).len());
    key!("up");
    assert_eq!(inspect!(choice), count - 1);
    assert!(inspect!(|v: &FugueWorkspace| v.menu_scroll.offset().y) < px(-300.));
    count_rows("shortcut end", true);
    shot!("binding-end");
    key!("down");
    assert_eq!(inspect!(choice), 0);
    t.send(WM_MOUSEMOVE, 555., 222., false);
    wait!(155);
    assert_eq!(inspect!(choice), 2);
    shot!("binding-hover");
    key!("down");
    assert_eq!(inspect!(choice), 3);
    key!("enter");
    assert!(inspect!(recording));
    key!("escape");
    assert_eq!(inspect!(choice), 3);
    replace_query!("New Tab");
    key!("home");
    key!("shift-end");
    shot!("binding-selected");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "测试", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
    })
    .unwrap();
    key!("enter");
    assert!(!inspect!(recording));
    assert_eq!(inspect!(filter), "New Tab");
    shot!("binding-ime");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "测试", w, cx))
        .unwrap();
    wait!(180);
    assert_eq!(inspect!(filter), "测试");
    key!("enter");
    assert!(!inspect!(recording));
    shot!("binding-empty");
    key!("ctrl-z");
    assert_eq!(inspect!(filter), "New Tab");
    key!("enter");
    assert!(inspect!(recording));
    key!("x");
    assert!(inspect!(recording));
    shot!("binding-invalid");
    key!("ctrl-alt-shift-y");
    assert!(!inspect!(recording));
    assert_eq!(inspect!(filter), "New Tab");
    assert_eq!(inspect!(binding), "Ctrl+Alt+Shift+Y");
    assert_eq!(
        FuguePreferences::load()
            .shortcuts
            .display(AppCommand::NewTab, ""),
        "Ctrl+Alt+Shift+Y"
    );
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.palette_query.selected(&v.palette_editor.filter)),
        7..7
    );
    shot!("binding-custom");
    key!("enter");
    shot!("binding-reset");
    key!("up");
    shot!("binding-cancel");
    key!("enter");
    assert_eq!(inspect!(binding), "Ctrl+Alt+Shift+Y");
    key!("enter");
    key!("enter");
    assert_eq!(inspect!(binding), "Ctrl+T");
    assert_eq!(
        FuguePreferences::load()
            .shortcuts
            .display(AppCommand::NewTab, ""),
        "Ctrl+T"
    );
    key!("escape");
    key!("escape");
    assert!(inspect!(clear));
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    open!(AppCommand::ChangeShortcut);
    replace_query!("新建标签页");
    shot!("binding-zh");
    t.click(552., 165.);
    wait!(220);
    assert!(inspect!(recording));
    shot!("binding-zh-record");
    key!("escape");
    assert_eq!(inspect!(filter), "新建标签页");
    key!("escape");
    assert!(inspect!(filter).is_empty());
    key!("escape");
    assert!(inspect!(clear));
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    key!("h");
    p.expect_input(&mut wire, &[b"h"]);
    t.send(WM_MOUSEMOVE, 620., 360., false);
    wait!(100);
    eprintln!("Shortcuts: direct recording, list wrap, hover, marked text, undo, custom binding, reset, cancel and PTY routing passed");
    let selection = |v: &FugueWorkspace| match &v.overlay {
        ActiveOverlay::Value { selected, .. } => *selected,
        ActiveOverlay::Choices(c) => c.selected,
        _ => panic!("expected an open preference page"),
    };

    open!(AppCommand::GoToDirectory);
    let seed = inspect!(text);
    assert!(seed.ends_with('\\'));
    key!("up");
    assert_eq!(inspect!(selection), FOLDERS + 1);
    count_rows("directory end", true);
    assert!(inspect!(|v: &FugueWorkspace| v.menu_scroll.offset().y) < px(-100.));
    shot!("picker-folder-end");
    key!("down");
    assert_eq!(inspect!(selection), 0);
    assert!(inspect!(|v: &FugueWorkspace| v.menu_scroll.offset().y) >= px(-4.));
    // Queue a completion before the first scan can return, with the list still empty.
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "folder1", w, cx);
        v.choices_key(&gpui::Keystroke::parse("tab").unwrap(), w, cx);
    })
    .unwrap();
    wait!(350);
    assert!(inspect!(text).ends_with("folder1\\"));
    key!("ctrl-z");
    assert!(inspect!(text).ends_with("folder1"));
    // A stale completion must not replace a later edit, even during one event loop turn.
    view.update_in(cx, |v, w, cx| {
        v.choices_key(&gpui::Keystroke::parse("tab").unwrap(), w, cx);
        v.replace_text_in_range(
            Some(0..v.overlay.query_line().unwrap().encode_utf16().count()),
            "folder",
            w,
            cx,
        );
        v.choices_key(&gpui::Keystroke::parse("tab").unwrap(), w, cx);
        v.replace_text_in_range(Some(0..6), "does-not-exist-here", w, cx);
    })
    .unwrap();
    wait!(310);
    key!("enter");
    shot!("picker-folder-empty");
    assert_eq!(inspect!(text), "does-not-exist-here");
    key!("escape");
    assert_eq!(inspect!(text), "");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "项目", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
    })
    .unwrap();
    wait!(210);
    shot!("picker-folder-ime");
    key!("tab");
    assert_eq!(inspect!(text), "");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        assert_eq!(
            v.text_for_range(0..2, &mut None, w, cx).as_deref(),
            Some("项目")
        );
    })
    .unwrap();
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "项目", w, cx))
        .unwrap();
    key!("tab");
    assert!(inspect!(text).ends_with("项目 01\\"));
    key!("escape");
    key!("escape");
    assert!(inspect!(clear));

    open!(AppCommand::ChangeStatus(Status::Blocked));
    let enabled = |v: &FugueWorkspace| v.prefs.notifications.policy(Status::Blocked).enabled;
    let before = inspect!(enabled);
    key!("tab");
    assert_eq!(inspect!(enabled), before);
    key!("up");
    assert_eq!(inspect!(selection), 5);
    key!("enter");
    assert_eq!(inspect!(selection), 1);
    shot!("picker-sound");
    key!("escape");
    assert_eq!(inspect!(selection), 5);
    shot!("picker-sound-parent");
    key!("escape");
    assert!(inspect!(clear));

    open!(AppCommand::ChangeTheme);
    let current = inspect!(selection);
    assert!(current > 0);
    shot!("palette-theme-page");
    replace_query!("Postcard");
    assert_eq!(inspect!(selection), 0);
    count_rows("filtered theme", false);
    shot!("picker-theme-filter");
    replace_query!("no-such-theme-xyz");
    key!("enter");
    assert_eq!(inspect!(text), "no-such-theme-xyz");
    shot!("picker-theme-empty");
    key!("escape");
    key!("escape");
    assert!(inspect!(clear));
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    open!(AppCommand::ChangeTheme);
    assert_eq!(inspect!(selection), 0);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.menu_scroll.offset().y),
        px(-4.)
    );
    shot!("theme-page-dark");
    key!("up");
    assert!(inspect!(selection) > 14);
    count_rows("theme end", FugueWorkspace::matching_themes(&[], true, "").len() > 40);
    shot!("picker-theme-end");
    key!("down");
    assert_eq!(inspect!(selection), 0);
    key!("escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_theme_id = FugueWorkspace::matching_themes(&[], true, "")
            .last()
            .unwrap()
            .id
            .clone();
        cx.notify();
    })
    .unwrap();
    open!(AppCommand::ChangeTheme);
    assert!(inspect!(selection) > 14);
    assert!(inspect!(|v: &FugueWorkspace| v.menu_scroll.offset().y) < px(-40.));
    shot!("picker-theme-saved");
    key!("escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_theme_id = "merino-dark".into();
        cx.notify();
    })
    .unwrap();
    open!(AppCommand::ChangeThemeFor(false));
    assert_eq!(inspect!(selection), current);
    replace_query!("merino");
    key!("enter");
    assert!(inspect!(clear));
    let saved = FuguePreferences::load();
    assert_eq!(saved.light_theme_id, "merino-light");
    assert_eq!(saved.dark_theme_id, "merino-dark");
    key!("m");
    p.expect_input(&mut wire, &[b"m"]);

    // Hold the normal ease-out at a reproducible time for pixel comparisons.
    // The real-time opening and closing curves are sampled in visual_values.
    view.update_in(cx, |v, _, cx| {
        v.prefs.follow_system = false;
        v.prefs.dark_mode = false;
        v.prefs.light_theme_id = "lavender-postcard".into();
        v.prefs.motion = crate::config::Motion::Natural;
        v.palette_transition.fixture_open_at = Some(Duration::from_millis(30));
        v.palette_transition.fixture_close_at = Some(Duration::from_millis(30));
        cx.notify();
    })
    .unwrap();
    let amount = |v: &FugueWorkspace| v.palette_transition.progress();
    macro_rules! closed {
        ($shot:literal) => {{
            assert!(inspect!(clear));
            assert!((0.68..0.71).contains(&inspect!(amount)));
            shot!($shot);
        }};
    }
    open!(AppCommand::OpenCommandPalette);
    // Wrap while the palette is small. Without rebasing the scroll offset
    // the last item drifts out of the list as the opening animation settles.
    key!("up");
    let mut logical_bottom = None;
    for (ms, name) in [(30, "fade-root-30"), (75, "fade-root-75"), (150, "fade-root-open")] {
        view.update_in(cx, |v,_,cx| {
            v.palette_transition.fixture_open_at = Some(Duration::from_millis(ms));
            cx.notify();
        }).unwrap();
        wait!(135);
        let (index, scale, bottom, edge) = view.update_in(cx,|v,_,_| {
            let ActiveOverlay::CommandPalette { selected, .. } = &v.overlay else { panic!("palette") };
            let handle = &v.menu_scroll;
            let row = handle.bounds_for_item(*selected).unwrap();
            assert!(handle.bounds_for_item(*selected + 1).is_none());
            let scale = 0.98 + 0.02 * v.palette_transition.progress();
            (*selected, scale, f32::from(row.bottom()+handle.offset().y), f32::from(handle.bounds().bottom()))
        }).unwrap();
        println!("Palette opening {ms} ms, row {index}, scale {scale:.5}, bottom {bottom:.2}, clip {edge:.2}");
        assert!((edge - bottom - 4. * scale).abs() < 1.1);
        let start = *logical_bottom.get_or_insert(bottom/scale);
        assert!((bottom/scale - start).abs() < 2.);
        cx.background_executor().spawn(async move {capture(t.hwnd,name)}).await;
    }
    view.update_in(cx, |v,_,_| v.palette_transition.fixture_open_at = None).unwrap();
    key!("escape");
    closed!("fade-root-close");
    key!("j");
    p.expect_input(&mut wire, &[b"j"]);

    open!(AppCommand::GoToDirectory);
    key!("up");
    shot!("fade-directory-open");
    t.click(372., 355.);
    wait!(200);
    closed!("fade-directory-close");
    key!("k");
    p.expect_input(&mut wire, &[b"k"]);

    open!(AppCommand::ChangeThemeFor(true));
    key!("up");
    shot!("fade-theme-open");
    key!("escape");
    closed!("fade-theme-close");
    open!(AppCommand::OpenCommandPalette);
    replace_query!("WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii");
    shot!("fade-query-open");
    t.click(372., 355.);
    wait!(200);
    closed!("fade-query-close");

    let previous_hosts = view
        .update_in(cx, |v, _, cx| {
            let old = std::mem::take(&mut v.remote_hosts);
            for n in 1..=24 {
                let addr = format!("https://edit-{n}.example.org");
                v.remote_hosts.push(RemoteHostRuntime {
                    record: RemoteHostRecord {
                        id: Uuid::new_v4(),
                        label: format!("Studio {n}"),
                        kind: ParsedRemoteAddress::parse(&addr).unwrap().kind,
                        address: addr,
                        token: None,
                    },
                    status: RemoteHostStatus::Disconnected("Offline".into()),
                    client: None,
                });
            }
            cx.notify();
            old
        })
        .unwrap();
    open!(AppCommand::EditRemoteHost);
    key!("up");
    let host_selection = |v: &FugueWorkspace| match &v.overlay {
        ActiveOverlay::Hosts(page) => page.selected,
        _ => panic!("missing host picker"),
    };
    assert_eq!(inspect!(host_selection), 23);
    key!("down");
    assert_eq!(inspect!(host_selection), 0);
    key!("up");
    assert_eq!(inspect!(host_selection), 23);
    shot!("fade-host-open");
    key!("escape");
    closed!("fade-host-close");
    open!(AppCommand::EditRemoteHost);
    replace_query!("Studio 23");
    key!("left");
    key!("backspace");
    assert_eq!(inspect!(text), "Studio 3");
    key!("ctrl-z");
    assert_eq!(inspect!(text), "Studio 23");
    key!("ctrl-shift-z");
    assert_eq!(inspect!(text), "Studio 3");
    key!("end");
    key!("shift-left");
    shot!("host-field-selected");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "中文", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(7..9));
    })
    .unwrap();
    key!("enter");
    assert_eq!(inspect!(text), "Studio 3");
    shot!("host-field-ime");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "中文", w, cx))
        .unwrap();
    wait!(180);
    assert_eq!(inspect!(text), "Studio 中文");
    shot!("host-field-empty");
    key!("escape");
    key!("escape");
    assert!(inspect!(clear));
    // A host row activates on release inside the row. Pressing and dragging
    // away must not enter the nested page or initiate a connection.
    open!(AppCommand::NewSessionOnHost);
    replace_query!("add");
    let on_session_page = |v: &FugueWorkspace| matches!(&v.overlay, ActiveOverlay::Hosts(page) if page.kind==host_palette::Kind::Session);
    t.send(WM_MOUSEMOVE, 558., 169., false);
    t.send(WM_LBUTTONDOWN, 558., 169., true);
    wait!(140);
    assert!(inspect!(on_session_page));
    shot!("host-field-press");
    t.send(WM_MOUSEMOVE, 558., 110., true);
    t.send(WM_LBUTTONUP, 558., 110., false);
    wait!(180);
    assert!(inspect!(on_session_page));
    t.click(558., 169.);
    wait!(240);
    assert!(inspect!(
        |v: &FugueWorkspace| matches!(&v.overlay,ActiveOverlay::Hosts(page) if page.kind==host_palette::Kind::Add)
    ));
    assert_eq!(inspect!(text), "");

    replace_query!("https://demo.example.org/mobile?token=fixture");
    assert_eq!(inspect!(text), "https://demo.example.org");
    key!("ctrl-z");
    assert_eq!(inspect!(text), "");
    key!("ctrl-shift-z");
    assert_eq!(inspect!(text), "https://demo.example.org");
    key!("home");
    for _ in 0..8 {
        key!("right");
    }
    for _ in 0..4 {
        key!("shift-right");
    }
    shot!("host-field-address");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "studio", w, cx)
    })
    .unwrap();
    wait!(190);
    assert_eq!(inspect!(text), "https://studio.example.org");
    // Hold a fixture connection open. Escape must invalidate the attempt
    // before any host write, terminal creation or change of selection.
    key!("escape");
    let stalled = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    stalled.set_nonblocking(true).unwrap();
    let address = format!("http://{}", stalled.local_addr().unwrap());
    let state = |v: &FugueWorkspace| (v.active_session, v.sessions.len(), v.remote_hosts.len());
    let before = inspect!(state);
    replace_query!(&address);
    key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Hosts(page) if page.pending.is_some())));
    key!("escape");
    drop(stalled);
    wait!(280);
    assert_eq!(inspect!(state), before);
    assert!(!inspect!(|v: &FugueWorkspace| matches!(&v.overlay, ActiveOverlay::Hosts(_))));
    assert!(inspect!(clear));
    key!("u");
    p.expect_input(&mut wire, &[b"u"]);
    view.update_in(cx, |v, _, cx| {
        v.palette_transition.fixture_close_at = None;
        v.remote_hosts = previous_hosts;
        cx.notify();
    })
    .unwrap();
    wait!(250);
    assert_eq!(inspect!(amount), 0.);
    view.update_in(cx, |v, w, cx| {
        v.prefs = prefs;
        v.prefs.save();
        v.sessions = sessions;
        v.active_session = active;
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    wait!(230);
    eprintln!("Verified folder navigation, queued completion, marked text, sound parent, theme filtering and focus");
}
