//! Remote Hosts settings are local to Fugue Server. Credentials are kept in
//! memory only while this page is open and are never serialized into preferences.
use crate::remote::{FugueClient, ParsedRemoteAddress};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{net::IpAddr, time::Duration};
use url::Url;

#[derive(Default, Deserialize, Clone, PartialEq)]
#[serde(default)]
pub struct Relay {
    pub relay_enabled: bool,
    pub relay_url: String,
    pub relay_auth_token: String,
    pub node_name: String,
}
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Runtime {
    #[serde(deserialize_with = "nullable_flag")]
    pub relay_enabled: bool,
    #[serde(deserialize_with = "nullable_text")]
    pub relay_url: String,
    #[serde(deserialize_with = "nullable_text")]
    pub relay_auth_token: String,
    #[serde(deserialize_with = "nullable_text")]
    pub tunnel_id: String,
    #[serde(deserialize_with = "nullable_text")]
    pub node_name: String,
    #[serde(deserialize_with = "nullable_text")]
    pub auth_token: String,
}

fn nullable_flag<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    Ok(Option::<bool>::deserialize(d)?.unwrap_or_default())
}
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Status {
    #[serde(deserialize_with = "nullable_text")]
    pub state: String,
    pub error: Option<String>,
    pub public_url: Option<String>,
    pub tunnel_id: Option<String>,
}
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Pairing {
    #[serde(deserialize_with = "nullable_flag")]
    pub lan_locked: bool,
    pub url: Option<String>,
    #[serde(deserialize_with = "nullable_text")]
    pub via: String,
    pub reason: Option<String>,
}
fn nullable_text<'de, D: serde::Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    Ok(Option::<String>::deserialize(d)?.unwrap_or_default())
}

#[derive(Deserialize)]
struct HttpStatus {
    error: Option<String>,
}

#[derive(Deserialize, Default)]
pub struct Mesh {
    pub enabled: bool,
    pub name: String,
    pub nodes: Vec<MeshNode>,
    #[serde(default)]
    pub candidates: Vec<MeshCandidate>,
}
#[derive(Deserialize)]
pub struct MeshCandidate {
    pub via: String,
    pub name: String,
    pub address: String,
    pub kind: String,
}
#[derive(Deserialize)]
pub struct MeshNode {
    pub direct_address: Option<String>,
    pub id: String,
    pub name: String,
    pub address: String,
    pub hops: usize,
    pub path: Vec<String>,
}

#[derive(Deserialize)]
struct HostReply {
    config: Runtime,
    effective: Option<Runtime>,
    overridden: Option<Vec<String>>,
    relay: Option<Status>,
    mobile_pairing: Option<Pairing>,
    http: Option<HttpStatus>,
}

#[derive(Deserialize)]
#[serde(from = "HostReply")]
pub struct HostSettings {
    pub mesh: Option<Mesh>,
    pub mesh_failed: bool,
    pub config: Relay,
    pub effective: Runtime,
    pub overridden: Vec<String>,
    pub relay: Status,
    pub mobile_pairing: Pairing,
    pub listener_failed: bool,
    #[serde(skip)]
    pub machines: Vec<Machine>,
    #[serde(skip)]
    pub discovery_error: Option<&'static str>,
}

