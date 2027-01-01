//! Exercise Agents against a private local server. Offline console stubs
//! provide agent identities alongside ordinary cmd processes.
use super::*;
use fugue_protocol::SessionSnapshot;
use serde_json::json;

fn snapshot(c: &FugueClient, id: &str) -> SessionSnapshot {
    serde_json::from_value(
        c.call_rpc("session.view", json!({"session_id":id}))
            .unwrap(),
    )
    .unwrap()
}
fn start() -> (
    host_roundtrip::Sandbox,
    Arc<FugueClient>,
    SessionSnapshot,
    SessionSnapshot,
) {
    let mut server = host_roundtrip::Sandbox::new();
    let drafts = std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-draft-sessions");
    let root = if drafts {
        let root = server.dir.path();
        std::fs::write(root.join("isolated-switch"), "offline").unwrap();
        std::fs::copy(std::env::current_exe().unwrap(), root.join("claude.exe")).unwrap();
        std::fs::create_dir(root.join("Meridian")).unwrap();
        root.join("Meridian")
    } else {
        server.dir.path().to_owned()
    };
    let c = server.start_isolated(drafts);
    if drafts {
        let catalog = c
            .call_rpc("agent.catalog", json!({"models":false}))
            .unwrap();
        let agent = catalog["agents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == "claude")
            .unwrap();
        assert_eq!(
            std::path::Path::new(agent["executable"].as_str().unwrap())
                .canonicalize()
                .unwrap(),
            server.dir.path().join("claude.exe").canonicalize().unwrap()
        );
    }
    let visibility = std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-visible-panes");
    let fixtures = server.dir.path().join("offline-agents");
    std::fs::create_dir_all(&fixtures).unwrap();
    let cli = fixtures.join("codex.exe");
    std::fs::copy(std::env::current_exe().unwrap(), &cli).unwrap();
    let agent = || json!([cli, "--fugue-test-history", Uuid::new_v4().to_string()]);
    let shell = json!(["cmd.exe", "/d", "/q"]);
    let create = |name: &str, first: &str, extra: &[&str]| {
        let s: SessionSnapshot = serde_json::from_value(
            c.call_rpc(
                "session.create",
                json!({"label":name,"cwd":root,"command":agent(),"cols":96,"rows":28}),
            )
            .unwrap(),
        )
        .unwrap();
        c.call_rpc(
            "window.rename",
            json!({"window_id":s.windows[0].window_id,"label":first}),
        )
        .unwrap();
        for label in extra {
            let cmd = if *label == "Shell only" {
                shell.clone()
            } else {
                agent()
            };
            c.call_rpc("window.new",json!({"session_id":s.session_id,"cwd":root,"label":label,"command":cmd,"focus":false})).unwrap();
        }
        snapshot(&c, &s.session_id)
    };
    let a = create("Meridian", "Build notes", &["Review", "Release"]);
    let b = create(
        "Studio",
        "Planning",
        if visibility {
            &["Shell only", "Documentation"]
        } else {
            &["Documentation"]
        },
    );
    c.call_rpc("block.split",json!({"block_id":a.windows[1].blocks[0].block_id,"command":agent(),"cwd":root,"direction":"right","label":"Companion","focus":false})).unwrap();
    if visibility {
        c.call_rpc("block.split",json!({"block_id":a.windows[0].blocks[0].block_id,"command":shell,"cwd":root,"direction":"right","label":"Shell only","focus":true})).unwrap();
    }
    for _ in 0..100 {
        let a = snapshot(&c, &a.session_id);
        let b = snapshot(&c, &b.session_id);
        if a.windows
            .iter()
            .chain(&b.windows)
            .flat_map(|w| &w.blocks)
            .filter(|b| b.agent.as_deref() == Some("codex"))
            .count()
            == 6
        {
            return (server, c, a, b);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("Offline agent identities did not arrive")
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
    let (_server, client, a, b) = cx
        .background_executor()
        .spawn(async { std::panic::catch_unwind(start) })
        .await
        .unwrap();
    assert_eq!(a.windows.len(), 3);
    assert_eq!(a.windows[1].blocks.len(), 2);
    let first = SessionModel::from_server_snapshot(&a, client.clone()).unwrap();
    let second = SessionModel::from_server_snapshot(&b, client.clone()).unwrap();
    let ids = first.tabs[1].pane_ids();
    let panes = ids
        .iter()
        .map(|id| first.panes[id].clone())
        .collect::<Vec<_>>();
    let active = first.id;
    let mut sessions = vec![first, second];
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-sidebar") {
        // Shell-only sessions must retain their server slots when the Agents
        // menu moves either of the two visible sessions.
        for (i, label) in [(0, "Shell top"), (2, "Shell middle"), (4, "Shell bottom")] {
            let snap: SessionSnapshot = serde_json::from_value(
                client.call_rpc("session.create", json!({
                    "label": label, "cwd": a.cwd, "command": ["cmd.exe", "/d", "/q"],
                    "cols": 96, "rows": 28,
                })).unwrap()
            ).unwrap();
            sessions.insert(i, SessionModel::from_server_snapshot(&snap, client.clone()).unwrap());
        }
        let order: Vec<_> = sessions.iter().map(|s| s.server_session_id.as_ref().unwrap()).collect();
        client.call_rpc("session.reorder", json!({"session_ids": order})).unwrap();
    }
    view.update_in(cx, |v, w, cx| {
        v.active_session = active;
        v.sessions = sessions;
        v.local_server = Some(client.clone());
        v.prefs.follow_system = false;
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        v.focus_destination(w);
        deck::show(w, cx);
        cx.notify();
    })
    .unwrap();
    wait!(650);
    let mut handle = cx.update(|_, cx| deck::handle(cx).unwrap()).unwrap();
    let mut t = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    tile_roundtrip::activate(t, cx).await;
    macro_rules! shot {
        ($key:literal) => {{
            wait!(235);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("deck-tabs-", $key)) })
                .await;
        }};
    }
    macro_rules! state {
        () => {
            handle.update(cx, |v, _, _| v.sidebar_probe()).unwrap()
        };
    }
    macro_rules! down {
        ($y:expr) => {{
            t.send(WM_MOUSEMOVE, 93., $y, false);
            t.send(WM_LBUTTONDOWN, 93., $y, true);
            wait!(55);
        }};
    }
    macro_rules! drag {
        ($x:expr,$y:expr) => {{
            t.send(WM_MOUSEMOVE, $x, $y, true);
            wait!(64);
        }};
    }
    macro_rules! up {
        ($x:expr,$y:expr) => {{
            t.send(WM_LBUTTONUP, $x, $y, false);
            wait!(340);
            for _ in 0..30 {
                if !state!().2 {
                    break;
                }
                wait!(60);
            }
            assert!(!state!().2);
        }};
    }
    let order = |id: &str| {
        snapshot(&client, id)
            .windows
            .into_iter()
            .map(|w| w.window_id)
            .collect::<Vec<_>>()
    };
    let before = order(&a.session_id);
    let other = order(&b.session_id);
    let original = state!().0;
    assert_eq!(original.len(), 2, "{original:?}");
    assert_eq!(original[0].1.len(), 3);
    let start = original[0].1[1] + 13.;
    let last = original[0].1[2];
    let head = original[1].0;
    macro_rules! footer {
        () => {
            handle.update(cx, |v, _, _| v.footer_probe()).unwrap()
        };
    }
    macro_rules! key {
        ($s:expr) => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx);
                })
                .unwrap();
            wait!(120);
        }};
    }

    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-reading") {
        macro_rules! location {
            () => {
                handle.update(cx, |v, _, _| v.reader_position()).unwrap()
            };
        }
        macro_rules! sample {
            () => {
                handle.update(cx, |v, _, _| v.reader_sample()).unwrap()
            };
        }
        macro_rules! deliver {
            ($n:expr, $suffix:expr) => {{
                handle
                    .update(cx, |v, _, cx| v.reader_fixture($n, $suffix, cx))
                    .unwrap();
                wait!(185);
            }};
        }
        macro_rules! scroll {
            ($y:expr) => {{
                handle.update(cx, |v, _, cx| v.reader_move($y, cx)).unwrap();
                wait!(185);
            }};
        }
        let same = |a: Option<(String, f32)>, b: Option<(String, f32)>| {
            let (a, b) = (a.unwrap(), b.unwrap());
            assert_eq!(a.0, b.0);
            assert!((a.1 - b.1).abs() < 1.1, "{a:?} {b:?}");
        };
        key!("ctrl-3");
        let review = state!().3.unwrap();
        // Move into a previously unmeasured part of a long transcript. A
        // streamed tail must neither rebuild history nor shift the reader.
        deliver!(400, "");
        assert!(sample!().1 <= 2.);
        macro_rules! thumb {
            () => { handle.update(cx, |v, _, _| v.reader_thumb()).unwrap() }
        }
        let (x, y, _) = thumb!();
        t.send(WM_MOUSEMOVE, x, y, false);
        wait!(90);
        t.send(WM_LBUTTONDOWN, x, y, true);
        wait!(110);
        assert!(thumb!().2, "conversation thumb did not capture the press");
        drag!(x - 100., y - 220.);
        t.send(WM_LBUTTONUP, x - 100., y - 220., false);
        wait!(210);
        let (_, moved, held) = thumb!();
        assert!(!held && moved < y - 100. && sample!().0, "thumb did not move");
        let before_page = sample!().1;
        t.click(x, moved - 55.);
        wait!(210);
        assert!(sample!().1 > before_page, "click above thumb did not page up");
        scroll!(Some(14_000.));
        let anchor = location!().1;
        assert!(anchor.is_some());
        deliver!(400, " Updated.");
        same(anchor, location!().1);
        let built = handle.update(cx, |v, _, _| v.reader_built_rows()).unwrap();
        eprintln!("Long transcript built {built} of 400 rows");
        assert!((1..60).contains(&built));
        let (x, y) = sample!().3;
        t.click(x, y);
        wait!(230);
        assert!(sample!().1 <= 2.);
        deliver!(32, "");
        shot!("read-bottom");
        assert!(!sample!().0 && sample!().1 <= 2., "{:?}", sample!());
        scroll!(Some(428.));
        shot!("read-history");
        let old = location!().1;
        assert!(old.is_some() && sample!().1 > 100.);
        key!("ctrl-5");
        assert_ne!(state!().3, Some(review));
        assert_eq!(location!().0, 0);
        shot!("read-other");
        key!("ctrl-3");
        shot!("read-preview");
        assert_eq!(state!().3, Some(review));
        let preview = location!();
        assert!(!preview.2 && preview.3 && preview.0 == 32, "{preview:?}");
        same(old.clone(), preview.1);
        deliver!(32, "");
        shot!("read-stable");
        same(old.clone(), location!().1);
        assert!(location!().3);
        deliver!(34, " A new review is ready.");
        shot!("read-new");
        assert!(
            !sample!().0 && sample!().1 <= 2. && !location!().3,
            "{:?}",
            sample!()
        );
        scroll!(Some(428.));
        key!("ctrl-5");
        key!("ctrl-3");
        same(old, location!().1);
        scroll!(Some(819.));
        let moved = location!().1;
        assert!(moved.is_some() && !location!().3, "{:?}", location!());
        shot!("read-scroll");
        deliver!(34, " The review is complete and ready to share.");
        same(moved.clone(), location!().1);
        shot!("read-hold");
        key!("ctrl-5");
        key!("ctrl-3");
        scroll!(None);
        deliver!(36, "");
        same(moved, location!().1);
        assert!(!location!().3);
        shot!("read-late");
        let (x, y) = sample!().3;
        t.click(x, y);
        shot!("read-jump");
        assert!(!sample!().0 && sample!().1 <= 2., "{:?}", sample!());
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(520);
        scroll!(Some(542.));
        key!("ctrl-5");
        key!("ctrl-3");
        assert!(location!().3);
        shot!("read-dark");
        deliver!(36, " 已完成检查，所有更改都已保存。");
        shot!("read-stream");
        assert!(!sample!().0 && sample!().1 <= 2. && !location!().3);
        // The conversation and bottom composer use the whole column. Opening
        // and closing the sidebar must preserve the first visible message.
        macro_rules! widths {
            () => {
                handle.update(cx, |v, _, _| v.column_probe()).unwrap()
            };
        }
        scroll!(Some(428.));
        let narrow = widths!();
        let anchor = location!().1;
        assert_eq!(narrow.0, narrow.1);
        shot!("width-narrow");
        key!("ctrl-b");
        wait!(405);
        let wide = widths!();
        assert!(
            wide.1 > 820. && wide.0 == wide.1 && wide.1 > narrow.1 + 210.,
            "{narrow:?} {wide:?}"
        );
        same(anchor.clone(), location!().1);
        shot!("width-wide");
        key!("ctrl-b");
        wait!(310);
        assert_eq!(widths!(), narrow);
        same(anchor, location!().1);
        shot!("width-restored");
        for case in ["thought", "burst", "diff"] {
            macro_rules! fold {
                ($end:expr) => {
                    handle
                        .update(cx, |v, _, _| v.reader_fold_point(case, $end))
                        .unwrap()
                };
            }
            handle
                .update(cx, |v, _, cx| v.reader_fold_case(case, cx))
                .unwrap();
            wait!(280);
            let (open, x, y, before) = fold!(false);
            assert!(
                !open && before > 200. && (55.0..690.0).contains(&y),
                "{case} {:?}",
                fold!(false)
            );
            match case {
                "thought" => shot!("fold-thought"),
                "burst" => shot!("fold-burst"),
                _ => shot!("fold-diff"),
            }
            t.click(x, y);
            wait!(235);
            let after = fold!(false);
            assert!(
                after.0 && (before - after.3).abs() < 1.1 && sample!().0 && sample!().1 > 660.,
                "{case} {before} {after:?} {:?}",
                sample!()
            );
            match case {
                "thought" => shot!("fold-thought-open"),
                "burst" => shot!("fold-burst-open"),
                _ => shot!("fold-diff-open"),
            }
            // Read from inside the expanded section. Stay away from the bottom
            // so merely clamping to the shorter document cannot pass this check.
            let distance = if case == "thought" { 62. } else { 56. };
            let offset = after.3 + sample!().1 - distance;
            scroll!(Some(offset));
            let (open, x, y, _) = fold!(true);
            assert!(
                open && (55.0..690.0).contains(&y),
                "{case} {:?}",
                fold!(true)
            );
            match case {
                "thought" => shot!("fold-thought-end"),
                "burst" => shot!("fold-burst-end"),
                _ => shot!("fold-diff-end"),
            }
            t.click(x, y);
            wait!(270);
            let closed = fold!(false);
            assert!(
                !closed.0 && (sample!().1 - distance).abs() < 1.1,
                "{case} {closed:?} {:?}",
                sample!()
            );
            if case != "thought" {
                assert!((closed.2 - y).abs() < 1.1, "{case} {closed:?} {y}");
            }
            match case {
                "thought" => shot!("fold-thought-closed"),
                "burst" => shot!("fold-burst-closed"),
                _ => shot!("fold-diff-closed"),
            }
            wait!(225);
            assert!(sample!().0 && (sample!().1 - distance).abs() < 1.1);
        }
        // At the actual bottom a settled collapse resumes following.
        let (x, y) = sample!().3;
        t.click(x, y);
        wait!(230);
        let (_, x, y, _) = handle
            .update(cx, |v, _, _| v.reader_fold_point("diff", false))
            .unwrap();
        t.click(x, y);
        wait!(240);
        let (x, y) = sample!().3;
        t.click(x, y);
        wait!(250);
        let (open, x, y, _) = handle
            .update(cx, |v, _, _| v.reader_fold_point("diff", true))
            .unwrap();
        assert!(open && sample!().1 <= 2.);
        t.click(x, y);
        wait!(890);
        assert!(!sample!().0 && sample!().1 <= 2., "{:?}", sample!());
        shot!("fold-settled");
        handle.update(cx, |v, _, cx| v.reader_sections(cx)).unwrap();
        shot!("wheel-start");
        macro_rules! section {
            ($table:expr) => {
                handle
                    .update(cx, |v, _, _| v.section_probe($table))
                    .unwrap()
            };
        }
        for table in [false, true] {
            let (x, y, initial, room, top) = section!(table);
            assert!(
                room > 100. && initial == 0. && (65.0..680.).contains(&y),
                "{table} {:?}",
                section!(table)
            );
            let other_x = section!(!table).2;
            strip_scroll::send_wheel(
                t,
                x,
                y,
                120,
                windows_sys::Win32::UI::WindowsAndMessaging::WM_MOUSEHWHEEL,
            );
            wait!(220);
            let moved = section!(table);
            assert!(
                moved.2 < -1. && moved.4 == top && section!(!table).2 == other_x,
                "{table} {moved:?}"
            );
            if table {
                shot!("wheel-grid");
            } else {
                shot!("wheel-code");
            }
            strip_scroll::wheel(t, x, y, 120);
            wait!(200);
            let vertical = section!(table);
            assert!(
                vertical.2 == moved.2 && vertical.4 > top && sample!().0,
                "{table} {vertical:?}"
            );
            if table {
                shot!("wheel-grid-up");
            } else {
                shot!("wheel-code-up");
            }
            let (x, y) = sample!().3;
            t.click(x, y);
            wait!(235);
            assert!(sample!().1 <= 2. && section!(table).2 == moved.2);
        }
        shot!("wheel-back");
        handle
            .update(cx, |v, _, cx| v.reader_quote_case(cx))
            .unwrap();
        wait!(410);
        let mut point = |i| {
            handle
                .update(cx, |v, _, _| v.transcript_point("Check the window", i))
                .unwrap()
                .unwrap()
        };
        let (start, y) = point(0);
        let (end, _) = point("Check the window".len());
        t.send(WM_MOUSEMOVE, start, y, false);
        wait!(160);
        t.send(WM_LBUTTONDOWN, start, y, true);
        wait!(55);
        t.send(WM_MOUSEMOVE, end, y, true);
        wait!(100);
        t.send(WM_LBUTTONUP, end, y, false);
        shot!("quote-selected");
        let (x, y) = handle
            .update(cx, |v, _, _| {
                assert_eq!(
                    v.transcript_selection().as_deref(),
                    Some("Check the window")
                );
                v.reader_quote_button()
            })
            .unwrap();
        t.click(x, y);
        shot!("quote-previous");
        let quoted = handle
            .update(cx, |v, _, _| v.outgoing_prompt().unwrap())
            .unwrap();
        assert!(quoted.contains("> Quoting part of Claude Code's reply (from this conversation with Claude Code, before the agent was switched):\n> Check the window"),"{quoted:?}");
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);

        // Connect over the real remote transport. The server owns the log
        // and supplies an 80-turn tail followed by a single earlier page.
        let (_sandbox, _pane, record, peer, info, session) = cx.background_executor()
            .spawn(async {
                let (sandbox, pane) = find_agent::server_pane_with_history(44);
                let record = sandbox.sidebar_record();
                let (peer, _) = FugueClient::connect_remote(&record).unwrap();
                let info = peer.fetch_info().unwrap();
                let snap = peer.fetch_state().unwrap().sessions.remove(0);
                (sandbox, pane, record, peer, info, snap)
            }).await;
        let session = SessionModel::from_server_snapshot(&session, peer.clone()).unwrap();
        assert_eq!(session.remote_host_id, Some(record.id));
        view.update_in(cx, |v, _, cx| {
            v.remote_hosts.push(RemoteHostRuntime {
                record,
                status: RemoteHostStatus::Connected(info),
                client: Some(peer),
            });
            v.active_session = session.id;
            v.sessions = vec![session];
            cx.notify();
        }).unwrap();
        for _ in 0..100 {
            if sample!().2.is_some() { break; }
            wait!(100);
        }
        assert!(sample!().2.is_some(), "remote paging control missing: {:?}", location!());
        scroll!(Some(0.));
        shot!("read-remote-before");
        let initial = location!().0;
        let (x, y) = sample!().2.unwrap();
        t.click(x, y);
        for _ in 0..80 {
            if location!().0 > initial && sample!().2.is_none() { break; }
            wait!(100);
        }
        assert!(location!().0 > initial && sample!().2.is_none(), "remote page not prepended: {:?}", location!());
        scroll!(Some(0.));
        shot!("read-remote-after");
        eprintln!("Remote earlier page passed: {} to {} turns", initial, location!().0);
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-motion") {
        macro_rules! motion {
            () => {
                handle.update(cx, |v, _, _| v.motion_state()).unwrap()
            };
        }
        macro_rules! pose {
            ($key:literal, $seconds:expr) => {{
                // Hold a real frame at a known elapsed time. Both keyboard and
                // pointer events are still dispatched to the native window.
                gpui::AnyWindowHandle::from(handle)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
                    })
                    .unwrap();
                handle
                    .update(cx, |v, _, cx| v.sample_transition(Some($seconds), cx))
                    .unwrap();
                wait!(95);
            }};
        }
        macro_rules! settle {
            () => {{
                handle
                    .update(cx, |v, _, cx| v.sample_transition(None, cx))
                    .unwrap();
                wait!(430);
                assert!(!motion!().3);
            }};
        }
        macro_rules! input {
            ($text:literal) => {{
                handle
                    .update(cx, |v, w, cx| v.replace_text_in_range(None, $text, w, cx))
                    .unwrap();
                wait!(110);
            }};
        }
        let release = view
            .update_in(cx, |v, _, _| v.sessions[0].tabs[2].focused_pane)
            .unwrap();
        key!("ctrl-3");
        assert_eq!(state!().3, Some(ids[1]));
        t.send(WM_MOUSEMOVE, 410., 564., false);
        shot!("motion-side");
        pose!("ctrl-b", 0.060);
        assert!((motion!().0 - 0.494).abs() < 0.003, "{:?}", motion!());
        shot!("motion-clip");
        t.click(65., 91.);
        wait!(220);
        assert_eq!(state!().3, Some(ids[1]));
        key!("ctrl-b");
        assert_eq!(motion!(), (1., 0., false, false));
        t.send(WM_MOUSEMOVE, 410., 564., false);
        shot!("motion-reopen");
        key!("ctrl-b");
        wait!(415);
        assert_eq!(motion!(), (0., 0., false, false));
        shot!("motion-hidden");
        key!("ctrl-b");
        key!("ctrl-l");
        input!("draft");
        pose!("ctrl-k", 0.045);
        assert!(motion!().1 > 0.25 && motion!().1 < 0.65);
        shot!("motion-in");
        settle!();
        assert_eq!(motion!(), (1., 1., false, false));
        input!("studio");
        shot!("motion-search");
        pose!("escape", 0.045);
        assert!(motion!().2 && motion!().1 > 0.2 && motion!().1 < 0.7);
        input!("中文");
        let d = handle
            .update(cx, |v, _, _| v.draft_state())
            .unwrap()
            .unwrap();
        assert!(d.1 && d.0 == "draft中文", "{:?}", d.0);
        shot!("motion-out");
        let before_alpha = motion!().1;
        pose!("ctrl-k", 0.);
        assert!((motion!().1 - before_alpha).abs() < 0.001 && !motion!().2);
        assert_eq!(
            handle.update(cx, |v, _, _| v.command_state()).unwrap(),
            // Six live threads, seven global commands and the terminal drawer.
            Some((14, 0))
        );
        shot!("motion-reverse");
        settle!();
        pose!("escape", 0.048);
        assert!(motion!().2);
        t.click(83., last);
        wait!(260);
        assert_eq!(state!().3, Some(release));
        assert!(motion!().2);
        settle!();
        shot!("motion-click");
        view.update_in(cx, |v, _, cx| {
            v.prefs.motion = Motion::Off;
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(520);
        pose!("ctrl-k", 0.);
        assert_eq!(motion!(), (1., 1., false, false));
        shot!("motion-off");
        pose!("escape", 0.);
        assert_eq!(motion!(), (1., 0., false, false));
        pose!("ctrl-b", 0.);
        assert_eq!(motion!(), (0., 0., false, false));
        shot!("motion-quiet");
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-preferences") {
        macro_rules! prefs {
            () => {
                cx.update(|_, cx| server_window::agents_handle(cx)).unwrap()
            };
        }
        macro_rules! settings_shot {
            ($settings:expr, $key:literal, $page:expr) => {{
                wait!(400);
                let hwnd = $settings
                    .update(cx, |settings, w, cx| {
                        let owner = settings.standalone.as_ref().unwrap().read(cx);
                        assert_eq!(
                            settings.agents_parent.unwrap().window_id(),
                            handle.window_id()
                        );
                        assert!(
                            settings.native_title.starts_with("Fugue Agents "),
                            "{}",
                            settings.native_title
                        );
                        assert_eq!(owner.settings_page, $page);
                        assert!(owner.search.server_only && owner.sessions.is_empty());
                        if !owner.search.active() {
                            assert_eq!(owner.search.sidebar().len(), 5);
                        }
                        assert!(owner.local_server.is_none());
                        assert_eq!(
                            owner.settings_window.unwrap().window_id(),
                            Window::window_handle(w).window_id()
                        );
                        own_handle(w)
                    })
                    .unwrap();
                cx.background_executor()
                    .spawn(async move { capture(hwnd, concat!("deck-tabs-prefs-", $key)) })
                    .await;
            }};
        }
        macro_rules! close_prefs {
            ($settings:expr) => {{
                gpui::AnyWindowHandle::from($settings)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(), cx);
                    })
                    .unwrap();
                for _ in 0..24 {
                    wait!(60);
                    if prefs!().is_none()
                        && handle.update(cx, |_, w, _| w.is_window_active()).unwrap()
                    {
                        break;
                    }
                }
                assert!(prefs!().is_none());
                assert!(
                    handle.update(cx, |_, w, _| w.is_window_active()).unwrap(),
                    "Settings did not return focus to Agents"
                );
            }};
        }
        let docs = view
            .update_in(cx, |v, _, _| v.sessions[1].tabs[1].focused_pane)
            .unwrap();
        t.send(WM_MOUSEMOVE, 110., 520., false);
        key!("ctrl-3");
        key!("ctrl-k");
        assert_eq!(
            handle.update(cx, |v, _, _| v.command_state()).unwrap(),
            // Six live threads, seven global commands and the terminal drawer.
            Some((14, 0))
        );
        shot!("prefs-list");
        handle
            .update(cx, |v, w, cx| {
                v.replace_text_in_range(None, "local studio codex", w, cx)
            })
            .unwrap();
        wait!(180);
        key!("down");
        assert_eq!(
            handle.update(cx, |v, _, _| v.command_state()).unwrap(),
            Some((2, 1))
        );
        shot!("prefs-match");
        key!("enter");
        assert_eq!(state!().3, Some(docs));
        shot!("prefs-current");
        assert!(prefs!().is_none());
        macro_rules! tip {
            () => {
                handle.update(cx, |v, _, _| (v.tips.visible_title(), v.tips.visible_key())).unwrap()
            };
        }
        // Enter a real toolbar hit area, hold still through the initial
        // delay and move directly to a different command without a gap.
        t.send(WM_MOUSEMOVE, 106., 25., false);
        wait!(190);
        assert_eq!(tip!(), (None, None));
        wait!(710);
        assert_eq!(tip!(), (Some("Hide Sidebar".into()), Some("Ctrl+B".into())));
        shot!("prefs-tip");
        let sidebar = handle.update(cx, |v, _, _| v.toolbar_width()).unwrap();
        t.send(WM_MOUSEMOVE, sidebar - 54., 25., false);
        wait!(155);
        assert_eq!(tip!(), (Some("Command Palette".into()), Some("Ctrl+K".into())));
        shot!("prefs-tip-switch");
        t.send(WM_MOUSEMOVE, 1368., 500., false);
        wait!(180);
        assert_eq!(tip!(), (None, None));
        t.send(WM_MOUSEMOVE, 106., 25., false);
        wait!(215);
        assert_eq!(tip!().1.as_deref(), Some("Ctrl+B"));
        key!("escape");
        assert_eq!(tip!(), (None, None));
        t.send(WM_MOUSEMOVE, 110., 520., false);
        key!("ctrl-,");
        let settings = prefs!().unwrap();
        settings
            .update(cx, |s, _, cx| {
                s.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    v.prefs.language = Language::English;
                    v.prefs.dark_mode = false;
                    v.prefs.follow_system = false;
                    assert!(v.settings_back.is_empty());
                    cx.notify();
                });
            })
            .unwrap();
        settings_shot!(settings, "general", SettingsTab::AgentsGeneral);
        let (target, center) = settings
            .update(cx, |_, w, _| (LightTarget::new(w), agents_settings::PICKER_CENTER.get().unwrap()))
            .unwrap();
        target.click(center.x.into(), center.y.into());
        settings_shot!(settings, "choices", SettingsTab::AgentsGeneral);
        macro_rules! prefs_key {
            ($key:literal) => {{
                gpui::AnyWindowHandle::from(settings)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
                    })
                    .unwrap();
                wait!(140);
            }};
        }
        prefs_key!("down");
        prefs_key!("enter");
        settings_shot!(settings, "ctrl-enter", SettingsTab::AgentsGeneral);
        assert_eq!(
            handle.update(cx, |v, _, _| v.send_shortcut).unwrap(),
            SendShortcut::CommandEnter
        );
        assert_eq!(SendShortcut::load(), SendShortcut::CommandEnter);
        settings
            .update(cx, |s, _, cx| {
                s.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    v.focus_search(true);
                    v.insert_search("composer enter");
                    cx.notify();
                });
            })
            .unwrap();
        settings_shot!(settings, "search", SettingsTab::Search);
        prefs_key!("enter");
        settings
            .update(cx, |s, _, cx| {
                s.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    assert_eq!(v.settings_page, SettingsTab::AgentsGeneral);
                    server_window::jump(v, server_window::Jump::Server);
                    cx.notify();
                });
            })
            .unwrap();
        settings_shot!(settings, "server", SettingsTab::Server);
        settings
            .update(cx, |s, _, cx| {
                s.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    server_window::jump(v, server_window::Jump::Integrations);
                    cx.notify();
                });
            })
            .unwrap();
        settings_shot!(settings, "integrations", SettingsTab::Integrations);
        tile_roundtrip::activate(t, cx).await;
        key!("ctrl-,");
        assert_eq!(prefs!().unwrap().window_id(), settings.window_id());
        settings_shot!(settings, "reuse", SettingsTab::Integrations);
        assert!(settings.update(cx, |_, w, _| w.is_window_active()).unwrap());
        close_prefs!(settings);
        assert_eq!(state!().3, Some(docs));
        shot!("prefs-return");
        key!("ctrl-l");
        handle
            .update(cx, |v, w, cx| v.replace_text_in_range(None, "first", w, cx))
            .unwrap();
        key!("enter");
        assert_eq!(
            handle.update(cx, |v, _, _| v.draft_state().unwrap().0).unwrap(),
            "first\n"
        );
        let test_client = client.clone();
        cx.background_executor().spawn(async move {
            test_client.fetch_info().unwrap();
            assert_eq!(test_client.side_question_support(), (true, true));
        }).await;
        handle.update(cx, |v, _, cx| v.sample_side_chat(true, cx)).unwrap();
        shot!("prefs-side-wait");
        handle.update(cx, |v, _, cx| v.sample_side_chat(false, cx)).unwrap();
        shot!("prefs-side-ready");
        let center = handle.update(cx, |v, _, _| v.follow_center()).unwrap();
        t.click(center.x.into(), center.y.into());
        wait!(185);
        handle.update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "Check the sidebar too", w, cx);
        }).unwrap();
        key!("enter");
        shot!("prefs-side-draft");
        assert!(handle.update(cx, |v, _, _| v.check_follow(false)).unwrap());
        // A fixture ID has no corresponding chat on the isolated server.
        // Its real /btw handler refuses the follow-up without sending input.
        key!("ctrl-enter");
        for _ in 0..60 {
            wait!(90);
            if handle.update(cx, |v, _, _| v.check_follow(true)).unwrap() { break; }
        }
        assert!(handle.update(cx, |v, _, _| v.check_follow(true)).unwrap());
        shot!("prefs-side-gone");
        key!("ctrl-l");
        key!("ctrl-a");
        key!("backspace");
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(470);
        key!("ctrl-k");
        shot!("prefs-night");
        key!("escape");
        // Wait for the exiting palette to stop occluding the toolbar. The
        // tip's cold delay starts with the first unoccluded hit test.
        for _ in 0..24 {
            if !handle.update(cx, |v, _, _| v.motion_state().3).unwrap() { break; }
            wait!(50);
        }
        assert_eq!(handle.update(cx, |v, _, _| v.motion_state().1).unwrap(), 0.);
        t.send(WM_MOUSEMOVE, 110., 520., false);
        wait!(100);
        let x = handle.update(cx, |v, _, _| v.toolbar_width()).unwrap() - 24.;
        t.send(WM_MOUSEMOVE, x, 25., false);
        for _ in 0..32 {
            wait!(60);
            if tip!().1.is_some() { break; }
        }
        assert_eq!(tip!().1.as_deref(), Some("Ctrl+T"), "{:?}",
            handle.update(cx, |v, w, _| (w.is_window_active(), w.is_window_hovered(),
                w.mouse_position(), v.tips.button_held(), v.motion_state())).unwrap());
        shot!("prefs-tip-night");
        t.send(WM_MOUSEMOVE, 110., 520., false);
        key!("ctrl-,");
        let second = prefs!().unwrap();
        assert_ne!(settings.window_id(), second.window_id());
        second
            .update(cx, |s, _, cx| {
                s.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    v.prefs.dark_mode = true;
                    v.prefs.follow_system = false;
                    v.prefs.language = Language::SimplifiedChinese;
                    assert!(v.settings_back.is_empty());
                    cx.notify();
                });
            })
            .unwrap();
        settings_shot!(second, "reopened", SettingsTab::AgentsGeneral);
        assert_eq!(
            second.update(cx, |s, _, cx| s.standalone.as_ref().unwrap().read(cx).search.agents).unwrap(),
            Some(SendShortcut::CommandEnter)
        );
        close_prefs!(second);
        assert_eq!(state!().3, Some(docs));
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        assert!(view
            .update_in(cx, |v, _, _| v.settings_window.is_none())
            .unwrap());
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-navigation") {
        let (build, release, planning, docs) = view
            .update_in(cx, |v, _, _| {
                let a = &v.sessions[0].tabs;
                let b = &v.sessions[1].tabs;
                (
                    a[0].focused_pane,
                    a[2].focused_pane,
                    b[0].focused_pane,
                    b[1].focused_pane,
                )
            })
            .unwrap();
        t.send(WM_MOUSEMOVE, 110., 520., false);
        key!("ctrl-1");
        assert_eq!(state!().3, Some(build));
        key!("ctrl-[");
        assert_eq!(state!().3, Some(docs));
        shot!("jump-last");
        key!("ctrl-]");
        assert_eq!(state!().3, Some(build));
        shot!("jump-first");
        key!("ctrl-3");
        assert_eq!(state!().3, Some(ids[1]));
        key!("ctrl-9");
        assert_eq!(state!().3, Some(ids[1]));
        shot!("jump-split");
        key!("left");
        wait!(410);
        assert_eq!(state!().3, Some(ids[1]));
        shot!("jump-closed");
        key!("ctrl-5");
        assert_eq!(state!().3, Some(planning));
        shot!("jump-other");
        key!("ctrl-[");
        wait!(430);
        assert_eq!(state!().3, Some(release));
        shot!("jump-open");
        key!("ctrl-t");
        wait!(540);
        let draft = state!().3.unwrap();
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.session_drafts().len())
                .unwrap(),
            1
        );
        handle
            .update(cx, |v, _, cx| v.sample_pending_catalog(cx))
            .unwrap();
        wait!(260);
        key!("ctrl-shift-m");
        wait!(310);
        assert!(handle
            .update(cx, |v, w, _| v.model_state(w))
            .unwrap()
            .is_some());
        key!("ctrl-1");
        assert_eq!(state!().3, Some(draft));
        assert!(handle
            .update(cx, |v, w, _| v.model_state(w))
            .unwrap()
            .is_some());
        shot!("jump-model");
        key!("escape");
        wait!(370);
        key!("ctrl-k");
        wait!(330);
        // Six live rows and seven global commands. The draft is not a thread.
        assert_eq!(
            handle.update(cx, |v, _, _| v.command_state()).unwrap(),
            Some((13, 0))
        );
        shot!("jump-palette");
        key!("escape");
        key!("ctrl-[");
        assert_eq!(state!().3, Some(build));
        key!("ctrl-5");
        assert_eq!(state!().3, Some(planning));
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.session_drafts().len())
                .unwrap(),
            1
        );
        shot!("jump-skip");
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(430);
        key!("ctrl-2");
        assert_eq!(state!().3, Some(ids[0]));
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        shot!("jump-night");
        return;
    }

    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-selection") {
        let pref = FuguePreferences::config_path().with_file_name("agents-selection.json");
        let chosen = || {
            let data: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&pref).unwrap()).unwrap();
            Uuid::parse_str(data["key"]["pane"].as_str().unwrap()).unwrap()
        };
        let (planning, docs, release) = view
            .update_in(cx, |v, _, _| {
                let studio = &v.sessions[1];
                let one = &v.sessions[0];
                (
                    studio.tabs[0].focused_pane,
                    studio.tabs[1].focused_pane,
                    one.panes[&one.tabs[2].focused_pane].clone(),
                )
            })
            .unwrap();
        t.click(94., start);
        wait!(410);
        assert_eq!(state!().3, Some(ids[1]));
        assert_eq!(chosen(), ids[1]);
        t.send(WM_MOUSEMOVE, 111., 527., false);
        shot!("select-split");
        drop(_pointer);
        key!("ctrl-w");
        wait!(350);
        cx.update(|_, cx| assert!(deck::handle(cx).is_none()))
            .unwrap();
        // Move the entire split while Agents is closed, without changing
        // Terminal selection. Keep the same underlying PTY subscriptions.
        client
            .call_rpc(
                "window.move",
                json!({"window_id":before[1],"to_session_id":b.session_id,"index":2,"focus":false}),
            )
            .unwrap();
        let left = snapshot(&client, &a.session_id);
        let right = snapshot(&client, &b.session_id);
        assert_eq!(right.windows[2].window_id, before[1]);
        view.update_in(cx, |v, w, cx| {
            let panes = v
                .sessions
                .iter()
                .flat_map(|s| s.panes.iter().map(|(k, v)| (*k, v.clone())))
                .collect();
            let mut left = SessionModel::load_snapshot(&left, client.clone(), &panes).unwrap();
            let mut right = SessionModel::load_snapshot(&right, client.clone(), &panes).unwrap();
            left.selected_tab = left.tabs[0].id;
            right.selected_tab = right.tabs[0].id;
            v.active_session = left.id;
            v.sessions = vec![left, right];
            let mut unseen = fugue_protocol::BlockActivity::idle(0);
            unseen.phase = fugue_protocol::Phase::Done;
            unseen.seen = false;
            *release.activity.lock().unwrap() = Some(unseen);
            deck::show(w, cx);
            cx.notify();
        })
        .unwrap();
        wait!(630);
        handle = cx.update(|_, cx| deck::handle(cx).unwrap()).unwrap();
        t = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
        let _pointer = tile_roundtrip::FixturePointer::new(t);
        tile_roundtrip::activate(t, cx).await;
        wait!(450);
        assert_eq!(state!().3, Some(ids[1]));
        let moved = state!().0;
        assert_eq!(moved[1].1.len(), 3);
        t.send(WM_MOUSEMOVE, 110., 520., false);
        shot!("select-restored");
        let y = moved[1].1[1];
        t.click(94., y);
        wait!(370);
        assert_eq!(state!().3, Some(docs));
        assert_eq!(chosen(), docs);
        shot!("select-docs");
        t.click(238., y);
        wait!(410);
        view.update_in(cx, |v, w, cx| {
            if let Some(prompt) = v.close_prompt.as_ref() {
                assert_eq!(prompt.scope, CloseScope::Tab(v.sessions[1].tabs[1].id));
                v.confirm_close(w, cx);
            }
            assert_eq!(v.sessions[1].tabs.len(), 2);
        })
        .unwrap();
        tile_roundtrip::activate(t, cx).await;
        t.send(WM_MOUSEMOVE, 110., 520., false);
        wait!(560);
        assert_eq!(state!().3, Some(planning));
        assert_eq!(
            chosen(),
            docs,
            "automatic fallback wrote over an explicit selection"
        );
        shot!("select-fallback");
        let review = state!().0[1].1[1];
        t.click(90., review - 14.);
        wait!(340);
        assert_eq!(chosen(), ids[0]);
        key!("down");
        wait!(350);
        assert_eq!(state!().3, Some(ids[1]));
        assert_eq!(chosen(), ids[1]);
        shot!("select-keyboard");
        key!("ctrl-t");
        wait!(460);
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.session_drafts().len())
                .unwrap(),
            1
        );
        assert_eq!(chosen(), ids[1]);
        t.send(WM_MOUSEMOVE, 110., 520., false);
        shot!("select-draft");
        t.click(238., review + 48.);
        wait!(520);
        assert!(handle
            .update(cx, |v, _, _| v.session_drafts().is_empty())
            .unwrap());
        assert_eq!(state!().3, Some(planning));
        assert_eq!(chosen(), planning);
        shot!("select-back");
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(480);
        assert_eq!(state!().3, Some(planning));
        assert!(release.unseen());
        assert_eq!(order(&b.session_id), [other[0].clone(), before[1].clone()]);
        shot!("select-night");
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-visible-panes") {
        macro_rules! listed {
            () => {
                handle.update(cx, |v, _, _| v.visible_panes()).unwrap()
            };
        }
        let (mixed, shell, planning, docs) = view
            .update_in(cx, |v, _, _| {
                let session = &v.sessions[0];
                let mixed = session.tabs[0].pane_ids();
                assert_eq!(mixed.len(), 2);
                let agent = mixed
                    .iter()
                    .copied()
                    .find(|id| session.panes[id].is_deck_agent())
                    .unwrap();
                assert_eq!(
                    mixed
                        .iter()
                        .filter(|id| session.panes[id].is_deck_agent())
                        .count(),
                    1
                );
                let studio = &v.sessions[1];
                (
                    agent,
                    studio.tabs[1].focused_pane,
                    studio.tabs[0].focused_pane,
                    studio.tabs[2].focused_pane,
                )
            })
            .unwrap();
        assert_eq!(original[1].1.len(), 2);
        let initial = listed!();
        assert_eq!(initial.len(), 6);
        assert_eq!(initial[0], (mixed, None));
        assert_eq!(initial[1], (ids[0], Some((1, 2))));
        assert_eq!(initial[2], (ids[1], Some((2, 2))));
        assert_eq!(initial[4], (planning, None));
        assert_eq!(initial[5], (docs, None));
        t.click(92., original[0].1[0]);
        wait!(350);
        assert_eq!(state!().3, Some(mixed));
        t.send(WM_MOUSEMOVE, 110., 534., false);
        shot!("visible-mixed");
        let source = original[1].1[0];
        let dest = original[1].1[1] + 12.;
        down!(source);
        drag!(93., dest);
        shot!("visible-move");
        up!(93., dest);
        wait!(400);
        assert_eq!(
            order(&b.session_id),
            [other[2].clone(), other[1].clone(), other[0].clone()]
        );
        assert_eq!(listed!()[4].0, docs);
        assert_eq!(listed!()[5].0, planning);
        shot!("visible-ordered");
        let hidden = &b.windows[1];
        macro_rules! wrapper {
            ($age:expr) => {
                handle
                    .update(cx, |v, _, cx| {
                        v.sample_wrapper(&hidden.window_id, &hidden.blocks[0].block_id, $age, cx)
                    })
                    .unwrap()
            };
        }
        wrapper!(None);
        wait!(350);
        assert_eq!(listed!()[5].0, shell);
        t.click(95., state!().0[1].1[1]);
        wait!(360);
        assert_eq!(state!().3, Some(shell));
        shot!("visible-start");
        wrapper!(Some(4));
        wait!(400);
        assert_eq!(state!().3, Some(shell));
        shot!("visible-hold");
        wrapper!(Some(9));
        wait!(350);
        assert!(!listed!().iter().any(|r| r.0 == shell));
        assert_ne!(state!().3, Some(shell));
        shot!("visible-expire");
        t.click(95., start);
        wait!(380);
        assert_eq!(state!().3, Some(ids[1]));
        t.right_click(95., start);
        wait!(200);
        let actions = handle.update(cx, |v, _, _| v.sidebar_actions().0).unwrap();
        assert!(
            actions.iter().any(|s| s == "Close Pane") && actions.iter().any(|s| s == "Close Tab")
        );
        shot!("visible-menu");
        key!("escape");
        t.send(WM_MOUSEMOVE, 238., start, false);
        shot!("visible-close");
        t.click(238., start);
        wait!(370);
        view.update_in(cx, |v, w, cx| {
            if let Some(prompt) = v.close_prompt.as_ref() {
                assert_eq!(prompt.scope, CloseScope::Pane(ids[1]));
                v.confirm_close(w, cx);
            }
            let source = &v.sessions[0];
            assert_eq!(source.tabs.len(), 3);
            assert_eq!(source.tabs[1].pane_ids(), [ids[0]]);
            assert!(Arc::ptr_eq(&source.panes[&ids[0]], &panes[0]));
        })
        .unwrap();
        tile_roundtrip::activate(t, cx).await;
        wait!(580);
        assert_eq!(listed!()[1], (ids[0], None));
        let updated = snapshot(&client, &a.session_id);
        assert_eq!(updated.windows[1].blocks.len(), 1);
        assert_eq!(
            Some(&updated.windows[1].blocks[0].block_id),
            panes[0].block_id.as_ref()
        );
        assert_eq!(updated.windows[0].blocks.len(), 2);
        assert_eq!(order(&a.session_id), before);
        t.send(WM_MOUSEMOVE, 90., 505., false);
        shot!("visible-survivor");
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(450);
        shot!("visible-night");
        return;
    }

    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-activity-rows") {
        use fugue_protocol::{Background, BgPhase, BlockActivity, Phase};
        macro_rules! activity {
            () => {
                handle.update(cx, |v, _, _| v.activity_state()).unwrap()
            };
        }
        macro_rules! rows {
            () => {
                handle.update(cx, |v, _, _| v.activity_probe()).unwrap()
            };
        }
        t.click(93., original[0].1[0]);
        wait!(340);
        let (build, release, plan, docs) = view
            .update_in(cx, |v, _, cx| {
                let one = &v.sessions[0];
                let build = one.panes[&one.tabs[0].focused_pane].clone();
                let release = one.panes[&one.tabs[2].focused_pane].clone();
                let two = &mut v.sessions[1];
                two.tabs[1].muted = true;
                two.name = "Studio · Long project name for testing the caption · Windows".into();
                two.tabs[0].label =
                    Some("Planning · Review the design and implementation · Windows".into());
                let plan = two.panes[&two.tabs[0].focused_pane].clone();
                let docs = two.panes[&two.tabs[1].focused_pane].clone();
                cx.notify();
                (build, release, plan, docs)
            })
            .unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        let report = |phase, ms: i64| {
            let mut a = BlockActivity::idle(ms);
            a.phase = phase;
            a.seen = false;
            a
        };
        let bg = Background {
            phase: BgPhase::TurnEnded,
            own_turn_over: true,
            agents: 0,
            shells: 1,
            other: 0,
            tasks: vec![],
        };
        let mut waiting = report(Phase::Blocked, now - 126_000);
        waiting.background = Some(bg.clone());
        *panes[0].activity.lock().unwrap() = Some(waiting);
        *panes[1].activity.lock().unwrap() = Some(report(Phase::Error, 0));
        let mut working = report(Phase::Working, now - 3_700_000);
        working.turn = 3;
        working.todos = Some(preview_roundtrip::tasks(3, 7));
        *build.activity.lock().unwrap() = Some(working);
        let mut background = report(Phase::Done, now - 405_000);
        // The server may file a completed turn with its remaining work.
        background.group = Some(fugue_protocol::Group::Working);
        background.background = Some(bg);
        background.todos = Some(preview_roundtrip::tasks(2, 6));
        *plan.activity.lock().unwrap() = Some(background);
        *release.activity.lock().unwrap() = Some(report(Phase::Done, now - 90_000_000));
        *docs.activity.lock().unwrap() = Some(report(Phase::Working, now - 52000));
        t.send(WM_MOUSEMOVE, 145., 485., false);
        wait!(420);
        key!("ctrl-.");
        wait!(480);
        assert_eq!(activity!(), (true, 4, 5));
        let initial = rows!();
        assert_eq!(
            initial.iter().map(|r| r.0).collect::<Vec<_>>(),
            [ids[0], ids[1], build.id, plan.id, release.id]
        );
        assert_eq!(
            initial.iter().map(|r| r.1.as_str()).collect::<Vec<_>>(),
            ["2m", "now", "1h", "6m", "1d"]
        );
        assert!(initial[1].2 >= now);
        assert_eq!(initial[2].3.as_deref(), Some("3/7"));
        assert_eq!(initial[3].3.as_deref(), Some("2/6"));
        handle
            .update(cx, |_, _, cx| {
                crate::chrome::DOT_SAMPLE.set(Some(0));
                cx.notify();
            })
            .unwrap();
        shot!("rows-all");
        handle
            .update(cx, |_, _, cx| {
                crate::chrome::DOT_SAMPLE.set(Some(300_000_000));
                cx.notify();
            })
            .unwrap();
        shot!("rows-dots");
        t.right_click(93., 98.);
        wait!(150);
        key!("home");
        key!("enter");
        wait!(230);
        assert!(handle.update(cx, |v, _, _| v.sidebar_actions().2).unwrap());
        shot!("rows-rename");
        key!("escape");
        wait!(200);
        assert_eq!(rows!(), initial);
        t.send(WM_MOUSEMOVE, 94., 254., false);
        shot!("rows-hover");
        t.send(WM_MOUSEMOVE, 235., 246., false);
        shot!("rows-close");
        t.send(WM_MOUSEMOVE, 238., 176., false);
        shot!("rows-idle-close");
        t.click(102., 176.);
        wait!(320);
        assert_eq!(state!().3, Some(ids[1]));
        shot!("rows-seen");
        assert!(panes[1].activity.lock().unwrap().as_ref().unwrap().seen);
        assert!(!panes[0].activity.lock().unwrap().as_ref().unwrap().seen);
        assert!(!plan.activity.lock().unwrap().as_ref().unwrap().seen);
        t.click(78., 218.);
        wait!(460);
        assert_eq!(activity!(), (true, 4, 3));
        shot!("rows-fold");
        t.click(78., 218.);
        wait!(480);
        assert_eq!(activity!(), (true, 4, 5));
        assert_eq!(initial, rows!());
        build.activity.lock().unwrap().as_mut().unwrap().todos =
            Some(preview_roundtrip::tasks(7, 7));
        t.send(WM_MOUSEMOVE, 110., 500., false);
        wait!(450);
        assert_eq!(rows!()[2].3, None);
        shot!("rows-finished");
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(500);
        shot!("rows-night");
        // A change in group alone moves the row. A background roster does
        // not override an explicit Done, or suppress the unread badge.
        plan.activity.lock().unwrap().as_mut().unwrap().group = Some(fugue_protocol::Group::Done);
        wait!(560);
        assert_eq!(activity!(), (true, 4, 5));
        assert_eq!(rows!()[3].0, release.id);
        shot!("rows-regroup");
        *build.activity.lock().unwrap() = None;
        wait!(520);
        assert_eq!(activity!(), (true, 3, 4));
        let record =
            |id: &str, state: i32, ms: i64, message: &str| fugue_protocol::ProgramStatusRecord {
                id: id.into(),
                state,
                kind: 0,
                progress: 0,
                app: "Claude".into(),
                message: message.into(),
                title: String::new(),
                updated_at_ms: ms,
                seen: false,
            };
        *build.reports.lock().unwrap() = Some(crate::remote::Reports::from([
            (
                "".into(),
                record("", 1, now - 240_000, "1 shell still running"),
            ),
            ("b1".into(), record("b1", 1, now - 189_000, "Build")),
            ("done".into(), record("done", 2, now - 65_000, "Finished")),
        ]));
        wait!(510);
        assert_eq!(activity!(), (true, 4, 5));
        let raw = rows!();
        assert_eq!((raw[2].0, raw[2].1.as_str()), (build.id, "3m"));
        shot!("rows-legacy");
        build
            .reports
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .get_mut("b1")
            .unwrap()
            .updated_at_ms = now;
        wait!(510);
        assert_eq!(rows!()[2].2, raw[2].2);
        build.reports.lock().unwrap().as_mut().unwrap().insert(
            "approval".into(),
            record("approval", 3, now - 65_000, "Check permissions"),
        );
        wait!(520);
        assert_eq!(activity!(), (true, 3, 5));
        assert_eq!(rows!()[0].0, build.id);
        assert_eq!(rows!()[0].1, "1m");
        shot!("rows-question");
        *build.activity.lock().unwrap() = Some(BlockActivity::idle(now));
        wait!(480);
        assert_eq!(activity!(), (true, 3, 4));
        shot!("rows-idle");
        key!("ctrl-.");
        wait!(360);
        assert!(!activity!().0);
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            cx.notify();
        })
        .unwrap();
        t.send(WM_MOUSEMOVE, 360., 420., false);
        *release.activity.lock().unwrap() = Some(report(Phase::Working, now));
        wait!(520);
        let main = view.update_in(cx, |_, w, _| LightTarget::new(w)).unwrap();
        tile_roundtrip::activate(main, cx).await;
        // A visible inactive window should advance without input or new
        // reports. Disable the fixed capture phase while observing it.
        handle.update(cx, |_, _, cx| {
            crate::chrome::DOT_SAMPLE.set(None);
            cx.notify();
        }).unwrap();
        wait!(240);
        let initial_time = handle.update(cx, |v, w, _| {
            assert!(!w.is_window_active());
            v.sidebar_dot_sample().unwrap()
        }).unwrap();
        wait!(360);
        handle.update(cx, |v, w, cx| {
            assert!(!w.is_window_active());
            assert!(initial_time > 0 && v.sidebar_dot_sample().unwrap() > initial_time);
            crate::chrome::DOT_SAMPLE.set(Some(0));
            cx.notify();
        }).unwrap();
        shot!("rows-back-first");
        handle.update(cx, |_, _, cx| {
            crate::chrome::DOT_SAMPLE.set(Some(300_000_000));
            cx.notify();
        }).unwrap();
        shot!("rows-back-next");
        macro_rules! step {
            ($millis:expr) => {
                handle.update(cx, |v, _, cx| v.step_sidebar_clock(Some($millis), cx)).unwrap()
            };
        }
        step!(0);
        *release.activity.lock().unwrap() = Some(report(Phase::Done, now + 1));
        wait!(520);
        handle.update(cx, |v, w, _| {
            assert!(!w.is_window_active());
            assert_eq!(v.activity_report(release.id), (Some(Phase::Done), true));
        }).unwrap();
        assert!(!release.activity.lock().unwrap().as_ref().unwrap().seen);
        tile_roundtrip::activate(t, cx).await;
        shot!("rows-arrive");
        step!(160);
        shot!("rows-rise");
        step!(900);
        shot!("rows-settle");
        assert!(!release.activity.lock().unwrap().as_ref().unwrap().seen);
        t.click(93., last);
        wait!(460);
        assert_eq!(state!().3, Some(release.id));
        assert!(release.activity.lock().unwrap().as_ref().unwrap().seen);
        shot!("rows-read");

        // Make the muted window the only unread source. Mute excludes it
        // from the inbox, but the normal row, eye and caption are live.
        for pane in [&panes[0], &panes[1], &plan] {
            *pane.activity.lock().unwrap() = Some(BlockActivity::idle(now));
        }
        *docs.activity.lock().unwrap() = Some(report(Phase::Error, now + 2));
        wait!(490);
        assert_eq!(handle.update(cx, |v, _, _| v.activity_report(docs.id)).unwrap(),
                   (Some(Phase::Error), true));
        shot!("rows-muted-error");
        *docs.activity.lock().unwrap() = Some(report(Phase::Blocked, now + 3));
        wait!(490);
        step!(310);
        shot!("rows-muted-wait");
        key!("ctrl-.");
        wait!(470);
        assert_eq!(activity!(), (true, 1, 1));
        assert_eq!(rows!()[0].0, release.id);
        assert!(!docs.activity.lock().unwrap().as_ref().unwrap().seen);
        shot!("rows-muted-list");
        key!("ctrl-.");
        wait!(450);
        t.click(93., original[1].1[1]);
        wait!(480);
        assert_eq!(state!().3, Some(docs.id));
        assert!(docs.activity.lock().unwrap().as_ref().unwrap().seen);
        shot!("rows-muted-read");

        // A legacy completion from another task survives a foreground
        // Working record until the conversation has actually been shown.
        *build.reports.lock().unwrap() = Some(crate::remote::Reports::from([
            ("".into(), record("", 1, now, "Compiling")),
            ("done".into(), record("done", 2, now - 2_000, "Finished")),
        ]));
        *build.activity.lock().unwrap() = None;
        wait!(480);
        assert_eq!(handle.update(cx, |v, _, _| v.activity_report(build.id)).unwrap(),
                   (Some(Phase::Working), true));
        shot!("rows-mixed");
        t.click(93., original[0].1[0]);
        wait!(480);
        assert!(build.reports.lock().unwrap().as_ref().unwrap()["done"].seen);
        assert_eq!(handle.update(cx, |v, _, _| v.activity_report(build.id)).unwrap(),
                   (Some(Phase::Working), false));
        shot!("rows-mixed-read");
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-draft-sessions") {
        macro_rules! drafts {
            () => {
                handle.update(cx, |v, _, _| v.session_drafts()).unwrap()
            };
        }
        macro_rules! actions {
            () => {
                handle.update(cx, |v, _, _| v.sidebar_actions()).unwrap()
            };
        }
        macro_rules! input {
            ($s:expr) => {{
                handle
                    .update(cx, |v, w, cx| v.replace_text_in_range(None, $s, w, cx))
                    .unwrap();
                wait!(135);
            }};
        }
        macro_rules! menu {
            ($y:expr) => {{
                t.right_click(85., $y);
                wait!(170);
                assert_eq!(
                    actions!().0,
                    ["New Tab in Session", "Rename Session…", "Close Session"]
                );
            }};
        }
        macro_rules! send {
            ($left:expr) => {{
                for _ in 0..60 {
                    if handle.update(cx, |v, _, _| v.draft_launch_ready()).unwrap() {
                        break;
                    }
                    wait!(100);
                }
                assert!(
                    handle.update(cx, |v, _, _| v.draft_launch_ready()).unwrap(),
                    "unexpected CLI"
                );
                key!("ctrl-l");
                key!("enter");
                for _ in 0..145 {
                    if drafts!().len() == $left {
                        break;
                    }
                    wait!(100);
                }
                assert_eq!(drafts!().len(), $left, "{:?}", drafts!());
                wait!(420);
            }};
        }
        let bottom = handle
            .update(cx, |_, w, _| f32::from(w.viewport_size().height) - 25.)
            .unwrap();
        t.click(204., bottom);
        wait!(570);
        let first = drafts!()[0].clone();
        assert!(first.1.contains('-'));
        assert_eq!(first.2, "New Agent");
        let group = state!().0[2].0;
        input!("Review the first draft");
        shot!("sessions-new");
        // Hold a launch without spawning a process so both spinner frames
        // and restoration of the same text are observable on fast machines.
        handle
            .update(cx, |v, _, cx| v.sample_launch(true, cx))
            .unwrap();
        shot!("sessions-starting");
        wait!(136);
        shot!("sessions-progress");
        handle
            .update(cx, |v, _, cx| v.sample_launch(false, cx))
            .unwrap();
        wait!(220);
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.outgoing_prompt())
                .unwrap()
                .as_deref(),
            Some("Review the first draft")
        );
        shot!("sessions-retry");
        let mut question = fugue_protocol::BlockActivity::idle(0);
        question.phase = fugue_protocol::Phase::Blocked;
        question.seen = false;
        question.blocked = Some(fugue_protocol::BlockedDetail {
            kind:fugue_protocol::BlockedKind::Question, detail:None,
            message:"  Choose the working directory for the next build and continue with review\nNot in the caption".into(),
        });
        let mut failed = fugue_protocol::BlockActivity::idle(0);
        failed.phase = fugue_protocol::Phase::Error;
        failed.seen = false;
        let old_status = panes[0].activity.lock().unwrap().replace(question);
        let old_error = panes[1].activity.lock().unwrap().replace(failed);
        wait!(730);
        shot!("sessions-notices");
        wait!(1380);
        shot!("sessions-ticker");
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(510);
        assert_eq!(drafts!()[0].2, "新建 Agent");
        shot!("sessions-night");
        *panes[0].activity.lock().unwrap() = old_status;
        *panes[1].activity.lock().unwrap() = old_error;
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            cx.notify();
        })
        .unwrap();
        wait!(510);
        assert_eq!(drafts!()[0], first);
        menu!(group);
        shot!("sessions-menu");
        key!("home");
        key!("enter");
        wait!(480);
        let both = drafts!();
        assert_eq!(both.len(), 2);
        assert_eq!(both[0], first);
        assert_eq!(both[1], first);
        input!("Start with the second draft");
        menu!(group);
        key!("home");
        key!("down");
        key!("enter");
        assert!(actions!().2);
        input!("Do not save");
        key!("escape");
        assert_eq!(drafts!(), both);
        menu!(group);
        key!("home");
        key!("down");
        key!("enter");
        input!("  Orbit · 构建  ");
        shot!("sessions-rename");
        key!("enter");
        assert!(drafts!().iter().all(|t| t.1 == "Orbit · 构建"));
        t.right_click(75., group + 61.);
        wait!(160);
        assert_eq!(actions!().0, ["Rename Tab…", "Close Tab"]);
        key!("home");
        key!("enter");
        input!("Review · 检查");
        shot!("sessions-edit-tile");
        key!("enter");
        assert_eq!(drafts!()[1].2, "Review · 检查");
        assert_eq!(drafts!()[0].2, "New Agent");
        shot!("sessions-pair");
        t.click(204., bottom);
        wait!(440);
        let separate = state!().0[3].0;
        assert_ne!(drafts!()[2].0, first.0);
        key!("ctrl-t");
        wait!(380);
        assert_eq!(drafts!().len(), 4);
        assert_eq!(drafts!()[2].0, drafts!()[3].0);
        shot!("sessions-separate");
        t.right_click(85., 520.);
        wait!(145);
        assert!(actions!().0[2].contains(&drafts!()[2].1));
        shot!("sessions-background");
        key!("escape");
        menu!(separate);
        key!("end");
        key!("enter");
        wait!(360);
        assert_eq!(drafts!().len(), 2);
        assert!(drafts!().iter().all(|t| t.0 == first.0));
        assert_eq!(
            client.call_rpc("server.info", json!({})).unwrap()["session_count"],
            2
        );
        t.click(75., group + 61.);
        wait!(410);
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.outgoing_prompt())
                .unwrap()
                .as_deref(),
            Some("Start with the second draft")
        );
        shot!("sessions-restored");
        send!(1);
        let saved = drafts!()[0].clone();
        let sid = saved
            .3
            .expect("first draft must follow the newly created session");
        assert_ne!(saved.0, first.0);
        let created = snapshot(&client, &sid);
        assert_eq!(created.label, "Orbit · 构建");
        assert_eq!(created.windows.len(), 1);
        assert_eq!(created.windows[0].label, "Review · 检查");
        shot!("sessions-started");
        let real = state!().0[2].0;
        t.click(75., real + 61.);
        wait!(460);
        assert_eq!(footer!().5, Some(None));
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.outgoing_prompt())
                .unwrap()
                .as_deref(),
            Some("Review the first draft")
        );
        shot!("sessions-sibling");
        send!(0);
        let after = snapshot(&client, &sid);
        assert_eq!(after.windows.len(), 2);
        assert_eq!(after.label, created.label);
        assert_eq!(
            client.call_rpc("server.info", json!({})).unwrap()["session_count"],
            3
        );
        let path = _server.dir.path().join("received.jsonl");
        for _ in 0..65 {
            if std::fs::read_to_string(&path).is_ok_and(|s| s.lines().count() >= 2) {
                break;
            }
            wait!(100);
        }
        let records = std::fs::read_to_string(&path).unwrap();
        let sent: Vec<_> = records
            .lines()
            .map(|s| {
                serde_json::from_str::<serde_json::Value>(s).unwrap()["prompt"]
                    .as_str()
                    .unwrap()
                    .to_owned()
            })
            .collect();
        assert_eq!(
            sent,
            ["Start with the second draft", "Review the first draft"]
        );
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        shot!("sessions-complete");
        return;
    }

    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-host-groups") {
        macro_rules! hosts {
            () => {
                handle.update(cx, |v, _, _| v.host_probe()).unwrap()
            };
        }
        macro_rules! actions {
            () => {
                handle.update(cx, |v, _, _| v.sidebar_actions()).unwrap()
            };
        }
        assert!(hosts!().is_empty());
        let (_peer, record) = cx
            .background_executor()
            .spawn(async {
                let mut server = host_roundtrip::Sandbox::new();
                let _client = server.start();
                let mut rec = server.sidebar_record();
                rec.label = "Lighthouse".into();
                (server, rec)
            })
            .await;
        let remote_id = record.id;
        view.update_in(cx, |v, _, cx| {
            v.remote_hosts.push(RemoteHostRuntime {
                record,
                client: None,
                status: RemoteHostStatus::Disconnected("Disconnected".into()),
            });
            cx.notify();
        })
        .unwrap();
        wait!(550);
        let both = hosts!();
        assert_eq!(both.len(), 2, "{both:?}");
        let local = both[0].1;
        let remote = both[1].1;
        assert_eq!(both[1].0, Some(remote_id));
        assert!(!both[0].2 && both[1].2, "{both:?}");
        assert_eq!(state!().0[0].0, original[0].0 + 24.);
        macro_rules! step {
            ($millis:expr) => {
                handle.update(cx, |v, _, cx| v.step_sidebar_clock($millis, cx)).unwrap()
            };
        }
        t.send(WM_MOUSEMOVE, 380., local, false);
        shot!("hosts-idle");
        macro_rules! session_drag {
            () => {
                handle.update(cx, |v, _, _| v.session_drag_probe()).unwrap()
            };
        }
        let session_order = || {
            client.fetch_state().unwrap().sessions.into_iter()
                .map(|s| s.session_id)
                .filter(|id| *id == a.session_id || *id == b.session_id)
                .collect::<Vec<_>>()
        };
        let initial_order = session_order();
        let selected = state!().3;
        let headings = state!().0;
        let first = headings[0].0;
        down!(first);
        drag!(93., first + 3.);
        assert_eq!(session_drag!(), None);
        drag!(93., first + 24.);
        assert_eq!(session_drag!(), Some((0, 0)));
        shot!("groups-lift");
        drag!(93., first + 110.);
        assert_eq!(session_drag!(), Some((0, 1)));
        shot!("groups-pass");
        assert_eq!(session_order(), initial_order);
        key!("escape");
        assert_eq!(session_drag!(), None);
        drag!(93., first + 120.);
        up!(93., first + 120.);
        assert_eq!(session_order(), initial_order);
        assert_eq!(state!().0, headings);
        t.send(WM_MOUSEMOVE, 380., local, false);
        shot!("groups-cancel");
        down!(first);
        drag!(93., first + 115.);
        assert_eq!(session_drag!(), Some((0, 1)));
        up!(93., first + 115.);
        assert_eq!(session_order(), [b.session_id.clone(), a.session_id.clone()]);
        assert_eq!(state!().0[0].1.len(), 2);
        assert_eq!(state!().0[1].1.len(), 3);
        assert_eq!(state!().3, selected);
        t.send(WM_MOUSEMOVE, 380., local, false);
        shot!("groups-swapped");
        let lower = state!().0[1].0;
        down!(lower);
        drag!(93., first);
        assert_eq!(session_drag!(), Some((1, 0)));
        up!(93., first);
        assert_eq!(session_order(), [a.session_id.clone(), b.session_id.clone()]);
        assert_eq!(state!().0, headings);
        assert_eq!(state!().3, selected);
        // A short press after dragging still belongs to the collapse button.
        wait!(310);
        t.click(93., first);
        wait!(460);
        assert!(state!().0[1].0 < headings[1].0);
        wait!(150);
        t.click(93., first);
        wait!(450);
        assert_eq!(state!().0, headings);
        t.send(WM_MOUSEMOVE, 75., local, false);
        shot!("hosts-offline");
        assert_eq!(step!(Some(0)), 1.);
        t.click(75., local);
        wait!(130);
        let half = step!(Some(60));
        assert!((0.45..0.55).contains(&half), "{half}");
        shot!("hosts-closing");
        t.click(75., local);
        wait!(130);
        assert!(hosts!()[0].3);
        assert_eq!(step!(Some(0)), half);
        shot!("hosts-reversed");
        let opening = step!(Some(60));
        assert!(opening > half && opening < 1.);
        shot!("hosts-opening");
        assert_eq!(step!(Some(400)), 1.);
        step!(None);
        wait!(150);
        t.click(75., local);
        wait!(420);
        assert!(!hosts!()[0].3 && hosts!()[1].1 < remote);
        assert!(state!().0.is_empty());
        shot!("hosts-folded");
        t.click(75., local);
        wait!(450);
        t.right_click(73., remote);
        wait!(140);
        assert_eq!(actions!().0.len(), 4, "{:?}", actions!());
        shot!("hosts-actions");
        key!("escape");
        t.click(73., remote);
        for _ in 0..50 {
            wait!(100);
            if !hosts!()[1].2 {
                break;
            }
        }
        assert!(!hosts!()[1].2, "{:?}", hosts!());
        assert_eq!(hosts!()[1].4, 0);
        assert_eq!(state!().0.len(), 2);
        t.send(WM_MOUSEMOVE, 73., remote, false);
        shot!("hosts-online");
        t.right_click(73., remote);
        wait!(145);
        assert_eq!(actions!().0[0], "New Session on Lighthouse");
        shot!("hosts-connected-menu");
        key!("escape");
        t.right_click(80., 460.);
        wait!(150);
        assert_eq!(actions!().0.len(), 6, "{:?}", actions!());
        shot!("hosts-background");
        key!("home");
        key!("down");
        key!("enter");
        assert!(actions!().2);
        key!("escape");
        t.right_click(80., 460.);
        wait!(145);
        key!("home");
        for _ in 0..4 {
            key!("down");
        }
        key!("right");
        assert!(actions!().1);
        key!("down");
        shot!("hosts-destinations");
        key!("enter");
        wait!(470);
        assert_eq!(footer!().5, Some(Some(remote_id)));
        assert_eq!(hosts!()[1].4, 1);
        shot!("hosts-draft");
        t.click(71., hosts!()[1].1);
        wait!(450);
        assert!(!hosts!()[1].3);
        t.click(71., hosts!()[1].1);
        wait!(450);
        assert!(hosts!()[1].3);
        key!("ctrl-w");
        wait!(410);
        assert_eq!(footer!().5, None);
        key!("ctrl-.");
        wait!(450);
        assert!(hosts!().is_empty());
        key!("ctrl-.");
        wait!(450);
        assert_eq!(hosts!().len(), 2);
        t.click(75., local);
        wait!(420);
        view.update_in(cx, |v, _, cx| {
            v.disconnect_remote_host(remote_id);
            v.remote_hosts.retain(|h| h.record.id != remote_id);
            cx.notify();
        })
        .unwrap();
        wait!(520);
        assert!(hosts!().is_empty());
        assert_eq!(state!().0, original);
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        shot!("hosts-restored");
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-footer") {
        macro_rules! replace {
            ($s:expr) => {{
                assert!(footer!().1, "filter must be focused");
                key!("ctrl-a");
                handle
                    .update(cx, |v, w, cx| v.replace_text_in_range(None, $s, w, cx))
                    .unwrap();
                wait!(160);
            }};
        }
        let y = handle
            .update(cx, |_, w, _| f32::from(w.viewport_size().height) - 25.)
            .unwrap();
        let selected = state!().3;
        assert_eq!(footer!().3, 6);
        shot!("collapsed");
        t.send(WM_MOUSEMOVE, 25., y, false);
        wait!(470);
        assert_eq!(footer!().0, 1.);
        assert!(!footer!().1);
        shot!("hover");
        t.click(74., y);
        wait!(180);
        replace!("  rEviEw ");
        assert_eq!(footer!().3, 2);
        assert_eq!(state!().3, selected);
        shot!("query");
        down!(91.);
        drag!(121., 135.);
        assert!(!state!().1);
        up!(121., 135.);
        assert!(!footer!().1);
        assert_eq!(footer!().3, 2);
        assert_eq!(order(&a.session_id), before);
        t.right_click(88., 91.);
        wait!(180);
        assert!(handle
            .update(cx, |v, _, _| v.filtered_moves_disabled())
            .unwrap());
        shot!("disabled");
        key!("escape");
        t.click(25., y);
        wait!(135);
        replace!("STUDIO");
        assert_eq!(footer!().3, 2);
        shot!("group");
        replace!(&a.cwd);
        assert_eq!(footer!().3, 6);
        replace!("不存在的对话");
        assert_eq!(footer!().3, 0);
        shot!("empty");
        key!("ctrl-.");
        assert!(handle.update(cx, |v, _, _| v.activity_state()).unwrap().0);
        assert_eq!(footer!().2, "不存在的对话");
        shot!("activity");
        key!("ctrl-.");
        t.click(210., y);
        wait!(250);
        assert!(footer!().2.is_empty());
        assert_eq!(footer!().3, 6);
        t.click(25., y);
        wait!(450);
        macro_rules! field {
            () => {
                handle.update(cx, |v, w, _| v.filter_sample(w)).unwrap()
            };
        }
        let empty = field!();
        assert!((empty.1 - 40.).abs() < 1. && (empty.2 - 178.).abs() < 1., "{empty:?}");
        shot!("filter-empty");
        replace!("Review");
        let short = field!();
        assert_eq!(short.0, 6..6);
        assert_eq!(short.1, empty.1);
        assert!((short.2 - 196.).abs() < 1., "{short:?}");
        // Select from the trailing whitespace back to the first glyph.
        t.send(WM_MOUSEMOVE, 154., y, false);
        t.send(WM_LBUTTONDOWN, 154., y, true);
        wait!(60);
        drag!(41., y);
        up!(41., y);
        assert_eq!(field!().0, 0..6);
        shot!("filter-selected");
        let main = view.update_in(cx, |_, w, _| LightTarget::new(w)).unwrap();
        tile_roundtrip::activate(main, cx).await;
        let inactive = field!();
        assert!(!inactive.3 && inactive.0 == (0..6));
        shot!("filter-inactive");
        tile_roundtrip::activate(t, cx).await;
        assert_eq!(field!().0, inactive.0);
        handle.update(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "shen", Some(4..4), w, cx);
            assert_eq!(v.marked_text_range(w, cx), Some(0..4));
        }).unwrap();
        wait!(150);
        assert!(field!().4);
        assert_eq!(footer!().2, "Review");
        assert_eq!(footer!().3, 2);
        shot!("filter-marked");
        tile_roundtrip::activate(main, cx).await;
        assert!(!field!().4);
        tile_roundtrip::activate(t, cx).await;
        assert_eq!(field!().0, 0..6);
        assert_eq!(footer!().3, 2);
        replace!("folder/with/a/very/long/prefix/项目/Release-build-0312");
        t.send(WM_MOUSEMOVE, 333., 540., false);
        wait!(150);
        let long = field!();
        assert!(long.0.is_empty());
        shot!("filter-long");
        tile_roundtrip::activate(main, cx).await;
        assert_eq!(field!().0, long.0);
        shot!("filter-long-inactive");
        tile_roundtrip::activate(t, cx).await;
        assert_eq!(field!().0, long.0);
        t.click(210., y);
        wait!(210);
        assert_eq!(field!().0, 0..0);
        assert!(footer!().2.is_empty());
        assert_eq!(footer!().3, 6);
        shot!("filter-cleared");
        replace!("Meridian");
        assert_eq!(footer!().3, 4);
        t.send(WM_MOUSEMOVE, 333., 540., false);
        wait!(120);
        key!("escape");
        wait!(400);
        assert_eq!(footer!().0, 0.);
        assert_eq!(footer!().3, 6);
        t.click(204., y);
        wait!(440);
        assert_eq!(footer!().5, Some(None));
        assert_eq!(footer!().4, None);
        shot!("direct");
        key!("ctrl-w");
        wait!(240);
        assert_eq!(footer!().5, None);
        let (_peer_server, record, peer, _events, info) = cx
            .background_executor()
            .spawn(async {
                let mut remote = host_roundtrip::Sandbox::new();
                let _local = remote.start();
                let record = remote.sidebar_record();
                let (peer, events) = FugueClient::connect_remote(&record).unwrap();
                let info = peer.fetch_info().unwrap();
                (remote, record, peer, events, info)
            })
            .await;
        let remote_id = record.id;
        let mut offline = _peer_server.sidebar_record();
        offline.label = "Archive".into();
        offline.address = "http://127.0.0.1:1".into();
        offline.token = None;
        view.update_in(cx, |v, _, cx| {
            v.remote_hosts.push(RemoteHostRuntime {
                record,
                client: Some(peer.clone()),
                status: RemoteHostStatus::Connected(info),
            });
            v.remote_hosts.push(RemoteHostRuntime {
                record: offline,
                client: None,
                status: RemoteHostStatus::Disconnected(String::new()),
            });
            cx.notify();
        })
        .unwrap();
        wait!(180);
        macro_rules! chooser {
            () => {
                handle.update(cx, |v, _, _| v.chooser_sample()).unwrap()
            };
        }
        macro_rules! phase {
            ($value:expr, $close:expr) => {{
                handle.update(cx, |v, _, cx| v.step_chooser($value, $close, cx)).unwrap();
                wait!(120);
            }};
        }
        t.click(204., y);
        wait!(210);
        assert_eq!(footer!().4, Some(3));
        phase!(0.5, false);
        assert!((chooser!().2 - 0.5).abs() < 0.03);
        shot!("hosts-opening");
        phase!(1., false);
        key!("home");
        key!("down");
        assert_eq!(chooser!().1, Some(1));
        shot!("hosts");
        // The live sidebar can refresh while the popover is open.
        view.update_in(cx, |v, _, cx| {
            v.remote_hosts.swap(0, 1);
            v.remote_hosts[0].record.label = "Archive East".into();
            cx.notify();
        }).unwrap();
        wait!(520);
        assert_eq!(chooser!().1, Some(2));
        shot!("hosts-reordered");
        view.update_in(cx, |v, _, cx| {
            v.remote_hosts.swap(0, 1);
            v.remote_hosts[1].record.label = "Archive".into();
            cx.notify();
        }).unwrap();
        wait!(510);
        assert_eq!(chooser!().1, Some(1));
        t.send(WM_MOUSEMOVE, 168., y - 86., false);
        wait!(140);
        assert_eq!(chooser!().1, Some(2));
        shot!("hosts-offline");
        t.send(WM_MOUSEMOVE, 168., y - 174., false);
        wait!(140);
        assert_eq!(chooser!().1, None);
        shot!("hosts-unhovered");
        phase!(0.5, true);
        assert!(!chooser!().0 && (chooser!().2 - 0.5).abs() < 0.03);
        assert_eq!(footer!().4, None);
        shot!("hosts-closing");
        // A second click while fading must reach the underlying button.
        t.click(204., y);
        wait!(250);
        assert_eq!(footer!().4, Some(3));
        key!("escape");
        wait!(230);
        assert_eq!(footer!().4, None);
        assert_eq!(footer!().5, None);
        t.click(25., y);
        wait!(430);
        replace!("Review");
        t.click(240., y);
        wait!(350);
        assert_eq!(footer!().4, Some(3));
        shot!("hosts-filtered");
        tile_roundtrip::activate(main, cx).await;
        wait!(220);
        assert_eq!(footer!().4, None);
        tile_roundtrip::activate(t, cx).await;
        assert_eq!(footer!().2, "Review");
        t.click(210., y);
        wait!(270);
        assert!(footer!().2.is_empty());
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
        })
        .unwrap();
        wait!(570);
        t.click(204., y);
        wait!(220);
        key!("home");
        key!("down");
        shot!("hosts-dark");
        key!("enter");
        wait!(510);
        assert_eq!(footer!().5, Some(Some(remote_id)));
        assert_ne!(footer!().6, a.cwd);
        assert!(handle
            .update(cx, |v, _, _| v.draft_has_client(&peer))
            .unwrap());
        shot!("remote");
        assert_eq!(order(&a.session_id), before);
        assert_eq!(order(&b.session_id), other);
        eprintln!("Agents footer passed: preview, title and session search, cwd, Chinese, activity, disabled moves, clear, Escape, direct, offline, two hosts, remote client");
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-sidebar") {
        macro_rules! actions {
            () => {
                handle.update(cx, |v, _, _| v.sidebar_actions()).unwrap()
            };
        }
        macro_rules! open {
            ($y:expr) => {{
                t.right_click(93., $y);
                wait!(140);
                assert!(!actions!().0.is_empty(), "missing menu at {}", $y);
            }};
        }
        macro_rules! key {
            ($s:expr) => {{
                gpui::AnyWindowHandle::from(handle)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx);
                    })
                    .unwrap();
                wait!(80);
            }};
        }
        macro_rules! menu_state {
            () => {
                handle.update(cx, |v, _, _| v.sidebar_menu_probe()).unwrap()
            };
        }
        macro_rules! choose {
            ($s:literal) => {{
                let list = menu_state!().0;
                let idx = list
                    .iter()
                    .position(|s| s == $s)
                    .unwrap_or_else(|| panic!("Missing {} in {list:?}", $s));
                key!("home");
                for _ in 0..idx {
                    key!("down");
                }
                key!("enter");
                wait!(230);
            }};
        }
        macro_rules! replace {
            ($s:literal) => {{
                assert!(actions!().2);
                handle
                    .update(cx, |v, w, cx| v.replace_text_in_range(None, $s, w, cx))
                    .unwrap();
                wait!(110);
            }};
        }
        macro_rules! field {
            () => {
                handle.update(cx, |v, w, _| v.rename_sample(w)).unwrap()
            };
        }
        let selected = state!().3;
        let server_order = || client.fetch_state().unwrap().sessions.into_iter()
            .map(|s| s.session_id).collect::<Vec<_>>();
        let initial = server_order();
        assert_eq!(initial.len(), 5);
        assert_eq!(initial[1], a.session_id);
        assert_eq!(initial[3], b.session_id);
        let mut exchanged = initial.clone();
        exchanged.swap(1, 3);
        let upper = original[0].0;
        open!(upper);
        assert!(!menu_state!().0.contains(&"Move Session Up".to_string()));
        assert!(menu_state!().0.contains(&"Move Session Down".to_string()));
        shot!("moves-top");
        key!("home");
        key!("down");
        key!("down");
        assert_eq!(menu_state!().1.as_deref(), Some("Move Session Down"));
        shot!("moves-skip");
        key!("enter");
        wait!(320);
        assert_eq!(server_order(), exchanged);
        assert_eq!(state!().0[0].1.len(), 2);
        assert_eq!(state!().0[1].1.len(), 3);
        assert_eq!(state!().3, selected);
        t.send(WM_MOUSEMOVE, 370., upper, false);
        shot!("moves-swapped");
        open!(state!().0[1].0);
        assert!(menu_state!().0.contains(&"Move Session Up".to_string()));
        assert!(!menu_state!().0.contains(&"Move Session Down".to_string()));
        shot!("moves-bottom");
        choose!("Move Session Up");
        assert_eq!(server_order(), initial);
        assert_eq!(state!().0, original);
        assert_eq!(state!().3, selected);
        assert!(view.update_in(cx, |v, _, _| v.active_session == active).unwrap());
        t.send(WM_MOUSEMOVE, 370., upper, false);
        shot!("moves-restored");

        // A server refresh while the menu is open invalidates the old move.
        open!(upper);
        key!("home");
        key!("down");
        key!("down");
        for order in [&exchanged, &initial] {
            client.call_rpc("session.reorder", json!({"session_ids": order})).unwrap();
            view.update_in(cx, |v, _, cx| {
                v.server_order(None, order);
                cx.notify();
            }).unwrap();
            for _ in 0..18 {
                wait!(70);
                if menu_state!().0.contains(&"Move Session Up".to_string()) == (order == &exchanged) {
                    break;
                }
            }
            assert_eq!(menu_state!().0.contains(&"Move Session Up".to_string()), order == &exchanged);
            assert!(menu_state!().1.is_none());
        }
        key!("escape");
        // Control is released before the mouse. Hovering another tab's
        // menu must not switch conversation or initiate tab reordering.
        t.control_down(93., start);
        wait!(180);
        drag!(216., start + 185.);
        shot!("control-pin");
        assert_eq!(menu_state!().1.as_deref(), Some("Pin Tab"));
        assert!(!state!().1 && state!().3 == selected);
        key!("c");
        key!("o");
        key!("p");
        assert_eq!(menu_state!().1.as_deref(), Some("Copy Working Directory"));
        t.left_up(216., start + 185.);
        shot!("keyboard-copy");
        assert!(actions!().3.is_empty());
        assert_eq!(menu_state!().1.as_deref(), Some("Copy Working Directory"));
        key!("escape");
        wait!(135);
        // A right drag can land directly on Copy without an intervening move.
        t.send(WM_MOUSEMOVE, 93., start, false);
        t.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_RBUTTONDOWN, 93., start, false);
        wait!(180);
        t.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_RBUTTONUP, 206., start + 210., false);
        wait!(190);
        assert!(actions!().0.is_empty());
        let copy = handle.update(cx, |v, _, _| v.take_preview_copy()).unwrap().unwrap();
        assert_eq!(std::path::Path::new(&copy.text().unwrap()), std::path::Path::new(&a.cwd));
        open!(start);
        assert_eq!(state!().3, selected);
        assert!(actions!().0.contains(&"Close Pane".to_string()));
        shot!("split-menu");
        t.send(WM_MOUSEMOVE, 155., start + 126., false);
        wait!(355);
        assert!(actions!().1 && menu_state!().1.is_none());
        // The diagonal crosses Focus in Terminal on its way to the child.
        t.send(WM_MOUSEMOVE, 278., start + 159., false);
        wait!(70);
        assert!(actions!().1 && menu_state!().1.is_none());
        t.send(WM_MOUSEMOVE, 374., start + 126., false);
        shot!("hover-child");
        assert!(actions!().1 && menu_state!().1.as_ref() == menu_state!().0.first());
        t.send(WM_MOUSEMOVE, 155., start + 126., false);
        wait!(90);
        assert!(actions!().1 && menu_state!().1.is_none());
        key!("right");
        assert_eq!(menu_state!().1.as_ref(), menu_state!().0.first());
        shot!("moves-child");
        key!("left");
        assert!(!actions!().1);
        key!("home");
        for _ in 0..4 {
            key!("down");
        }
        key!("right");
        assert!(actions!().1);
        shot!("destinations");
        key!("escape");
        assert!(!actions!().1);
        // Commit directly as an IME would, then slide from Rename to Pin.
        handle.update(cx, |v, w, cx| v.replace_text_in_range(None, "Pin", w, cx)).unwrap();
        assert_eq!(menu_state!().1.as_deref(), Some("Pin Tab"));
        t.left_down(210., start + 17.);
        drag!(210., start + 185.);
        t.left_up(210., start + 185.);
        wait!(240);
        assert_eq!(actions!().3, vec![ids[1]]);
        assert_eq!(state!().3, selected);
        assert!((state!().0[0].0 - original[0].0 - 68.).abs() < 1.);
        shot!("pinned");
        let pin = 91.;
        t.click(93., pin);
        wait!(220);
        assert_eq!(state!().3, Some(ids[1]));
        down!(pin);
        drag!(134., pin + 40.);
        assert!(!state!().1);
        up!(134., pin + 40.);
        open!(pin);
        choose!("Rename Tab…");
        let pinned_field = field!();
        assert_eq!(pinned_field.0, "Review");
        assert_eq!(pinned_field.1, 0..6);
        assert!((pinned_field.2 - 47.).abs() < 1. && (pinned_field.3 - pin).abs() < 1.);
        shot!("rename-pinned");
        key!("escape");
        assert!(!actions!().2 && state!().3 == Some(ids[1]));
        open!(pin);
        choose!("Mute Tab");
        assert!(snapshot(&client, &a.session_id).windows[1].muted);
        open!(pin);
        assert!(actions!().0.contains(&"Unmute Tab".to_string()));
        shot!("muted");
        choose!("Copy Working Directory");
        let copied = handle
            .update(cx, |v, _, _| v.take_preview_copy())
            .unwrap()
            .unwrap();
        assert_eq!(
            std::path::Path::new(&copied.text().unwrap()),
            std::path::Path::new(&a.cwd)
        );
        open!(pin);
        choose!("Unpin");
        assert!(actions!().3.is_empty());
        assert_eq!(state!().0, original);
        open!(last);
        assert!(!actions!().0.contains(&"Close Pane".to_string()));
        t.click(153., last + 18.);
        wait!(210);
        let title = field!();
        assert_eq!(title.1, 0..7);
        assert!((title.2 - 47.).abs() < 1. && (title.3 - last).abs() < 1.);
        key!("backspace");
        assert!(field!().0.is_empty());
        shot!("rename-empty");
        handle.update(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "fa", Some(2..2), w, cx);
            assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        }).unwrap();
        key!("enter");
        assert!(actions!().2);
        shot!("rename-ime");
        handle.update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "发布", w, cx);
            assert_eq!(v.marked_text_range(w, cx), None);
        }).unwrap();
        wait!(150);
        let typed = field!();
        assert_eq!(typed.0, "发布");
        assert_eq!(typed.1, 2..2);
        let main = view.update_in(cx, |_, w, _| LightTarget::new(w)).unwrap();
        tile_roundtrip::activate(main, cx).await;
        assert!(!field!().4);
        tile_roundtrip::activate(t, cx).await;
        assert!(field!().4);
        assert_eq!(field!().1, typed.1);
        assert_eq!(snapshot(&client, &a.session_id).windows[2].label, "Release");
        // The previous IME commit leaves a collapsed caret at the end.
        key!("ctrl-a");
        assert_eq!(field!().1, 0..2);
        replace!("  Release · 发布  ");
        shot!("rename");
        key!("enter");
        wait!(430);
        assert_eq!(
            snapshot(&client, &a.session_id).windows[2].label,
            "Release · 发布"
        );
        assert_eq!(state!().3, Some(ids[1]));
        open!(head);
        shot!("session-menu");
        choose!("Rename Session…");
        let group = field!();
        assert_eq!(group.1, 0..6);
        assert!((group.2 - 22.).abs() < 1. && (group.3 - head + 2.).abs() < 1.);
        key!("backspace");
        shot!("session-empty");
        replace!("Orbit");
        shot!("session-edit");
        key!("escape");
        assert_eq!(snapshot(&client, &b.session_id).label, "Studio");
        open!(head);
        choose!("Rename Session…");
        replace!("Orbit");
        key!("enter");
        wait!(390);
        assert_eq!(snapshot(&client, &b.session_id).label, "Orbit");
        open!(head);
        choose!("New Tab in Session");
        wait!(290);
        let draft = original[1].1[1] + 32.;
        open!(draft);
        assert_eq!(actions!().0, ["Rename Tab…", "Close Tab"]);
        shot!("draft-menu");
        choose!("Rename Tab…");
        key!("backspace");
        assert!(field!().0.is_empty());
        shot!("draft-empty");
        replace!("Design sync");
        key!("enter");
        shot!("draft-name");
        open!(draft);
        choose!("Close Tab");
        assert_eq!(order(&b.session_id), other);
        open!(start);
        choose!("Move Tab Down");
        wait!(380);
        assert_eq!(
            order(&a.session_id),
            [before[0].clone(), before[2].clone(), before[1].clone()]
        );
        shot!("reordered");

        // The filter keeps its query, but all new text and Escape now belong
        // to the rename editor. Clearing the filter restores the full list.
        let fy = handle.update(cx, |_, w, _| f32::from(w.viewport_size().height) - 25.).unwrap();
        t.send(WM_MOUSEMOVE, 25., fy, false);
        wait!(430);
        t.click(74., fy);
        wait!(150);
        assert!(footer!().1);
        handle.update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "Release", w, cx);
        }).unwrap();
        wait!(220);
        assert_eq!(footer!().3, 1);
        let filtered = state!().0[0].1[0];
        open!(filtered);
        choose!("Rename Tab…");
        replace!("临时名称");
        assert_eq!(field!().0, "临时名称");
        assert_eq!(footer!().2, "Release");
        assert!(!footer!().1);
        shot!("rename-filtered");
        key!("escape");
        assert!(!actions!().2);
        assert_eq!(footer!().2, "Release");
        assert_eq!(snapshot(&client, &a.session_id).windows[1].label, "Release · 发布");
        t.click(74., fy);
        wait!(160);
        key!("escape");
        assert_eq!(footer!().3, 6);
        eprintln!("Agents sidebar passed: split, submenu, pin, selection, drag guard, mute, copy, unpin, tab and session rename, Escape, draft, reorder");
        return;
    }
    shot!("before");
    down!(start);
    drag!(96., start + 1.);
    assert!(!state!().1);
    up!(96., start + 1.);
    assert_eq!(state!().3, Some(ids[1]));
    down!(start);
    drag!(113., last + 8.);
    shot!("lift");
    assert!(state!().1, "drag did not lift");
    assert_eq!(order(&a.session_id), before);
    gpui::AnyWindowHandle::from(handle)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx);
        })
        .unwrap();
    wait!(55);
    assert!(!state!().1);
    up!(113., last + 8.);
    shot!("escape");
    assert_eq!(order(&a.session_id), before);
    down!(start);
    drag!(341., start + 12.);
    shot!("outside");
    up!(341., start + 12.);
    assert_eq!(order(&a.session_id), before);
    down!(start);
    drag!(93., last + 8.);
    up!(93., last + 8.);
    shot!("ordered");
    assert_eq!(
        order(&a.session_id),
        [before[0].clone(), before[2].clone(), before[1].clone()]
    );
    let row = state!().0[0].1[2] + 12.;
    t.click(79., head);
    wait!(440);
    assert_eq!(
        handle.update(cx, |v, _, _| v.activity_state().2).unwrap(),
        4
    );
    down!(row);
    drag!(91., head);
    assert_eq!(
        handle.update(cx, |v, _, _| v.activity_state().2).unwrap(),
        4
    );
    // Check before capturing: saving the PNG can take longer than the
    // spring-open timer, even though the frame was still folded.
    let hwnd = t.hwnd;
    wait!(90);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "deck-tabs-folded") })
        .await;
    wait!(930);
    assert_eq!(
        handle.update(cx, |v, _, _| v.activity_state().2).unwrap(),
        6
    );
    let destination = state!().0[1].1[1] - 9.;
    drag!(101., destination);
    shot!("insert");
    assert_eq!(order(&b.session_id), other);
    up!(101., destination);
    shot!("moved");
    assert_eq!(order(&a.session_id), [before[0].clone(), before[2].clone()]);
    assert_eq!(
        order(&b.session_id),
        [other[0].clone(), before[1].clone(), other[1].clone()]
    );
    assert_eq!(state!().3, Some(ids[1]));
    let moved = snapshot(&client, &b.session_id);
    assert_eq!(
        moved.windows[1]
            .blocks
            .iter()
            .map(|b| &b.block_id)
            .collect::<Vec<_>>(),
        a.windows[1]
            .blocks
            .iter()
            .map(|b| &b.block_id)
            .collect::<Vec<_>>()
    );
    view.update_in(cx, |v, _, _| {
        let target = v
            .sessions
            .iter()
            .find(|s| s.server_session_id.as_deref() == Some(&b.session_id))
            .unwrap();
        assert!(panes.iter().all(|p| Arc::ptr_eq(&target.panes[&p.id], p)));
    })
    .unwrap();
    let source = state!().0[0].1[1];
    down!(source);
    drag!(114., 422.);
    shot!("new");
    up!(114., 422.);
    shot!("created");
    assert_eq!(order(&a.session_id), [before[0].clone()]);
    let new_sid = view
        .update_in(cx, |v, _, _| {
            assert_eq!(v.sessions.len(), 3);
            v.sessions
                .iter()
                .find(|s| {
                    s.tabs.first().and_then(|t| t.server_window_id.as_ref()) == Some(&before[2])
                })
                .unwrap()
                .server_session_id
                .clone()
                .unwrap()
        })
        .unwrap();
    assert_eq!(order(&new_sid), [before[2].clone()]);
    assert_eq!(state!().3, Some(ids[1]));
    eprintln!("Deck tab drag passed: click, lift, escape, outside cancel, reorder, delayed expansion, anchored move, same split IDs and PTYs, new session");
}
