//! Exercise the Settings form against disposable servers. No endpoint, token,
// preferences or remote sessions from the installed app participate in this run.
use super::*;
use std::os::windows::process::CommandExt;
use std::process::{Child, Command, Stdio};

pub(super) struct Sandbox {
    pub(super) dir: tempfile::TempDir,
    pub(super) pipe: String,
    endpoint: String,
    token: String,
    process: Option<Child>,
}
impl Drop for Sandbox {
    fn drop(&mut self) {
        self.stop()
    }
}
impl Sandbox {
    pub(super) fn sidebar_record(&self) -> RemoteHostRecord {
        RemoteHostRecord {
            id: Uuid::new_v4(),
            label: "Studio".into(),
            token: Some(self.token.clone()),
            address: format!("http://{}", self.endpoint),
            kind: RemoteHostKind::Http,
        }
    }

    pub(super) fn new() -> Self {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        Self {
            dir: tempfile::tempdir().unwrap(),
            pipe: format!(r"\\.\pipe\fugue-{}-server", Uuid::new_v4()),
            endpoint: listener.local_addr().unwrap().to_string(),
            token: Uuid::new_v4().to_string(),
            process: None,
        }
    }
    pub(super) fn wait_for_exit(&mut self) {
        let mut child = self.process.take().unwrap();
        let start = std::time::Instant::now();
        loop {
            if let Some(status) = child.try_wait().unwrap() {
                assert!(status.success(), "server exit: {status}");
                return;
            }
            if start.elapsed() > Duration::from_secs(15) {
                self.process = Some(child);
                panic!("server did not finish stopping");
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    pub(super) fn stop(&mut self) {
        if let Some(mut p) = self.process.take() {
            let _ = p.kill();
            let _ = p.wait();
        }
    }
    pub(super) fn start(&mut self) -> Arc<FugueClient> {
        self.start_isolated(false)
    }
    pub(super) fn start_isolated(&mut self, history_fixture: bool) -> Arc<FugueClient> {
        self.start_with_policy(history_fixture, false)
    }
    pub(super) fn start_with_policy(&mut self, history_fixture: bool, holders: bool) -> Arc<FugueClient> {
        let mut command = Command::new(std::env::var_os("FUGUE_TEST_SERVER").unwrap());
        for (k, _) in std::env::vars_os() {
            if k.to_string_lossy()
                .to_ascii_uppercase()
                .starts_with("FUGUE_")
            {
                command.env_remove(k);
            }
        }
        // Tests that deliberately kill their daemon need direct terminals.
        command.env("FUGUE_PTY_HOLDERS", if holders { "1" } else { "0" });
        if history_fixture {
            // This console helper writes a local rollout. A managed app-server
            // would rewrite its arguments to attach to a hosted conversation.
            command.env("FUGUE_CODEX_APP_SERVER","0");
        }
        if history_fixture || std::env::var_os("FUGUE_TEST_CODEX").is_some() {
            for (k, _) in std::env::vars_os() {
                let key = k.to_string_lossy().to_ascii_uppercase();
                if key.starts_with("OPENAI_") || key.starts_with("CODEX_") {
                    command.env_remove(k);
                }
            }
            command.env("CODEX_HOME", self.dir.path());
        }
        if self.dir.path().join("isolated-topics").is_file() {
            command.env("FUGUE_DEBUG_FAKE_FEISHU", "1");
        }
        if self.dir.path().join("isolated-restore").is_file() {
            let paths = std::env::var_os("PATH").unwrap();
            command.env("PATH", std::env::join_paths(
                std::iter::once(self.dir.path().to_owned()).chain(std::env::split_paths(&paths))
            ).unwrap());
        }
        if self.dir.path().join("isolated-switch").is_file(){
            let root=self.dir.path();
            let system=std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join("System32");
            let mut paths=vec![root.to_owned(),system.clone(),system.join(r"WindowsPowerShell\v1.0")];
            // The private switch fixture reads a real, temporary Git worktree.
            if let Some(git)=std::env::var_os("PATH").and_then(|p|std::env::split_paths(&p).find(|d|d.join("git.exe").is_file())){
                paths.push(git);
            }
            if let Some(dir)=std::env::var_os("FUGUE_GHOSTTY_VT_DIR"){
                paths.push(std::path::PathBuf::from(dir).join("bin"));
            }
            let path=std::env::join_paths(paths).unwrap();
            for (key,_) in std::env::vars_os(){
                let name=key.to_string_lossy().to_ascii_uppercase();
                if name.starts_with("ANTHROPIC_")||name.starts_with("CLAUDE_"){command.env_remove(key);}
            }
            command.current_dir(root).env("PATH",path).env("HOME",root).env("USERPROFILE",root)
                .env("APPDATA",root).env("LOCALAPPDATA",root).env("CLAUDE_CONFIG_DIR",root.join(".claude"));
        }
        self.process = Some(
            command
                .arg("--state-dir")
                .arg(self.dir.path())
                .args([
                    "--socket",
                    &self.pipe,
                    "--http-bind",
                    &self.endpoint,
                    "--auth-token",
                    &self.token,
                ])
                .creation_flags(0x08000000)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let start = std::time::Instant::now();
        loop {
            if let Ok((client, _)) =
                crate::remote::runtime().block_on(FugueClient::connect_windows_pipe(&self.pipe))
            {
                let info = client.fetch_info().unwrap();
                assert_eq!(info.server_pid, self.process.as_ref().unwrap().id());
                return client;
            }
            assert!(
                self.process.as_mut().unwrap().try_wait().unwrap().is_none()
                    && start.elapsed() < Duration::from_secs(8)
            );
            std::thread::sleep(Duration::from_millis(80));
        }
    }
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
    let handle = view
        .update_in(cx, |v, _, _| {
            assert!(v.local_server.is_none() && v.remote_hosts.is_empty());
            v.settings_window.unwrap()
        })
        .unwrap();
    let target = handle
        .update(cx, |_, w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    macro_rules! until {
        ($name:expr,$condition:expr) => {{
            let start = std::time::Instant::now();
            while !view.update_in(cx, $condition).unwrap() {
                if start.elapsed() >= Duration::from_secs(12) {
                    let hwnd = target.hwnd;
                    cx.background_executor()
                        .spawn(async move { capture(hwnd, "timeout") })
                        .await;
                }
                assert!(
                    start.elapsed() < Duration::from_secs(12),
                    "Timed out: {}",
                    $name
                );
                wait!(75);
            }
        }};
    }
    macro_rules! shot {
        ($name:expr) => {{
            wait!(340);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! key {
        ($key:expr) => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
                })
                .unwrap();
        }};
    }
    let (mut registry_server, registry, info, mut remote) = cx
        .background_executor()
        .spawn(async move {
            let mut registry_server = Sandbox::new();
            let registry = registry_server.start();
            let info = registry.fetch_info().unwrap();
            assert!(info.remote_registry);
            let remote = Sandbox::new();
            (registry_server, registry, info, remote)
        })
        .await;
    // The embedded page must respect the same registry capability as
    // standalone settings, including when a local host list already exists.
    view.update_in(cx, |v, _, cx| {
        assert!(!v.search.server_only);
        v.local_server_info = Some(Default::default());
        cx.notify();
    }).unwrap();
    wait!(180);
    target.click(630., 98.);
    wait!(120);
    view.update_in(cx, |v, _, cx| {
        assert!(!v.services.has_sheet());
        v.local_server = Some(registry.clone());
        v.local_server_info = Some(info);
        v.init_registry();
        cx.notify();
    })
    .unwrap();
    // The unsupported frame has no Add listener. Wait for Settings (a separate
    // native window) to render the registry capability before sending a click.
    let (ready, rendered) = tokio::sync::oneshot::channel();
    handle.update(cx, |_, w, _| {
        w.on_next_frame(move |w, _| {
            w.on_next_frame(move |_, _| { let _ = ready.send(()); });
            w.refresh();
        });
        w.refresh();
    }).unwrap();
    rendered.await.unwrap();
    // Hold the HTTP upgrade open until Escape. A late probe failure must not
    // affect the next form, even for an endpoint that accepts TCP promptly.
    let stalled = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    stalled.set_nonblocking(true).unwrap();
    target.click(630., 98.);
    until!("enabled Add Remote Host", |v, _, _| v.services.has_sheet());
    wait!(320);
    view.update_in(cx, |v, _, cx| {
        v.fixture_submit_host(
            &format!("http://{}", stalled.local_addr().unwrap()),
            "fixture-only",
            "Waiting",
        );
        cx.notify()
    })
    .unwrap();
    key!("enter");
    shot!("settings-host-connecting");
    let socket = stalled.accept().expect("connection probe started");
    key!("escape");
    wait!(240);
    drop(socket);
    drop(stalled);
    let address = format!("http://{}", remote.endpoint);
    target.click(630., 98.);
    wait!(320);
    view.update_in(cx, |v, _, cx| {
        v.fixture_submit_host(&address, &remote.token, "Studio");
        cx.notify();
    })
    .unwrap();
    key!("enter");
    until!("failed add", |v, _, _| v.fixture_host_error_is("Connection refused. Check the port and LAN access."));
    shot!("settings-host-connect-error");

    // Reuse the same sheet. A listening socket with no handshake must time out,
    // then an HTTP response must replace that error without saving the draft.
    let stalled = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let probe = format!("http://{}", stalled.local_addr().unwrap());
    view.update_in(cx, |v, _, cx| {
        v.fixture_submit_host(&probe, "fixture-only", "Studio");
        cx.notify()
    }).unwrap();
    key!("enter");
    until!("handshake timeout", |v, _, _| v.fixture_host_error_is("The server did not respond in time."));
    shot!("settings-host-timeout");
    drop(stalled);

    let responder = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let probe = format!("http://{}", responder.local_addr().unwrap());
    let local_reply = cx.background_executor().spawn(async move {
        use std::io::{Read, Write};
        let (mut stream, _) = responder.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let mut request = [0;4096];
        assert!(stream.read(&mut request).unwrap() > 0);
        stream.write_all(b"HTTP/1.1 401 Unauthorized\nContent-Length: 0\nConnection: close\n\n").unwrap();
    });
    view.update_in(cx, |v, _, cx| {
        v.fixture_submit_host(&probe, "fixture-only", "Studio");
        cx.notify()
    }).unwrap();
    key!("enter");
    until!("authentication status", |v, _, _| v.fixture_host_error_is("Access token missing or rejected (401)."));
    local_reply.await;
    shot!("settings-host-auth");
    let language = view.update_in(cx, |v, _, cx| {
        let language = v.prefs.language;
        v.prefs.language = crate::language::Language::SimplifiedChinese;
        cx.notify();
        language
    }).unwrap();
    shot!("settings-host-auth-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = language;
        v.fixture_submit_host(&address, &remote.token, "Studio");
        cx.notify()
    }).unwrap();
    eprintln!("Remote errors passed: refused, timeout, HTTP 401, localized draft");
    assert!(registry
        .call_rpc("remote_hosts.list", serde_json::json!({}))
        .unwrap()["hosts"]
        .as_array()
        .unwrap()
        .is_empty());
    view.update_in(cx, |v, _, _| assert!(v.remote_hosts.is_empty()))
        .unwrap();
    drop(remote.start());
    key!("enter");
    until!("saved and selected", |v, _, _| v.remote_hosts.len() == 1
        && v.active_session().is_some_and(
            |s| s.remote_host_id == Some(v.remote_hosts[0].record.id)
        ));
    until!("newly connected terminal is frontmost", |v, w, _| {
        w.is_window_active() && v.focus_handle.is_focused(w)
    });
    view.update_in(cx, |v, _, _| {
        let host = &v.remote_hosts[0];
        assert!(matches!(&host.status, RemoteHostStatus::Connected(info) if info.session_count == 1));
        assert_eq!(v.sessions.iter().filter(|s| s.remote_host_id == Some(host.record.id)).count(), 1);
    }).unwrap();
    // Opening a host brings its terminal forward but keeps the same settings
    // window and route available for subsequent operations.
    handle.update(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(220);
    shot!("settings-host-online");
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
    macro_rules! menu {
        () => {{
            target.send(WM_RBUTTONDOWN, 367., 220., true);
            target.send(WM_RBUTTONUP, 367., 220., false);
            wait!(180);
        }};
    }
    menu!();
    key!("end");
    until!("last command", |v, _, _| v.fixture_host_menu() == Some(Some(3)));
    shot!("settings-host-menu-end");
    key!("home");
    until!("first command", |v, _, _| v.fixture_host_menu() == Some(Some(0)));
    shot!("settings-host-menu");
    key!("enter");
    wait!(300);
    let (id, connection, session) = view
        .update_in(cx, |v, _, cx| {
            let h = &v.remote_hosts[0];
            assert!(h.status.is_connected());
            let result = (h.record.id, h.client.clone().unwrap(), v.active_session);
            v.fixture_submit_host(&address, &remote.token, "Build host");
            cx.notify();
            result
        })
        .unwrap();
    key!("enter");
    until!("rename", |v, _, _| v.remote_hosts[0].record.label
        == "Build host");
    shot!("settings-host-renamed");
    let unused = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        assert!(Arc::ptr_eq(
            &connection,
            v.remote_hosts[0].client.as_ref().unwrap()
        ));
        assert_eq!(session, v.active_session);
        assert_eq!(
            v.active_session().unwrap().remote_host_name.as_deref(),
            Some("Build host")
        );
        v.edit_host(Some(id), String::new(), String::new(), cx);
        v.fixture_submit_host(&format!("http://{unused}"), "fixture-only", "Unreachable");
        cx.notify()
    })
    .unwrap();
    key!("enter");
    until!("failed edit", |v, _, _| v.fixture_host_error_is("Connection refused. Check the port and LAN access."));
    shot!("settings-host-edit-error");
    key!("escape");
    view.update_in(cx, |v, _, _| {
        assert!(Arc::ptr_eq(
            &connection,
            v.remote_hosts[0].client.as_ref().unwrap()
        ));
        assert_eq!(v.remote_hosts[0].record.address, address);
        assert_eq!(v.active_session, session)
    })
    .unwrap();
    wait!(320);
    // Keep the secondary button down while passing over a command. The first
    // gesture leaves the menu. The second releases over New Session.
    for cancel in [true, false] {
        target.send(WM_RBUTTONDOWN, 367., 220., false);
        until!("secondary press", |v, _, _| v.fixture_host_menu().is_some());
        wait!(175);
        let held_move = |x, y| unsafe {
            assert_ne!(PostMessageW(target.hwnd as _, WM_MOUSEMOVE, 2 | tile_roundtrip::TEST_MOVE, target.position(x, y)), 0);
        };
        held_move(420., 272.);
        until!("drag to New Session", |v, _, _| v.fixture_host_menu() == Some(Some(1)));
        if cancel {
            held_move(326., 287.);
            until!("left all commands", |v, _, _| v.fixture_host_menu() == Some(None));
            target.send(WM_RBUTTONUP, 326., 287., false);
            until!("cancel tracking", |v, _, _| v.fixture_host_menu().is_none());
            shot!("settings-host-menu-cancel");
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.active_session, session);
                assert!(v.session_launches.idle());
            }).unwrap();
        } else {
            shot!("settings-host-menu-held");
            target.send(WM_RBUTTONUP, 420., 272., false);
        }
    }
    until!("new session from menu", |v, _, _| matches!(
        &v.remote_hosts[0].status,
        RemoteHostStatus::Connected(info) if info.session_count == 2
    ) && v.active_session
        != session);
    eprintln!("Remote menu passed: End, Home, drag outside, release to create exactly one session");
    until!("new session owns input", |v, w, _| {
        w.is_window_active() && v.focus_handle.is_focused(w)
    });
    handle.update(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(220);
    // Hold only the reply. Alt-Tab back into the very same terminal must
    // supersede the Settings selection even though the pane ID never changed.
    let writing = view.update_in(cx, |v, w, _| {
        let source = v.settings_source().unwrap();
        v.session_launches.hold = true;
        v.request_remote_session(id, Some(source));
        assert!(!v.session_launches.idle());
        w.activate_window();
        (v.active_session, v.focused_pane().unwrap().id, source)
    }).unwrap();
    until!("settings selection retired", |v, w, _| {
        w.is_window_active() && !writing.2.unchanged(v)
    });
    view.update_in(cx, |v, _, _| v.session_launches.hold = false).unwrap();
    until!("late session created in background", |v, _, _| v.session_launches.idle());
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.active_session, writing.0);
        assert_eq!(v.focused_pane().unwrap().id, writing.1);
    }).unwrap();
    handle.update(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(220);
    let list = registry
        .call_rpc("remote_hosts.list", serde_json::json!({}))
        .unwrap();
    assert_eq!(list["hosts"][0]["name"], "Build host");
    assert_eq!(list["hosts"][0]["address"], address);
    // Leave only this host's sessions in the window. The retry below must
    // neither replace the local fallback nor create another one.
    let original = view.update_in(cx, |v, _, _| {
        let (remote, original): (Vec<_>, Vec<_>) = std::mem::take(&mut v.sessions)
            .into_iter().partition(|s| s.remote_host_id == Some(id));
        assert_eq!(remote.len(), 3);
        v.sessions = remote;
        original
    }).unwrap();
    let before = registry.fetch_info().unwrap().session_count;
    remote.stop();
    until!("unexpected close", |v, _, _| matches!(
        v.remote_hosts[0].status,
        RemoteHostStatus::Reconnecting(1)
    ));
    shot!("settings-host-retry");
    let remote_count = remote.start().fetch_info().unwrap().session_count;
    until!("automatic retry", |v, _, _| v.remote_hosts[0]
        .status
        .is_connected());
    shot!("settings-host-recovered");
    assert!(handle.update(cx, |_, w, _| w.is_window_active()).unwrap(),
        "automatic reconnect raised the workspace");
    until!("local pipe fallback", |v, _, _| v.active_session().is_some_and(|s|
        s.remote_host_id.is_none() && s.server_session_id.is_some()
            && s.client.as_ref().is_some_and(|c| Arc::ptr_eq(c, &registry))
    ));
    assert_eq!(registry.fetch_info().unwrap().session_count, before + 1);
    let fallback = view.update_in(cx, |v, _, _| {
        assert!(v.session_launches.idle());
        let host = &v.remote_hosts[0];
        assert!(matches!(&host.status, RemoteHostStatus::Connected(info) if info.session_count == remote_count));
        assert_eq!(v.sessions.iter().filter(|s| s.remote_host_id == Some(id)).count(), remote_count);
        v.active_session
    }).unwrap();
    view.update_in(cx, |v, _, cx| {
        assert!(!Arc::ptr_eq(
            &connection,
            v.remote_hosts[0].client.as_ref().unwrap()
        ));
        cx.notify()
    })
    .unwrap();
    menu!();
    key!("down");
    key!("down");
    key!("down");
    key!("enter");
    wait!(2700);
    shot!("settings-host-disconnected");
    menu!();
    key!("up");
    shot!("settings-host-menu-offline");
    key!("escape");
    wait!(160);
    view.update_in(cx, |v, _, _| {
        assert!(
            v.remote_hosts[0].client.is_none()
                && matches!(v.remote_hosts[0].status, RemoteHostStatus::Disconnected(_))
        );
        assert_eq!(v.remote_hosts[0].record.id, id);
        assert_eq!(v.active_session, fallback);
        assert_eq!(v.sessions.len(), 1);
    })
    .unwrap();
    menu!();
    target.click(422., 303.);
    until!("remove", |v, _, _| v.remote_hosts.is_empty());

    // A legacy Terminal record is imported once by this disposable registry.
    // Simulate another client editing it after the user chose Disconnect.
    let legacy = remote.sidebar_record();
    view.update_in(cx, |v, _, _| {
        assert!(v.prefs.remote_hosts.is_empty());
        v.prefs.remote_hosts.push(legacy.clone());
        v.init_registry();
        assert!(v.prefs.remote_hosts.is_empty());
        assert_eq!(v.remote_hosts.len(), 1);
        assert_eq!(v.remote_hosts[0].record.id, legacy.id);
        v.disconnect_remote_host(legacy.id);
    }).unwrap();
    let address = format!("http://{unused}");
    registry.call_rpc("remote_hosts.update", serde_json::json!({
        "id": legacy.id, "address": address, "name": "Edited elsewhere"
    })).unwrap();
    let list = registry.call_rpc("remote_hosts.list", serde_json::json!({})).unwrap();
    let snapshot = crate::remote::RegistrySnapshot::decode(list).unwrap();
    view.update_in(cx, |v, _, cx| {
        v.accept_registry(snapshot, false);
        let host = &v.remote_hosts[0];
        assert_eq!(host.record.address, address);
        assert_eq!(host.record.label, "Edited elsewhere");
        assert!(host.client.is_none());
        assert!(matches!(&host.status, RemoteHostStatus::Disconnected(s) if s == "Disconnected"));
        assert_eq!(v.active_session, fallback);
        for mut session in std::mem::replace(&mut v.sessions, original) {
            session.detach_all();
        }
        if let Some(first) = v.sessions.first() {
            v.active_session = first.id;
        }
        v.local_server = None;
        v.local_server_info = None;
        v.registry = Default::default();
        v.fixture_hosts("settings-remoteHosts", cx);
        cx.notify()
    })
    .unwrap();
    registry_server.stop();
    remote.stop();
    wait!(300);
    eprintln!("Host probe, registry, rename without reconnect, failed edit, retry, manual disconnect and removal passed");
}

