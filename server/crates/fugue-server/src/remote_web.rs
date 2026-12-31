//! The saved remote hosts' sessions for owner Web Shell pages (`fugue_feishu::web_terminal::remote`).
//!
//! The browser talks only to this server. [`RoutingBridge`] is the web terminal's
//! `ServerBridge`: this machine's terminals, plus, inside the web terminal's owner scope, the
//! terminals of every saved remote host this server reaches through [`RemoteHub`]. The Feishu bot
//! keeps the plain local bridge.
//!
//! A link to a host is the protocol every client speaks to a fugue-server: `/v1/ws` (the token as
//! `?token=` and `Authorization: Bearer`, 8 s to connect) for HTTP, HTTPS and relay hosts, the
//! socket itself for a socket host, and for an SSH host the socket its fugue-server listens on,
//! forwarded over the user's own ssh as the app does (`remote_ssh`): the reasons it fails are the
//! app's ("Failed to launch fugue-server: …", code `auth`, `timeout`, `unreachable` or `ssh`).
//!
//! Over a link: RPC requests (`session.list`, `window.new`, `block.split`, … as the bridge makes
//! them locally), `SubscribeBlock` streams (VT snapshot, output, size notices) forwarded to a
//! page's socket, `PtyInput` / `PtyResize`, and the host's events, which refresh its cached
//! session list (60 ms coalesced) and tell owner pages (`nav`). Ids from a host carry it:
//! `block:<UUID>@<HOSTID>`.
//!
//! Lifecycle, as the app's: links open when an owner page reads its tree (never while no owner
//! page is open). A link that fails, first time or after it was up, keeps trying for as long as
//! the host is saved and not disconnected by hand: 2, 4, 8, 16, 30 s, then every 60 s, each wait
//! ±20 % so hosts never retry in step. A link that was up shows "reconnecting (n)" for its first
//! five tries, then why the last one failed ("Connection lost" when that has no words of its
//! own); a first connect shows its failure at once. A connected link pings its host (`server.ping`) every
//! 15 s: no answer in 10 s and it reconnects, so a half-open connection (a host that slept, a
//! relay tunnel that vanished) never stays "connected". Waiting links try again at once when this
//! machine wakes from sleep, its network addresses change, or an owner page reads the tree after
//! 20 s without one (it was just opened); never more often than every 5 s. Logs say a streak of
//! failures once (then at most every 10 minutes) and that it ended. With no permanent page open,
//! no remote stream and no use for two minutes, every link closes and failures are forgotten.
//! Reasons shown to a page are fixed texts: nothing a socket or URL says (a token in a URL, for
//! one) reaches a page.

use crate::remote_hosts::address::{self, AddressKind};
use crate::remote_hosts::{HostInput, RemoteHost};
use crate::state::ServerState;
use anyhow::{anyhow, Result};
use fugue_feishu::web_terminal::remote::allowed;
use fugue_feishu::ServerBridge;
use fugue_protocol::{
    BlockMetaPayload, BlockSnapshot, Frame, FrameKind, PtyResizePayload, RpcResponse, ServerEvent, SessionSnapshot,
    SnapshotFormat, SubscribeBlockPayload, UnsubscribeBlockPayload,
};
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
const RPC_TIMEOUT: Duration = Duration::from_secs(10);
const IDLE_AFTER: Duration = Duration::from_secs(120);
const REAP_EVERY: Duration = Duration::from_secs(30);
/// Waits before each new try, in seconds: the last one repeats for as long as the host is saved.
const RETRY_DELAYS: [u64; 6] = [2, 4, 8, 16, 30, 60];
/// Tries after a drop shown as "reconnecting (n)"; later ones show why the host is not reached.
const SHOWN_ATTEMPTS: u32 = 5;
/// A connected link's `server.ping`: how often, and how long its answer may take.
const HEARTBEAT_EVERY: Duration = Duration::from_secs(15);
const HEARTBEAT_TIMEOUT: Duration = Duration::from_secs(10);
/// A nudge (wake, network change, a page opened) never starts tries closer together than this.
const NUDGE_MIN_GAP: Duration = Duration::from_secs(5);
/// A page read after this long without one is a page just opened: waiting links try at once.
const COMEBACK_AFTER: Duration = Duration::from_secs(20);
/// How often the wake and network watcher looks.
const WATCH_EVERY: Duration = Duration::from_secs(5);
/// A streak of the same failure is logged again at most this often.
const FAILURE_LOG_EVERY: Duration = Duration::from_secs(600);
const REFRESH_COALESCE: Duration = Duration::from_millis(60);
/// How long a host's installed agents are trusted, and how long its `agent.catalog` may take.
const AGENTS_TTL: Duration = fugue_feishu::web_terminal::agents::LAUNCHERS_TTL;
const CATALOG_TIMEOUT: Duration = Duration::from_secs(30);
/// What a host's server must say it does for each call the web makes there.
const FS_FEATURE: &str = "fs.dirs";
const AGENTS_FEATURE: &str = "agent_launch.v1";
pub const HISTORY_FEATURE: &str = "history_search.v1";
/// `block.deck_transcript` (`fugue_feishu::deck_log::deck_view`).
pub const DECK_FEATURE: &str = "deck_transcript.v1";
/// What a remote block reports as its other client: the hub cannot see the host's clients, so a
/// page opens a remote pane following its size and takes the grid when its user types.
const SOMEONE_ELSE: u64 = u64::MAX;

pub const REASON_REFUSED: &str = "Not connected to fugue-server";
pub const REASON_TIMEOUT: &str = "The request timed out.";
/// What an SSH host shows on a server that cannot dial one (Windows).
pub const REASON_SSH: &str = "SSH hosts connect from the Fugue app.";
pub const REASON_LOST: &str = "Connection lost";
// Why a host could not be reached: the words of the apps' `HostConnectFailure` (Swift), for the
// hosts they dial themselves. The page's Chinese is in `HOST_SAID` (palette.js).
pub const HOST_REFUSED: &str = "Connection refused";
pub const HOST_TIMED_OUT: &str = "Connection timed out";
pub const HOST_NOT_FOUND: &str = "Host name not found";
pub const HOST_UNREACHABLE: &str = "The network cannot reach this host";
pub const HOST_TOKEN: &str = "The token is missing or wrong";
pub const HOST_BEHIND_RELAY: &str = "The relay cannot reach this host";
pub const HOST_NOT_FUGUE: &str = "No Fugue Server at this address";
pub const HOST_INSECURE: &str = "Secure connection failed";

#[derive(Debug, Clone, PartialEq)]
pub enum LinkStatus {
    Connecting,
    Connected,
    Reconnecting(u32),
    /// Why, as the app's status line says it (`None`: "Disconnected").
    Disconnected(Option<Failure>),
}

/// A connect failure: the reason's code (`unreachable`, `timeout`, `auth`, `ssh`) and its text.
#[derive(Debug, Clone, PartialEq)]
pub struct Failure {
    code: &'static str,
    text: std::borrow::Cow<'static, str>,
}

impl Failure {
    const fn fixed(code: &'static str, text: &'static str) -> Self {
        Self { code, text: std::borrow::Cow::Borrowed(text) }
    }
}

impl From<crate::remote_ssh::SshFailure> for Failure {
    fn from(f: crate::remote_ssh::SshFailure) -> Self {
        Self { code: f.code, text: f.text }
    }
}

/// No connection, for a reason that has no better words.
const REFUSED: Failure = Failure::fixed("unreachable", REASON_REFUSED);
const TIMED_OUT: Failure = Failure::fixed("timeout", HOST_TIMED_OUT);
const LOST: Failure = Failure::fixed("unreachable", REASON_LOST);
#[cfg(not(unix))]
const SSH_ELSEWHERE: Failure = Failure::fixed("ssh", REASON_SSH);

/// Why dialing a host's address failed.
fn dial_failure(error: &tokio_tungstenite::tungstenite::Error, tls: bool) -> Failure {
    use tokio_tungstenite::tungstenite::{error::ProtocolError, Error};
    match error {
        Error::Io(e) => io_failure(e, tls),
        Error::Tls(_) => Failure::fixed("unreachable", HOST_INSECURE),
        Error::Http(answer) => status_failure(answer.status().as_u16()),
        // Closed without a word: nothing says what is there.
        Error::Protocol(ProtocolError::HandshakeIncomplete) => REFUSED,
        Error::Protocol(_) | Error::HttpFormat(_) => Failure::fixed("unreachable", HOST_NOT_FUGUE),
        _ => REFUSED,
    }
}

/// An answer that was not the WebSocket's.
fn status_failure(status: u16) -> Failure {
    match status {
        401 | 403 => Failure::fixed("auth", HOST_TOKEN),
        // The relay's: the host has no tunnel open there, or its tunnel does not answer.
        502..=504 => Failure::fixed("unreachable", HOST_BEHIND_RELAY),
        _ => Failure::fixed("unreachable", HOST_NOT_FUGUE),
    }
}

/// `tls`: the address is https, whose handshake reports its failures as this kind of error too.
fn io_failure(error: &std::io::Error, tls: bool) -> Failure {
    use std::io::ErrorKind;
    // No error kind of its own: the resolver's texts on Unix, WSAHOST_NOT_FOUND and its
    // neighbours on Windows.
    let unknown_name = error.to_string().starts_with("failed to lookup address")
        || cfg!(windows) && matches!(error.raw_os_error(), Some(11001..=11004));
    let text = match error.kind() {
        _ if unknown_name => HOST_NOT_FOUND,
        ErrorKind::ConnectionRefused => HOST_REFUSED,
        ErrorKind::TimedOut => return TIMED_OUT,
        ErrorKind::HostUnreachable | ErrorKind::NetworkUnreachable | ErrorKind::NetworkDown => HOST_UNREACHABLE,
        ErrorKind::InvalidData | ErrorKind::UnexpectedEof if tls => HOST_INSECURE,
        // A socket path with nothing there.
        ErrorKind::NotFound => HOST_NOT_FUGUE,
        _ => return REFUSED,
    };
    Failure::fixed("unreachable", text)
}

type Reply = Box<dyn FnOnce(Result<Value, String>) + Send>;

/// Thousandths of the real time the retry, heartbeat and nudge timings take (1000: as written).
/// Tests shorten them; nothing else changes it.
static TIME_SCALE: AtomicU64 = AtomicU64::new(1000);

/// Runs this process's retry, heartbeat and nudge timings at `permille` thousandths of their
/// length (tests that wait for a backoff to grow). Connect timeouts keep their length.
pub fn set_time_scale_for_tests(permille: u64) {
    TIME_SCALE.store(permille.max(1), Ordering::Relaxed);
}

fn scaled(d: Duration) -> Duration {
    d * TIME_SCALE.load(Ordering::Relaxed) as u32 / 1000
}

/// The wait before try `attempt` (1 for the first retry), before jitter.
pub fn retry_delay(attempt: u32) -> Duration {
    let i = (attempt.max(1) as usize - 1).min(RETRY_DELAYS.len() - 1);
    Duration::from_secs(RETRY_DELAYS[i])
}

/// `d` give or take 20 %, so links that failed together do not retry together.
fn jittered(d: Duration) -> Duration {
    let r = (uuid::Uuid::new_v4().as_u128() % 401) as u32; // 0..=400
    d * (800 + r) / 1000
}

/// Whether the machine slept between two looks: the wall clock moved on much further than the
/// monotonic clock, which stands still while it sleeps.
pub fn slept_between(wall: Duration, monotonic: Duration) -> bool {
    wall > monotonic + Duration::from_secs(10)
}

/// The machine's up interfaces and their addresses, as one number: it changes when the network
/// does (Wi-Fi joined, VPN up or down, a cable out).
#[cfg(unix)]
fn network_signature() -> u64 {
    use std::hash::{Hash, Hasher};
    let mut seen: Vec<(String, Vec<u8>)> = Vec::new();
    // SAFETY: getifaddrs fills a list that is read here and freed with freeifaddrs.
    unsafe {
        let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut head) != 0 {
            return 0;
        }
        let mut cur = head;
        while !cur.is_null() {
            let ifa = &*cur;
            cur = ifa.ifa_next;
            if ifa.ifa_addr.is_null() || ifa.ifa_flags & (libc::IFF_UP as libc::c_uint) == 0 {
                continue;
            }
            let family = (*ifa.ifa_addr).sa_family as i32;
            let bytes: Vec<u8> = match family {
                libc::AF_INET => {
                    let a = &*(ifa.ifa_addr as *const libc::sockaddr_in);
                    a.sin_addr.s_addr.to_ne_bytes().to_vec()
                }
                libc::AF_INET6 => {
                    let a = &*(ifa.ifa_addr as *const libc::sockaddr_in6);
                    a.sin6_addr.s6_addr.to_vec()
                }
                _ => continue,
            };
            let name = std::ffi::CStr::from_ptr(ifa.ifa_name).to_string_lossy().into_owned();
            seen.push((name, bytes));
        }
        libc::freeifaddrs(head);
    }
    seen.sort();
    let mut h = std::collections::hash_map::DefaultHasher::new();
    seen.hash(&mut h);
    h.finish()
}

#[cfg(not(unix))]
fn network_signature() -> u64 {
    0
}

/// A link's failures as the log tells them: the first of a streak, the same one again at most
/// every [`FAILURE_LOG_EVERY`], another kind at once, and the streak's end.
#[derive(Default)]
struct FailureLog {
    code: Option<&'static str>,
    logged_at: Option<Instant>,
    count: u32,
}

impl FailureLog {
    fn failed(&mut self, host: &str, failure: &Failure, attempt: u32) {
        self.count += 1;
        let again = self.code == Some(failure.code)
            && self.logged_at.is_some_and(|at| at.elapsed() < FAILURE_LOG_EVERY);
        if again {
            return;
        }
        if self.code == Some(failure.code) {
            tracing::info!(host = %host, code = failure.code, attempts = self.count, "remote host: still not reached; retrying");
        } else {
            tracing::info!(host = %host, code = failure.code, reason = %failure.text, attempt, "remote host: connect failed; retrying");
        }
        self.code = Some(failure.code);
        self.logged_at = Some(Instant::now());
    }

