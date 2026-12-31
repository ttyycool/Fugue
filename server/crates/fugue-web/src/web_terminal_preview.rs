//! The preview origin: the Web Shell side panel's local web pages and files, shown from a second
//! listener of this server (`fugue-server --preview-port`) so that they never run on the Web
//! Shell's own origin (its API, its sockets, typing into terminals).
//!
//! The listener serves nothing but previews:
//! - `GET <prefix>/_fugue_preview/enter?ticket=…`: trades a single-use ticket (60 s, from the
//!   page's `deckPreview` nav action) for a capability in the HttpOnly `fugue_pv` cookie, then
//!   redirects to the preview. A capability is one web site, or one file's folder, never more.
//! - `<prefix>/_fugue_preview/f/<id>/<path>`: file mode. The bytes of a file inside the
//!   capability's folder (`id` names the folder), with its MIME type and `Range` (video seeks).
//!   The URL keeps the folder's structure, so an HTML file's relative links resolve. Its cookie's
//!   `Path` is that folder's, so several file previews live side by side.
//! - anything else: proxy mode. The request goes as it is (root-relative URLs just work) to the
//!   site of the browser's capability (cookie `Path=/`: one per browser, the site opened last
//!   wins), WebSocket upgrades included (hot reload). A site is on the loopback or the local
//!   network of the machine whose terminal named it: this one, or a saved remote host, which this
//!   server then asks to connect (`site`, also for what the answers lose on the way).
//!
//! `<prefix>` is `/t/<tunnel>` through `fugue_relay.py` (its preview port routes such paths by
//! path, and every other path by the `fugue_pv_tunnel` cookie the entry sets) and empty on a
//! direct connection. Every request is one connection (`Connection: close`).

use super::site::{self, origin_form, parse_request, read_head, respond, DialVia, Head, Onward, Site, HEAD_TIMEOUT};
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
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

pub const PREFIX: &str = "/_fugue_preview";
pub const COOKIE: &str = "fugue_pv";
pub const TUNNEL_COOKIE: &str = "fugue_pv_tunnel";
const TICKET_TTL: Duration = Duration::from_secs(60);
const CAP_TTL: Duration = Duration::from_secs(8 * 3600);
const MAX_TICKETS: usize = 256;
const MAX_CAPS: usize = 1024;
/// How long a file of a previewed folder may take to open.
const FILE_WAIT: Duration = Duration::from_secs(15);

#[derive(Debug, Clone, PartialEq, Eq)]
enum Scope {
    Site(Site),
    Folder { id: String, dir: PathBuf },
}

struct Ticket {
    scope: Scope,
    /// Where the entry redirects: a raw path for a site, the file's URL for a folder.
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
    /// Reaches the sites of the saved remote hosts (`None`: this server has no remote hosts).
    via: RwLock<Option<DialVia>>,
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

    pub fn set_via(&self, dial: DialVia) {
        *self.via.write() = Some(dial);
    }

    /// A port this server itself answers web pages on (0 is no port).
    pub fn own_port(&self, port: u16) -> bool {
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
/// the loopback or the local network of the pane's machine, or for a file of this machine (relative
/// to the pane's folder, absolute or `~/…`). `owner`: an owner's Web Shell page; any other reaches
/// this machine's loopback only.
/// `{url, open, origin}`: `url` carries the single-use ticket (for the side panel's frame),
/// `open` is the same preview without it (a new browser tab, once the cookie is set).
/// Errors: `relay` (the relay has no preview port), `unavailable` (no preview listener),
/// `remote`, `scheme`, `host`, `port`, `path`.
pub(super) fn perform(state: &WebTerminalState, owner: bool, request: &Value, headers: &HeaderMap, prefix: &str) -> NavOutcome {
    let pv = &state.preview;
    let origin = match origin_for(pv, headers, prefix) {
        Ok(origin) => origin,
        Err(error) => return NavOutcome::failure(error, StatusCode::CONFLICT),
    };
    let tunnel = prefix.strip_prefix("/t/").map(str::to_string);
    let (scope, target) = if let Some(url) = request.get("url").and_then(Value::as_str) {
        let host = super::remote::host_of(deck_ui::field(request, "pane"));
        if host.is_some() && (!owner || pv.via.read().is_none()) {
            return NavOutcome::failure("remote", StatusCode::CONFLICT);
        }
        let (site, path) = match Site::of(url, host) {
            Ok((site, _)) if !owner && !site.is_loopback() => return NavOutcome::failure("host", StatusCode::BAD_REQUEST),
            Ok(target) => target,
            Err(error) => return NavOutcome::failure(error, StatusCode::BAD_REQUEST),
        };
        if site.via.is_none() && site.is_loopback() && pv.own_port(site.port) {
            return NavOutcome::failure("port", StatusCode::FORBIDDEN);
        }
        (Scope::Site(site), path)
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
            let _ = handle(stream, &state).await;
        });
    }
}

