use crate::mobile_ui::render_mobile_pwa_html;
use crate::rpc::handle_rpc;
use crate::state::ServerState;
use axum::extract::ws::{Message, WebSocket};
use axum::extract::{Query, State, WebSocketUpgrade};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use fugue_protocol::{
    Frame, FrameKind, PtyResizePayload, RpcRequest, SubscribeBlockPayload, UnsubscribeBlockPayload,
};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::json;
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

const CLIENT_SEND_QUEUE: usize = 1024;

struct ClientSession {
    sub_id: u64,
    tx: mpsc::Sender<Frame>,
    /// stream_id -> block_id
    streams: HashMap<u32, String>,
    /// This machine's socket or named pipe (true), or `/v1/ws` (false: remote, mobile and relay
    /// clients). Only local clients are given the saved remote hosts' tokens.
    local: bool,
}

impl ClientSession {
    fn new(state: &ServerState, tx: mpsc::Sender<Frame>, local: bool) -> Self {
        let sub_id = state.next_subscriber_id();
        state.open_window_views(sub_id);
        Self {
            sub_id,
            tx,
            streams: HashMap::new(),
            local,
        }
    }

    fn handle_incoming(&mut self, state: &Arc<ServerState>, frame: Frame) {
        match frame.kind {
            FrameKind::RpcRequest => {
                let resp = match serde_json::from_slice::<RpcRequest>(&frame.payload) {
                    // A Web Shell link multiplexes pages. A Deck stream protects one
                    // block without replacing the link's terminal subscriptions.
                    Ok(req) if req.method == "window.note_view" && req.params.get("view_id").is_none()
                        && req.params.get("stream_id").is_some() => {
                        let stream = req.params["stream_id"].as_u64().and_then(|n| u32::try_from(n).ok());
                        match (stream, req.params.get("block_id")) {
                            (Some(id), Some(value))
                                if !self.streams.contains_key(&id) && (value.is_string() || value.is_null()) => {
                                let block = value.as_str().and_then(|b| state.get_block(b));
                                state.note_stream_view(self.sub_id, id, block.as_ref().map(|b| b.id.as_str()));
                                fugue_protocol::RpcResponse::ok(req.id, json!({}))
                            }
                            _ => fugue_protocol::RpcResponse::err(req.id, "invalid view stream"),
                        }
                    }
                    Ok(req) if req.method == "window.note_view" => {
                        let view = req.params["view_id"].as_str().and_then(|id| uuid::Uuid::parse_str(id).ok());
                        let window = req.params["window_id"].as_str();
                        let result = view.ok_or_else(|| anyhow::anyhow!("view_id required"))
                            .and_then(|view| state.note_window_view(self.sub_id, view, window));
                        match result {
                            Ok(()) => fugue_protocol::RpcResponse::ok(req.id, json!({})),
                            Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                        }
                    }
                    Ok(req) if req.method.starts_with("peer.") && req.method != "peer.list" => {
                        match self.handle_peer_rpc(state, req, frame.stream_id) {
                            Some(resp) => resp,
                            None => return,
                        }
                    }
                    Ok(req) if crate::remote_hosts::handles(&req.method) => {
                        match crate::remote_hosts::dispatch(state, &req.method, &req.params, self.local) {
                            Ok(val) => {
                                crate::settings_events::after_rpc(state, &req.method, &req.params);
                                fugue_protocol::RpcResponse::ok(req.id, val)
                            }
                            Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                        }
                    }
                    Ok(req) if crate::app_server::rpc::handles(&req.method) => {
                        // The hosted app-server (`app_server/rpc.rs`): actions wait for the
                        // app-server's answer, and only local clients get a token.
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        let local = self.local;
                        tokio::spawn(async move {
                            let method = req.method.clone();
                            let params = req.params.clone();
                            let st = Arc::clone(&state);
                            let result = tokio::task::spawn_blocking(move || {
                                crate::app_server::rpc::dispatch(&st, &method, &params, local)
                            })
                            .await
                            .unwrap_or_else(|e| Err(anyhow::anyhow!("{e}")));
                            let resp = match result {
                                Ok(val) => fugue_protocol::RpcResponse::ok(req.id, val),
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if is_feishu_inbound_rpc(&req.method) => {
                        self.handle_feishu_inbound_rpc(state, req)
                    }
                    Ok(req) if fugue_feishu::schedule::service::handles(&req.method) => {
                        // The scheduler (`feishu_schedules.v1`) answers asynchronously: running a
                        // task now launches its agent and posts its topic.
                        let feishu = Arc::clone(state.feishu());
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        tokio::spawn(async move {
                            let resp = match feishu.handle_schedule_rpc(&req.method, &req.params).await {
                                Ok(val) => {
                                    crate::settings_events::after_rpc(&state, &req.method, &req.params);
                                    fugue_protocol::RpcResponse::ok(req.id, val)
                                }
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if fugue_feishu::bridge::groups::handles(&req.method)
                        || fugue_feishu::bridge::sync::pane::handles(&req.method) => {
                        // Group and pane actions can wait on Feishu. Keep reading terminal frames.
                        let feishu = Arc::clone(state.feishu());
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        tokio::spawn(async move {
                            let result = if fugue_feishu::bridge::sync::pane::handles(&req.method) {
                                feishu.handle_pane_rpc(&req.method, &req.params).await
                            } else {
                                feishu.handle_groups_rpc(&req.method, &req.params).await
                            };
                            let resp = match result {
                                Ok(val) => {
                                    crate::settings_events::after_rpc(&state, &req.method, &req.params);
                                    fugue_protocol::RpcResponse::ok(req.id, val)
                                }
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if fugue_feishu::bridge::registration::handles(&req.method) => {
                        // One-click bot registration waits on Feishu's accounts service; the new
                        // bot's secret goes back only to local clients.
                        let feishu = Arc::clone(state.feishu());
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        let local = self.local;
                        let state = Arc::clone(state);
                        tokio::spawn(async move {
                            let resp = match feishu.handle_registration_rpc(&req.method, &req.params, local).await {
                                Ok(val) => {
                                    crate::settings_events::after_rpc(&state, &req.method, &req.params);
                                    fugue_protocol::RpcResponse::ok(req.id, val)
                                }
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if fugue_feishu::bridge::settings_rpc::handles(&req.method) => {
                        // The permission audit waits on Feishu, the footer test on a script.
                        let feishu = Arc::clone(state.feishu());
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        tokio::spawn(async move {
                            let resp = match feishu.handle_settings_rpc(&req.method, &req.params).await {
                                Ok(val) => fugue_protocol::RpcResponse::ok(req.id, val),
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if crate::feishu_cli::handles(&req.method) => {
                        // `fugue feishu send|chats|status` waits on Feishu (`feishu_cli`).
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        tokio::spawn(async move {
                            let resp = match crate::feishu_cli::rpc(&state, &req.params).await {
                                Ok(val) => {
                                    // `fugue feishu route` changes the `feishu_routes` area.
                                    crate::settings_events::after_rpc(&state, &req.method, &req.params);
                                    fugue_protocol::RpcResponse::ok(req.id, val)
                                }
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if crate::feishu_routes::handles(&req.method) => {
                        // Topic routing (`feishu_routes`): checking a group and moving a live
                        // topic wait on Feishu.
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        tokio::spawn(async move {
                            let resp = match crate::feishu_routes::rpc(&state, &req.method, &req.params).await {
                                Ok(val) => {
                                    crate::settings_events::after_rpc(&state, &req.method, &req.params);
                                    fugue_protocol::RpcResponse::ok(req.id, val)
                                }
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if req.method == "control" && crate::legacy_control::control_waits_on_feishu(&req.params) => {
                        // `fugue --host NAME window new --feishu-chat …`: the group is checked
                        // with Feishu before the tab opens.
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        tokio::spawn(async move {
                            let request = req.params.get("request").cloned().unwrap_or(serde_json::Value::Null);
                            let resp = match crate::legacy_control::run_request_waiting(&state, request).await {
                                Ok(val) => {
                                    crate::settings_events::after_rpc(&state, &req.method, &req.params);
                                    fugue_protocol::RpcResponse::ok(req.id, val)
                                }
                                Err(err) => fugue_protocol::RpcResponse::err(req.id, err.to_string()),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) if is_blocking_rpc(&req.method)
                        || starts_own_command(&req)
                        || (req.method == "block.agent_hook" && req.params["return_label"] == true) => {
                        // Heavy disk / git / libproc RPCs run on Tokio's blocking pool so
                        // keystrokes (PtyInput), resizes and fast RPCs never stall behind them.
                        let state = Arc::clone(state);
                        let tx = self.tx.clone();
                        let stream_id = frame.stream_id;
                        let source = self.sub_id;
                        tokio::spawn(async move {
                            let resp = match tokio::task::spawn_blocking(move || {
                                crate::state::FOCUS_SOURCE.sync_scope(source, || handle_rpc(&state, req))
                            })
                            .await
                            {
                                Ok(resp) => resp,
                                Err(err) => fugue_protocol::RpcResponse::err(
                                    "",
                                    format!("rpc worker failed: {err}"),
                                ),
                            };
                            if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                                let _ = tx.send(out).await;
                            }
                        });
                        return;
                    }
                    Ok(req) => crate::state::FOCUS_SOURCE.sync_scope(self.sub_id, || handle_rpc(state, req)),
                    Err(err) => {
                        fugue_protocol::RpcResponse::err("", format!("invalid rpc json: {err}"))
                    }
                };
                if let Ok(out) = Frame::json(FrameKind::RpcResponse, frame.stream_id, &resp) {
                    self.send_reply(out);
                }
            }
            FrameKind::PtyInput => {
                if let Some(block_id) = self.streams.get(&frame.stream_id) {
                    if let Some(block) = state.get_block(block_id) {
                        let _ = block.write_user_input(state, &frame.payload);
                    }
                }
            }
            FrameKind::PtyResize => {
                if let Ok(req) = serde_json::from_slice::<PtyResizePayload>(&frame.payload) {
                    if let Some(block) = state.get_block(&req.block_id) {
                        let _ = block.resize(req.cols, req.rows, req.cell_width, req.cell_height);
                    }
                }
            }
            FrameKind::SubscribeBlock => {
                if let Ok(req) = serde_json::from_slice::<SubscribeBlockPayload>(&frame.payload) {
                    if let Some(block) = state.get_block(&req.block_id) {
                        state.note_stream_view(self.sub_id, req.stream_id, Some(&block.id));
                        self.streams.insert(req.stream_id, block.id.clone());
                        if let Err(err) = block.subscribe_framed(
                            self.sub_id,
                            req.stream_id,
                            req.format,
                            self.tx.clone(),
                        ) {
                            self.streams.remove(&req.stream_id);
                            state.note_stream_view(self.sub_id, req.stream_id, None);
                            warn!(block_id = %req.block_id, error = %err, "subscribe_framed failed");
                        }
                    } else {
                        warn!(block_id = %req.block_id, "subscribe requested for unknown block");
                    }
                }
            }
            FrameKind::UnsubscribeBlock => {
                if let Ok(req) = serde_json::from_slice::<UnsubscribeBlockPayload>(&frame.payload) {
                    state.note_stream_view(self.sub_id, req.stream_id, None);
                    self.streams.remove(&req.stream_id);
                    if let Some(block) = state.get_block(&req.block_id) {
                        block.unsubscribe_framed(self.sub_id, req.stream_id);
                    }
                }
            }
            FrameKind::Ping => {
                self.send_reply(Frame::new(FrameKind::Pong, frame.stream_id, frame.payload));
            }
            _ => {}
        }
    }

    /// Queues an answer to the client (an RPC reply, a pong). The client waits for each one, so
    /// it must not be lost when the queue is full of events or output the client has not read
    /// yet: it then waits for room from its own task. It used to be dropped, and whatever the
    /// client was waiting on it for waited for good (2026-12-17: a `server.state` reply lost in
    /// a burst of events froze Fugue Agents' list of this Mac's tabs for over an hour).
    fn send_reply(&self, frame: Frame) {
        if let Err(mpsc::error::TrySendError::Full(frame)) = self.tx.try_send(frame) {
            let tx = self.tx.clone();
            tokio::spawn(async move {
                let _ = tx.send(frame).await;
            });
        }
    }

    /// `peer.register`, `peer.reply` and `peer.call` (see `peers.rs`). `peer.call` waits for
    /// another connection, so it answers later from its own task and returns `None` here.
    fn handle_peer_rpc(
        &mut self,
        state: &Arc<ServerState>,
        req: RpcRequest,
        stream_id: u32,
    ) -> Option<fugue_protocol::RpcResponse> {
        use fugue_protocol::RpcResponse;
        let str_param = |key: &str| req.params.get(key).and_then(|v| v.as_str()).map(String::from);
        match req.method.as_str() {
            "peer.register" => {
                let name = str_param("name").unwrap_or_default();
                Some(match state.peers().register(&name, self.sub_id, self.tx.clone()) {
                    Ok(()) => {
                        info!(peer = %name, "peer registered");
                        RpcResponse::ok(req.id, json!({ "name": name }))
                    }
                    Err(err) => RpcResponse::err(req.id, err.to_string()),
                })
            }
            "peer.reply" => {
                let id = str_param("id").unwrap_or_default();
                let ok = req.params.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
                let result = if ok {
                    Ok(req.params.get("result").cloned().unwrap_or(json!({})))
                } else {
                    Err(str_param("error").unwrap_or_else(|| "the peer refused the request".into()))
                };
                Some(match state.peers().reply(self.sub_id, &id, result) {
                    Ok(()) => RpcResponse::ok(req.id, json!({})),
                    Err(err) => RpcResponse::err(req.id, err.to_string()),
                })
            }
            "peer.call" => {
                let Some(peer) = str_param("peer") else {
                    return Some(RpcResponse::err(req.id, "peer required"));
                };
                let Some(request) = req.params.get("request").cloned() else {
                    return Some(RpcResponse::err(req.id, "request required"));
                };
                let state = Arc::clone(state);
                let tx = self.tx.clone();
                let id = req.id;
                tokio::spawn(async move {
                    let resp = match state
                        .peers()
                        .call(&peer, request, crate::peers::PEER_CALL_TIMEOUT)
                        .await
                    {
                        Ok(value) => RpcResponse::ok(id, value),
                        Err(err) => RpcResponse::err(id, err.to_string()),
                    };
                    if let Ok(out) = Frame::json(FrameKind::RpcResponse, stream_id, &resp) {
                        let _ = tx.send(out).await;
                    }
                });
                None
            }
            other => Some(RpcResponse::err(req.id, format!("unknown method: {other}"))),
        }
    }

    /// The Mac app taking the inbound Feishu events (`fugue_feishu::app_inbound`): subscribing,
    /// claiming an event it was offered, answering a card action. Tied to this connection.
    fn handle_feishu_inbound_rpc(
        &mut self,
        state: &Arc<ServerState>,
        req: RpcRequest,
    ) -> fugue_protocol::RpcResponse {
        use fugue_protocol::RpcResponse;
        let id_param = req
            .params
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let feishu = state.feishu();
        let result = match req.method.as_str() {
            "feishu.subscribe_inbound" => {
                feishu.subscribe_app_inbound(self.sub_id, self.tx.clone());
                info!(sub_id = self.sub_id, "the Mac app takes the inbound Feishu events");
                Ok(json!({ "subscribed": true }))
            }
            "feishu.unsubscribe_inbound" => {
                feishu.app_inbound().unsubscribe_connection(self.sub_id);
                Ok(json!({ "subscribed": false }))
            }
            "feishu.inbound_claim" => feishu
                .app_inbound()
                .claim(self.sub_id, &id_param)
                .map(|()| json!({ "claimed": true })),
            "feishu.inbound_result" => {
                let response = req.params.get("response").cloned().filter(|v| !v.is_null());
                feishu
                    .app_inbound()
                    .answer(self.sub_id, &id_param, response)
                    .map(|()| json!({}))
            }
            other => Err(anyhow::anyhow!("unknown method: {other}")),
        };
        match result {
            Ok(value) => RpcResponse::ok(req.id, value),
            Err(err) => RpcResponse::err(req.id, err.to_string()),
        }
    }

    fn cleanup(self, state: &ServerState) {
        state.forget_window_views(self.sub_id);
        state.peers().unregister_connection(self.sub_id);
        state.feishu().app_inbound().unsubscribe_connection(self.sub_id);
        for block_id in self.streams.into_values() {
            if let Some(block) = state.get_block(&block_id) {
                block.unsubscribe_subscriber(self.sub_id);
            }
        }
    }
}

fn is_feishu_inbound_rpc(method: &str) -> bool {
    matches!(
        method,
        "feishu.subscribe_inbound"
            | "feishu.unsubscribe_inbound"
            | "feishu.inbound_claim"
            | "feishu.inbound_result"
    )
}

/// `agent.launch` with a registered command: it is run once before (`own_command_probe::verify`).
fn starts_own_command(req: &RpcRequest) -> bool {
    req.method == "agent.launch" && req.params.get("command_id").is_some_and(|id| id.is_string())
}

fn is_blocking_rpc(method: &str) -> bool {
    matches!(
        method,
        "block.transcript"
            // `block.transcript`'s reading and the agent's log again (`deck_log::deck_view`).
            | "block.deck_transcript"
            // Finds agy's process and reads its transcript's tail.
            | "agent.status"
            | "block.search_history"
            | "block.git_status"
            | "block.list_files"
            | "block.read_file"
            | "block.read_bytes"
            // They read (and `fs.make_dir` writes) this machine's folders; a slow disk or
            // network mount must not hold up the connection's other requests.
            | "fs.dir_info"
            | "fs.list_dirs"
            | "fs.recent_dirs"
            | "fs.make_dir"
            | "block.turn_image"
            | "block.capture"
            | "block.format"
            // Waits for the typed prompt to show before its Enter (up to seconds).
            | "block.submit_prompt"
            // Reads transcript and Git state, writes only in the source workspace.
            | "relay.prepare"
            // Reads the agent's screen after its keys, or runs its CLI (up to seconds).
            | "block.agent_queue"
            | "control"
            // They run agent CLIs and read and write agent configuration.
            | "agent.catalog"
            | "agent.commands.check"
            | "agent.commands.models"
            | "agent.integrations.status"
            | "agent.integrations.install"
            | "agent.integrations.uninstall"
            // Refreshes first: lists Codex's session folders and reads up to 12 rollout tails of
            // 2 MiB each (`agent_quota`), hundreds of milliseconds on a debug build.
            | "agent.quota"
            // Each runs this binary as a child and waits for its answer, up to 3 s
            // (`permissions_rpc`); the settings ask every few seconds.
            | "server.permissions"
            | "server.permissions.request"
    )
}

async fn handle_framed_io<R, W>(state: Arc<ServerState>, mut reader: R, mut writer: W)
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let (tx, mut rx) = mpsc::channel::<Frame>(CLIENT_SEND_QUEUE);
    let mut events_rx = state.subscribe_events();
    let mut client = ClientSession::new(&state, tx.clone(), true);

    let event_tx = tx.clone();
    let event_task = tokio::spawn(async move {
        loop {
            match events_rx.recv().await {
                Ok(ev) => {
                    if let Ok(frame) = Frame::json(FrameKind::Event, 0, &ev) {
                        if event_tx.send(frame).await.is_err() {
                            break;
                        }
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    let write_task = tokio::spawn(async move {
        while let Some(frame) = rx.recv().await {
            if frame.write_to(&mut writer).await.is_err() {
                break;
            }
        }
    });

    loop {
        match Frame::read_from(&mut reader).await {
            Ok(Some(frame)) => client.handle_incoming(&state, frame),
            Ok(None) => break,
            Err(err) => {
                debug!(error = %err, "framed IPC client read ended");
                break;
            }
        }
    }

    event_task.abort();
    write_task.abort();
    client.cleanup(&state);
}

/// Serve the unified 12-byte framed protocol over local IPC:
/// Unix Domain Socket on macOS/Linux, Named Pipe on Windows.
#[cfg(unix)]
pub async fn serve_local_ipc(state: Arc<ServerState>, endpoint: &Path) -> anyhow::Result<()> {
    serve_uds(state, endpoint).await
}

#[cfg(unix)]
pub async fn serve_uds(state: Arc<ServerState>, socket_path: &Path) -> anyhow::Result<()> {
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
    info!(path = %socket_path.display(), "fugue-server UDS listening");

    loop {
        let (stream, _) = listener.accept().await?;
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let (reader, writer) = stream.into_split();
            handle_framed_io(state, reader, writer).await;
        });
    }
}

#[cfg(windows)]
pub async fn serve_local_ipc(state: Arc<ServerState>, endpoint: &Path) -> anyhow::Result<()> {
    use tokio::net::windows::named_pipe::ServerOptions;

    let pipe_name = endpoint.to_string_lossy().into_owned();
    let pipe_path = if pipe_name.starts_with(r"\\.\pipe\") {
        pipe_name
    } else {
        let user = std::env::var("USERNAME").unwrap_or_else(|_| "user".to_string());
        format!(r"\\.\pipe\fugue-{user}-server")
    };
    info!(pipe = %pipe_path, "fugue-server Windows Named Pipe listening");

    let mut server = ServerOptions::new()
        .first_pipe_instance(true)
        .reject_remote_clients(true)
        .create(&pipe_path)?;

    loop {
        server.connect().await?;
        let connected = server;
        server = ServerOptions::new()
            .reject_remote_clients(true)
            .create(&pipe_path)?;
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let (reader, writer) = tokio::io::split(connected);
            handle_framed_io(state, reader, writer).await;
        });
    }
}

#[derive(Debug, Deserialize)]
struct AuthQuery {
    token: Option<String>,
}

fn check_auth(state: &ServerState, headers: &HeaderMap, q: &AuthQuery) -> bool {
    let bearer = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok());
    state.authorize_http(bearer, q.token.as_deref())
}

/// Build the HTTP + WebSocket router serving:
/// - `/healthz`: health probe
/// - `/v1/state`: JSON authoritative snapshot (token-protected when configured)
/// - `/v1/ws`: unified 12-byte binary frame protocol over WebSocket (mobile & remote clients)
/// - `/mobile`: self-contained mobile PWA terminal client speaking `/v1/ws`
/// - `/s/:block_id`, `/ws/:block_id`, `/nav/*`: server-hosted Feishu Web Terminal
///
/// Every route is mounted both at `/` (direct LAN/loopback access) and under `/t/{tunnel_id}`
/// (proxied through `fugue_relay.py`, which preserves the `/t/<tunnelId>` prefix).
pub fn build_http_router(state: Arc<ServerState>) -> Router {
    let web_terminal = state.feishu().web_terminal_router();
    let core = Router::new()
        .route("/healthz", get(healthz))
        .route("/v1/state", get(get_state))
        .route("/v1/ws", get(ws_upgrade))
        .route("/mobile", get(serve_mobile))
        .with_state(state)
        .merge(web_terminal);
    Router::new()
        .merge(core.clone())
        .nest("/t/{tunnel_id}", core)
        // Sockets and the API refuse the preview origin's (same site, other port) requests.
        .layer(axum::middleware::from_fn(fugue_feishu::web_terminal::refuse_same_site))
}

async fn healthz(State(state): State<Arc<ServerState>>) -> impl IntoResponse {
    let snap = state.snapshot();
    let blocks: usize = snap
        .sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .map(|w| w.blocks.len())
        .sum();
    let feishu = state.feishu().status();
    Json(json!({
        "ok": true,
        "protocol": snap.protocol,
        "server_pid": snap.server_pid,
        "version": snap.version,
        "sessions": snap.sessions.len(),
        "blocks": blocks,
        "feishu_enabled": feishu.enabled,
        "feishu_state": feishu.connection_state,
    }))
}

async fn get_state(
    State(state): State<Arc<ServerState>>,
    headers: HeaderMap,
    Query(q): Query<AuthQuery>,
) -> Response {
    if !check_auth(&state, &headers, &q) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    Json(state.snapshot()).into_response()
}

async fn serve_mobile(
    State(state): State<Arc<ServerState>>,
    headers: HeaderMap,
    Query(q): Query<AuthQuery>,
) -> Response {
    if !check_auth(&state, &headers, &q) {
        return (
            StatusCode::UNAUTHORIZED,
            Html("<h1>401 Unauthorized</h1><p>Append <code>?token=...</code> to open Fugue Mobile.</p>"),
        )
            .into_response();
    }
    Html(render_mobile_pwa_html(q.token.as_deref())).into_response()
}

async fn ws_upgrade(
    ws: WebSocketUpgrade,
    State(state): State<Arc<ServerState>>,
    headers: HeaderMap,
    Query(q): Query<AuthQuery>,
) -> Response {
    if !check_auth(&state, &headers, &q) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    ws.on_upgrade(move |socket| handle_ws(socket, state))
}

async fn handle_ws(socket: WebSocket, state: Arc<ServerState>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (tx, mut rx) = mpsc::channel::<Frame>(CLIENT_SEND_QUEUE);
    let mut events_rx = state.subscribe_events();
    let mut client = ClientSession::new(&state, tx.clone(), false);

    let event_tx = tx.clone();
    let event_task = tokio::spawn(async move {
        loop {
            match events_rx.recv().await {
                Ok(ev) => {
                    if let Ok(frame) = Frame::json(FrameKind::Event, 0, &ev) {
                        if event_tx.send(frame).await.is_err() {
                            break;
                        }
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    let write_task = tokio::spawn(async move {
        while let Some(frame) = rx.recv().await {
            match frame.encode() {
                Ok(bytes) => {
                    if ws_tx.send(Message::Binary(bytes)).await.is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    });

    while let Some(Ok(msg)) = ws_rx.next().await {
        match msg {
            Message::Binary(data) => match Frame::decode(&data) {
                Ok(frame) => client.handle_incoming(&state, frame),
                Err(err) => {
                    debug!(error = %err, "invalid WS binary frame");
                    break;
                }
            },
            Message::Close(_) => break,
            _ => {}
        }
    }

    event_task.abort();
    write_task.abort();
    client.cleanup(&state);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::Duration;

    #[cfg(unix)]
    #[tokio::test]
    async fn trigger_reclaim_rechecks_live_views_and_input_before_closing_the_terminal() {
        use crate::state::StateBridge;
        use fugue_feishu::ServerBridge;
        let dir = std::env::temp_dir().join(format!("fg-view-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServerState::new(dir.clone(), None);
        let bridge = StateBridge(state.clone());
        let command = Some(vec!["/bin/cat".to_string()]);
        let s = state.create_session(None, None, command.clone(), 80, 24).unwrap();
        let other = &s.windows[0].blocks[0];
        let tab = state.new_window(Some(&s.session_id), None, None, command, false, 80, 24).unwrap();
        state.feishu().register_trigger_pane(&tab.block_id);
        let (tx, _rx) = mpsc::channel(8);
        let mut client = ClientSession::new(&state, tx, true);
        let report = |client: &mut ClientSession, view: u128, window: &str| {
            let request = json!({"id":"v", "method":"window.note_view",
                "params":{"view_id":uuid::Uuid::from_u128(view), "window_id":window}});
            client.handle_incoming(&state, Frame::json(FrameKind::RpcRequest, 0, &request).unwrap());
        };
        report(&mut client, 1, &tab.window_id);
        report(&mut client, 2, &tab.window_id);
        report(&mut client, 1, &other.window_id);
        assert!(bridge.trigger_tab_viewed(&tab));
        assert!(!bridge.close_idle_trigger_block(&tab, None).unwrap());
        client.cleanup(&state);
        assert!(!bridge.trigger_tab_viewed(&tab));
        let web = bridge.next_subscriber_id();
        let (tx, _frames) = mpsc::channel(128);
        bridge.subscribe_frames(&other.block_id, web, tx).unwrap();
        bridge.note_deck_view(web, Some(&tab.block_id));
        assert!(!bridge.close_idle_trigger_block(&tab, None).unwrap());
        bridge.note_deck_view(web, None);
        assert!(!bridge.trigger_tab_viewed(&tab) && bridge.trigger_tab_viewed(other));
        bridge.unsubscribe_frames(&other.block_id, web);
        state.focus_block(&tab.block_id).unwrap();
        assert!(bridge.trigger_tab_viewed(&tab));
        state.focus_window(&other.window_id).unwrap();
        let before = bridge.get_block(&tab.block_id).unwrap();
        bridge.write_block(&tab.block_id, b"hello").unwrap();
        assert!(!bridge.close_idle_trigger_block(&before, None).unwrap());
        let input = bridge.block_last_user_input_ms(&tab.block_id);
        assert!(input.is_some());
        let actor = state.get_block(&tab.block_id).unwrap();
        let current = actor.snapshot();
        assert!(bridge.close_idle_trigger_block(&current, input).unwrap());
        assert!(actor.is_closed() && state.get_block(&tab.block_id).is_none());
        let remaining = state.session_snapshot(&s.session_id).unwrap();
        assert_eq!(remaining.windows.len(), 1);
        assert_eq!(remaining.windows[0].window_id, other.window_id);
        state.shutdown_all();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn web_mobile_legacy_and_explicit_views_are_independent_and_disconnect_releases_them() {
        use crate::state::StateBridge;
        use fugue_feishu::ServerBridge;
        let dir = std::env::temp_dir().join(format!("fg-views-{}", uuid::Uuid::new_v4()));
        let state = ServerState::new(dir.clone(), None);
        let bridge = StateBridge(state.clone());
        let cmd = Some(vec!["/bin/cat".to_string()]);
        let s = state.create_session(None, None, cmd.clone(), 80, 24).unwrap();
        let first = &s.windows[0].blocks[0];
        let second = state.new_window(Some(&s.session_id), None, None, cmd, false, 80, 24).unwrap();
        let (tx, _rx) = mpsc::channel(128);
        let web = bridge.next_subscriber_id();
        bridge.subscribe_frames(&second.block_id, web, tx.clone()).unwrap();
        assert!(bridge.trigger_tab_viewed(&second));
        bridge.unsubscribe_frames(&second.block_id, web);
        assert!(!bridge.trigger_tab_viewed(&second));

        // Mobile switches streams. An older desktop may keep both subscribed.
        let mut mobile = ClientSession::new(&state, tx.clone(), false);
        let mut desktop = ClientSession::new(&state, tx.clone(), true);
        let stream = |client: &mut ClientSession, kind, block: &str, sid| {
            let body = json!({"block_id":block, "stream_id":sid});
            client.handle_incoming(&state, Frame::json(kind, 0, &body).unwrap());
        };
        stream(&mut mobile, FrameKind::SubscribeBlock, &first.block_id, 1);
        stream(&mut mobile, FrameKind::SubscribeBlock, &second.block_id, 2);
        stream(&mut mobile, FrameKind::UnsubscribeBlock, &first.block_id, 1);
        assert!(bridge.trigger_tab_viewed(&second) && !bridge.trigger_tab_viewed(first));
        mobile.cleanup(&state);
        assert!(!bridge.trigger_tab_viewed(&second));
        stream(&mut desktop, FrameKind::SubscribeBlock, &first.block_id, 1);
        stream(&mut desktop, FrameKind::SubscribeBlock, &second.block_id, 2);
        assert!(bridge.trigger_tab_viewed(first) && bridge.trigger_tab_viewed(&second));
        let view = uuid::Uuid::new_v4();
        state.note_window_view(desktop.sub_id, view, Some(&first.window_id)).unwrap();
        assert!(!bridge.trigger_tab_viewed(&second));

        let mut cli = ClientSession::new(&state, tx, true);
        let focus = json!({"id":"f", "method":"window.focus", "params":{"window_id":second.window_id}});
        cli.handle_incoming(&state, Frame::json(FrameKind::RpcRequest, 0, &focus).unwrap());
        state.note_window_view(desktop.sub_id, view, Some(&first.window_id)).unwrap();
        assert!(bridge.trigger_tab_viewed(first) && bridge.trigger_tab_viewed(&second));
        cli.cleanup(&state);
        assert!(bridge.trigger_tab_viewed(first) && !bridge.trigger_tab_viewed(&second));
        desktop.cleanup(&state);
        assert!(!bridge.trigger_tab_viewed(first));
        state.shutdown_all();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn trigger_close_rechecks_siblings_and_moving_the_window_releases_source_focus() {
        use crate::state::StateBridge;
        use fugue_feishu::ServerBridge;
        let dir = std::env::temp_dir().join(format!("fg-layout-{}", uuid::Uuid::new_v4()));
        let state = ServerState::new(dir.clone(), None);
        let bridge = StateBridge(state.clone());
        let cmd = Some(vec!["/bin/cat".to_string()]);
        let s = state.create_session(None, None, cmd.clone(), 80, 24).unwrap();
        let tab = &s.windows[0].blocks[0];
        let split = state.split_block(&tab.block_id, "right", 0.5, None, cmd.clone(), None, false).unwrap();
        let current = || bridge.get_block(&tab.block_id).unwrap();
        assert!(!bridge.trigger_tab_is_single(&current()));
        assert!(!bridge.close_idle_trigger_block(&current(), None).unwrap());
        state.close_block(&split.block_id).unwrap();
        assert!(bridge.trigger_tab_is_single(&current()));
        let float = state.new_floating_block(&tab.block_id, None, None, cmd.clone(), None).unwrap();
        assert!(!bridge.trigger_tab_is_single(&current()));
        assert!(!bridge.close_idle_trigger_block(&current(), None).unwrap());
        state.close_block(&float.block_id).unwrap();
        let other = state.new_window(Some(&s.session_id), None, None, cmd.clone(), false, 80, 24).unwrap();
        let dest = state.create_session(None, None, cmd, 80, 24).unwrap();
        for moved in [tab, &other] {
            state.focus_window(&moved.window_id).unwrap();
            assert!(bridge.trigger_tab_viewed(moved));
            state.move_window(&moved.window_id, &dest.session_id, false, None, None, false).unwrap();
            assert!(!bridge.trigger_tab_viewed(moved));
        }
        state.shutdown_all();
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A reply to a client whose queue is full (a burst of events it has not read yet) reaches
    /// it once it reads again, as does a pong.
    #[tokio::test]
    async fn a_reply_waits_for_room_in_a_full_queue_instead_of_being_lost() {
        let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
        let dir = PathBuf::from(format!("/tmp/fg-reply-{short}"));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServerState::new(dir.clone(), None);
        let (tx, mut rx) = mpsc::channel::<Frame>(2);
        let mut client = ClientSession::new(&state, tx.clone(), true);
        for _ in 0..2 {
            tx.try_send(Frame::new(FrameKind::Event, 0, b"{}".to_vec())).unwrap();
        }

        let request = json!({ "id": "r1", "method": "server.state", "params": {} });
        let payload = serde_json::to_vec(&request).unwrap();
        client.handle_incoming(&state, Frame::new(FrameKind::RpcRequest, 0, payload));
        client.handle_incoming(&state, Frame::new(FrameKind::Ping, 7, b"p".to_vec()));

        let mut reply = None;
        let mut pong = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while (reply.is_none() || !pong) && tokio::time::Instant::now() < deadline {
            match tokio::time::timeout(Duration::from_millis(200), rx.recv()).await {
                Ok(Some(frame)) if frame.kind == FrameKind::RpcResponse => {
                    reply = serde_json::from_slice::<serde_json::Value>(&frame.payload).ok();
                }
                Ok(Some(frame)) if frame.kind == FrameKind::Pong => pong = frame.stream_id == 7,
                Ok(Some(_)) | Err(_) => {}
                Ok(None) => break,
            }
        }
        let reply = reply.expect("the server.state reply reached the client");
        assert_eq!(reply["id"], "r1");
        assert!(reply["result"]["sessions"].is_array(), "{reply}");
        assert!(pong, "the pong reached the client");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
