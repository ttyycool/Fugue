//! Restore an identified conversation in a new PTY using a disposable
//! CLI stub and two local store snapshots. No account or external requests.
use super::*;
use serde_json::json;

const THREAD: &str = "01a25e98-f090-7c9c-bb16-d264e1234567";

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($n:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($n))
                .await
        };
    }
    macro_rules! until {
        ($message:literal, $condition:expr) => {{
            let start = std::time::Instant::now();
            while !($condition) {
                assert!(start.elapsed() < Duration::from_secs(18), $message);
                wait!(70);
            }
            eprintln!("Restore passed {}", $message);
        }};
    }
    let hwnd = cx.update(|w, _| LightTarget::new(w).hwnd).unwrap();
    macro_rules! shot {
        ($name:literal) => {{
            wait!(260);
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    let mut server = host_roundtrip::Sandbox::new();
    let root = server.dir.path().to_owned();
    let dir = FuguePreferences::config_path().parent().unwrap().to_owned();
    let db = root.join("state_5.sqlite");
    std::fs::copy(dir.join("before.sqlite"), &db).unwrap();
    std::fs::write(root.join("isolated-restore"), THREAD).unwrap();
    let exe = root.join("codex.exe");
    std::fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();
    let client = server.start_isolated(true);
    let snap: fugue_protocol::SessionSnapshot = serde_json::from_value(
        client
            .call_rpc(
                "session.create",
                json!({"label":"Studio","cwd":root, "cols":110, "rows":32,
            "command":[exe,"--fugue-test-history",THREAD,"--fugue-test-startup"]}),
            )
            .unwrap(),
    )
    .unwrap();
    let session = SessionModel::from_server_snapshot(&snap, client.clone()).unwrap();
    let pane = session.focused_pane().unwrap();
    let (previous, old_id) = view
        .update_in(cx, |v, w, cx| {
            let old_id = std::mem::replace(&mut v.active_session, session.id);
            let previous = std::mem::replace(&mut v.sessions, vec![session]);
            v.focus_handle.focus(w);
            cx.notify();
            (previous, old_id)
        })
        .unwrap();
    until!("initial terminal output", pane.search("Restoring session...").total() > 0);
    // ConPTY initially sends the application's absolute executable path.
    // Poll through the first title lookup before allowing the real OSC title.
    for _ in 0..14 {
        wait!(90);
        let block = client.call_rpc("block.inspect", json!({"block_id":pane.block_id})).unwrap();
        assert!(block["agent_title"].is_null(), "startup title {:?}", block["agent_title"]);
        assert_eq!(pane.program_title(), "Codex");
        assert_eq!(pane.display_title(), "Codex");
    }
    assert!(!pane.title_directory().is_empty());
    shot!("restore-startup");
    pane.write_input(b"\r");
    until!(
        "store title received",
        pane.program_title() == "Meridian 标题检查" && pane.saved_agent().is_some()
    );
    shot!("restore-before");
    client
        .call_rpc(
            "block.rename",
            json!({"block_id":pane.block_id,"label":"构建日志"}),
        )
        .unwrap();
    until!("custom label", pane.display_title() == "构建日志");
    let bytes = view
        .update_in(cx, |v, _, _| {
            serde_json::to_vec(&restore::Session::capture(v.active_session().unwrap()).unwrap())
                .unwrap()
        })
        .unwrap();
    let text = std::str::from_utf8(&bytes).unwrap();
    assert!(text.contains(THREAD) && text.contains("Meridian 标题检查"));
    assert!(!text.contains("Waiting for input") && !text.contains("--fugue-test-history"));
    let saved_path = pane.title_directory();
    shot!("restore-named");
    let saved: restore::Session = serde_json::from_slice(&bytes).unwrap();
    let mut live = vec![];
    LaunchArgs::default()
        .attach_sessions(&client, &mut live, true)
        .unwrap();
    assert_eq!(live.len(), 1);
    saved.map_tabs(&mut live[0], true);
    let attached = live[0].focused_pane().unwrap();
    assert_eq!(attached.id, pane.id);
    assert_eq!(attached.input_epoch(), 0);
    drop(live);
    client.call_rpc("server.shutdown", json!({})).unwrap();
    client.disconnect();
    server.wait_for_exit();
    std::fs::copy(dir.join("after.sqlite"), &db).unwrap();
    let client = server.start_isolated(true);
    assert!(client.fetch_state().unwrap().sessions.is_empty());
    let restored = saved.reopen(Some(&client)).unwrap();
    let resumed = restored.focused_pane().unwrap();
    assert_ne!(resumed.id, pane.id);
    assert_eq!(resumed.program_title(), "Meridian 标题检查");
    assert_eq!(resumed.display_title(), "构建日志");
    view.update_in(cx, |v, _, cx| {
        v.active_session = restored.id;
        v.sessions = vec![restored];
        cx.notify();
    })
    .unwrap();
    until!(
        "identified thread started",
        resumed
            .search(&format!("Reopened saved thread {THREAD}"))
            .total()
            == 1
    );
    assert_eq!(resumed.program_title(), "Meridian 标题检查");
    assert_eq!(resumed.title_directory(), saved_path);
    shot!("restore-loading");
    until!(
        "new store title replaced saved title",
        resumed.program_title() == "Meridian 发布计划"
    );
    assert_eq!(resumed.display_title(), "构建日志");
    assert_eq!(resumed.input_epoch(), 1);
    assert_eq!(client.fetch_state().unwrap().sessions.len(), 1);
    assert_eq!(resumed.title_directory(), saved_path);
    shot!("restore-updated");
    client
        .call_rpc(
            "block.rename",
            json!({"block_id":resumed.block_id,"label":""}),
        )
        .unwrap();
    until!(
        "restore default pane title",
        resumed.display_title() == "Meridian 发布计划"
    );
    shot!("restore-default");
    resumed.write_input(b"\r");
    until!(
        "shell after agent exit",
        fugue_pty::is_known_shell(&resumed.program_name.lock().unwrap())
            && resumed.saved_agent().is_none()
            && !resumed.program_title().contains("Meridian")
    );
    shot!("restore-shell");
    view.update_in(cx, |v, _, cx| {
        v.sessions = previous;
        v.active_session = old_id;
        cx.notify();
    })
    .unwrap();
    client.call_rpc("server.shutdown", json!({})).unwrap();
    client.disconnect();
    server.wait_for_exit();
}
