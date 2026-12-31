//! The preview origin: the Web Shell side panel's local web pages and files, shown from a second
//! listener of this server (`fugue-server --preview-port`) so that they never run on the Web
//! Shell's own origin (its API, its sockets, typing into terminals).
//!
//! The listener serves nothing but previews:
//! - `GET <prefix>/_fugue_preview/enter?ticket=…`: trades a single-use ticket (60 s, from the
//!   page's `deckPreview` nav action) for a capability in the HttpOnly `fugue_pv` cookie, then
//!   redirects to the preview. A capability is one local port, or one file's folder, never more.
//! - `<prefix>/_fugue_preview/f/<id>/<path>`: file mode. The bytes of a file inside the
//!   capability's folder (`id` names the folder), with its MIME type and `Range` (video seeks).
//!   The URL keeps the folder's structure, so an HTML file's relative links resolve. Its cookie's
//!   `Path` is that folder's, so several file previews live side by side.
//! - anything else: proxy mode. The request goes as it is (root-relative URLs just work) to
//!   `localhost:<port>` of the browser's port capability (cookie `Path=/`: one per browser, the
//!   port opened last wins), WebSocket upgrades included (hot reload). `X-Frame-Options`, the
//!   CSP's `frame-ancestors`, HSTS and `Clear-Site-Data` are taken off the answers, a `Location`
//!   naming the target's own `localhost:port` becomes a path, and Fugue's cookies never reach
//!   the target nor come back from it (cookies are not separated by port).
//!
//! `<prefix>` is `/t/<tunnel>` through `fugue_relay.py` (its preview port routes such paths by
//! path, and every other path by the `fugue_pv_tunnel` cookie the entry sets) and empty on a
//! direct connection. Every request is one connection (`Connection: close`).

use super::{deck_ui, mount_prefix, random_token, render_error_page, NavOutcome, WebTerminalState};
use crate::relay_client::RelayPreviewInfo;
use axum::http::{HeaderMap, StatusCode};
use fugue_conversations::folder_wait::within_async;
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

pub const PREFIX: &str = "/_fugue_preview";
pub const COOKIE: &str = "fugue_pv";
pub const TUNNEL_COOKIE: &str = "fugue_pv_tunnel";
const TICKET_TTL: Duration = Duration::from_secs(60);
const CAP_TTL: Duration = Duration::from_secs(8 * 3600);
const MAX_TICKETS: usize = 256;
const MAX_CAPS: usize = 1024;
const MAX_HEAD: usize = 64 * 1024;
const HEAD_TIMEOUT: Duration = Duration::from_secs(15);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a proxied page may take to start its answer.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(120);
/// How long a file of a previewed folder may take to open.
const FILE_WAIT: Duration = Duration::from_secs(15);

#[derive(Debug, Clone, PartialEq, Eq)]
enum Scope {
    Port(u16),
    Folder { id: String, dir: PathBuf },
}

struct Ticket {
    scope: Scope,
    /// Where the entry redirects: a raw path for a port, the file's URL for a folder.
    target: String,
    tunnel: Option<String>,
    expires: Instant,
}

struct Cap {
    scope: Scope,
    expires: Instant,
}

/// The preview origin's state, kept by the web terminal (`WebTerminalState::preview`).
#[derive(Default)]
pub struct PreviewState {
    tickets: Mutex<HashMap<String, Ticket>>,
    caps: Mutex<HashMap<String, Cap>>,
    /// The server's HTTP port (the Web Shell's): never a preview target.
    http_port: AtomicU16,
    /// This listener's port; 0 while there is none.
    port: AtomicU16,
    /// The relay's preview port, as its registration reply told it (`None`: an old relay, or no
    /// relay).
    relay: RwLock<Option<RelayPreviewInfo>>,
}

impl PreviewState {
    pub fn set_listener_port(&self, port: u16) {
        self.port.store(port, Ordering::Relaxed);
    }

    pub fn listener_port(&self) -> u16 {
        self.port.load(Ordering::Relaxed)
    }

    pub fn set_http_port(&self, port: u16) {
        self.http_port.store(port, Ordering::Relaxed);
    }

    pub fn set_relay(&self, info: Option<RelayPreviewInfo>) {
        *self.relay.write() = info;
    }

    pub fn relay(&self) -> Option<RelayPreviewInfo> {
        self.relay.read().clone()
    }

    fn own_port(&self, port: u16) -> bool {
        port == 0 || port == self.http_port.load(Ordering::Relaxed) || port == self.listener_port()
    }

