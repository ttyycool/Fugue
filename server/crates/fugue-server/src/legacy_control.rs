use crate::feishu_routes::NewRequestRoute;
use crate::state::{normalize_id, ServerState, SERVER_VERSION};
use fugue_feishu::bridge::proactive::CliFailure;
use serde::Deserialize;
use serde_json::{json, Value};
use std::path::Path;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tracing::{debug, info};

#[derive(Debug, Deserialize)]
struct LegacyRequest {
    op: String,
    block: Option<String>,
    target: Option<String>,
    session: Option<String>,
    window: Option<String>,
    #[allow(dead_code)]
    index: Option<i64>,
    text: Option<String>,
    label: Option<String>,
    command: Option<Vec<String>>,
    cwd: Option<String>,
    direction: Option<String>,
    ratio: Option<i64>,
    enabled: Option<bool>,
    focus: Option<bool>,
    method: Option<String>,
    args: Option<Value>,
    scope: Option<String>,
    action: Option<String>,
}

/// Compatibility listener speaking the existing newline-delimited JSON protocol used by
/// the `fugue` CLI (`ls`, `new`, `run`, `split`, `capture`, `send`, `kill`, `events`, `call`).
#[cfg(unix)]
pub async fn serve_legacy_control(state: Arc<ServerState>, socket_path: &Path) -> anyhow::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    use tokio::net::UnixListener;

    if let Some(parent) = socket_path.parent() {
        std::fs::create_dir_all(parent)?;
        let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
    }
    if socket_path.exists() {
        let _ = std::fs::remove_file(socket_path);
    }
    let listener = UnixListener::bind(socket_path)?;
    let _ = std::fs::set_permissions(socket_path, std::fs::Permissions::from_mode(0o600));
    info!(path = %socket_path.display(), "fugue-server legacy control socket listening");

    loop {
        let (stream, _) = listener.accept().await?;
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let (reader, writer) = stream.into_split();
            handle_legacy_stream(state, reader, writer).await;
        });
    }
}

#[cfg(windows)]
pub async fn serve_legacy_control(state: Arc<ServerState>, endpoint: &Path) -> anyhow::Result<()> {
    let pipe_name = endpoint.to_string_lossy().into_owned();
    let pipe_path = if pipe_name.starts_with(r"\\.\pipe\") {
        pipe_name
    } else {
        let user = std::env::var("USERNAME").unwrap_or_else(|_| "user".to_string());
        format!(r"\\.\pipe\fugue-{user}-control")
    };
    info!(pipe = %pipe_path, "fugue-server Windows control Named Pipe listening");

    let mut server = crate::transport::open_local_pipe(&pipe_path, true).await?;
    loop {
        let accepted = server.connect().await;
        let connected = server;
        server = crate::transport::open_local_pipe(&pipe_path, false).await?;
        if let Err(err) = accepted {
            // A client may close its handle before ConnectNamedPipe completes.
            if matches!(err.raw_os_error(), Some(109 | 232 | 233)) {
                continue;
            }
            return Err(err.into());
        }
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let (reader, writer) = tokio::io::split(connected);
            handle_legacy_stream(state, reader, writer).await;
        });
    }
}