pub(super) async fn controls(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let handle = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    let target = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let key = |cx: &mut gpui::AsyncWindowContext, key: &str| {
        gpui::AnyWindowHandle::from(handle)
            .update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)
            })
            .unwrap();
    };
    let state = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.relay_input_state()).unwrap()
    };
    let prepare = |cx: &mut gpui::AsyncWindowContext, name: &str| {
        view.update_in(cx, |v, _, cx| {
            v.fixture_relay_controls(name);
            cx.notify()
        })
        .unwrap();
    };
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(235);
            cx.background_executor()
                .spawn(async move { capture(target.hwnd, concat!("settings-remoteHosts-", $name)) })
                .await;
        }};
    }
    for (visible, name) in [(true, "revealed"), (false, "masked")] {
        target.click(700., 429.);
        wait!(175);
        assert_eq!(state(cx).1, visible, "{name}");
        if visible {
            shot!("revealed")
        } else {
            shot!("masked")
        }
    }
    // A settings read replaces the token between pressing and releasing the eye.
    view.update_in(cx, |v, _, cx| {
        v.fixture_relay_rotation(false);
        cx.notify();
    }).unwrap();
    wait!(100);
    target.send(WM_LBUTTONDOWN, 700., 429., true);
    wait!(90);
    view.update_in(cx, |v, _, cx| {
        v.fixture_relay_rotation(true);
        cx.notify();
    }).unwrap();
    wait!(145);
    target.send(WM_LBUTTONUP, 700., 429., false);
    shot!("rotated");
    assert!(!state(cx).1, "a stale press revealed the replacement token");
    target.send(WM_MOUSEMOVE, 730., 290., false);
    prepare(cx, "partial");
    wait!(200);
    for (stroke, field) in [("tab", 0), ("tab", 1), ("tab", 0), ("shift-tab", 1)] {
        key(cx, stroke);
        wait!(95);
        assert_eq!(state(cx).0, Some(field));
    }
    shot!("partial");
    // Keep both focus changes and stale callbacks inside a single frame.
    handle.update(cx, |sheet, w, cx| {
        let before = sheet.selected_text_range(false, w, cx).unwrap().range;
        for next in [0, 1] {
            sheet.replace_and_mark_text_in_range(None, "ni", Some(2..2), w, cx);
            assert!(sheet.marked_text_range(w, cx).is_some());
            sheet.owner.update(cx, |v, cx| {
                v.fixture_advance_relay_field();
                assert_eq!(v.relay_input_state().0, Some(next));
                cx.notify();
            }).unwrap();
            if next == 0 {
                sheet.replace_text_in_range(None, "你", w, cx);
            } else {
                sheet.replace_and_mark_text_in_range(None, "nin", Some(3..3), w, cx);
            }
            assert!(sheet.marked_text_range(w, cx).is_none());
            assert!(crate::terminal::ime::owner(w).is_none());
        }
        assert_eq!(sheet.selected_text_range(false, w, cx).unwrap().range, before);
        assert!(sheet.text_for_range(before, &mut None, w, cx).is_none());
    }).unwrap();
    assert_eq!(state(cx), (Some(1), false, false));
    shot!("partial-restored");
    prepare(cx, "locked");
    wait!(185);
    key(cx, "tab");
    key(cx, "shift-tab");
    target.click(700., 429.);
    wait!(180);
    assert_eq!(state(cx), (None, false, false));
    target.send(WM_MOUSEMOVE, 730., 290., false);
    prepare(cx, "cleartext");
    shot!("cleartext");
    let set_motion = |cx: &mut gpui::AsyncWindowContext, motion| {
        view.update_in(cx, |v, _, cx| {
            let old = std::mem::replace(&mut v.prefs.motion, motion);
            cx.notify();
            old
        })
        .unwrap()
    };
    let original = set_motion(cx, crate::config::Motion::Natural);
    prepare(cx, "busy");
    shot!("applying");
    let spinner = || {
        let img = window_pixels(target.hwnd);
        let px = |n: f32| (n * target.scale).round() as u32;
        image::imageops::crop_imm(&img, px(575.), px(504.), px(18.), px(18.)).to_image()
    };
    let before = spinner();
    wait!(170);
    let changed = before != spinner();
    assert_eq!(
        changed,
        !crate::config::reduce_motion(),
        "busy indicator motion"
    );
    set_motion(cx, crate::config::Motion::Off);
    wait!(170);
    let still = spinner();
    wait!(170);
    assert_eq!(
        still,
        spinner(),
        "busy indicator must stop when motion is off"
    );
    set_motion(cx, original);
    eprintln!("Relay Apply spinner animated={changed}, stable with Motion Off");
    key(cx, "tab");
    target.click(683., 514.);
    wait!(200);
    assert_eq!(state(cx), (Some(0), false, true), "disabled Apply keeps input focus");
    key(cx, "shift-tab");
    wait!(120);
    assert_eq!(state(cx).0, Some(2));
    handle.update(cx, |sheet, w, cx| {
        sheet.replace_text_in_range(None, "新的名称", w, cx);
    }).unwrap();
    shot!("apply-edit");
    view.update_in(cx, |v, _, cx| {
        v.fixture_relay_reply();
        cx.notify();
    }).unwrap();
    assert_eq!(state(cx), (Some(2), false, true));
    shot!("apply-reply");
    prepare(cx, "failed");
    shot!("unauthorized");
    prepare(cx, "reconnecting");
    shot!("reconnecting");
    view.update_in(cx, |v, _, cx| {
        v.fixture_hosts("settings-remoteHosts-token", cx);
        cx.notify();
    })
    .unwrap();
    wait!(250);
    eprintln!("Relay token reveal and mask, locked Tab order, warning, busy and status transitions passed");
}

pub(super) async fn qr_menu(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
    let target = settings.update(cx, |_, w, _| {
        w.activate_window();
        LightTarget::new(w)
    }).unwrap();
    macro_rules! check {
        ($expected:expr) => {{
            cx.background_executor().timer(Duration::from_millis(150)).await;
            view.update_in(cx, |v, _, _| v.fixture_qr_menu($expected)).unwrap();
        }};
    }
    macro_rules! key {
        ($stroke:expr) => {
            gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse($stroke).unwrap(), cx)
            }).unwrap()
        };
    }
    check!(None);
    target.send(WM_MOUSEMOVE, 235., 373., false);
    target.send(WM_LBUTTONDOWN, 235., 373., true);
    check!(Some(None));
    target.send(WM_MOUSEMOVE, 222., 337., true);
    check!(Some(Some(1)));
    let hwnd = target.hwnd;
    cx.background_executor().spawn(async move {
        capture(hwnd, "settings-remoteHosts-qr-held")
    }).await;
    // Cancel outside both commands. Do not trigger a native file dialog
    // or access the user's clipboard in the interaction fixture.
    target.send(WM_MOUSEMOVE, 372., 350., true);
    check!(Some(None));
    target.send(WM_LBUTTONUP, 372., 350., false);
    check!(None);
    target.click(235., 373.);
    check!(Some(None));
    target.click(460., 330.);
    check!(None);
    target.click(235., 373.);
    check!(Some(None));
    key!("end");
    check!(Some(Some(1)));
    key!("home");
    check!(Some(Some(0)));
    key!("escape");
    check!(None);
    target.click(235., 373.);
    check!(Some(None));
    key!("down");
    key!("down");
    key!("up");
    check!(Some(Some(0)));
}

