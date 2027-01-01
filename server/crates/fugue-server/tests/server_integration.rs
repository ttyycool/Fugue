use fugue_protocol::{
    Frame, FrameKind, RpcRequest, RpcResponse, ServerStateSnapshot, SnapshotBeginPayload,
    SnapshotFormat, SubscribeBlockPayload,
};
use fugue_server::legacy_control::serve_legacy_control;
use fugue_server::transport::{build_http_router, serve_local_ipc};
use fugue_server::ServerState;
use fugue_vt::HeadlessTerminal;
use futures_util::{SinkExt, StreamExt};
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio_tungstenite::tungstenite::Message;

#[cfg(unix)]
async fn connect_local_ipc(path: &Path) -> tokio::net::UnixStream {
    tokio::net::UnixStream::connect(path).await.unwrap()
}

#[cfg(windows)]
async fn connect_local_ipc(path: &Path) -> tokio::net::windows::named_pipe::NamedPipeClient {
    use tokio::net::windows::named_pipe::ClientOptions;
    let s = path.to_string_lossy().into_owned();
    for _ in 0..50 {
        match ClientOptions::new().open(&s) {
            Ok(c) => return c,
            Err(_) => tokio::time::sleep(std::time::Duration::from_millis(20)).await,
        }
    }
    ClientOptions::new().open(&s).unwrap()
}

async fn rpc_local<R, W>(
    reader: &mut R,
    writer: &mut W,
    id: &str,
    method: &str,
    params: serde_json::Value,
) -> RpcResponse
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let req = Frame::json(
        FrameKind::RpcRequest,
        0,
        &RpcRequest {
            id: id.to_string(),
            method: method.to_string(),
            params,
        },
    )
    .unwrap();
    req.write_to(writer).await.unwrap();
    loop {
        let frame = Frame::read_from(reader).await.unwrap().unwrap();
        if frame.kind == FrameKind::RpcResponse {
            let resp: RpcResponse = serde_json::from_slice(&frame.payload).unwrap();
            if resp.id == id {
                return resp;
            }
        }
    }
}

