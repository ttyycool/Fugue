//! WM_* input goes to a real top level window. Read the ordered PTY frames
//! to distinguish deferred grid updates from a merely clipped terminal.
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
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let mut local = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let (other, mut second) = TerminalPane::fixture_focus();
    let id = uuid::Uuid::new_v4();
    local.panes.insert(other.id, other.clone());
    local.tabs[0].split_at(pane.id, crate::model::Direction::Right, other.id, id);
    local.tabs[0].focus(pane.id);
    let path = FuguePreferences::config_path().with_file_name("pane-keys.lua");
    std::fs::write(
        &path,
        r#"
        fugue.mode("resize",{exclusive=true})
        fugue.bind("ctrl+r","client.mode.enter",{name="resize"})
        fugue.bind("ctrl+f8","pane.new_floating")
        fugue.bind("ctrl+f9","pane.resize",{direction="right"})
        fugue.bind("resize/left","pane.resize",{direction="left",amount=10})
        fugue.bind("resize/right","pane.resize",{direction="right",amount=150})
        fugue.bind("resize/up","pane.resize",{direction="up",amount=7.5})
        fugue.action{name="shrink", title="Shrink Pane", run=function()
            fugue.client.queue("pane.resize",{direction="left",amount=150})
        end}
        fugue.bind("ctrl+f10","shrink")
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
                .spawn(async move { capture(hwnd, concat!("pane-keys-", $name)) })
                .await;
        }};
    }
    wait!(440);
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    pane.fixture_output(b"Agent session\r\nReady");
    other.fixture_output(b"Shell\r\nReady");
    let before = grid_requests(&pane, &mut wire);
    grid_requests(&other, &mut second);
    macro_rules! key {
        ($s:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx))
                .unwrap();
            wait!(230);
        }};
    }
    macro_rules! ratio {
        ($expected:expr,$layer:expr) => {{
            inspect!(|v: &FugueWorkspace| {
                let tab = v.active_session().unwrap().active_tab().unwrap();
                let layout = if $layer {
                    &tab.floating[0].layout
                } else {
                    &tab.layout
                };
                let PaneLayout::Split { ratio, .. } = layout else {
                    panic!("no split")
                };
                assert!(
                    (*ratio - $expected).abs() < 0.00001,
                    "expected {} saw {}",
                    $expected,
                    ratio
                );
                assert!(v.keymap.error.is_none());
            });
        }};
    }
    shot!("equal");
    inspect!(|v: &FugueWorkspace| {
        let file = &v.prefs.shortcuts.file;
        assert_eq!(file.bindings().count(), 7);
        assert!(matches!(
            v.keymap.route(&v.prefs.shortcuts, "ctrl-f9", None).1,
            keymap::Hit::Run(_)
        ));
    });
    key!("ctrl-shift-p");
    change!(|v: &mut FugueWorkspace, w, cx| v.replace_text_in_range(None, "scratchpad", w, cx));
    view.update_in(cx, |v, w, cx| {
        let rows = v.palette_rows("scratchpad", w, cx);
        assert!(rows
            .iter()
            .any(|r| r.title.as_ref() == "New Floating Pane" && r.detail == "Ctrl+F8"));
    })
    .unwrap();
    shot!("palette");
    key!("escape");
    if inspect!(|v: &FugueWorkspace| !matches!(v.overlay, ActiveOverlay::None)) {
        key!("escape");
    }
    key!("ctrl-f9");
    ratio!(0.55, false);
    let step = grid_requests(&pane, &mut wire);
    assert!(step.last().unwrap().0 > before.last().unwrap().0);
    pane.fixture_confirm_size();
    shot!("default");
    key!("ctrl-r");
    assert_eq!(inspect!(|v: &FugueWorkspace| v.keymap.modes.len()), 1);
    key!("left");
    ratio!(0.45, false);
    key!("left");
    ratio!(0.35, false);
    shot!("mode");
    key!("up");
    ratio!(0.35, false);
    key!("right");
    ratio!(0.85, false);
    shot!("limit");
    key!("escape");
    key!("ctrl-f10");
    ratio!(0.15, false);
    shot!("queued");
    key!("ctrl-shift-enter");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v
            .active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .zoomed_pane),
        Some(pane.id)
    );
    key!("ctrl-f9");
    ratio!(0.15, false);
    key!("ctrl-shift-enter");
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::BalanceSplits, w, cx));
    ratio!(0.5, false);
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    let sizes = grid_requests(&pane, &mut wire);
    grid_requests(&other, &mut second);
    eprintln!("Pane keys default, repeated, queued, zoom and balance grids {step:?} {sizes:?}");
    let (third, mut third_wire) = TerminalPane::fixture_focus();
    change!(|v: &mut FugueWorkspace, w, cx| {
        v.execute_command(AppCommand::ToggleFloating, w, cx);
        let session = v.active_session_mut().unwrap();
        session.panes.insert(third.id, third.clone());
        let tab = session.active_tab_mut().unwrap();
        tab.split_at(
            pane.id,
            crate::model::Direction::Down,
            third.id,
            Uuid::new_v4(),
        );
        v.prefs.dark_mode = true;
    });
    ratio!(0.5, true);
    third.fixture_confirm_size();
    third.fixture_output(b"Second agent");
    let first = grid_requests(&third, &mut third_wire);
    shot!("float");
    key!("ctrl-r");
    key!("up");
    ratio!(0.425, true);
    key!("left");
    ratio!(0.425, true);
    key!("escape");
    let next = grid_requests(&third, &mut third_wire);
    assert!(next.last().unwrap().1 > first.last().unwrap().1);
    third.fixture_confirm_size();
    shot!("float-up");
    eprintln!("Pane keys floating rows {first:?} to {next:?} without PTY key leakage");
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ToggleFloating, w, cx));
    ratio!(0.5, false);
    inspect!(|v: &FugueWorkspace| {
        let tab = v.active_session().unwrap().active_tab().unwrap();
        assert_eq!(tab.layout.pane_ids(), vec![other.id, third.id]);
        assert_eq!(tab.floating[0].layout.pane_ids(), vec![pane.id]);
        assert_eq!(tab.focused_pane, third.id);
    });
    shot!("docked");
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