pub(super) async fn relay(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    deploy: bool,
) {
    let handle = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    let target = handle
        .update(cx, |_, win, _| {
            win.activate_window();
            LightTarget::new(win)
        })
        .unwrap();
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($name:expr) => {{
            wait!(330);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! dismiss {
        () => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)
                })
                .unwrap();
            wait!(300);
        }};
    }
    if deploy {
        let (open, height) = view
            .update_in(cx, |v, _, _| v.fixture_deploy_progress())
            .unwrap();
        assert_eq!(open, 1.);
        assert!(height > 60., "missing expanded disclosure layout: {height}");
        for end in [0., 1.] {
            let mut samples = Vec::new();
            target.click(435., 302.);
            for _ in 0..45 {
                wait!(15);
                let (value, _) = view
                    .update_in(cx, |v, _, _| v.fixture_deploy_progress())
                    .unwrap();
                if samples.last() != Some(&value) {
                    samples.push(value);
                }
                if value == end {
                    break;
                }
            }
            assert_eq!(samples.last(), Some(&end), "disclosure {samples:?}");
            assert!(samples.windows(2).all(|pair| if end == 0. {
                pair[0] > pair[1]
            } else {
                pair[0] < pair[1]
            }));
            eprintln!("Deployment disclosure {samples:?}, measured height {height}");
            if end == 0. {
                shot!("settings-remoteHosts-deploy-closed");
            }
        }
        return;
    }
    // A directory refresh reuses the tunnel and the button position.
    // Releasing the old press cannot open the replacement machine's sheet.
    target.send(WM_MOUSEMOVE, 665., 284., false);
    target.send(WM_LBUTTONDOWN, 665., 284., true);
    wait!(90);
    view.update_in(cx, |v, _, cx| {
        v.fixture_replace_machine(true);
        cx.notify();
    }).unwrap();
    wait!(160);
    target.send(WM_LBUTTONUP, 665., 284., false);
    target.send(WM_MOUSEMOVE, 730., 290., false);
    shot!("settings-remoteHosts-directory-replaced");
    view.update_in(cx, |v, _, cx| {
        v.fixture_replace_machine(false);
        cx.notify();
    }).unwrap();
    wait!(160);
    target.click(665., 284.);
    shot!("settings-remoteHosts-route-relay");
    view.update_in(cx, |v, _, _| v.fixture_route(0, true))
        .unwrap();
    let route_position = |cx: &mut gpui::AsyncWindowContext, held| {
        view.update_in(cx, |v, _, _| v.fixture_route_position(held)).unwrap()
    };
    target.left_down(475., 197.);
    shot!("settings-remoteHosts-route-held");
    assert_eq!(route_position(cx, Some(true)), 0.);
    target.send(WM_MOUSEMOVE, 250., 197., true);
    wait!(90);
    assert_eq!(route_position(cx, Some(false)), 0.);
    target.left_up(250., 197.);
    wait!(90);
    assert_eq!(route_position(cx, None), 0.);
    target.click(475., 197.);
    let mut last = 0.;
    for _ in 0..30 {
        wait!(15);
        let x = route_position(cx, None);
        assert!((last..=1.).contains(&x), "route indicator moved from {last} to {x}");
        last = x;
        if x == 1. {
            break;
        }
    }
    assert_eq!(last, 1.);
    shot!("settings-remoteHosts-route-direct");
    view.update_in(cx, |v, _, _| v.fixture_route(1, true))
        .unwrap();
    macro_rules! keys {
        ($sequence:expr) => {
            for stroke in $sequence.split_whitespace() {
                gpui::AnyWindowHandle::from(handle)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse(stroke).unwrap(), cx)
                    })
                    .unwrap();
            }
        };
    }
    target.click(193., 403.);
    wait!(150);
    handle
        .update(cx, |v, w, cx| {
            let sel = v.selected_text_range(false, w, cx).unwrap().range;
            assert!(
                sel.is_empty() && (1..5).contains(&sel.start),
                "mouse caret {sel:?}"
            );
        })
        .unwrap();
    keys!("end shift-left shift-left");
    shot!("settings-remoteHosts-route-range");
    handle
        .update(cx, |v, w, cx| {
            assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 3..5);
            v.replace_text_in_range(None, "Lt", w, cx);
            assert_eq!(
                v.text_for_range(0..5, &mut None, w, cx).as_deref(),
                Some("BuiLt")
            );
        })
        .unwrap();
    keys!("ctrl-z ctrl-a");
    handle
        .update(cx, |v, w, cx| {
            assert_eq!(
                v.text_for_range(0..5, &mut None, w, cx).as_deref(),
                Some("Build")
            );
            v.replace_and_mark_text_in_range(None, "构建机", Some(3..3), w, cx);
            assert_eq!(v.marked_text_range(w, cx), Some(0..3));
        })
        .unwrap();
    shot!("settings-remoteHosts-route-ime");
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "构建机", w, cx)
        })
        .unwrap();
    keys!("tab ctrl-a");
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(
                None,
                "http://192.0.2.81:17777/mobile?token=fixture-only",
                w,
                cx,
            );
            assert_eq!(
                v.text_for_range(0..128, &mut None, w, cx).as_deref(),
                Some("http://192.0.2.81:17777")
            );
        })
        .unwrap();
    keys!("tab");
    handle
        .update(cx, |v, w, cx| {
            assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..12);
            assert!(v.text_for_range(0..12, &mut None, w, cx).is_none());
        })
        .unwrap();
    shot!("settings-remoteHosts-route-token");
    let eye = |cx: &mut gpui::AsyncWindowContext, held, visible| {
        view.update_in(cx, |v, _, _| v.fixture_host_eye(held, visible)).unwrap();
    };
    target.left_down(559., 329.);
    wait!(90);
    eye(cx, Some(true), false);
    // Replacing a selection while the mouse is held retires that press.
    handle.update(cx, |sheet, w, cx| {
        sheet.replace_text_in_range(None, "fixture-next", w, cx);
    }).unwrap();
    keys!("ctrl-a");
    wait!(120);
    target.left_up(559., 329.);
    shot!("settings-remoteHosts-route-replaced");
    eye(cx, None, false);
    target.left_down(559., 329.);
    target.send(WM_MOUSEMOVE, 520., 329., true);
    wait!(100);
    eye(cx, Some(false), false);
    target.send(WM_MOUSEMOVE, 559., 329., true);
    wait!(90);
    eye(cx, Some(true), false);
    target.left_up(559., 329.);
    shot!("settings-remoteHosts-route-revealed");
    eye(cx, None, true);
    handle.update(cx, |sheet, w, cx| {
        assert!(sheet.text_for_range(0..12, &mut None, w, cx).is_none());
    }).unwrap();
    target.click(245., 207.);
    wait!(160);
    view.update_in(cx, |v, _, _| v.fixture_route(0, true))
        .unwrap();
    dismiss!();
    target.click(665., 340.);
    shot!("settings-remoteHosts-route-optional");
    view.update_in(cx, |v, _, _| v.fixture_route(0, false))
        .unwrap();
    dismiss!();
    eprintln!("Relay and direct routes, required and optional token states verified");
}

// Drive a private ConPTY with no server. Wait for a full burst to be consumed
// while iconic, then check the first native key after Windows restores focus.
pub(super) async fn local_terminal(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{MapVirtualKeyW, SetActiveWindow, MAPVK_VK_TO_VSC},
        WindowsAndMessaging::{IsIconic, ShowWindowAsync, SW_RESTORE, WM_KEYDOWN, WM_KEYUP},
    };
    let program = r#"
$ErrorActionPreference='Stop'
$e=[char]27
[Console]::Write("$e[?1049h$e[2J$e[HLocal terminal$e[3;1HWaiting for input")
$first=[Console]::ReadKey($true).KeyChar
Start-Sleep -Milliseconds 750
[Console]::Write("$e[3;1H$e[2KBackground update")
$count=1
while ($count -lt 8192) {
    if ([Console]::ReadKey($true).KeyChar -ne 'x') { throw 'Unexpected input' }
    $count++
}
$last=[Console]::ReadKey($true).KeyChar
[Console]::Write("$e[4;1HPaste $first $count $([int]$last)")
$key=[Console]::ReadKey($true)
[Console]::Write("$e[5;1HRestored $($key.Key)")
$null=[Console]::ReadKey($true)
"#;
    let pane = TerminalPane::spawn_command(None, 90, 27, Some(vec![
        "powershell.exe".into(), "-NoLogo".into(), "-NoProfile".into(),
        "-Command".into(), program.into(),
    ])).unwrap();
    let session = SessionModel::local_with_pane("Local TUI".into(), pane.clone()).unwrap();
    let (old, hwnd) = view.update_in(cx, |v, w, cx| {
        let old = v.active_session;
        v.active_session = session.id;
        v.sessions.push(session);
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
        (old, own_handle(w))
    }).unwrap();
    let text = || pane.snapshot_lines(FugueTheme::default_light(), Default::default())
        .0.into_iter().flat_map(|r| r.cells.into_iter().map(|c| c.ch)).collect::<String>();
    macro_rules! until {
        ($expr:expr) => {{
            let start = std::time::Instant::now();
            while !($expr) {
                assert!(start.elapsed() < Duration::from_secs(10),
                    "Local TUI timeout at {}. Screen {:?}", stringify!($expr),
                    text().chars().take(640).collect::<String>());
                cx.background_executor().timer(Duration::from_millis(50)).await;
            }
        }};
    }
    until!(text().contains("Waiting for input") &&
        view.update_in(cx, |v, _, _| v.terminal_focus.owns(&pane)).unwrap());
    assert!(pane.paste(&("x".repeat(8192) + "界"), false));
    cx.update(|w, _| w.minimize_window()).unwrap();
    until!(unsafe { IsIconic(hwnd as _) } != 0);
    until!(text().contains("Paste x 8192 30028"));
    assert!(text().contains("Background update"));
    assert_ne!(unsafe { IsIconic(hwnd as _) }, 0);
    unsafe { ShowWindowAsync(hwnd as _, SW_RESTORE); }
    until!(unsafe { IsIconic(hwnd as _) } == 0);
    unsafe { SetActiveWindow(hwnd as _); }
    until!(view.update_in(cx, |v, w, _| w.is_window_active() && v.terminal_focus.owns(&pane)).unwrap());
    unsafe {
        let key = u32::from(b'Z');
        let scan = MapVirtualKeyW(key, MAPVK_VK_TO_VSC) as isize;
        let down = 1 | (scan << 16);
        assert_ne!(PostMessageW(hwnd as _, WM_KEYDOWN, key as _, down), 0);
        assert_ne!(PostMessageW(hwnd as _, WM_KEYUP, key as _, down | (3 << 30)), 0);
    }
    until!(text().contains("Restored Z"));
    cx.background_executor().timer(Duration::from_millis(300)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "pty-local-restored") }).await;
    view.update_in(cx, |v, _, cx| {
        v.active_session = old;
        v.sessions.retain(|s| !s.panes.contains_key(&pane.id));
        cx.notify();
    }).unwrap();
    pane.detach();
    assert!(!pane.accepts_input());
    eprintln!("TUI passed local ConPTY burst, Unicode, minimized output and first restored key");
}