    fn issue(&self, scope: Scope, target: String, tunnel: Option<String>) -> String {
        let now = Instant::now();
        let mut tickets = self.tickets.lock();
        tickets.retain(|_, t| t.expires > now);
        if tickets.len() >= MAX_TICKETS {
            if let Some(oldest) = tickets.iter().min_by_key(|(_, t)| t.expires).map(|(k, _)| k.clone()) {
                tickets.remove(&oldest);
            }
        }
        let ticket = random_token();
        tickets.insert(ticket.clone(), Ticket { scope, target, tunnel, expires: now + TICKET_TTL });
        ticket
    }

    /// A ticket, once, for the mount it was issued for: its new capability token, scope and
    /// target.
    fn redeem(&self, ticket: &str, tunnel: Option<&str>) -> Option<(String, Scope, String)> {
        let now = Instant::now();
        let t = self.tickets.lock().remove(ticket)?;
        if t.expires <= now || t.tunnel.as_deref() != tunnel {
            return None;
        }
        let token = random_token();
        let mut caps = self.caps.lock();
        caps.retain(|_, c| c.expires > now);
        if caps.len() >= MAX_CAPS {
            if let Some(oldest) = caps.iter().min_by_key(|(_, c)| c.expires).map(|(k, _)| k.clone()) {
                caps.remove(&oldest);
            }
        }
        caps.insert(token.clone(), Cap { scope: t.scope.clone(), expires: now + CAP_TTL });
        Some((token, t.scope, t.target))
    }

    fn cap(&self, token: &str) -> Option<Scope> {
        let caps = self.caps.lock();
        caps.get(token).filter(|c| c.expires > Instant::now()).map(|c| c.scope.clone())
    }

    #[cfg(test)]
    fn expire_tickets(&self) {
        for t in self.tickets.lock().values_mut() {
            t.expires = Instant::now() - Duration::from_secs(1);
        }
    }
}

// MARK: - The nav action

pub(super) fn handles(request: &Value) -> bool {
    request.get("action").and_then(Value::as_str) == Some("deckPreview")
}

/// `deckPreview {pane, url}` or `deckPreview {pane, file}`: the preview origin's URL for a page on
/// this machine's loopback, or for a file (relative to the pane's folder, absolute or `~/…`).
/// `{url, open, origin}`: `url` carries the single-use ticket (for the side panel's frame),
/// `open` is the same preview without it (a new browser tab, once the cookie is set).
/// Errors: `relay` (the relay has no preview port), `unavailable` (no preview listener),
/// `remote`, `scheme`, `host`, `port`, `path`.
pub(super) fn perform(state: &WebTerminalState, request: &Value, headers: &HeaderMap, prefix: &str) -> NavOutcome {
    let pv = &state.preview;
    let origin = match origin_for(pv, headers, prefix) {
        Ok(origin) => origin,
        Err(error) => return NavOutcome::failure(error, StatusCode::CONFLICT),
    };
    let tunnel = prefix.strip_prefix("/t/").map(str::to_string);
    let (scope, target) = if let Some(url) = request.get("url").and_then(Value::as_str) {
        if super::remote::is_remote_id(deck_ui::field(request, "pane")) {
            return NavOutcome::failure("remote", StatusCode::CONFLICT);
        }
        let (port, path) = match loopback_target(url) {
            Ok(target) => target,
            Err(error) => return NavOutcome::failure(error, StatusCode::BAD_REQUEST),
        };
        if pv.own_port(port) {
            return NavOutcome::failure("port", StatusCode::FORBIDDEN);
        }
        (Scope::Port(port), path)
    } else if let Some(file) = request.get("file").and_then(Value::as_str) {
        let path = match deck_ui::file_target(state, request, file) {
            Ok(path) => path,
            Err(outcome) => return outcome,
        };
        let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else {
            return deck_ui::bad("path");
        };
        let id = folder_id(dir);
        let target = format!("{prefix}{PREFIX}/f/{id}/{}", encode_path(&name.to_string_lossy()));
        (Scope::Folder { id, dir: dir.to_path_buf() }, target)
    } else {
        return deck_ui::bad("request");
    };
    let ticket = pv.issue(scope, target.clone(), tunnel);
    NavOutcome::with(json!({
        "url": format!("{origin}{prefix}{PREFIX}/enter?ticket={ticket}"),
        "open": format!("{origin}{target}"),
        "origin": origin,
    }))
}