    fn connected(&mut self, host: &str) {
        if self.count > 0 {
            tracing::info!(host = %host, attempts = self.count, "remote host: reconnected");
        }
        *self = Self::default();
    }
}

struct Stream {
    /// The block as the page names it (`…@HOST`) and as the host does.
    block_id: String,
    raw_block: String,
    sub_id: u64,
    tx: mpsc::Sender<Frame>,
}

/// A host's installed coding agents, read with its `agent.catalog` (which can take seconds) and
/// kept for [`AGENTS_TTL`], as the web terminal keeps this machine's.
#[derive(Default)]
struct AgentCache {
    agents: Vec<fugue_feishu::web_terminal::agents::AgentLauncher>,
    fetched: Option<Instant>,
    refreshing: bool,
}

/// One saved host's link.
struct Link {
    host_id: String,
    /// The host as it was saved when the link was made: a new address or token makes a new link.
    fingerprint: String,
    status: Mutex<LinkStatus>,
    out: Mutex<Option<mpsc::UnboundedSender<Frame>>>,
    pending: Mutex<HashMap<String, Reply>>,
    streams: Mutex<HashMap<u32, Stream>>,
    // Page subscriber -> (link stream, host block). No PTY data for a conversation.
    deck_views: Mutex<HashMap<u64, (u32, String)>>,
    sessions: RwLock<Vec<SessionSnapshot>>,
    /// The host's blocks (its own ids) showing the alternate screen, from their streams.
    alt: Mutex<HashMap<String, bool>>,
    /// What the host's server says it does (`server.info` / `server.version` `features`) and its
    /// home folder, read once connected: calls it lacks are refused here with a clear reason.
    features: RwLock<Option<std::collections::HashSet<String>>>,
    home: RwLock<String>,
    /// The coding agents installed on the host (its `agent.catalog`), for the page's launchers.
    agents: Mutex<AgentCache>,
    next_rpc: AtomicU64,
    refreshing: AtomicBool,
    closed: AtomicBool,
    /// Wakes the link's task to stop (Disconnect, removal, idle).
    stop: tokio::sync::Notify,
    /// Wakes the link's task to check now: a waiting link tries again, a connected one pings.
    nudge: tokio::sync::Notify,
    /// When the link last tried to connect (nudges keep [`NUDGE_MIN_GAP`] from it).
    last_attempt: Mutex<Instant>,
    /// A heartbeat ping is out.
    beating: AtomicBool,
    failures: Mutex<FailureLog>,
}

impl Link {
    fn new(host_id: &str, fingerprint: String, status: LinkStatus) -> Arc<Self> {
        Arc::new(Self {
            host_id: host_id.to_string(),
            fingerprint,
            status: Mutex::new(status),
            out: Mutex::new(None),
            pending: Mutex::new(HashMap::new()),
            streams: Mutex::new(HashMap::new()),
            deck_views: Mutex::new(HashMap::new()),
            sessions: RwLock::new(Vec::new()),
            alt: Mutex::new(HashMap::new()),
            features: RwLock::new(None),
            home: RwLock::new(String::new()),
            agents: Mutex::new(AgentCache::default()),
            next_rpc: AtomicU64::new(1),
            refreshing: AtomicBool::new(false),
            closed: AtomicBool::new(false),
            stop: tokio::sync::Notify::new(),
            nudge: tokio::sync::Notify::new(),
            last_attempt: Mutex::new(Instant::now()),
            beating: AtomicBool::new(false),
            failures: Mutex::new(FailureLog::default()),
        })
    }

    /// Sets the status; owner pages hear of a change.
    fn set_status(&self, status: LinkStatus, hub: &RemoteHub) {
        let changed = {
            let mut current = self.status.lock();
            let changed = *current != status;
            *current = status;
            changed
        };
        if changed {
            hub.notify();
        }
    }

    /// One `server.ping` (at most one out at a time): no answer within the heartbeat timeout
    /// wakes `dead`. A host that refuses the call (a server without it) answered, so it is alive.
    fn heartbeat(self: &Arc<Self>, dead: &Arc<tokio::sync::Notify>) {
        if self.beating.swap(true, Ordering::AcqRel) {
            return;
        }
        let (link, dead) = (Arc::clone(self), Arc::clone(dead));
        tokio::spawn(async move {
            let answer = link.call_within("server.ping", json!({}), scaled(HEARTBEAT_TIMEOUT)).await;
            link.beating.store(false, Ordering::Release);
            if matches!(&answer, Err(e) if e == REASON_TIMEOUT) {
                tracing::info!(host = %link.host_id, "remote host: no answer to ping; reconnecting");
                dead.notify_one();
            }
        });
    }

    fn status(&self) -> LinkStatus {
        self.status.lock().clone()
    }

    fn connected(&self) -> bool {
        *self.status.lock() == LinkStatus::Connected && self.out.lock().is_some()
    }

    fn send(&self, frame: Frame) -> bool {
        self.out.lock().as_ref().is_some_and(|out| out.send(frame).is_ok())
    }

    /// Sends an RPC; `reply` hears its answer, or the link going down.
    fn request(&self, method: &str, params: Value, reply: Reply) {
        let id = format!("w{}", self.next_rpc.fetch_add(1, Ordering::Relaxed));
        let frame = match Frame::json(FrameKind::RpcRequest, 0, &json!({ "id": id, "method": method, "params": params })) {
            Ok(frame) => frame,
            Err(err) => return reply(Err(err.to_string())),
        };
        self.pending.lock().insert(id.clone(), reply);
        if !self.send(frame) {
            if let Some(reply) = self.pending.lock().remove(&id) {
                reply(Err("offline: the host is not connected".into()));
            }
        }
    }

    /// An RPC answered on this (blocking) thread. Never call it on an async worker.
    fn call_blocking(&self, method: &str, params: Value) -> Result<Value> {
        if !self.connected() {
            return Err(anyhow!("offline: the host is not connected"));
        }
        let (tx, rx) = std::sync::mpsc::channel();
        self.request(method, params, Box::new(move |r| {
            let _ = tx.send(r);
        }));
        match rx.recv_timeout(RPC_TIMEOUT) {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(message)) if message.starts_with("offline:") => Err(anyhow!("{message}")),
            Ok(Err(message)) => Err(anyhow!("remote: {message}")),
            Err(_) => Err(anyhow!("timeout: {REASON_TIMEOUT}")),
        }
    }

    async fn call(&self, method: &str, params: Value) -> Result<Value, String> {
        self.call_within(method, params, RPC_TIMEOUT).await
    }

    async fn call_within(&self, method: &str, params: Value, wait: Duration) -> Result<Value, String> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.request(method, params, Box::new(move |r| {
            let _ = tx.send(r);
        }));
        match tokio::time::timeout(wait, rx).await {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err("the link closed".into()),
            Err(_) => Err(REASON_TIMEOUT.into()),
        }
    }

    /// Notes the host's features and home from its `server.info` (or `server.version`) answer.
    fn set_info(&self, info: &Value) {
        let features = info
            .get("features")
            .and_then(Value::as_array)
            .map(|list| list.iter().filter_map(|f| f.as_str().map(String::from)).collect())
            .unwrap_or_default();
        *self.features.write() = Some(features);
        if let Some(home) = info.get("home_dir").and_then(Value::as_str) {
            *self.home.write() = home.to_string();
        }
    }

    /// Whether the host's server does `feature` (an unknown host, one that never said, does not).
    fn has(&self, feature: &str) -> bool {
        self.features.read().as_ref().is_some_and(|f| f.contains(feature))
    }

    fn set_sessions(&self, list: &Value) {
        let mut sessions = Vec::new();
        for raw in list.get("sessions").and_then(Value::as_array).into_iter().flatten() {
            let mut tagged = raw.clone();
            tag_ids(&mut tagged, &self.host_id);
            if let Ok(session) = serde_json::from_value::<SessionSnapshot>(tagged) {
                sessions.push(session);
            }
        }
        // Streams of blocks the host closed end, as a closed local terminal's do.
        let live: std::collections::HashSet<String> = sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .flat_map(|w| w.blocks.iter())
            .map(|b| b.block_id.clone())
            .collect();
        *self.sessions.write() = sessions;
        self.drop_streams(|s| !live.contains(&s.block_id));
    }

    fn note_size(&self, raw: &str, cols: u16, rows: u16) {
        let tagged = format!("{raw}@{}", self.host_id);
        let mut sessions = self.sessions.write();
        for block in sessions.iter_mut().flat_map(|s| s.windows.iter_mut()).flat_map(|w| w.blocks.iter_mut()) {
            if block.block_id.eq_ignore_ascii_case(&tagged) {
                block.cols = cols;
                block.rows = rows;
            }
        }
    }

    fn refresh_blocking(&self) {
        if let Ok(list) = self.call_blocking("session.list", json!({})) {
            self.set_sessions(&list);
        }
    }

    fn report_deck_view(&self, stream: u32, block: Option<&str>) {
        // Older hosts require a view_id and ignore this form without changing focus.
        self.request("window.note_view", json!({"stream_id":stream, "block_id":block}), Box::new(|_| {}));
    }

    /// Ends the streams `which` picks: their pages are told the terminal is gone.
    fn drop_streams(&self, which: impl Fn(&Stream) -> bool) {
        let gone: Vec<(u32, Stream)> = {
            let mut streams = self.streams.lock();
            let ids: Vec<u32> = streams.iter().filter(|(_, s)| which(s)).map(|(id, _)| *id).collect();
            ids.into_iter().filter_map(|id| streams.remove(&id).map(|s| (id, s))).collect()
        };
        for (stream_id, stream) in gone {
            let payload = UnsubscribeBlockPayload { block_id: stream.raw_block.clone(), stream_id };
            if let Ok(frame) = Frame::json(FrameKind::UnsubscribeBlock, 0, &payload) {
                self.send(frame);
            }
        }
    }

    /// After the connection ended: waiting calls fail, streams end, the sessions are gone.
    fn teardown(&self) {
        *self.out.lock() = None;
        let pending: Vec<Reply> = self.pending.lock().drain().map(|(_, r)| r).collect();
        for reply in pending {
            reply(Err("offline: the host disconnected".into()));
        }
        self.streams.lock().clear();
        self.sessions.write().clear();
        self.alt.lock().clear();
    }

    fn handle(&self, frame: Frame, hub: &Arc<RemoteHub>, link: &Arc<Link>) {
        match frame.kind {
            FrameKind::RpcResponse => {
                let Ok(resp) = serde_json::from_slice::<RpcResponse>(&frame.payload) else { return };
                let Some(reply) = self.pending.lock().remove(&resp.id) else { return };
                if resp.ok {
                    reply(Ok(resp.result.unwrap_or(Value::Null)));
                } else {
                    reply(Err(resp.error.unwrap_or_else(|| "the host refused".into())));
                }
            }
            FrameKind::Event => {
                let Ok(event) = serde_json::from_slice::<ServerEvent>(&frame.payload) else { return };
                if event.event == "block.closed" {
                    if let Some(raw) = event.block_id.as_deref() {
                        self.drop_streams(|s| s.raw_block == raw);
                    }
                }
                if changes_nav(&event.event) {
                    hub.schedule_refresh(link);
                }
            }
            FrameKind::SnapshotBegin
            | FrameKind::SnapshotChunk
            | FrameKind::SnapshotReady
            | FrameKind::PtyOutput
            | FrameKind::BlockMeta => {
                let target = {
                    let streams = self.streams.lock();
                    streams.get(&frame.stream_id).map(|s| (s.tx.clone(), s.raw_block.clone()))
                };
                let Some((tx, raw)) = target else { return };
                let bytes = match frame.kind {
                    FrameKind::SnapshotChunk => Some(&frame.payload[..]),
                    FrameKind::PtyOutput => frame.unpack_pty_output().map(|(_, d)| d),
                    _ => None,
                };
                if let Some(alt) = bytes.and_then(alt_screen_change) {
                    self.alt.lock().insert(raw.clone(), alt);
                }
                // The host's size notices keep the cached size current: a page opening the pane
                // follows the size the host's terminal has now, not the one it was listed with.
                if frame.kind == FrameKind::BlockMeta {
                    if let Some(size) = serde_json::from_slice::<BlockMetaPayload>(&frame.payload).ok().and_then(|m| m.pty_size) {
                        self.note_size(&raw, size.cols, size.rows);
                    }
                }
                // A page that cannot keep up loses its stream, as a slow local subscriber does.
                if tx.try_send(frame.clone()).is_err() {
                    let stream_id = frame.stream_id;
                    let streams = self.streams.lock().remove(&stream_id);
                    if let Some(stream) = streams {
                        let payload = UnsubscribeBlockPayload { block_id: stream.raw_block, stream_id };
                        if let Ok(frame) = Frame::json(FrameKind::UnsubscribeBlock, 0, &payload) {
                            self.send(frame);
                        }
                    }
                }
            }
            _ => {}
        }
    }
}

/// The host events that change what an owner page's tree shows (as `web_shell_rpc`'s).
fn changes_nav(event: &str) -> bool {
    matches!(event.split_once('.').map(|(area, _)| area), Some("session" | "window"))
        || matches!(
            event,
            "block.created" | "block.closed" | "block.focused" | "block.meta_changed" | "block.activity_changed"
                | "terminal.child_exited"
        )
}

/// The last alternate-screen switch in `bytes` (`?1049`, `?1047`, `?47`), if any.
fn alt_screen_change(bytes: &[u8]) -> Option<bool> {
    let mut last: Option<(usize, bool)> = None;
    for (needle, on) in [
        (&b"\x1b[?1049h"[..], true),
        (&b"\x1b[?1049l"[..], false),
        (&b"\x1b[?1047h"[..], true),
        (&b"\x1b[?1047l"[..], false),
        (&b"\x1b[?47h"[..], true),
        (&b"\x1b[?47l"[..], false),
    ] {
        if let Some(at) = bytes.windows(needle.len()).rposition(|w| w == needle) {
            if last.is_none_or(|(i, _)| at > i) {
                last = Some((at, on));
            }
        }
    }
    last.map(|(_, on)| on)
}

