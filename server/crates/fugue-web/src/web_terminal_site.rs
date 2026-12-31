//! A web site on a machine's loopback or its local network, opened from somewhere else: the
//! request is made on that machine ([`Site::via`]: a saved remote host, or this one) and its answer
//! handed on. The Web Shell's preview origin (`preview`) and the loopback listeners a desktop app
//! opens links of a remote conversation on (`fugue-server`'s `via_host`) both answer with
//! [`answer`]; a page on the internet is never proxied.
//!
//! Every request is one connection (`Connection: close`), WebSocket upgrades included (hot
//! reload). The site sees its own address in `Host`, `Origin` and `Referer`, and never Fugue's
//! cookies (browsers do not keep cookies apart by port). `X-Frame-Options`, the CSP's
//! `frame-ancestors`, HSTS and `Clear-Site-Data` are taken off the answers, a `Location` naming the
//! site itself becomes a path, and one naming another site of the same machine is opened the same
//! way ([`Onward`]).

use super::render_error_page;
use axum::http::StatusCode;
use std::future::Future;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

const MAX_HEAD: usize = 64 * 1024;
pub(super) const HEAD_TIMEOUT: Duration = Duration::from_secs(15);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a proxied page may take to start its answer.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(120);

/// On every request made from a remote host. One that comes back to a loopback listener of Fugue's
/// (`site_loopback`) went round: the saved host is this very machine.
pub(super) const VIA_HEADER: &str = "Fugue-Via";

/// A web site on a private address, and the machine it is opened from.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Site {
    /// The saved remote host (its id) whose machine reaches the site; `None`: this machine.
    pub via: Option<String>,
    pub tls: bool,
    /// Lowercased; every name of the machine's loopback is `localhost`, an IPv6 address has no
    /// brackets.
    pub host: String,
    pub port: u16,
}

impl Site {
    /// The site of a web address and the path (query and fragment too) in it. Errors: `url`,
    /// `scheme` (not http or https), `host` (not a private address: open it directly), `port`.
    pub fn of(url: &str, via: Option<&str>) -> Result<(Self, String), &'static str> {
        let parsed = reqwest::Url::parse(url.trim()).map_err(|_| "url")?;
        let tls = match parsed.scheme() {
            "http" => false,
            "https" => true,
            _ => return Err("scheme"),
        };
        let host = plain_host(parsed.host_str().ok_or("host")?);
        let host = if loopback(&host, via.is_none()) {
            "localhost".to_string()
        } else if is_private_host(&host) {
            host
        } else {
            return Err("host");
        };
        let port = parsed.port_or_known_default().filter(|p| *p > 0).ok_or("port")?;
        Ok((Self { via: via.map(str::to_string), tls, host, port }, path_of(&parsed)))
    }

    pub fn is_loopback(&self) -> bool {
        self.host == "localhost"
    }

    /// `host:port` as a browser writes it in `Host`: without the scheme's own port.
    fn authority(&self) -> String {
        let host = if self.host.contains(':') { format!("[{}]", self.host) } else { self.host.clone() };
        if self.port == if self.tls { 443 } else { 80 } {
            host
        } else {
            format!("{host}:{}", self.port)
        }
    }

    pub fn origin(&self) -> String {
        format!("{}://{}", if self.tls { "https" } else { "http" }, self.authority())
    }

    /// Whether `url` is on this site.
    fn has(&self, url: &reqwest::Url) -> bool {
        matches!(url.scheme(), "http" | "https")
            && url.port_or_known_default() == Some(self.port)
            && (url.scheme() == "https") == self.tls
            && url.host_str().is_some_and(|h| {
                let h = plain_host(h);
                h == self.host || self.is_loopback() && loopback(&h, self.via.is_none())
            })
    }
}

