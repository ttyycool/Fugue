//! Verify header hit targets and sample spring frames with a real window.
use super::*;

pub(super) fn grid_requests(
    pane: &TerminalPane,
    wire: &mut tokio::io::DuplexStream,
) -> Vec<(u16, u16)> {
    measured_requests(pane, wire)
        .into_iter()
        .map(|r| (r.cols, r.rows))
        .collect()
}

fn measured_requests(
    pane: &TerminalPane,
    wire: &mut tokio::io::DuplexStream,
) -> Vec<fugue_protocol::PtyResizePayload> {
    use fugue_protocol::{Frame, FrameKind, PtyResizePayload};
    let mut sent = Vec::new();
    pane.write_input(b"size-check");
    crate::remote::runtime().block_on(async {
        loop {
            let f = tokio::time::timeout(Duration::from_secs(2), Frame::read_from(&mut *wire))
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if f.kind == FrameKind::PtyResize {
                let r: PtyResizePayload = serde_json::from_slice(&f.payload).unwrap();
                sent.push(r);
            } else if f.kind == FrameKind::PtyInput {
                assert_eq!(f.payload.as_ref(), b"size-check");
                break;
            }
        }
    });
    sent
}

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
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("pane-motion-", $name)) })
                .await;
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let left = pane.id;
    let (saved, prefs) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.glass = false;
            v.prefs.motion = Motion::Natural;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.show_pane_headers = true;
            v.prefs.behavior.follow_mouse = false;
            v.prefs.hidden_pane_buttons.clear();
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.blink_ms = 0;
            let s = v.active_session_mut().unwrap();
            let saved = s.clone();
            s.client = None;
            s.server_session_id = None;
            s.tabs = vec![crate::model::TabModel::single(left)];
            s.selected_tab = s.tabs[0].id;
            s.panes = HashMap::from([(left, pane.clone())]);
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (saved, prefs)
        })
        .unwrap();
    wait!(380);
    pane.fixture_confirm_size();
    let measured = measured_requests(&pane, &mut wire);
    assert_eq!(measured.len(), 1);
    let initial = &measured[0];
    let full = vec![(initial.cols, initial.rows)];
    let metrics = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| *v.pane_metrics[&left].lock().unwrap())
            .unwrap()
    };
    let verify_cell = |m: TerminalCanvasMetrics, grid: &fugue_protocol::PtyResizePayload| {
        assert_eq!(
            (grid.cell_width, grid.cell_height),
            (
                (m.cell_w * t.scale).round() as u32,
                (m.line_h * t.scale).round() as u32
            )
        );
        assert_eq!((grid.cols as usize, grid.rows as usize), (m.cols, m.rows));
    };
    wait!(100);
    verify_cell(metrics(cx), initial);
    pane.fixture_output(b"\x1b[2J\x1b[HSelected during resize");
    pane.select_cells((0, 0), (7, 0));
    let old = view
        .update_in(cx, |v, _, cx| {
            let old = (v.prefs.font_size, v.prefs.typography.clone());
            v.prefs.font_size = 8.;
            let cell = v.prefs.terminal_cell(t.scale);
            v.prefs.typography.spacing += (3. * t.scale).floor() - (cell.width * t.scale).round();
            cx.notify();
            old
        })
        .unwrap();
    wait!(350);
    pane.fixture_confirm_size();
    wait!(140);
    assert_eq!(pane.selected_text().as_deref(), Some("Selected"));
    let wide = measured_requests(&pane, &mut wire);
    assert_eq!(wide.len(), 1);
    let wide = &wide[0];
    assert!(wide.cols > 400);
    verify_cell(metrics(cx), wide);
    pane.fixture_output(
        format!(
            "\x1b[3;401H\x1b[48;2;0;196;110m{}\x1b[0m\x1b[4;{}H\x1b[2 q",
            " ".repeat(usize::from(wide.cols) - 400),
            wide.cols
        )
        .as_bytes(),
    );
    wait!(220);
    assert_eq!(metrics(cx).cursor, (wide.cols as usize - 1, 3));
    shot!("wide-grid");
    eprintln!(
        "Desktop grid {}x{} at {}x{} px, compact {}x{} at {}x{} px, selection retained",
        initial.cols,
        initial.rows,
        initial.cell_width,
        initial.cell_height,
        wide.cols,
        wide.rows,
        wide.cell_width,
        wide.cell_height
    );
    view.update_in(cx, |v, _, cx| {
        (v.prefs.font_size, v.prefs.typography) = old;
        cx.notify();
    })
    .unwrap();
    wait!(400);
    pane.fixture_confirm_size();
    assert_eq!(grid_requests(&pane, &mut wire), full);
    // ED 2 sends the compact sample to scrollback. Remove that test
    // history as well, or the next height increase pulls it back on screen.
    pane.fixture_output(b"\x1b[2J\x1b[3J\x1b[HEditing in pane one\r\n");
    wait!(100);
    t.send(WM_MOUSEMOVE, 520., 280., false);
    wait!(180);
    shot!("idle");
    t.expect_hit(1254., 64., false, cx).await;
    wait!(80);
    shot!("disabled");
    t.click(1254., 64.);
    wait!(150);
    assert!(inspect!(|v: &mut FugueWorkspace| v.close_prompt.is_none()
        && v.focused_pane().unwrap().id == left
        && v.pane_drag.button == Some((left, AppCommand::ClosePane))));
    t.click(1158., 64.);
    wait!(800);
    let right = inspect!(|v: &mut FugueWorkspace| v.focused_pane().unwrap().id);
    assert_ne!(right, left);
    let half = grid_requests(&pane, &mut wire);
    assert_eq!(half.len(), 1, "transient columns {half:?}");
    assert!(half[0].0 < full[0].0 && half[0].1 == full[0].1);
    let samples = inspect!(|v: &mut FugueWorkspace| std::mem::take(&mut v.pane_motion.samples));
    if !crate::config::reduce_motion() {
        let incoming = samples.iter().filter(|s| s.0 == right).collect::<Vec<_>>();
        assert!(
            incoming.len() > 3
                && incoming[0].2 == 0.
                && incoming.iter().any(|p| p.2 > 0. && p.2 < 0.99),
            "{incoming:?}"
        );
        for (_, r, _, exit) in &incoming {
            assert!(
                !exit
                    && (r.x + r.w * 0.5 - 950.).abs() < 1.
                    && (r.y + r.h * 0.5 - 373.).abs() < 1.
                    && r.w > 564.
            );
        }
        eprintln!(
            "Pane entry sampled {} frames, initial width {}, stable centre",
            incoming.len(),
            incoming[0].1.w
        );
    }
    t.send(WM_MOUSEMOVE, 710., 270., false);
    wait!(260);
    shot!("split");
    // The left pane is busy. Its controls must not move the right pane's
    // Find responder, including when a confirmation becomes obsolete.
    let mut working = BlockActivity::idle(0);
    working.phase = Phase::Working;
    let previous = pane.activity.lock().unwrap().replace(working);
    let find_intact = |v: &FugueWorkspace| {
        assert_eq!(v.focused_pane().unwrap().id, right);
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == right && query == "keep" && v.palette_query.selected(query) == (4..4)));
    };
    let at = gpui::point(px(52.), px(64.));
    view.update_in(cx, |v, w, cx| {
        v.open_find(right, w);
        v.insert_committed_text("keep");
        v.open_pane_menu(left, at, w, cx);
        assert!(matches!(v.overlay, ActiveOverlay::PaneMenu(_)));
        v.sync_terminal_target(w, cx);
        assert!(!v.terminal_focus.active());
        v.pane_menu_key(&gpui::Keystroke::parse("escape").unwrap(), w, cx);
        find_intact(v);
    }).unwrap();
    t.send(WM_MOUSEMOVE, 620., 64., false);
    wait!(220);
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.pane_drag.button), Some((left, AppCommand::ClosePane)));
    t.click(620., 64.);
    wait!(180);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.close_prompt.as_ref().unwrap().scope, CloseScope::Pane(left));
        v.dismiss_close();
        find_intact(v);
        v.open_pane_menu(left, at, w, cx);
        for key in ["end", "enter"] {
            v.pane_menu_key(&gpui::Keystroke::parse(key).unwrap(), w, cx);
        }
        assert_eq!(v.close_prompt.as_ref().unwrap().scope, CloseScope::Pane(left));
        v.active_session_mut().unwrap().active_tab_mut().unwrap().zoomed_pane = Some(right);
        v.confirm_close(w, cx);
        assert!(v.close_prompt.is_none());
        assert!(v.active_session().unwrap().panes.contains_key(&left));
        find_intact(v);
        v.active_session_mut().unwrap().active_tab_mut().unwrap().zoomed_pane = None;
        // Zoom via the background header's menu. Switching to an open
        // Find selects its query before any subsequent key can reach a PTY.
        v.focus_header(left, w);
        assert!(matches!(v.overlay, ActiveOverlay::None));
        v.open_pane_menu(right, gpui::point(px(800.), px(64.)), w, cx);
        for key in ["end", "up", "enter"] {
            v.pane_menu_key(&gpui::Keystroke::parse(key).unwrap(), w, cx);
        }
        assert_eq!(v.active_session().unwrap().active_tab().unwrap().zoomed_pane, Some(right));
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == right && query == "keep" && v.palette_query.selected(query) == (0..4)));
        v.execute_command(AppCommand::ZoomPane, w, cx);
        v.close_find(right);
        cx.notify();
    }).unwrap();
    *pane.activity.lock().unwrap() = previous;
    t.send(WM_MOUSEMOVE, 710., 270., false);
    wait!(300);
    t.click(1230., 64.);
    wait!(82);
    shot!("zooming");
    wait!(720);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v
            .active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .zoomed_pane),
        Some(right)
    );
    t.send(WM_MOUSEMOVE, 837., 240., false);
    wait!(190);
    shot!("zoom");
    let samples = inspect!(|v: &mut FugueWorkspace| std::mem::take(&mut v.pane_motion.samples));
    if !crate::config::reduce_motion() {
        assert!(samples.iter().any(|(id, r, a, ghost)| *id == left
            && *ghost
            && *a > 0.
            && *a < 1.
            && r.w < 628.));
        assert!(samples
            .iter()
            .any(|(id, r, _, _)| *id == right && r.w > 690. && r.w < 1180.));
    }
    assert!(grid_requests(&pane, &mut wire).is_empty());
    t.click(1230., 64.);
    wait!(750);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v
            .active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .zoomed_pane),
        None
    );
    assert!(grid_requests(&pane, &mut wire).is_empty());
    // Match the idle header's pointer location. The last click left it
    // on Zoom, whose disabled state still has a hover circle.
    t.send(WM_MOUSEMOVE, 520., 280., false);
    wait!(150);
    // Reverse before the outgoing sibling has finished fading.
    for _ in 0..2 {
        view.update_in(cx, |v, w, cx| {
            v.execute_command(AppCommand::ZoomPane, w, cx);
            cx.notify();
        })
        .unwrap();
        wait!(69);
    }
    wait!(650);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .active_session()
        .unwrap()
        .active_tab()
        .unwrap()
        .zoomed_pane
        .is_none()));
    assert!(grid_requests(&pane, &mut wire).is_empty());
    if !crate::config::reduce_motion() {
        pane.fixture_confirm_size();
        // Drive the same terminal through both layer changes. Sample a fixed
        // spring time on slow and fast renderers and read the actual PTY wire.
        for smooth in [false, true] {
            let start = std::time::Instant::now();
            view.update_in(cx, |v, w, cx| {
                v.prefs.smooth_terminal_resizing = smooth;
                v.active_session_mut()
                    .unwrap()
                    .active_tab_mut()
                    .unwrap()
                    .focus(left);
                v.pane_motion.samples.clear();
                v.pane_motion.clock = Some(start);
                v.execute_command(AppCommand::ToggleFloating, w, cx);
            })
            .unwrap();
            wait!(150);
            macro_rules! advance {
                ($ms:expr) => {{
                    view.update_in(cx, |v, _, cx| {
                        v.pane_motion.clock = Some(start + Duration::from_millis($ms));
                        cx.notify();
                    })
                    .unwrap();
                    wait!(180);
                }};
            }
            advance!(70);
            assert!(inspect!(|v: &mut FugueWorkspace| v.float_motion.is_some()
                && v.focused_pane().unwrap().id == left
                && !v
                    .pane_motion
                    .samples
                    .iter()
                    .any(|(id, _, _, ghost)| *id == left && *ghost)));
            if !smooth {
                shot!("lifting");
            }
            let early = grid_requests(&pane, &mut wire);
            advance!(750);
            let late = grid_requests(&pane, &mut wire);
            assert_eq!(
                (early.len(), late.len()),
                if smooth { (1, 0) } else { (0, 1) }
            );
            let raised = early.first().or(late.first()).unwrap();
            assert_eq!(raised.0, half[0].0);
            assert!(raised.1 < half[0].1);
            pane.fixture_confirm_size();
            if !smooth {
                shot!("lifted");
            }
            view.update_in(cx, |v, w, cx| {
                v.pane_motion.samples.clear();
                v.execute_command(AppCommand::ToggleFloating, w, cx);
            })
            .unwrap();
            wait!(150);
            advance!(820);
            let samples =
                inspect!(|v: &mut FugueWorkspace| std::mem::take(&mut v.pane_motion.samples));
            assert!(
                samples.iter().any(|(id, r, alpha, ghost)| *id == left
                    && !ghost
                    && *alpha == 1.
                    && r.h > 460.
                    && r.h < 720.),
                "{samples:?}"
            );
            if !smooth {
                shot!("docking");
            }
            let early = grid_requests(&pane, &mut wire);
            advance!(1500);
            let late = grid_requests(&pane, &mut wire);
            assert_eq!(
                (early.len(), late.len()),
                if smooth { (1, 0) } else { (0, 1) }
            );
            assert_eq!(early.first().or(late.first()), half.first());
            pane.fixture_confirm_size();
            eprintln!(
                "Layer transfer smooth={smooth}: {:?} -> {raised:?} -> {:?}, no transient sizes",
                half[0], half[0]
            );
        }
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = None;
            cx.notify();
        })
        .unwrap();
        wait!(180);
    }
    view.update_in(cx, |v, _, cx| {
        v.pane_motion.samples.clear();
        assert!(!v.active_session_mut().unwrap().close_pane(right));
        cx.notify();
    })
    .unwrap();
    wait!(720);
    let restored = grid_requests(&pane, &mut wire);
    assert_eq!(restored, full);
    if !crate::config::reduce_motion() {
        assert!(inspect!(|v: &mut FugueWorkspace| v
            .pane_motion
            .samples
            .iter()
            .any(|(id, r, a, ghost)| *id == right
                && *ghost
                && *a > 0.
                && *a < 1.
                && r.w < 628.)));
    }
    shot!("restored");
    if !crate::config::reduce_motion() {
        let start = std::time::Instant::now();
        let new = view
            .update_in(cx, |v, w, cx| {
                v.pane_motion.samples.clear();
                v.pane_motion.clock = Some(start);
                v.execute_command(AppCommand::NewFloatingPane, w, cx);
                v.focused_pane().unwrap().id
            })
            .unwrap();
        assert_ne!(new, left);
        wait!(150);
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(start + Duration::from_millis(70));
            cx.notify();
        })
        .unwrap();
        wait!(240);
        let samples = inspect!(|v: &mut FugueWorkspace| std::mem::take(&mut v.pane_motion.samples));
        let entry = samples.iter().filter(|p| p.0 == new).collect::<Vec<_>>();
        assert!(entry
            .iter()
            .any(|p| p.2 == 0. && (p.1.w - 565.2).abs() < 0.5));
        assert!(entry.iter().any(|p| !p.3 && p.2 > 0.3 && p.2 < 0.6));
        for (_, r, _, _) in entry {
            assert!((r.x + r.w / 2. - 314.).abs() < 0.51);
            assert!((r.y + r.h / 2. - 224.).abs() < 0.51);
        }
        shot!("created");
        // At 70 ms the first split control is centred near (1123, 225).
        // Both points were in the wrong region when the live buttons stayed
        // full-size. The old leading edge must be free and the new end live.
        t.send(WM_MOUSEMOVE, 1108., 225., false);
        wait!(140);
        assert_eq!(inspect!(|v: &mut FugueWorkspace| v.pane_drag.button), None);
        t.send(WM_MOUSEMOVE, 1130., 225., false);
        wait!(140);
        assert_eq!(
            inspect!(|v: &mut FugueWorkspace| v.pane_drag.button),
            Some((new, AppCommand::SplitColumns))
        );
        t.send(WM_MOUSEMOVE, 500., 285., false);
        wait!(150);
        // Sample each side of both live/passive handoffs at exactly the
        // same presentation time. The layer's backing plate changes, but
        // neither the title nor the six action glyphs should jump.
        let layer_id = view.update_in(cx, |v, w, cx| {
            let tab = v.active_session().unwrap().active_tab().unwrap();
            let id = tab.floating[tab.layer_index(new).unwrap()].id.clone();
            v.execute_command(AppCommand::MinimizeFloating, w, cx);
            assert_eq!(v.focused_pane().unwrap().id, left);
            cx.notify();
            id
        }).unwrap();
        wait!(160);
        shot!("minimize-start");
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(start + Duration::from_millis(110));
            cx.notify();
        }).unwrap();
        wait!(160);
        shot!("minimize-mid");
        view.update_in(cx, |v, w, cx| {
            v.restore_floating(&layer_id, w, cx);
            assert_eq!(v.focused_pane().unwrap().id, new);
        }).unwrap();
        wait!(160);
        shot!("restore-start");
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(start + Duration::from_millis(180));
            cx.notify();
        }).unwrap();
        wait!(160);
        shot!("restore-mid");
        assert!(grid_requests(&pane, &mut wire).is_empty());
        eprintln!("Minimized during entry and restored before the exit finished, with scaled button hits");
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = None;
            cx.notify();
        })
        .unwrap();
        wait!(550);
        shot!("created-rest");
        assert!(grid_requests(&pane, &mut wire).is_empty());
        cx.update(|w, _| {
            let title = |text: &str, width| caption::pane_title(w, text.to_owned(), 12.25, width);
            assert_eq!(title("Build", 120.), "Build");
            assert_eq!(title("Build", 4.), "");
            let long = title("Release notes and package verification", 116.);
            assert!(long.starts_with("Release") && long.ends_with('…'), "{long}");
            let mixed = title("测试 Cafe\u{301} 👩‍💻 窗口标题".repeat(3).as_str(), 94.);
            assert!(mixed.ends_with('…') && !mixed.ends_with("‍…"), "{mixed}");
        }).unwrap();
        // The old header used to be replaced by a wrapping title and no
        // controls on the first frame after closing a floating pane.
        view.update_in(cx, |v, _, cx| {
            let p = &v.active_session().unwrap().panes[&new];
            p.fixture_output(b"\x1b]2;\x07");
            *p.label.lock().unwrap() = Some("Release notes and package verification ".repeat(4));
            *p.cwd.lock().unwrap() = format!(r"D:\{}staging", "Windows-build\\".repeat(8));
            assert!(p.title_directory().ends_with("staging"));
            cx.notify();
        }).unwrap();
        wait!(170);
        shot!("close-before");
        let closing = std::time::Instant::now();
        let previous = view.update_in(cx, |v, _, cx| {
            // An exiting layer is rebased from its own space into the canvas.
            // Compare its centre to the actual last frame in that space.
            let tab = v.active_session().unwrap().active_tab().unwrap();
            let layer = &tab.floating[tab.layer_index(new).unwrap()];
            let (frame, _, _) = v.pane_motion.backdrop(&layer.id, v.prefs.motion).unwrap();
            v.pane_motion.clock = Some(closing);
            v.pane_motion.samples.clear();
            assert!(!v.active_session_mut().unwrap().close_pane(new));
            cx.notify();
            frame
        }).unwrap();
        wait!(150);
        shot!("close-start");
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(closing + Duration::from_millis(70));
            cx.notify();
        }).unwrap();
        wait!(170);
        shot!("close-mid");
        t.send(WM_MOUSEMOVE, 1238., 220., false);
        wait!(110);
        view.update_in(cx, |v, _, cx| {
            assert_eq!(v.focused_pane().unwrap().id, left);
            assert_ne!(v.pane_drag.header, Some(new));
            assert!(!v.pane_drag.button.is_some_and(|(id, _)| id == new));
            assert!(v.close_anchors.frame(new).is_none());
            assert!(v.pane_motion.samples.iter().any(|(id, r, alpha, ghost)| {
                *id == new && *ghost && *alpha > 0. && *alpha < 1. && r.w < previous.w
                    && (r.x + r.w / 2. - (previous.x + previous.w / 2.)).abs() < 0.51
                    && (r.y + r.h / 2. - (previous.y + previous.h / 2.)).abs() < 0.51
            }));
            v.pane_motion.clock = None;
            cx.notify();
        }).unwrap();
    }
    eprintln!("Pane motion passed disabled hit, split, zoom, restore, close. PTY sizes {full:?} -> {half:?} -> {restored:?}");
    view.update_in(cx, |v, _, cx| {
        v.prefs = prefs;
        *v.active_session_mut().unwrap() = saved;
        cx.notify();
    })
    .unwrap();
    wait!(240);
}