// The debug server's recording messenger owns this entire round trip.
// The fixture only reads a local console. No agent or bot account is used.
pub(super) async fn pane_topics(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use serde_json::json;
    let mut server = Sandbox::new();
    let root = server.dir.path().to_path_buf();
    std::fs::write(root.join("isolated-topics"), []).unwrap();
    let exe = root.join("codex.exe");
    std::fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();
    let client = server.start_isolated(true);
    let created = client.call_rpc("session.create", json!({
        "label":"Pane topics", "cwd":root, "cols":96,"rows":28,
        "command":[exe,"--fugue-test-history",uuid::Uuid::new_v4().to_string()]
    })).unwrap();
    let id = created["windows"][0]["blocks"][0]["block_id"].as_str().unwrap();
    let other = client.call_rpc("block.split", json!({
        "block_id":id, "direction":"right", "focus":true,
        "split_id":uuid::Uuid::new_v4().to_string().to_uppercase(),
        "cwd": root,
        "command":["powershell.exe","-NoLogo","-NoProfile","-Command",
            "while ($null -ne ($line = [Console]::ReadLine())) { if ($line.Contains('fixture-')) { [Console]::WriteLine('Feedback received') } }"]
    })).unwrap();
    let last = client.call_rpc("block.split", json!({
        "block_id":other["block_id"], "direction":"down", "focus":false,
        "split_id":Uuid::new_v4().to_string().to_uppercase(), "cwd":root,
        "command":["powershell.exe","-NoLogo","-NoProfile","-Command",
            "while ($null -ne ($line = [Console]::ReadLine())) { if ($line.Contains('fixture-')) { [Console]::WriteLine('Sibling received') } }"]
    })).unwrap();
    let last_block = last["block_id"].as_str().unwrap();
    let info = |block: &str| client.call_rpc("feishu.pane.info", json!({"block_id":block})).unwrap();
    assert_eq!(info(id), json!({"enabled":false}));
    assert_eq!(client.call_rpc("feishu.debug_fake", json!({"auto_bind_agent_panes":false})).unwrap()["ok"], true);
    macro_rules! until {
        ($label:expr, $condition:expr) => {{
            let start = std::time::Instant::now();
            while !($condition) {
                assert!(start.elapsed() < Duration::from_secs(8), "pane topics timeout at {}: {}", $label, info(id));
                cx.background_executor().timer(Duration::from_millis(80)).await;
            }
        }};
    }
    until!("agent", info(id)["agent"] == true);
    let snap: fugue_protocol::SessionSnapshot = serde_json::from_value(client.call_rpc(
        "session.view", json!({"session_id":created["session_id"]})).unwrap()).unwrap();
    let session = SessionModel::from_server_snapshot(&snap, client.clone()).unwrap();
    let left = session.panes.values().find(|p| p.block_id.as_deref() == Some(id)).unwrap().id;
    let right = session.focused_pane().unwrap().id;
    assert_eq!(session.panes[&right].block_id.as_deref(), other["block_id"].as_str());
    let third = session.panes.values().find(|p| p.block_id.as_deref() == Some(last_block)).unwrap().id;
    assert_eq!(session.active_tab().unwrap().pane_ids(), [left, right, third]);
    let (old, hwnd) = view.update_in(cx, |v, w, cx| {
        let old = v.active_session;
        v.active_session = session.id;
        v.sessions.push(session);
        v.prefs.language = Language::English;
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
        (old, own_handle(w))
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(550)).await;
    let key = |cx: &mut gpui::AsyncWindowContext, key: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
    };
    for (name, label, bound) in [
        ("pane-topic-bind", "Bind & Stream to Feishu", false),
        ("pane-topic-sync", "Sync Card to Feishu", true),
        ("pane-topic-unbind", "Unbind from Feishu", true),
    ] {
        view.update_in(cx, |v, w, cx| {
            assert_eq!(v.focused_pane().unwrap().id, right);
            v.status_toast = None;
            v.open_pane_menu(left, gpui::point(px(120.), px(70.)), w, cx);
        }).unwrap();
        let labels = |cx: &mut gpui::AsyncWindowContext| view.update_in(cx, |v, _, _| {
            let ActiveOverlay::PaneMenu(menu) = &v.overlay else { panic!("missing header menu") };
            menu.header_labels()
        }).unwrap();
        until!(name, labels(cx).iter().any(|s| s == label));
        let rows = labels(cx);
        let reset = rows.iter().position(|s| s == "Reset Terminal").unwrap();
        if bound {
            assert_eq!(&rows[2..reset], ["Sync Card to Feishu", "Unbind from Feishu"]);
        } else {
            assert_eq!(&rows[2..reset], ["Bind & Stream to Feishu"]);
        }
        key(cx, "home");
        for _ in 0..rows.iter().position(|s| s == label).unwrap() {
            key(cx, "down");
        }
        cx.background_executor().timer(Duration::from_millis(220)).await;
        cx.background_executor().spawn(async move { capture(hwnd, name) }).await;
        key(cx, "enter");
        if name == "pane-topic-unbind" {
            until!("unbind", info(id)["bound"] == false);
        } else {
            until!("sync", view.update_in(cx, |v, _, _| v.status_toast.is_some()).unwrap());
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.status_toast.as_ref().unwrap().0, "Synced active pane to Feishu streaming card.");
            }).unwrap();
            assert_eq!(info(id)["bound"], true);
        }
        assert_eq!(info(other["block_id"].as_str().unwrap())["bound"], false);
    }
    // Return directly from the unfocused left pane. The receiver only reads test input.
    let peer = other["block_id"].as_str().unwrap();
    client.note_relay(&snap.session_id, json!({
        "sourceBlockId":peer,"targetBlockId":id,"sourceAgentLabel":"Codex",
        "targetHarness":"codex","role":"continueTask","disposition":"siblingPane"
    }));
    view.update_in(cx, |v, w, cx| {
        v.status_toast = None;
        v.open_pane_menu(left, gpui::point(px(120.), px(70.)), w, cx);
    }).unwrap();
    until!("partner menu", view.update_in(cx, |v, _, _| {
        let ActiveOverlay::PaneMenu(menu) = &v.overlay else { panic!("missing partner menu") };
        let rows = menu.header_labels();
        assert!(rows[2].starts_with("Return Findings to "));
        rows.iter().any(|s| s == "Bind & Stream to Feishu")
    }).unwrap());
    for k in ["home", "down", "down"] {
        key(cx, k);
    }
    cx.background_executor().timer(Duration::from_millis(220)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "pane-topic-partner") }).await;
    view.update_in(cx, |v, w, cx| {
        verify_frame(w, v.theme().dark, "pane-topic-partner", false);
        v.pane_menu_key(&gpui::Keystroke::parse("enter").unwrap(), w, cx);
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.focused_pane().unwrap().id, right);
    }).unwrap();
    until!("feedback", client.capture_vt(peer).unwrap().contains("Feedback received"));
    until!("return receipt", {
        let records = client.call_rpc("relay.list", json!({"session_id":snap.session_id})).unwrap();
        let feedback = &records["relays"][0];
        feedback["sourceBlockId"] == id && feedback["targetBlockId"] == peer
            && feedback["role"] == "continueTask"
    });
    assert!(!client.capture_vt(id).unwrap().contains("fixture-"));
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.focused_pane().unwrap().id, right);
        v.open_pane_menu(right, gpui::point(px(740.), px(70.)), w, cx);
        let ActiveOverlay::PaneMenu(menu) = &v.overlay else { panic!("missing receiver menu") };
        assert!(menu.header_labels()[3].starts_with("Focus Relay Partner"));
        v.ime_preedit = Some(crate::terminal::ime::Preedit {
            owner: right, text: "拼".into(), selection: 1..1,
        });
        for key in ["home", "down", "down", "down", "enter"] {
            v.pane_menu_key(&gpui::Keystroke::parse(key).unwrap(), w, cx);
        }
        assert_eq!(v.focused_pane().unwrap().id, left);
        assert!(v.ime_preedit.is_none());

        // Focus order differs from layout order. The search token should only
        // change the split, tab and export destinations, even on immediate Return.
        let session = v.active_session_mut().unwrap();
        let tab = session.selected_tab;
        assert!(session.focus_in_tab(tab, third));
        assert!(session.focus_in_tab(tab, left));
        v.prefs.language = Language::SimplifiedChinese;
        v.open_relay(w);
        v.insert_committed_text("trae");
        cx.notify();
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(420)).await;
    view.update_in(cx, |v, _, _| {
        use crate::{agents::Agent, relay::Destination};
        use palette_results::Target;
        use relay_ui::Action;
        let ActiveOverlay::Relay(page) = &v.overlay else { panic!("missing relay palette") };
        assert_eq!(page.selected, 0);
        let rows = v.relay_rows(page);
        let send = |agent, dest| Target::Relay(left, Action::Send(agent, dest));
        assert_eq!(rows[0].target, send(Agent::Claude, Destination::Existing(third)));
        assert!(rows[0].title.starts_with("发送接力包至相邻窗格"));
        assert_eq!(rows[0].section, Some("Sibling Pane"));
        assert_eq!(rows[1].section, None);
        assert!(matches!(rows[1].target, Target::Relay(_, Action::Send(_, Destination::Existing(t))) if t == right));
        assert_eq!(rows[2].target, send(Agent::Traex, Destination::Split));
        assert_ne!(rows[2].detail, "↩");
        assert_eq!(rows[3].target, send(Agent::Traex, Destination::Tab));
        assert_eq!(rows.last().unwrap().target, send(Agent::Traex, Destination::Copy));
    }).unwrap();
    cx.background_executor().spawn(async move { capture(hwnd, "pane-relay-siblings") }).await;
    key(cx, "down");
    cx.background_executor().timer(Duration::from_millis(160)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "pane-relay-next") }).await;
    view.update_in(cx, |v, _, cx| {
        let ActiveOverlay::Relay(page) = &v.overlay else { panic!("missing relay selection") };
        assert_eq!(page.selected, 1);
        v.insert_committed_text(" 检查更改");
        let ActiveOverlay::Relay(page) = &v.overlay else { unreachable!() };
        assert_eq!(page.selected, 0);
        let rows = v.relay_rows(page);
        assert_eq!(rows[0].subtitle, "“检查更改”");
        assert_eq!(rows[2 + crate::agents::Agent::ALL.len()].section, Some("New Tab"));
        cx.notify();
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(160)).await;
    cx.background_executor().spawn(async move { capture(hwnd, "pane-relay-note") }).await;
    key(cx, "enter");
    until!("sibling input", client.capture_vt(last_block).unwrap().contains("Sibling received"));
    until!("sibling receipt", {
        let records = client.call_rpc("relay.list", json!({"session_id":snap.session_id})).unwrap();
        let handoff = &records["relays"][0];
        handoff["sourceBlockId"] == id && handoff["targetBlockId"] == last_block
            && handoff["targetHarness"] == "claude" && handoff["customInstruction"] == "检查更改"
    });
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, third);
        v.prefs.language = Language::English;
        v.active_session = old;
        v.sessions.retain(|s| !s.panes.contains_key(&left));
        cx.notify();
    }).unwrap();
    client.destroy_session(&snap.session_id);
}

// Zoom and focus are independent on the wire. Inspect both PTYs so an
// echoed character in a hidden sibling cannot pass as successful input.
pub(super) async fn zoom_focus(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use serde_json::json;
    let mut server = Sandbox::new();
    let client = server.start();
    let command = |color: &str| {
        let script = r#"
$e=[char]27
[Console]::WriteLine("$e[48;2;COLOR" + "m                 $e[0m Ready")
while ($true) {
    $k=[Console]::ReadKey($true)
    [Console]::WriteLine("Typed $($k.Key)")
}
"#.replace("COLOR", color);
        json!(["powershell.exe","-NoLogo","-NoProfile","-Command",script])
    };
    let created = client.call_rpc("session.create", json!({
        "label":"Zoom focus", "cwd":server.dir.path(), "cols":100,"rows":30,
        "command":command("19;173;106")
    })).unwrap();
    let left = created["windows"][0]["blocks"][0]["block_id"].as_str().unwrap();
    let split = client.call_rpc("block.split", json!({
        "block_id":left,"direction":"right","focus":true,
        "split_id":uuid::Uuid::new_v4().to_string().to_uppercase(),
        "command":command("216;49;143")
    })).unwrap();
    let right = split["block_id"].as_str().unwrap();
    client.call_rpc("block.zoom", json!({"block_id":left,"zoom":true})).unwrap();
    let state = client.fetch_state().unwrap();
    let snap = state.sessions.iter().find(|s| s.session_id == created["session_id"].as_str().unwrap()).unwrap();
    assert_eq!(snap.windows[0].focused_block_id, right);
    assert_eq!(snap.windows[0].zoomed_block_id.as_deref(), Some(left));
    macro_rules! wait_text {
        ($id:expr, $text:expr) => {{
            let start = std::time::Instant::now();
            while !client.capture_vt($id).unwrap().contains($text) {
                assert!(start.elapsed() < Duration::from_secs(8), "missing {} in {}", $text, $id);
                cx.background_executor().timer(Duration::from_millis(65)).await;
            }
        }};
    }
    wait_text!(left, "Ready");
    wait_text!(right, "Ready");
    let session = SessionModel::from_server_snapshot(snap, client.clone()).unwrap();
    let (old, hwnd) = view.update_in(cx, |v, w, cx| {
        let old = v.active_session;
        v.active_session = session.id;
        v.sessions.push(session);
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
        (old, own_handle(w))
    }).unwrap();
    for (key, target, expected, name) in [
        ("a", left, "Typed A", "zoom-focus-initial"),
        ("b", right, "Typed B", "zoom-focus-restored"),
    ] {
        if target == right {
            view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::FocusNextPane, w, cx)).unwrap();
        }
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
        wait_text!(target, expected);
        cx.background_executor().timer(Duration::from_millis(550)).await;
        cx.background_executor().spawn(async move { capture(hwnd, name) }).await;
    }
    assert!(!client.capture_vt(right).unwrap().contains("Typed A"));
    assert!(!client.capture_vt(left).unwrap().contains("Typed B"));
    view.update_in(cx, |v, _, cx| {
        v.active_session = old;
        v.sessions.retain(|s| s.server_session_id.as_ref() != Some(&snap.session_id));
        cx.notify();
    }).unwrap();
    client.destroy_session(&snap.session_id);
}