async fn handle_legacy_stream<R, W>(state: Arc<ServerState>, reader: R, mut writer: W)
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut lines = BufReader::new(reader).lines();
    let Ok(Some(line)) = lines.next_line().await else {
        return;
    };
    let req: LegacyRequest = match serde_json::from_str(&line) {
        Ok(r) => r,
        Err(err) => {
            let _ = write_json_line(
                &mut writer,
                &json!({ "ok": false, "protocol": 1, "error": format!("Invalid request: {err}") }),
            )
            .await;
            return;
        }
    };

    if req.op == "events" {
        let scope = req.scope.as_deref().unwrap_or("server");
        let _ = write_json_line(
            &mut writer,
            &json!({ "ok": true, "protocol": 1, "scope": scope }),
        )
        .await;
        let mut rx = state.subscribe_events();
        while let Ok(ev) = rx.recv().await {
            if let Some(ref filter_sid) = req.session {
                let norm = normalize_id(filter_sid, "session");
                if ev.session_id.as_deref() != Some(norm.as_str()) {
                    continue;
                }
            }
            let payload = serde_json::to_value(&ev).unwrap_or(Value::Null);
            if write_json_line(&mut writer, &payload).await.is_err() {
                break;
            }
        }
        return;
    }

    // `fugue feishu …`: the server's Feishu bridge answers (`feishu_cli`).
    if req.op == "feishu" {
        let response = crate::feishu_cli::legacy_reply(&state, req.action.as_deref(), req.args.as_ref(), req.block.as_deref()).await;
        if let Err(err) = write_json_line(&mut writer, &response).await {
            debug!(error = %err, "failed to write legacy control reply");
        }
        return;
    }

    // `fugue window new --feishu-chat`: the group is checked with Feishu before the tab opens.
    if request_waits_on_feishu(&req) {
        let response = match routed_new(&state, req).await {
            Ok(mut reply) => {
                reply["ok"] = json!(true);
                reply["protocol"] = json!(1);
                reply
            }
            Err(failure) => {
                let mut reply = failure.reply();
                reply["protocol"] = json!(1);
                reply
            }
        };
        if let Err(err) = write_json_line(&mut writer, &response).await {
            debug!(error = %err, "failed to write legacy control reply");
        }
        return;
    }

    // `fugue call feishu.route.set …`: the routing methods that ask Feishu (`feishu_routes`).
    if req.op == "call" && req.method.as_deref().is_some_and(crate::feishu_routes::waits_on_feishu) {
        let method = req.method.clone().unwrap_or_default();
        let params = req.args.clone().unwrap_or_else(|| json!({}));
        let response = match crate::feishu_routes::rpc(&state, &method, &params).await {
            Ok(result) => {
                crate::settings_events::after_rpc(&state, &method, &params);
                json!({ "ok": true, "protocol": 1, "result": result })
            }
            Err(err) => json!({ "ok": false, "protocol": 1, "error": err.to_string() }),
        };
        if let Err(err) = write_json_line(&mut writer, &response).await {
            debug!(error = %err, "failed to write legacy control reply");
        }
        return;
    }

    // It may read folders and wait for them: off the async workers, as on the server's own socket.
    let handled = tokio::task::spawn_blocking(move || handle_legacy_op(&state, req))
        .await
        .unwrap_or_else(|err| Err(anyhow::anyhow!("control worker failed: {err}")));
    let response = match handled {
        Ok(mut obj) => {
            if let Some(map) = obj.as_object_mut() {
                map.insert("ok".to_string(), json!(true));
                map.insert("protocol".to_string(), json!(1));
            }
            obj
        }
        Err(err) => json!({
            "ok": false,
            "protocol": 1,
            "error": err.to_string(),
        }),
    };
    if let Err(err) = write_json_line(&mut writer, &response).await {
        debug!(error = %err, "failed to write legacy control reply");
    }
}

async fn write_json_line<W: AsyncWriteExt + Unpin>(writer: &mut W, value: &Value) -> std::io::Result<()> {
    let mut bytes = serde_json::to_vec(value).unwrap_or_default();
    bytes.push(b'\n');
    writer.write_all(&bytes).await?;
    writer.flush().await
}

fn resolve_target_block(state: &ServerState, req: &LegacyRequest) -> anyhow::Result<String> {
    if let Some(ref b) = req.block {
        let norm = normalize_id(b, "block");
        if state.get_block(&norm).is_some() {
            return Ok(norm);
        }
        return Err(anyhow::anyhow!("The terminal is no longer available"));
    }
    let snap = state.snapshot();
    for s in &snap.sessions {
        if let Some(ref sid) = req.session {
            if s.session_id != normalize_id(sid, "session") {
                continue;
            }
        }
        for w in &s.windows {
            if let Some(ref wid) = req.window {
                if w.window_id != normalize_id(wid, "window") {
                    continue;
                }
            }
            if s.active_window_id.as_deref() == Some(w.window_id.as_str()) || req.window.is_some()
            {
                return Ok(w.focused_block_id.clone());
            }
        }
        if let Some(w) = s.windows.first() {
            return Ok(w.focused_block_id.clone());
        }
    }
    Err(anyhow::anyhow!("No matching live terminal"))
}

