//! Host records and client-side address validation. A pasted connection
//! link may contain a token, so frontend errors contain only localization keys.
use anyhow::Result;
use serde::{Deserialize, Serialize};
use url::Url;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RemoteHostKind {
    Ssh,
    Http,
    Https,
}

impl RemoteHostKind {
    pub fn badge(self) -> &'static str {
        match self {
            RemoteHostKind::Ssh => "SSH",
            RemoteHostKind::Http => "HTTP",
            RemoteHostKind::Https => "HTTPS",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteHostRecord {
    pub id: Uuid,
    pub label: String,
    pub address: String,
    pub kind: RemoteHostKind,
    #[serde(default)]
    pub token: Option<String>,
}

impl RemoteHostRecord {
    pub fn same_connection(&self, other: &Self) -> bool {
        self.id == other.id
            && self.address == other.address
            && self.kind == other.kind
            && self.token == other.token
    }

    pub fn display_name(&self) -> String {
        let trimmed = self.label.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
        if let Ok(parsed) = ParsedRemoteAddress::parse(&self.address) {
            return parsed.display_host;
        }
        self.address.clone()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedRemoteAddress {
    pub kind: RemoteHostKind,
    pub normalized_address: String,
    pub display_host: String,
    pub ssh_target: Option<String>,
    pub ssh_port: Option<u16>,
    pub ws_url: Option<String>,
    pub extracted_token: Option<String>,
}

impl ParsedRemoteAddress {
    /// Mirrors macOS `ParsedRemoteHostAddress.parse`:
    /// - `ssh://user@host[:port]` or shorthand `user@host`
    /// - bare host:port (HTTP)
    /// - `http(s)://host[:port]` / `ws(s)://host[:port]`
    /// - `http://192.0.2.22:17777/mobile?token=...` (auto-extracts token & normalizes)
    pub fn parse(raw: &str) -> Result<Self> {
        Self::parse_input(raw).map_err(anyhow::Error::msg)
    }

    // UI errors are localization keys, never a URL or a parser diagnostic
    // containing part of a pairing link.
    pub fn parse_input(raw: &str) -> std::result::Result<Self, &'static str> {
        const WEB: &str = "Enter a valid HTTP or HTTPS address, such as http://10.0.0.5:17777.";
        const SSH: &str = "Enter a valid SSH address, such as ssh://user@host.";
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("Enter an HTTP, HTTPS, or SSH host address.");
        }
        if trimmed.chars().any(|c| c.is_whitespace()) {
            return Err("Host address cannot contain spaces.");
        }
        let lower = trimmed.to_ascii_lowercase();
        // RemoteHostAddress.swift and the server treat a bare host and
        // port as HTTP. An incomplete hostname is not an SSH login.
        if !trimmed.contains("://") && !trimmed.contains('@') {
            const HINT: &str = "Enter host:port, an HTTP or HTTPS URL, or an ssh:// login.";
            let (host, port) = trimmed.rsplit_once(':').ok_or(HINT)?;
            if host.is_empty()
                || host.starts_with('-')
                || host.contains(['/', '\\', '?', '#'])
                || !port.bytes().all(|b| b.is_ascii_digit())
                || !port.parse::<u16>().is_ok_and(|p| p > 0)
            {
                return Err(HINT);
            }
            return Self::parse_input(&format!("http://{trimmed}"));
        }
        if lower.starts_with("http://")
            || lower.starts_with("https://")
            || lower.starts_with("ws://")
            || lower.starts_with("wss://")
        {
            let parsed = Url::parse(trimmed).map_err(|_| WEB)?;
            if !parsed.username().is_empty()
                || parsed.password().is_some()
                || parsed.port() == Some(0)
            {
                return Err(WEB);
            }
            let host = parsed
                .host_str()
                .filter(|h| !h.is_empty())
                .ok_or("Missing host name in URL.")?
                .to_string();
            let is_secure = lower.starts_with("https://") || lower.starts_with("wss://");
            let extracted_token = parsed
                .query_pairs()
                .find(|(k, _)| k == "token")
                .map(|(_, v)| v.to_string());
            let port_suffix = parsed.port().map(|p| format!(":{p}")).unwrap_or_default();
            let norm_scheme = if is_secure { "https" } else { "http" };
            let ws_scheme = if is_secure { "wss" } else { "ws" };
            // A mobile link may have a reverse proxy prefix before its relay tunnel.
            // Never send a tunnel's credentials to the root when the id is malformed.
            let (prefix, display_host) =
                match crate::address::extract_relay_path_prefix(parsed.path()) {
                    Some(route) => route,
                    None if parsed.path().split('/').any(|part| part == "t") => {
                        return Err("Invalid relay tunnel identifier.");
                    }
                    None => (String::new(), format!("{host}{port_suffix}")),
                };
            let normalized = format!("{norm_scheme}://{host}{port_suffix}{prefix}");
            let ws_url = format!("{ws_scheme}://{host}{port_suffix}{prefix}/v1/ws");
            return Ok(Self {
                kind: if is_secure {
                    RemoteHostKind::Https
                } else {
                    RemoteHostKind::Http
                },
                normalized_address: normalized,
                display_host,
                ssh_target: None,
                ssh_port: None,
                ws_url: Some(ws_url),
                extracted_token,
            });
        }

        // SSH address: explicit `ssh://user@host[:port]` or shorthand `user@host`
        if trimmed.contains("://") && !lower.starts_with("ssh://") {
            return Err("Enter an HTTP, HTTPS, or SSH host address.");
        }
        let ssh_str = if lower.starts_with("ssh://") {
            trimmed.to_string()
        } else {
            format!("ssh://{trimmed}")
        };
        let parsed = Url::parse(&ssh_str).map_err(|_| SSH)?;
        let host = parsed
            .host_str()
            .filter(|h| !h.is_empty())
            .ok_or(SSH)?
            .to_string();
        let target = if !parsed.username().is_empty() {
            format!("{}@{}", parsed.username(), host)
        } else {
            host.clone()
        };
        if target.starts_with('-')
            || host.starts_with('-')
            || parsed.port() == Some(0)
            || parsed.password().is_some()
            || parsed.query().is_some()
            || parsed.fragment().is_some()
            || !matches!(parsed.path(), "" | "/")
        {
            return Err(SSH);
        }
        let port = parsed.port();
        let normalized = match port {
            Some(p) => format!("ssh://{target}:{p}"),
            None => format!("ssh://{target}"),
        };
        Ok(Self {
            kind: RemoteHostKind::Ssh,
            normalized_address: normalized,
            display_host: host,
            ssh_target: Some(target),
            ssh_port: port,
            ws_url: None,
            extracted_token: None,
        })
    }
}

#[test]
fn remote_address_distinguishes_a_bare_web_port_from_an_ssh_login() {
    for raw in ["studio:17777", "192.0.2.30:33952", "[::1]:17777", "PC:80"] {
        let parsed = ParsedRemoteAddress::parse(raw).unwrap();
        assert_eq!(
            parsed,
            ParsedRemoteAddress::parse(&format!("http://{raw}")).unwrap()
        );
        assert_eq!(parsed.kind, RemoteHostKind::Http);
        assert_eq!(parsed.ssh_target, None);
        assert!(parsed.ws_url.as_deref().unwrap().ends_with("/v1/ws"));
        assert_eq!(
            ParsedRemoteAddress::parse(&parsed.normalized_address).unwrap(),
            parsed
        );
    }
    for raw in [
        "host",
        "host:",
        "host:0",
        "host:65536",
        ":17777",
        "bad/path:22",
        "bad?x:22",
        "http://host:0",
        "https://user@host",
        "ssh://host:0",
    ] {
        assert!(ParsedRemoteAddress::parse(raw).is_err(), "{raw}");
    }
    for raw in [
        "me@studio:2222",
        "ssh://me@studio:2222",
        "ssh://studio:2222",
    ] {
        let parsed = ParsedRemoteAddress::parse(raw).unwrap();
        assert_eq!(parsed.kind, RemoteHostKind::Ssh);
        assert_eq!(parsed.ssh_port, Some(2222));
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct ServerInfoSummary {
    pub remote_registry: bool,
    pub feishu_routes: bool,
    pub version: String,
    pub server_pid: u32,
    pub executable: String,
    pub executable_sha256: String,
    pub started_at_ms: i64,
    pub runtime_dir: String,
    pub session_count: usize,
    pub block_count: usize,
    pub http_base_url: String,
    pub mobile_url: String,
    pub server_socket: String,
}

#[test]
fn server_and_clients_keep_the_same_relay_route() {
    for raw in [
        "https://relay.example/p/t/alpha_012/mobile?token=example",
        "ws://relay.example:17777/t/alpha_012/v1/ws",
        "http://studio.example:17777",
    ] {
        let host = ParsedRemoteAddress::parse(raw).unwrap();
        let service = crate::address::parse(raw, None).unwrap();
        assert_eq!(host.normalized_address, service.normalized);
        assert_eq!(host.ws_url, service.ws_url);
        assert_eq!(host.extracted_token, service.extracted_token);
        assert_eq!(host.display_host, service.display_host);
    }
}
