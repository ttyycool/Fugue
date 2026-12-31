//! Break only the workspace pipe. The same child process writes while its
//! stream is absent so a stale pane or replacement shell cannot pass.
use super::*;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use windows_sys::Win32::UI::{
    Input::KeyboardAndMouse::{MapVirtualKeyW, MAPVK_VK_TO_VSC},
    WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
};

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    macro_rules! until {
        ($name:literal,$condition:expr) => {{
            let start = std::time::Instant::now();
            while !($condition) {
                assert!(
                    start.elapsed() < Duration::from_secs(12),
                    "Timed out checking {}",
                    $name
                );
                wait(60).await;
            }
            eprintln!("Verified {}", $name);
        }};
    }
    macro_rules! shot {
        ($hwnd:expr,$name:literal) => {{
            wait(300).await;
            let target = $hwnd;
            executor.spawn(async move { capture(target, $name) }).await;
        }};
    }
    let (server,client,info,model)=executor.spawn(async {
        let mut server=host_roundtrip::Sandbox::new();
        let client=server.start();
        let program=r#"
[Console]::WriteLine('Session ready')
while (-not (Test-Path -LiteralPath 'resume.marker')) { Start-Sleep -Milliseconds 50 }
[Console]::WriteLine('Written while disconnected')
while ($true) {
    $key=[Console]::ReadKey($true)
    if ($key.Key -eq 'Enter') { break }
    [Console]::WriteLine("Live key $($key.Key)")
}
[Console]::WriteLine('Finished')
"#;
        let snap:SessionSnapshot=serde_json::from_value(client.call_rpc("session.create",
            serde_json::json!({"command":["powershell.exe","-NoProfile","-NoLogo","-Command",program],
            "label":"Live reconnect", "cwd":server.dir.path(),"cols":100,"rows":30})).unwrap()).unwrap();
        let model=SessionModel::from_server_snapshot(&snap,client.clone()).unwrap();
        let info=client.fetch_info().unwrap();
        (server,client,info,model)
    }).await;
    let original_pid = info.server_pid;
    let session_id = model.server_session_id.clone().unwrap();
    let id = model.id;
    let tab = model.selected_tab;
    let old = model.focused_pane().unwrap();
    let text = |p: &TerminalPane| {
        p.snapshot_lines(FugueTheme::default_light(), Default::default())
            .0
            .into_iter()
            .flat_map(|row| row.cells.into_iter().map(|c| c.ch))
            .collect::<String>()
    };
    let allow = Arc::new(AtomicBool::new(false));
    let attempts = Arc::new(AtomicUsize::new(0));
    let launches = Arc::new(AtomicUsize::new(0));
    // Only the scratch daemon that we explicitly hand to the recovery
    // callback may be launched. Never use the installed companion in a test.
    let recovery = Arc::new(Mutex::new(None::<host_roundtrip::Sandbox>));
    let pipe = server.pipe.clone();
    let (hwnd, count) = view
        .update_in(cx, |v, w, cx| {
            assert!(v.local_server.is_none());
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.local_server = Some(client.clone());
            v.local_server_info = Some(info);
            v.active_session = id;
            v.sessions.push(model);
            v.focus_handle.focus(w);
            let ready = allow.clone();
            let tries = attempts.clone();
            let starts = launches.clone();
            let parked = recovery.clone();
            let requested_server = recovery.clone();
            local_reconnect::observe(
                v,
                cx,
                move |requested| {
                    if requested {
                        let mut slot = requested_server.lock().unwrap();
                        let sandbox = slot.as_mut().expect("only an explicit New Session may start the test server");
                        assert_eq!(sandbox.pipe, pipe);
                        return Ok(sandbox.start());
                    }
                    tries.fetch_add(1, Ordering::SeqCst);
                    anyhow::ensure!(
                        ready.load(Ordering::SeqCst),
                        "Test pipe temporarily unavailable"
                    );
                    crate::remote::runtime()
                        .block_on(FugueClient::connect_windows_pipe(&pipe))
                        .map(|(client, _)| client)
                },
                move |dir, endpoint| {
                    starts.fetch_add(1, Ordering::SeqCst);
                    let mut slot = parked.lock().unwrap();
                    let Some(sandbox) = slot.as_mut() else {
                        anyhow::bail!("unexpected automatic start")
                    };
                    assert_eq!(endpoint, sandbox.pipe);
                    assert_eq!(
                        std::fs::canonicalize(dir).unwrap(),
                        std::fs::canonicalize(sandbox.dir.path()).unwrap()
                    );
                    let _client = sandbox.start_with_policy(false, true);
                    Ok(())
                },
            );
            cx.notify();
            (own_handle(w), v.sessions.len())
        })
        .unwrap();
    until!(
        "initial terminal stream",
        text(&old).contains("Session ready")
    );
    shot!(hwnd, "reconnect-before");
    view.update_in(cx, |v, _, cx| {
        v.overlay = ActiveOverlay::Settings(Some(SettingsTab::RemoteHosts));
        cx.notify()
    })
    .unwrap();
    wait(720).await;
    let settings = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    target.click(635., 100.);
    wait(390).await;
    view.update_in(cx, |v, _, cx| {
        v.fixture_submit_host("https://example.invalid", "test-only", "Pending name");
        cx.notify();
    })
    .unwrap();
    shot!(target.hwnd, "reconnect-draft");
    client.disconnect();
    until!(
        "offline settings",
        view.update_in(cx, |v, _, _| v.services.unavailable()
            && v.local_server.is_none())
            .unwrap()
            && attempts.load(Ordering::SeqCst) > 0
    );
    assert!(!old.accepts_input());
    std::fs::write(server.dir.path().join("resume.marker"), "").unwrap();
    shot!(target.hwnd, "reconnect-offline");
    assert!(!text(&old).contains("Written while disconnected"));
    let observer = crate::remote::runtime()
        .block_on(FugueClient::connect_windows_pipe(&server.pipe))
        .unwrap()
        .0;
    observer
        .call_rpc(
            "session.set_label",
            serde_json::json!({"session_id":session_id,"label":"Changed offline"}),
        )
        .unwrap();
    let manual_start = std::time::Instant::now();
    allow.store(true, Ordering::SeqCst);
    target.click(477., 356.);
    until!(
        "manual reconnect",
        view.update_in(cx, |v, _, _| !v.services.unavailable()
            && v.local_server.as_ref().is_some_and(|c| c.is_connected()))
            .unwrap()
    );
    until!(
        "replacement subscription and replay",
        view.update_in(cx, |v, _, _| v.focused_pane().is_some_and(|p| p
            .accepts_input()
            && text(&p).contains("Written while disconnected")))
            .unwrap()
    );
    assert!(
        manual_start.elapsed() < Duration::from_millis(2450),
        "manual retry waited for background backoff"
    );
    let (next, pane) = view
        .update_in(cx, |v, _, _| {
            assert_eq!(v.active_session, id);
            assert_eq!(v.sessions.len(), count);
            assert_eq!(v.active_session().unwrap().selected_tab, tab);
            assert_eq!(v.active_session().unwrap().name, "Changed offline");
            assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
            v.fixture_recovered_host("Pending name");
            let pane = v.focused_pane().unwrap();
            assert_eq!(old.block_id, pane.block_id);
            assert!(!old.shares_terminal(&pane));
            (v.local_server.clone().unwrap(), pane)
        })
        .unwrap();
    assert_eq!(next.fetch_info().unwrap().server_pid, original_pid);
    shot!(target.hwnd, "reconnect-recovered");
    gpui::AnyWindowHandle::from(settings)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx);
        })
        .unwrap();
    wait(380).await;
    target.click(26., 26.);
    wait(600).await;
    view.update_in(cx, |v, w, cx| {
        hotkey::show(w, cx);
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    until!(
        "focus follows new terminal",
        view.update_in(cx, |v, _, _| v.terminal_focus.owns(&pane))
            .unwrap()
    );
    let key = |vk: u16| unsafe {
        let scan = MapVirtualKeyW(vk.into(), MAPVK_VK_TO_VSC) as isize;
        let down = 1 | (scan << 16);
        assert_ne!(PostMessageW(hwnd as _, WM_KEYDOWN, vk.into(), down), 0);
        assert_ne!(
            PostMessageW(hwnd as _, WM_KEYUP, vk.into(), down | (3 << 30)),
            0
        );
    };
    key(b'K' as u16);
    until!(
        "native key reaches original PTY",
        text(&pane).contains("Live key K")
    );
    shot!(hwnd, "reconnect-live");
    assert_eq!(text(&pane).matches("Live key K").count(), 1);
    // With Settings closed, fail the first attempt and wait for the
    // background retry. The scratch shell and all unaffected sessions stay put.
    let baseline = attempts.load(Ordering::SeqCst);
    allow.store(false, Ordering::SeqCst);
    next.disconnect();
    until!(
        "automatic reconnect attempted",
        attempts.load(Ordering::SeqCst) > baseline
    );
    wait(540).await;
    assert_eq!(attempts.load(Ordering::SeqCst), baseline + 1);
    allow.store(true, Ordering::SeqCst);
    until!(
        "automatic recovery without opening settings",
        view.update_in(cx, |v, _, _| v
            .focused_pane()
            .is_some_and(|p| p.accepts_input()
                && v.terminal_focus.owns(&p)
                && text(&p).contains("Live key K")))
            .unwrap()
    );
    let resumed = view
        .update_in(cx, |v, _, _| {
            assert_eq!(v.sessions.len(), count);
            assert_eq!(v.active_session, id);
            assert_eq!(v.active_session().unwrap().selected_tab, tab);
            v.focused_pane().unwrap()
        })
        .unwrap();
    assert_eq!(resumed.block_id, old.block_id);
    assert!(!pane.accepts_input());
    key(b'Z' as u16);
    until!(
        "live input after automatic reconnect",
        text(&resumed).contains("Live key Z")
    );
    shot!(hwnd, "reconnect-auto");
    assert_eq!(text(&resumed).matches("Live key Z").count(), 1);
    key(13);
    until!("exit reported on new stream", resumed.exit.finished());
    assert_eq!(observer.fetch_state().unwrap().sessions.len(), 1);
    // A full daemon restart has no PTY handoff on Windows. Rebuild only
    // the selected session, once, without disturbing the scratch ConPTY.
    let cwd = server.dir.path().to_str().unwrap().to_owned();
    let layout = observer
        .create_session(Some("Project"), Some(&cwd), 100, 30)
        .unwrap();
    let extra = observer
        .new_window(&layout.session_id, Some(&cwd), 100, 30)
        .unwrap();
    observer
        .call_rpc(
            "window.rename",
            serde_json::json!({"window_id":extra.window_id,"label":"Build"}),
        )
        .unwrap();
    observer
        .split_block(&extra.block_id, "right", Uuid::new_v4())
        .unwrap();
    until!(
        "external two-tab session",
        view.update_in(cx, |v, _, _| v.sessions.iter().any(|s| s
            .server_session_id
            .as_ref()
            == Some(&layout.session_id)
            && s.tabs.len() == 2
            && s.tabs[1].label.as_deref() == Some("Build")
            && s.panes.len() == 3))
            .unwrap()
    );
    let (old_id, previous, main, width, height) = view
        .update_in(cx, |v, w, cx| {
            let s = v
                .sessions
                .iter_mut()
                .find(|s| s.server_session_id.as_ref() == Some(&layout.session_id))
                .unwrap();
            s.selected_tab = s.tabs[1].id;
            v.active_session = s.id;
            v.prefs.notifications.position = 5;
            cx.notify();
            (
                s.id,
                s.focused_pane().unwrap(),
                LightTarget::new(w),
                f32::from(w.viewport_size().width),
                f32::from(w.viewport_size().height),
            )
        })
        .unwrap();
    until!(
        "live split before restart",
        !text(&previous).trim().is_empty()
    );
    allow.store(false, Ordering::SeqCst);
    let mut server = server;
    server.stop();
    until!(
        "read-only terminal after server loss",
        view.update_in(cx, |v, _, cx| v.local_server.is_none()
            && v.recovery_kind(cx) == Some(restore::restart::Kind::Offline)
            && !v.terminal_focus.active())
            .unwrap()
    );
    assert!(!previous.accepts_input());
    shot!(hwnd, "reconnect-stopped");
    main.click(width - 36., height - 42.);
    until!(
        "dismiss offline notice",
        view.update_in(cx, |v, _, cx| v.recovery_kind(cx).is_none())
            .unwrap()
    );
    shot!(hwnd, "reconnect-dismissed");
    let (server, new_server) = executor
        .spawn(async move {
            let new_server = server.start();
            (server, new_server)
        })
        .await;
    assert_ne!(new_server.fetch_info().unwrap().server_pid, original_pid);
    allow.store(true, Ordering::SeqCst);
    until!(
        "new daemon offers layout recovery",
        view.update_in(cx, |v, _, cx| v.recovery_kind(cx)
            == Some(restore::restart::Kind::Restarted))
            .unwrap()
    );
    assert!(new_server.fetch_state().unwrap().sessions.is_empty());
    shot!(hwnd, "reconnect-restart");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!(hwnd, "reconnect-restart-zh");
    main.click(width - 36., height - 42.);
    until!(
        "dismiss recovery",
        view.update_in(cx, |v, _, cx| v.recovery_kind(cx).is_none())
            .unwrap()
    );
    wait(360).await;
    key(b'R' as u16);
    until!(
        "input on lost terminal reveals recovery without launching",
        view.update_in(cx, |v, _, cx| v.recovery_kind(cx)
            == Some(restore::restart::Kind::Restarted))
            .unwrap()
    );
    wait(360).await;
    assert!(new_server.fetch_state().unwrap().sessions.is_empty());
    main.click(width - 87., height - 42.);
    until!(
        "restored layout and keyboard focus",
        view.update_in(cx, |v, _, cx| v.active_session != old_id
            && v.recovery_kind(cx).is_none()
            && v.focused_pane()
                .is_some_and(|p| p.accepts_input() && v.terminal_focus.owns(&p)))
            .unwrap()
    );
    wait(650).await;
    let shell = view
        .update_in(cx, |v, _, _| {
            assert_eq!(v.sessions.len(), count + 1);
            let s = v.active_session().unwrap();
            assert_eq!(s.name, "Project");
            assert_eq!(s.tabs.len(), 2);
            assert_eq!(s.tabs[1].id, s.selected_tab);
            assert_eq!(s.tabs[1].label.as_deref(), Some("Build"));
            assert_eq!(s.tabs[1].pane_ids().len(), 2);
            assert!(s.panes.values().all(|p| p.accepts_input()));
            assert!(v
                .sessions
                .iter()
                .any(|s| s.client.is_none() && s.focused_pane().unwrap().accepts_input()));
            s.focused_pane().unwrap()
        })
        .unwrap();
    assert_ne!(shell.block_id, previous.block_id);
    assert_eq!(new_server.fetch_state().unwrap().sessions.len(), 1);
    assert_eq!(
        std::fs::canonicalize(&*shell.cwd.lock().unwrap()).unwrap(),
        std::fs::canonicalize(&cwd).unwrap()
    );
    shell.write_input(b"echo FUGUE_RECOVERED\r");
    until!(
        "shell responds in restored split",
        text(&shell).matches("FUGUE_RECOVERED").count() >= 2
    );
    shot!(hwnd, "reconnect-restored");
    // Reuse the transition to a holder-capable daemon to exercise the
    // one-shot restore. No additional server or application window.
    let before = new_server.call_rpc("server.info", serde_json::json!({})).unwrap();
    let (send, receive) = tokio::sync::oneshot::channel();
    cx.update(|_, cx| {
        cx.defer(move |cx| {
            let ticket = restore::restart::Restart::capture(
                before["server_pid"].as_u64().unwrap(), &before, cx,
            );
            let _ = send.send(ticket);
        });
    }).unwrap();
    let ticket = receive.await.unwrap().expect("direct session in the active window");
    allow.store(false, Ordering::SeqCst);
    new_server.call_rpc(
        "server.restart", serde_json::json!({"keep_terminals":false, "relaunch":false}),
    ).unwrap();
    ticket.accept();
    let (mut server, hosted) = executor
        .spawn(async move {
            let mut server = server;
            server.wait_for_exit();
            let hosted = server.start_with_policy(false, true);
            (server, hosted)
        })
        .await;
    let hosted_pid = hosted.fetch_info().unwrap().server_pid;
    allow.store(true, Ordering::SeqCst);
    until!(
        "connected to holder-capable server",
        view.update_in(cx, |v, _, _| v
            .local_server_info
            .as_ref()
            .is_some_and(|i| i.server_pid == hosted_pid))
            .unwrap()
    );
    until!(
        "confirmed restart restores the split and selected tab once",
        view.update_in(cx, |v, _, cx| v.recovery_kind(cx).is_none()
            && v.sessions.len() == count + 1
            && v.active_session().is_some_and(|s| s.name == "Project"
                && s.tabs.len() == 2 && s.tabs[1].id == s.selected_tab
                && s.tabs[1].label.as_deref() == Some("Build")
                && s.panes.len() == 3
                && s.focused_pane().is_some_and(|p| p.accepts_input() && p.block_id != shell.block_id)))
            .unwrap()
    );
    let restored = hosted.fetch_state().unwrap();
    assert_eq!(restored.sessions.len(), 1);
    hosted.destroy_session(&restored.sessions[0].session_id);
    until!(
        "fixture has only the original scratch sessions",
        view.update_in(cx, |v, _, _| v.sessions.len() == count).unwrap()
    );
    let program = r#"
[Console]::WriteLine("Before restart PID $PID")
$until = (Get-Date).AddSeconds(65)
while (-not (Test-Path -LiteralPath 'gap.marker')) {
    if ((Get-Date) -gt $until) { exit 1 }
    Start-Sleep -Milliseconds 50
}
[Console]::WriteLine("In gap PID $PID")
while ((Get-Date) -lt $until) {
    if ([Console]::KeyAvailable) {
        $k=[Console]::ReadKey($true)
        [Console]::WriteLine("Same PID $PID got $($k.Key)")
    }
    Start-Sleep -Milliseconds 40
}
"#;
    let snap: SessionSnapshot = serde_json::from_value(
        hosted
            .call_rpc(
                "session.create",
                serde_json::json!({
                    "command":["powershell.exe","-NoProfile","-NoLogo","-Command",program],
                    "cwd":cwd,"label":"Live handoff","cols":100,"rows":30
                }),
            )
            .unwrap(),
    )
    .unwrap();
    let block = &snap.windows[0].blocks[0];
    let pid = block.pid;
    let info = hosted
        .call_rpc("server.info", serde_json::json!({}))
        .unwrap();
    assert_eq!(
        info["pty_holders"]["terminals_survive_restart"], true,
        "{:?}",
        info["pty_holders"]
    );
    let holder = info["pty_holders"]["blocks"][0]["holder_pid"]
        .as_i64()
        .unwrap();
    assert_ne!(holder, pid as i64);
    until!(
        "listed hosted shell",
        view.update_in(cx, |v, _, _| v
            .sessions
            .iter()
            .any(|s| s.server_session_id.as_ref() == Some(&snap.session_id)))
            .unwrap()
    );
    let (live_id, held, total) = view
        .update_in(cx, |v, w, cx| {
            let s = v
                .sessions
                .iter()
                .find(|s| s.server_session_id.as_ref() == Some(&snap.session_id))
                .unwrap();
            v.active_session = s.id;
            v.focus_handle.focus(w);
            cx.notify();
            (s.id, s.focused_pane().unwrap(), v.sessions.len())
        })
        .unwrap();
    until!(
        "original PowerShell PID on screen",
        text(&held).contains(&format!("Before restart PID {pid}"))
    );
    shot!(hwnd, "reconnect-hosted");
    allow.store(false, Ordering::SeqCst);
    let restarting = hosted
        .call_rpc(
            "server.restart",
            serde_json::json!({"keep_terminals":true,"relaunch":false}),
        )
        .unwrap();
    assert_eq!(restarting["kept"], 1);
    assert_eq!(restarting["ending"], 0);
    server.wait_for_exit();
    std::fs::write(server.dir.path().join("gap.marker"), "").unwrap();
    allow.store(true, Ordering::SeqCst);
    wait(2100).await;
    assert_eq!(
        launches.load(Ordering::SeqCst),
        0,
        "announced restart must give its initiator ten seconds"
    );
    view.update_in(cx, |v, _, cx| {
        assert!(
            v.services.connecting(),
            "settings must stay in the connecting state"
        );
        assert!(
            v.recovery_kind(cx).is_none(),
            "no offline or restore action during handoff"
        );
    })
    .unwrap();
    assert!(!held.accepts_input());
    assert!(!text(&held).contains("In gap"));
    let after = server.start_with_policy(false, true);
    let info = after
        .call_rpc("server.info", serde_json::json!({}))
        .unwrap();
    assert_ne!(info["server_pid"], hosted_pid);
    assert_eq!(
        info["pty_holders"]["last_start"]["source"], "handoff",
        "{:?}",
        info["pty_holders"]
    );
    assert_eq!(info["pty_holders"]["blocks"][0]["holder_pid"], holder);
    let current = after.fetch_state().unwrap();
    assert_eq!(current.sessions.len(), 1);
    let live = &current.sessions[0].windows[0].blocks[0];
    assert_eq!(live.block_id, block.block_id);
    assert_eq!(live.pid, pid);
    allow.store(true, Ordering::SeqCst);
    until!(
        "rejoined previous daemon's live ConPTY with gap output",
        view.update_in(cx, |v, _, cx| v.active_session == live_id
            && v.sessions.len() == total
            && v.recovery_kind(cx).is_none()
            && v.focused_pane().is_some_and(|p| p.accepts_input()
                && v.terminal_focus.owns(&p)
                && text(&p).contains(&format!("In gap PID {pid}"))))
            .unwrap()
    );
    let same = view
        .update_in(cx, |v, _, _| v.focused_pane().unwrap())
        .unwrap();
    key(b'J' as u16);
    until!(
        "original PowerShell accepts native input after server replacement",
        text(&same).contains(&format!("Same PID {pid} got J"))
    );
    for expected in ["Before restart PID", "In gap PID", "got J"] {
        assert_eq!(text(&same).matches(expected).count(), 1);
    }
    shot!(hwnd, "reconnect-handoff");
    // No handoff or server.stopping here. Restore the block and its
    // tab from the checkpoint, replay the ring and continue in the same PTY.
    until!(
        "layout checkpoint recorded",
        std::fs::read_to_string(server.dir.path().join("layout.json"))
            .is_ok_and(|layout| layout.contains(&block.block_id))
    );
    let crash_time = std::time::Instant::now();
    server.stop();
    *recovery.lock().unwrap() = Some(server);
    until!(
        "holder remains while daemon is absent",
        !same.accepts_input()
            && view
                .update_in(cx, |v, _, _| v.local_server.is_none())
                .unwrap()
    );
    wait(500).await;
    assert_eq!(launches.load(Ordering::SeqCst), 0);
    until!(
        "desktop automatically restarts the missing server",
        view.update_in(cx, |v, _, _| v
            .local_server
            .as_ref()
            .is_some_and(|c| c.is_connected()))
            .unwrap()
    );
    assert!(crash_time.elapsed() >= Duration::from_millis(1500));
    assert_eq!(launches.load(Ordering::SeqCst), 1);
    let mut server = recovery.lock().unwrap().take().unwrap();
    let rebooted = view
        .update_in(cx, |v, _, _| v.local_server.clone().unwrap())
        .unwrap();
    let recovered = rebooted
        .call_rpc("server.info", serde_json::json!({}))
        .unwrap();
    assert_eq!(
        recovered["pty_holders"]["last_start"]["source"],
        "checkpoint"
    );
    assert_eq!(recovered["pty_holders"]["blocks"][0]["holder_pid"], holder);
    allow.store(true, Ordering::SeqCst);
    until!(
        "crash reattached with one copy of previous output",
        view.update_in(cx, |v, _, cx| v.active_session == live_id
            && v.sessions.len() == total
            && v.recovery_kind(cx).is_none()
            && v.focused_pane().is_some_and(|p| p.accepts_input()
                && v.terminal_focus.owns(&p)
                && p.block_id == held.block_id
                && text(&p).matches("got J").count() == 1))
            .unwrap()
    );
    let final_pane = view
        .update_in(cx, |v, _, _| v.focused_pane().unwrap())
        .unwrap();
    key(b'C' as u16);
    until!(
        "native input reaches the original shell after a crash",
        text(&final_pane).contains(&format!("Same PID {pid} got C"))
    );
    shot!(hwnd, "reconnect-crash");
    rebooted
        .call_rpc("server.shutdown", serde_json::json!({}))
        .unwrap();
    server.wait_for_exit();
    until!(
        "stop removes holder metadata",
        !server
            .dir
            .path()
            .join("holders")
            .read_dir()
            .unwrap()
            .flatten()
            .any(|e| e.path().extension().is_some_and(|ext| ext == "json"))
    );
    until!(
        "intentional server stop reaches the desktop",
        view.update_in(cx, |v, _, _| v.local_server.is_none())
            .unwrap()
    );
    assert_eq!(rebooted.stop_notice(), crate::remote::StopNotice::Stop);
    wait(2300).await;
    assert_eq!(
        launches.load(Ordering::SeqCst),
        1,
        "explicit stop must not be undone"
    );
    assert!(view
        .update_in(cx, |v, _, _| v.local_server.is_none())
        .unwrap());
    // A subsequent explicit New Session is allowed to start the service.
    // Use the release path without enabling the installed endpoint.
    *recovery.lock().unwrap() = Some(server);
    view.update_in(cx, |v, _, cx| {
        v.wait_for_local_session(Some("After explicit stop".into()), None, false);
        cx.notify();
    }).unwrap();
    until!(
        "one requested session on a new server after explicit stop",
        view.update_in(cx, |v, _, _| {
            v.session_launches.idle() && v.active_session().is_some_and(|s| {
                s.name == "After explicit stop" && s.server_session_id.is_some()
                    && s.client.as_ref().is_some_and(|c| c.is_connected())
            })
        }).unwrap()
    );
    shot!(hwnd, "reconnect-requested");
    let (requested, active) = view.update_in(cx, |v, _, _| {
        let pair = (v.local_server.clone().unwrap(), v.active_session);
        v.detach_all_for_shutdown();
        pair
    }).unwrap();
    assert_eq!(requested.fetch_state().unwrap().sessions.len(), 1);
    let mut reopened = Vec::new();
    let created = LaunchArgs::default().attach_sessions(&requested, &mut reopened, false).unwrap();
    assert!(created.is_none());
    assert_eq!(reopened.len(), 1);
    assert_eq!(reopened[0].id, active);
    eprintln!("Verified client quit detaches and reopening reuses the same server session");
    assert_eq!(launches.load(Ordering::SeqCst), 1);
    requested.call_rpc("server.shutdown", serde_json::json!({})).unwrap();
    recovery.lock().unwrap().take().unwrap().wait_for_exit();
}