async fn handle(mut client: TcpStream, state: &Arc<WebTerminalState>) -> std::io::Result<()> {
    let pv = &state.preview;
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
    let site = req.cookies(COOKIE).find_map(|token| match pv.cap(token) {
        Some(Scope::Site(site)) => Some(site),
        _ => None,
    });
    let Some(site) = site else {
        return error(&mut client, &req, 403, Page::NotOpen).await;
    };
    // Every preview shares this origin: a service worker one page installed would answer for
    // every page previewed after it.
    if req.get("service-worker").is_some_and(|v| v.eq_ignore_ascii_case("script")) {
        return error(&mut client, &req, 403, Page::Refused).await;
    }
    let via = pv.via.read().clone();
    let reached = site::reach(&site, via.as_ref(), &|port| pv.own_port(port)).await;
    let onward = onward(state, &site, &req);
    site::answer(client, &req, rest, &site, reached, onward.as_ref()).await
}

/// How a page's own redirects reach another site of its machine: through a new ticket, as the side
/// panel would open it. Not for a page's parts, which would turn the whole preview to that site.
fn onward(state: &Arc<WebTerminalState>, from: &Site, req: &Head) -> Option<Onward> {
    if req.get("sec-fetch-mode").is_some_and(|mode| !mode.eq_ignore_ascii_case("navigate")) {
        return None;
    }
    let prefix = req.cookies(TUNNEL_COOKIE).next().map(|tunnel| mount_prefix(&format!("/t/{tunnel}/"))).unwrap_or_default();
    // Only an owner's page previews more than this machine's loopback.
    let loopback_only = from.via.is_none() && from.is_loopback();
    let state = Arc::clone(state);
    Some(Arc::new(move |site: Site, path: String| {
        let pv = &state.preview;
        let own = site.via.is_none() && site.is_loopback() && pv.own_port(site.port);
        let url = (!own && (site.is_loopback() || !loopback_only)).then(|| {
            let ticket = pv.issue(Scope::Site(site), path, prefix.strip_prefix("/t/").map(str::to_string));
            format!("{prefix}{PREFIX}/enter?ticket={ticket}")
        });
        Box::pin(async move { url })
    }))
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
        Scope::Site(_) => "/".to_string(),
        Scope::Folder { id, .. } => format!("{prefix}{PREFIX}/f/{id}/"),
    };
    let mut headers = vec![
        format!("Location: {location}"),
        format!("Set-Cookie: {COOKIE}={token}; HttpOnly; SameSite=Lax{secure}; Path={cookie_path}; Max-Age={}", CAP_TTL.as_secs()),
    ];
    if let (Some(tunnel), Scope::Site(_)) = (tunnel, &scope) {
        headers.push(format!("Set-Cookie: {TUNNEL_COOKIE}={tunnel}; HttpOnly; SameSite=Lax{secure}; Path=/; Max-Age={}", CAP_TTL.as_secs()));
    }
    let refs: Vec<&str> = headers.iter().map(String::as_str).collect();
    respond(client, 302, "text/plain; charset=utf-8", b"", &refs).await
}

#[derive(Clone, Copy)]
enum Page {
    NotOpen,
    Expired,
    NotFound,
    /// The folder does not answer (`folder_wait`).
    Held,
    Refused,
}

async fn error(client: &mut TcpStream, req: &Head, status: u16, page: Page) -> std::io::Result<()> {
    let zh = req.zh();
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

#[cfg(test)]
#[path = "web_terminal_preview_tests.rs"]
mod tests;