impl From<HostReply> for HostSettings {
    fn from(reply: HostReply) -> Self {
        // ServerConfigReplyDTO.inForce falls back to the saved configuration
        // only when the daemon does not supply a separate runtime view.
        let saved = reply.config;
        Self {
            mesh: None,
            mesh_failed: false,
            config: Relay {
                relay_enabled: saved.relay_enabled,
                relay_url: saved.relay_url.clone(),
                relay_auth_token: saved.relay_auth_token.clone(),
                node_name: saved.node_name.clone(),
            },
            effective: reply.effective.unwrap_or(saved),
            overridden: reply.overridden.unwrap_or_default(),
            relay: reply.relay.unwrap_or_default(),
            mobile_pairing: reply.mobile_pairing.unwrap_or_default(),
            listener_failed: reply.http.and_then(|http| http.error).is_some_and(|e| !e.is_empty()),
            machines: Vec::new(),
            discovery_error: None,
        }
    }
}
pub struct Address {
    pub raw: String,
    pub base: String,
    pub clear: bool,
    pub port: u16,
}
const INVALID: &str = "Use host:port or http(s)://host[:port].";
const PORT: &str = "Ports are 1 to 65535.";
impl Address {
    pub fn parse(input: &str) -> Result<Self, &'static str> {
        let raw = input.trim().trim_end_matches('/');
        if raw.is_empty() {
            return Err("Enter the relay's address, such as relay.example.com:8765 or https://relay.example.com.");
        }
        if raw.contains(char::is_whitespace) || raw.contains(['?', '#', '\\']) {
            return Err(INVALID);
        }
        let (base, port) = if let Some((scheme, rest)) = raw.split_once("://") {
            let scheme = match scheme.to_ascii_lowercase().as_str() {
                "http" | "ws" => "http",
                "https" | "wss" => "https",
                _ => return Err(INVALID),
            };
            let authority = rest.split('/').next().unwrap_or_default();
            if authority.is_empty() || authority.contains('@') {
                return Err(INVALID);
            }
            let port = if !authority.ends_with(']') && authority.contains(':') {
                authority
                    .rsplit_once(':')
                    .unwrap()
                    .1
                    .parse::<u16>()
                    .map_err(|_| PORT)?
            } else {
                8765
            };
            (format!("{scheme}://{rest}"), port)
        } else {
            if raw.contains(['/', '@']) {
                return Err(INVALID);
            }
            let (host, port) = if let Some((h, p)) = raw.rsplit_once(':') {
                if h.is_empty() || h.contains(':') {
                    return Err(INVALID);
                }
                (h, p.parse::<u16>().map_err(|_| PORT)?)
            } else {
                (raw, 8765)
            };
            (format!("http://{host}:{port}"), port)
        };
        if port == 0 {
            return Err(PORT);
        }
        let url = Url::parse(&base).map_err(|_| INVALID)?;
        if !url.has_host() || url.password().is_some() || !url.username().is_empty() {
            return Err(INVALID);
        }
        Ok(Self {
            raw: raw.into(),
            base,
            clear: url.scheme() == "http",
            port,
        })
    }
}
// Older servers report only the CLI flag, without its two dependent fields.
pub(crate) fn locked_by_startup(overrides: &[String], key: &str) -> bool {
    overrides
        .iter()
        .any(|v| v == key || (v == "http_bind" && matches!(key, "http_port" | "allow_lan")))
}