/// Runs one `fugue` CLI op request (the JSON line the CLI writes to the control socket) and
/// returns its reply without the `ok`/`protocol` envelope. Serves the `control` RPC, which lets
/// `fugue --host NAME …` reach this server over its WebSocket. `events` streams and is refused.
pub fn run_request(state: &Arc<ServerState>, request: Value) -> anyhow::Result<Value> {
    let req: LegacyRequest = serde_json::from_value(request)
        .map_err(|err| anyhow::anyhow!("Invalid request: {err}"))?;
    if req.op == "events" {
        return Err(anyhow::anyhow!("events cannot be streamed over the control call"));
    }
    handle_legacy_op(state, req)
}

/// Whether a `control` request (`{"request": {...}}`) waits on Feishu and so must be run with
/// `run_request_waiting`: a `new` that names a Feishu group.
pub fn control_waits_on_feishu(params: &Value) -> bool {
    params
        .get("request")
        .and_then(|request| serde_json::from_value::<LegacyRequest>(request.clone()).ok())
        .is_some_and(|req| request_waits_on_feishu(&req))
}

/// `run_request` for a request that waits on Feishu (`control_waits_on_feishu`).
pub async fn run_request_waiting(state: &Arc<ServerState>, request: Value) -> anyhow::Result<Value> {
    let req: LegacyRequest = serde_json::from_value(request)
        .map_err(|err| anyhow::anyhow!("Invalid request: {err}"))?;
    if !request_waits_on_feishu(&req) {
        let state = Arc::clone(state);
        return tokio::task::spawn_blocking(move || handle_legacy_op(&state, req)).await?;
    }
    routed_new(state, req).await.map_err(|failure| anyhow::anyhow!("{}", failure.message))
}

/// `waitsForFeishu` of a `new`: its `args` name a Feishu group (`feishu_chat_id`).
fn request_waits_on_feishu(req: &LegacyRequest) -> bool {
    req.op == "new" && matches!(NewRequestRoute::from_args(req.args.as_ref()), Ok(NewRequestRoute::Chat(_)))
}

/// A `new` with a Feishu group: checked, opened, routed (`feishu_routes::routed_new`).
async fn routed_new(state: &Arc<ServerState>, req: LegacyRequest) -> Result<Value, CliFailure> {
    let NewRequestRoute::Chat(chat_id) =
        NewRequestRoute::from_args(req.args.as_ref()).map_err(|err| CliFailure::new(err.to_string(), "bad_request"))?
    else {
        return Err(CliFailure::new("new needs a feishu_chat_id to route its tab", "bad_request"));
    };
    let opener = Arc::clone(state);
    crate::feishu_routes::routed_new(state, &chat_id, move || {
        opener.new_window(req.session.as_deref(), req.label, req.cwd, req.command, req.focus.unwrap_or(true), 80, 24)
    })
    .await
}

