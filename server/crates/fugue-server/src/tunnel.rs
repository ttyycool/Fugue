//! Connections made from another machine's fugue-server: a site on a saved remote host's loopback
//! or local network, reached from here (`fugue_web::web_terminal::site`, `via_host`).
//!
//! Over a link of its own to the host, never the one its terminals use (a large download would
//! hold up their output): the RPC `net.tunnel`, which an older server does not know, then raw
//! bytes both ways in `TunnelUp` / `TunnelDown` frames. The bytes are HTTP/2, one `CONNECT
//! host:port` per connection, which gives each its own flow control. The windows stay under what
//! `fugue_relay.py` keeps for one stream.
//!
//! The far end connects to private addresses only (`site::dial_private`), decided there, after the
//! name is resolved there. Whoever may ask holds the server's token (or its socket) and so has a
//! shell on the machine already.
//!
//! The near end opens a link when a site is asked for and closes it once nothing used it for a
//! minute.

use crate::remote_hosts::RemoteHost;
use crate::remote_web::{connect_budget, fingerprint, open_transport, Transport};
use crate::state::ServerState;
use bytes::Bytes;
use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_web::web_terminal::site::{dial_private, DialError, Io};
use http_body_util::Empty;
use hyper::body::Incoming;
use hyper::client::conn::http2::SendRequest;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::convert::Infallible;
use std::pin::Pin;
use std::sync::{Arc, Weak};
use std::task::{Context, Poll};
use std::time::{Duration, Instant, SystemTime};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, ReadBuf};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

pub const FEATURE: &str = "net.tunnel.v1";
pub const METHOD: &str = "net.tunnel";

const PIPE_BYTES: usize = 256 * 1024;
const CHUNK_BYTES: usize = 32 * 1024;
const STREAM_WINDOW: u32 = 512 * 1024;
const LINK_WINDOW: u32 = 1024 * 1024;
/// A link whose host stopped answering ends after these two.
const PING_EVERY: Duration = Duration::from_secs(10);
const PING_TIMEOUT: Duration = Duration::from_secs(8);
/// How long the far end may take to connect (its own limit is 5 s an address) and say so.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const IDLE_AFTER: Duration = Duration::from_secs(60);
/// A host that was just not reached is not dialled again for a page's next requests.
const FAILURE_KEPT: Duration = Duration::from_secs(2);

/// Ends its tasks when dropped.
struct Tasks(Vec<JoinHandle<()>>);

impl Drop for Tasks {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}

// MARK: - The far end

/// The end that connects, kept by the client's session.
pub struct FarEnd {
    up: mpsc::UnboundedSender<Bytes>,
    _tasks: Tasks,
}

impl FarEnd {
    pub fn open(state: &Arc<ServerState>, out: mpsc::Sender<Frame>) -> Self {
        let (io, mine) = tokio::io::duplex(PIPE_BYTES);
        let (mut read, mut write) = tokio::io::split(mine);
        let (up, mut up_rx) = mpsc::unbounded_channel::<Bytes>();
        let writer = tokio::spawn(async move {
            while let Some(bytes) = up_rx.recv().await {
                if write.write_all(&bytes).await.is_err() {
                    break;
                }
            }
        });
        let reader = tokio::spawn(async move {
            while let Some(bytes) = next_chunk(&mut read).await {
                if out.send(Frame::new(FrameKind::TunnelDown, 0, bytes)).await.is_err() {
                    break;
                }
            }
        });
        let state = Arc::downgrade(state);
        let server = tokio::spawn(async move {
            let service = hyper::service::service_fn(move |req| connect(state.clone(), req));
            let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new())
                .timer(TokioTimer::new())
                .initial_stream_window_size(STREAM_WINDOW)
                .initial_connection_window_size(LINK_WINDOW)
                .serve_connection(TokioIo::new(io), service)
                .await;
        });
        Self { up, _tasks: Tasks(vec![writer, reader, server]) }
    }

    pub fn push(&self, bytes: Bytes) {
        let _ = self.up.send(bytes);
    }
}

async fn next_chunk<R: AsyncRead + Unpin>(read: &mut R) -> Option<Bytes> {
    let mut chunk = bytes::BytesMut::with_capacity(CHUNK_BYTES);
    match read.read_buf(&mut chunk).await {
        Ok(n) if n > 0 => Some(chunk.freeze()),
        _ => None,
    }
}