fn path_of(url: &reqwest::Url) -> String {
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

fn plain_host(host: &str) -> String {
    host.trim().trim_start_matches('[').trim_end_matches(']').trim_end_matches('.').to_ascii_lowercase()
}

/// A name of the loopback of the machine that opens it; `here`: this machine, whose own names
/// count too.
fn loopback(host: &str, here: bool) -> bool {
    matches!(host, "0.0.0.0" | "::") || is_loopback_name(host) || here && host_names().iter().any(|n| n == host)
}

/// A name every machine's browser takes for its own loopback.
pub(super) fn is_loopback_name(host: &str) -> bool {
    let host = plain_host(host);
    matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1") || host.ends_with(".localhost")
}

/// Addresses no one outside a machine or its network reaches: loopback, RFC 1918, link-local,
/// carrier-grade NAT (where Tailscale's are) and IPv6's local ones.
pub fn is_private_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            v4.is_loopback() || v4.is_private() || v4.is_link_local() || (o[0] == 100 && o[1] & 0xc0 == 64)
        }
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => is_private_ip(IpAddr::V4(v4)),
            None => v6.is_loopback() || v6.segments()[0] & 0xfe00 == 0xfc00 || v6.segments()[0] & 0xffc0 == 0xfe80,
        },
    }
}

/// Whether a web address on `host` is opened through the machine that named it: a private IP
/// address, or a name only a local network knows (one word, `.local`, `.lan`, …). The page's own
/// rule is `pvPrivate` (palette.js).
pub fn is_private_host(host: &str) -> bool {
    let host = plain_host(host);
    if let Ok(ip) = host.parse::<IpAddr>() {
        return is_private_ip(ip) || ip.is_unspecified();
    }
    !host.is_empty()
        && (!host.contains('.')
            || [".localhost", ".local", ".lan", ".internal", ".home.arpa"].iter().any(|end| host.ends_with(end)))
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

// MARK: - HTTP heads

#[derive(Debug)]
pub struct Head {
    pub(super) method: String,
    pub(super) target: String,
    pub(super) headers: Vec<(String, String)>,
}

impl Head {
    pub(super) fn get(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }

    pub(super) fn cookies<'a>(&'a self, name: &'a str) -> impl Iterator<Item = &'a str> + 'a {
        self.headers
            .iter()
            .filter(|(k, _)| k.eq_ignore_ascii_case("cookie"))
            .flat_map(|(_, v)| v.split(';'))
            .filter_map(move |pair| {
                let (k, v) = pair.trim().split_once('=')?;
                (k.trim() == name && !v.trim().is_empty()).then(|| v.trim())
            })
    }

    pub(super) fn upgrade(&self) -> bool {
        self.get("upgrade").is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
    }

    pub(super) fn zh(&self) -> bool {
        self.get("accept-language")
            .and_then(|v| v.split(',').next())
            .is_some_and(|v| v.trim().to_ascii_lowercase().starts_with("zh"))
    }

    pub(super) fn https(&self) -> bool {
        self.get("x-forwarded-proto")
            .and_then(|v| v.split(',').next())
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("https"))
    }
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

