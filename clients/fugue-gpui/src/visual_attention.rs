//! Real window checks for tab attention, without a live account or server.
use super::*;
use crate::config::Motion;
use fugue_protocol::{BlockedDetail, BlockedKind};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow;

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
    wait!(400);
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let hwnd = target.hwnd;
    unsafe {
        SetActiveWindow(hwnd as _);
    }
    target.send(WM_MOUSEMOVE, 550., 320., false);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(290);
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("attention-", $name)) })
                .await;
        }};
    }
    let mut wires = Vec::new();
    let (old, prefs, panes) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.blink_ms = 0;
            v.prefs.motion = Motion::Natural;
            v.prefs.bounces_tab_icons = true;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 252.;
            v.prefs.dark_mode = false;
            v.prefs.fill_tabs = false;
            v.prefs.language = Language::English;
            v.prefs.max_tab_icons = 3;
            v.prefs.notifications = Default::default();
            let s = v.active_session_mut().unwrap();
            let old = s.clone();
            s.name = "Project".into();
            s.tabs.clear();
            s.panes.clear();
            let mut panes = Vec::new();
            for (i, (title, phase)) in [
                ("Shell", Phase::Idle),
                ("Review", Phase::Blocked),
                ("Tests", Phase::Error),
                ("Build", Phase::Done),
                ("Agent", Phase::Working),
                ("Quiet", Phase::Blocked),
            ]
            .into_iter()
            .enumerate()
            {
                let (pane, wire) = TerminalPane::fixture_focus();
                wires.push(wire);
                *pane.program_name.lock().unwrap() = "pwsh.exe".into();
                let mut t = crate::model::TabModel::single(pane.id);
                t.label = Some(title.into());
                t.muted = i == 5;
                let mut a = BlockActivity::idle(0);
                a.phase = phase;
                a.seen = i == 5;
                if phase == Phase::Blocked {
                    a.blocked = Some(BlockedDetail {
                        kind: BlockedKind::Question,
                        detail: None,
                        message: "  Allow   changes?  \nOther details".into(),
                    });
                }
                *pane.activity.lock().unwrap() = Some(a);
                s.tabs.push(t);
                s.panes.insert(pane.id, pane.clone());
                panes.push(pane);
            }
            s.selected_tab = s.tabs[0].id;
            v.focus_handle.focus(w);
            cx.notify();
            (old, prefs, panes)
        })
        .unwrap();
    let blocked = &panes[1];
    let failed = &panes[2];
    let update = |cx: &mut gpui::AsyncWindowContext, op: &dyn Fn(&mut FugueWorkspace)| {
        view.update_in(cx, |v, _, cx| {
            op(v);
            cx.notify()
        })
        .unwrap()
    };
    shot!("top");
    assert!(blocked.unseen() && failed.unseen());
    update(cx, &|v| v.prefs.tab_style = TabStyle::Left);
    shot!("side");
    update(cx, &|v| v.prefs.dark_mode = true);
    shot!("dark");
    update(cx, &|v| {
        v.prefs.dark_mode = false;
        v.prefs.motion = Motion::Off;
    });
    shot!("off");
    update(cx, &|v| {
        v.prefs.motion = Motion::Natural;
        v.prefs.language = Language::SimplifiedChinese;
        blocked
            .activity
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .blocked
            .as_mut()
            .unwrap()
            .message
            .clear();
    });
    shot!("fallback");
    // The same question arrives as an empty server summary plus the
    // program's report, then as a report alone from a legacy server.
    update(cx, &|v| {
        v.prefs.language = Language::English;
        *blocked.reports.lock().unwrap() = Some([(
            "review".to_owned(),
            fugue_protocol::ProgramStatusRecord {
                id: "review".to_owned(),
                state: 3,
                kind: 2,
                progress: -1,
                app: String::new(),
                message: "  Allow   changes?  \nOther details".into(),
                title: String::new(),
                updated_at_ms: 0,
                seen: false,
            },
        )].into());
    });
    shot!("report");
    let summary = view.update_in(cx, |_, _, cx| {
        let summary = blocked.activity.lock().unwrap().take().unwrap();
        cx.notify();
        summary
    }).unwrap();
    shot!("legacy");
    update(cx, &|v| {
        *blocked.reports.lock().unwrap() = None;
        *blocked.activity.lock().unwrap() = Some(summary.clone());
        v.prefs.tab_style = TabStyle::Above;
        blocked
            .activity
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .blocked
            .as_mut()
            .unwrap()
            .message = "Check the proposed changes before continuing to the next step.".into();
    });
    shot!("lead");
    wait!(2050);
    shot!("scroll");
    // Change only the room available to the same message. Returning to
    // the top strip should start at the first character again.
    update(cx, &|v| v.prefs.tab_style = TabStyle::Left);
    wait!(260);
    update(cx, &|v| v.prefs.tab_style = TabStyle::Above);
    shot!("resized");
    update(cx, &|v| {
        blocked
            .activity
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .blocked
            .as_mut()
            .unwrap()
            .message = "Allow changes?".into();
        v.prefs.tab_style = TabStyle::Left;
    });
    shot!("message");
    // Read the centers of the actual tiles. A single PrintWindow frame
    // measures both participants, the stationary Done tile and the muted one.
    let centers = |img: &image::RgbaImage| {
        let px = |x: f32| (x * target.scale).round() as u32;
        let tiles = [123., 155., 187., 251.].map(|mid| {
            let mut sum = 0u64;
            let mut count = 0u64;
            for y in px(mid - 15.)..px(mid + 10.) {
                for x in px(23.)..px(34.) {
                    let [r, g, b, _] = img.get_pixel(x, y).0;
                    if r < 100 && g < 100 && b < 100 {
                        sum += y as u64;
                        count += 1;
                    }
                }
            }
            assert!(count > 25, "Expected program icon near {mid}");
            sum as f32 / count as f32 / target.scale
        });
        // Sample both unread badges during the same hop as their tiles.
        // A detached overlay can look right at rest and lag during motion.
        let mut gaps = [0.; 3];
        for (index, mid) in [123., 155., 187.].into_iter().enumerate() {
            let mut sum = 0u64;
            let mut count = 0u64;
            for y in px(mid - 18.)..px(mid) {
                for x in px(32.)..px(41.) {
                    let [r, g, b, _] = img.get_pixel(x, y).0;
                    let ink = if index == 1 {
                        r.saturating_sub(g) > 72 && r.saturating_sub(b) > 65
                    } else {
                        b.saturating_sub(g) > 45 && b.saturating_sub(r) > 80
                    };
                    if ink {
                        sum += y as u64;
                        count += 1;
                    }
                }
            }
            assert!(count > 12, "Missing report dot near {mid}");
            gaps[index] = tiles[index] - sum as f32 / count as f32 / target.scale;
        }
        // The stationary Done tile provides a reference for the artwork's optical center.
        assert!(gaps.iter().all(|gap| (gap - gaps[2]).abs() < 1.25), "Badge detached: {gaps:?}");
        tiles
    };
    let start = std::time::Instant::now();
    let mut samples = Vec::new();
    while start.elapsed() < Duration::from_millis(5150) {
        let img = cx
            .background_executor()
            .spawn(async move { window_pixels(hwnd) })
            .await;
        samples.push(centers(&img));
        wait!(38);
    }
    let movement = |i: usize| {
        samples.iter().map(|row| row[i]).fold(f32::MIN, f32::max)
            - samples.iter().map(|row| row[i]).fold(f32::MAX, f32::min)
    };
    let heights = [0, 1, 2, 3].map(movement);
    eprintln!(
        "Tab hop measured from {} frames, lifts {heights:?}",
        samples.len()
    );
    if !crate::config::reduce_motion() {
        assert!((4.8..=7.6).contains(&heights[0]) && (4.8..=7.6).contains(&heights[1]));
        assert!(samples
            .iter()
            .all(|row| (row[1] - row[0] - 32.).abs() < 1.5));
    }
    assert!(heights[2] < 0.5 && heights[3] < 0.5);

    shot!("title");
    update(cx, &|v| {
        v.prefs.bounces_tab_icons = false;
        v.prefs.tab_style = TabStyle::Right;
    });
    shot!("right");
    update(cx, &|v| {
        v.prefs.bounces_tab_icons = true;
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.max_tab_icons = 0;
    });
    shot!("no-icons");
    update(cx, &|v| {
        v.prefs.max_tab_icons = 3;
        let s = v.active_session_mut().unwrap();
        s.selected_tab = s.tabs[1].id;
    });
    shot!("selected");
    assert!(!blocked.unseen() && failed.unseen());
    update(cx, &|v| {
        let s = v.active_session_mut().unwrap();
        s.selected_tab = s.tabs[0].id;
    });
    shot!("seen");
    assert!(!blocked.unseen());
    // A click in the close target of an unselected busy tab must only
    // open that tab's confirmation. Escape returns to the original selection.
    let check_close = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            let s = v.active_session().unwrap();
            assert_eq!(s.selected_tab, s.tabs[0].id);
            assert_eq!(
                v.close_prompt.as_ref().unwrap().scope,
                CloseScope::Tab(s.tabs[4].id)
            );
        })
        .unwrap();
    };
    let agent = view
        .update_in(cx, |v, _, _| {
            let id = v.active_session().unwrap().tabs[4].id;
            v.close_anchors.frame(id).unwrap()
        })
        .unwrap();
    let close_x = f32::from(agent.right()) - 16.75;
    let y = f32::from(agent.center().y);
    target.send(WM_MOUSEMOVE, f32::from(agent.center().x), y, false);
    shot!("top-hover");
    target.send(WM_MOUSEMOVE, close_x, y, false);
    shot!("top-close");
    target.click(close_x, y);
    wait!(320);
    check_close(cx);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    target.send(WM_MOUSEMOVE, 600., 300., false);
    update(cx, &|v| v.prefs.tab_style = TabStyle::Left);
    wait!(250);
    target.send(WM_MOUSEMOVE, 225., 219., false);
    shot!("side-close");
    target.click(225., 219.);
    wait!(300);
    check_close(cx);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    target.send(WM_MOUSEMOVE, 550., 320., false);
    wait!(250);
    view.update_in(cx, |v, _, _| assert!(v.close_prompt.is_none()))
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        *v.active_session_mut().unwrap() = old;
        v.prefs = prefs;
        cx.notify()
    })
    .unwrap();
    wait!(240);
    eprintln!("Top and side activity, seen status, muted and disabled motion, caption rotation and scrolling captured");
}