/// The id prefixes a host's ids carry (`block:…`): only those values are tagged.
const ID_PREFIXES: &[&str] = &["session:", "window:", "block:", "split:", "layer:", "float:", "floating:"];

/// Appends `@host` to every id in a host's snapshot or answer (keys `*_id`, lists `*_ids`).
pub fn tag_ids(value: &mut Value, host: &str) {
    match value {
        Value::Object(map) => {
            for (key, v) in map.iter_mut() {
                match v {
                    Value::String(s) if key.ends_with("_id") || key == "id" => {
                        // Layer and split ids may be bare UUIDs (the app's group ids, splits made
                        // by moves): those keys' values are ids whatever they look like.
                        let bare_id = matches!(key.as_str(), "layer_id" | "split_id") && !s.is_empty();
                        if (bare_id || ID_PREFIXES.iter().any(|p| s.starts_with(p))) && !s.contains('@') {
                            s.push('@');
                            s.push_str(host);
                        }
                    }
                    // A dock anchor's `siblings` are block ids.
                    Value::Array(items) if key.ends_with("_ids") || key == "siblings" => {
                        for item in items.iter_mut() {
                            if let Value::String(s) = item {
                                if ID_PREFIXES.iter().any(|p| s.starts_with(p)) && !s.contains('@') {
                                    s.push('@');
                                    s.push_str(host);
                                }
                            }
                        }
                    }
                    other => tag_ids(other, host),
                }
            }
        }
        Value::Array(items) => {
            for item in items {
                tag_ids(item, host);
            }
        }
        _ => {}
    }
}

/// A remote id as `(the host's own id, host id)`.
pub fn split_id(id: &str) -> Option<(&str, &str)> {
    id.rsplit_once('@').filter(|(raw, host)| !raw.is_empty() && !host.is_empty())
}

fn fingerprint(host: &RemoteHost) -> String {
    format!("{}\u{1}{}\u{1}{}", host.address, host.kind.as_str(), host.token.as_deref().unwrap_or(""))
}