/// A message head (up to its blank line) and the bytes read after it, starting from `buf`.
pub(super) async fn read_head<R: AsyncRead + Unpin>(r: &mut R, mut buf: Vec<u8>, timeout: Duration) -> Option<(Vec<u8>, Vec<u8>)> {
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

pub(super) fn parse_request(raw: &[u8]) -> Option<Head> {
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
pub(super) fn origin_form(target: &str) -> &str {
    if let Some(rest) = target.strip_prefix("http://").or_else(|| target.strip_prefix("https://")) {
        return rest.find('/').map(|i| &rest[i..]).unwrap_or("/");
    }
    target
}

pub(super) async fn respond(client: &mut TcpStream, status: u16, content_type: &str, body: &[u8], extra: &[&str]) -> std::io::Result<()> {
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

// MARK: - Reaching the site

/// A connection to a site.
pub trait Io: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> Io for T {}

/// Why a site was not reached.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DialError {
    /// Nothing answers at the address.
    Unreachable,
    /// Not a private address, or one of Fugue's own ports.
    Refused,
    /// The remote host's server is too old to open sites.
    OldServer,
    /// The remote host itself is not reached.
    HostOffline,
}

pub type Dialed = Pin<Box<dyn Future<Output = Result<Box<dyn Io>, DialError>> + Send>>;
/// Opens `host:port` from the saved remote host with this id.
pub type DialVia = Arc<dyn Fn(String, String, u16) -> Dialed + Send + Sync>;
/// Where the browser finds a path of another site, which a site sent it on to (`None`: where the
/// site said).
pub type Onward = Arc<dyn Fn(Site, String) -> Pin<Box<dyn Future<Output = Option<String>> + Send>> + Send + Sync>;

/// Whether `ip` is this machine's: only its own addresses can be bound.
fn is_own_ip(ip: IpAddr) -> bool {
    ip.is_loopback() || std::net::UdpSocket::bind(SocketAddr::new(ip, 0)).is_ok()
}

/// Opens `host:port` from this machine, when it is a private address and not a port Fugue itself
/// answers on here (`own_port`).
pub async fn dial_private(host: &str, port: u16, own_port: &(dyn Fn(u16) -> bool + Send + Sync)) -> Result<TcpStream, DialError> {
    let host = plain_host(host);
    let addrs: Vec<IpAddr> = if loopback(&host, true) {
        vec![Ipv4Addr::LOCALHOST.into(), Ipv6Addr::LOCALHOST.into()]
    } else if let Ok(ip) = host.parse::<IpAddr>() {
        vec![ip]
    } else {
        let found = tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::lookup_host((host.as_str(), port))).await;
        let Ok(Ok(found)) = found else { return Err(DialError::Unreachable) };
        found.map(|a| a.ip()).collect()
    };
    let own = own_port(port);
    let addrs: Vec<IpAddr> = addrs.into_iter().filter(|ip| is_private_ip(*ip) && !(own && is_own_ip(*ip))).collect();
    if addrs.is_empty() {
        return Err(DialError::Refused);
    }
    for ip in addrs {
        if let Ok(Ok(stream)) = tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect(SocketAddr::new(ip, port))).await {
            let _ = stream.set_nodelay(true);
            return Ok(stream);
        }
    }
    Err(DialError::Unreachable)
}

/// A connection to the site, from the machine it is opened from, ready for a request.
pub async fn reach(site: &Site, via: Option<&DialVia>, own_port: &(dyn Fn(u16) -> bool + Send + Sync)) -> Result<Box<dyn Io>, DialError> {
    let io: Box<dyn Io> = match (&site.via, via) {
        (None, _) => Box::new(dial_private(&site.host, site.port, own_port).await?),
        (Some(host), Some(dial)) => dial(host.clone(), site.host.clone(), site.port).await?,
        (Some(_), None) => return Err(DialError::HostOffline),
    };
    if !site.tls {
        return Ok(io);
    }
    let name = rustls::pki_types::ServerName::try_from(site.host.clone()).map_err(|_| DialError::Refused)?;
    let shaken = tokio::time::timeout(ANSWER_TIMEOUT, tls::connector().connect(name, io)).await;
    match shaken {
        Ok(Ok(stream)) => Ok(Box::new(stream)),
        _ => Err(DialError::Unreachable),
    }
}

/// HTTPS to a private address. No public authority signs one's certificate, so it is not checked:
/// a browser there would only offer to go on anyway.
mod tls {
    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::crypto::{ring, verify_tls12_signature, verify_tls13_signature, CryptoProvider};
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
    use rustls::{ClientConfig, DigitallySignedStruct, Error, SignatureScheme};
    use std::sync::{Arc, OnceLock};
    use tokio_rustls::TlsConnector;

    #[derive(Debug)]
    struct AnyCertificate(CryptoProvider);

    impl ServerCertVerifier for AnyCertificate {
        fn verify_server_cert(&self, _: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, Error> {
            Ok(ServerCertVerified::assertion())
        }
        fn verify_tls12_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
            verify_tls12_signature(message, cert, dss, &self.0.signature_verification_algorithms)
        }
        fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
            verify_tls13_signature(message, cert, dss, &self.0.signature_verification_algorithms)
        }
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            self.0.signature_verification_algorithms.supported_schemes()
        }
    }

    pub(super) fn connector() -> TlsConnector {
        static CONFIG: OnceLock<Arc<ClientConfig>> = OnceLock::new();
        let config = CONFIG.get_or_init(|| {
            let provider = ring::default_provider();
            let mut config = ClientConfig::builder_with_provider(Arc::new(provider.clone()))
                .with_safe_default_protocol_versions()
                .expect("ring speaks TLS 1.2 and 1.3")
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(AnyCertificate(provider)))
                .with_no_client_auth();
            config.alpn_protocols = vec![b"http/1.1".to_vec()];
            Arc::new(config)
        });
        TlsConnector::from(Arc::clone(config))
    }
}