async fn connect(state: Weak<ServerState>, req: Request<Incoming>) -> Result<Response<Empty<Bytes>>, Infallible> {
    let answer = |status: StatusCode| {
        let mut resp = Response::new(Empty::new());
        *resp.status_mut() = status;
        Ok(resp)
    };
    let target = req.uri().authority().and_then(|a| Some((a.host().to_string(), a.port_u16()?)));
    let (Some((host, port)), &Method::CONNECT) = (target, req.method()) else {
        return answer(StatusCode::BAD_REQUEST);
    };
    let own_port = move |port| state.upgrade().is_none_or(|s| s.feishu().web_terminal().preview().own_port(port));
    match dial_private(&host, port, &own_port).await {
        Ok(mut stream) => {
            tokio::spawn(async move {
                if let Ok(upgraded) = hyper::upgrade::on(req).await {
                    let _ = tokio::io::copy_bidirectional(&mut TokioIo::new(upgraded), &mut stream).await;
                }
            });
            answer(StatusCode::OK)
        }
        Err(DialError::Refused) => answer(StatusCode::FORBIDDEN),
        Err(_) => answer(StatusCode::BAD_GATEWAY),
    }
}

// MARK: - The near end

/// An open link to a host.
struct Tunnel {
    fingerprint: String,
    send: SendRequest<Empty<Bytes>>,
    /// The clock on the wall: a machine that slept has no use for the link it had before.
    used: Mutex<SystemTime>,
    _tasks: Tasks,
}

impl Tunnel {
    fn touch(&self) {
        *self.used.lock() = SystemTime::now();
    }

    /// Nothing is connected through it (`self` is only in its slot), nor was for a while.
    fn idle(self: &Arc<Self>) -> bool {
        Arc::strong_count(self) == 1 && self.used.lock().elapsed().unwrap_or(IDLE_AFTER) >= IDLE_AFTER
    }
}

#[derive(Default)]
struct Slot {
    tunnel: Option<Arc<Tunnel>>,
    failed: Option<(Instant, DialError)>,
}

/// This server's links for sites, one per host.
pub struct Tunnels {
    state: Weak<ServerState>,
    slots: Mutex<HashMap<String, Arc<tokio::sync::Mutex<Slot>>>>,
}

impl Tunnels {
    pub fn new(state: Weak<ServerState>) -> Arc<Self> {
        Arc::new(Self { state, slots: Mutex::new(HashMap::new()) })
    }

    pub fn close_all(&self) {
        self.slots.lock().clear();
    }

    /// Connects to `host:port` from the saved remote host `id`.
    pub async fn dial(&self, id: &str, host: &str, port: u16) -> Result<Box<dyn Io>, DialError> {
        let slot = Arc::clone(self.slots.lock().entry(id.to_uppercase()).or_default());
        loop {
            let (tunnel, fresh) = self.tunnel(id, &slot).await?;
            tunnel.touch();
            match tokio::time::timeout(CONNECT_TIMEOUT, ask(&tunnel, host, port)).await {
                Ok(Ok(answer)) => return answer,
                // The link is gone: one that was open before may have ended unnoticed.
                _ => {
                    let mut slot = slot.lock().await;
                    if slot.tunnel.as_ref().is_some_and(|t| Arc::ptr_eq(t, &tunnel)) {
                        slot.tunnel = None;
                    }
                    if fresh {
                        return Err(DialError::HostOffline);
                    }
                }
            }
        }
    }

    /// The host's link, and whether it was opened just now.
    async fn tunnel(&self, id: &str, slot: &Arc<tokio::sync::Mutex<Slot>>) -> Result<(Arc<Tunnel>, bool), DialError> {
        let state = self.state.upgrade().ok_or(DialError::HostOffline)?;
        let host = state
            .remote_hosts()
            .list()
            .into_iter()
            .map(|(host, _)| host)
            .find(|host| host.id.eq_ignore_ascii_case(id))
            .ok_or(DialError::HostOffline)?;
        let print = fingerprint(&host);
        let mut held = slot.lock().await;
        if let Some(tunnel) = held.tunnel.take_if(|t| t.fingerprint != print || t.send.is_closed() || t.idle()) {
            drop(tunnel);
        }
        if let Some(tunnel) = &held.tunnel {
            return Ok((Arc::clone(tunnel), false));
        }
        if let Some((at, error)) = held.failed.take_if(|(at, _)| at.elapsed() < FAILURE_KEPT) {
            held.failed = Some((at, error));
            return Err(error);
        }
        match open(&host, print, &state.runtime_dir).await {
            Ok(tunnel) => {
                held.failed = None;
                held.tunnel = Some(Arc::clone(&tunnel));
                tokio::spawn(close_when_idle(Arc::downgrade(slot), Arc::downgrade(&tunnel)));
                Ok((tunnel, true))
            }
            Err(error) => {
                held.failed = Some((Instant::now(), error));
                Err(error)
            }
        }
    }
}

async fn close_when_idle(slot: Weak<tokio::sync::Mutex<Slot>>, tunnel: Weak<Tunnel>) {
    loop {
        tokio::time::sleep(IDLE_AFTER / 4).await;
        let (Some(slot), true) = (slot.upgrade(), tunnel.strong_count() > 0) else { return };
        let mut slot = slot.lock().await;
        let mine = slot.tunnel.as_ref().is_some_and(|t| std::ptr::eq(Arc::as_ptr(t), tunnel.as_ptr()));
        if !mine {
            return;
        }
        slot.tunnel.take_if(|t| t.send.is_closed() || t.idle());
    }
}