fn query_encode(raw: &str) -> String {
    raw.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// Frames to and from a host, whatever carries them.
struct Transport {
    out: mpsc::UnboundedSender<Frame>,
    incoming: mpsc::Receiver<Frame>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
    /// An SSH host's forward, ended with the transport.
    #[cfg(unix)]
    _tunnel: Option<crate::remote_ssh::Tunnel>,
}

impl Drop for Transport {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}

/// Frames over a connected socket (a socket host's, or an SSH host's forward).
#[cfg(unix)]
fn socket_transport(
    socket: tokio::net::UnixStream,
    out: mpsc::UnboundedSender<Frame>,
    mut out_rx: mpsc::UnboundedReceiver<Frame>,
    in_tx: mpsc::Sender<Frame>,
    incoming: mpsc::Receiver<Frame>,
    tunnel: Option<crate::remote_ssh::Tunnel>,
) -> Transport {
    let (mut read_half, mut write_half) = socket.into_split();
    let writer = tokio::spawn(async move {
        while let Some(frame) = out_rx.recv().await {
            if frame.write_to(&mut write_half).await.is_err() {
                break;
            }
        }
    });
    let reader = tokio::spawn(async move {
        while let Ok(Some(frame)) = Frame::read_from(&mut read_half).await {
            if in_tx.send(frame).await.is_err() {
                break;
            }
        }
    });
    Transport { out, incoming, tasks: vec![writer, reader], _tunnel: tunnel }
}

/// How long a first connection to `host` may take, before its first answers.
fn connect_budget(host: &RemoteHost) -> Duration {
    match host.kind {
        AddressKind::Ssh => crate::remote_ssh::CONNECT_TIMEOUT,
        _ => CONNECT_TIMEOUT,
    }
}

/// `runtime_dir`: this server's, where an SSH host's control and forwarded sockets go.
async fn open_transport(host: &RemoteHost, runtime_dir: &std::path::Path) -> Result<Transport, Failure> {
    let (out, mut out_rx) = mpsc::unbounded_channel::<Frame>();
    let (in_tx, incoming) = mpsc::channel::<Frame>(4096);
    match host.kind {
        AddressKind::Http | AddressKind::Https => {
            use futures_util::{SinkExt, StreamExt};
            use tokio_tungstenite::tungstenite::client::IntoClientRequest;
            use tokio_tungstenite::tungstenite::http::HeaderValue;
            use tokio_tungstenite::tungstenite::Message;
            let home = std::env::var("HOME").ok();
            let parsed = address::parse(&host.address, home.as_deref()).map_err(|_| REFUSED)?;
            let mut url = parsed.ws_url.ok_or(REFUSED)?;
            let token = host.token.clone().unwrap_or_default();
            if !token.is_empty() {
                url.push_str(if url.contains('?') { "&token=" } else { "?token=" });
                url.push_str(&query_encode(&token));
            }
            let mut request = url.as_str().into_client_request().map_err(|_| REFUSED)?;
            if !token.is_empty() {
                if let Ok(v) = HeaderValue::from_str(&format!("Bearer {token}")) {
                    request.headers_mut().insert("Authorization", v);
                }
            }
            let ws = match tokio::time::timeout(CONNECT_TIMEOUT, tokio_tungstenite::connect_async(request)).await {
                Err(_) => return Err(TIMED_OUT),
                Ok(Err(e)) => return Err(dial_failure(&e, url.starts_with("wss:"))),
                Ok(Ok((ws, _))) => ws,
            };
            let (mut sink, mut stream) = ws.split();
            let writer = tokio::spawn(async move {
                while let Some(frame) = out_rx.recv().await {
                    let Ok(bytes) = frame.encode() else { continue };
                    if sink.send(Message::Binary(bytes)).await.is_err() {
                        break;
                    }
                }
                let _ = sink.close().await;
            });
            let reader = tokio::spawn(async move {
                while let Some(Ok(msg)) = stream.next().await {
                    match msg {
                        Message::Binary(data) => match Frame::decode(&data) {
                            Ok(frame) => {
                                if in_tx.send(frame).await.is_err() {
                                    break;
                                }
                            }
                            Err(_) => break,
                        },
                        Message::Close(_) => break,
                        _ => {}
                    }
                }
            });
            Ok(Transport {
                out,
                incoming,
                tasks: vec![writer, reader],
                #[cfg(unix)]
                _tunnel: None,
            })
        }
        #[cfg(unix)]
        AddressKind::UnixSocket => {
            let connect = tokio::net::UnixStream::connect(&host.address);
            let socket = match tokio::time::timeout(CONNECT_TIMEOUT, connect).await {
                Err(_) => return Err(TIMED_OUT),
                Ok(Err(e)) => return Err(io_failure(&e, false)),
                Ok(Ok(socket)) => socket,
            };
            Ok(socket_transport(socket, out, out_rx, in_tx, incoming, None))
        }
        // The user's ssh: probe, forward, then the forward's socket (`remote_ssh`).
        #[cfg(unix)]
        AddressKind::Ssh => {
            let target = crate::remote_ssh::SshTarget::parse(&host.address)
                .ok_or_else(|| Failure::fixed("address", "Enter a valid SSH address, such as ssh://user@host."))?;
            let dir = runtime_dir.to_path_buf();
            let connected = tokio::task::spawn_blocking(move || crate::remote_ssh::connect(&dir, &target))
                .await
                .map_err(|_| REFUSED)?
                .map_err(Failure::from)?;
            let (tunnel, stream) = connected;
            let socket = stream
                .set_nonblocking(true)
                .and_then(|()| tokio::net::UnixStream::from_std(stream))
                .map_err(|_| REFUSED)?;
            Ok(socket_transport(socket, out, out_rx, in_tx, incoming, Some(tunnel)))
        }
        #[cfg(not(unix))]
        AddressKind::Ssh => {
            let _ = runtime_dir;
            Err(SSH_ELSEWHERE)
        }
        #[allow(unreachable_patterns)]
        _ => Err(REFUSED),
    }
}

pub struct RemoteHub {
    state: Weak<ServerState>,
    links: Mutex<HashMap<String, Arc<Link>>>,
    next_stream: AtomicU32,
    last_used: Mutex<Instant>,
    reaper: OnceLock<()>,
}

impl RemoteHub {
    pub fn new(state: Weak<ServerState>) -> Arc<Self> {
        Arc::new(Self {
            state,
            links: Mutex::new(HashMap::new()),
            next_stream: AtomicU32::new(1),
            last_used: Mutex::new(Instant::now()),
            reaper: OnceLock::new(),
        })
    }

    fn notify(&self) {
        if let Some(state) = self.state.upgrade() {
            state.feishu().web_terminal().notify_nav_changed();
        }
    }

    fn touch(self: &Arc<Self>) {
        let idle = std::mem::replace(&mut *self.last_used.lock(), Instant::now()).elapsed();
        if idle >= scaled(COMEBACK_AFTER) {
            // A page just opened (or came back): hosts waiting to retry try now.
            self.nudge_all();
        }
        if tokio::runtime::Handle::try_current().is_ok() && self.reaper.set(()).is_ok() {
            let weak = Arc::downgrade(self);
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(REAP_EVERY).await;
                    let Some(hub) = weak.upgrade() else { break };
                    hub.reap_idle();
                }
            });
            let weak = Arc::downgrade(self);
            tokio::spawn(async move { Self::watch_wake_and_network(weak).await });
        }
    }

    /// Nudges every link when the machine woke from sleep or its network addresses changed.
    async fn watch_wake_and_network(hub: Weak<Self>) {
        let mut wall = std::time::SystemTime::now();
        let mut mono = Instant::now();
        let mut network = network_signature();
        loop {
            tokio::time::sleep(WATCH_EVERY).await;
            let Some(hub) = hub.upgrade() else { break };
            let slept = slept_between(wall.elapsed().unwrap_or_default(), mono.elapsed());
            let now_network = network_signature();
            let changed = now_network != network;
            (wall, mono, network) = (std::time::SystemTime::now(), Instant::now(), now_network);
            if (slept || changed) && !hub.links.lock().is_empty() {
                tracing::info!(slept, network_changed = changed, "remote hosts: checking links now");
                hub.nudge_all();
            }
        }
    }

    /// Closes every link when no owner page is open, nothing streams and nothing used them lately.
    fn reap_idle(&self) {
        let pages = self
            .state
            .upgrade()
            .map(|s| s.feishu().web_terminal().active_permanent_sessions())
            .unwrap_or(0);
        let links: Vec<Arc<Link>> = self.links.lock().values().cloned().collect();
        let streaming = links.iter().any(|l| !l.streams.lock().is_empty());
        if pages > 0 || streaming || self.last_used.lock().elapsed() < IDLE_AFTER || links.is_empty() {
            return;
        }
        tracing::info!(hosts = links.len(), "remote hosts: closing idle web links");
        self.close_all();
    }

    pub fn close_all(&self) {
        let links: Vec<Arc<Link>> = self.links.lock().drain().map(|(_, l)| l).collect();
        for link in links {
            Self::close_link(&link);
        }
    }

    fn close_link(link: &Arc<Link>) {
        link.closed.store(true, Ordering::Release);
        link.stop.notify_one();
        link.teardown();
    }

    /// This server's runtime directory (where SSH hosts' sockets go).
    fn runtime_dir(&self) -> std::path::PathBuf {
        self.state.upgrade().map(|s| s.runtime_dir.clone()).unwrap_or_else(std::env::temp_dir)
    }

    /// A link that goes for good (its host removed, or moved to another address): an SSH host's
    /// ControlMaster ends too (`ssh -O exit`), off this thread.
    fn retire_link(&self, link: &Arc<Link>) {
        Self::close_link(link);
        let address = link.fingerprint.split('\u{1}').next().unwrap_or("");
        if let Some(target) = crate::remote_ssh::SshTarget::parse(address) {
            #[cfg(unix)]
            {
                let dir = self.runtime_dir();
                std::thread::spawn(move || crate::remote_ssh::stop_master(&dir, &target));
            }
            #[cfg(not(unix))]
            let _ = target;
        }
    }

    fn registry_hosts(&self) -> Vec<RemoteHost> {
        self.state
            .upgrade()
            .map(|s| s.remote_hosts().list().into_iter().map(|(h, _)| h).collect())
            .unwrap_or_default()
    }

    /// The saved hosts with their links (made, and connecting, for hosts that have none).
    fn sync_hosts(self: &Arc<Self>) -> Vec<(RemoteHost, Arc<Link>)> {
        let hosts = self.registry_hosts();
        let mut links = self.links.lock();
        let ids: std::collections::HashSet<String> = hosts.iter().map(|h| h.id.to_uppercase()).collect();
        let stale: Vec<String> = links.keys().filter(|k| !ids.contains(*k)).cloned().collect();
        for key in stale {
            if let Some(link) = links.remove(&key) {
                self.retire_link(&link);
            }
        }
        let mut out = Vec::new();
        for host in hosts {
            let key = host.id.to_uppercase();
            let print = fingerprint(&host);
            let current = links.get(&key).filter(|l| l.fingerprint == print).cloned();
            let link = match current {
                Some(link) => link,
                None => {
                    if let Some(old) = links.remove(&key) {
                        if old.fingerprint.split('\u{1}').next() != Some(host.address.as_str()) {
                            self.retire_link(&old);
                        } else {
                            Self::close_link(&old);
                        }
                    }
                    let link = self.start_link(&host, print);
                    links.insert(key, Arc::clone(&link));
                    link
                }
            };
            out.push((host, link));
        }
        out
    }

    fn start_link(self: &Arc<Self>, host: &RemoteHost, print: String) -> Arc<Link> {
        if tokio::runtime::Handle::try_current().is_err() {
            return Link::new(&host.id, print, LinkStatus::Disconnected(None));
        }
        let link = Link::new(&host.id, print, LinkStatus::Connecting);
        let (hub, task_link, host) = (Arc::clone(self), Arc::clone(&link), host.clone());
        tokio::spawn(async move { hub.run_link(task_link, host).await });
        link
    }

    async fn run_link(self: Arc<Self>, link: Arc<Link>, host: RemoteHost) {
        let mut ever = false;
        let mut attempt: u32 = 0;
        let runtime_dir = self.runtime_dir();
        loop {
            if link.closed.load(Ordering::Acquire) {
                return;
            }
            *link.last_attempt.lock() = Instant::now();
            let failure = match open_transport(&host, &runtime_dir).await {
                Ok(mut transport) => {
                    *link.out.lock() = Some(transport.out.clone());
                    // This connection's end (no first answer, no answer to a ping): its own
                    // notify, so a late wake never ends the next connection or a wait.
                    let dead = Arc::new(tokio::sync::Notify::new());
                    let (hub, l, first_dead) = (Arc::clone(&self), Arc::clone(&link), Arc::clone(&dead));
                    let first = tokio::spawn(async move {
                        // What the host's server does (older servers lack `server.info`).
                        match l.call("server.info", json!({})).await {
                            Ok(info) => l.set_info(&info),
                            // A host that takes the connection but never answers is not reached.
                            Err(e) if e == REASON_TIMEOUT => return first_dead.notify_one(),
                            Err(_) => {
                                if let Ok(version) = l.call("server.version", json!({})).await {
                                    l.set_info(&version);
                                }
                            }
                        }
                        match l.call("session.list", json!({})).await {
                            Ok(list) => {
                                l.set_sessions(&list);
                                // The page's socket may have stayed local while this link reconnected.
                                for (stream, block) in l.deck_views.lock().values() {
                                    l.report_deck_view(*stream, Some(block));
                                }
                                l.failures.lock().connected(&l.host_id);
                                l.set_status(LinkStatus::Connected, &hub);
                                hub.refresh_agents(&l);
                            }
                            // A host that takes the connection but never answers is not reached.
                            Err(_) => first_dead.notify_one(),
                        }
                    });
                    let every = scaled(HEARTBEAT_EVERY);
                    let mut beat = tokio::time::interval_at(tokio::time::Instant::now() + every, every);
                    beat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                    let mut died = false;
                    loop {
                        tokio::select! {
                            frame = transport.incoming.recv() => match frame {
                                Some(frame) => link.handle(frame, &self, &link),
                                None => break,
                            },
                            _ = link.stop.notified() => break,
                            _ = dead.notified() => {
                                died = true;
                                break;
                            }
                            _ = beat.tick() => link.heartbeat(&dead),
                            _ = link.nudge.notified() => link.heartbeat(&dead),
                        }
                    }
                    first.abort();
                    drop(transport);
                    let was_connected = link.status() == LinkStatus::Connected;
                    link.teardown();
                    if link.closed.load(Ordering::Acquire) {
                        return;
                    }
                    // An SSH host whose connection went silent: its ControlMaster may hold a dead
                    // connection, which the next try would go through; end it first.
                    #[cfg(unix)]
                    if died {
                        if let Some(target) = crate::remote_ssh::SshTarget::parse(&host.address) {
                            let dir = runtime_dir.clone();
                            let _ = tokio::task::spawn_blocking(move || crate::remote_ssh::stop_master(&dir, &target)).await;
                        }
                    }
                    #[cfg(not(unix))]
                    let _ = died;
                    if was_connected {
                        ever = true;
                        attempt = 0;
                        tracing::info!(host = %link.host_id, "remote host: connection lost; reconnecting");
                        LOST
                    } else {
                        REFUSED
                    }
                }
                Err(failure) => failure,
            };
            if link.closed.load(Ordering::Acquire) {
                // A link closed meanwhile (Disconnect, removal) keeps the state it was given.
                return;
            }
            attempt += 1;
            link.failures.lock().failed(&link.host_id, &failure, attempt);
            let status = if ever && attempt <= SHOWN_ATTEMPTS {
                LinkStatus::Reconnecting(attempt)
            } else if ever && failure == REFUSED {
                LinkStatus::Disconnected(Some(LOST))
            } else {
                LinkStatus::Disconnected(Some(failure))
            };
            link.set_status(status, &self);
            let mut until = tokio::time::Instant::now() + jittered(scaled(retry_delay(attempt)));
            loop {
                tokio::select! {
                    _ = tokio::time::sleep_until(until) => break,
                    // One that comes too soon after the last try is not lost: it brings the next
                    // try forward to when it may be.
                    _ = link.nudge.notified() => {
                        let soonest = *link.last_attempt.lock() + scaled(NUDGE_MIN_GAP);
                        until = until.min(tokio::time::Instant::from_std(soonest));
                    }
                    _ = link.stop.notified() => {
                        if link.closed.load(Ordering::Acquire) {
                            return;
                        }
                    }
                }
            }
        }
    }

    /// Every link checks now: waiting ones try again, connected ones ping (the machine woke, its
    /// network changed, a page was opened).
    pub fn nudge_all(&self) {
        for link in self.links.lock().values() {
            link.nudge.notify_one();
        }
    }

    fn schedule_refresh(self: &Arc<Self>, link: &Arc<Link>) {
        if link.refreshing.swap(true, Ordering::AcqRel) {
            return;
        }
        let (hub, link) = (Arc::clone(self), Arc::clone(link));
        tokio::spawn(async move {
            tokio::time::sleep(REFRESH_COALESCE).await;
            link.refreshing.store(false, Ordering::Release);
            if let Ok(list) = link.call("session.list", json!({})).await {
                link.set_sessions(&list);
                hub.notify();
            }
        });
    }

    fn link(&self, host: &str) -> Option<Arc<Link>> {
        self.links.lock().get(&host.to_uppercase()).cloned()
    }

    /// The connected hosts' sessions, in the registry's order.
    pub fn sessions(self: &Arc<Self>) -> Vec<SessionSnapshot> {
        self.touch();
        self.sync_hosts()
            .into_iter()
            .filter(|(_, l)| l.status() == LinkStatus::Connected)
            .flat_map(|(_, l)| l.sessions.read().clone())
            .collect()
    }

    /// `{id, name, kind, state, reason?, attempt?}` per saved host (`address` and `has_token`
    /// too with `detail`), and for a connected one its `launch` list and `names_agents`; never a
    /// token.
    pub fn hosts_json(self: &Arc<Self>, detail: bool) -> Vec<Value> {
        self.touch();
        self.sync_hosts()
            .into_iter()
            .map(|(host, link)| {
                let name = Some(host.name.trim()).filter(|n| !n.is_empty()).unwrap_or(&host.address);
                let mut v = json!({ "id": host.id, "name": name, "kind": host.kind.as_str() });
                // Fugue Agents' host menu ticks "允许此主机控制本 Mac 的终端" by it.
                if host.allow_peer_control {
                    v["allow_peer_control"] = json!(true);
                }
                match link.status() {
                    LinkStatus::Connecting => v["state"] = json!("connecting"),
                    LinkStatus::Connected => {
                        v["state"] = json!("connected");
                        // The page's launchers on this host's sessions: its shell and agents.
                        v["launch"] = self.launch_list(&link);
                        // Its server names its panes' agents: the page's Deck mode lists a
                        // conversation for a pane with an `agent`, and for no other.
                        if link.has(fugue_protocol::AGENT_META_FEATURE) {
                            v["names_agents"] = json!(true);
                        }
                    }
                    LinkStatus::Reconnecting(n) => {
                        v["state"] = json!("reconnecting");
                        v["attempt"] = json!(n);
                    }
                    LinkStatus::Disconnected(reason) => {
                        v["state"] = json!("disconnected");
                        if let Some(reason) = reason {
                            v["reason"] = json!(reason.text);
                        }
                    }
                }
                if detail {
                    v["address"] = json!(host.address);
                    v["has_token"] = json!(host.token.as_deref().is_some_and(|t| !t.is_empty()));
                    if let Some(relay) = &host.relay_tunnel_id {
                        v["relay_tunnel_id"] = json!(relay);
                    }
                }
                v
            })
            .collect()
    }

    /// `[{id, title, yolo, icon}]`: the shell, then the agents installed on the host (none on a
    /// host whose server has no `agent.catalog`). A stale list is read again in the background.
    fn launch_list(self: &Arc<Self>, link: &Arc<Link>) -> Value {
        let stale = link.agents.lock().fetched.is_none_or(|at| at.elapsed() >= AGENTS_TTL);
        if stale {
            self.refresh_agents(link);
        }
        let mut list = vec![json!({ "id": "shell", "title": "Shell", "yolo": false, "icon": "terminal" })];
        list.extend(link.agents.lock().agents.iter().map(|a| json!({ "id": a.id, "title": a.title, "yolo": false, "icon": fugue_feishu::web_terminal::icons::icon_for_launch(&a.id) })));
        Value::Array(list)
    }

    /// Reads the host's installed agents (`agent.catalog`, without models) in the background;
    /// owner pages hear of a change.
    fn refresh_agents(self: &Arc<Self>, link: &Arc<Link>) {
        if !link.has(AGENTS_FEATURE) || tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        {
            let mut cache = link.agents.lock();
            if cache.refreshing {
                return;
            }
            cache.refreshing = true;
        }
        let (hub, link) = (Arc::clone(self), Arc::clone(link));
        tokio::spawn(async move {
            let params = json!({ "agents": fugue_feishu::web_terminal::agents::LAUNCHABLE_AGENTS, "models": false });
            let answer = link.call_within("agent.catalog", params, CATALOG_TIMEOUT).await;
            let changed = {
                let mut cache = link.agents.lock();
                cache.refreshing = false;
                cache.fetched = Some(Instant::now());
                match answer {
                    Ok(catalog) => {
                        let agents = fugue_feishu::web_terminal::agents::launchers_from_catalog(&catalog);
                        let changed = agents != cache.agents;
                        cache.agents = agents;
                        changed
                    }
                    Err(_) => false,
                }
            };
            if changed {
                hub.notify();
            }
        });
    }

    /// The host's installed agents with their models and efforts (`agent.catalog {models}`,
    /// asked of the CLIs again with `refresh`), blocking. The launchers it lists update the cached
    /// list as well.
    /// `block` (a page's id of a tab on the host): Codex's models are those of the provider that
    /// tab's conversation runs on.
    fn catalog(self: &Arc<Self>, host_id: &str, refresh: bool, block: Option<&str>) -> Result<Value> {
        let link = self.connect_blocking(host_id)?;
        if !link.has(AGENTS_FEATURE) {
            return Err(unsupported(&self.host_name(&link.host_id), "listing coding agents"));
        }
        let (tx, rx) = std::sync::mpsc::channel();
        let mut params = json!({ "agents": fugue_feishu::web_terminal::agents::LAUNCHABLE_AGENTS, "models": true, "refresh": refresh });
        if let Some((_, raw)) = block.and_then(|id| self.live(id).ok()) {
            params["block_id"] = json!(raw);
        }
        link.request("agent.catalog", params, Box::new(move |r| {
            let _ = tx.send(r);
        }));
        let catalog = match rx.recv_timeout(CATALOG_TIMEOUT) {
            Ok(Ok(catalog)) => catalog,
            Ok(Err(message)) => return Err(anyhow!("catalog: {message}")),
            Err(_) => return Err(anyhow!("timeout: {REASON_TIMEOUT}")),
        };
        let agents = fugue_feishu::web_terminal::agents::launchers_from_catalog(&catalog);
        let changed = {
            let mut cache = link.agents.lock();
            cache.fetched = Some(Instant::now());
            let changed = agents != cache.agents;
            cache.agents = agents;
            changed
        };
        if changed {
            self.notify();
        }
        Ok(catalog)
    }

    /// The installed agent `id` on the host (read again, blocking, when the list is stale).
    fn host_agent(&self, link: &Link, id: &str) -> Result<fugue_feishu::web_terminal::agents::AgentLauncher> {
        if !link.has(AGENTS_FEATURE) {
            return Err(unsupported(&self.host_name(&link.host_id), "starting coding agents"));
        }
        let find = || link.agents.lock().agents.iter().find(|a| a.id == id).cloned();
        if let Some(found) = find() {
            return Ok(found);
        }
        let stale = link.agents.lock().fetched.is_none_or(|at| at.elapsed() >= AGENTS_TTL);
        if stale && fugue_feishu::web_terminal::agents::LAUNCHABLE_AGENTS.contains(&id) {
            let (tx, rx) = std::sync::mpsc::channel();
            let params = json!({ "agents": fugue_feishu::web_terminal::agents::LAUNCHABLE_AGENTS, "models": false });
            link.request("agent.catalog", params, Box::new(move |r| {
                let _ = tx.send(r);
            }));
            if let Ok(Ok(catalog)) = rx.recv_timeout(CATALOG_TIMEOUT) {
                let mut cache = link.agents.lock();
                cache.agents = fugue_feishu::web_terminal::agents::launchers_from_catalog(&catalog);
                cache.fetched = Some(Instant::now());
            }
        }
        find().ok_or_else(|| anyhow!("launch: {id} is not installed on that host"))
    }

    /// The saved name of a host (its address when it has none).
    fn host_name(&self, host_id: &str) -> String {
        self.registry_hosts()
            .into_iter()
            .find(|h| h.id.eq_ignore_ascii_case(host_id))
            .map(|h| Some(h.name.trim().to_string()).filter(|n| !n.is_empty()).unwrap_or(h.address))
            .unwrap_or_else(|| "The remote host".into())
    }

    /// The link of a remote id's host, connected, and refused unless its server does `feature`.
    fn live_with(&self, id: &str, feature: &str, what: &str) -> Result<(Arc<Link>, String)> {
        let (link, raw) = self.live(id)?;
        if !link.has(feature) {
            return Err(unsupported(&self.host_name(&link.host_id), what));
        }
        Ok((link, raw))
    }

    /// Go to Directory and Insert Path on a host: its folders and files in `path` starting with
    /// `prefix`, as this server's `web_shell_dirs` gives them (`{path, home, exists, is_dir, dirs,
    /// files}`), from its `fs.dir_info` and `fs.list_dirs` (`files` empty from older servers).
    fn list_dirs(&self, id: &str, path: &str, prefix: &str) -> Result<Value> {
        let (link, _) = self.live_with(id, FS_FEATURE, "browsing folders")?;
        let path = if path.trim().is_empty() { "~" } else { path };
        let info = link.call_blocking("fs.dir_info", json!({ "path": path }))?;
        let dir = info["path"].as_str().unwrap_or(path).to_string();
        let is_dir = info["is_dir"].as_bool().unwrap_or(false);
        // Files too (Insert Path): a host whose server predates `files` sends folders only.
        let listing = if is_dir {
            link.call_blocking("fs.list_dirs", json!({ "path": dir, "prefix": prefix, "limit": 500, "files": true })).ok()
        } else {
            None
        };
        let names = |key: &str| -> Vec<String> {
            let mut list: Vec<String> = listing
                .as_ref()
                .and_then(|l| l[key].as_array().cloned())
                .unwrap_or_default()
                .into_iter()
                .filter_map(|d| d.as_str().map(String::from))
                .collect();
            list.sort_by(|a, b| crate::fs_rpc::natural_cmp(a, b));
            list.truncate(500);
            list
        };
        Ok(json!({
            "path": dir,
            "home": link.home.read().clone(),
            "exists": info["exists"].as_bool().unwrap_or(false),
            "is_dir": is_dir,
            "dirs": names("dirs"),
            "files": names("files"),
        }))
    }

    /// History search on a host's terminal (`block.search_history` there).
    fn search_history(&self, id: &str, params: &Value) -> Result<Value> {
        let (link, raw) = self.live_with(id, HISTORY_FEATURE, "searching history")?;
        let mut params = params.clone();
        params["block_id"] = json!(raw);
        link.call_blocking("block.search_history", params)
    }

    fn block(&self, id: &str) -> Option<BlockSnapshot> {
        let (_, host) = split_id(id)?;
        let link = self.link(host)?;
        let sessions = link.sessions.read();
        sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .flat_map(|w| w.blocks.iter())
            .find(|b| b.block_id.eq_ignore_ascii_case(id))
            .cloned()
    }

    /// The link of a remote id's host, connected.
    fn live(&self, id: &str) -> Result<(Arc<Link>, String)> {
        let (raw, host) = split_id(id).ok_or_else(|| anyhow!("not_found: {id}"))?;
        let link = self.link(host).ok_or_else(|| anyhow!("not_found: no saved remote host {host}"))?;
        if !link.connected() {
            return Err(anyhow!("offline: the host is not connected"));
        }
        Ok((link, raw.to_string()))
    }

    /// An RPC that changes the host; the cached sessions are read again before it returns, so
    /// the page's next look sees the change. Blocking: `nav_perform` runs off the async workers.
    fn mutate(&self, link: &Link, method: &str, params: Value) -> Result<Value> {
        let mut answer = link.call_blocking(method, params)?;
        tag_ids(&mut answer, &link.host_id);
        link.refresh_blocking();
        Ok(answer)
    }

    fn subscribe(&self, id: &str, sub_id: u64, tx: mpsc::Sender<Frame>) -> Result<()> {
        let (link, raw) = self.live(id)?;
        let stream_id = self.next_stream.fetch_add(1, Ordering::Relaxed);
        let block_id = self.block(id).map(|b| b.block_id).ok_or_else(|| anyhow!("not_found: {id}"))?;
        link.streams.lock().insert(stream_id, Stream { block_id, raw_block: raw.clone(), sub_id, tx });
        let payload = SubscribeBlockPayload { block_id: raw, stream_id, format: SnapshotFormat::Vt };
        let frame = Frame::json(FrameKind::SubscribeBlock, 0, &payload)?;
        if !link.send(frame) {
            link.streams.lock().remove(&stream_id);
            return Err(anyhow!("offline: the host is not connected"));
        }
        Ok(())
    }

    fn note_deck_view(&self, sub_id: u64, block: Option<&str>) {
        let target = block.and_then(split_id).filter(|_| allowed());
        let links: Vec<_> = self.links.lock().values().cloned().collect();
        for link in links {
            let mut views = link.deck_views.lock();
            if let Some((raw, _)) = target.filter(|(_, host)| link.host_id.eq_ignore_ascii_case(host)) {
                let stream = views.get(&sub_id).map(|v| v.0)
                    .unwrap_or_else(|| self.next_stream.fetch_add(1, Ordering::Relaxed));
                views.insert(sub_id, (stream, raw.into()));
                link.report_deck_view(stream, Some(raw));
            } else if let Some((stream, _)) = views.remove(&sub_id) {
                link.report_deck_view(stream, None);
            }
        }
    }

    fn unsubscribe(&self, id: &str, sub_id: u64) {
        let Some((_, host)) = split_id(id) else { return };
        let Some(link) = self.link(host) else { return };
        link.drop_streams(|s| s.sub_id == sub_id && s.block_id.eq_ignore_ascii_case(id));
    }

    fn write(&self, id: &str, data: &[u8]) -> Result<()> {
        let (link, raw) = self.live(id)?;
        let stream = link.streams.lock().iter().find(|(_, s)| s.raw_block == raw).map(|(id, _)| *id);
        match stream {
            Some(stream_id) => {
                link.send(Frame::new(FrameKind::PtyInput, stream_id, data.to_vec()));
            }
            None => link.request(
                "block.write",
                json!({ "block_id": raw, "data": String::from_utf8_lossy(data) }),
                Box::new(|_| {}),
            ),
        }
        Ok(())
    }

    fn resize(&self, id: &str, cols: u16, rows: u16) -> Result<()> {
        let (link, raw) = self.live(id)?;
        let payload = PtyResizePayload { block_id: raw, cols, rows, cell_width: 9, cell_height: 20 };
        link.send(Frame::json(FrameKind::PtyResize, 0, &payload)?);
        Ok(())
    }

    /// Waits (blocking) until the host's link is connected or failed; reconnects a failed one.
    fn connect_blocking(self: &Arc<Self>, host_id: &str) -> Result<Arc<Link>> {
        let link = self
            .sync_hosts()
            .into_iter()
            .find(|(h, _)| h.id.eq_ignore_ascii_case(host_id))
            .map(|(_, l)| l)
            .ok_or_else(|| anyhow!("not_found: no saved remote host {host_id}"))?;
        let budget = self
            .registry_hosts()
            .iter()
            .find(|h| h.id.eq_ignore_ascii_case(host_id))
            .map(connect_budget)
            .unwrap_or(CONNECT_TIMEOUT);
        // A host waiting to retry (or one that failed) tries now.
        let link = match link.status() {
            LinkStatus::Disconnected(_) | LinkStatus::Reconnecting(_) => self.reconnect(host_id)?,
            _ => link,
        };
        let deadline = Instant::now() + budget + Duration::from_secs(2);
        loop {
            match link.status() {
                LinkStatus::Connected if link.connected() => return Ok(link),
                LinkStatus::Disconnected(Some(reason)) => return Err(anyhow!("{}: {}", reason.code, reason.text)),
                LinkStatus::Disconnected(None) => return Err(anyhow!("unreachable: {REASON_REFUSED}")),
                _ if Instant::now() > deadline => return Err(anyhow!("timeout: {REASON_TIMEOUT}")),
                _ => std::thread::sleep(Duration::from_millis(25)),
            }
        }
    }

    /// Reconnect: a new link for the host (its old one closes).
    fn reconnect(self: &Arc<Self>, host_id: &str) -> Result<Arc<Link>> {
        let host = self
            .registry_hosts()
            .into_iter()
            .find(|h| h.id.eq_ignore_ascii_case(host_id))
            .ok_or_else(|| anyhow!("not_found: no saved remote host {host_id}"))?;
        let key = host.id.to_uppercase();
        if let Some(old) = self.links.lock().remove(&key) {
            Self::close_link(&old);
        }
        let link = self.start_link(&host, fingerprint(&host));
        self.links.lock().insert(key, Arc::clone(&link));
        self.notify();
        Ok(link)
    }

    fn disconnect(&self, host_id: &str) -> Result<()> {
        let link = self.link(host_id).ok_or_else(|| anyhow!("not_found: no saved remote host {host_id}"))?;
        link.closed.store(true, Ordering::Release);
        link.stop.notify_one();
        link.teardown();
        *link.status.lock() = LinkStatus::Disconnected(None);
        self.notify();
        Ok(())
    }

    /// A session on `host` with the app's adjective-noun name, and the terminal to open.
    /// `launch`: a coding agent installed there starts in it instead of a shell (`trust_folder`:
    /// `agent.launch`'s).
    fn new_session(self: &Arc<Self>, host_id: &str, launch: Option<&str>, trust_folder: bool) -> Result<Value> {
        let link = self.connect_blocking(host_id)?;
        let taken: std::collections::HashSet<String> =
            link.sessions.read().iter().map(|s| s.label.to_lowercase()).collect();
        let label = session_slug(&taken);
        if let Some(id) = launch.filter(|id| *id != "shell") {
            let agent = self.host_agent(&link, id)?;
            let params = json!({ "agent": agent.id, "target": { "kind": "new_session" }, "focus": false, "trust_folder": trust_folder });
            let answer = self.mutate(&link, "agent.launch", params)?;
            let block = answer["block_id"].as_str().ok_or_else(|| anyhow!("create: agent.launch gave no terminal"))?;
            return Ok(json!({ "open": block }));
        }
        let answer = self.mutate(&link, "session.create", json!({ "label": label }))?;
        let block = first_block(&answer).ok_or_else(|| anyhow!("create: the new session has no terminal"))?;
        Ok(json!({ "open": block }))
    }

    /// The terminal a page opens on a host: its first session's tab (one is made when it has none).
    fn open_host(self: &Arc<Self>, host_id: &str) -> Result<Value> {
        let link = self.connect_blocking(host_id)?;
        let existing = link.sessions.read().iter().find_map(|s| {
            let window = s
                .active_window_id
                .as_ref()
                .and_then(|id| s.windows.iter().find(|w| &w.window_id == id))
                .or_else(|| s.windows.first())?;
            window
                .blocks
                .iter()
                .find(|b| b.block_id == window.focused_block_id && b.exited.is_none())
                .or_else(|| window.blocks.first())
                .map(|b| b.block_id.clone())
        });
        match existing {
            Some(block) => Ok(json!({ "open": block })),
            None => self.new_session(host_id, None, false),
        }
    }

    /// The page's remote host actions (`fugue_feishu::web_terminal::remote`).
    pub fn action(self: &Arc<Self>, action: &str, params: &Value) -> Result<Value> {
        let state = self.state.upgrade().ok_or_else(|| anyhow!("offline: the server is stopping"))?;
        let field = |k: &str| params.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
        self.touch();
        match action {
            "list" => Ok(json!({ "hosts": self.hosts_json(true) })),
            "add" => {
                let input = HostInput {
                    id: None,
                    name: field("name").map(String::from),
                    address: field("address").unwrap_or("").to_string(),
                    token: field("token").map(String::from),
                    allow_peer_control: None,
                };
                if input.address.is_empty() {
                    anyhow::bail!("invalid_address: enter a server's address, an ssh:// login, or a socket path");
                }
                // Connected first, saved once it answers (the app's Add Remote Host).
                let home = std::env::var("HOME").ok();
                let parsed = address::parse(&input.address, home.as_deref()).map_err(|e| anyhow!("{e}"))?;
                let token = input.token.clone().or_else(|| parsed.extracted_token.clone());
                let probe = RemoteHost {
                    id: String::new(),
                    name: String::new(),
                    address: parsed.normalized.clone(),
                    kind: parsed.kind,
                    relay_tunnel_id: parsed.relay_tunnel_id.clone(),
                    token,
                    allow_peer_control: false,
                    created_at_ms: 0,
                    updated_at_ms: 0,
                    origin: None,
                };
                probe_blocking(&probe, &self.runtime_dir())?;
                let mut add = json!({ "address": input.address });
                if let Some(name) = &input.name {
                    add["name"] = json!(name);
                }
                if let Some(token) = &input.token {
                    add["token"] = json!(token);
                }
                let saved = crate::remote_hosts::dispatch(&state, "remote_hosts.add", &add, false)?;
                crate::settings_events::after_rpc(&state, "remote_hosts.add", &add);
                let id = saved["host"]["id"].as_str().unwrap_or("").to_string();
                self.open_host(&id)
            }
            "update" => {
                let id = field("id").ok_or_else(|| anyhow!("bad_request: id required"))?.to_string();
                let mut update = json!({ "id": id });
                for key in ["name", "address", "token"] {
                    if let Some(v) = params.get(key).and_then(Value::as_str) {
                        update[key] = json!(v.trim());
                    }
                }
                if let Some(allow) = params.get("allow_peer_control").and_then(Value::as_bool) {
                    update["allow_peer_control"] = json!(allow);
                }
                crate::remote_hosts::dispatch(&state, "remote_hosts.update", &update, false)?;
                crate::settings_events::after_rpc(&state, "remote_hosts.update", &update);
                self.sync_hosts();
                self.notify();
                Ok(json!({ "hosts": self.hosts_json(true) }))
            }
            "remove" => {
                let id = field("id").ok_or_else(|| anyhow!("bad_request: id required"))?.to_string();
                let answer = crate::remote_hosts::dispatch(&state, "remote_hosts.remove", &json!({ "id": id }), false)?;
                crate::settings_events::after_rpc(&state, "remote_hosts.remove", &json!({ "id": id }));
                if answer["removed"] != json!(true) {
                    anyhow::bail!("not_found: no saved remote host {id}");
                }
                self.sync_hosts();
                self.notify();
                Ok(json!({ "hosts": self.hosts_json(true) }))
            }
            "reconnect" => {
                let id = field("id").or_else(|| field("host")).ok_or_else(|| anyhow!("bad_request: id required"))?;
                self.reconnect(id)?;
                Ok(json!({ "hosts": self.hosts_json(true) }))
            }
            "disconnect" => {
                let id = field("id").or_else(|| field("host")).ok_or_else(|| anyhow!("bad_request: id required"))?;
                self.disconnect(id)?;
                Ok(json!({ "hosts": self.hosts_json(true) }))
            }
            "new_session" => {
                let id = field("host").ok_or_else(|| anyhow!("bad_request: host required"))?;
                self.new_session(id, field("launch"), params["trust_folder"] == json!(true))
            }
            // Owner pages' calls on a remote terminal (`fugue_feishu::web_terminal::more`): the
            // installed agents of a remote id's host, its folders, history search in a terminal.
            "agent" => {
                let id = field("id").ok_or_else(|| anyhow!("bad_request: id required"))?;
                let (link, _) = self.live(id)?;
                let agent = self.host_agent(&link, field("launch").unwrap_or(""))?;
                Ok(json!({ "id": agent.id, "title": agent.title }))
            }
            "list_dirs" => {
                let id = field("id").ok_or_else(|| anyhow!("bad_request: id required"))?;
                let text = |k: &str| params.get(k).and_then(Value::as_str).unwrap_or("");
                self.list_dirs(id, text("path"), text("prefix"))
            }
            "search_history" => {
                let id = field("id").ok_or_else(|| anyhow!("bad_request: id required"))?;
                self.search_history(id, params)
            }
            // Deck mode's model picker on a thread of a host (`deckCatalog {host}`): the host's
            // installed agents with their models, read from its own `agent.catalog` as Fugue
            // Deck reads them. It had no such action, so the page's picker for a host's thread
            // stayed empty while Deck's showed the models (user report 2026-12-19).
            "catalog" => {
                let id = field("host").ok_or_else(|| anyhow!("bad_request: host required"))?;
                let refresh = params.get("refresh").and_then(Value::as_bool) == Some(true);
                self.catalog(id, refresh, field("block_id"))
            }
            other => Err(anyhow!("bad_request: unknown remote host action {other}")),
        }
    }
}