/// The preview origin as the page's browser reaches it: the page's host with the relay's preview
/// port (through a relay), or with this listener's port (direct).
fn origin_for(pv: &PreviewState, headers: &HeaderMap, prefix: &str) -> Result<String, &'static str> {
    let authority = ["x-forwarded-host", "host"]
        .iter()
        .find_map(|name| headers.get(*name).and_then(|v| v.to_str().ok()))
        .map(|v| v.split(',').next().unwrap_or("").trim().to_string())
        .filter(|v| !v.is_empty())
        .ok_or("host")?;
    let host = host_of_authority(&authority);
    let https = super::forwarded_https(headers);
    if prefix.is_empty() {
        let port = pv.listener_port();
        // The listener speaks plain HTTP: under a TLS front it would be mixed content.
        if port == 0 || https {
            return Err("unavailable");
        }
        return Ok(format!("http://{host}:{port}"));
    }
    let relay = pv.relay().ok_or("relay")?;
    if https && !relay.https {
        return Err("relay");
    }
    Ok(format!("{}://{host}:{}", if relay.https { "https" } else { "http" }, relay.port))
}

/// `host` of `host:port`, `[v6]` of `[v6]:port`.
fn host_of_authority(authority: &str) -> &str {
    if authority.starts_with('[') {
        return authority.find(']').map(|i| &authority[..=i]).unwrap_or(authority);
    }
    match authority.rsplit_once(':') {
        Some((host, port)) if !host.contains(':') && port.bytes().all(|b| b.is_ascii_digit()) => host,
        _ => authority,
    }
}

/// The port and request target of a URL on this machine's loopback (`localhost`, `127.0.0.1`,
/// `[::1]`, `0.0.0.0`, this machine's name).
fn loopback_target(url: &str) -> Result<(u16, String), &'static str> {
    let parsed = reqwest::Url::parse(url.trim()).map_err(|_| "url")?;
    if parsed.scheme() != "http" {
        return Err("scheme");
    }
    if !parsed.host_str().is_some_and(is_loopback_host) {
        return Err("host");
    }
    let port = parsed.port_or_known_default().ok_or("port")?;
    let mut target = parsed.path().to_string();
    if let Some(q) = parsed.query() {
        target.push('?');
        target.push_str(q);
    }
    if let Some(f) = parsed.fragment() {
        target.push('#');
        target.push_str(f);
    }
    Ok((port, target))
}

pub(super) fn is_loopback_host(host: &str) -> bool {
    let host = host.trim().trim_start_matches('[').trim_end_matches(']').trim_end_matches('.').to_ascii_lowercase();
    matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1" | "0.0.0.0")
        || host.ends_with(".localhost")
        || host_names().iter().any(|n| *n == host)
}

/// This machine's names (`name` and `name.local`), lowercased.
pub(super) fn host_names() -> &'static [String] {
    static NAMES: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    NAMES.get_or_init(|| {
        let Some(name) = machine_name() else { return Vec::new() };
        let base = name.trim().trim_end_matches('.').to_ascii_lowercase();
        let base = base.strip_suffix(".local").unwrap_or(&base).to_string();
        if base.is_empty() {
            return Vec::new();
        }
        vec![format!("{base}.local"), base]
    })
}

fn machine_name() -> Option<String> {
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
        if rc == 0 {
            let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            return std::str::from_utf8(&buf[..end]).ok().map(str::to_string);
        }
        None
    }
    #[cfg(not(unix))]
    {
        std::env::var("COMPUTERNAME").ok()
    }
}

fn folder_id(dir: &Path) -> String {
    let digest = Sha256::digest(dir.to_string_lossy().as_bytes());
    super::web_shell::hex(&digest[..8])
}

/// A path for a URL: every byte but unreserved ones and `/` percent-encoded.
fn encode_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn decode_path(path: &str) -> Option<String> {
    let bytes = path.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

// MARK: - The listener

/// Serves the preview origin on `listener` until the task is dropped.
pub async fn serve(listener: TcpListener, state: Arc<WebTerminalState>) {
    loop {
        let Ok((stream, _)) = listener.accept().await else {
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        let _ = stream.set_nodelay(true);
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let _ = handle(stream, &state.preview).await;
        });
    }
}

#[derive(Debug)]
struct Head {
    method: String,
    target: String,
    headers: Vec<(String, String)>,
}

impl Head {
    fn get(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }

    fn cookies<'a>(&'a self, name: &'a str) -> impl Iterator<Item = &'a str> + 'a {
        self.headers
            .iter()
            .filter(|(k, _)| k.eq_ignore_ascii_case("cookie"))
            .flat_map(|(_, v)| v.split(';'))
            .filter_map(move |pair| {
                let (k, v) = pair.trim().split_once('=')?;
                (k.trim() == name && !v.trim().is_empty()).then(|| v.trim())
            })
    }

    fn upgrade(&self) -> bool {
        self.get("upgrade").is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
    }

    fn zh(&self) -> bool {
        self.get("accept-language")
            .and_then(|v| v.split(',').next())
            .is_some_and(|v| v.trim().to_ascii_lowercase().starts_with("zh"))
    }

    fn https(&self) -> bool {
        self.get("x-forwarded-proto")
            .and_then(|v| v.split(',').next())
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("https"))
    }
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

/// A message head (up to its blank line) and the bytes read after it, starting from `buf`.
async fn read_head<R: AsyncRead + Unpin>(r: &mut R, mut buf: Vec<u8>, timeout: Duration) -> Option<(Vec<u8>, Vec<u8>)> {
    let mut chunk = [0u8; 8192];
    tokio::time::timeout(timeout, async {
        loop {
            if let Some(i) = find(&buf, b"\r\n\r\n") {
                let rest = buf.split_off(i + 4);
                return Some((buf, rest));
            }
            if buf.len() > MAX_HEAD {
                return None;
            }
            let n = r.read(&mut chunk).await.ok()?;
            if n == 0 {
                return None;
            }
            buf.extend_from_slice(&chunk[..n]);
        }
    })
    .await
    .ok()
    .flatten()
}

fn parse_headers<'a>(lines: impl Iterator<Item = &'a str>) -> Vec<(String, String)> {
    lines
        .filter_map(|line| line.split_once(':'))
        .map(|(k, v)| (k.trim().to_string(), v.trim().to_string()))
        .filter(|(k, _)| !k.is_empty())
        .collect()
}

fn parse_request(raw: &[u8]) -> Option<Head> {
    let text = std::str::from_utf8(raw).ok()?;
    let mut lines = text.split("\r\n");
    let mut first = lines.next()?.split(' ');
    let (method, target, version) = (first.next()?, first.next()?, first.next()?);
    if !version.starts_with("HTTP/1.") || method.is_empty() || target.is_empty() {
        return None;
    }
    Some(Head { method: method.to_string(), target: target.to_string(), headers: parse_headers(lines) })
}

/// The path and query of a request target (an absolute-form target loses its scheme and host).
fn origin_form(target: &str) -> &str {
    if let Some(rest) = target.strip_prefix("http://").or_else(|| target.strip_prefix("https://")) {
        return rest.find('/').map(|i| &rest[i..]).unwrap_or("/");
    }
    target
}

async fn handle(mut client: TcpStream, pv: &PreviewState) -> std::io::Result<()> {
    let Some((raw, rest)) = read_head(&mut client, Vec::new(), HEAD_TIMEOUT).await else {
        return Ok(());
    };
    let Some(req) = parse_request(&raw) else {
        return respond(&mut client, 400, "text/plain; charset=utf-8", b"Bad Request\n", &[]).await;
    };
    let target = origin_form(&req.target).to_string();
    let path = target.split(['?', '#']).next().unwrap_or("/");
    // Only the Web Shell's pages open previews, and a browser tab may: never another site.
    if req.get("sec-fetch-site").is_some_and(|s| s.eq_ignore_ascii_case("cross-site")) {
        return error(&mut client, &req, 403, Page::Refused).await;
    }
    let prefix = {
        let p = mount_prefix(path);
        let inner = &path[p.len()..];
        if !p.is_empty() && (inner == PREFIX || inner.starts_with(&format!("{PREFIX}/"))) {
            p
        } else {
            String::new()
        }
    };
    let inner = &path[prefix.len()..];
    if inner == format!("{PREFIX}/enter") {
        return enter(&mut client, &req, pv, &target, &prefix).await;
    }
    if let Some(rest_path) = inner.strip_prefix(&format!("{PREFIX}/f/")) {
        let (id, file) = rest_path.split_once('/').unwrap_or((rest_path, ""));
        let dir = req.cookies(COOKIE).find_map(|token| match pv.cap(token) {
            Some(Scope::Folder { id: cid, dir }) if cid == id => Some(dir),
            _ => None,
        });
        return match dir {
            Some(dir) => serve_file(&mut client, &req, &dir, file).await,
            None => error(&mut client, &req, 403, Page::NotOpen).await,
        };
    }
    if inner == PREFIX || inner.starts_with(&format!("{PREFIX}/")) {
        return error(&mut client, &req, 404, Page::NotFound).await;
    }
    let port = req.cookies(COOKIE).find_map(|token| match pv.cap(token) {
        Some(Scope::Port(port)) => Some(port),
        _ => None,
    });
    let Some(port) = port.filter(|p| !pv.own_port(*p)) else {
        return error(&mut client, &req, 403, Page::NotOpen).await;
    };
    // Every preview shares this origin: a service worker one page installed would answer for
    // every page previewed after it.
    if req.get("service-worker").is_some_and(|v| v.eq_ignore_ascii_case("script")) {
        return error(&mut client, &req, 403, Page::Refused).await;
    }
    proxy(client, &req, rest, port).await
}

