//! Links of a remote host's terminals and conversations, opened by an app on this machine.
//!
//! `net.open_url {host_id, url}` (this machine's own clients only) → `{url, proxied}`: a web
//! address on the host's loopback or local network becomes one on this machine's loopback, where
//! this server answers with what the host gets from the address (`site_loopback` in fugue-web,
//! `tunnel`). Any other address comes back as it is, for the browser to open directly. The rule is
//! `site::Site::of`'s, the same one the Web Shell's preview follows.
//!
//! An address stays open until nothing used it for [`IDLE_AFTER`]: a page left in a browser goes on
//! working, and a local program that wants the port later gets it.

use crate::state::ServerState;
use crate::tunnel::Tunnels;
use fugue_web::web_terminal::site::{DialVia, Onward, Site};
use fugue_web::web_terminal::site_loopback::Served;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Arc, Weak};
use std::time::Duration;

pub const FEATURE: &str = "net.open_url.v1";
pub const METHOD: &str = "net.open_url";

const IDLE_AFTER: Duration = Duration::from_secs(2 * 3600);
const REAP_EVERY: Duration = Duration::from_secs(60);
const MAX_SITES: usize = 64;

pub struct ViaHost {
    tunnels: Arc<Tunnels>,
    sites: tokio::sync::Mutex<HashMap<Site, Served>>,
}

impl ViaHost {
    pub fn new(state: Weak<ServerState>) -> Arc<Self> {
        Arc::new(Self { tunnels: Tunnels::new(state), sites: Default::default() })
    }

    /// Reaches a saved remote host's sites, for the Web Shell's preview too.
    pub fn dialer(&self) -> DialVia {
        let tunnels = Arc::clone(&self.tunnels);
        Arc::new(move |id, host, port| {
            let tunnels = Arc::clone(&tunnels);
            Box::pin(async move { tunnels.dial(&id, &host, port).await })
        })
    }

    pub fn close_all(&self) {
        self.tunnels.close_all();
        if let Ok(mut sites) = self.sites.try_lock() {
            sites.clear();
        }
    }

    /// The local address that answers with `site`, opened if it is not yet.
    async fn open(self: &Arc<Self>, site: Site) -> std::io::Result<u16> {
        let mut sites = self.sites.lock().await;
        if let Some(served) = sites.get(&site) {
            served.touch();
            return Ok(served.port());
        }
        if sites.is_empty() {
            tokio::spawn(Self::reap(Arc::downgrade(self)));
        }
        if sites.len() >= MAX_SITES {
            let oldest = sites.iter().max_by_key(|(_, served)| served.idle()).map(|(site, _)| site.clone());
            oldest.and_then(|site| sites.remove(&site));
        }
        let served = Served::open(site.clone(), self.dialer(), self.onward()).await?;
        let port = served.port();
        sites.insert(site, served);
        Ok(port)
    }

    async fn reap(this: Weak<Self>) {
        loop {
            tokio::time::sleep(REAP_EVERY).await;
            let Some(this) = this.upgrade() else { return };
            let mut sites = this.sites.lock().await;
            sites.retain(|_, served| served.idle() < IDLE_AFTER);
            if sites.is_empty() {
                return;
            }
        }
    }

    /// Where a site sends the browser on to another one of its machine's (`http` to `https`, a
    /// login on another port): that one is opened here too.
    fn onward(self: &Arc<Self>) -> Onward {
        let this = Arc::downgrade(self);
        Arc::new(move |site, path| {
            let this = this.clone();
            Box::pin(async move { Some(local_url(this.upgrade()?.open(site).await.ok()?, "localhost", &path)) })
        })
    }
}

fn local_url(port: u16, host: &str, path: &str) -> String {
    format!("http://{host}:{port}{path}")
}

pub async fn open_url(state: Arc<ServerState>, params: &Value) -> anyhow::Result<Value> {
    let field = |key: &str| params.get(key).and_then(Value::as_str).map(str::trim).filter(|v| !v.is_empty());
    let id = field("host_id").ok_or_else(|| anyhow::anyhow!("bad_request: host_id required"))?;
    let url = field("url").ok_or_else(|| anyhow::anyhow!("bad_request: url required"))?;
    let host = state
        .remote_hosts()
        .list()
        .into_iter()
        .map(|(host, _)| host)
        .find(|host| host.id.eq_ignore_ascii_case(id))
        .ok_or_else(|| anyhow::anyhow!("not_found: no saved remote host with this id"))?;
    let Ok((site, path)) = Site::of(url, Some(&host.id)) else {
        return Ok(json!({ "url": url, "proxied": false }));
    };
    // The name the page was opened by, as far as it can be kept: a page's own scripts and its
    // CORS rules name it.
    let name = if site.is_loopback() && !url.contains("://127.0.0.1") { "localhost" } else { "127.0.0.1" };
    let port = state.via_host().open(site).await?;
    Ok(json!({ "url": local_url(port, name, &path), "proxied": true }))
}