/// `Err(())`: the link itself did not answer.
async fn ask(tunnel: &Arc<Tunnel>, host: &str, port: u16) -> Result<Result<Box<dyn Io>, DialError>, ()> {
    let target = if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") };
    let Ok(req) = Request::builder().method(Method::CONNECT).uri(target).body(Empty::new()) else {
        return Ok(Err(DialError::Refused));
    };
    let resp = tunnel.send.clone().send_request(req).await.map_err(|_| ())?;
    Ok(match resp.status() {
        StatusCode::OK => {
            let io = TokioIo::new(hyper::upgrade::on(resp).await.map_err(|_| ())?);
            Ok(Box::new(Held { io, tunnel: Arc::clone(tunnel) }))
        }
        StatusCode::FORBIDDEN | StatusCode::BAD_REQUEST => Err(DialError::Refused),
        _ => Err(DialError::Unreachable),
    })
}

async fn open(host: &RemoteHost, fingerprint: String, runtime_dir: &std::path::Path) -> Result<Arc<Tunnel>, DialError> {
    let budget = connect_budget(host);
    let mut transport = match tokio::time::timeout(budget, open_transport(host, runtime_dir)).await {
        Ok(Ok(transport)) => transport,
        _ => return Err(DialError::HostOffline),
    };
    let request = RpcRequest { id: METHOD.into(), method: METHOD.into(), params: serde_json::json!({}) };
    let frame = Frame::json(FrameKind::RpcRequest, 0, &request).map_err(|_| DialError::HostOffline)?;
    transport.out.send(frame).map_err(|_| DialError::HostOffline)?;
    let early = match tokio::time::timeout(budget, granted(&mut transport)).await {
        Ok(answer) => answer?,
        Err(_) => return Err(DialError::HostOffline),
    };
    let (io, mine) = tokio::io::duplex(PIPE_BYTES);
    let pump = tokio::spawn(pump(transport, mine, early));
    let handshake = hyper::client::conn::http2::Builder::new(TokioExecutor::new())
        .timer(TokioTimer::new())
        .initial_stream_window_size(STREAM_WINDOW)
        .initial_connection_window_size(LINK_WINDOW)
        .keep_alive_interval(PING_EVERY)
        .keep_alive_timeout(PING_TIMEOUT)
        .keep_alive_while_idle(true)
        .handshake::<_, Empty<Bytes>>(TokioIo::new(io))
        .await;
    let Ok((send, connection)) = handshake else {
        pump.abort();
        return Err(DialError::HostOffline);
    };
    let connection = tokio::spawn(async move {
        let _ = connection.await;
    });
    Ok(Arc::new(Tunnel {
        fingerprint,
        send,
        used: Mutex::new(SystemTime::now()),
        _tasks: Tasks(vec![pump, connection]),
    }))
}

/// Waits for `net.tunnel`'s answer; tunnel bytes may overtake it.
async fn granted(transport: &mut Transport) -> Result<Vec<Bytes>, DialError> {
    let mut early = Vec::new();
    while let Some(frame) = transport.incoming.recv().await {
        match frame.kind {
            FrameKind::TunnelDown => early.push(frame.payload),
            FrameKind::RpcResponse => {
                let answer = serde_json::from_slice::<RpcResponse>(&frame.payload).map_err(|_| DialError::OldServer)?;
                if answer.id == METHOD {
                    return if answer.ok { Ok(early) } else { Err(DialError::OldServer) };
                }
            }
            _ => {}
        }
    }
    Err(DialError::HostOffline)
}

/// The link's frames (its events are nothing to a tunnel) and the HTTP/2 connection's bytes, until
/// either ends.
async fn pump(mut transport: Transport, mine: DuplexStream, early: Vec<Bytes>) {
    let (mut read, mut write) = tokio::io::split(mine);
    let out = transport.out.clone();
    let up = async move {
        while let Some(bytes) = next_chunk(&mut read).await {
            if out.send(Frame::new(FrameKind::TunnelUp, 0, bytes)).is_err() {
                break;
            }
        }
    };
    let down = async move {
        for bytes in early {
            if write.write_all(&bytes).await.is_err() {
                return;
            }
        }
        while let Some(frame) = transport.incoming.recv().await {
            if frame.kind == FrameKind::TunnelDown && write.write_all(&frame.payload).await.is_err() {
                return;
            }
        }
    };
    tokio::select! {
        () = up => {}
        () = down => {}
    }
}

/// A connection through a link, which stays open while it lasts.
struct Held<T> {
    io: T,
    tunnel: Arc<Tunnel>,
}

impl<T> Drop for Held<T> {
    fn drop(&mut self) {
        self.tunnel.touch();
    }
}

impl<T: AsyncRead + Unpin> AsyncRead for Held<T> {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

impl<T: AsyncWrite + Unpin> AsyncWrite for Held<T> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.io).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}
