//! Exercise theme commands with a private Ghostty home.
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
        ($name:literal) => {{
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
    use AppCommand::*;
    let saved = view
        .update_in(cx, |v, w, cx| {
            let saved = v.prefs.clone();
            for selected in [false, true] {
                let label = |name| FugueWorkspace::theme_card_label(w, name, selected).0;
                assert_eq!(label("Ivory Gallery"), "Ivory Gallery");
                for name in ["Personal Solarized Theme for Terminal — Dark", "自定义主题 · 海边的日落与夜色 🌙 深色"] {
                    let shown = label(name);
                    let (left, right) = shown.split_once('…').expect("middle truncation");
                    assert!(!left.is_empty() && !right.is_empty());
                    assert!(name.starts_with(left) && name.ends_with(right));
                }
            }
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.motion = Motion::Off;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.custom_themes.clear();
            v.prefs.shortcuts = Default::default();
            v.focus_handle.focus(w);
            cx.notify();
            saved
        })
        .unwrap();
    macro_rules! query {
        ($text:literal) => {{
            open!(OpenCommandPalette);
            view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                .unwrap();
            wait!(280);
        }};
    }
    macro_rules! selected {
        ($mode:expr) => {{
            view.update_in(cx, |v, w, cx| {
                let ActiveOverlay::CommandPalette { query, .. } = &v.overlay else {
                    panic!("palette closed")
                };
                let rows = v.palette_rows(query, w, cx);
                let modes = rows
                    .iter()
                    .filter(|r| {
                        matches!(
                            r.target,
                            palette_results::Target::Command(SetColorScheme(_))
                        )
                    })
                    .collect::<Vec<_>>();
                assert_eq!(modes.len(), 3);
                assert_eq!(
                    modes
                        .iter()
                        .filter(|r| r.checked)
                        .map(|r| r.target)
                        .collect::<Vec<_>>(),
                    vec![palette_results::Target::Command(SetColorScheme($mode))]
                );
            })
            .unwrap();
        }};
    }
    macro_rules! settle {
        () => {{
            for _ in 0..24 {
                wait!(115);
                if inspect!(|v: &FugueWorkspace| v.imports.loading_since.is_none() && !v.imports.prompt_pending) {
                    break;
                }
            }
            wait!(310);
            assert!(!inspect!(
                |v: &FugueWorkspace| v.imports.loading_since.is_some() || v.imports.prompt_pending
            ));
        }};
    }
    macro_rules! picker {
        ($path:expr) => {{
            view.update_in(cx, |v, _, _| v.imports.fixture_file = Some($path))
                .unwrap();
        }};
    }
    macro_rules! settings_shot {
        ($name:literal) => {{
            let hwnd = view
                .update_in(cx, |v, _, cx| {
                    v.settings_window
                        .unwrap()
                        .update(cx, |_, w, _| own_handle(w))
                        .unwrap()
                })
                .unwrap();
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! settings_key {
        ($key:literal) => {{
            let h = inspect!(|v: &FugueWorkspace| v.settings_window.unwrap());
            gpui::AnyWindowHandle::from(h)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx)
                })
                .unwrap();
            wait!(470);
        }};
    }
    let dir = FuguePreferences::config_path()
        .parent()
        .unwrap()
        .join(".config/ghostty");
    let config = dir.join("config");
    let named = dir.join("themes/Evening Sky");
    assert!(!config.exists());
    let theme = |bg: &str, fg: &str| {
        let mut data = format!("background = #{bg}\nforeground = #{fg}\n");
        for n in 0..16 {
            data += &format!("palette = {n}=#{:06x}\n", n * 0x101010);
        }
        data
    };
    query!("Color Scheme");
    selected!(Some(false));
    shot!("scheme-light");
    key!("escape");
    key!("escape");
    query!("Dark Color Scheme");
    key!("enter");
    wait!(340);
    assert!(inspect!(
        |v: &FugueWorkspace| v.prefs.dark_mode && !v.prefs.follow_system
    ));
    query!("Color Scheme");
    selected!(Some(true));
    shot!("scheme-dark");
    key!("escape");
    key!("escape");
    query!("Auto Color Scheme");
    key!("enter");
    wait!(270);
    query!("Color Scheme");
    selected!(None);
    shot!("scheme-auto");
    key!("escape");
    key!("escape");
    query!("Light Color Scheme");
    key!("enter");
    wait!(240);
    assert!(inspect!(
        |v: &FugueWorkspace| !v.prefs.dark_mode && !v.prefs.follow_system
    ));
    query!("Migrate theme from Ghostty config");
    assert!(inspect!(|v: &FugueWorkspace| v.imports.source.is_none()));
    shot!("scheme-no-config");
    key!("escape");
    key!("escape");
    std::fs::create_dir_all(named.parent().unwrap()).unwrap();
    std::fs::write(&config, "theme = dark:Evening Sky,light:Paper\n").unwrap();
    std::fs::write(&named, theme("0f2435", "f2f6fa")).unwrap();
    query!("Migrate theme from Ghostty config");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.imports.source.clone()),
        Some(named.clone())
    );
    shot!("scheme-migrate");
    key!("enter");
    settle!();
    let id = inspect!(|v: &FugueWorkspace| {
        assert_eq!(v.prefs.custom_themes.len(), 1);
        assert_eq!(v.prefs.light_theme_id, "lavender-postcard");
        assert!(!v.prefs.dark_mode);
        assert_eq!(v.prefs.selected_theme(true).name, "Evening Sky");
        v.prefs.dark_theme_id.clone()
    });
    open!(SetColorScheme(Some(true)));
    shot!("scheme-migrated");
    std::fs::write(&named, theme("152d29", "fafcfb")).unwrap();
    query!("Migrate theme from Ghostty config");
    key!("enter");
    settle!();
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.prefs.dark_theme_id.clone()),
        id
    );
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.prefs.custom_themes.len()),
        1
    );
    shot!("scheme-replaced");
    std::fs::write(&named, "background = #010101\n").unwrap();
    query!("Migrate theme from Ghostty config");
    key!("enter");
    settle!();
    assert!(inspect!(
        |v: &FugueWorkspace| v.imports.alert(false) && v.focused_pane().is_none()
    ));
    shot!("scheme-invalid");
    key!("ctrl-t");
    key!("ctrl-space");
    key!("ctrl-enter");
    assert!(inspect!(|v: &FugueWorkspace| v.imports.alert(false)));
    key!("escape");
    assert!(inspect!(
        |v: &FugueWorkspace| !v.imports.alert(false) && v.focused_pane().is_some()
    ));
    // An asynchronous failure can arrive after Find has taken focus.
    let editor_pane = view.update_in(cx, |v, w, cx| {
        let pane = v.focused_pane().unwrap().id;
        v.open_find(pane, w);
        v.replace_text_in_range(None, "editor-测", w, cx);
        v.palette_query.move_key("editor-测", "left", false, true);
        v.imports.save_error(false, v.prefs.language, "Fixture import error");
        cx.notify();
        pane
    }).unwrap();
    wait!(145);
    view.update_in(cx, |v, w, cx| {
        assert!(v.imports.alert(false) && v.focused_pane().is_none());
        assert!(v.selected_text_range(false, w, cx).is_none());
        v.replace_text_in_range(None, "ignored", w, cx);
    }).unwrap();
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        assert!(!v.imports.alert(false));
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == editor_pane && query == "editor-测"));
        let selection = v.selected_text_range(false, w, cx).unwrap();
        assert_eq!(selection.range, 7..8);
        assert!(selection.reversed);
        v.replace_text_in_range(None, "新", w, cx);
        assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "editor-新"));
        v.close_find(editor_pane);
        cx.notify();
    }).unwrap();
    std::fs::remove_file(&named).unwrap();
    std::fs::write(&config, theme("faf8ee", "27394a")).unwrap();
    query!("Migrate theme from Ghostty config");
    key!("enter");
    settle!();
    assert!(inspect!(|v: &FugueWorkspace| v.prefs.custom_themes.len()
        == 2
        && v.prefs.selected_theme(false).name == "config"
        && v.prefs.dark_mode));
    open!(SetColorScheme(Some(false)));
    shot!("scheme-inline");
    let picked = dir.join("Paper Sky.conf");
    std::fs::write(&picked, theme("f4f7fb", "27394a")).unwrap();
    picker!(Some(picked.clone()));
    query!("Import Theme File");
    shot!("scheme-file-command");
    key!("enter");
    settle!();
    wait!(550);
    let handle = inspect!(|v: &FugueWorkspace| {
        assert_eq!(v.settings_page, SettingsTab::Themes);
        assert_eq!(v.prefs.selected_theme(false).name, "Paper Sky");
        assert_eq!(v.prefs.custom_themes.len(), 3);
        v.settings_window.unwrap()
    });
    settings_shot!("scheme-file");
    let target = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    view.update_in(cx, |v, _, cx| {
        v.search.scroll.set_offset(gpui::point(px(0.), px(-130.)));
        cx.notify();
    }).unwrap();
    wait!(240);
    settings_shot!("scheme-file-ready");
    let import_y = 565. + inspect!(|v: &FugueWorkspace| f32::from(v.search.scroll.offset().y));
    // Hold the loading state across frames independently of disk and picker latency.
    let started = std::time::Instant::now();
    view.update_in(cx, |v, _, cx| {
        v.imports.loading_since = Some(started);
        cx.notify();
    }).unwrap();
    picker!(None);
    open!(ImportThemeFile);
    target.click(683., import_y);
    wait!(180);
    settings_shot!("scheme-file-loading");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.imports.loading_since, Some(started));
        assert!(!v.imports.prompt_pending);
        assert_eq!(v.imports.fixture_file, Some(None));
        v.imports.loading_since = None;
        cx.notify();
    }).unwrap();
    wait!(200);
    target.click(683., import_y);
    settle!();
    assert!(inspect!(|v: &FugueWorkspace| v
        .imports
        .fixture_file
        .is_none()
        && !v.imports.alert(true)
        && v.prefs.custom_themes.len() == 3));
    macro_rules! editor_state {
        ($name:literal) => {{
            view.update_in(cx, |v, _, cx| {
                v.fixture_theme($name);
                cx.notify();
            }).unwrap();
            wait!(270);
            settings_shot!($name);
        }};
    }
    editor_state!("scheme-editor-standard");
    // The user can start editing a draft before a background import fails.
    // Simulate the error and a late IME query within the same frame.
    let name = "Untitled Dark Theme";
    handle.update(cx, |sheet, w, cx| {
        let selection = sheet.selected_text_range(false, w, cx).unwrap();
        assert_eq!(selection.range, 0..name.len());
        sheet.replace_and_mark_text_in_range(None, "拼", Some(1..1), w, cx);
        assert_eq!(sheet.marked_text_range(w, cx), Some(0..1));
        sheet.owner.update(cx, |owner, cx| {
            owner.imports.save_error(true, owner.prefs.language, "Fixture theme error");
            cx.notify();
        }).unwrap();
        assert!(sheet.marked_text_range(w, cx).is_none());
        assert!(sheet.selected_text_range(false, w, cx).is_none());
        assert!(sheet.text_for_range(0..1, &mut None, w, cx).is_none());
        assert!(sheet.bounds_for_range(0..1, Default::default(), w, cx).is_none());
        assert!(sheet.character_index_for_point(gpui::point(px(140.), px(72.)), w, cx).is_none());
    }).unwrap();
    wait!(200);
    handle.update(cx, |sheet, w, cx| {
        assert!(sheet.attached_alert_visible && !sheet.blink.armed());
        assert!(crate::terminal::ime::owner(w).is_none());
        sheet.replace_text_in_range(None, "拼音", w, cx);
    }).unwrap();
    settings_shot!("scheme-editor-alert");
    settings_key!("escape");
    handle.update(cx, |sheet, w, cx| {
        assert!(!sheet.attached_alert_visible);
        assert!(sheet.marked_text_range(w, cx).is_none());
        assert_eq!(sheet.selected_text_range(false, w, cx).unwrap().range, 0..name.len());
        assert_eq!(sheet.text_for_range(0..name.len(), &mut None, w, cx).as_deref(), Some(name));
    }).unwrap();
    // Clicking opposite corners of the cursor swatch must present the
    // popover at exactly the same spot, even when it opens to one side.
    let (x, y) = inspect!(|v: &FugueWorkspace| v.cursor_swatch_center());
    let mut first = None;
    for offset in [-1., 1.] {
        target.click(x + offset * 21., y + offset * 6.);
        wait!(210);
        let origin = inspect!(|v: &FugueWorkspace| v.picker_hex_origin());
        if let Some(last) = first.replace(origin) {
            assert_eq!(origin, last);
        }
        target.click(708., 300.);
        wait!(145);
        inspect!(|v: &FugueWorkspace| v.cursor_swatch_center());
    }
    // Use the actual Preview switch. The draft starts dark on a light workspace.
    target.click(638., 135.);
    wait!(220);
    editor_state!("scheme-editor-extended");
    settings_key!("tab");
    settings_key!("ctrl-a");
    settings_key!("delete");
    settings_key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| v.settings_sheet_visible()));
    settings_shot!("scheme-editor-invalid");
    settings_key!("ctrl-z");
    // Return to the name and wrap focus backwards into palette entry 255.
    view.update_in(cx, |v, _, cx| {
        v.fixture_theme("scheme-editor-name");
        cx.notify();
    }).unwrap();
    settings_key!("shift-tab");
    editor_state!("scheme-editor-last");
    settings_key!("escape");
    assert!(inspect!(|v: &FugueWorkspace| !v.settings_sheet_visible()
        && v.prefs.custom_themes.len() == 3));
    editor_state!("scheme-editor-picker");
    settings_key!("enter");
    inspect!(|v: &FugueWorkspace| v.check_picker_hex("#0969DA", 0x0969da));
    settings_key!("shift-tab");
    handle.update(cx, |sheet, w, cx| {
        assert!(sheet.selected_text_range(false, w, cx).is_none());
        sheet.replace_and_mark_text_in_range(None, "拼", Some(1..1), w, cx);
        assert!(sheet.marked_text_range(w, cx).is_none());
        sheet.replace_text_in_range(None, "late", w, cx);
    }).unwrap();
    let (start, rgb) = inspect!(|v: &FugueWorkspace| v.picker_lightness());
    assert_eq!(rgb, 0x0969da);
    settings_key!("up");
    let (after, changed) = inspect!(|v: &FugueWorkspace| v.picker_lightness());
    assert!((after - start - 0.01).abs() < 1e-9 && changed != rgb);
    settings_shot!("scheme-editor-picker-step");
    // A native capture cancellation may be followed immediately by a
    // mouse-up at the opposite end of the track.
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        target.left_down(370., 478.);
        wait!(140);
        let held = inspect!(|v: &FugueWorkspace| v.picker_lightness());
        assert!((held.0 - 0.5).abs() < 0.01);
        assert_ne!(unsafe { PostMessageW(target.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        target.left_up(454., 478.);
        wait!(165);
        assert_eq!(inspect!(|v: &FugueWorkspace| v.picker_lightness()), held);
    }
    settings_key!("tab");
    handle.update(cx, |sheet, w, cx| {
        assert_eq!(sheet.selected_text_range(false, w, cx).unwrap().range, 0..0);
    }).unwrap();
    settings_key!("escape");
    assert!(inspect!(|v: &FugueWorkspace| !v.settings_sheet_visible()
        && v.prefs.custom_themes.len() == 3 && v.search.query.is_empty()));
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    std::fs::write(&picked, "foreground = #232e42").unwrap();
    picker!(Some(picked));
    open!(ImportThemeFile);
    settle!();
    assert!(inspect!(|v: &FugueWorkspace| v.imports.alert(true)));
    settings_shot!("scheme-invalid-zh");
    settings_key!("ctrl-w");
    assert!(inspect!(|v: &FugueWorkspace| v.imports.alert(true)));
    // Ignore a second button's release, restore the fill when dragged
    // outside, and reject a late release after native capture cancellation.
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            PostMessageW, WM_CANCELMODE, WM_MBUTTONDOWN, WM_MBUTTONUP,
        };
        target.left_down(370., 385.);
        wait!(100);
        for (message, mask) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(unsafe {
                PostMessageW(target.hwnd as _, message, mask, target.position(370., 385.))
            }, 0);
        }
        wait!(110);
        assert!(inspect!(|v: &FugueWorkspace| v.imports.alert(true)));
        settings_shot!("scheme-invalid-zh-held");
        target.send(WM_MOUSEMOVE, 190., 385., true);
        wait!(100);
        settings_shot!("scheme-invalid-zh-out");
        target.send(WM_MOUSEMOVE, 370., 385., true);
        assert_ne!(unsafe { PostMessageW(target.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        target.left_up(370., 385.);
        wait!(220);
        assert!(inspect!(|v: &FugueWorkspace| v.imports.alert(true)));
    }
    target.click(370., 385.);
    wait!(320);
    assert!(inspect!(|v: &FugueWorkspace| !v.imports.alert(true)));
    assert_eq!(
        FuguePreferences::load().selected_theme(false).name,
        "Paper Sky"
    );
    target.click(25., 25.);
    wait!(520);
    assert!(handle.update(cx, |_, _, _| ()).is_err());
    std::fs::remove_file(config).unwrap();
    view.update_in(cx, |v, w, cx| {
        v.prefs = saved;
        v.prefs.save();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!("Theme commands, discovery, migration, replacement, dual appearance, picker cancellation and alerts verified");
}