/// Connects to a host that is not saved yet, asks it for its sessions, and lets go (blocking).
fn probe_blocking(host: &RemoteHost, runtime_dir: &std::path::Path) -> Result<()> {
    let handle = tokio::runtime::Handle::try_current().map_err(|_| anyhow!("offline: no runtime"))?;
    let budget = connect_budget(host);
    let (host, runtime_dir) = (host.clone(), runtime_dir.to_path_buf());
    let (tx, rx) = std::sync::mpsc::channel();
    handle.spawn(async move {
        let result = async {
            let mut transport = open_transport(&host, &runtime_dir).await.map_err(|f| format!("{}: {}", f.code, f.text))?;
            let frame = Frame::json(FrameKind::RpcRequest, 0, &json!({ "id": "probe", "method": "session.list", "params": {} }))
                .map_err(|e| e.to_string())?;
            transport.out.send(frame).map_err(|_| format!("unreachable: {REASON_REFUSED}"))?;
            let wait = async {
                while let Some(frame) = transport.incoming.recv().await {
                    if frame.kind == FrameKind::RpcResponse {
                        return Ok(());
                    }
                }
                Err(format!("unreachable: {REASON_REFUSED}"))
            };
            tokio::time::timeout(RPC_TIMEOUT, wait).await.unwrap_or_else(|_| Err(format!("timeout: {REASON_TIMEOUT}")))
        }
        .await;
        let _ = tx.send(result);
    });
    match rx.recv_timeout(budget + RPC_TIMEOUT) {
        Ok(Ok(())) => Ok(()),
        Ok(Err(message)) => Err(anyhow!("{message}")),
        Err(_) => Err(anyhow!("timeout: {REASON_TIMEOUT}")),
    }
}