#[tokio::test]
async fn uds_detach_reattach_ghostsnp_and_ws_mobile_client_and_legacy_cli() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = if cfg!(unix) {
        // Keep Unix socket paths under macOS's 104-byte SUN_LEN limit
        PathBuf::from(format!("/tmp/fg-t-{short_id}"))
    } else {
        std::env::temp_dir().join(format!("fg-t-{short_id}"))
    };
    std::fs::create_dir_all(&temp).unwrap();
    let ipc_path = if cfg!(windows) {
        PathBuf::from(format!(r"\\.\pipe\fugue-test-{short_id}-server"))
    } else {
        temp.join("server.sock")
    };
    let ctrl_path = if cfg!(windows) {
        PathBuf::from(format!(r"\\.\pipe\fugue-test-{short_id}-control"))
    } else {
        temp.join("control.sock")
    };
    let test_cwd = temp.to_string_lossy().into_owned();
    let test_shell: Vec<&str> = if cfg!(windows) {
        vec!["cmd.exe"]
    } else {
        vec!["/bin/sh"]
    };

    let state = ServerState::new(temp.clone(), None);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let http_addr = listener.local_addr().unwrap();
    let http_base = format!("http://{http_addr}");
    state.set_endpoints(
        Some(ipc_path.to_string_lossy().into_owned()),
        Some(ctrl_path.to_string_lossy().into_owned()),
        Some(http_base.clone()),
    );
    state.feishu().set_http_listener(http_base.clone(), http_addr.port());
    let router = build_http_router(Arc::clone(&state));
    let http_task = tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });

    let ipc_state = Arc::clone(&state);
    let ipc_path_clone = ipc_path.clone();
    let uds_task = tokio::spawn(async move {
        let _ = serve_local_ipc(ipc_state, &ipc_path_clone).await;
    });

    let ctrl_state = Arc::clone(&state);
    let ctrl_path_clone = ctrl_path.clone();
    let ctrl_task = tokio::spawn(async move {
        let _ = serve_legacy_control(ctrl_state, &ctrl_path_clone).await;
    });

    // Wait for local IPC endpoints to bind
    for _ in 0..50 {
        if cfg!(windows) || (ipc_path.exists() && ctrl_path.exists()) {
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }

    // --- 1. Client A connects over local IPC, creates a session, sends a command, and DETACHES ---
    let block_id = {
        let stream = connect_local_ipc(&ipc_path).await;
        let (mut rx, mut tx) = tokio::io::split(stream);

        let resp = rpc_local(
            &mut rx,
            &mut tx,
            "1",
            "session.create",
            json!({
                "label": "persist-demo",
                "cwd": test_cwd,
                "command": test_shell,
                "cols": 80,
                "rows": 24
            }),
        )
        .await;
        assert!(resp.ok, "session.create failed: {:?}", resp.error);
        let session = resp.result.unwrap();
        let block_id = session["windows"][0]["blocks"][0]["block_id"]
            .as_str()
            .unwrap()
            .to_string();

        // Subscribe to block and write a command
        let sub = Frame::json(
            FrameKind::SubscribeBlock,
            0,
            &SubscribeBlockPayload {
                block_id: block_id.clone(),
                stream_id: 1,
                format: SnapshotFormat::Ghostsnp,
            },
        )
        .unwrap();
        sub.write_to(&mut tx).await.unwrap();

        // Drain SnapshotReady
        loop {
            let f = Frame::read_from(&mut rx).await.unwrap().unwrap();
            if f.kind == FrameKind::SnapshotReady && f.stream_id == 1 {
                break;
            }
        }

        // Send command via PtyInput binary frame
        let cmd_bytes: &[u8] = if cfg!(windows) {
            b"echo DETACH_SURVIVED_42\r\n"
        } else {
            b"echo DETACH_SURVIVED_42\n"
        };
        Frame::new(FrameKind::PtyInput, 1, cmd_bytes)
            .write_to(&mut tx)
            .await
            .unwrap();

        // Wait until live PtyOutput echoes DETACH_SURVIVED_42
        let mut live = String::new();
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Ok(Some(f))) =
                tokio::time::timeout(std::time::Duration::from_millis(200), Frame::read_from(&mut rx))
                    .await
            {
                if let Some((_seq, bytes)) = f.unpack_pty_output() {
                    live.push_str(&String::from_utf8_lossy(bytes));
                    if live.contains("DETACH_SURVIVED_42") {
                        break;
                    }
                }
            }
        }
        assert!(live.contains("DETACH_SURVIVED_42"), "live output: {live:?}");
        block_id
        // Client A disconnects here (drop stream) -> shell MUST survive!
    };

    // --- 2. Client B connects fresh over local IPC, reattaches, decodes GHOSTSNP snapshot ---
    {
        let stream = connect_local_ipc(&ipc_path).await;
        let (mut rx, mut tx) = tokio::io::split(stream);

        let sub = Frame::json(
            FrameKind::SubscribeBlock,
            0,
            &SubscribeBlockPayload {
                block_id: block_id.clone(),
                stream_id: 9,
                format: SnapshotFormat::Ghostsnp,
            },
        )
        .unwrap();
        sub.write_to(&mut tx).await.unwrap();

        let mut snap_bytes = Vec::new();
        let mut begin_info: Option<SnapshotBeginPayload> = None;
        loop {
            let f = Frame::read_from(&mut rx).await.unwrap().unwrap();
            match f.kind {
                FrameKind::SnapshotBegin if f.stream_id == 9 => {
                    begin_info = Some(serde_json::from_slice(&f.payload).unwrap());
                }
                FrameKind::SnapshotChunk if f.stream_id == 9 => {
                    snap_bytes.extend_from_slice(&f.payload);
                }
                FrameKind::SnapshotReady if f.stream_id == 9 => break,
                _ => {}
            }
        }
        assert!(begin_info.is_some());
        assert_eq!(snap_bytes.len(), begin_info.unwrap().total_bytes);
        let restored = HeadlessTerminal::decode_snapshot(&snap_bytes).unwrap();
        let plain = restored.format_plain(true, false).unwrap();
        assert!(
            plain.contains("DETACH_SURVIVED_42"),
            "snapshot missing output: {plain:?}"
        );
    }

    // --- 3. Client C connects over WebSocket /v1/ws (mobile/remote client path) ---
    {
        let ws_url = format!("ws://{http_addr}/v1/ws");
        let (mut ws, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();

        // Query state over WS
        let state_req = Frame::json(
            FrameKind::RpcRequest,
            0,
            &RpcRequest {
                id: "ws-1".to_string(),
                method: "server.state".to_string(),
                params: json!({}),
            },
        )
        .unwrap();
        ws.send(Message::Binary(state_req.encode().unwrap()))
            .await
            .unwrap();
        let mut got_state = false;
        while let Some(Ok(Message::Binary(raw))) = ws.next().await {
            let f = Frame::decode(&raw).unwrap();
            if f.kind == FrameKind::RpcResponse {
                let resp: RpcResponse = serde_json::from_slice(&f.payload).unwrap();
                assert!(resp.ok);
                let snap: ServerStateSnapshot = serde_json::from_value(resp.result.unwrap()).unwrap();
                assert_eq!(snap.sessions.len(), 1);
                got_state = true;
                break;
            }
        }
        assert!(got_state);

        // Subscribe over WS with VT snapshot format (thin/mobile client option)
        let sub = Frame::json(
            FrameKind::SubscribeBlock,
            0,
            &SubscribeBlockPayload {
                block_id: block_id.clone(),
                stream_id: 3,
                format: SnapshotFormat::Vt,
            },
        )
        .unwrap();
        ws.send(Message::Binary(sub.encode().unwrap()))
            .await
            .unwrap();

        let mut vt_bytes = Vec::new();
        while let Some(Ok(Message::Binary(raw))) = ws.next().await {
            let f = Frame::decode(&raw).unwrap();
            match f.kind {
                FrameKind::SnapshotChunk if f.stream_id == 3 => vt_bytes.extend_from_slice(&f.payload),
                FrameKind::SnapshotReady if f.stream_id == 3 => break,
                _ => {}
            }
        }
        assert!(
            String::from_utf8_lossy(&vt_bytes).contains("DETACH_SURVIVED_42"),
            "WS VT snapshot missing text"
        );
        // Palette entries no program set stay out, so the client paints them with its own theme
        // (libghostty's default colour 7 is c5/c8/c6).
        assert!(
            !String::from_utf8_lossy(&vt_bytes).contains("\x1b]4;7;rgb:c5/c8/c6"),
            "WS VT snapshot carries libghostty's default palette"
        );
    }

    // --- 4. Legacy CLI control socket works with zero GUI ---
    {
        let mut ctrl = connect_local_ipc(&ctrl_path).await;
        ctrl.write_all(
            format!("{{\"op\":\"capture\",\"block\":\"{block_id}\"}}\n").as_bytes(),
        )
        .await
        .unwrap();
        let mut line = String::new();
        BufReader::new(&mut ctrl).read_line(&mut line).await.unwrap();
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["ok"], true);
        assert!(v["text"]
            .as_str()
            .unwrap()
            .contains("DETACH_SURVIVED_42"));
    }

    // --- 5. Server-hosted Feishu Web Terminal ticket + HTTP page + live WS stream ---
    {
        let link = state
            .feishu()
            .create_web_link(&block_id, true, false, &http_base)
            .unwrap();
        assert!(link.url.starts_with(&http_base));
        let page_id = fugue_web::web_terminal::page_id(&block_id);
        assert!(link.url.contains(&format!("/s/{page_id}?ticket=")), "{}", link.url);
        let client = reqwest::Client::new();
        let resp = client.get(&link.url).send().await.unwrap();
        assert_eq!(resp.status(), 200);
        let set_cookie = resp
            .headers()
            .get("set-cookie")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        assert!(set_cookie.contains("fugue_wt="), "cookie: {set_cookie}");
        let html = resp.text().await.unwrap();
        assert!(!html.contains("cdn.jsdelivr"), "the page loads its assets from the server");
        assert!(html.contains("/_assets/xterm.min.js"));
        assert!(html.contains("var NAV=\"\""), "a single-terminal link gets no pane picker");
        // The ticket opens once.
        assert_eq!(client.get(&link.url).send().await.unwrap().status(), 403);

        // Extract session token from cookie and open the page's WebSocket (on its own URL).
        let token = set_cookie
            .split("fugue_wt=")
            .nth(1)
            .unwrap()
            .split(';')
            .next()
            .unwrap();
        let wt_ws_url = format!("ws://{http_addr}/s/{page_id}/?token={token}");
        let (mut wt_ws, _) = tokio_tungstenite::connect_async(&wt_ws_url).await.unwrap();
        let mut texts = Vec::new();
        let vt = loop {
            match wt_ws.next().await.unwrap().unwrap() {
                Message::Text(t) => texts.push(t.to_string()),
                Message::Binary(vt) => break vt,
                _ => {}
            }
        };
        assert_eq!(texts[0], r#"{"botmux":"terminal.write","write":true}"#);
        assert!(texts.iter().any(|t| t.contains("grid_")), "{texts:?}");
        assert!(
            String::from_utf8_lossy(&vt).contains("DETACH_SURVIVED_42"),
            "Web terminal initial VT missing prior output"
        );

        // A link to one terminal does not open the rest of the workspace.
        let nav = client
            .get(format!("{http_base}/s/{page_id}/nav"))
            .header("X-Fugue-Token", token)
            .send()
            .await
            .unwrap();
        assert_eq!(nav.status(), 403, "a single-terminal link must not list the sessions");
        let new_tab = client
            .post(format!("{http_base}/s/{page_id}/nav"))
            .header("X-Fugue-Token", token)
            .json(&json!({ "action": "newTab" }))
            .send()
            .await
            .unwrap();
        assert_eq!(new_tab.status(), 403, "a single-terminal link must not start tabs");

        // Another site cannot open the terminal with the visitor's session.
        use tokio_tungstenite::tungstenite::client::IntoClientRequest;
        let mut foreign = wt_ws_url.clone().into_client_request().unwrap();
        foreign
            .headers_mut()
            .insert("Origin", "https://evil.example".parse().unwrap());
        let refused = tokio_tungstenite::connect_async(foreign).await;
        assert!(refused.is_err(), "a cross-site WebSocket must be refused");

        // The owner's workspace link does, from a page of the same origin.
        let owner_link = state
            .feishu()
            .create_web_link(&block_id, true, true, &http_base)
            .unwrap();
        let owner_page = client.get(&owner_link.url).send().await.unwrap();
        let owner_cookie = owner_page
            .headers()
            .get("set-cookie")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        let owner_token = owner_cookie.split("fugue_wt=").nth(1).unwrap().split(';').next().unwrap().to_string();
        let listed = client
            .get(format!("{http_base}/s/{page_id}/nav"))
            .header("X-Fugue-Token", owner_token.as_str())
            .header("Origin", http_base.clone())
            .send()
            .await
            .unwrap();
        assert_eq!(listed.status(), 200);
        let tree: serde_json::Value = listed.json().await.unwrap();
        assert_eq!(tree["tree"]["current"]["pane"], page_id.as_str());
    }

    // --- 6. The pairing link (/mobile) + Token Auth on /v1/state and /v1/ws ---
    {
        state.set_auth_token(Some("secret-mobile-tok".to_string()));
        let client = reqwest::Client::new();
        assert_eq!(
            client
                .get(format!("{http_base}/v1/state"))
                .send()
                .await
                .unwrap()
                .status(),
            401
        );
        assert_eq!(
            client
                .get(format!("{http_base}/mobile"))
                .send()
                .await
                .unwrap()
                .status(),
            401
        );
        let ok_state = client
            .get(format!("{http_base}/v1/state"))
            .header("Authorization", "Bearer secret-mobile-tok")
            .send()
            .await
            .unwrap();
        assert_eq!(ok_state.status(), 200);

        // It opens the Web Shell's page, here with Web Shell off, directly and through the relay;
        // the token stays out of the address it lands on.
        assert!(!state.feishu().web_terminal().web_shell_state().enabled);
        let browser = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap();
        for prefix in ["", "/t/win-demo123456"] {
            let wrong = browser.get(format!("{http_base}{prefix}/mobile?token=wrong")).send().await.unwrap();
            assert_eq!((wrong.status().as_u16(), wrong.headers().get("set-cookie")), (401, None));
            let opened = browser.get(format!("{http_base}{prefix}/mobile?token=secret-mobile-tok")).send().await.unwrap();
            assert_eq!(opened.status(), 302);
            let header = |name: &str| opened.headers()[name].to_str().unwrap().to_string();
            let (location, cookie) = (header("location"), header("set-cookie"));
            assert!(location.starts_with(&format!("{prefix}/s/")) && !location.contains("token"), "{location}");
            let path = if prefix.is_empty() { "/" } else { prefix };
            assert!(cookie.contains(&format!("; Path={path};")) && cookie.contains("HttpOnly"), "{cookie}");
            let session = cookie.split(';').next().unwrap();
            for page in [location.as_str(), &format!("{prefix}/mobile"), &format!("{prefix}/w")] {
                let resp = browser.get(format!("{http_base}{page}")).header("Cookie", session).send().await.unwrap();
                assert_eq!(resp.status(), 200, "{page}");
                let html = resp.text().await.unwrap();
                assert!(html.contains("var __TREE__={") && html.contains("/_assets/"), "{page}");
            }
        }

        // --- 7. Relayed prefix routes (/t/<tunnelId>/healthz, /v1/state, /v1/ws) ---
        let relay_health = client
            .get(format!("{http_base}/t/win-demo123456/healthz"))
            .send()
            .await
            .unwrap();
        assert_eq!(relay_health.status(), 200);
        let relay_state_unauth = client
            .get(format!("{http_base}/t/win-demo123456/v1/state"))
            .send()
            .await
            .unwrap();
        assert_eq!(relay_state_unauth.status(), 401);
        let relay_state_ok = client
            .get(format!("{http_base}/t/win-demo123456/v1/state?token=secret-mobile-tok"))
            .send()
            .await
            .unwrap();
        assert_eq!(relay_state_ok.status(), 200);

        let relay_ws_url = format!("ws://{http_addr}/t/win-demo123456/v1/ws?token=secret-mobile-tok");
        let (mut rws, _) = tokio_tungstenite::connect_async(&relay_ws_url).await.unwrap();
        let ping_req = Frame::json(
            FrameKind::RpcRequest,
            0,
            &RpcRequest {
                id: "relay-ping-1".to_string(),
                method: "server.ping".to_string(),
                params: serde_json::json!({}),
            },
        )
        .unwrap();
        rws.send(Message::Binary(ping_req.encode().unwrap().into())).await.unwrap();
        let mut got_pong = false;
        while let Some(Ok(msg)) = rws.next().await {
            if let Message::Binary(data) = msg {
                let f = Frame::decode(&data).unwrap();
                if f.kind == FrameKind::RpcResponse {
                    let resp: RpcResponse = serde_json::from_slice(&f.payload).unwrap();
                    if resp.id == "relay-ping-1" {
                        assert!(resp.ok);
                        got_pong = true;
                        break;
                    }
                }
            }
        }
        assert!(got_pong, "relayed /t/<tid>/v1/ws did not reply to server.ping");
        state.set_auth_token(None);
    }

    uds_task.abort();
    ctrl_task.abort();
    http_task.abort();
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&temp);
}
