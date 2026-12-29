//! Feed the macOS fixture's strings to a normal Windows pane and title bar.
//! Keep native PowerShell screenshots separate from the matching-input pairs.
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
    let (pane, mut wire) = TerminalPane::fixture_focus();
    *pane.program_name.lock().unwrap() = "bash".into();
    *pane.cwd.lock().unwrap() = "/private/tmp/fugue-regression/home".into();
    let session = SessionModel::local_with_pane("regression".into(), pane.clone()).unwrap();
    let t = view
        .update_in(cx, |v, w, cx| {
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.motion = Motion::Off;
            v.prefs.blink_ms = 0;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.language = Language::English;
            v.prefs.smooth_terminal_resizing = false;
            v.active_session = session.id;
            v.sessions = vec![session];
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            LightTarget::new(w)
        })
        .unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 520., 560., false);
    wait!(450);
    pane.fixture_confirm_size();
    macro_rules! shot {
        ($name:literal) => {{
            view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
            wait!(280);
            cx.background_executor()
                .spawn(async move { capture(t.hwnd, $name) })
                .await;
        }};
    }
    let tab_caption = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            let s = v.active_session().unwrap();
            s.active_tab().unwrap().display_title(&s.panes)
        })
        .unwrap()
    };
    pane.fixture_output(b"\x1b[2J\x1b[Hbash-3.2$ ");
    assert_eq!(tab_caption(cx), "bash");
    shot!("titles-shell");
    view.update_in(cx, |v, _, _| v.prefs.dark_mode = true)
        .unwrap();
    shot!("titles-dark");
    view.update_in(cx, |v, _, _| v.prefs.dark_mode = false)
        .unwrap();
    // Keep the same program, CWD, prompt and selection as the Mac
    // tabs-left, tabs-right and tabs-create-select regression captures.
    let side = |cx: &mut gpui::AsyncWindowContext, style, dark| {
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = style;
            v.prefs.dark_mode = dark;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            cx.notify();
        })
        .unwrap();
    };
    side(cx, TabStyle::Left, false);
    shot!("titles-left");
    side(cx, TabStyle::Left, true);
    shot!("titles-left-dark");
    side(cx, TabStyle::Right, false);
    shot!("titles-right");
    side(cx, TabStyle::Above, false);
    let (second, _wire2) = TerminalPane::fixture_focus();
    let (third, _wire3) = TerminalPane::fixture_focus();
    view.update_in(cx, |v, _, _| {
        let s = v.active_session_mut().unwrap();
        for p in [&second, &third] {
            *p.program_name.lock().unwrap() = "bash".into();
            *p.cwd.lock().unwrap() = "/private/tmp/fugue-regression/home".into();
            s.panes.insert(p.id, p.clone());
            s.tabs.push(crate::model::TabModel::single(p.id));
        }
        assert_eq!(s.selected_tab, s.tabs[0].id);
    })
    .unwrap();
    shot!("titles-above-three");
    side(cx, TabStyle::Left, false);
    shot!("titles-left-three");
    let mut work = BlockActivity::idle(0);
    work.phase = Phase::Working;
    *second.activity.lock().unwrap() = Some(work);
    view.update_in(cx, |v, _, _| {
        v.active_session_mut().unwrap().tabs[2].muted = true
    })
    .unwrap();
    shot!("titles-left-status");
    *second.activity.lock().unwrap() = None;
    view.update_in(cx, |v, _, _| {
        v.active_session_mut().unwrap().tabs[2].muted = false
    })
    .unwrap();
    side(cx, TabStyle::Right, true);
    let mixed = "检查 Windows 客户端 · Review";
    view.update_in(cx, |v, _, _| {
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .label = Some(mixed.into());
    })
    .unwrap();
    assert_eq!(tab_caption(cx), mixed);
    shot!("tabs-right-dark-mixed-caption");
    view.update_in(cx, |v, _, _| {
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .label = None;
    })
    .unwrap();
    view.update_in(cx, |v, _, _| {
        let s = v.active_session_mut().unwrap();
        assert_eq!(s.selected_tab, s.tabs[0].id);
        s.tabs.truncate(1);
        s.panes.remove(&second.id);
        s.panes.remove(&third.id);
    })
    .unwrap();
    side(cx, TabStyle::Above, false);
    *pane.label.lock().unwrap() = Some("build logs".into());
    assert_eq!(tab_caption(cx), "bash");
    assert_eq!(pane.title_directory(), "/private/tmp/fugue-regression/home");
    shot!("titles-label");
    *pane.cwd.lock().unwrap() = "~".into();
    shot!("titles-short");
    *pane.label.lock().unwrap() = Some("build logs for ".repeat(8));
    *pane.cwd.lock().unwrap() = format!("/work/{}/current", "sample-project/".repeat(20));
    shot!("titles-long");
    let name = "Build workspace with many shared projects · QA";
    view.update_in(cx, |v, w, _| {
        v.active_session_mut().unwrap().name = name.into();
        let clipped = caption::session(w, name);
        assert!(
            clipped.starts_with("Build") && clipped.contains("…") && clipped.ends_with("QA"),
            "{clipped}"
        );
        assert_eq!(caption::session(w, "regression"), "regression");
    })
    .unwrap();
    shot!("titles-session");
    view.update_in(cx, |v, _, _| {
        v.active_session_mut().unwrap().name = "regression".into()
    })
    .unwrap();
    *pane.label.lock().unwrap() = None;
    *pane.cwd.lock().unwrap() = "/work/fugue".into();
    *pane.program_name.lock().unwrap() = "Codex.exe".into();
    pane.fixture_output(b"\x1b]2;Review changes\x07");
    assert_eq!(tab_caption(cx), "Review changes");
    assert_eq!(pane.title_directory(), "/work/fugue");
    shot!("titles-agent");
    view.update_in(cx, |v, _, _| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.sidebar_visible = true;
        v.prefs.sidebar_width = 260.;
        v.prefs.preserve_sidebar_width = true;
    })
    .unwrap();
    shot!("titles-side");
    view.update_in(cx, |v, _, _| {
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .label = Some("Release".into())
    })
    .unwrap();
    assert_eq!(tab_caption(cx), "Release");
    assert_eq!(pane.display_title(), "Review changes");
    shot!("titles-tab");
    *pane.program_name.lock().unwrap() = "vim".into();
    pane.fixture_output(b"\x1b]2;Review changes\x07");
    assert_eq!(pane.title_directory(), "");
    shot!("titles-reported");
    // Sample the real GPUI stack at known animation times. PrintWindow
    // itself may take longer than the complete program replacement.
    let epoch = std::time::Instant::now();
    let tick = |cx: &mut gpui::AsyncWindowContext, ms| {
        view.update_in(cx, |v, _, cx| {
            let id = v.active_session().unwrap().selected_tab;
            v.tab_attention.icons(id, |stack| {
                stack.sample_time = Some(epoch + Duration::from_millis(ms))
            });
            cx.notify();
        })
        .unwrap()
    };
    view.update_in(cx, |v, _, _| {
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.max_tab_icons = 3;
        v.prefs.motion = Motion::Off;
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .label = None;
    })
    .unwrap();
    *pane.program_name.lock().unwrap() = "bash".into();
    tick(cx, 0);
    shot!("icons-shell");
    view.update_in(cx, |v, _, _| v.prefs.motion = Motion::Snappy)
        .unwrap();
    *pane.program_name.lock().unwrap() = "codex".into();
    tick(cx, 0);
    shot!("icons-start");
    let painted_icons = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            let id = v.active_session().unwrap().selected_tab;
            v.tab_strip.labels[&id].icons.len()
        })
        .unwrap()
    };
    tick(cx, 45);
    shot!("icons-middle");
    if !crate::config::reduce_motion() {
        assert_eq!(painted_icons(cx), 2, "both programs must be visible mid-fade");
    }
    tick(cx, 90);
    shot!("icons-agent");
    if !crate::config::reduce_motion() {
        assert_eq!(painted_icons(cx), 1, "only the new program should remain");
    }

    let (other, _other_wire) = TerminalPane::fixture_focus();
    *other.program_name.lock().unwrap() = "bash".into();
    view.update_in(cx, |v, _, _| {
        let s = v.active_session_mut().unwrap();
        s.panes.insert(other.id, other.clone());
        let tab = s.active_tab_mut().unwrap();
        tab.layout = tab.layout.split_leaf(pane.id, SplitAxis::Columns, other.id);
        tab.focus(other.id);
    })
    .unwrap();
    tick(cx, 100);
    wait!(100);
    tick(cx, 165);
    shot!("icons-adding");
    tick(cx, 740);
    shot!("icons-split");
    view.update_in(cx, |v, _, _| {
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .focus(pane.id)
    })
    .unwrap();
    tick(cx, 750);
    wait!(110);
    tick(cx, 808);
    shot!("icons-swapping");
    tick(cx, 1400);
    shot!("icons-swapped");
    view.update_in(cx, |v, _, _| {
        v.prefs.motion = Motion::Off;
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .focus(other.id);
    })
    .unwrap();
    tick(cx, 1401);
    shot!("icons-off");
    println!("Tab icons sampled at 0, 45 and 90 ms, then split, focus swap and motion off");
    pane.expect_input(&mut wire, &[]);
    println!("Pane titles matched shell and directory inputs, pane and tab labels, long paths and OSC owners");
}