/// The refusal for a call a host's (older) server does not do: `unsupported: <text>`, which the
/// page shows as it is.
fn unsupported(host: &str, what: &str) -> anyhow::Error {
    anyhow!("unsupported: The Fugue server on {host} is too old for {what} from the web. Update Fugue there.")
}

fn first_block(session: &Value) -> Option<String> {
    session["windows"][0]["blocks"][0]["block_id"].as_str().map(String::from)
}

const SLUG_ADJECTIVES: &[&str] = &[
    "amber", "arid", "bold", "brave", "calm", "cosmic", "crisp", "dawn", "drifting", "dusty", "eager", "electric",
    "fading", "floral", "gentle", "hidden", "humming", "icy", "lively", "lunar", "misty", "morning", "polished",
    "quiet", "restless", "rolling", "shy", "silent", "solar", "sparkling", "still", "sunlit", "tidal", "twilight",
    "wandering", "wispy",
];
const SLUG_NOUNS: &[&str] = &[
    "atoll", "basin", "bay", "brook", "canyon", "cedar", "cliff", "cove", "dune", "ember", "fjord", "forest", "glade",
    "harbour", "hollow", "lagoon", "meadow", "mesa", "moor", "orchard", "pine", "prairie", "reef", "ridge", "river",
    "shoal", "sierra", "spire", "steppe", "summit", "thicket", "tundra", "valley", "willow", "alcove", "bluff",
    "creek", "delta", "grotto", "isle", "marsh", "narrows", "oasis", "quarry", "savanna", "strait", "terrace", "vale",
];

/// The app's default session name (`WorkspaceSlug.nextDefault`): adjective-noun, not taken.
fn session_slug(taken: &std::collections::HashSet<String>) -> String {
    let seed = uuid::Uuid::new_v4().as_u128();
    let (a, n) = (SLUG_ADJECTIVES.len(), SLUG_NOUNS.len());
    for i in 0..(a * n) as u128 {
        let k = (seed.wrapping_add(i.wrapping_mul(7919))) as usize;
        let candidate = format!("{}-{}", SLUG_ADJECTIVES[k % a], SLUG_NOUNS[(k / a) % n]);
        if !taken.contains(&candidate) {
            return candidate;
        }
    }
    format!("{}-{}-2", SLUG_ADJECTIVES[0], SLUG_NOUNS[0])
}

/// The web terminal's bridge: this machine's terminals, and the remote hosts' inside the web
/// terminal's owner scope.
pub struct RoutingBridge {
    local: Arc<dyn ServerBridge>,
    hub: Arc<RemoteHub>,
}

impl RoutingBridge {
    pub fn new(local: Arc<dyn ServerBridge>, hub: Arc<RemoteHub>) -> Self {
        Self { local, hub }
    }

    pub fn hub(&self) -> &Arc<RemoteHub> {
        &self.hub
    }

    /// `Some(id)` for a remote id the code running now may reach; a remote id outside the owner
    /// scope is nobody's.
    fn remote<'a>(&self, id: &'a str) -> Option<Result<&'a str>> {
        if !id.contains('@') {
            return None;
        }
        Some(if allowed() { Ok(id) } else { Err(anyhow!("block not found: {id}")) })
    }

    fn same_host(ids: &[&str]) -> Result<Option<String>> {
        let hosts: std::collections::HashSet<Option<String>> =
            ids.iter().map(|id| split_id(id).map(|(_, h)| h.to_uppercase())).collect();
        if hosts.len() > 1 {
            anyhow::bail!("terminals on different hosts");
        }
        Ok(hosts.into_iter().next().flatten())
    }
}