/// `GET <prefix>/_fugue_preview/enter?ticket=…`.
async fn enter(client: &mut TcpStream, req: &Head, pv: &PreviewState, target: &str, prefix: &str) -> std::io::Result<()> {
    let ticket = target
        .split_once('?')
        .map(|(_, q)| q)
        .unwrap_or("")
        .split('&')
        .find_map(|kv| kv.strip_prefix("ticket="))
        .unwrap_or("");
    let tunnel = prefix.strip_prefix("/t/");
    let Some((token, scope, location)) = (!ticket.is_empty()).then(|| pv.redeem(ticket, tunnel)).flatten() else {
        return error(client, req, 403, Page::Expired).await;
    };
    let secure = if req.https() { "; Secure" } else { "" };
    let cookie_path = match &scope {
        Scope::Port(_) => "/".to_string(),
        Scope::Folder { id, .. } => format!("{prefix}{PREFIX}/f/{id}/"),
    };
    let mut headers = vec![
        format!("Location: {location}"),
        format!("Set-Cookie: {COOKIE}={token}; HttpOnly; SameSite=Lax{secure}; Path={cookie_path}; Max-Age={}", CAP_TTL.as_secs()),
    ];
    if let (Some(tunnel), Scope::Port(_)) = (tunnel, &scope) {
        headers.push(format!("Set-Cookie: {TUNNEL_COOKIE}={tunnel}; HttpOnly; SameSite=Lax{secure}; Path=/; Max-Age={}", CAP_TTL.as_secs()));
    }
    let refs: Vec<&str> = headers.iter().map(String::as_str).collect();
    respond(client, 302, "text/plain; charset=utf-8", b"", &refs).await
}

async fn respond(client: &mut TcpStream, status: u16, content_type: &str, body: &[u8], extra: &[&str]) -> std::io::Result<()> {
    let reason = StatusCode::from_u16(status).ok().and_then(|s| s.canonical_reason()).unwrap_or("Status");
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: no-store\r\n\
         X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n",
        body.len()
    );
    for h in extra {
        head.push_str(h);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");
    client.write_all(head.as_bytes()).await?;
    client.write_all(body).await?;
    client.shutdown().await
}

#[derive(Clone, Copy)]
enum Page {
    NotOpen,
    Expired,
    NotFound,
    /// The folder does not answer (`folder_wait`).
    Held,
    Refused,
    Unreachable(u16),
}

async fn error(client: &mut TcpStream, req: &Head, status: u16, page: Page) -> std::io::Result<()> {
    let zh = req.zh();
    let unreachable;
    let (title, detail) = match (page, zh) {
        (Page::NotOpen, false) => ("Preview Not Open", "Open this page again from the side panel of Fugue's Web Shell."),
        (Page::NotOpen, true) => ("预览未打开", "请在 Fugue Web Shell 的侧栏中重新打开此页面。"),
        (Page::Expired, false) => ("Preview Link Expired or Already Used", "Open the preview again from the side panel of Fugue's Web Shell."),
        (Page::Expired, true) => ("预览链接已过期或已被使用", "请在 Fugue Web Shell 的侧栏中重新打开预览。"),
        (Page::NotFound, false) => ("Not Found", "This file is not in the folder being previewed."),
        (Page::NotFound, true) => ("未找到", "该文件不在正在预览的文件夹中。"),
        (Page::Held, false) => ("The Folder Does Not Answer", "macOS may be asking on the screen of the computer running Fugue whether Fugue may read this folder. Allow it there, then open this page again."),
        (Page::Held, true) => ("文件夹没有回应", "macOS 可能正在运行 Fugue 的电脑屏幕上询问是否允许 Fugue 读取这个文件夹。请在那里点「允许」，再重新打开此页面。"),
        (Page::Refused, false) => ("Not Allowed", "The preview origin answers only Fugue's own pages."),
        (Page::Refused, true) => ("不允许", "预览来源只响应 Fugue 自己的页面。"),
        (Page::Unreachable(port), false) => {
            unreachable = format!("Nothing answers on localhost:{port} on the computer running Fugue.");
            ("Page Not Reachable", unreachable.as_str())
        }
        (Page::Unreachable(port), true) => {
            unreachable = format!("运行 Fugue 的电脑上 localhost:{port} 没有响应。");
            ("页面无法访问", unreachable.as_str())
        }
    };
    let html = render_error_page(status, title, detail, zh);
    respond(client, status, "text/html; charset=utf-8", html.as_bytes(), &[]).await
}