// MARK: - Answering

fn failure_page(site: &Site, error: DialError, zh: bool) -> (u16, &'static str, String) {
    let at = site.origin();
    let there = match (site.via.is_some(), zh) {
        (true, false) => "the remote host",
        (true, true) => "远端主机",
        (false, false) => "the computer running Fugue",
        (false, true) => "运行 Fugue 的电脑",
    };
    match (error, zh) {
        (DialError::Unreachable, false) => (502, "Page Not Reachable", format!("Nothing answers at {at} on {there}.")),
        (DialError::Unreachable, true) => (502, "页面无法访问", format!("{there}上 {at} 没有响应。")),
        (DialError::Refused, false) => (403, "Not Allowed", format!("Fugue opens only addresses of {there} and its local network here, not its own: {at}")),
        (DialError::Refused, true) => (403, "不允许", format!("这里只能打开{there}本机和局域网的地址，也不包括 Fugue 自己的：{at}")),
        (DialError::OldServer, false) => (502, "Update Fugue Server", format!("Fugue Server on the remote host is too old to open {at} from there. Update it, then open this page again.")),
        (DialError::OldServer, true) => (502, "需要更新 Fugue Server", format!("远端主机上的 Fugue Server 版本较旧，还不能从那里打开 {at}。更新后再重新打开此页面。")),
        (DialError::HostOffline, false) => (502, "Remote Host Not Connected", format!("The remote host cannot be reached, so {at} cannot be opened from it.")),
        (DialError::HostOffline, true) => (502, "远端主机未连接", format!("无法连接远端主机，因此打不开它上面的 {at}。")),
    }
}

/// Answers `req`, read from `client` with `rest` after its head, with the site's answer.
pub(super) async fn answer(
    mut client: TcpStream,
    req: &Head,
    rest: Vec<u8>,
    site: &Site,
    reached: Result<Box<dyn Io>, DialError>,
    onward: Option<&Onward>,
) -> std::io::Result<()> {
    let upstream = match reached {
        Ok(io) => io,
        // An address of the local network may be reached from here too, as it was before hosts
        // could open sites: the browser goes there itself.
        Err(DialError::OldServer) if !site.is_loopback() && matches!(req.method.as_str(), "GET" | "HEAD") && !req.upgrade() => {
            let to = format!("Location: {}{}", site.origin(), origin_form(&req.target));
            return respond(&mut client, 302, "text/plain; charset=utf-8", b"", &[&to]).await;
        }
        Err(error) => {
            let (status, title, detail) = failure_page(site, error, req.zh());
            let html = render_error_page(status, title, &detail, req.zh());
            return respond(&mut client, status, "text/html; charset=utf-8", html.as_bytes(), &[]).await;
        }
    };
    let upgrade = req.upgrade();
    let (mut ur, mut uw) = tokio::io::split(upstream);
    uw.write_all(request_head(req, site).as_bytes()).await?;
    uw.write_all(&rest).await?;
    uw.flush().await?;
    let (mut cr, mut cw) = client.into_split();
    // The request's body (or a socket's frames) as it comes.
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut cr, &mut uw).await;
        let _ = uw.shutdown().await;
    });
    let done = answer_back(&mut ur, &mut cw, site, upgrade, req, onward).await;
    up.abort();
    done?;
    cw.shutdown().await
}