fn handle_legacy_op(state: &Arc<ServerState>, req: LegacyRequest) -> anyhow::Result<Value> {
    match req.op.as_str() {
        "version" => Ok(json!({
            "app_pid": std::process::id(),
            "server_pid": std::process::id(),
            "version": SERVER_VERSION,
            "build": "rust-server",
        })),
        "list" | "inspect" => {
            let mut sessions = state.snapshot().sessions;
            if let Some(ref sid) = req.session {
                let norm = normalize_id(sid, "session");
                sessions.retain(|s| s.session_id == norm);
            }
            if req.op == "inspect" && sessions.is_empty() {
                return Err(anyhow::anyhow!("No matching live session"));
            }
            Ok(json!({ "sessions": sessions }))
        }
        "whoami" => {
            let mut out = json!({
                "app_pid": std::process::id(),
                "session_id": Value::Null,
                "window_id": Value::Null,
                "block_id": Value::Null,
            });
            if let Ok(bid) = resolve_target_block(state, &req) {
                if let Some(block) = state.get_block(&bid) {
                    let s = block.snapshot();
                    out = json!({
                        "app_pid": std::process::id(),
                        "window_label": state.window_label(&s.window_id),
                        "session_id": s.session_id,
                        "window_id": s.window_id,
                        "block_id": s.block_id,
                        "title": s.title,
                        "cwd": s.cwd,
                        "starting": s.starting,
                        "exited": s.exited,
                    });
                }
            }
            Ok(out)
        }
        "block-inspect" => {
            let bid = resolve_target_block(state, &req)?;
            let block = state
                .get_block(&bid)
                .ok_or_else(|| anyhow::anyhow!("block not found"))?;
            Ok(serde_json::to_value(block.snapshot())?)
        }
        "capture" => {
            let bid = resolve_target_block(state, &req)?;
            let block = state
                .get_block(&bid)
                .ok_or_else(|| anyhow::anyhow!("block not found"))?;
            let text = block.format_plain(false, false)?;
            let snap = block.snapshot();
            Ok(json!({
                "block_id": snap.block_id,
                "window_id": snap.window_id,
                "session_id": snap.session_id,
                "text": text,
                "truncated": false,
            }))
        }
        "send" => {
            let bid = resolve_target_block(state, &req)?;
            let text = req.text.unwrap_or_default();
            let block = state
                .get_block(&bid)
                .ok_or_else(|| anyhow::anyhow!("block not found"))?;
            if !text.is_empty() {
                // Align with Ghostty's `input text`: encode with `ghostty_paste_encode` for the
                // terminal's current DEC mode 2004 state and queue to the PTY without blocking.
                let encoded = block.encode_paste(text.as_bytes());
                block.write_user_input(state, &encoded)?;
            }
            Ok(json!({ "block_id": bid, "written": text.len() }))
        }
        "send-key" => {
            let bid = resolve_target_block(state, &req)?;
            let key = req.text.unwrap_or_default().to_lowercase();
            let seq: &[u8] = match key.as_str() {
                "enter" | "return" => b"\r",
                "tab" => b"\t",
                "escape" | "esc" => b"\x1b",
                "backspace" => b"\x7f",
                "space" => b" ",
                "up" => b"\x1b[A",
                "down" => b"\x1b[B",
                "right" => b"\x1b[C",
                "left" => b"\x1b[D",
                "ctrl+c" => b"\x03",
                "ctrl+d" => b"\x04",
                "ctrl+z" => b"\x1a",
                "ctrl+l" => b"\x0c",
                other => other.as_bytes(),
            };
            let block = state
                .get_block(&bid)
                .ok_or_else(|| anyhow::anyhow!("block not found"))?;
            block.write_user_input(state, seq)?;
            Ok(json!({ "block_id": bid }))
        }
        // The tab inherits its session's default Feishu group unless `args` opt out
        // (`no_feishu_route`); the reply then carries the route as `feishu`.
        "new" => {
            let route = NewRequestRoute::from_args(req.args.as_ref())?;
            if matches!(route, NewRequestRoute::Chat(_)) {
                // Checking the group waits on Feishu: `routed_new`, on the async path.
                return Err(anyhow::anyhow!("--feishu-chat is not available on this connection"));
            }
            let block = state.new_window(
                req.session.as_deref(),
                req.label,
                req.cwd,
                req.command,
                req.focus.unwrap_or(true),
                80,
                24,
            )?;
            crate::feishu_routes::opened_reply(state, &block, &route)
        }
        "split" => {
            let anchor = resolve_target_block(state, &req)?;
            let dir = req.direction.as_deref().unwrap_or("right");
            let ratio = req.ratio.map(|r| r as f64 / 100.0).unwrap_or(0.5);
            let block = state.split_block(
                &anchor,
                dir,
                ratio,
                req.cwd,
                req.command,
                req.label,
                req.focus.unwrap_or(true),
            )?;
            Ok(serde_json::to_value(block)?)
        }
        "kill" => {
            if let Some(ref b) = req.block {
                state.close_block(b)?;
                Ok(json!({ "closed": b }))
            } else if let Some(ref s) = req.session {
                state.destroy_session(s)?;
                Ok(json!({ "closed": s }))
            } else {
                let bid = resolve_target_block(state, &req)?;
                state.close_block(&bid)?;
                Ok(json!({ "closed": bid }))
            }
        }
        "window-close" => {
            let wid = req
                .window
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            state.close_window(&wid)?;
            Ok(json!({ "closed": wid }))
        }
        "window-rename" => {
            let wid = req
                .window
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            state.set_window_label(&wid, req.text.unwrap_or_default())?;
            Ok(json!({ "window_id": wid }))
        }
        "rename" => {
            if let Some(ref b) = req.block {
                state.set_block_label(b, req.text.unwrap_or_default())?;
                Ok(json!({ "block_id": b }))
            } else if let Some(ref s) = req.session {
                state.set_session_label(s, req.text.unwrap_or_default())?;
                Ok(json!({ "session_id": s }))
            } else {
                let bid = resolve_target_block(state, &req)?;
                state.set_block_label(&bid, req.text.unwrap_or_default())?;
                Ok(json!({ "block_id": bid }))
            }
        }
        // The CLI's focus commands also move the clients' UI (`ui.focus`, ui_rpc.rs).
        "focus" => {
            if let Some(ref w) = req.window {
                state.focus_window(w)?;
                crate::ui_rpc::announce_focus(state, None, Some(w));
                Ok(json!({ "window_id": w }))
            } else {
                let bid = resolve_target_block(state, &req)?;
                state.focus_block(&bid)?;
                crate::ui_rpc::announce_focus(state, Some(&bid), None);
                Ok(json!({ "block_id": bid }))
            }
        }
        "zoom" => {
            let bid = resolve_target_block(state, &req)?;
            let zoomed = state.zoom_block(&bid, req.enabled)?;
            Ok(json!({ "block_id": bid, "zoomed": zoomed }))
        }
        "swap" => {
            let a = req
                .block
                .ok_or_else(|| anyhow::anyhow!("block required"))?;
            let b = req
                .target
                .ok_or_else(|| anyhow::anyhow!("target required"))?;
            state.swap_blocks(&a, &b)?;
            Ok(json!({ "swapped": [a, b] }))
        }
        "call" => {
            let method = req
                .method
                .ok_or_else(|| anyhow::anyhow!("method required"))?;
            let params = req.args.unwrap_or_else(|| json!({}));
            let focus_target = match method.as_str() {
                "session.focus_block" => Some((params.get("block_id").and_then(Value::as_str).map(String::from), None)),
                "session.focus_window" => Some((None, params.get("window_id").and_then(Value::as_str).map(String::from))),
                _ => None,
            };
            let rpc_req = fugue_protocol::RpcRequest {
                id: "legacy".to_string(),
                method,
                params,
            };
            let resp = crate::rpc::handle_rpc(state, rpc_req);
            if let (true, Some((block, window))) = (resp.ok, focus_target) {
                crate::ui_rpc::announce_focus(state, block.as_deref(), window.as_deref());
            }
            if resp.ok {
                Ok(json!({ "result": resp.result.unwrap_or(Value::Null) }))
            } else {
                Err(anyhow::anyhow!(
                    "{}",
                    resp.error.unwrap_or_else(|| "rpc failed".to_string())
                ))
            }
        }
        // An agent's question hook (`fugue __internal ask-hook`): before the question shows
        // (`ask_open`) and after it was answered or cancelled in the terminal (`ask_close`).
        // The Feishu bridge posts and settles the question's Ask card (`bridge::ask`).
        "ask_open" => {
            let args = req.args.unwrap_or(Value::Null);
            let text = |key: &str| args.get(key).and_then(Value::as_str);
            let accepted = req.block.as_deref().is_some_and(|block| {
                state.feishu().ask_hook_open(
                    &normalize_id(block, "block"),
                    text("agent").unwrap_or(""),
                    text("call_id"),
                    text("questions_json").unwrap_or(""),
                )
            });
            Ok(json!({ "accepted": accepted }))
        }
        "ask_close" => {
            let args = req.args.unwrap_or(Value::Null);
            let text = |key: &str| args.get(key).and_then(Value::as_str);
            let Some(block) = req.block.as_deref() else {
                return Ok(json!({ "closed": false }));
            };
            let failed = args.get("failed").and_then(Value::as_bool).unwrap_or(false);
            state.feishu().ask_hook_close(&normalize_id(block, "block"), text("call_id"), failed, text("summary"));
            Ok(json!({ "closed": true }))
        }
        "web" => crate::web_shell_rpc::cli_op(state, req.action.as_deref(), req.block.as_deref()),
        other => Err(anyhow::anyhow!("unsupported op on server: {other}")),
    }
}