// MARK: - File mode

async fn serve_file(client: &mut TcpStream, req: &Head, dir: &Path, rest: &str) -> std::io::Result<()> {
    let head_only = req.method == "HEAD";
    if !head_only && req.method != "GET" {
        return respond(client, 405, "text/plain; charset=utf-8", b"Method Not Allowed\n", &["Allow: GET, HEAD"]).await;
    }
    let (folder, rest) = (dir.to_path_buf(), rest.to_string());
    let opened = within_async(dir, FILE_WAIT, move || {
        let path = file_in(&folder, &rest)?;
        Some((std::fs::File::open(&path).ok()?, path))
    });
    let (mut file, path) = match opened.await {
        Ok(Some((file, path))) => (tokio::fs::File::from_std(file), path),
        Ok(None) => return error(client, req, 404, Page::NotFound).await,
        Err(_) => return error(client, req, 504, Page::Held).await,
    };
    let len = file.metadata().await.map(|m| m.len()).unwrap_or(0);
    let mime = mime_for(&path);
    let (status, start, end) = match req.get("range").and_then(|r| parse_range(r, len)) {
        Some(Ok((start, end))) => (206, start, end),
        Some(Err(())) => {
            let range = format!("Content-Range: bytes */{len}");
            return respond(client, 416, "text/plain; charset=utf-8", b"", &[&range, "Accept-Ranges: bytes"]).await;
        }
        None => (200, 0, len.saturating_sub(1)),
    };
    let count = if len == 0 { 0 } else { end - start + 1 };
    let reason = if status == 206 { "Partial Content" } else { "OK" };
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {mime}\r\nContent-Length: {count}\r\nAccept-Ranges: bytes\r\n\
         Cache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n"
    );
    if status == 206 {
        head.push_str(&format!("Content-Range: bytes {start}-{end}/{len}\r\n"));
    }
    head.push_str("\r\n");
    client.write_all(head.as_bytes()).await?;
    if !head_only && count > 0 {
        file.seek(std::io::SeekFrom::Start(start)).await?;
        let mut body = file.take(count);
        tokio::io::copy(&mut body, client).await?;
    }
    client.shutdown().await
}

/// The file a URL path names inside `dir` (canonical): no `..`, no symlink out of it; a folder
/// is its `index.html`.
fn file_in(dir: &Path, rest: &str) -> Option<PathBuf> {
    let text = decode_path(rest)?;
    if text.contains('\0') || text.contains('\\') {
        return None;
    }
    let mut path = dir.to_path_buf();
    for segment in text.split('/') {
        match segment {
            "" | "." => continue,
            ".." => return None,
            s if cfg!(windows) && s.contains(':') => return None,
            s => path.push(s),
        }
    }
    let mut real = path.canonicalize().ok()?;
    if real.is_dir() {
        real = real.join("index.html").canonicalize().ok()?;
    }
    (real.starts_with(dir) && real.is_file()).then_some(real)
}