impl ServerBridge for RoutingBridge {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        let mut all = self.local.list_sessions();
        if allowed() {
            all.extend(self.hub.sessions());
        }
        all
    }

    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
        match self.remote(block_id) {
            None => self.local.get_block(block_id),
            Some(Ok(id)) => self.hub.block(id),
            Some(Err(_)) => None,
        }
    }

    fn create_block(&self, session_id: Option<&str>, cwd: Option<&str>, command: Option<Vec<String>>, label: Option<String>) -> Result<BlockSnapshot> {
        match session_id.and_then(|s| self.remote(s)) {
            None => self.local.create_block(session_id, cwd, command, label),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                let mut params = json!({ "session_id": raw, "focus": true, "cols": 120, "rows": 36 });
                if let Some(cwd) = cwd {
                    params["cwd"] = json!(cwd);
                }
                if let Some(command) = command {
                    params["command"] = json!(command);
                }
                if let Some(label) = label {
                    params["label"] = json!(label);
                }
                Ok(serde_json::from_value(self.hub.mutate(&link, "window.new", params)?)?)
            }
        }
    }

    fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.write_block(block_id, data),
            Some(id) => self.hub.write(id?, data),
        }
    }

    fn resize_block(&self, block_id: &str, cols: u16, rows: u16) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.resize_block(block_id, cols, rows),
            Some(id) => self.hub.resize(id?, cols, rows),
        }
    }

    fn capture_plain(&self, block_id: &str, trim: bool) -> Result<String> {
        match self.remote(block_id) {
            None => self.local.capture_plain(block_id, trim),
            Some(_) => Err(anyhow!("not supported for a remote terminal")),
        }
    }

    fn capture_viewport(&self, block_id: &str, trim: bool) -> Result<String> {
        match self.remote(block_id) {
            None => self.local.capture_viewport(block_id, trim),
            Some(_) => Err(anyhow!("not supported for a remote terminal")),
        }
    }

    fn capture_vt(&self, block_id: &str) -> Result<Vec<u8>> {
        match self.remote(block_id) {
            None => self.local.capture_vt(block_id),
            Some(_) => Err(anyhow!("not supported for a remote terminal")),
        }
    }

    fn subscribe_raw_output(&self, block_id: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
        match self.remote(block_id) {
            None => self.local.subscribe_raw_output(block_id),
            Some(_) => Err(anyhow!("not supported for a remote terminal")),
        }
    }

    fn mark_block_seen(&self, block_id: &str) {
        match self.remote(block_id) {
            None => self.local.mark_block_seen(block_id),
            Some(Ok(id)) => {
                if let Ok((link, raw)) = self.hub.live(id) {
                    link.request("block.mark_seen", json!({ "block_id": raw }), Box::new(|_| {}));
                }
            }
            Some(Err(_)) => {}
        }
    }

    fn trigger_tab_viewed(&self, block: &BlockSnapshot) -> bool {
        block.block_id.contains('@') || self.local.trigger_tab_viewed(block)
    }

    fn block_last_user_input_ms(&self, block_id: &str) -> Option<i64> {
        match self.remote(block_id) {
            None => self.local.block_last_user_input_ms(block_id),
            Some(_) => None,
        }
    }

    fn block_restored_at_ms(&self, block_id: &str) -> Option<i64> {
        match self.remote(block_id) {
            None => self.local.block_restored_at_ms(block_id),
            Some(_) => None,
        }
    }

    fn block_is_interactive_shell(&self, block_id: &str) -> Option<bool> {
        match self.remote(block_id) {
            None => self.local.block_is_interactive_shell(block_id),
            Some(_) => None,
        }
    }

    fn next_subscriber_id(&self) -> u64 {
        self.local.next_subscriber_id()
    }

    fn subscribe_frames(&self, block_id: &str, sub_id: u64, tx: mpsc::Sender<Frame>) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.subscribe_frames(block_id, sub_id, tx),
            Some(id) => self.hub.subscribe(id?, sub_id, tx),
        }
    }

    fn note_deck_view(&self, sub_id: u64, block_id: Option<&str>) {
        self.hub.note_deck_view(sub_id, block_id);
        self.local.note_deck_view(sub_id, block_id.filter(|id| !id.contains('@')));
    }

    fn unsubscribe_frames(&self, block_id: &str, sub_id: u64) {
        // Also outside the owner scope: a page's stream always ends.
        if block_id.contains('@') {
            self.hub.unsubscribe(block_id, sub_id);
        }
        self.hub.note_deck_view(sub_id, None);
        // A remote terminal can own a local conversation view too.
        self.local.unsubscribe_frames(block_id, sub_id);
    }

    fn block_subscriber_ids(&self, block_id: &str) -> Vec<u64> {
        match self.remote(block_id) {
            None => self.local.block_subscriber_ids(block_id),
            Some(_) => vec![SOMEONE_ELSE],
        }
    }

    fn is_alt_screen(&self, block_id: &str) -> bool {
        match self.remote(block_id) {
            None => self.local.is_alt_screen(block_id),
            Some(Ok(id)) => split_id(id)
                .and_then(|(raw, host)| self.hub.link(host).map(|l| l.alt.lock().get(raw).copied().unwrap_or(false)))
                .unwrap_or(false),
            Some(Err(_)) => false,
        }
    }

    fn new_tab(&self, session_id: &str, cwd: Option<&str>) -> Result<BlockSnapshot> {
        match self.remote(session_id) {
            None => self.local.new_tab(session_id, cwd),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                let mut params = json!({ "session_id": raw, "focus": false, "cols": 120, "rows": 36 });
                if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
                    params["cwd"] = json!(cwd);
                }
                Ok(serde_json::from_value(self.hub.mutate(&link, "window.new", params)?)?)
            }
        }
    }

    fn create_session(&self, cwd: Option<&str>) -> Result<BlockSnapshot> {
        self.local.create_session(cwd)
    }

    fn split_block(&self, block_id: &str, direction: &str) -> Result<BlockSnapshot> {
        match self.remote(block_id) {
            None => self.local.split_block(block_id, direction),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                let params = json!({ "block_id": raw, "direction": direction, "ratio": 0.5, "focus": false });
                Ok(serde_json::from_value(self.hub.mutate(&link, "block.split", params)?)?)
            }
        }
    }

    fn zoom_block(&self, block_id: &str, enabled: Option<bool>) -> Result<bool> {
        match self.remote(block_id) {
            None => self.local.zoom_block(block_id, enabled),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                let mut params = json!({ "block_id": raw });
                if let Some(enabled) = enabled {
                    params["zoom"] = json!(enabled);
                }
                Ok(self.hub.mutate(&link, "block.zoom", params)?["zoomed"].as_bool().unwrap_or(false))
            }
        }
    }

    // Floating panes on a remote host go to its server (`floating.v1`): its layer ids carry the
    // host like its other ids, and a new floating pane's snapshot comes back with them.
    fn float_block(&self, block_id: &str, frame: Option<(f64, f64, f64, f64)>) -> Result<String> {
        match self.remote(block_id) {
            None => self.local.float_block(block_id, frame),
            Some(id) => {
                let (link, raw) = self.hub.live_with(id?, crate::state::FLOATING_FEATURE, "floating panes")?;
                let mut params = json!({ "block_id": raw });
                if let Some(frame) = frame {
                    params["frame"] = frame_json(frame);
                }
                let answer = self.hub.mutate(&link, "block.float", params)?;
                answer["layer_id"].as_str().map(String::from).ok_or_else(|| anyhow!("the host did not name the new layer"))
            }
        }
    }

    fn dock_block(&self, block_id: &str, direction: Option<&str>) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.dock_block(block_id, direction),
            Some(id) => {
                let (link, raw) = self.hub.live_with(id?, crate::state::FLOATING_FEATURE, "floating panes")?;
                let mut params = json!({ "block_id": raw });
                if let Some(direction) = direction {
                    params["direction"] = json!(direction);
                }
                self.hub.mutate(&link, "block.dock", params).map(|_| ())
            }
        }
    }

    fn set_layers(&self, changes: &[(String, Option<(f64, f64, f64, f64)>, Option<bool>)]) -> Result<()> {
        let (remote, local): (Vec<_>, Vec<_>) = changes.iter().cloned().partition(|(layer, _, _)| layer.contains('@'));
        if remote.is_empty() {
            return self.local.set_layers(&local);
        }
        if !local.is_empty() {
            anyhow::bail!("layers on different hosts");
        }
        let ids: Vec<&str> = remote.iter().map(|(layer, _, _)| layer.as_str()).collect();
        Self::same_host(&ids)?;
        if !allowed() {
            anyhow::bail!("layer not found: {}", ids[0]);
        }
        let (link, _) = self.hub.live_with(ids[0], crate::state::FLOATING_FEATURE, "floating panes")?;
        let layers: Vec<Value> = remote
            .iter()
            .map(|(layer, frame, minimized)| {
                let mut item = json!({ "layer_id": split_id(layer).map(|(raw, _)| raw).unwrap_or(layer) });
                if let Some(frame) = frame {
                    item["frame"] = frame_json(*frame);
                }
                if let Some(minimized) = minimized {
                    item["minimized"] = json!(minimized);
                }
                item
            })
            .collect();
        self.hub.mutate(&link, "window.set_layers", json!({ "layers": layers })).map(|_| ())
    }

    fn new_floating_block(&self, anchor_block_id: &str, frame: Option<(f64, f64, f64, f64)>) -> Result<BlockSnapshot> {
        match self.remote(anchor_block_id) {
            None => self.local.new_floating_block(anchor_block_id, frame),
            Some(id) => {
                let (link, raw) = self.hub.live_with(id?, crate::state::FLOATING_FEATURE, "floating panes")?;
                let mut params = json!({ "block_id": raw });
                if let Some(frame) = frame {
                    params["frame"] = frame_json(frame);
                }
                Ok(serde_json::from_value(self.hub.mutate(&link, "block.new_floating", params)?)?)
            }
        }
    }

    fn move_block_to_window(&self, block_id: &str, to_window_id: Option<&str>) -> Result<String> {
        match self.remote(block_id) {
            None if !to_window_id.is_some_and(|w| w.contains('@')) => self.local.move_block_to_window(block_id, to_window_id),
            None => Err(anyhow!("terminals on different hosts")),
            Some(id) => {
                let id = id?;
                let mut params = json!({});
                if let Some(to) = to_window_id {
                    Self::same_host(&[id, to])?;
                    params["window_id"] = json!(split_id(to).map(|(raw, _)| raw).ok_or_else(|| anyhow!("terminals on different hosts"))?);
                }
                let (link, raw) = self.hub.live_with(id, crate::state::FLOATING_FEATURE, "moving panes between tabs")?;
                params["block_id"] = json!(raw);
                let answer = self.hub.mutate(&link, "block.move_to_window", params)?;
                answer["window_id"].as_str().map(String::from).ok_or_else(|| anyhow!("the host did not say where the pane went"))
            }
        }
    }

    fn set_split_ratio(&self, split_id: &str, ratio: f64) -> Result<bool> {
        match self.remote(split_id) {
            None => self.local.set_split_ratio(split_id, ratio),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                let answer = self.hub.mutate(&link, "window.set_ratios", json!({ "ratios": { raw: ratio } }))?;
                Ok(answer["found"].as_u64().unwrap_or(0) > 0)
            }
        }
    }

    fn balance_window(&self, window_id: &str) -> Result<bool> {
        match self.remote(window_id) {
            None => self.local.balance_window(window_id),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                Ok(self.hub.mutate(&link, "window.balance", json!({ "window_id": raw }))?["changed"].as_bool().unwrap_or(false))
            }
        }
    }

    fn close_block(&self, block_id: &str) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.close_block(block_id),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                self.hub.mutate(&link, "block.close", json!({ "block_id": raw })).map(|_| ())
            }
        }
    }

    fn close_window(&self, window_id: &str) -> Result<()> {
        match self.remote(window_id) {
            None => self.local.close_window(window_id),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                self.hub.mutate(&link, "window.close", json!({ "window_id": raw })).map(|_| ())
            }
        }
    }

    fn note_focus(&self, block_id: &str) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.note_focus(block_id),
            // A host's own focus order: its server's, when it keeps one.
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                if !link.has("focus_order.v1") {
                    return Ok(());
                }
                self.hub.mutate(&link, "window.note_focus", json!({ "block_id": raw })).map(|_| ())
            }
        }
    }

    fn destroy_session(&self, session_id: &str) -> Result<()> {
        match self.remote(session_id) {
            None => self.local.destroy_session(session_id),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                self.hub.mutate(&link, "session.destroy", json!({ "session_id": raw })).map(|_| ())
            }
        }
    }

    fn launch_agent(&self, params: &Value) -> Result<Value> {
        // `agent.launch` names where in `target` (`place` in older callers).
        let place = params.get("target").or_else(|| params.get("place")).cloned().unwrap_or(Value::Null);
        let named = ["session_id", "block_id"]
            .iter()
            .find_map(|k| place.get(*k).or_else(|| params.get(*k)).and_then(Value::as_str))
            .map(String::from);
        match named.as_deref().and_then(|id| self.remote(id)) {
            None => self.local.launch_agent(params),
            Some(id) => {
                let (link, _) = self.hub.live(id?)?;
                let mut untagged = params.clone();
                untag_ids(&mut untagged);
                self.hub.mutate(&link, "agent.launch", untagged)
            }
        }
    }

    fn block_transcript(&self, block_id: &str) -> Result<Value> {
        match self.remote(block_id) {
            None => self.local.block_transcript(block_id),
            // Every server has `block.transcript` (Fugue Agents reads remote hosts with it).
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                link.call_blocking("block.transcript", json!({ "block_id": raw }))
            }
        }
    }

    fn deck_transcript(&self, block_id: &str, params: &Value) -> Result<Value> {
        match self.remote(block_id) {
            None => self.local.deck_transcript(block_id, params),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                if link.has(DECK_FEATURE) {
                    let mut params = params.clone();
                    params["block_id"] = json!(raw);
                    return link.call_blocking("block.deck_transcript", params);
                }
                // An older host: its summary, without its log's path (a file on the host, not here).
                let mut summary = link.call_blocking("block.transcript", json!({ "block_id": raw }))?;
                if let Some(o) = summary.as_object_mut() {
                    o.remove("source_path");
                }
                fugue_feishu::deck_log::deck_view(summary, params)
            }
        }
    }

    fn turn_image(&self, block_id: &str, hash: &str) -> Result<Value> {
        match self.remote(block_id) {
            None => self.local.turn_image(block_id, hash),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                link.call_blocking("block.turn_image", json!({ "block_id": raw, "hash": hash }))
            }
        }
    }

    fn agent_catalog(&self, params: &Value) -> Result<Value> {
        self.local.agent_catalog(params)
    }

    fn remote_hosts(&self) -> Vec<Value> {
        if allowed() {
            self.hub.hosts_json(false)
        } else {
            Vec::new()
        }
    }

    fn remote_host_action(&self, action: &str, params: &Value) -> Result<Value> {
        if !allowed() {
            anyhow::bail!("bad_request: remote hosts are for the owner's Web Shell");
        }
        self.hub.action(action, params)
    }

    fn set_window_label(&self, window_id: &str, label: &str) -> Result<()> {
        match self.remote(window_id) {
            None => self.local.set_window_label(window_id, label),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                self.hub.mutate(&link, "window.rename", json!({ "window_id": raw, "label": label })).map(|_| ())
            }
        }
    }

    fn set_session_label(&self, session_id: &str, label: &str) -> Result<()> {
        match self.remote(session_id) {
            None => self.local.set_session_label(session_id, label),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                self.hub.mutate(&link, "session.set_label", json!({ "session_id": raw, "label": label })).map(|_| ())
            }
        }
    }

    fn set_block_label(&self, block_id: &str, label: &str) -> Result<()> {
        match self.remote(block_id) {
            None => self.local.set_block_label(block_id, label),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                self.hub.mutate(&link, "block.rename", json!({ "block_id": raw, "label": label })).map(|_| ())
            }
        }
    }

    fn set_window_muted(&self, window_id: &str, muted: bool) -> Result<bool> {
        match self.remote(window_id) {
            None => self.local.set_window_muted(window_id, muted),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                let answer = self.hub.mutate(&link, "window.set_muted", json!({ "window_id": raw, "muted": muted }))?;
                Ok(answer["muted"].as_bool().unwrap_or(muted))
            }
        }
    }

    fn reorder_windows(&self, session_id: &str, window_ids: &[String]) -> Result<Vec<String>> {
        match self.remote(session_id) {
            None => self.local.reorder_windows(session_id, window_ids),
            Some(id) => {
                let id = id?;
                let mut all: Vec<&str> = window_ids.iter().map(String::as_str).collect();
                all.push(id);
                Self::same_host(&all)?;
                let (link, raw) = self.hub.live(id)?;
                let raws: Vec<&str> = window_ids.iter().filter_map(|w| split_id(w).map(|(r, _)| r)).collect();
                let answer = self.hub.mutate(&link, "session.reorder_windows", json!({ "session_id": raw, "window_ids": raws }))?;
                Ok(answer["window_ids"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default())
            }
        }
    }

    fn reorder_sessions(&self, session_ids: &[String]) -> Result<Vec<String>> {
        // The order spans every host; each host's sessions keep the relative order given. Only
        // a host whose order changed is told.
        let local: Vec<String> = session_ids.iter().filter(|id| !id.contains('@')).cloned().collect();
        let mut out = Vec::new();
        let current_local: Vec<String> = self.local.list_sessions().into_iter().map(|s| s.session_id).collect();
        if local != current_local {
            out.extend(self.local.reorder_sessions(&local)?);
        }
        if allowed() {
            let mut by_host: Vec<(String, Vec<String>)> = Vec::new();
            for id in session_ids.iter().filter(|id| id.contains('@')) {
                let Some((_, host)) = split_id(id) else { continue };
                let host = host.to_uppercase();
                match by_host.iter_mut().find(|(h, _)| *h == host) {
                    Some((_, ids)) => ids.push(id.clone()),
                    None => by_host.push((host, vec![id.clone()])),
                }
            }
            for (host, ids) in by_host {
                let Some(link) = self.hub.link(&host) else { continue };
                let current: Vec<String> = link.sessions.read().iter().map(|s| s.session_id.clone()).collect();
                if current == ids || !link.connected() {
                    continue;
                }
                let raws: Vec<&str> = ids.iter().filter_map(|id| split_id(id).map(|(r, _)| r)).collect();
                self.hub.mutate(&link, "session.reorder", json!({ "session_ids": raws }))?;
                out.extend(ids);
            }
        }
        Ok(out)
    }

    fn move_window(&self, window_id: &str, to_session_id: Option<&str>, index: Option<usize>) -> Result<String> {
        match self.remote(window_id) {
            None => {
                if to_session_id.is_some_and(|s| s.contains('@')) {
                    anyhow::bail!("terminals on different hosts");
                }
                self.local.move_window(window_id, to_session_id, index)
            }
            Some(id) => {
                let id = id?;
                let (link, raw) = self.hub.live(id)?;
                let (destination, create) = match to_session_id {
                    Some(to) => {
                        Self::same_host(&[id, to])?;
                        (split_id(to).map(|(r, _)| r.to_string()).ok_or_else(|| anyhow!("terminals on different hosts"))?, false)
                    }
                    None => (format!("session:{}", uuid::Uuid::new_v4().to_string().to_uppercase()), true),
                };
                let mut params = json!({ "window_id": raw, "to_session_id": destination, "create": create, "focus": true });
                if let Some(index) = index {
                    params["index"] = json!(index);
                }
                let answer = self.hub.mutate(&link, "window.move", params)?;
                answer["session_id"].as_str().map(String::from).ok_or_else(|| anyhow!("the host did not say where the tab went"))
            }
        }
    }

    fn swap_blocks(&self, block_id: &str, other_block_id: &str) -> Result<()> {
        match self.remote(block_id) {
            None if !other_block_id.contains('@') => self.local.swap_blocks(block_id, other_block_id),
            None => Err(anyhow!("terminals on different hosts")),
            Some(id) => {
                let id = id?;
                Self::same_host(&[id, other_block_id])?;
                let (link, raw) = self.hub.live(id)?;
                let other = split_id(other_block_id).map(|(r, _)| r).ok_or_else(|| anyhow!("terminals on different hosts"))?;
                self.hub.mutate(&link, "block.swap", json!({ "block_id": raw, "other_block_id": other })).map(|_| ())
            }
        }
    }

    fn move_block(&self, block_id: &str, target_block_id: &str, direction: &str) -> Result<()> {
        match self.remote(block_id) {
            None if !target_block_id.contains('@') => self.local.move_block(block_id, target_block_id, direction),
            None => Err(anyhow!("terminals on different hosts")),
            Some(id) => {
                let id = id?;
                Self::same_host(&[id, target_block_id])?;
                let (link, raw) = self.hub.live(id)?;
                let target = split_id(target_block_id).map(|(r, _)| r).ok_or_else(|| anyhow!("terminals on different hosts"))?;
                self.hub
                    .mutate(&link, "block.move", json!({ "block_id": raw, "target_block_id": target, "direction": direction }))
                    .map(|_| ())
            }
        }
    }

    fn list_dirs(&self, path: &str, prefix: &str) -> Result<Value> {
        self.local.list_dirs(path, prefix)
    }

    fn app_server_thread(&self, block_id: &str) -> Option<Value> {
        if block_id.contains('@') {
            return None;
        }
        self.local.app_server_thread(block_id)
    }

    fn app_server_prompt(&self, block_id: &str, text: &str) -> Result<Value> {
        if block_id.contains('@') {
            anyhow::bail!("not supported for a remote terminal");
        }
        self.local.app_server_prompt(block_id, text)
    }

    fn app_server_respond(&self, block_id: &str, params: &Value) -> Result<Value> {
        if block_id.contains('@') {
            anyhow::bail!("not supported for a remote terminal");
        }
        self.local.app_server_respond(block_id, params)
    }

    fn app_server_prompt_with(&self, block_id: &str, params: &Value) -> Result<Value> {
        if block_id.contains('@') {
            anyhow::bail!("not supported for a remote terminal");
        }
        self.local.app_server_prompt_with(block_id, params)
    }

    fn app_server_interrupt(&self, block_id: &str) -> Result<Value> {
        if block_id.contains('@') {
            anyhow::bail!("not supported for a remote terminal");
        }
        self.local.app_server_interrupt(block_id)
    }

    fn bracketed_paste(&self, block_id: &str) -> bool {
        if block_id.contains('@') {
            return false;
        }
        self.local.bracketed_paste(block_id)
    }

    fn encode_paste(&self, block_id: &str, data: &[u8]) -> Option<Vec<u8>> {
        if block_id.contains('@') {
            return None;
        }
        self.local.encode_paste(block_id, data)
    }

    fn is_trusting_folder(&self, block_id: &str) -> bool {
        !block_id.contains('@') && self.local.is_trusting_folder(block_id)
    }

    fn last_prompt(&self, block_id: &str) -> Option<Arc<fugue_feishu::interrupt::LastPrompt>> {
        if block_id.contains('@') {
            return None;
        }
        self.local.last_prompt(block_id)
    }

    /// A remote host's terminal: its own server types the prompt and presses Enter once its screen
    /// shows it (this one cannot read that screen), when it does that.
    fn submit_prompt_elsewhere(&self, block_id: &str, text: &str, bracketed: Option<bool>) -> Option<Result<fugue_feishu::agent_input::Submitted>> {
        let id = match self.remote(block_id)? {
            Ok(id) => id,
            Err(err) => return Some(Err(err)),
        };
        let (link, raw) = match self.hub.live(id) {
            Ok(live) => live,
            Err(err) => return Some(Err(err)),
        };
        if !link.has(crate::rpc::SUBMIT_PROMPT_FEATURE) {
            return None;
        }
        let mut params = json!({ "block_id": raw, "text": text });
        if let Some(b) = bracketed {
            params["bracketed"] = json!(b);
        }
        let answer = link.call_blocking("block.submit_prompt", params);
        let said = |a: &Value, key: &str| a.get(key).and_then(Value::as_bool).unwrap_or(false);
        Some(answer.map(|a| fugue_feishu::agent_input::Submitted { shown: said(&a, "shown"), left_in_input: said(&a, "left_in_input") }))
    }

    fn side_question_elsewhere(&self, block_id: &str, request: fugue_feishu::side_question::Request<'_>) -> Option<Result<Value>> {
        let id = match self.remote(block_id)? {
            Ok(id) => id,
            Err(err) => return Some(Err(err)),
        };
        Some(self.hub.live(id).and_then(|(link, raw)| {
            // Claude Code's side chats, and asking on in one, came later than the rest.
            let chats = request.op == "ask" || self.get_block(block_id).is_some_and(|b| fugue_feishu::side_question::agent_of(&b) == Some("claude"));
            let newer = link.has(fugue_feishu::side_chats::FEATURE);
            if !newer && (chats || !link.has(fugue_feishu::side_question::FEATURE)) {
                anyhow::bail!("unsupported: the host's Fugue Server is older");
            }
            let op = if request.op == "dismiss" && !newer { "close" } else { request.op };
            link.call_blocking("block.side_question", json!({ "block_id": raw, "op": op, "id": request.id, "text": request.text }))
        }))
    }

    /// A remote host's terminal is typed into (its host has the TUI and its queue).
    fn queue_agent_prompt(&self, block_id: &str, text: &str) -> Result<bool> {
        if block_id.contains('@') {
            return Ok(false);
        }
        self.local.queue_agent_prompt(block_id, text)
    }

    fn take_queued_prompt(&self, block_id: &str, prompts: &[String]) -> Result<Option<String>> {
        if block_id.contains('@') {
            return Ok(None);
        }
        self.local.take_queued_prompt(block_id, prompts)
    }

    fn agent_queue_elsewhere(&self, block_id: &str, op: &str, text: &str) -> Option<Result<Value>> {
        let (link, raw) = match self.remote(block_id)?.and_then(|id| self.hub.live(id)) {
            Ok(live) => live,
            Err(err) => return Some(Err(err)),
        };
        // An older host: read and typed into from here, as far as its screen can be read.
        link.has(fugue_feishu::agent_queue::FEATURE)
            .then(|| link.call_blocking("block.agent_queue", json!({ "block_id": raw, "op": op, "text": text })))
    }

    fn agent_own_setup(&self, block_id: &str) -> Option<bool> {
        self.local.agent_own_setup(block_id)
    }

    fn registered_agent_command(&self, id: &str) -> Option<String> {
        self.local.registered_agent_command(id)
    }

    fn usual_agent_folder_has(&self, agent: &str, session_id: &str) -> bool {
        self.local.usual_agent_folder_has(agent, session_id)
    }

    fn block_todos(&self, block_id: &str) -> Result<Value> {
        match self.remote(block_id) {
            None => self.local.block_todos(block_id),
            Some(id) => {
                let (link, raw) = self.hub.live(id?)?;
                link.call_blocking("block.todos", json!({ "block_id": raw }))
            }
        }
    }

    /// Only this Mac's panes' relays reach its clients: a remote host's panes are not theirs.
    fn relay_noted(&self, record: &fugue_feishu::bridge::relay::AgentRelayRecord) {
        if !record.source_block_id.contains('@') && !record.target_block_id.contains('@') {
            self.local.relay_noted(record);
        }
    }
}