async fn answer_back<R, W>(ur: &mut R, cw: &mut W, site: &Site, upgrade: bool, req: &Head, onward: Option<&Onward>) -> std::io::Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut buf = Vec::new();
    loop {
        let Some((raw, after)) = read_head(ur, buf, ANSWER_TIMEOUT).await else {
            let html = render_error_page(502, "Bad Gateway", &site.origin(), req.zh());
            let head = format!(
                "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                html.len()
            );
            cw.write_all(head.as_bytes()).await?;
            return cw.write_all(html.as_bytes()).await;
        };
        let status = std::str::from_utf8(&raw)
            .ok()
            .and_then(|t| t.split(' ').nth(1))
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        let moved = moved_on(&raw, site, onward).await;
        cw.write_all(response_head(&raw, site, upgrade && status == 101, req.https(), moved.as_deref()).as_bytes()).await?;
        // An interim answer (100, 103) is followed by the real one.
        if (100..200).contains(&status) && status != 101 {
            buf = after;
            continue;
        }
        cw.write_all(&after).await?;
        break;
    }
    let _ = tokio::io::copy(ur, cw).await;
    Ok(())
}

/// The request as the site gets it: to its own address, one per connection (or upgraded), with no
/// Fugue cookie, and this side's `Origin`/`Referer` named as the site's own.
fn request_head(req: &Head, site: &Site) -> String {
    let target = origin_form(&req.target);
    let mine = req.get("host").unwrap_or("").to_string();
    let own = site.origin();
    let mut out = format!("{} {target} HTTP/1.1\r\nHost: {}\r\n", req.method, site.authority());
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
    if site.via.is_some() {
        out.push_str(&format!("{VIA_HEADER}: 1\r\n"));
    }
    if req.upgrade() {
        out.push_str(&format!("Connection: Upgrade\r\nUpgrade: {}\r\n", req.get("upgrade").unwrap_or("websocket")));
    } else {
        out.push_str("Connection: close\r\n");
    }
    out.push_str("\r\n");
    out
}

/// `value` (an Origin or Referer) on this side's origin `mine`, moved to `own`.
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

/// Where the answer sends the browser, when that is another site of the same machine.
async fn moved_on(raw: &[u8], site: &Site, onward: Option<&Onward>) -> Option<String> {
    let onward = onward?;
    let text = String::from_utf8_lossy(raw);
    let headers = parse_headers(text.split("\r\n").skip(1));
    let location = &headers.iter().find(|(name, _)| name.eq_ignore_ascii_case("location"))?.1;
    let (other, path) = Site::of(location, site.via.as_deref()).ok()?;
    if other == *site {
        return None;
    }
    onward(other, path).await
}

/// The answer's head as the browser gets it (see the module comment). `https`: this side is;
/// `moved`: its `Location`, in place of the site's.
fn response_head(raw: &[u8], site: &Site, upgraded: bool, https: bool, moved: Option<&str>) -> String {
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
            "location" if moved.is_some() => moved.unwrap_or_default().to_string(),
            "location" | "content-location" => relative_location(&value, site),
            "set-cookie" => match cleaned_set_cookie(&value, https) {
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

/// A `Location` naming the site itself (`http://localhost:<port>/x`) as a path (`/x`).
fn relative_location(value: &str, site: &Site) -> String {
    match reqwest::Url::parse(value.trim()) {
        Ok(url) if site.has(&url) => path_of(&url),
        _ => value.to_string(),
    }
}

/// A site's cookie, without its `Domain` (the browser's host is this side's) and, where this side
/// is plain HTTP, its `Secure` (WebKit drops such a cookie, and `SameSite=None` needs it); none
/// named like Fugue's own.
fn cleaned_set_cookie(value: &str, https: bool) -> Option<String> {
    let mut parts = value.split(';');
    let pair = parts.next()?.trim();
    if is_fugue_cookie(pair.split('=').next().unwrap_or("")) {
        return None;
    }
    let mut out = vec![pair.to_string()];
    out.extend(
        parts
            .map(str::trim)
            .filter(|a| {
                let a = a.to_ascii_lowercase().replace(' ', "");
                !a.is_empty() && !a.starts_with("domain=") && (https || a != "secure" && a != "samesite=none")
            })
            .map(str::to_string),
    );
    Some(out.join("; "))
}

#[cfg(test)]
#[path = "web_terminal_site_tests.rs"]
mod tests;