/// One byte range of a file `len` long: `Ok((first, last))`, `Err` when it cannot be satisfied,
/// `None` to send the whole file (no range, a malformed one, or several).
fn parse_range(value: &str, len: u64) -> Option<Result<(u64, u64), ()>> {
    let spec = value.trim().strip_prefix("bytes=")?;
    if spec.contains(',') {
        return None;
    }
    let (a, b) = spec.split_once('-')?;
    let (a, b) = (a.trim(), b.trim());
    let range = if a.is_empty() {
        let n: u64 = b.parse().ok()?;
        if n == 0 || len == 0 {
            return Some(Err(()));
        }
        (len.saturating_sub(n), len - 1)
    } else {
        let start: u64 = a.parse().ok()?;
        let end = if b.is_empty() { len.saturating_sub(1) } else { b.parse::<u64>().ok()?.min(len.saturating_sub(1)) };
        (start, end)
    };
    if len == 0 || range.0 >= len || range.0 > range.1 {
        return Some(Err(()));
    }
    Some(Ok(range))
}

pub(super) fn mime_for(path: &Path) -> &'static str {
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "xhtml" => "application/xhtml+xml",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" | "cjs" => "text/javascript; charset=utf-8",
        "json" | "map" => "application/json",
        "wasm" => "application/wasm",
        "xml" => "application/xml",
        "csv" => "text/csv; charset=utf-8",
        "txt" | "md" | "markdown" | "log" | "text" => "text/plain; charset=utf-8",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "avif" => "image/avif",
        "ico" => "image/x-icon",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "pdf" => "application/pdf",
        "mp4" | "m4v" => "video/mp4",
        "webm" => "video/webm",
        "mov" => "video/quicktime",
        "ogv" => "video/ogg",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "m4a" => "audio/mp4",
        "aac" => "audio/aac",
        "ogg" | "oga" | "opus" => "audio/ogg",
        "flac" => "audio/flac",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        _ => "application/octet-stream",
    }
}

// MARK: - Proxy mode

async fn connect_loopback(port: u16) -> Option<TcpStream> {
    for addr in [std::net::SocketAddr::from(([127, 0, 0, 1], port)), std::net::SocketAddr::from((std::net::Ipv6Addr::LOCALHOST, port))] {
        if let Ok(Ok(stream)) = tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect(addr)).await {
            let _ = stream.set_nodelay(true);
            return Some(stream);
        }
    }
    None
}

async fn proxy(mut client: TcpStream, req: &Head, rest: Vec<u8>, port: u16) -> std::io::Result<()> {
    let Some(mut upstream) = connect_loopback(port).await else {
        return error(&mut client, req, 502, Page::Unreachable(port)).await;
    };
    let upgrade = req.upgrade();
    upstream.write_all(request_head(req, port).as_bytes()).await?;
    upstream.write_all(&rest).await?;
    let (mut cr, mut cw) = client.into_split();
    let (mut ur, mut uw) = upstream.into_split();
    // The request's body (or a socket's frames) as it comes.
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut cr, &mut uw).await;
        let _ = uw.shutdown().await;
    });
    let mut buf = Vec::new();
    loop {
        let Some((raw, after)) = read_head(&mut ur, buf, ANSWER_TIMEOUT).await else {
            up.abort();
            let html = render_error_page(502, "Bad Gateway", &format!("localhost:{port}"), false);
            let head = format!(
                "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                html.len()
            );
            let _ = cw.write_all(head.as_bytes()).await;
            let _ = cw.write_all(html.as_bytes()).await;
            return cw.shutdown().await;
        };
        let status = std::str::from_utf8(&raw)
            .ok()
            .and_then(|t| t.split(' ').nth(1))
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        cw.write_all(response_head(&raw, port, upgrade && status == 101).as_bytes()).await?;
        // An interim answer (100, 103) is followed by the real one.
        if (100..200).contains(&status) && status != 101 {
            buf = after;
            continue;
        }
        cw.write_all(&after).await?;
        break;
    }
    let _ = tokio::io::copy(&mut ur, &mut cw).await;
    up.abort();
    cw.shutdown().await
}

/// The request as the target gets it: to `localhost:<port>`, one per connection (or upgraded),
/// with no Fugue cookie, and the preview origin's `Origin`/`Referer` named as the target's own.
fn request_head(req: &Head, port: u16) -> String {
    let target = origin_form(&req.target);
    let mine = req.get("host").unwrap_or("").to_string();
    let own = format!("http://localhost:{port}");
    let mut out = format!("{} {target} HTTP/1.1\r\nHost: localhost:{port}\r\n", req.method);
    for (name, value) in &req.headers {
        let lower = name.to_ascii_lowercase();
        let value = match lower.as_str() {
            "host" | "connection" | "keep-alive" | "proxy-connection" | "upgrade" | "expect" | "te" | "trailer"
            | "forwarded" | "proxy-authorization" => continue,
            l if l.starts_with("x-forwarded-") => continue,
            "cookie" => {
                let kept = without_fugue_cookies(value);
                if kept.is_empty() {
                    continue;
                }
                kept
            }
            "origin" | "referer" => rebase(value, &mine, &own),
            _ => value.clone(),
        };
        out.push_str(&format!("{name}: {value}\r\n"));
    }
    if req.upgrade() {
        out.push_str(&format!("Connection: Upgrade\r\nUpgrade: {}\r\n", req.get("upgrade").unwrap_or("websocket")));
    } else {
        out.push_str("Connection: close\r\n");
    }
    out.push_str("\r\n");
    out
}