impl HostSettings {
    pub fn locked(&self, key: &str) -> bool {
        locked_by_startup(&self.overridden, key)
            || (key == "allow_lan" && self.mobile_pairing.lan_locked)
    }
    pub fn patch(&self, d: &Relay) -> Result<Value, &'static str> {
        let mut patch = json!({});
        if !self.locked("relay_url") {
            let url = if !d.relay_enabled && d.relay_url.trim().is_empty() {
                String::new()
            } else {
                Address::parse(&d.relay_url)?.raw
            };
            patch["relay_url"] = json!(url);
            patch["relay_enabled"] = json!(d.relay_enabled);
        }
        if !self.locked("relay_auth_token") {
            let token = d.relay_auth_token.trim();
            if !token.bytes().all(|v| v.is_ascii_graphic()) {
                return Err(
                    "The relay access token cannot contain spaces or non-ASCII characters.",
                );
            }
            patch["relay_auth_token"] = json!(token);
        }
        if !self.locked("node_name") && d.node_name != self.config.node_name {
            patch["node_name"] = json!(d.node_name.trim())
        }
        Ok(patch)
    }
    pub fn base(&self) -> Option<String> {
        if !self.effective.relay_enabled {
            return None;
        }
        Some(Address::parse(&self.effective.relay_url).ok()?.base)
    }
    pub fn status(&self) -> (&'static str, u32) {
        if !self.effective.relay_enabled || self.effective.relay_url.trim().is_empty() {
            return ("Not connected to a relay", 0);
        }
        let state = self.relay.state.as_str();
        if state == "connected" {
            return ("Connected", 0x34c759);
        }
        if self.relay.error.as_ref().is_some_and(|e| !e.is_empty()) || state.starts_with("failed") {
            return ("Relay connection failed", 0xe74840);
        }
        if state.starts_with("reconnecting") {
            return ("Reconnecting to the relay…", 0xff9500);
        }
        if state.starts_with("connecting") {
            return ("Connecting to the relay…", 0xff9500);
        }
        (
            "Waiting for Fugue Server to connect to the relay…",
            0xff9500,
        )
    }
    pub async fn load(client: &FugueClient, method: &str, params: Value) -> anyhow::Result<Self> {
        let reply = client.call_rpc_async(method, params).await?;
        let mut report: Self = serde_json::from_value(reply)?;
        // This is a local snapshot. Never probe a peer or send it the saved token.
        match client.settings_features().await {
            Ok(features) if features.iter().any(|s| s == "mesh.v1") => {
                report.mesh = client.call_rpc_async("mesh.list", json!({})).await.ok()
                    .and_then(|value| serde_json::from_value(value).ok());
                report.mesh_failed = report.mesh.is_none();
            }
            Err(_) => report.mesh_failed = true,
            _ => {}
        }
        Ok(report)
    }
    pub fn set_nodes(&mut self, base: &str, mut nodes: Vec<Machine>) {
        let own = self
            .relay
            .tunnel_id
            .as_deref()
            .unwrap_or(&self.effective.tunnel_id);
        nodes.retain_mut(|m| {
            if m.tunnel_id == own || m.tunnel_id.is_empty() {
                return false;
            }
            if m.capabilities
                .as_ref()
                .filter(|c| !c.is_empty())
                .map_or_else(
                    || m.os.eq_ignore_ascii_case("unknown"),
                    |c| !c.iter().any(|v| v == "server"),
                )
            {
                return false;
            }
            let link = format!(
                "{}/{}",
                base.trim_end_matches('/'),
                m.relay_path.trim_start_matches('/')
            );
            let Ok(addr) = ParsedRemoteAddress::parse(&link) else {
                return false;
            };
            if !addr
                .normalized_address
                .ends_with(&format!("/t/{}", m.tunnel_id))
                || addr.extracted_token.is_some()
            {
                return false;
            }
            // Match direct routes as saved. Never import secrets, SSH commands or
            // extra relay paths advertised by the directory as direct addresses.
            let mut routes = Vec::new();
            for link in &m.direct_urls {
                let Ok(url) = Url::parse(link) else { continue };
                if !matches!(url.scheme(), "http" | "https" | "ws" | "wss")
                    || !url.username().is_empty()
                    || url.password().is_some()
                    || url.query().is_some()
                    || url.fragment().is_some()
                    || !matches!(url.path(), "" | "/")
                {
                    continue;
                }
                if let Ok(direct) = ParsedRemoteAddress::parse(link) {
                    if !routes.contains(&direct.normalized_address) {
                        routes.push(direct.normalized_address);
                    }
                }
            }
            m.direct_urls = routes;
            m.address = addr.normalized_address;
            true
        });
        self.machines = nodes;
    }
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Machine {
    #[serde(alias = "auth_required")]
    pub auth_required: Option<bool>,
    #[serde(alias = "connected_at")]
    pub connected_at: Option<i64>,
    #[serde(alias = "tunnel_id")]
    pub tunnel_id: String,
    pub name: String,
    pub os: String,
    #[serde(alias = "server_version")]
    pub server_version: Option<String>,
    #[serde(alias = "relay_path")]
    pub relay_path: String,
    #[serde(default, alias = "direct_urls")]
    pub direct_urls: Vec<String>,
    pub capabilities: Option<Vec<String>>,
    #[serde(skip)]
    pub address: String,
}
impl Machine {
    pub fn known(&self, a: &str) -> bool {
        let normalized = ParsedRemoteAddress::parse(a).ok();
        let a = normalized
            .as_ref()
            .map_or(a.trim_end_matches('/'), |a| a.normalized_address.as_str());
        a.eq_ignore_ascii_case(&self.address)
            || a.to_lowercase()
                .ends_with(&format!("/t/{}", self.tunnel_id.to_lowercase()))
            || self
                .direct_urls
                .iter()
                .any(|v| v.trim_end_matches('/').eq_ignore_ascii_case(a))
    }
}
pub fn masked_link(link: &str) -> String {
    format!(
        "{}?token=••••••••",
        link.split(['?', '#']).next().unwrap_or("")
    )
}
fn direct(host: &str) -> bool {
    if host == "localhost" || host.ends_with(".local") {
        return true;
    }
    match host.trim_matches(['[', ']']).parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            ip.is_loopback()
                || ip.is_private()
                || ip.is_link_local()
                || (ip.octets()[0] == 100 && (64..128).contains(&ip.octets()[1]))
        }
        Ok(IpAddr::V6(ip)) => {
            ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local()
        }
        Err(_) => false,
    }
}
pub(crate) async fn discover(base: &str, token: &str) -> Result<Vec<Machine>, &'static str> {
    const FAILED: &str = "Could not load machines on the relay.";
    let addr = Url::parse(&format!("{base}/_fugue/nodes")).map_err(|_| FAILED)?;
    let mut builder = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .redirect(reqwest::redirect::Policy::none());
    if addr.host_str().is_some_and(direct) {
        builder = builder.no_proxy()
    }
    let mut req = builder.build().map_err(|_| FAILED)?.get(addr);
    if !token.is_empty() {
        req = req.bearer_auth(token)
    }
    let mut reply = req.send().await.map_err(|_| FAILED)?;
    if matches!(reply.status().as_u16(), 401 | 403) {
        return Err("The relay refused the access token, so it does not list its machines. Check Relay access token above.");
    }
    if !reply.status().is_success() {
        return Err(FAILED);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = reply.chunk().await.map_err(|_| FAILED)? {
        if bytes.len() + chunk.len() > 2 * 1024 * 1024 {
            return Err(FAILED);
        }
        bytes.extend_from_slice(&chunk)
    }
    #[derive(Deserialize)]
    struct Reply {
        nodes: Vec<Machine>,
    }
    serde_json::from_slice::<Reply>(&bytes)
        .map(|v| v.nodes)
        .map_err(|_| FAILED)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn nullable_relay_fields_keep_the_rest_of_the_host_page_available() {
        let reply: HostSettings = serde_json::from_value(json!({
            "config":{"relay_enabled":null,"relay_url":null,"relay_auth_token":null,
                      "node_name":null,"auth_token":null,"tunnel_id":null},
            "overridden":["node_name"]
        })).unwrap();
        assert!(reply.locked("node_name"));
        assert!(reply.base().is_none() && !reply.config.relay_enabled);
        assert!(reply.config.relay_url.is_empty() && reply.effective.auth_token.is_empty());
    }

    #[test]
    fn saved_relay_is_the_runtime_only_when_effective_is_absent() {
        let mut reply = json!({
            "config": {"relay_enabled":true, "relay_url":"https://relay.example",
                       "tunnel_id":"saved", "node_name":"Saved name"},
            "relay": {"state":null}, "mobile_pairing":{"via":null}, "overridden":null
        });
        let legacy: HostSettings = serde_json::from_value(reply.clone()).unwrap();
        assert!(legacy.base().is_some());
        assert_eq!(legacy.effective.tunnel_id, "saved");
        assert_eq!(legacy.effective.node_name, legacy.config.node_name);
        reply["effective"] = json!({"relay_enabled":false, "node_name":"Runtime name"});
        reply["overridden"] = json!(["node_name"]);
        reply["relay"] = Value::Null;
        reply["mobile_pairing"] = Value::Null;
        let current: HostSettings = serde_json::from_value(reply).unwrap();
        assert!(current.base().is_none());
        assert!(current.config.relay_enabled && current.locked("node_name"));
        assert_eq!(current.config.node_name, "Saved name");
        assert_eq!(current.effective.node_name, "Runtime name");
        assert!(current.effective.tunnel_id.is_empty());
        assert!(serde_json::from_value::<HostSettings>(json!({})).is_err());
    }

    #[test]
    fn normalize_direct_routes_and_ignore_secrets() {
        let mut settings: HostSettings =
            serde_json::from_value(json!({"config":{}, "effective":{}})).unwrap();
        let nodes=serde_json::from_value(json!([{"tunnelId":"studio_12","name":"Studio","relayPath":"/t/studio_12","os":"windows","connectedAt":1234,
            "directUrls":["https://PC:443/","wss://pc","http://lab:17777","https://secret/?token=private","ssh://me@host","http://x:p@host","https://example/t/studio_34"]}])).unwrap();
        settings.set_nodes("https://relay.example", nodes);
        let node = &settings.machines[0];
        assert_eq!(node.connected_at, Some(1234));
        assert_eq!(node.direct_urls, ["https://pc", "http://lab:17777"]);
        assert!(node.known("https://PC/") && node.known("ws://lab:17777/"));
        assert!(!node.known("https://secret"));
    }
    #[test]
    fn relay_address_and_overrides() {
        let addr = Address::parse(" WSS://host.example:9443/reverse/ ").unwrap();
        assert_eq!(addr.base, "https://host.example:9443/reverse");
        assert_eq!(addr.port, 9443);
        assert!(!addr.clear);
        assert_eq!(
            Address::parse("relay.local").unwrap().base,
            "http://relay.local:8765"
        );
        for bad in [
            "",
            "host:0",
            "host:-1",
            "host:65536",
            "https://bad.example:99999",
            "https://host?q=x",
            "ssh://host",
            "https://user:secret@x",
            "ws://a b",
        ] {
            assert!(Address::parse(bad).is_err(), "{bad}");
        }
        let mut host: HostSettings =
            serde_json::from_value(json!({"config":{},"effective":{}})).unwrap();
        host.overridden = vec!["http_bind".into()];
        assert!(host.locked("allow_lan") && host.locked("http_port"));
        assert!(!host.locked("relay_url") && !host.locked("node_name"));
        host.overridden.clear();
        let mut draft = host.config.clone();
        draft.relay_enabled = true;
        assert!(host.patch(&draft).is_err());
        draft.relay_url = " wss://edge.example/ ".into();
        draft.relay_auth_token = "has space".into();
        assert!(host.patch(&draft).is_err());
        draft.relay_auth_token = " rotated ".into();
        assert_eq!(
            host.patch(&draft).unwrap(),
            json!({"relay_enabled":true,"relay_url":"wss://edge.example","relay_auth_token":"rotated"})
        );
        host.overridden = vec!["relay_url".into(), "relay_auth_token".into()];
        draft.node_name = " Work PC ".into();
        assert_eq!(host.patch(&draft).unwrap(), json!({"node_name":"Work PC"}));
        assert_eq!(
            masked_link("http://host/mobile?token=dummy&k=123"),
            "http://host/mobile?token=••••••••"
        );
        assert!(
            direct("100.101.102.104")
                && direct("test.local")
                && direct("[::1]")
                && !direct("100.129.0.1")
        );
    }
    #[test]
    fn discovery_filters_self_and_nonservers() {
        use std::io::{Read, Write};
        for denied in [false, true] {
            let socket = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let base = format!("http://{}/prefix", socket.local_addr().unwrap());
            let server = std::thread::spawn(move || {
                let (mut stream, _) = socket.accept().unwrap();
                stream
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut buf = Vec::new();
                while !buf.ends_with(b"\r\n\r\n") {
                    let mut b = [0; 1];
                    stream.read_exact(&mut b).unwrap();
                    buf.extend_from_slice(&b);
                }
                let header = String::from_utf8(buf).unwrap().to_lowercase();
                assert!(header.starts_with("get /prefix/_fugue/nodes "));
                assert!(header.contains("authorization: bearer demo"));
                let body=json!({"nodes":[
              {"name":"this","os":"windows","tunnelId":"self-1234","relayPath":"/t/self-1234"},
              {"name":"file","os":"linux","capabilities":["preview"],"tunnelId":"file-1234","relayPath":"/t/file-1234"},
              {"name":"other","os":"darwin","capabilities":["server"],"tunnelId":"other-1234","relayPath":"/t/other-1234","directUrls":["http://server:17777/"]}
            ]}).to_string();
                write!(
                    stream,
                    "HTTP/1.1 {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    if denied { "401 Unauthorized" } else { "200 OK" },
                    body.len(),
                    body
                )
                .unwrap();
            });
            let result = crate::remote::runtime().block_on(discover(&base, "demo"));
            server.join().unwrap();
            if denied {
                assert!(result.err().unwrap().contains("refused"));
                continue;
            }
            let mut config: HostSettings =
                serde_json::from_value(json!({"config":{},"effective":{"tunnel_id":"self-1234"}}))
                    .unwrap();
            config.set_nodes(&base, result.unwrap());
            assert_eq!(config.machines.len(), 1);
            let m = &config.machines[0];
            assert!(m.known("http://server:17777") && m.known("https://another/t/other-1234"));
            assert_eq!(m.address, format!("{base}/t/other-1234"));
        }
    }
    #[test]
    #[ignore = "requires a running local Fugue server"]
    fn live_local_host_config() -> anyhow::Result<()> {
        let (client, _events) = FugueClient::connect_local()?;
        if client.fetch_info()?.remote_registry {
            let _hosts = crate::remote::runtime()
                .block_on(crate::remote::RegistrySnapshot::fetch(&client))?;
            println!("Read local remote_hosts.v1 registry");
        }
        let reply = crate::remote::runtime()
            .block_on(client.call_rpc_async("server.get_config", json!({})))?;
        let settings: HostSettings = serde_json::from_value(reply)?;
        if let Some(url) = settings.mobile_pairing.url {
            let parsed = ParsedRemoteAddress::parse(&url)?;
            assert!(parsed.ws_url.is_some());
            if !settings.effective.auth_token.is_empty() {
                anyhow::ensure!(
                    parsed.extracted_token.as_ref() == Some(&settings.effective.auth_token),
                    "Pairing token does not match"
                )
            }
        }
        println!("Local pairing via {}", settings.mobile_pairing.via);
        Ok(())
    }
}
