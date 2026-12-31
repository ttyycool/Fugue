//! Check logical shell edits, explicit forwarding and the macOS shortcut groups.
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
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    macro_rules! change {
        ($f:expr) => {{
            view.update_in(cx, |v, w, cx| {
                ($f)(v, w, &mut *cx);
                cx.notify()
            })
            .unwrap();
            wait!(220);
        }};
    }
    // The normal startup reload runs asynchronously. Install fixture
    // bindings only after it has finished replacing the initial map.
    for _ in 0..100 {
        if !inspect!(|v: &FugueWorkspace| v.keymap.loading) {
            break;
        }
        wait!(60);
    }
    assert!(!inspect!(|v: &FugueWorkspace| v.keymap.loading));

    let (pane, mut wire) = TerminalPane::fixture_focus();
    let local = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let (prefs, sessions, active) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.sidebar_visible = true;
            v.prefs.preserve_sidebar_width = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.smooth_terminal_resizing = false;
            v.prefs.motion = Motion::Off;
            v.prefs.blink_ms = 0;
            v.prefs.behavior.copy_on_selection = false;
            v.prefs.shortcuts = Default::default();
            v.prefs.show_key_sequence_hints = false;
            let active = std::mem::replace(&mut v.active_session, local.id);
            let sessions = std::mem::replace(&mut v.sessions, vec![local]);
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (prefs, sessions, active)
        })
        .unwrap();

    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 160., 560., false);
    wait!(440);
    macro_rules! key {
        ($s:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx))
                .unwrap();
            wait!(230);
        }};
    }

    pane.fixture_confirm_size();
    pane.fixture_output(b"\x1b[?1hAgent terminal\r\nPS C:\\Project> ");
    key!("ctrl-backspace");
    key!("ctrl-left");
    key!("ctrl-right");
    key!("alt-left");
    key!("alt-right");
    pane.expect_input(&mut wire, &[b"\x15", b"\x01", b"\x05", b"\x1bb", b"\x1bf"]);
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_IME_STARTCOMPOSITION, WM_IME_ENDCOMPOSITION};
    t.send(WM_IME_STARTCOMPOSITION, 0., 0., false);
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "pin", None, w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..3));
    }).unwrap();
    key!("ctrl-left");
    pane.expect_input(&mut wire, &[]);
    t.send(WM_IME_ENDCOMPOSITION, 0., 0., false);
    wait!(100);
    assert!(inspect!(|v: &FugueWorkspace| v.ime_preedit.is_none()));
    key!("ctrl-shift-p");
    key!("ctrl-right");
    key!("alt-left");
    key!("escape");
    pane.expect_input(&mut wire, &[]);
    let path = FuguePreferences::config_path().with_file_name("groups.lua");
    std::fs::write(
        &path,
        r#"
        fugue.bind("ctrl+f7","pane.close")
        fugue.bind("ctrl+left","client.key.forward")
        fugue.bind("alt+right","pane.send_key",{key="up"})
        fugue.bind("ctrl+f8","client.appearance.switch_mode",{mode="dark"})
        fugue.action{name="lightmode", title="Light", run=function()
            fugue.client.queue("client.appearance.switch_mode",{mode="light"})
        end}
        fugue.bind("ctrl+f9","lightmode")
    "#,
    )
    .unwrap();
    let layer = crate::shortcuts::file::Layer::load(&path).unwrap();
    assert_eq!(layer.warning(), None);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.shortcuts =
        crate::shortcuts::Bindings::default().with_file(layer));
    key!("ctrl-left");
    key!("alt-right");
    pane.expect_input(&mut wire, &[b"\x1b[1;5D", b"\x1bOA"]);
    eprintln!("Shell editing verified five PTY frames, IME, palette, raw forwarding and application cursor");
    // Exercise both close paths on a throwaway busy split, leaving the
    // original terminal alive to detect any leaked input or focus loss.
    let (other, mut second) = TerminalPane::fixture_focus();
    // fixture_focus uses a server block, including its activity snapshot.
    let mut activity = BlockActivity::idle(0);
    activity.phase = Phase::Working;
    *other.activity.lock().unwrap() = Some(activity);
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        s.panes.insert(other.id, other.clone());
        let tab = s.active_tab_mut().unwrap();
        tab.split_at(
            pane.id,
            crate::model::Direction::Right,
            other.id,
            uuid::Uuid::new_v4(),
        );
        tab.focus(other.id);
    });
    key!("ctrl-w");
    assert!(inspect!(|v: &FugueWorkspace| v.close_prompt.is_some()
        && v.active_session().unwrap().panes.len() == 2));
    key!("escape");
    other.expect_input(&mut second, &[]);
    key!("ctrl-f7");
    assert!(inspect!(|v: &FugueWorkspace| v.close_prompt.is_none()
        && v.active_session().unwrap().panes.len() == 1
        && v.focused_pane().unwrap().id == pane.id));
    key!("ctrl-shift-u");
    pane.expect_input(&mut wire, &[b"\x15"]);
    tab_input_roundtrip::acknowledge_close(&mut second);
    eprintln!("Verified busy Ctrl+W confirmation, explicit pane.close and disabled update key passthrough");
    key!("ctrl-f8");
    assert!(inspect!(
        |v: &FugueWorkspace| v.prefs.dark_mode && !v.prefs.follow_system
    ));
    assert!(FuguePreferences::load().dark_mode);
    let main = t.hwnd;
    cx.background_executor()
        .spawn(async move { capture(main, "shortcut-groups-scheme-dark") })
        .await;
    key!("ctrl-f9");
    assert!(inspect!(
        |v: &FugueWorkspace| !v.prefs.dark_mode && !v.prefs.follow_system
    ));
    assert!(!FuguePreferences::load().dark_mode);
    cx.background_executor()
        .spawn(async move { capture(main, "shortcut-groups-scheme-light") })
        .await;
    eprintln!("Appearance verified dark binding, queued light mode and disk persistence");
    change!(|v: &mut FugueWorkspace, w, cx| {
        v.prefs.shortcuts = Default::default();
        v.execute_command(AppCommand::ChangeShortcut, w, cx);
    });
    key!("up");
    let actions = inspect!(|v: &FugueWorkspace| v.prefs.shortcuts.matches("", v.prefs.language, true));
    assert!(!actions.iter().any(|a| a.command == AppCommand::ImportThemeFile));
    assert_eq!(inspect!(|v: &FugueWorkspace| v.palette_editor.selected), actions.len() - 1);
    change!(|v: &mut FugueWorkspace, w, cx| {
        v.replace_text_in_range(None, "Import Theme File", w, cx);
    });
    key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::Shortcuts
    ) && !v.palette_editor.busy()
        && v.palette_editor.filter == "Import Theme File"));
    key!("escape");
    key!("escape");
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::None
    )));
    eprintln!("Change Shortcut lists {} recordable commands and skips file-only rows", actions.len());
    change!(|v: &mut FugueWorkspace, _, _| {
        v.overlay = ActiveOverlay::Settings(Some(SettingsTab::Shortcuts));
    });
    wait!(650);
    let h = inspect!(|v: &FugueWorkspace| v.settings_window.unwrap());
    let panel = h.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let hwnd = panel.hwnd;
    macro_rules! shot {
        ($suffix:literal) => {{
            wait!(270);
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("shortcut-groups-", $suffix)) })
                .await;
        }};
    }
    macro_rules! panel_key {
        ($key:literal) => {{
            gpui::AnyWindowHandle::from(h)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx)
                })
                .unwrap();
            wait!(175);
        }};
    }
    change!(|v: &mut FugueWorkspace, _, _| {
        v.search.blur();
        v.settings_editor.focused = true;
        v.settings_editor.insert("Split Pane");
    });
    macro_rules! filter {
        ($value:literal) => {{
            panel_key!("ctrl-a");
            h.update(cx, |v, w, cx| v.replace_text_in_range(None, $value, w, cx))
                .unwrap();
            wait!(200);
            assert_eq!(
                inspect!(|v: &FugueWorkspace| v.settings_editor.filter.clone()),
                $value
            );
        }};
    }
    shot!("split");
    panel_key!("down");
    panel_key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    shot!("record");
    panel_key!("escape");
    assert!(!inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    filter!("Focus Pane");
    shot!("focus");
    filter!("Move Pane");
    shot!("move");
    filter!("Move Tab");
    shot!("tabs");
    filter!("Send Key");
    panel_key!("enter");
    assert!(!inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    shot!("send");
    filter!("Mode");
    shot!("mode");
    filter!("Import Theme File");
    panel_key!("enter");
    assert!(!inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    shot!("import");
    filter!("Switch Appearance Mode");
    shot!("appearance");
    filter!("Resize Pane");
    shot!("resize");
    filter!("Go to Session");
    panel_key!("enter");
    assert!(!inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    shot!("session");
    filter!("Close Pane");
    panel_key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    shot!("close");
    panel_key!("escape");
    filter!("client.update");
    shot!("updates");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
    });
    filter!("导入主题文件");
    panel_key!("enter");
    assert!(!inspect!(|v: &FugueWorkspace| v.settings_editor.busy()));
    shot!("import-zh");
    filter!("空闲时重启");
    shot!("idle");
    filter!("拆分窗格");
    shot!("dark");

    // The sidebar uses the same set of actions as the shortcut editor.
    panel_key!("ctrl-f");
    assert!(inspect!(|v: &FugueWorkspace| v.search.focused));
    h.update(cx, |v, w, cx| {
        v.replace_text_in_range(None, "work open tab", w, cx)
    })
    .unwrap();
    shot!("action-absent");
    assert!(inspect!(|v: &FugueWorkspace| v.settings_page
        == SettingsTab::Search
        && v.search.sidebar().len() == 1));
    std::fs::write(
        &path,
        r#"
        fugue.action{name="work_tab", title="Open Work Tab", run=function() end}
        fugue.bind("cmd+y","work_tab")
        fugue.bind("ctrl+b>t","client.theme.picker")
    "#,
    )
    .unwrap();
    let layer = crate::shortcuts::file::Layer::load(&path).unwrap();
    change!(|v: &mut FugueWorkspace, _, _| {
        let b = crate::shortcuts::Bindings::default().with_file(layer);
        let close = b.lookup("ctrl-w").unwrap();
        v.prefs.shortcuts = b.edited(
            close,
            crate::shortcuts::Edit::Bind(Some(0), "ctrl-j".into()),
        );
    });
    panel_key!("ctrl-w");
    panel_key!("down");
    shot!("action-zh");
    assert!(inspect!(|v: &FugueWorkspace| v.settings_window.is_some()
        && v.search
            .sidebar()
            .iter()
            .any(|(page, _)| *page == SettingsTab::Shortcuts)));
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
    });
    shot!("action-en");
    panel_key!("enter");
    assert!(inspect!(
        |v: &FugueWorkspace| v.settings_page == SettingsTab::Shortcuts
    ));
    panel_key!("ctrl-b");
    panel_key!("escape");
    assert!(inspect!(
        |v: &FugueWorkspace| v.search.query == "work open tab"
    ));
    panel_key!("ctrl-b");
    panel_key!("t");
    assert!(inspect!(
        |v: &FugueWorkspace| v.settings_page == SettingsTab::Themes
    ));
    shot!("action-theme");
    panel_key!("ctrl-j");
    wait!(420);
    assert!(inspect!(|v: &FugueWorkspace| v.settings_window.is_none()
        && v.active_session().unwrap().panes.len() == 1
        && v.focused_pane().unwrap().id == pane.id));
    pane.expect_input(&mut wire, &[]);
    eprintln!("Settings refreshed a Lua title, cancelled and ran its own sequence, and closed only the owned window");
    eprintln!("Shortcut groups checked filter, recording, cancellation, file-only shortcuts and dark localization");
    change!(|v: &mut FugueWorkspace, _, _| v.settings_editor = Default::default());
    view.update_in(cx, |v, _, cx| {
        v.sessions = sessions;
        v.active_session = active;
        v.prefs = prefs;
        v.prefs.save();
        cx.notify()
    })
    .unwrap();
    wait!(220);
}
