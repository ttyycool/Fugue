//! Live configuration reload, callback dispatch and GUI overrides.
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
                .spawn(async move { capture(hwnd, concat!("keymap-", $name)) })
                .await;
        }};
    }
    let path = crate::shortcuts::file::path();
    assert!(path.starts_with(FuguePreferences::config_path().parent().unwrap()));
    assert!(path.starts_with(std::env::temp_dir()) && !path.exists());
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let src = concat!(
        include_str!("../../../docs/examples/keymap-presentation.lua"),
        "\nfugue.bind('ctrl+alt+f9','client.config.reload')\n"
    );
    std::fs::write(&path, src).unwrap();
    let (original, prefs, active, count) = view
        .update_in(cx, |v, w, cx| {
            let old = v.prefs.clone();
            let active = v.active_session;
            let original = v.sessions.clone();
            let mut session = v.active_session().unwrap().clone();
            session.id = Uuid::new_v4();
            session.client = None;
            session.server_session_id = None;
            let count = session.tabs.len();
            v.active_session = session.id;
            v.sessions = vec![session];
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.shortcuts = Default::default();
            v.prefs.show_key_sequence_hints = true;
            v.prefs.motion = Motion::Snappy;
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (original, old, active, count)
        })
        .unwrap();
    wait!(300);
    macro_rules! query {
        ($text:literal) => {{
            key!("ctrl-shift-p");
            view.update_in(cx, |v, w, cx| {
                v.replace_text_in_range(None, $text, w, cx);
                cx.notify();
            })
            .unwrap();
            wait!(320);
        }};
    }
    query!("Reload Config");
    shot!("reload");
    key!("enter");
    wait!(420);
    inspect!(|v: &mut FugueWorkspace| {
        assert!(
            !v.keymap.loading && v.keymap.error.is_none(),
            "{:?}",
            v.keymap.error
        );
        assert_eq!(
            v.prefs.shortcuts.lookup("ctrl-b c").unwrap().command,
            AppCommand::NewTab
        );
    });
    key!("ctrl-b");
    wait!(470);
    assert!(inspect!(|v: &mut FugueWorkspace| v.sequence.is_some()));
    shot!("sequence");
    key!("f12");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.active_session().unwrap().tabs.len()),
        count + 1
    );
    key!("ctrl-r");
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.keymap.modes.len()), 1);
    wait!(380);
    shot!("mode");
    t.left_down(640., 757.);
    shot!("mode-held");
    t.send(WM_MOUSEMOVE, 941., 757., true);
    shot!("mode-out");
    t.left_up(941., 757.);
    wait!(100);
    assert!(inspect!(|v: &mut FugueWorkspace| v.keymap.hint.as_ref().is_some_and(|p| !p.expanded)));
    t.click(640., 757.);
    wait!(260);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .keymap
        .hint
        .as_ref()
        .unwrap()
        .expanded));
    shot!("expanded");
    t.click(640., 745.);
    wait!(300);
    inspect!(|v: &mut FugueWorkspace| {
        let hint = v.keymap.hint.as_ref().unwrap();
        assert!(!hint.expanded);
        let frames = hint.frames.borrow();
        eprintln!("Mode transition frames {:?}", frames);
        assert!(frames.first().unwrap().0 >= Duration::from_millis(300));
        let peak = frames
            .iter()
            .enumerate()
            .max_by(|(_, a), (_, b)| a.1.total_cmp(&b.1))
            .unwrap()
            .0;
        assert!((frames[peak].1 - 438.).abs() <= 1., "mode width {frames:?}");
        assert!(frames.last().unwrap().1 < 250.);
        assert!(
            frames[peak..]
                .windows(2)
                .all(|pair| pair[1].1 <= pair[0].1 + 0.5),
            "width rebounded on collapse: {frames:?}"
        );
        if !crate::config::reduce_motion() {
            for segment in [&frames[..peak], &frames[peak..]] {
                assert!(
                    segment.iter().any(|(_, w)| *w > 175. && *w < 437.),
                    "mode animation skipped: {frames:?}"
                );
            }
        }
    });
    shot!("collapsed");
    key!("ctrl-w");
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.keymap.modes.len()), 1);
    key!("left");
    assert!(inspect!(|v: &mut FugueWorkspace| v.keymap.modes.is_empty()));
    query!("project daily");
    shot!("action");
    key!("enter");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.active_session().unwrap().tabs.len()),
        count + 2
    );
    // The action name, keywords, key spelling and custom title all resolve to
    // the same exact palette target. Never send an editor shortcut to the PTY.
    query!("root/ctrl+y");
    shot!("by-key");
    key!("ctrl-enter");
    assert!(inspect!(|v: &mut FugueWorkspace| v.palette_editor.busy()));
    shot!("record");
    key!("backspace");
    assert!(inspect!(|v: &mut FugueWorkspace| v.palette_editor.busy()
        && v.prefs.shortcuts.configured_for_key("ctrl-y").is_some()));
    key!("ctrl-t");
    shot!("transfer");
    key!("escape");
    assert!(inspect!(
        |v: &mut FugueWorkspace| matches!(&v.overlay,ActiveOverlay::CommandPalette{query,..}if query=="root/ctrl+y")
            && v.prefs.shortcuts.changes() == 0
    ));
    key!("ctrl-enter");
    key!("ctrl-alt-y");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .prefs
        .shortcuts
        .configured_for_key("ctrl-alt-y")
        .is_some()
        && v.prefs.shortcuts.configured_for_key("ctrl-y").is_none()));
    // Escape first clears the restored search, then dismisses the palette.
    key!("escape");
    assert!(inspect!(
        |v: &mut FugueWorkspace| matches!(&v.overlay, ActiveOverlay::CommandPalette {query,..} if query.is_empty())
    ));
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::None
    )));
    key!("ctrl-alt-f9");
    wait!(360);
    inspect!(|v: &mut FugueWorkspace| {
        assert_eq!(v.prefs.shortcuts.changes(), 1);
        assert!(v.prefs.shortcuts.export_lua().contains("cmd+[KeyY]"));
        assert!(v.prefs.shortcuts.configured_for_key("ctrl-alt-y").is_some());
    });
    key!("ctrl-alt-y");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.active_session().unwrap().tabs.len()),
        count + 3
    );
    query!("project daily");
    key!("ctrl-enter");
    shot!("restore");
    key!("enter");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.prefs.shortcuts.changes()),
        0
    );
    // Escape first clears the restored search, then dismisses the palette.
    key!("escape");
    assert!(inspect!(
        |v: &mut FugueWorkspace| matches!(&v.overlay, ActiveOverlay::CommandPalette {query,..} if query.is_empty())
    ));
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::None
    )));
    eprintln!("Configured palette passed key search, conflict cancellation, persistent rebind, dispatch and reset");
    std::fs::write(&path, "fugue.bind(").unwrap();
    key!("ctrl-alt-f9");
    wait!(360);
    view.update_in(cx, |v, _, cx| {
        assert!(v.keymap.error.is_some());
        assert!(v.prefs.shortcuts.lookup("ctrl-b c").is_some());
        v.overlay = ActiveOverlay::Settings(Some(SettingsTab::Shortcuts));
        cx.notify();
    })
    .unwrap();
    wait!(720);
    let h = inspect!(|v: &mut FugueWorkspace| v.settings_window.unwrap());
    let panel = h.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    macro_rules! panel_key {
        ($key:literal) => {{
            gpui::AnyWindowHandle::from(h)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx)
                })
                .unwrap();
            wait!(160);
        }};
    }
    macro_rules! panel_shot {
        ($name:literal) => {{
            wait!(220);
            let hwnd = panel.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("keymap-", $name)) })
                .await;
        }};
    }
    panel_shot!("error");
    panel.click(714., 26.);
    wait!(220);
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    panel_shot!("empty");
    panel_key!("escape");
    let arguments = include_str!("../../../docs/examples/action-arguments.lua")
        .replace("work_tab", "work_indexed")
        .replace("cmd+y", "ctrl+alt+f2")
        .replace("cmd+u", "ctrl+alt+f3");
    std::fs::write(&path, format!("{src}\n{arguments}")).unwrap();
    view.update_in(cx, |v, _, cx| {
        v.reload_keymap(cx);
        v.search.blur();
        v.settings_editor.focused = true;
        v.settings_editor.insert("navigation/");
        cx.notify();
    })
    .unwrap();
    wait!(410);
    assert!(inspect!(|v: &mut FugueWorkspace| v.keymap.error.is_none()));
    panel_shot!("filter");
    panel_key!("ctrl-a");
    h.update(cx, |v, w, cx| {
        v.replace_text_in_range(None, "root/ctrl+k", w, cx)
    })
    .unwrap();
    wait!(210);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.settings_editor.filter.clone()),
        "root/ctrl+k"
    );
    panel_shot!("root");
    macro_rules! filter {
        ($text:literal) => {{
            panel_key!("ctrl-a");
            h.update(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                .unwrap();
            wait!(180);
            assert_eq!(
                inspect!(|v: &mut FugueWorkspace| v.settings_editor.filter.clone()),
                $text
            );
        }};
    }
    filter!("project daily");
    panel.send(WM_MOUSEMOVE, 380., 209., false);
    panel_shot!("configured");
    panel.click(534., 210.);
    wait!(180);
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    panel_shot!("add");
    panel_key!("m");
    panel_shot!("invalid");
    panel_key!("ctrl-alt-y");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .prefs
        .shortcuts
        .configured_for_key("ctrl-alt-y")
        .is_some()));
    panel_shot!("added");
    // Right-click the third binding: Change must target this index.
    panel.right_click(620., 266.);
    wait!(190);
    panel_key!("down");
    panel_shot!("binding-index");
    panel_key!("enter");
    wait!(220);
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    panel_shot!("remove");
    panel.left_down(696., 266.);
    panel.left_up(679., 266.);
    wait!(90);
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()
        && v.prefs.shortcuts.configured_for_key("ctrl-alt-y").is_some()));
    // A bare key never edits an existing Settings binding. Deleting it
    // requires the explicit remove button, even for a configured action.
    panel_key!("backspace");
    panel_key!("delete");
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.settings_editor.busy());
        assert!(v.prefs.shortcuts.configured_for_key("ctrl-alt-y").is_some());
    });
    panel_shot!("delete-hint");
    panel_key!("ctrl-b");
    assert!(inspect!(|v: &mut FugueWorkspace| v.shortcut_alert_visible()));
    panel_shot!("prefix-conflict");
    panel.expect_locked_frame();
    panel.click(300., 75.);
    wait!(130);
    h.update(cx, |v, w, cx| {
        assert!(v.attached_alert_visible);
        v.replace_text_in_range(None, "ignored", w, cx);
    }).unwrap();
    inspect!(|v: &mut FugueWorkspace| {
        assert!(v.shortcut_alert_visible());
        assert_eq!(v.settings_editor.filter, "project daily");
        assert!(v.prefs.shortcuts.lookup("ctrl-b c").is_some());
        assert!(v.prefs.shortcuts.configured_for_key("ctrl-alt-y").is_some());
    });
    panel_key!("escape");
    wait!(90);
    panel.click(620., 266.);
    wait!(170);
    panel.click(696., 266.);
    wait!(190);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .prefs
        .shortcuts
        .configured_for_key("ctrl-alt-y")
        .is_none()
        && v.prefs.shortcuts.changes() == 0));
    filter!("work tab");
    panel_shot!("name");
    filter!("navigation/");
    eprintln!(
        "Configured shortcut controls passed hover, addition, invalid chord, recording and removal"
    );
    view.update_in(cx, |v, _, cx| {
        let b = &v.prefs.shortcuts;
        v.prefs.shortcuts = b.edited(
            b.lookup("ctrl-t").unwrap(),
            crate::shortcuts::Edit::Bind(None, "alt-y".into()),
        );
        assert_eq!(v.prefs.shortcuts.changes(), 1);
        cx.notify();
    })
    .unwrap();
    panel.click(714., 26.);
    wait!(270);
    panel_key!("up");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.settings_editor.selected_option()),
        Some(2)
    );
    panel_shot!("options");
    panel_key!("enter");
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.reset));
    panel_shot!("reset");
    panel.click(60., 150.);
    wait!(120);
    assert!(inspect!(|v: &mut FugueWorkspace| v.shortcut_alert_visible()
        && v.settings_page == SettingsTab::Shortcuts));
    panel_key!("escape");
    wait!(90);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.prefs.shortcuts.changes()),
        1
    );
    // Drag from the toolbar without a second click. The destructive
    // command must still wait for release and its separate confirmation.
    panel.left_down(714., 26.);
    wait!(170);
    panel.send(WM_MOUSEMOVE, 540., 175., true);
    panel_shot!("options-drag");
    inspect!(|v: &mut FugueWorkspace| {
        assert_eq!(v.settings_editor.selected_option(), Some(2));
        assert!(!v.settings_editor.reset);
        assert_eq!(v.prefs.shortcuts.changes(), 1);
    });
    panel.left_up(540., 175.);
    wait!(250);
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.reset));
    panel.click(478., 328.);
    wait!(260);
    inspect!(|v: &mut FugueWorkspace| {
        assert!(!v.settings_editor.busy());
        assert_eq!(v.prefs.shortcuts.changes(), 0);
        assert_eq!(v.prefs.shortcuts.lookup("alt-y"), None);
        assert!(v.prefs.shortcuts.lookup("ctrl-b c").is_some());
    });
    // Check the same unfiltered catalog as the macOS Settings reference.
    let configured = view
        .update_in(cx, |v, _, cx| {
            v.settings_editor = Default::default();
            cx.notify();
            std::mem::take(&mut v.prefs.shortcuts)
        })
        .unwrap();
    panel.send(WM_MOUSEMOVE, 370., 28., false);
    panel_shot!("controls");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    panel_shot!("controls-zh");
    panel.right_click(303., 324.);
    wait!(180);
    panel_key!("up");
    panel_shot!("binding-zh");
    panel_key!("escape");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    wait!(230);
    panel.right_click(705., 535.);
    wait!(180);
    panel_key!("down");
    panel_shot!("binding-edge");
    panel.click(270., 170.);
    wait!(180);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    panel.right_click(303., 324.);
    wait!(180);
    panel_key!("up");
    panel_shot!("binding-add");
    panel_key!("enter");
    panel_key!("ctrl-alt-y");
    inspect!(|v: &mut FugueWorkspace| {
        let b = &v.prefs.shortcuts;
        let action = b.lookup("ctrl-n").unwrap();
        assert_eq!(b.keys(action), ["ctrl-n", "ctrl-alt-y"]);
    });
    panel.right_click(620., 352.);
    wait!(180);
    panel_key!("up");
    panel_key!("enter");
    assert!(inspect!(|v: &mut FugueWorkspace| v.prefs.shortcuts.lookup("ctrl-alt-y").is_none()));
    // Track a single right press across both rows, then take the final
    // release coordinate without an intervening move back to Change.
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
    panel.send(WM_MOUSEMOVE, 303., 324., false);
    panel.send(WM_RBUTTONDOWN, 303., 324., true);
    wait!(180);
    panel.send(WM_MOUSEMOVE, 365., 376., true);
    panel_shot!("binding-drag");
    panel.send(WM_RBUTTONUP, 365., 343., false);
    wait!(220);
    assert!(inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    panel_shot!("changing");
    panel.click(679., 324.);
    wait!(180);
    assert!(!inspect!(|v: &mut FugueWorkspace| v.settings_editor.busy()));
    let window = inspect!(|v: &mut FugueWorkspace| v.prefs.shortcuts.lookup("ctrl-n").unwrap());
    let tab = inspect!(|v: &mut FugueWorkspace| v.prefs.shortcuts.lookup("ctrl-t").unwrap());
    for confirm in [false, true] {
        panel.click(620., 324.);
        wait!(180);
        panel_key!("ctrl-t");
        inspect!(|v: &mut FugueWorkspace| {
            assert!(v.settings_editor.busy());
            assert_eq!(v.prefs.shortcuts.lookup("ctrl-t"), Some(tab));
            assert_eq!(v.prefs.shortcuts.lookup("ctrl-n"), Some(window));
        });
        if confirm {
            panel_key!("enter");
            wait!(90);
        } else {
            panel_shot!("proposal");
            panel_key!("escape");
            panel_shot!("cancelled");
        }
        inspect!(|v: &mut FugueWorkspace| {
            assert!(!v.settings_editor.busy());
            assert_eq!(
                v.prefs.shortcuts.lookup("ctrl-t"),
                Some(if confirm { window } else { tab })
            );
            assert_eq!(
                v.prefs.shortcuts.lookup("ctrl-n"),
                (!confirm).then_some(window)
            );
        });
    }
    panel_shot!("confirmed");
    panel.right_click(620., 324.);
    wait!(180);
    panel_key!("up");
    panel_shot!("binding-reset");
    panel_key!("enter");
    inspect!(|v: &mut FugueWorkspace| {
        let b = &v.prefs.shortcuts;
        assert_eq!(b.lookup("ctrl-n"), Some(window));
        assert_eq!(b.lookup("ctrl-t"), None, "Reset must not rebind another command");
        assert!(!v.settings_editor.busy());
    });
    eprintln!("Shortcut context menu: row and key targets, Add, Change, Reset, outside click and Escape passed");
    view.update_in(cx, |v, _, cx| {
        v.prefs.shortcuts = configured;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    panel_key!("ctrl-w");
    wait!(380);
    // Attach a real frame reader to the focused pane, including the native
    // TranslateMessage / WM_CHAR path for unmodified letters.
    let (pane, mut wire) = TerminalPane::fixture_focus();
    std::fs::write(
        &path,
        r#"
        fugue.mode("keys", { exclusive = true })
        fugue.bind("ctrl+alt+f8","client.mode.enter",{name="keys"})
        fugue.bind("keys/j","pane.send_key",{key="down"})
        fugue.bind("keys/g>g","pane.send_key",{key="ctrl+u"})
        fugue.bind("keys/f","client.mode.enter",{name="through",once=true})
        fugue.bind("keys/ctrl+t","client.key.forward")
        fugue.bind("through/up","client.key.forward")
        fugue.unbind("through/down")
        fugue.action{name="send_back",title="Move Back",run=function()
            fugue.client.queue("pane.send_key",{key="alt+b"})
            return true
        end}
        fugue.bind("ctrl+alt+f7",function(ctx,event)
            fugue.bind("ctrl+alt+f6",function() return fugue.invoke("send_back") end)
            return true
        end)
        fugue.bind("ctrl+alt+f5>down",function(ctx,event)
            if event.keybinding~="down" or #event.prefix~=1 then error("invalid key event") end
            return false
        end)
    "#,
    )
    .unwrap();
    view.update_in(cx, |v, w, cx| {
        let s = v.active_session_mut().unwrap();
        s.tabs = vec![crate::model::TabModel::single(pane.id)];
        s.selected_tab = s.tabs[0].id;
        s.panes = HashMap::from([(pane.id, pane.clone())]);
        v.prefs.blink_ms = 0;
        v.reload_keymap(cx);
        v.focus_handle.focus(w);
        w.activate_window();
        cx.notify();
    })
    .unwrap();
    wait!(420);
    pane.fixture_confirm_size();
    pane.fixture_output(b"\x1b[?1h\x1b[36mTerminal input\x1b[0m\r\nWaiting for a key");
    macro_rules! depth {
        ($d:literal) => {
            inspect!(|v: &mut FugueWorkspace| {
                assert!(v.keymap.error.is_none(), "{:?}", v.keymap.error);
                assert_eq!(v.keymap.modes.len(), $d);
            })
        };
    }
    let letter = |key: u8| unsafe {
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::{MapVirtualKeyW, MAPVK_VK_TO_VSC},
            WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
        };
        let scan = MapVirtualKeyW(key.into(), MAPVK_VK_TO_VSC) as isize;
        let down = 1 | (scan << 16);
        assert_ne!(PostMessageW(t.hwnd as _, WM_KEYDOWN, key.into(), down), 0);
        assert_ne!(
            PostMessageW(t.hwnd as _, WM_KEYUP, key.into(), down | (3 << 30)),
            0
        );
    };
    depth!(0);
    key!("ctrl-alt-f8");
    depth!(1);
    wait!(360);
    shot!("exclusive");
    letter(b'X');
    wait!(160);
    pane.expect_input(&mut wire, &[]);
    letter(b'J');
    wait!(160);
    pane.expect_input(&mut wire, &[b"\x1bOB"]);
    pane.fixture_output(b"\x1b[>3u");
    key!("j");
    pane.expect_input(&mut wire, &[b"\x1b[1;1:1B\x1b[1;1:3B"]);
    pane.fixture_output(b"\x1b[<u");
    key!("ctrl-t");
    pane.expect_input(&mut wire, &[b"\x14"]);
    key!("g");
    wait!(370);
    shot!("prefix");
    key!("escape");
    depth!(1);
    key!("g");
    key!("g");
    pane.expect_input(&mut wire, &[b"\x15"]);
    key!("f");
    depth!(2);
    wait!(390);
    shot!("through");
    key!("down");
    depth!(2);
    pane.expect_input(&mut wire, &[]);
    key!("j");
    depth!(2);
    pane.expect_input(&mut wire, &[b"\x1bOB"]);
    key!("up");
    depth!(1);
    pane.expect_input(&mut wire, &[b"\x1bOA"]);
    key!("escape");
    depth!(0);
    letter(b'X');
    wait!(150);
    pane.expect_input(&mut wire, &[b"x"]);
    // Modified F10 belongs to the TUI, like other modified function keys.
    key!("ctrl-f10");
    key!("shift-f10");
    pane.expect_input(&mut wire, &[b"\x1b[21;5~", b"\x1b[21;2~"]);
    // Repeat a prefix in a mirror. Only the mode itself may follow focus.
    key!("ctrl-alt-f8");
    key!("g");
    assert!(inspect!(|v: &mut FugueWorkspace| v.sequence.is_some()));
    view.update_in(cx, |v, w, cx| v.open_replica(w, cx))
        .unwrap();
    wait!(680);
    let main = cx.window_handle();
    let other = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|w| w.window_id() != main.window_id())
                .find_map(|w| w.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("mode mirror");
    other
        .update(cx, |v, _, _| {
            assert_eq!(v.keymap.modes.len(), 1);
            assert!(v.sequence.is_none());
        })
        .unwrap();
    let handle = gpui::AnyWindowHandle::from(other);
    for stroke in ["g", "escape", "escape"] {
        handle
            .update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse(stroke).unwrap(), cx)
            })
            .unwrap();
        wait!(140);
        if stroke == "g" {
            other
                .update(cx, |v, _, _| assert!(v.sequence.is_some()))
                .unwrap();
        }
    }
    depth!(0);
    pane.expect_input(&mut wire, &[]);
    other
        .update(cx, |v, w, cx| {
            v.execute_command(AppCommand::CloseWindow, w, cx)
        })
        .unwrap();
    wait!(350);
    view.update_in(cx, |v, w, cx| {
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    wait!(320);
    assert!(inspect!(|v: &mut FugueWorkspace| v.sequence.is_none()));
    eprintln!("Mirror preserved modes, cancelled the prefix and sent no stale input");
    key!("ctrl-alt-f7");
    key!("ctrl-alt-f6");
    depth!(0);
    pane.expect_input(&mut wire, &[b"\x1bb"]);
    key!("ctrl-alt-f5");
    key!("down");
    depth!(0);
    pane.expect_input(&mut wire, &[b"\x1bOB"]);
    eprintln!("Mode routing passed native letters, application cursor, nested modes, blocked keys and callback updates");
    std::fs::remove_file(path).unwrap();
    view.update_in(cx, |v, w, cx| {
        v.sessions = original;
        v.active_session = active;
        v.prefs = prefs;
        v.prefs.save();
        v.settings_editor = Default::default();
        v.overlay = ActiveOverlay::None;
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!(
        "Lua reload, modes, key sequences, palette callbacks, recovery and shortcut menu passed"
    );
}