// Run a raw-key, in-place TUI on an isolated server. Attach mid-screen, then
// verify actual GPUI input, unsolicited updates and a second transport.
pub(super) async fn live_terminal(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    hosted: bool,
) {
    local_terminal(view, cx).await;
    let mut server = Sandbox::new();
    let client = server.start_with_policy(false, hosted);
    let program = r#"
$ErrorActionPreference='Stop'
$e=[char]27
[Console]::Write("$e[?1049h$e[2J$e[HAgent probe")
[Console]::Write("$e[3;1HWaiting for input")
$k=[Console]::ReadKey($true)
[Console]::Write("$e[3;1H$e[2KReceived $($k.Key)")
Start-Sleep -Milliseconds 800
[Console]::Write("$e]777;notify;Agent;Background ready$([char]7)")
[Console]::Write("$e[4;1HBackground update")
$k=[Console]::ReadKey($true)
[Console]::Write("$e[5;1HSecond $($k.Key)$e[999;1HAgent input stays visible$e[H")
$k=[Console]::ReadKey($true)
[Console]::Write("$e[6;1HThird $($k.Key)$e[?25l")
$a=[Console]::ReadKey($true)
$b=[Console]::ReadKey($true)
$k=[Console]::ReadKey($true)
[Console]::Write("$e[?25h$e[6;20HCommit $([int]$a.KeyChar) $([int]$b.KeyChar) $($k.Key)")
# Keep rewriting the same screen while accepting a burst of raw keys.
$typed=''
$clock=[Diagnostics.Stopwatch]::StartNew()
$frame=0
while ($clock.ElapsedMilliseconds -lt 6000) {
    $frame++
    $row=8+($frame % 12)
    [Console]::Write("$e[7;1HStreaming $frame$e[$row;1H" + ('=' * 72) + $frame)
    while ([Console]::KeyAvailable) { $typed += [Console]::ReadKey($true).KeyChar }
    if ($typed.Length -ge 12 -and $frame -ge 64) { break }
    Start-Sleep -Milliseconds 8
}
[Console]::Write("$e[7;1H$e[2KStream input <$typed>")
$null=[Console]::ReadKey($true)
[Console]::Write("$e[?1049l$e[2J$e[H")
for ($n=0; $n -lt 4; $n++) {
    [Console]::WriteLine("$e]133;A$([char]7)command-$n")
    for ($i=0; $i -lt 84; $i++) { [Console]::WriteLine("output-$n-$i") }
}
[Console]::WriteLine("History ready")
$null=[Console]::ReadKey($true)
[Console]::WriteLine("Probe complete")
"#;
    let snap: fugue_protocol::SessionSnapshot = serde_json::from_value(
        client
            .call_rpc(
                "session.create",
                serde_json::json!({"label":"Live TUI", "cols":90,"rows":27,
        "command":["powershell.exe","-NoLogo","-NoProfile","-Command",program]}),
            )
            .unwrap(),
    )
    .unwrap();
    let block = &snap.windows[0].blocks[0];
    let id = &block.block_id;
    // A host startup failure may fall back to a direct PTY. Confirm the
    // actual transport before interpreting the streaming and key assertions.
    let info = client.call_rpc("server.info", serde_json::json!({})).unwrap();
    let holders = &info["pty_holders"];
    let holder = holders["blocks"].as_array().unwrap().iter()
        .find(|entry| entry["block_id"].as_str() == Some(id.as_str()));
    if hosted {
        let holder = holder.expect("the running TUI must use a Windows PTY holder");
        assert_eq!(holder["child_pid"], block.pid);
        assert_ne!(holder["holder_pid"], block.pid);
        assert!(holder["holder_pid"].as_i64().is_some_and(|pid| pid > 0));
        assert_eq!(holders["terminals_survive_restart"], true);
    } else {
        assert!(holder.is_none(), "the direct PTY probe unexpectedly used a holder");
    }
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! until {
        ($name:expr,$condition:expr) => {{
            let start = std::time::Instant::now();
            while !($condition) {
                if start.elapsed() > Duration::from_secs(8) {
                    let state = client.capture_vt(id).unwrap_or_default();
                    client.destroy_session(&snap.session_id);
                    server.stop();
                    panic!(
                        "TUI timeout at {}. Server VT: {:?}",
                        $name,
                        state.chars().take(300).collect::<String>()
                    );
                }
                wait!(80);
            }
            eprintln!("TUI passed {}", $name);
        }};
    }
    until!(
        "server ready",
        client.capture_vt(id).unwrap().contains("Waiting for input")
    );
    let session = SessionModel::from_server_snapshot(&snap, client.clone()).unwrap();
    let pane = session.focused_pane().unwrap();
    let (old, hwnd) = view
        .update_in(cx, |v, w, cx| {
            let old = v.active_session;
            v.active_session = session.id;
            ui_requests::attach(&client,cx);
            forward_events(client.host_id,client.subscribe_events(),v.async_tx.clone(), Arc::downgrade(&client));
            v.sessions.push(session);
            w.activate_window();
            v.focus_handle.focus(w);
            cx.notify();
            (old, own_handle(w))
        })
        .unwrap();
    let text = |p: &TerminalPane| {
        p.snapshot_lines(FugueTheme::default_light(), Default::default())
            .0
            .into_iter()
            .flat_map(|r| r.cells.into_iter().map(|c| c.ch))
            .collect::<String>()
    };
    let key = |cx: &mut gpui::AsyncWindowContext, k: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
            .unwrap()
    };
    // Send to the isolated window only. GPUI must translate printable keydowns
    // into exactly one WM_CHAR, while a navigation key goes directly to the PTY.
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{MapVirtualKeyW, MAPVK_VK_TO_VSC, VK_DOWN, VK_RETURN, VK_UP},
        WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
    };
    let send_native_key = |hwnd:isize, vk: u16| unsafe {
        let scan = MapVirtualKeyW(vk.into(), MAPVK_VK_TO_VSC) as isize;
        let extended = if matches!(vk, VK_DOWN | VK_UP) { 1 << 24 } else { 0 };
        let down = 1 | (scan << 16) | extended;
        let up = down | (3 << 30);
        assert_ne!(PostMessageW(hwnd as _, WM_KEYDOWN, vk.into(), down), 0);
        assert_ne!(PostMessageW(hwnd as _, WM_KEYUP, vk.into(), up), 0);
    };
    let native_key = |vk:u16| send_native_key(hwnd,vk);
    until!("pipe snapshot", text(&pane).contains("Waiting for input"));
    wait!(400);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "pty-wait") })
        .await;
    key(cx, "ctrl-.");
    until!("activity filter opened", view.update_in(cx, |v, _, _| v.panel_open()).unwrap());
    native_key(b'R'.into());
    native_key(b'V'.into());
    until!("native text entered filter once", view.update_in(cx, |v, _, _| v.activity_panel.query == "rv").unwrap());
    native_key(VK_DOWN);
    wait!(170);
    assert!(!text(&pane).contains("Received "));
    key(cx, "escape");
    until!("activity restored terminal input", view.update_in(cx, |v, _, _| !v.panel_open()).unwrap());
    native_key(b'A'.into());
    until!("pipe input/output", text(&pane).contains("Received A"));
    until!(
        "unsolicited repaint",
        text(&pane).contains("Background update")
    );
    until!("server OSC 777 arrived during live input", cx.update(|_, cx| {
        terminal_notice::fixture(cx).iter().any(|(_, id, n)| {
            *id == pane.id && n.title == "Agent" && n.body == "Background ready"
        })
    }).unwrap());
    wait!(180);
    assert_eq!(cx.update(|_,cx| terminal_notice::fixture(cx).iter()
        .filter(|(_, id, _)| *id == pane.id).count()).unwrap(), 1);
    wait!(300);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "pty-live") })
        .await;
    let host = RemoteHostRecord {
        id: Uuid::new_v4(),
        label: "TUI".into(),
        kind: RemoteHostKind::Http,
        address: format!("http://{}", server.endpoint),
        token: Some(server.token.clone()),
    };
    let (ws, _) = FugueClient::connect_remote(&host).unwrap();
    let other = SessionModel::from_server_snapshot(&snap, ws.clone()).unwrap();
    let second = other.focused_pane().unwrap();
    until!("WS reattach", text(&second).contains("Background update"));
    let grid = |p: &TerminalPane| {
        let (_, _, _, cols, rows) =
            p.snapshot_lines(FugueTheme::default_light(), Default::default());
        (cols, rows)
    };
    let desktop_size = grid(&pane);
    assert!(desktop_size.0 > 102 && desktop_size.1 > 32);
    second.resize(102, 32);
    until!(
        "ordered shared resize",
        [&pane, &second].iter().all(|p| {
            let (_, _, _, cols, rows) =
                p.snapshot_lines(FugueTheme::default_light(), Default::default());
            (cols, rows) == (102, 32)
        })
    );
    let tall = (102, desktop_size.1 + 12);
    second.resize(tall.0 as u16, tall.1 as u16);
    until!("peer owns taller PTY", grid(&pane) == tall && grid(&second) == tall);
    second.write_input(b"\x1b[B");
    until!(
        "WS arrow to both clients",
        [&pane, &second]
            .iter()
            .all(|p| text(p).contains("Second DownArrow"))
    );
    until!("peer drew bottom prompt", text(&pane).contains("Agent input stays visible"));
    wait!(420);
    assert_eq!(grid(&pane), tall, "repaint must not fight a peer resize");
    view.update_in(cx, |v, _, _| {
        let m = *v.pane_metrics[&pane.id].lock().unwrap();
        assert_eq!(m.first_row + m.rows, tall.1);
        assert_eq!(m.first_row, 12);
        assert_eq!(m.hit(m.origin_x, m.origin_y), Some((0, 12)));
        assert_eq!(
            m.hit(m.origin_x, m.origin_y + (m.rows as f32 - 0.5) * m.line_h),
            Some((0, tall.1 - 1))
        );
    }).unwrap();
    assert_eq!(pane.snapshot_lines(FugueTheme::default_light(), Default::default()).1.1, 0);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "pty-peer-tall") })
        .await;
    second.detach();
    native_key(VK_RETURN);
    until!("pipe after WS detach", text(&pane).contains("Third Enter"));
    until!("first local key reclaims desktop grid", grid(&pane) == desktop_size);
    wait!(250);
    assert!(!text(&second).contains("Third Enter"));
    drop((second, other, ws));
    cx.background_executor()
        .spawn(async move { capture(hwnd, "pty-keys") })
        .await;
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "zhongwen", Some(5..5), w, cx);
        assert!(v.ime_preedit.is_some());
    }).unwrap();
    wait!(150);
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "中文", w, cx)).unwrap();
    native_key(VK_RETURN);
    until!("hidden cursor Chinese commit followed by Return", text(&pane).contains("Commit 20013 25991 Enter"));
    until!("in-place redraws", text(&pane).contains("Streaming "));
    // Exercise the same input route with a modal above the live TUI. The
    // background output must advance, but X and Enter belong to the alert.
    let invalid = server.dir.path().join("invalid-theme.conf");
    std::fs::write(&invalid, "background = #000000").unwrap();
    let source = view.update_in(cx, |v, _, cx| {
        let source = v.imports.source.replace(invalid);
        v.migrate_ghostty(cx);
        source
    }).unwrap();
    until!("modal shown", view.update_in(cx, |v, _, _| v.imports.alert(false)).unwrap());
    let behind = text(&pane);
    native_key(b'X'.into());
    wait!(190);
    until!("redraw behind modal", text(&pane) != behind);
    view.update_in(cx, |v, _, _| {
        assert!(v.imports.alert(false));
        v.imports.source = source;
    }).unwrap();
    native_key(VK_RETURN);
    until!("modal returned input to TUI", view.update_in(cx, |v, _, _| {
        !v.imports.alert(false) && v.focused_pane().is_some_and(|p| p.id == pane.id)
    }).unwrap());
    for &vk in b"ABCDEF123456" {
        native_key(vk.into());
        wait!(15);
    }
    until!(
        "ordered typing during redraws",
        text(&pane).contains("Stream input <abcdef123456>")
    );
    wait!(250);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "pty-stream") })
        .await;
    native_key(VK_RETURN);
    until!("PowerShell prompt output", text(&pane).contains("History ready"));
    wait!(250);
    key(cx, "ctrl-up");
    wait!(200);
    let latest = pane.history();
    eprintln!("ConPTY first jump offset {} of {}",latest.offset,latest.range);
    assert!(text(&pane).starts_with("command-3"));
    key(cx, "ctrl-up");
    wait!(200);
    assert!(text(&pane).starts_with("command-2"));
    key(cx, "ctrl-down");
    wait!(200);
    assert_eq!(pane.history().offset,latest.offset);
    assert!(text(&pane).starts_with("command-3"));
    eprintln!("TUI passed PowerShell prompt navigation");
    key(cx, "ctrl-end");
    // Let the probe return normally before creating another ConPTY.
    native_key(VK_RETURN);
    until!(
        "probe exited",
        text(&pane).contains("Probe complete") || pane.exit.finished()
    );
    // A final screen update precedes the Windows process exiting. Wait for
    // the server to reap each program before tearing down its ConPTY.
    let exited = |session_id: &str| {
        let report = client
            .call_rpc("session.view", serde_json::json!({"session_id":session_id}))
            .unwrap();
        report["windows"][0]["blocks"][0]["exited"].is_number()
    };
    until!("shell process exit", exited(&snap.session_id));
    until!("exit status reaches the live pane", pane.exit.code() == Some(0));
    assert!(!pane.accepts_input());
    wait!(260);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "pty-exited") })
        .await;
    let finished: fugue_protocol::SessionSnapshot = serde_json::from_value(
        client.call_rpc("session.view", serde_json::json!({"session_id":snap.session_id})).unwrap()
    ).unwrap();
    let attached = SessionModel::from_server_snapshot(&finished, client.clone()).unwrap();
    let restored = attached.focused_pane().unwrap();
    assert_eq!(restored.exit.code(), Some(0));
    assert!(!restored.accepts_input());
    drop(attached);
    // Optional smoke test on the Codex welcome screen. A disposable home
    // keeps the installed user's login, history and projects out of the test.
    if let Ok(exe) = std::env::var("FUGUE_TEST_CODEX") {
        let probe:fugue_protocol::SessionSnapshot=serde_json::from_value(client.call_rpc(
            "session.create",serde_json::json!({"label":"Agent TUI","cwd":server.dir.path(),"cols":110,"rows":32,
            "command":[exe,"-c","check_for_update_on_startup=false"]})).unwrap()).unwrap();
        let agent = SessionModel::from_server_snapshot(&probe, client.clone()).unwrap();
        let terminal = agent.focused_pane().unwrap();
        view.update_in(cx, |v, w, cx| {
            v.active_session = agent.id;
            v.sessions.push(agent);
            v.focus_handle.focus(w);
            cx.notify();
        })
        .unwrap();
        wait!(4300);
        // A freshly spawned console helper may have taken activation.
        // Match returning to the workspace before testing its shortcuts.
        let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
        tile_roundtrip::activate(target, cx).await;
        until!("Codex input focus", view.update_in(cx, |v, w, _| {
            w.is_window_active() && v.terminal_focus.owns(&terminal)
        }).unwrap());
        let before = text(&terminal);
        cx.background_executor()
            .spawn(async move { capture(hwnd, "pty-codex") })
            .await;
        key(cx, "ctrl-shift-p");
        wait!(260);
        let _pointer = tile_roundtrip::FixturePointer::new(target);
        view.update_in(cx, |v, _, _| {
            assert!(matches!(v.overlay, ActiveOverlay::CommandPalette { .. }));
        }).unwrap();
        target.click(310., 300.);
        wait!(200);
        view.update_in(cx, |v, _, _| {
            assert!(matches!(v.overlay, ActiveOverlay::None));
            assert_eq!(v.focused_pane().unwrap().id, terminal.id);
        }).unwrap();
        native_key(VK_DOWN);
        wait!(700);
        let after = text(&terminal);
        cx.background_executor()
            .spawn(async move { capture(hwnd, "pty-codex-down") })
            .await;
        native_key(VK_UP);
        wait!(600);
        let back = text(&terminal);
        eprintln!(
            "Codex welcome visible={}, down changed text={}, up changed text={}",
            before.to_lowercase().contains("codex"),
            before != after,
            back != after
        );
        // Exercise the same Windows input path after the sidebar has resized
        // the running agent. The filter owns printable keys until it closes.
        view.update_in(cx, |v, w, cx| {
            v.execute_command(AppCommand::TabStyleRight, w, cx);
            v.execute_command(AppCommand::FocusTabFilter, w, cx);
        }).unwrap();
        wait!(600);
        for vk in b"TUI" {
            native_key((*vk).into());
        }
        until!("native sidebar text entered once", view.update_in(cx, |v, _, _| {
            v.filter_editing() && v.filter_query == "tui"
        }).unwrap());
        key(cx, "escape");
        until!("sidebar cleared without closing", view.update_in(cx, |v, _, _| {
            v.filter_editing() && v.filter_query.is_empty()
        }).unwrap());
        key(cx, "escape");
        until!("sidebar restored Codex focus", view.update_in(cx, |v, _, _| {
            !v.filter_focused && v.focused_pane().is_some_and(|p| p.id == terminal.id)
        }).unwrap() && text(&terminal).contains("> 1."));
        native_key(VK_DOWN);
        until!("Codex Down after sidebar dismissal", text(&terminal).contains("> 2."));
        wait!(200);
        cx.background_executor()
            .spawn(async move { capture(hwnd, "pty-codex-sidebar") })
            .await;
        // Exercise real key delivery and fresh output on both sides of a resize.
        // Freeze only the sidebar clock, leaving the terminal and transport live.
        tile_roundtrip::activate(target, cx).await;
        until!("Codex focused before sidebar animation", view.update_in(cx, |v, _, _| {
            v.terminal_focus.owns(&terminal)
        }).unwrap());
        let shown_cols = terminal.fixture_cols();
        let original_motion = view.update_in(cx, |v, w, cx| {
            let old = v.prefs.motion;
            v.prefs.motion = Motion::Natural;
            v.prefs.smooth_terminal_resizing = true;
            v.footer.elapsed = Some(0.070);
            v.execute_command(AppCommand::ToggleSidebar, w, cx);
            old
        }).unwrap();
        until!("Codex closing sidebar in motion", view.update_in(cx, |v, _, _| {
            (0.59..0.61).contains(&v.sidebar_fraction) && v.terminal_focus.owns(&terminal)
        }).unwrap());
        native_key(VK_UP);
        until!("Codex Up during sidebar close", text(&terminal).contains("> 1."));
        wait!(180);
        assert_eq!(terminal.fixture_cols(), shown_cols);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-closing") }).await;
        view.update_in(cx, |v, _, cx| {
            v.footer.elapsed = None;
            cx.notify();
        }).unwrap();
        until!("Codex commits hidden sidebar grid", terminal.fixture_cols() > shown_cols
            && text(&terminal).contains("> 1."));
        let hidden_cols = terminal.fixture_cols();
        view.update_in(cx, |v, w, cx| {
            v.footer.elapsed = Some(0.070);
            v.execute_command(AppCommand::ToggleSidebar, w, cx);
        }).unwrap();
        until!("Codex opening sidebar in motion", view.update_in(cx, |v, _, _| {
            (0.39..0.41).contains(&v.sidebar_fraction) && v.terminal_focus.owns(&terminal)
        }).unwrap());
        native_key(VK_DOWN);
        until!("Codex Down during sidebar open", text(&terminal).contains("> 2."));
        wait!(180);
        assert_eq!(terminal.fixture_cols(), hidden_cols);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-opening") }).await;
        view.update_in(cx, |v, _, cx| {
            v.footer.elapsed = None;
            cx.notify();
        }).unwrap();
        until!("Codex commits shown sidebar grid", terminal.fixture_cols() == shown_cols
            && text(&terminal).contains("> 2."));
        eprintln!("TUI passed live Codex sidebar motion from {shown_cols} to {hidden_cols} and back");
        let (edge, width, old_cols) = view.update_in(cx, |v, w, cx| {
            v.prefs.motion = original_motion;
            v.prefs.smooth_terminal_resizing = false;
            cx.notify();
            let width = f32::from(w.viewport_size().width);
            (width - v.prefs.sidebar_width + 3., width, terminal.fixture_cols())
        }).unwrap();
        target.send(WM_MOUSEMOVE, edge, 348., false);
        wait!(150);
        target.send(WM_LBUTTONDOWN, edge, 348., true);
        wait!(130);
        target.send(WM_MOUSEMOVE, width - 340., 348., true);
        until!("Codex sidebar drag", view.update_in(cx, |v, _, _| {
            v.prefs.sidebar_width == 340. && matches!(v.resizing, Some(ResizeDrag::Sidebar(_)))
        }).unwrap());
        wait!(280);
        assert_eq!(terminal.fixture_cols(), old_cols);
        native_key(windows_sys::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE);
        until!("Codex grid committed on Escape", terminal.fixture_cols() < old_cols
            && text(&terminal).contains("> 2."));
        target.send(WM_LBUTTONUP, width - 430., 348., false);
        wait!(250);
        assert!(view.update_in(cx, |v, _, _| v.prefs.sidebar_width == 340. && v.resizing.is_none()).unwrap());
        native_key(VK_UP);
        until!("Codex Up after sidebar dismissal", text(&terminal).contains("> 1."));
        wait!(220);
        cx.background_executor()
            .spawn(async move { capture(hwnd, "pty-codex-resized") })
            .await;
        eprintln!("TUI passed live Codex sidebar resizing from {old_cols} to {} columns", terminal.fixture_cols());
        // Resize a real server split while Codex owns the keyboard. The last
        // 32 points arrive only with the button release.
        let neighbor = view.update_in(cx, |v, w, cx| {
            v.execute_command(AppCommand::TabStyleAbove, w, cx);
            let session = v.active_session_mut().unwrap();
            session.split_focused(crate::model::Direction::Right).unwrap();
            let neighbor = session.focused_pane().unwrap().id;
            session.active_tab_mut().unwrap().focus(terminal.id);
            cx.notify();
            neighbor
        }).unwrap();
        wait!(930);
        until!("Codex redrew next to a shell", terminal.fixture_cols() < old_cols * 3 / 4
            && text(&terminal).contains("> 1."));
        let server_window = || -> fugue_protocol::WindowSnapshot {
            let report = client.call_rpc("session.view", serde_json::json!({"session_id":probe.session_id})).unwrap();
            serde_json::from_value(report["windows"][0].clone()).unwrap()
        };
        // A separate pipe client may change the window's icon order and
        // mute flag, but can never redirect keys from the local ConPTY view.
        let (peer, _) = crate::remote::runtime()
            .block_on(FugueClient::connect_windows_pipe(&server.pipe)).unwrap();
        assert!(client.supports_focus_order());
        let agent_id = terminal.block_id.as_ref().unwrap();
        let neighbor_id = crate::floating::block(neighbor);
        until!("local split focus reported without changing server selection", {
            let tab = server_window();
            tab.recent_focus.first() == Some(agent_id) && tab.focused_block_id == neighbor_id
        });
        let local = |cx: &mut gpui::AsyncWindowContext, first: Uuid, muted: bool| {
            view.update_in(cx, |v, _, _| {
                let tab = v.active_session().unwrap().active_tab().unwrap();
                tab.icon_panes(2).first() == Some(&first) && tab.muted == muted
                    && tab.focused_pane == terminal.id
                    && tab.recent_focus.first() == Some(&terminal.id)
                    && v.terminal_focus.owns(&terminal)
            }).unwrap()
        };
        let log_focus = |cx: &mut gpui::AsyncWindowContext| {
            view.update_in(cx, |v, w, _| {
                let tab = v.active_session().unwrap().active_tab().unwrap();
                eprintln!("Peer focus state: agent={}, icons={:?}, active={}, history={:?}, muted={}, owns={}, window={}, handle={}, filter={}",
                    terminal.id, tab.icon_panes(2), tab.focused_pane, tab.recent_focus, tab.muted,
                    v.terminal_focus.owns(&terminal), w.is_window_active(), v.focus_handle.is_focused(w), v.filter_focused);
            }).unwrap()
        };
        log_focus(cx);
        tile_roundtrip::activate(target, cx).await;
        log_focus(cx);
        until!("agent leads local stack", local(cx, terminal.id, false));
        wait!(360);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-order") }).await;
        peer.call_rpc("window.note_focus", serde_json::json!({"block_id":neighbor_id})).unwrap();
        until!("peer reordered the icons without taking Codex focus", local(cx, neighbor, false));
        wait!(350);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-peer") }).await;
        let mute = |muted:bool| {
            peer.call_rpc("window.set_muted", serde_json::json!({
                "window_id":probe.windows[0].window_id,"muted":muted
            })).unwrap();
        };
        mute(true);
        until!("peer mute without focus change", local(cx, neighbor, true));
        native_key(VK_DOWN);
        until!("Codex Down while peer leads", text(&terminal).contains("> 2."));
        wait!(300);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-muted") }).await;
        native_key(VK_UP);
        until!("Codex Up while peer leads", text(&terminal).contains("> 1."));
        assert_eq!(server_window().recent_focus.first(), Some(&neighbor_id));
        mute(false);
        until!("peer unmute without echo", local(cx, neighbor, false));
        view.update_in(cx, |v, _, cx| {
            v.active_session_mut().unwrap().navigate(neighbor, false).unwrap();
            cx.notify();
        }).unwrap();
        until!("local navigation reaches neighbor", view.update_in(cx,|v,_,_|{
            v.focused_pane().is_some_and(|p|p.id==neighbor && v.terminal_focus.owns(&p))
        }).unwrap());
        view.update_in(cx, |v, _, cx| {
            v.active_session_mut().unwrap().navigate(terminal.id, false).unwrap();
            cx.notify();
        }).unwrap();
        until!("local navigation restacks Codex on both clients", {
            let tab = server_window();
            local(cx,terminal.id,false) && tab.recent_focus.first()==Some(agent_id)
                && tab.focused_block_id==neighbor_id
        });
        wait!(350);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-return") }).await;
        // A peer changes the labels and order of existing windows. All
        // assertions use the original pane, including after reordering.
        let wid=&probe.windows[0].window_id;
        let rename = |tab:&str, label:&str| {
            peer.call_rpc("window.rename",serde_json::json!({"window_id":tab,"label":label})).unwrap();
        };
        let rename_pane = |label:&str| {
            peer.call_rpc("block.rename",serde_json::json!({"block_id":agent_id,"label":label})).unwrap();
        };
        let rename_session = |label:&str| {
            peer.call_rpc("session.set_label",serde_json::json!({"session_id":probe.session_id,"label":label})).unwrap();
        };
        let (selected,second,second_wid)=view.update_in(cx,|v,_,cx|{
            let s=v.active_session_mut().unwrap();
            let selected=s.selected_tab;
            s.new_tab().unwrap();
            let second=s.selected_tab;
            let second_wid=s.active_tab().unwrap().server_window_id.clone().unwrap();
            s.selected_tab=selected;
            cx.notify();
            (selected,second,second_wid)
        }).unwrap();
        rename_pane("  Review logs  ");
        rename(wid,"  Working copy  ");
        rename(&second_wid,"Shell");
        rename_session("  Team  ");
        let named = |cx:&mut gpui::AsyncWindowContext, first| {
            view.update_in(cx,|v,_,_|{
                let mut title=[0u16;128];
                let len=unsafe {windows_sys::Win32::UI::WindowsAndMessaging::GetWindowTextW(
                    hwnd as _,title.as_mut_ptr(),title.len() as i32)};
                let s=v.active_session().unwrap();
                s.tabs[0].id==first && s.selected_tab==selected
                   && s.active_tab().unwrap().label.as_deref()==Some("Working copy")
                   && s.tabs.iter().any(|t|t.id==second && t.label.as_deref()==Some("Shell"))
                   && v.native_title=="Working copy - Team"
                   && String::from_utf16_lossy(&title[..len as usize])=="Working copy - Team"
                   && terminal.display_title()=="Review logs"
                   && v.terminal_focus.owns(&terminal)
                   && Arc::ptr_eq(&s.focused_pane().unwrap(),&terminal)
            }).unwrap()
        };
        until!("peer renamed both tabs, pane and native window",named(cx,selected));
        wait!(350);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-named")}).await;
        let order=|ids:[&str;2]| {
            peer.call_rpc("session.reorder_windows",serde_json::json!({
                "session_id":probe.session_id,"window_ids":ids
            })).unwrap();
        };
        order([&second_wid,wid]);
        until!("peer reordered tabs without changing the selected PTY",named(cx,second));
        native_key(VK_DOWN);
        until!("Codex Down after peer tab reorder",text(&terminal).contains("> 2."));
        wait!(350);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-reordered")}).await;
        view.update_in(cx,|v,w,cx|v.execute_command(AppCommand::TabStyleLeft,w,cx)).unwrap();
        wait!(650);
        until!("sidebar keeps reordered selection",named(cx,second));
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-named-side")}).await;
        view.update_in(cx,|v,w,cx|v.execute_command(AppCommand::TabStyleAbove,w,cx)).unwrap();
        wait!(500);
        native_key(VK_UP);
        until!("Codex Up after peer tab reorder",text(&terminal).contains("> 1."));
        order([wid,&second_wid]);
        until!("peer restored original order",named(cx,selected));
        rename(wid,"");
        until!("cleared tab uses program and pane keeps its label",view.update_in(cx,|v,_,_|{
            let s=v.active_session().unwrap();
            let tab=s.active_tab().unwrap();
            tab.label.is_none() && tab.display_title(&s.panes)==terminal.program_title()
                && terminal.display_title()=="Review logs" && v.terminal_focus.owns(&terminal)
        }).unwrap());
        wait!(300);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-pane-only")}).await;
        // Only the explicit local UI commands can change the keyboard target.
        // Neither a silent request nor a notice may raise a minimized HWND.
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetForegroundWindow, IsIconic,
        };
        let iconic = || unsafe { IsIconic(hwnd as _) != 0 };
        let request = |method: &str, block: &str| {
            peer.call_rpc(method, serde_json::json!({"block_id":block})).unwrap();
        };
        let selected_pane = |cx:&mut gpui::AsyncWindowContext, id:Uuid| {
            view.update_in(cx,|v,_,_|v.focused_pane().is_some_and(|p|p.id==id
                && v.terminal_focus.owns(&p))).unwrap()
        };
        view.update_in(cx,|v,_,_|v.prefs.server_focus_requests_enabled=false).unwrap();
        request("ui.focus",&neighbor_id);
        wait!(240);
        assert!(selected_pane(cx,terminal.id));
        eprintln!("TUI passed disabled local focus leaves input on Codex");
        view.update_in(cx,|v,_,_|v.prefs.server_focus_requests_enabled=true).unwrap();
        peer.call_rpc("ui.focus",serde_json::json!({"window_id":second_wid})).unwrap();
        until!("explicit tab focus uses server window ID",view.update_in(cx,|v,_,_|{
            v.active_session().unwrap().selected_tab==second && !v.terminal_focus.owns(&terminal)
        }).unwrap());
        let search_owner = view.update_in(cx, |v, w, cx| {
            let id = v.focused_pane().unwrap().id;
            v.open_find(id, w);
            v.replace_text_in_range(None, "retained", w, cx);
            id
        }).unwrap();
        request("ui.focus",&neighbor_id);
        until!("explicit block focus selects the shell in the first tab",selected_pane(cx,neighbor));
        peer.call_rpc("ui.focus", serde_json::json!({"window_id":second_wid})).unwrap();
        until!("quiet focus restores the destination Find editor",view.update_in(cx, |v, _, _| {
            matches!(&v.overlay, ActiveOverlay::Find { pane, query }
                if *pane == search_owner && query == "retained")
                && v.palette_query.selected("retained") == (0..8)
                && v.palette_query.can_undo()
        }).unwrap());
        view.update_in(cx, |v, _, cx| {
            v.close_find(search_owner);
            cx.notify();
        }).unwrap();
        request("ui.focus", &neighbor_id);
        until!("quiet focus returns to the shell after Find",selected_pane(cx,neighbor));
        wait!(300);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-focus-shell")}).await;
        tile_roundtrip::activate(target, cx).await;
        target.expect_hit(46., 23., false, cx).await;
        target.click(46., 23.);
        wait!(450);
        until!("top-left yellow button minimized the native window",iconic());
        request("ui.focus",agent_id);
        until!("quiet focus changes selection without restoring the window",iconic()
            && view.update_in(cx,|v,_,_|v.focused_pane().is_some_and(|p|p.id==terminal.id)
                && !v.terminal_focus.owns(&terminal)).unwrap());
        wait!(300);
        assert!(iconic());
        request("ui.reveal",agent_id);
        until!("reveal restores minimized Codex and keyboard focus", !iconic()
            && unsafe { GetForegroundWindow() as isize == hwnd }
            && selected_pane(cx,terminal.id));
        native_key(VK_DOWN);
        until!("Codex handles Down immediately after reveal",text(&terminal).contains("> 2."));
        wait!(300);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-revealed")}).await;
        let count=view.update_in(cx,|v,_,_|v.sessions.len()).unwrap();
        let external = peer.create_session(Some("Agent output"),server.dir.path().to_str(),100,30).unwrap();
        let external_id=&external.windows[0].blocks[0].block_id;
        until!("peer session listed in background",view.update_in(cx,|v,_,_|{
            v.sessions.len()==count+1 && v.sessions.iter().any(|s|s.server_session_id.as_ref()==Some(&external.session_id))
                && v.terminal_focus.owns(&terminal)
        }).unwrap());
        request("ui.reveal",external_id);
        until!("reveal selects the peer session",view.update_in(cx,|v,_,_|{
            v.sessions.len()==count+1 && v.focused_pane().is_some_and(|p|p.block_id.as_ref()==Some(external_id)
                && v.terminal_focus.owns(&p))
        }).unwrap());
        request("ui.reveal",external_id);
        wait!(220);
        assert_eq!(view.update_in(cx,|v,_,_|v.sessions.len()).unwrap(),count+1);
        request("ui.focus",agent_id);
        until!("quiet focus returns to the same live Codex PTY",selected_pane(cx,terminal.id));
        native_key(VK_UP);
        until!("Codex Up after explicit session change",text(&terminal).contains("> 1."));
        peer.destroy_session(&external.session_id);
        until!("peer session closure preserves Codex input",selected_pane(cx,terminal.id)
            && view.update_in(cx,|v,_,_|v.sessions.len()==count).unwrap());
        rename_pane("");
        rename_session("Agent TUI");
        until!("cleared pane uses current program",view.update_in(cx,|v,_,_|{
            terminal.label.lock().unwrap().is_none() && v.native_title.ends_with(" - Agent TUI")
                && v.active_session().unwrap().selected_tab==selected && v.terminal_focus.owns(&terminal)
        }).unwrap());
        view.update_in(cx,|v,_,cx|{
            assert!(!v.active_session_mut().unwrap().close_tab(second));
            cx.notify();
        }).unwrap();
        wait!(350);
        // Structural broadcasts must reuse the live Codex PTY even when
        // another client selects its new window and changes the split tree.
        let peer_tab=peer.new_window(&probe.session_id,server.dir.path().to_str(),100,30).unwrap();
        rename(&peer_tab.window_id,"Peer shell");
        until!("peer tab listed without taking Codex input",selected_pane(cx,terminal.id)
            && view.update_in(cx,|v,_,_|{
                let s=v.active_session().unwrap();
                s.selected_tab==selected && s.tabs.len()==2 && s.tabs[1].label.as_deref()==Some("Peer shell")
                    && s.tabs[1].server_window_id.as_ref()==Some(&peer_tab.window_id)
                    && Arc::ptr_eq(&s.panes[&terminal.id],&terminal)
            }).unwrap());
        let split_id=Uuid::new_v4();
        let bottom=peer.split_block(&neighbor_id,"down",split_id).unwrap();
        let new_id=Uuid::parse_str(bottom.block_id.trim_start_matches("block:")).unwrap();
        let ratio=|cx:&mut gpui::AsyncWindowContext|{
            view.update_in(cx,|v,_,_|{
                let tab=v.active_session()?.active_tab()?;
                let PaneLayout::Split{second,..}=&tab.layout else{return None};
                let PaneLayout::Split{id,ratio,..}=&**second else{return None};
                (*id==split_id && tab.pane_ids()==[terminal.id,neighbor,new_id]).then_some(*ratio)
            }).unwrap()
        };
        until!("peer split arrived while Codex kept its focus",ratio(cx).is_some() && selected_pane(cx,terminal.id));
        let adjust=peer.call_rpc("window.set_ratios",serde_json::json!({
            "ratios":{(split_id.to_string().to_uppercase()):0.35}
        })).unwrap();
        assert_eq!(adjust["found"],1);
        until!("peer divider updated the same split",ratio(cx).is_some_and(|r|(r-0.35).abs()<0.001));
        native_key(VK_DOWN);
        until!("Codex Down after peer split",text(&terminal).contains("> 2."));
        wait!(420);
        cx.background_executor().spawn(async move{capture(hwnd,"pty-codex-peer-split")}).await;
        peer.call_rpc("block.zoom",serde_json::json!({"block_id":agent_id,"zoom":true})).unwrap();
        until!("peer zoom expanded live Codex",view.update_in(cx,|v,_,_|{
            v.active_session().unwrap().active_tab().unwrap().zoomed_pane==Some(terminal.id)
        }).unwrap() && terminal.fixture_cols()>old_cols*3/4);
        native_key(VK_UP);
        until!("Codex Up while zoomed remotely",text(&terminal).contains("> 1."));
        wait!(350);
        cx.background_executor().spawn(async move{capture(hwnd,"pty-codex-peer-zoom")}).await;
        view.update_in(cx,|v,w,cx|v.execute_command(AppCommand::ZoomPane,w,cx)).unwrap();
        until!("local zoom restore reached the peer",server_window().zoomed_block_id.is_none()
            && terminal.fixture_cols()<old_cols*3/4 && ratio(cx).is_some());
        request("ui.focus",&bottom.block_id);
        until!("new split received keyboard focus",selected_pane(cx,new_id));
        peer.call_rpc("block.close",serde_json::json!({"block_id":bottom.block_id})).unwrap();
        until!("peer closed the focused split and left a live target",view.update_in(cx,|v,_,_|{
            let s=v.active_session().unwrap();
            !s.panes.contains_key(&new_id) && s.active_tab().unwrap().pane_ids()==[terminal.id,neighbor]
                && s.focused_pane().is_some_and(|p|v.terminal_focus.owns(&p))
        }).unwrap());
        request("ui.focus",&peer_tab.block_id);
        until!("new server tab receives keyboard focus",view.update_in(cx,|v,_,_|v.focused_pane()
            .is_some_and(|p|p.block_id.as_ref()==Some(&peer_tab.block_id) && v.terminal_focus.owns(&p))).unwrap());
        peer.call_rpc("window.close",serde_json::json!({"window_id":peer_tab.window_id})).unwrap();
        until!("closing selected peer tab returned to original tab",view.update_in(cx,|v,_,_|{
            let s=v.active_session().unwrap();
            s.selected_tab==selected && s.tabs.len()==1 && s.panes.len()==2
                && Arc::ptr_eq(&s.panes[&terminal.id],&terminal)
        }).unwrap());
        request("ui.focus",agent_id);
        until!("same Codex regains focus after peer tab close",selected_pane(cx,terminal.id));
        // No UI yield between creation and focus: both events can land
        // before the client has even started reading the new layout.
        let quick=peer.new_window(&probe.session_id,server.dir.path().to_str(),100,30).unwrap();
        request("ui.focus",&quick.block_id);
        until!("immediate focus waits for the newly created terminal",view.update_in(cx,|v,_,_|{
            v.focused_pane().is_some_and(|p|p.block_id.as_ref()==Some(&quick.block_id)
                && v.terminal_focus.owns(&p))
        }).unwrap());
        request("ui.focus",agent_id);
        peer.call_rpc("window.close",serde_json::json!({"window_id":quick.window_id})).unwrap();
        let transient=peer.new_window(&probe.session_id,server.dir.path().to_str(),100,30).unwrap();
        request("ui.focus",&transient.block_id);
        peer.call_rpc("window.close",serde_json::json!({"window_id":transient.window_id})).unwrap();
        request("ui.focus",agent_id);
        until!("latest focus wins a create and close burst",selected_pane(cx,terminal.id)
            && view.update_in(cx,|v,_,_|{
                let s=v.active_session().unwrap();
                s.selected_tab==selected && s.tabs.len()==1 && s.panes.len()==2
                    && Arc::ptr_eq(&s.panes[&terminal.id],&terminal)
            }).unwrap());
        wait!(450);
        cx.background_executor().spawn(async move{capture(hwnd,"pty-codex-peer-restored")}).await;
        drop(peer);
        let split_cols = terminal.fixture_cols();
        let grip = width * 0.5 + 2.;
        target.send(WM_MOUSEMOVE, grip, 348., false);
        wait!(110);
        target.send(WM_LBUTTONDOWN, grip, 348., true);
        wait!(130);
        target.send(WM_MOUSEMOVE, grip + 84., 348., true);
        until!("Codex split held", view.update_in(cx, |v, _, _| {
            matches!(v.resizing, Some(ResizeDrag::Split(_)))
                && v.focused_pane().is_some_and(|p| p.id == terminal.id)
        }).unwrap());
        wait!(240);
        assert_eq!(terminal.fixture_cols(), split_cols);
        native_key(VK_DOWN);
        until!("Codex Down while dragging", text(&terminal).contains("> 2."));
        target.send(WM_LBUTTONUP, grip + 116., 348., false);
        until!("Codex grid updated on divider release", terminal.fixture_cols() > split_cols
            && text(&terminal).contains("> 2."));
        native_key(VK_UP);
        until!("Codex Up after divider release", text(&terminal).contains("> 1."));
        wait!(280);
        cx.background_executor()
            .spawn(async move { capture(hwnd, "pty-codex-divider") })
            .await;
        eprintln!("TUI passed live Codex divider from {split_cols} to {} columns", terminal.fixture_cols());
        // Exercise the remote stream across a real layer change, including
        // focus leaving the agent and coming back via the capsule.
        let rows = terminal.fixture_rows();
        let start = std::time::Instant::now();
        view.update_in(cx, |v, w, cx| {
            v.prefs.motion = Motion::Natural;
            assert!(!v.prefs.smooth_terminal_resizing);
            v.pane_motion.clock = Some(start);
            v.execute_command(AppCommand::ToggleFloating, w, cx);
        }).unwrap();
        wait!(130);
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(start + Duration::from_millis(70));
            cx.notify();
        }).unwrap();
        wait!(180);
        assert!(view.update_in(cx, |v, _, _| v.float_motion.is_some()
            && v.terminal_focus.owns(&terminal)).unwrap());
        native_key(VK_DOWN);
        until!("Codex Down while floating out", text(&terminal).contains("> 2."));
        assert_eq!(terminal.fixture_rows(), rows);
        wait!(180);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-lifting")}).await;
        view.update_in(cx, |v, w, cx| {
            v.pane_motion.samples.clear();
            v.execute_command(AppCommand::ToggleFloating, w, cx);
        }).unwrap();
        wait!(120);
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(start + Duration::from_millis(140));
            cx.notify();
        }).unwrap();
        wait!(160);
        assert!(view.update_in(cx, |v, _, _| v.terminal_focus.owns(&terminal) &&
            v.pane_motion.samples.iter().any(|(id, r, a, ghost)|
                *id == terminal.id && *a == 1. && !ghost && r.h > 460. && r.h < 740.)).unwrap());
        native_key(VK_UP);
        until!("Codex Up during interrupted dock", text(&terminal).contains("> 1."));
        wait!(180);
        assert_eq!(terminal.fixture_rows(), rows);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-docking")}).await;
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = None;
            cx.notify();
        }).unwrap();
        wait!(240);
        until!("Codex grid intact after reversing float", terminal.fixture_rows() == rows
            && text(&terminal).contains("> 1."));
        let (right, mid, capsule_x, capsule_y) = view.update_in(cx, |v, w, cx| {
            v.prefs.motion = Motion::Off;
            v.execute_command(AppCommand::ToggleFloating,w,cx);
            let tab = v.active_session().unwrap().active_tab().unwrap();
            let i = tab.layer_index(terminal.id).unwrap();
            let layer = &tab.floating[i];
            let frame = layer.unit.project(v.floating_canvas(w),
                layer.layout.minimum(v.prefs.terminal_cell(w.scale_factor()).pane_minimum(true)), w.scale_factor());
            let pad = v.prefs.pane_style.gap_px();
            (frame.x + frame.w + pad, frame.y + frame.h / 2. + 46.,
                width - pad - 100., f32::from(w.viewport_size().height) - pad - 27.)
        }).unwrap();
        wait!(700);
        let cols = terminal.fixture_cols();
        target.send(WM_MOUSEMOVE, right, mid, false);
        wait!(120);
        target.send(WM_LBUTTONDOWN, right, mid, true);
        wait!(130);
        target.send(WM_MOUSEMOVE, right + 60., mid, true);
        wait!(220);
        assert!(view.update_in(cx, |v, _, _| matches!(v.resizing, Some(ResizeDrag::Layer(_)))).unwrap());
        assert_eq!(cols, terminal.fixture_cols());
        target.send(WM_LBUTTONUP, right + 105., mid, false);
        until!("floating Codex resized at release", terminal.fixture_cols() > cols + 10
            && text(&terminal).contains("> 1."));
        native_key(VK_DOWN);
        until!("floating Codex Down", text(&terminal).contains("> 2."));
        let floating_grid = (terminal.fixture_cols(), terminal.fixture_rows());
        let zoom_start = std::time::Instant::now();
        view.update_in(cx, |v, _, cx| {
            v.prefs.motion = Motion::Natural;
            v.pane_motion.clock = Some(zoom_start);
            cx.notify();
        }).unwrap();
        wait!(160);
        view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx)).unwrap();
        wait!(120);
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(zoom_start + Duration::from_millis(70));
            cx.notify();
        }).unwrap();
        wait!(200);
        native_key(VK_UP);
        until!("floating Codex Up during zoom", text(&terminal).contains("> 1."));
        assert_eq!((terminal.fixture_cols(), terminal.fixture_rows()), floating_grid);
        wait!(160);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-float-zooming")}).await;
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = None;
            cx.notify();
        }).unwrap();
        until!("floating Codex zoom reached server", terminal.fixture_rows() > floating_grid.1
            && terminal.fixture_cols() > floating_grid.0 && text(&terminal).contains("> 1.")
            && server_window().zoomed_block_id.as_ref() == Some(agent_id));
        wait!(180);
        cx.background_executor().spawn(async move {capture(hwnd,"pty-codex-float-zoomed")}).await;
        view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx)).unwrap();
        wait!(90);
        native_key(VK_DOWN);
        until!("floating Codex Down during unzoom", text(&terminal).contains("> 2."));
        until!("floating Codex original grid restored", (terminal.fixture_cols(), terminal.fixture_rows())
            == floating_grid && text(&terminal).contains("> 2.") && server_window().zoomed_block_id.is_none());
        view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::MinimizeFloating,w,cx)).unwrap();
        wait!(480);
        assert_eq!(view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id).unwrap(), neighbor);
        target.click(capsule_x, capsule_y);
        until!("floating capsule restored Codex focus", view.update_in(cx, |v, _, _| {
            v.focused_pane().is_some_and(|p|p.id==terminal.id)
        }).unwrap());
        native_key(VK_UP);
        until!("restored Codex Up", text(&terminal).contains("> 1."));
        wait!(660);
        view.update_in(cx, |v, _, _| v.prefs.motion = Motion::Off).unwrap();
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-floating") }).await;
        eprintln!("TUI passed live floating Codex from {cols} to {} columns", terminal.fixture_cols());
        // Match PaneActions.newFloatingPane even when the current terminal
        // is already in a floating layer. Check the committed server tree.
        let config = server.dir.path().join("pane-creation.lua");
        std::fs::write(&config, r#"
            fugue.bind("ctrl+f8","pane.new_floating")
            fugue.bind("ctrl+f9","pane.resize",{direction="left",amount=10})
        "#).unwrap();
        let layer = crate::shortcuts::file::Layer::load(&config).unwrap();
        assert_eq!(layer.warning(),None);
        let saved = view.update_in(cx, |v, _, _| {
            std::mem::replace(&mut v.prefs.shortcuts, crate::shortcuts::Bindings::default().with_file(layer))
        }).unwrap();
        key(cx,"ctrl-f8");
        until!("new pane from Codex joined tiled layout",view.update_in(cx,|v,_,_|{
            let tab=v.active_session().unwrap().active_tab().unwrap();
            tab.layout.pane_ids().len()==2 && tab.floating.len()==1 &&
                tab.floating[0].layout.pane_ids()==vec![terminal.id] && tab.focused_pane!=neighbor
        }).unwrap());
        let created=view.update_in(cx,|v,_,_|v.focused_pane().unwrap()).unwrap();
        let created_id=created.block_id.as_ref().unwrap();
        until!("new pane server focus and layer", {
            let tab=server_window();
            tab.layout.block_ids().contains(created_id) && tab.focused_block_id==*created_id
                && tab.floating.len()==1 && tab.floating[0].layout.block_ids().len()==1
        });
        key(cx,"ctrl-f9");
        until!("keyboard ratio persisted to server",matches!(server_window().layout,
            fugue_protocol::LayoutNode::Split {ratio,..} if (ratio-0.4).abs()<0.0001));
        wait!(300);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-new-pane") }).await;
        view.update_in(cx, |v, w, cx| {
            let session=v.active_session_mut().unwrap();
            session.close_pane(created.id);
            session.active_tab_mut().unwrap().focus(terminal.id);
            v.execute_command(AppCommand::ToggleFloating,w,cx);
            v.active_session_mut().unwrap().close_pane(neighbor);
            cx.notify();
        }).unwrap();
        until!("Codex redrew after closing its neighbor", terminal.fixture_cols() >= old_cols
            && text(&terminal).contains("> 1."));
        key(cx,"ctrl-f8");
        until!("new floating terminal above tiled Codex", {
            let tab=server_window();
            tab.layout.block_ids().len()==1 && tab.floating.len()==1
                && tab.floating[0].layout.block_ids().contains(&tab.focused_block_id)
        });
        wait!(350);
        cx.background_executor().spawn(async move { capture(hwnd, "pty-codex-new-floating") }).await;
        view.update_in(cx, |v, _, cx| {
            v.prefs.shortcuts=saved;
            let session=v.active_session_mut().unwrap();
            let shell=session.focused_pane().unwrap().id;
            assert_ne!(shell,terminal.id);
            session.close_pane(shell);
            cx.notify();
        }).unwrap();
        wait!(270);
        native_key(VK_DOWN);
        until!("Codex regained input after new floating shell closed",text(&terminal).contains("> 2."));
        // Keep the Codex PTY attached while another tab owns keyboard focus.
        let (background,mut wire)=TerminalPane::fixture_focus();
        view.update_in(cx, |v,_,cx| {
            let s=v.active_session_mut().unwrap();
            assert_eq!(s.tabs.len(),1);
            s.panes.insert(background.id,background.clone());
            s.tabs.push(crate::model::TabModel::single(background.id));
            cx.notify();
        }).unwrap();
        key(cx,"ctrl-9");
        until!("last of two tabs has focus",view.update_in(cx,|v,_,_|v.focused_pane().unwrap().id==background.id).unwrap());
        wait!(220);
        key(cx,"ctrl-1");
        until!("Codex regained tab focus",view.update_in(cx,|v,_,_|v.focused_pane().unwrap().id==terminal.id).unwrap());
        wait!(270);
        native_key(VK_UP);
        until!("Codex redrew on Up after tab switching",text(&terminal).contains("> 1."));
        pane_motion_roundtrip::grid_requests(&background,&mut wire);
        view.update_in(cx,|v,_,cx|{
            let s=v.active_session_mut().unwrap();
            s.tabs.pop();
            s.panes.remove(&background.id);
            cx.notify();
        }).unwrap();
        let main=cx.window_handle();
        view.update_in(cx,|v,w,cx|{
            assert_eq!(v.active_session().unwrap().tabs.len(),1);
            v.execute_command(AppCommand::MoveTabToWindow,w,cx);
        }).unwrap();
        wait!(680);
        let moved=cx.update(|_,cx|cx.windows().into_iter().filter(|w|w.window_id()!=main.window_id()).find_map(|w|w.downcast::<FugueWorkspace>())).unwrap().expect("Missing Codex window");
        let moved_hwnd=moved.update(cx,|v,w,_|{
            assert_eq!(v.sessions.len(),1);
            assert_eq!(v.sessions[0].server_session_id.as_deref(),Some(probe.session_id.as_str()));
            assert!(Arc::ptr_eq(&v.focused_pane().unwrap(),&terminal));
            own_handle(w)
        }).unwrap();
        assert!(view.update_in(cx,|v,_,_|v.sessions.iter().all(|s|!s.panes.contains_key(&terminal.id))).unwrap());
        send_native_key(moved_hwnd,VK_DOWN);
        until!("Codex redraw and input in independent window", text(&terminal).contains("> 2."));
        wait!(280);
        cx.background_executor().spawn(async move {capture(moved_hwnd,"pty-codex-independent")}).await;
        gpui::AnyWindowHandle::from(moved).update(cx,|_,w,cx|w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-c").unwrap(),cx)).unwrap();
        until!("Codex Ctrl-C exit", exited(&probe.session_id));
        let _=moved.update(cx,|v,w,cx|v.execute_command(AppCommand::CloseWindow,w,cx));
        until!("independent Codex window closed", moved.update(cx,|_,_,_|()).is_err());
        assert!(client.is_connected());
        terminal.detach();
        client
            .call_rpc(
                "session.destroy",
                serde_json::json!({"session_id":probe.session_id}),
            )
            .unwrap();
        assert!(
            before.contains("> 1.") && after.contains("> 2.") && back.contains("> 1."),
            "Codex menu must follow Down and Up"
        );
    }
    view.update_in(cx, |v, _, cx| {
        v.active_session = old;
        v.sessions.retain(|s| s.id == old);
        cx.notify()
    })
    .unwrap();
    pane.detach();
    client
        .call_rpc(
            "session.destroy",
            serde_json::json!({"session_id":snap.session_id}),
        )
        .unwrap();
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    // Only stop the server created by this test.
    assert_eq!(
        client.fetch_info().unwrap().server_pid,
        server.process.as_ref().unwrap().id()
    );
    client
        .call_rpc("server.shutdown", serde_json::json!({}))
        .unwrap();
    drop(pane);
    client.disconnect();
    drop(client);
    // Use the same shutdown deadline as fugue-server stop. Windows may
    // still be draining ConPTY output after a hosted TUI has exited.
    let stopping = std::time::Instant::now();
    while stopping.elapsed() < Duration::from_secs(15) {
        if server
            .process
            .as_mut()
            .unwrap()
            .try_wait()
            .unwrap()
            .is_some()
        {
            server.process.take();
            eprintln!("Temporary TUI server exited after {:?}", stopping.elapsed());
            return;
        }
        wait!(100);
    }
    panic!(
        "The temporary TUI server did not shut down (pid file still present: {})",
        server.dir.path().join("server.pid").exists()
    );
}

