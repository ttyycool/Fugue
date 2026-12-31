//! A remote host's site on this machine's loopback, for the browsers and apps of this machine
//! (`via_host` in fugue-server opens one per site).
//!
//! Its port is the site's own when nothing here uses it: what a page's scripts, login redirects
//! and CORS rules say of `localhost:<port>` then holds. Otherwise, and for an address of the
//! host's network, a free one.
//!
//! Only this machine's own pages and its user's clicks are answered. A page of the internet open
//! in the same browser reaches the loopback too: its requests, and a name of its own that it
//! points at 127.0.0.1, are refused.

use super::render_error_page;
use super::site::{self, is_loopback_name, parse_request, read_head, respond, DialError, DialVia, Head, Onward, Site, HEAD_TIMEOUT, VIA_HEADER};
use parking_lot::Mutex;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::JoinHandle;

const PROBE_TIMEOUT: Duration = Duration::from_millis(300);

/// When a site was last used; every open connection holds a clone.
struct Used(Mutex<Instant>);

pub struct Served {
    port: u16,
    used: Arc<Used>,
    tasks: Vec<JoinHandle<()>>,
}

impl Drop for Served {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}

/// What every connection to a site needs.
struct Serving {
    site: Site,
    port: u16,
    via: DialVia,
    onward: Onward,
}

impl Served {
    pub async fn open(site: Site, via: DialVia, onward: Onward) -> std::io::Result<Self> {
        let (listeners, port) = bind(&site).await?;
        let used = Arc::new(Used(Mutex::new(Instant::now())));
        let serving = Arc::new(Serving { site, port, via, onward });
        let tasks = listeners
            .into_iter()
            .map(|listener| tokio::spawn(accept(listener, Arc::clone(&serving), Arc::downgrade(&used))))
            .collect();
        Ok(Self { port, used, tasks })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn touch(&self) {
        *self.used.0.lock() = Instant::now();
    }

    /// How long nothing used it; zero while a connection is open (a page's WebSocket).
    pub fn idle(&self) -> Duration {
        if Arc::strong_count(&self.used) > 1 {
            return Duration::ZERO;
        }
        self.used.0.lock().elapsed()
    }
}

async fn accept(listener: TcpListener, serving: Arc<Serving>, used: std::sync::Weak<Used>) {
    loop {
        let Ok((client, _)) = listener.accept().await else {
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        let _ = client.set_nodelay(true);
        let (serving, used) = (Arc::clone(&serving), used.upgrade());
        tokio::spawn(async move {
            let _ = handle(client, &serving).await;
            if let Some(used) = used {
                *used.0.lock() = Instant::now();
            }
        });
    }
}

// MARK: - The port

async fn bind(site: &Site) -> std::io::Result<(Vec<TcpListener>, u16)> {
    if site.is_loopback() && free(site.port).await {
        if let Ok(bound) = listen(site.port) {
            return Ok(bound);
        }
    }
    let mut last = std::io::ErrorKind::AddrInUse.into();
    for _ in 0..8 {
        match listen(0) {
            Ok(bound) => return Ok(bound),
            Err(error) => last = error,
        }
    }
    Err(last)
}

/// Whether nothing here answers on `port`. Asked by connecting: beside a program that listens on
/// every address, one of them can still be bound, and would take its visitors.
async fn free(port: u16) -> bool {
    let refused = |ip: IpAddr| async move {
        match tokio::time::timeout(PROBE_TIMEOUT, TcpStream::connect((ip, port))).await {
            Ok(answer) => answer.is_err(),
            // Windows tries a refused port of its own again and says so only after some 2 s; one
            // that somebody listens on is connected at once there too.
            Err(_) => cfg!(windows),
        }
    };
    let (v4, v6) = tokio::join!(refused(Ipv4Addr::LOCALHOST.into()), refused(Ipv6Addr::LOCALHOST.into()));
    v4 && v6
}

/// Both loopback addresses on one port (0: any), as browsers try either for `localhost`.
fn listen(port: u16) -> std::io::Result<(Vec<TcpListener>, u16)> {
    let v4 = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, port))?;
    let port = v4.local_addr()?.port();
    let mut bound = vec![v4];
    match std::net::TcpListener::bind((Ipv6Addr::LOCALHOST, port)) {
        Ok(v6) => bound.push(v6),
        Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => return Err(error),
        // This machine has no IPv6.
        Err(_) => {}
    }
    let listeners = bound
        .into_iter()
        .map(|listener| {
            listener.set_nonblocking(true)?;
            TcpListener::from_std(listener)
        })
        .collect::<std::io::Result<Vec<_>>>()?;
    Ok((listeners, port))
}

// MARK: - Answering

async fn handle(mut client: TcpStream, serving: &Serving) -> std::io::Result<()> {
    let Some((raw, rest)) = read_head(&mut client, Vec::new(), HEAD_TIMEOUT).await else {
        return Ok(());
    };
    let Some(req) = parse_request(&raw) else {
        return respond(&mut client, 400, "text/plain; charset=utf-8", b"Bad Request\n", &[]).await;
    };
    if !welcome(&req, serving.port, serving.site.port) {
        let (title, detail) = if req.zh() {
            ("不允许", "这个地址只响应本机上打开的页面。")
        } else {
            ("Not Allowed", "This address answers only pages opened on this computer.")
        };
        let html = render_error_page(403, title, detail, req.zh());
        return respond(&mut client, 403, "text/html; charset=utf-8", html.as_bytes(), &[]).await;
    }
    let reached = match req.get(VIA_HEADER) {
        Some(_) => Err(DialError::Unreachable),
        None => site::reach(&serving.site, Some(&serving.via), &|_| false).await,
    };
    site::answer(client, &req, rest, &serving.site, reached, Some(&serving.onward)).await
}

/// Whether a request is this machine's own: to one of the loopback's names, and not from a page
/// that is not itself on the loopback, unless its user followed a link there.
fn welcome(req: &Head, port: u16, site_port: u16) -> bool {
    let on_loopback = |url: &str| reqwest::Url::parse(url).ok().and_then(|u| u.host_str().map(is_loopback_name)).unwrap_or(false);
    let asked = reqwest::Url::parse(&format!("http://{}/", req.get("host").unwrap_or("")));
    if !asked.is_ok_and(|u| u.host_str().is_some_and(is_loopback_name) && u.port_or_known_default() == Some(port)) {
        return false;
    }
    // A service worker outlives its page: on a port picked at random it would answer for the
    // next site there.
    if port != site_port && req.get("service-worker").is_some_and(|v| v.eq_ignore_ascii_case("script")) {
        return false;
    }
    let is = |name: &str, value: &str| req.get(name).is_some_and(|v| v.eq_ignore_ascii_case(value));
    let origin = req.get("origin");
    if !is("sec-fetch-site", "cross-site") && origin.is_none_or(on_loopback) {
        return true;
    }
    let followed = req.method == "GET" && is("sec-fetch-mode", "navigate") && is("sec-fetch-dest", "document");
    followed || origin.or(req.get("referer")).is_some_and(on_loopback)
}

#[cfg(test)]
#[path = "web_terminal_site_loopback_tests.rs"]
mod tests;
