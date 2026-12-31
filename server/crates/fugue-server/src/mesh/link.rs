//! Encrypted, full duplex neighbour links. A caller dials once, both ends
//! advertise routes and forward traffic. No bearer token or URL query is sent.
use super::*;
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{header, uri::Authority, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use crypto::{Cipher, Wire};
use futures_util::{SinkExt, StreamExt};
use route::Route;
use tokio::time::{sleep, timeout, Instant};
use tokio_tungstenite::{
    tungstenite::{protocol::WebSocketConfig, Message as ClientMsg},
    MaybeTlsStream, WebSocketStream,
};

enum Socket {
    In(Box<WebSocket>),
    Out(Box<WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>>),
}
impl Wire for Socket {
    async fn send(&mut self, p: Vec<u8>) -> Result<()> {
        ensure!(p.len() <= 65535);
        timeout(CONNECT, async {
            match self {
                Socket::In(ws) => ws.send(Message::Binary(p.into())).await?,
                Socket::Out(ws) => ws.send(ClientMsg::Binary(p.into())).await?,
            }
            Ok(())
        })
        .await?
    }
    async fn recv(&mut self) -> Result<Vec<u8>> {
        loop {
            match self {
                Socket::In(ws) => match ws.recv().await.context("closed")?? {
                    Message::Binary(b) => return Ok(b.to_vec()),
                    Message::Ping(_) | Message::Pong(_) => continue,
                    _ => bail!("closed"),
                },
                Socket::Out(ws) => match ws.next().await.context("closed")?? {
                    ClientMsg::Binary(b) => return Ok(b.to_vec()),
                    ClientMsg::Ping(_) | ClientMsg::Pong(_) => continue,
                    _ => bail!("closed"),
                },
            }
        }
    }
}

pub(crate) async fn upgrade(
    ws: WebSocketUpgrade,
    headers: HeaderMap,
    State(state): State<Arc<ServerState>>,
) -> Response {
    let Some(m) = state.mesh.get().filter(|m| m.enabled()).cloned() else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let Ok(slot) = m.connecting.clone().try_acquire_owned() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    let Some(token) = m.token() else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let key = crypto::key(&token, b"link");
    // A port-forwarded listener may have a different public host and port.
    // Never use this peer-supplied value as a dial target or an identity.
    let local_authority = headers
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        .filter(|h| h.len() <= 320 && !h.contains('@'))
        .and_then(|h| h.parse::<Authority>().ok());
    ws.max_message_size(65535)
        .max_frame_size(65535)
        .on_upgrade(move |socket| async move {
            let _ = run(
                m,
                Socket::In(Box::new(socket)),
                None,
                local_authority,
                key,
                Some(slot),
            )
            .await;
        })
}

pub(super) fn dial(mesh: &Arc<Mesh>, url: String, key: [u8; 32]) {
    let weak = Arc::downgrade(mesh);
    let mut updates = mesh.changed.subscribe();
    let address = url.clone();
    let task = tokio::spawn(async move {
        let mut backoff = 1;
        loop {
            let Some(m) = weak.upgrade() else { break };
            if !configured(&m, &url, &key) {
                break;
            }
            let start = Instant::now();
            if m.enabled() {
                let cfg = WebSocketConfig::default()
                    .max_message_size(Some(65535))
                    .max_frame_size(Some(65535));
                if let Ok(Ok((socket, _))) = timeout(
                    CONNECT,
                    tokio_tungstenite::connect_async_with_config(url.as_str(), Some(cfg), true),
                )
                .await
                {
                    let _ = run(
                        m,
                        Socket::Out(Box::new(socket)),
                        Some(url.clone()),
                        None,
                        key,
                        None,
                    )
                    .await;
                }
            }
            if start.elapsed() > Duration::from_secs(15) {
                backoff = 1;
            }
            tokio::select! {
                _ = sleep(Duration::from_secs(backoff)) => {},
                _ = updates.changed() => {},
            }
            backoff = (backoff * 2).min(20);
        }
    });
    mesh.dialers.lock().insert(address, task);
}

fn configured(m: &Mesh, url: &str, key: &[u8; 32]) -> bool {
    let cfg = m.config.lock();
    cfg.enabled && cfg.links.get(url) == Some(key)
}
fn current(m: &Mesh, url: &Option<String>, key: &[u8; 32]) -> bool {
    m.enabled()
        && match url {
            Some(u) => configured(m, u, key),
            None => m.token().is_some_and(|t| crypto::key(&t, b"link") == *key),
        }
}

struct Registered(Arc<Mesh>, Uuid);
impl Drop for Registered {
    fn drop(&mut self) {
        if self.0.table.lock().remove(self.1) {
            self.0.topology.send_modify(|n| *n += 1)
        }
    }
}

const MORE: u8 = 4;
const LAST: u8 = 5;
const HEARTBEAT: u8 = 6;
async fn advertise(m: &Mesh, socket: &mut Socket, cipher: &mut Cipher) -> Result<()> {
    let name = m.config.lock().name.clone();
    let routes = m.table.lock().advertisements(m.id, name);
    let mut chunks = routes.chunks(16).peekable();
    while let Some(chunk) = chunks.next() {
        let mut raw = vec![if chunks.peek().is_some() { MORE } else { LAST }];
        serde_json::to_writer(&mut raw, chunk)?;
        socket.send(cipher.seal(&raw)?).await?;
    }
    Ok(())
}

async fn run(
    m: Arc<Mesh>,
    mut socket: Socket,
    url: Option<String>,
    local_authority: Option<Authority>,
    key: [u8; 32],
    slot: Option<tokio::sync::OwnedSemaphorePermit>,
) -> Result<()> {
    let (mut cipher, peer) = timeout(CONNECT, async {
        let mut cipher =
            crypto::handshake(&mut socket, url.is_some(), &key, FEATURE.as_bytes()).await?;
        socket.send(cipher.seal(m.id.as_bytes())?).await?;
        let peer = Uuid::from_slice(&cipher.open(&socket.recv().await?)?)?;
        ensure!(peer != m.id && !peer.is_nil());
        Ok::<_, anyhow::Error>((cipher, peer))
    })
    .await??;
    drop(slot);
    let mut changed = m.changed.subscribe();
    let mut topology = m.topology.subscribe();
    ensure!(current(&m, &url, &key));
    let link = Uuid::new_v4();
    let (tx, mut outgoing) = mpsc::channel(64);
    m.table
        .lock()
        .add(link, peer, url.clone(), local_authority, tx)?;
    let _registered = Registered(m.clone(), link);
    advertise(&m, &mut socket, &mut cipher).await?;
    let mut pending = Vec::<Route>::new();
    let mut last = Instant::now();
    let mut heart = tokio::time::interval(Duration::from_secs(3));
    loop {
        tokio::select! {
            _ = changed.changed() => ensure!(current(&m, &url, &key)),
            _ = topology.changed() => advertise(&m, &mut socket, &mut cipher).await?,
            _ = heart.tick() => {
                ensure!(last.elapsed() < Duration::from_secs(12) && current(&m, &url, &key));
                socket.send(cipher.seal(&[HEARTBEAT])?).await?;
            }
            msg = socket.recv() => {
                let raw = cipher.open(&msg?)?;
                last = Instant::now();
                match raw.first().copied().context("empty packet")? {
                    HEARTBEAT => {},
                    header @ (MORE | LAST) => {
                        let part: Vec<Route> = serde_json::from_slice(&raw[1..])?;
                        ensure!((1..=16).contains(&part.len()));
                        ensure!(pending.len() + part.len() <= route::MAX_NODES);
                        pending.extend(part);
                        if header == LAST {
                            let routes = std::mem::take(&mut pending);
                            if m.table.lock().replace(m.id, link, routes)? {
                                m.topology.send_modify(|n| *n += 1);
                            }
                        }
                    }
                    _ => m.route(Packet::decode(&raw)?),
                }
            }
            p = outgoing.recv() => {
                let raw = p.context("disabled")?.encode();
                socket.send(cipher.seal(&raw)?).await?;
            }
        }
    }
}