/// `value` (an Origin or Referer) on the preview origin `mine`, moved to `own`.
fn rebase(value: &str, mine: &str, own: &str) -> String {
    if mine.is_empty() {
        return value.to_string();
    }
    for scheme in ["http://", "https://"] {
        let origin = format!("{scheme}{mine}");
        if let Some(rest) = value.strip_prefix(&origin) {
            if rest.is_empty() || rest.starts_with('/') || rest.starts_with('?') {
                return format!("{own}{rest}");
            }
        }
    }
    value.to_string()
}

fn is_fugue_cookie(name: &str) -> bool {
    name.trim().to_ascii_lowercase().starts_with("fugue_")
}

fn without_fugue_cookies(value: &str) -> String {
    value
        .split(';')
        .map(str::trim)
        .filter(|pair| !pair.is_empty() && !is_fugue_cookie(pair.split('=').next().unwrap_or("")))
        .collect::<Vec<_>>()
        .join("; ")
}

/// The answer's head as the browser gets it (see the module comment).
fn response_head(raw: &[u8], port: u16, upgraded: bool) -> String {
    let text = String::from_utf8_lossy(raw);
    let mut lines = text.split("\r\n");
    let mut out = format!("{}\r\n", lines.next().unwrap_or("HTTP/1.1 502 Bad Gateway"));
    for (name, value) in parse_headers(lines) {
        let lower = name.to_ascii_lowercase();
        let value = match lower.as_str() {
            "x-frame-options" | "strict-transport-security" | "clear-site-data" | "public-key-pins" | "alt-svc" => continue,
            "connection" | "keep-alive" if !upgraded => continue,
            "content-security-policy" | "content-security-policy-report-only" => {
                let kept = without_frame_ancestors(&value);
                if kept.is_empty() {
                    continue;
                }
                kept
            }
            "location" | "content-location" => relative_location(&value, port),
            "set-cookie" => match cleaned_set_cookie(&value) {
                Some(v) => v,
                None => continue,
            },
            _ => value,
        };
        out.push_str(&format!("{name}: {value}\r\n"));
    }
    if !upgraded {
        out.push_str("Connection: close\r\n");
    }
    out.push_str("\r\n");
    out
}

fn without_frame_ancestors(csp: &str) -> String {
    csp.split(';')
        .map(str::trim)
        .filter(|d| !d.is_empty() && !d.to_ascii_lowercase().starts_with("frame-ancestors"))
        .collect::<Vec<_>>()
        .join("; ")
}

/// A `Location` naming the target itself (`http://localhost:<port>/x`) as a path (`/x`).
fn relative_location(value: &str, port: u16) -> String {
    let Ok(url) = reqwest::Url::parse(value.trim()) else {
        return value.to_string();
    };
    let own = matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some_and(is_loopback_host)
        && url.port_or_known_default() == Some(port);
    if !own {
        return value.to_string();
    }
    let mut path = url.path().to_string();
    if let Some(q) = url.query() {
        path.push('?');
        path.push_str(q);
    }
    if let Some(f) = url.fragment() {
        path.push('#');
        path.push_str(f);
    }
    path
}

/// A target's cookie, without its `Domain` (the browser's host is the preview origin's); none
/// named like Fugue's own.
fn cleaned_set_cookie(value: &str) -> Option<String> {
    let mut parts = value.split(';');
    let pair = parts.next()?.trim();
    if is_fugue_cookie(pair.split('=').next().unwrap_or("")) {
        return None;
    }
    let mut out = vec![pair.to_string()];
    out.extend(
        parts
            .map(str::trim)
            .filter(|a| !a.is_empty() && !a.to_ascii_lowercase().starts_with("domain="))
            .map(str::to_string),
    );
    Some(out.join("; "))
}

#[cfg(test)]
#[path = "web_terminal_preview_tests.rs"]
mod tests;
