//! Exercise tab bindings and verify that switching never writes to a PTY.
use super::*;
use pane_motion_roundtrip::grid_requests;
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

    let mut fixtures = (0..11)
        .map(|_| TerminalPane::fixture_focus())
        .collect::<Vec<_>>();
    let mut local = SessionModel::local_with_pane("Desktop".into(), fixtures[0].0.clone()).unwrap();
    local.tabs[0].label = Some("01".into());
    let add = |s: &mut SessionModel, i: usize, pane: std::sync::Arc<TerminalPane>| {
        let mut tab = crate::model::TabModel::single(pane.id);
        tab.label = Some(format!("{:02}", i + 1));
        s.panes.insert(pane.id, pane);
        s.tabs.push(tab);
    };
    add(&mut local, 1, fixtures[1].0.clone());
    for (i, (p, _)) in fixtures.iter().enumerate() {
        p.fixture_output(format!("Agent workspace {:02}\r\nReady for input", i + 1).as_bytes());
    }
    let path = FuguePreferences::config_path().with_file_name("tab-keys.lua");
    std::fs::write(
        &path,
        r#"
        fugue.bind("ctrl+f9","client.tab.goto",{index=9})
        fugue.bind("ctrl+f8","client.tab.goto",{index=2147483647})
        fugue.action{name="third",title="Third",run=function()
            fugue.client.queue("client.tab.goto",{index=3})
        end}
        fugue.bind("ctrl+f10","third")
    "#,
    )
    .unwrap();
    let layer = crate::shortcuts::file::Layer::load(&path).unwrap();
    assert_eq!(layer.warning(), None);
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
            v.prefs.shortcuts = crate::shortcuts::Bindings::default().with_file(layer);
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
    macro_rules! shot {
        ($name:literal) => {{
            wait!(170);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("tab-keys-", $name)) })
                .await;
        }};
    }
    wait!(440);
    macro_rules! key {
        ($s:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx))
                .unwrap();
            wait!(230);
        }};
    }

    macro_rules! selected {
        ($n:literal) => {{
            inspect!(|v: &FugueWorkspace| {
                let s = v.active_session().unwrap();
                assert_eq!(s.selected_tab, s.tabs[$n - 1].id, "expected tab {}", $n);
                assert_eq!(s.focused_pane().unwrap().id, fixtures[$n - 1].0.id);
                assert!(v.keymap.error.is_none(), "{:?}", v.keymap.error);
            });
        }};
    }
    selected!(1);
    shot!("first");
    key!("ctrl-9");
    selected!(2);
    shot!("last");
    key!("ctrl-1");
    selected!(1);
    key!("ctrl-shift-p");
    key!("ctrl-9");
    selected!(1);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::CommandPalette { .. }
    )));
    shot!("palette");
    key!("escape");
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        for (i, (p, _)) in fixtures.iter().enumerate().skip(2) {
            add(s, i, p.clone());
        }
    });
    key!("ctrl-9");
    selected!(11);
    shot!("eleven");
    key!("ctrl-f9");
    selected!(9);
    shot!("ninth");
    key!("ctrl-f8");
    selected!(9);
    key!("ctrl-f10");
    selected!(3);
    shot!("queued");
    std::fs::write(
        &path,
        r#"
        fugue.unbind("ctrl+9","client.tab.goto")
        fugue.bind("alt+l","client.tab.goto",{index=-1})
    "#,
    )
    .unwrap();
    let layer = crate::shortcuts::file::Layer::load(&path).unwrap();
    assert_eq!(layer.warning(), None);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.shortcuts = crate::shortcuts::Bindings::default().with_file(layer);
        assert!(v.prefs.shortcuts.lookup("ctrl-9").is_none());
    });
    key!("alt-l");
    selected!(11);
    for (p, wire) in &mut fixtures {
        grid_requests(p, wire);
    }
    eprintln!(
        "Tab keys selected 2/2, 11/11, explicit 9, queued 3 and rebound last without PTY input"
    );
    change!(|v: &mut FugueWorkspace, _, _| {
        v.overlay = ActiveOverlay::Settings(Some(SettingsTab::Shortcuts));
    });
    wait!(570);
    let h = inspect!(|v: &FugueWorkspace| v.settings_window.unwrap());
    change!(|v: &mut FugueWorkspace, _, _| {
        v.search.blur();
        v.settings_editor.focused = true;
        v.settings_editor.insert("Go to Tab");
    });
    let panel = h.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    wait!(380);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.settings_editor
            .scroll
            .set_offset(gpui::point(gpui::px(0.), gpui::px(-64.)));
    });
    let hwnd = panel.hwnd;
    cx.background_executor()
        .spawn(async move { capture(hwnd, "tab-keys-shortcut") })
        .await;
    gpui::AnyWindowHandle::from(h)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(), cx)
        })
        .unwrap();
    wait!(400);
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