/// A floating frame as the RPCs take it.
fn frame_json((x, y, width, height): (f64, f64, f64, f64)) -> Value {
    json!({ "x": x, "y": y, "width": width, "height": height })
}

/// The host's own ids back from tagged ones (`…@HOST` → `…`).
fn untag_ids(value: &mut Value) {
    match value {
        Value::String(s) => {
            if ID_PREFIXES.iter().any(|p| s.starts_with(p)) {
                if let Some((raw, _)) = split_id(s) {
                    *s = raw.to_string();
                }
            }
        }
        Value::Array(items) => items.iter_mut().for_each(untag_ids),
        Value::Object(map) => map.values_mut().for_each(untag_ids),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A port here that answers each connection with `reply`, and its number.
    async fn answering(reply: &'static str) -> u16 {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                let mut request = [0u8; 4096];
                let _ = socket.read(&mut request).await;
                let _ = socket.write_all(reply.as_bytes()).await;
            }
        });
        port
    }

    async fn failure_of(address: String) -> (&'static str, String) {
        let kind = if address.starts_with("https") { "https" } else { "http" };
        let host: RemoteHost = serde_json::from_value(json!({
            "id": "H1", "name": "far", "address": address, "kind": kind, "created_at_ms": 0, "updated_at_ms": 0
        }))
        .unwrap();
        match open_transport(&host, std::path::Path::new("/nonexistent")).await {
            Ok(_) => panic!("{} connected", host.address),
            Err(failure) => (failure.code, failure.text.into_owned()),
        }
    }

    #[tokio::test]
    async fn a_host_that_cannot_be_reached_says_why() {
        let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        assert_eq!(failure_of(format!("http://127.0.0.1:{closed}")).await, ("unreachable", HOST_REFUSED.into()));
        for (reply, code, text) in [
            ("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n", "auth", HOST_TOKEN),
            ("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n", "unreachable", HOST_BEHIND_RELAY),
            ("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n", "unreachable", HOST_NOT_FUGUE),
            ("SSH-2.0-OpenSSH_9.9\r\n\r\n", "unreachable", HOST_NOT_FUGUE),
        ] {
            let port = answering(reply).await;
            assert_eq!(failure_of(format!("http://127.0.0.1:{port}")).await, (code, text.into()), "{reply:?}");
        }
        // https to a port that speaks something else.
        let port = answering("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n").await;
        assert_eq!(failure_of(format!("https://127.0.0.1:{port}")).await, ("unreachable", HOST_INSECURE.into()));
    }

    #[test]
    fn the_systems_errors_are_told() {
        use std::io::{Error, ErrorKind};
        let text = |e: Error| io_failure(&e, false).text.into_owned();
        assert_eq!(text(Error::other("failed to lookup address information: nodename nor servname provided")), HOST_NOT_FOUND);
        assert_eq!(text(ErrorKind::HostUnreachable.into()), HOST_UNREACHABLE);
        assert_eq!(text(ErrorKind::NetworkUnreachable.into()), HOST_UNREACHABLE);
        assert_eq!(text(ErrorKind::TimedOut.into()), HOST_TIMED_OUT);
        assert_eq!(text(ErrorKind::ConnectionReset.into()), REASON_REFUSED, "says nothing of why");
    }

    #[test]
    fn a_hosts_ids_carry_it_and_come_back() {
        let mut v = json!({
            "session_id": "session:A", "active_window_id": "window:W",
            "windows": [{ "window_id": "window:W", "focused_block_id": "block:B",
                "layout": { "type": "split", "split_id": "split:S", "first": { "type": "terminal", "block_id": "block:B" } },
                "blocks": [{ "block_id": "block:B", "title": "block:not-an-id", "activity": { "session_id": "7f-claude" } }] }],
            "window_ids": ["window:W"], "zoomed_block_id": null, "label": "x"
        });
        tag_ids(&mut v, "H1");
        assert_eq!(v["session_id"], "session:A@H1");
        assert_eq!(v["windows"][0]["layout"]["split_id"], "split:S@H1");
        assert_eq!(v["windows"][0]["layout"]["first"]["block_id"], "block:B@H1");
        assert_eq!(v["windows"][0]["blocks"][0]["title"], "block:not-an-id");
        assert_eq!(v["windows"][0]["blocks"][0]["activity"]["session_id"], "7f-claude");
        assert_eq!(v["window_ids"][0], "window:W@H1");
        tag_ids(&mut v, "H1");
        assert_eq!(v["session_id"], "session:A@H1", "tagged once");
        // Floating layers: the app's bare group ids, split ids made by moves, dock anchors.
        let mut w = json!({ "floating": [{ "layer_id": "6F1C-AB", "layout": { "type": "split", "split_id": "77-EE",
            "first": { "type": "terminal", "block_id": "block:F" } },
            "anchors": [{ "block_id": "block:F", "split_id": "split:S", "siblings": ["block:B"] }] }] });
        tag_ids(&mut w, "H1");
        assert_eq!(w["floating"][0]["layer_id"], "6F1C-AB@H1");
        assert_eq!(w["floating"][0]["layout"]["split_id"], "77-EE@H1");
        assert_eq!(w["floating"][0]["anchors"][0]["siblings"][0], "block:B@H1");
        assert_eq!(w["floating"][0]["anchors"][0]["split_id"], "split:S@H1");
        untag_ids(&mut v);
        assert_eq!(v["windows"][0]["focused_block_id"], "block:B");
        assert_eq!(split_id("block:B@H1"), Some(("block:B", "H1")));
        assert_eq!(split_id("block:B"), None);
    }

    #[test]
    fn the_alternate_screen_follows_the_last_switch() {
        assert_eq!(alt_screen_change(b"abc"), None);
        assert_eq!(alt_screen_change(b"\x1b[?1049h vim"), Some(true));
        assert_eq!(alt_screen_change(b"\x1b[?1049h vim \x1b[?1049l"), Some(false));
        assert_eq!(alt_screen_change(b"\x1b[?47l x \x1b[?1047h"), Some(true));
    }

    #[test]
    fn session_names_are_the_apps_and_not_taken() {
        let mut taken = std::collections::HashSet::new();
        for _ in 0..20 {
            let name = session_slug(&taken);
            let (a, n) = name.split_once('-').unwrap();
            assert!(SLUG_ADJECTIVES.contains(&a) && SLUG_NOUNS.contains(&n), "{name}");
            assert!(taken.insert(name));
        }
    }

    #[test]
    fn retries_back_off_to_a_minute_and_never_stop() {
        let secs: Vec<u64> = (1..=9).map(|n| retry_delay(n).as_secs()).collect();
        assert_eq!(secs, [2, 4, 8, 16, 30, 60, 60, 60, 60]);
        assert_eq!(retry_delay(10_000), Duration::from_secs(60));
        assert_eq!(retry_delay(0), Duration::from_secs(2));
    }

    #[test]
    fn waits_are_spread_by_a_fifth_either_way() {
        let base = Duration::from_secs(60);
        let waits: Vec<Duration> = (0..500).map(|_| jittered(base)).collect();
        assert!(waits.iter().all(|w| *w >= Duration::from_secs(48) && *w <= Duration::from_secs(72)), "{waits:?}");
        let distinct: std::collections::HashSet<_> = waits.iter().collect();
        assert!(distinct.len() > 50, "waits are not spread: {}", distinct.len());
    }

    #[test]
    fn a_sleep_is_the_wall_clock_running_ahead_of_the_monotonic_one() {
        let s = Duration::from_secs;
        assert!(!slept_between(s(5), s(5)));
        assert!(!slept_between(s(14), s(5)), "a little drift is no sleep");
        assert!(slept_between(s(3600), s(5)));
    }

    #[cfg(unix)]
    #[test]
    fn the_network_signature_is_stable_while_nothing_changes() {
        assert_eq!(network_signature(), network_signature());
    }
}