/// Use two pipe connections so a second client's rename and reorder arrive
/// through the same event bridge as a user editing from a different window.
pub(super) async fn verify_session_headers(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use serde_json::json;
    let mut sandbox = Sandbox::new();
    let second = sandbox.start();
    let (first, events) = crate::remote::runtime()
        .block_on(FugueClient::connect_windows_pipe(&sandbox.pipe))
        .unwrap();
    let cwd = sandbox.dir.path().to_string_lossy();
    let a = first
        .create_session(Some("Primary"), Some(&cwd), 100, 30)
        .unwrap();
    let b = first
        .create_session(Some("Secondary"), Some(&cwd), 100, 30)
        .unwrap();
    let sessions = [&a, &b]
        .into_iter()
        .map(|snap| SessionModel::from_server_snapshot(snap, first.clone()).unwrap())
        .collect::<Vec<_>>();
    let (primary, secondary) = (sessions[0].id, sessions[1].id);
    view.update_in(cx, |v, w, cx| {
        forward_events(None, events, v.async_tx.clone(), Arc::downgrade(&first));
        v.sessions = sessions;
        v.active_session = primary;
        v.apply_session_menu(secondary, session_header::Command::Move(-1), w, cx);
        v.apply_session_menu(secondary, session_header::Command::Rename, w, cx);
        v.replace_text_in_range(None, "Review", w, cx);
        v.complete_session_name(true);
        cx.notify();
    })
    .unwrap();
    // Wait for both asynchronous requests to pass through the first pipe.
    first.fetch_state().unwrap();
    let state = second.fetch_state().unwrap();
    let saved = state
        .sessions
        .iter()
        .filter(|s| s.session_id == a.session_id || s.session_id == b.session_id)
        .map(|s| s.label.as_str())
        .collect::<Vec<_>>();
    second
        .call_rpc(
            "session.set_label",
            json!({"session_id":b.session_id,"label":"Review 回传"}),
        )
        .unwrap();
    second
        .call_rpc(
            "session.reorder",
            json!({"session_ids":[a.session_id,b.session_id]}),
        )
        .unwrap();
    let mut received = false;
    for _ in 0..60 {
        cx.background_executor()
            .timer(Duration::from_millis(40))
            .await;
        received = view
            .update_in(cx, |v, _, _| {
                v.sessions.first().is_some_and(|s| s.id == primary)
                    && v.sessions
                        .get(1)
                        .is_some_and(|s| s.id == secondary && s.name == "Review 回传")
                    && v.active_session == primary
            })
            .unwrap();
        if received {
            break;
        }
    }
    view.update_in(cx, |v, w, cx| {
        v.apply_session_menu(secondary, session_header::Command::NewTab, w, cx)
    })
    .unwrap();
    // NewTab queues both the RPC and the PTY attachment off the UI
    // thread. Wait for selection of the new window, then verify its exact
    // server identity through the independent connection.
    let mut created = None;
    for _ in 0..100 {
        cx.background_executor().timer(Duration::from_millis(40)).await;
        created = view.update_in(cx, |v, _, _| {
            let s = v.active_session()?;
            if s.id != secondary || s.tabs.len() != 2 {
                return None;
            }
            s.active_tab()?.server_window_id.clone()
                .filter(|id| id != &b.windows[0].window_id)
        }).unwrap();
        if created.is_some() {
            break;
        }
    }
    let created = created.expect("new tab selects its session and attaches the new terminal");
    let state2 = second.fetch_state().unwrap();
    assert!(state2.sessions.iter().find(|s| s.session_id == b.session_id)
        .is_some_and(|s| s.windows.len() == 2 && s.windows.iter().any(|w| w.window_id == created)),
        "independent client sees the same new window");
    // Submit a rename for a stale id. The temporary server must reject it
    // without losing the successful edit or changing keyboard selection.
    view.update_in(cx, |v, w, cx| {
        let stale = format!("session:{}", Uuid::new_v4());
        let real = v.sessions[1].server_session_id.replace(stale);
        v.apply_session_menu(secondary, session_header::Command::Rename, w, cx);
        v.replace_text_in_range(None, "Rejected", w, cx);
        v.complete_session_name(true);
        v.sessions[1].server_session_id = real;
        cx.notify();
    })
    .unwrap();
    let mut restored = false;
    for _ in 0..60 {
        cx.background_executor()
            .timer(Duration::from_millis(40))
            .await;
        restored = view
            .update_in(cx, |v, _, _| {
                v.sessions[1].name == "Review 回传"
                    && v.active_session == secondary
                    && v.status_toast.is_some()
            })
            .unwrap();
        if restored {
            break;
        }
    }
    // A background tab and a one-tab session both close over the first
    // pipe. Observe the committed server state through an independent pipe.
    let survivor = view.update_in(cx,|v,w,cx|{
        let keep=v.focused_pane().unwrap();
        let old=v.active_session().unwrap().tabs.iter().find(|t|t.id!=v.active_session().unwrap().selected_tab).unwrap().id;
        let other=v.sessions.iter().find(|s|s.id==primary).unwrap().selected_tab;
        for tab in [old,other]{
            v.request_close(CloseScope::Tab(tab),w,cx);
            if v.close_prompt.is_some(){v.confirm_close(w,cx);}
            assert_eq!(v.active_session,secondary);
            assert_eq!(v.focused_pane().unwrap().id,keep.id);
        }
        keep
    }).unwrap();
    first.fetch_state().unwrap();
    let remaining=second.fetch_state().unwrap();
    assert!(!remaining.sessions.iter().any(|s|s.session_id==a.session_id));
    assert!(remaining.sessions.iter().find(|s|s.session_id==b.session_id).is_some_and(|s|s.windows.len()==1));
    survivor.write_input(b"echo keep-tab-$((6*7))\r");
    let mut live=false;
    for _ in 0..60{
        cx.background_executor().timer(Duration::from_millis(70)).await;
        if survivor.search("keep-tab-42").total()>0{live=true;break;}
    }
    assert!(live,"surviving terminal accepts input after both background closes");
    eprintln!("Two pipes verified tab close, empty session removal and surviving live PTY");
    view.update_in(cx, |v, _, _| {
        v.status_toast = None;
        for s in &mut v.sessions {
            s.detach_all();
        }
    })
    .unwrap();
    first.destroy_session(&b.session_id);
    sandbox.stop();
    assert_eq!(saved, ["Review", "Primary"]);
    assert!(
        received,
        "server session order and Unicode label should arrive on the primary connection"
    );
    assert!(
        restored,
        "a rejected rename should restore the previous label"
    );
    eprintln!("Session labels, order and tab creation verified over two named pipes");
}
