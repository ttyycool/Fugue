//! Remote host addresses as Fugue's Settings › Remote Hosts › Add Remote Host accepts them
//! (`ParsedRemoteHostAddress.parse` in `apps/macos/Sources/Terminal/RemoteHostManager.swift`), ported without
//! any platform API so a Linux or Windows server validates them the same way:
//!
//! - `http://10.0.0.2:17777`, `https://box.example.com`, `ws://…`, `wss://…`; a pasted
//!   `…/mobile?token=abc` keeps its token and loses the page path;
//! - a relay route, `https://relay.example/t/<tunnelId>/mobile?token=…`, keeps `/t/<tunnelId>`;
//! - `ssh://user@host[:port]` or `user@host[:port]`;
//! - a bare `host:port` (HTTP);
//! - an absolute Unix socket path, `/tmp/fugue-501/server.sock` or `~/…`.
//!
//! The normalized address is what a host is stored and de-duplicated by.

use serde::{Deserialize, Serialize};

/// The kinds the Terminal's `RemoteHostAddressKind` names (same raw values).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AddressKind {
    #[serde(rename = "ssh")]
    Ssh,
    #[serde(rename = "http")]
    Http,
    #[serde(rename = "https")]
    Https,
    #[serde(rename = "unixSocket")]
    UnixSocket,
}

impl AddressKind {
    pub fn as_str(self) -> &'static str {
        match self {
            AddressKind::Ssh => "ssh",
            AddressKind::Http => "http",
            AddressKind::Https => "https",
            AddressKind::UnixSocket => "unixSocket",
        }
    }

    /// Reached over the server's WebSocket (`/v1/ws`), as the `fugue` CLI and Deck can.
    pub fn is_web(self) -> bool {
        matches!(self, AddressKind::Http | AddressKind::Https)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedAddress {
    pub kind: AddressKind,
    pub normalized: String,
    /// A short name for the host when the user gives none.
    pub display_host: String,
    /// `ws(s)://…/v1/ws` for HTTP(S) hosts.
    pub ws_url: Option<String>,
    /// The token pasted in the address (`?token=…`).
    pub extracted_token: Option<String>,
    pub relay_tunnel_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AddressError {
    Empty,
    ContainsWhitespace,
    InvalidUrl,
    InvalidSsh,
    InvalidSocket,
    InvalidAddress(String),
}

impl std::fmt::Display for AddressError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AddressError::Empty => write!(f, "invalid_address: enter a server's address, an ssh:// login, or a socket path"),
            AddressError::ContainsWhitespace => write!(f, "invalid_address: a host address cannot contain spaces"),
            AddressError::InvalidUrl => write!(f, "invalid_address: enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path"),
            AddressError::InvalidSsh => write!(f, "invalid_address: enter a valid SSH address, such as ssh://user@host"),
            AddressError::InvalidSocket => write!(f, "invalid_address: enter an absolute Unix socket path, such as /tmp/fugue/server.sock"),
            AddressError::InvalidAddress(raw) => write!(f, "invalid_address: \"{raw}\" is not an HTTP, HTTPS, or ssh:// address or an absolute socket path"),
        }
    }
}

impl std::error::Error for AddressError {}

/// `/t/<tunnelId>` (or `/prefix/t/<tunnelId>`) in a relay URL's path, ignoring what follows
/// (`/mobile`, `/v1/ws`, …): `(prefix, tunnel_id)`.
pub fn extract_relay_path_prefix(path: &str) -> Option<(String, String)> {
    let segments: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let t_index = segments.iter().position(|s| *s == "t")?;
    let tunnel = *segments.get(t_index + 1)?;
    let valid = (8..=64).contains(&tunnel.chars().count())
        && tunnel
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    if !valid {
        return None;
    }
    let prefix = format!("/{}", segments[..=t_index + 1].join("/"));
    Some((prefix, tunnel.to_string()))
}

/// Parses one address the way the Terminal's add dialog does. `home` expands `~/`.
pub fn parse(raw: &str, home: Option<&str>) -> Result<ParsedAddress, AddressError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(AddressError::Empty);
    }
    if trimmed.chars().any(char::is_whitespace) {
        return Err(AddressError::ContainsWhitespace);
    }

    if trimmed.starts_with('/') || trimmed.starts_with("~/") {
        let expanded = match trimmed.strip_prefix('~') {
            Some(rest) => match home {
                Some(h) if !h.is_empty() => format!("{}{}", h.trim_end_matches('/'), rest),
                _ => trimmed.to_string(),
            },
            None => trimmed.to_string(),
        };
        let segments: Vec<&str> = expanded.split('/').filter(|s| !s.is_empty()).collect();
        let Some(last) = segments.last() else {
            return Err(AddressError::InvalidSocket);
        };
        let parent = if segments.len() >= 2 { segments[segments.len() - 2] } else { "" };
        let label = if *last == "server.sock" && !parent.is_empty() { parent } else { last };
        return Ok(ParsedAddress {
            kind: AddressKind::UnixSocket,
            normalized: expanded.clone(),
            display_host: label.to_string(),
            ws_url: None,
            extracted_token: None,
            relay_tunnel_id: None,
        });
    }

    let lower = trimmed.to_ascii_lowercase();
    let web_scheme = ["http://", "https://", "ws://", "wss://"]
        .into_iter()
        .find(|p| lower.starts_with(p));
    if let Some(scheme) = web_scheme {
        let url = split_url(&trimmed[scheme.len()..]).ok_or(AddressError::InvalidUrl)?;
        let secure = scheme == "https://" || scheme == "wss://";
        let extracted_token = url.query.and_then(|q| query_value(q, "token"));
        let port_suffix = url.port.map(|p| format!(":{p}")).unwrap_or_default();
        let relay = extract_relay_path_prefix(url.path);
        let base_path = relay.as_ref().map(|(p, _)| p.clone()).unwrap_or_default();
        let host = url.host;
        let normalized = format!(
            "{}://{host}{port_suffix}{base_path}",
            if secure { "https" } else { "http" }
        );
        let ws_url = format!(
            "{}://{host}{port_suffix}{base_path}/v1/ws",
            if secure { "wss" } else { "ws" }
        );
        return Ok(ParsedAddress {
            kind: if secure { AddressKind::Https } else { AddressKind::Http },
            normalized,
            display_host: relay
                .as_ref()
                .map(|(_, id)| id.clone())
                .unwrap_or_else(|| format!("{host}{port_suffix}")),
            ws_url: Some(ws_url),
            extracted_token,
            relay_tunnel_id: relay.map(|(_, id)| id),
        });
    }

    if lower.starts_with("ssh://") || trimmed.contains('@') {
        let rest = if lower.starts_with("ssh://") { &trimmed[6..] } else { trimmed };
        let url = split_url(rest).ok_or(AddressError::InvalidSsh)?;
        let target = match url.user.filter(|u| !u.is_empty()) {
            Some(user) => format!("{user}@{}", url.host),
            None => url.host.to_string(),
        };
        let normalized = format!(
            "ssh://{target}{}",
            url.port.map(|p| format!(":{p}")).unwrap_or_default()
        );
        return Ok(ParsedAddress {
            kind: AddressKind::Ssh,
            normalized,
            display_host: url.host.to_string(),
            ws_url: None,
            extracted_token: None,
            relay_tunnel_id: None,
        });
    }

    // A bare `hostname:port`.
    if let Some(colon) = trimmed.rfind(':') {
        if !trimmed.contains("://") {
            if let Ok(port) = trimmed[colon + 1..].parse::<u32>() {
                if (1..=65535).contains(&port) && colon > 0 {
                    if let Some(url) = split_url(trimmed) {
                        return Ok(ParsedAddress {
                            kind: AddressKind::Http,
                            normalized: format!("http://{}:{port}", url.host),
                            display_host: format!("{}:{port}", url.host),
                            ws_url: Some(format!("ws://{}:{port}/v1/ws", url.host)),
                            extracted_token: None,
                            relay_tunnel_id: None,
                        });
                    }
                }
            }
        }
    }

    Err(AddressError::InvalidAddress(trimmed.to_string()))
}

struct UrlParts<'a> {
    user: Option<&'a str>,
    host: &'a str,
    port: Option<u16>,
    path: &'a str,
    query: Option<&'a str>,
}

/// `[user[:password]@]host[:port][/path][?query][#fragment]`, as `URLComponents` would split it;
/// `None` when the host is missing or holds characters a URL cannot.
fn split_url(rest: &str) -> Option<UrlParts<'_>> {
    let rest = rest.split('#').next().unwrap_or("");
    let (before_query, query) = match rest.split_once('?') {
        Some((a, q)) => (a, Some(q)),
        None => (rest, None),
    };
    let (authority, path) = match before_query.find('/') {
        Some(i) => (&before_query[..i], &before_query[i..]),
        None => (before_query, ""),
    };
    let (user, hostport) = match authority.rfind('@') {
        Some(i) => {
            let info = &authority[..i];
            (Some(info.split(':').next().unwrap_or("")), &authority[i + 1..])
        }
        None => (None, authority),
    };
    let (host, port_text) = if let Some(stripped) = hostport.strip_prefix('[') {
        let end = stripped.find(']')?;
        let host = &hostport[..end + 2];
        let after = &stripped[end + 1..];
        match after.strip_prefix(':') {
            Some(p) => (host, Some(p)),
            None if after.is_empty() => (host, None),
            None => return None,
        }
    } else {
        match hostport.rsplit_once(':') {
            Some((h, p)) => (h, Some(p)),
            None => (hostport, None),
        }
    };
    if host.is_empty() || !host.chars().all(valid_host_char) {
        return None;
    }
    let port = match port_text {
        None | Some("") => None,
        Some(p) => Some(p.parse::<u16>().ok()?),
    };
    if user.is_some_and(|u| !u.chars().all(valid_host_char)) {
        return None;
    }
    Some(UrlParts { user, host, port, path, query })
}

fn valid_host_char(c: char) -> bool {
    c.is_ascii_alphanumeric()
        || matches!(c, '-' | '.' | '_' | '~' | '%' | '!' | '$' | '&' | '\'' | '(' | ')' | '*' | '+' | ',' | ';' | '=' | '[' | ']' | ':')
        || !c.is_ascii()
}

/// The first `key=value` in a query, percent-decoded.
fn query_value(query: &str, key: &str) -> Option<String> {
    query.split('&').find_map(|pair| {
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        (percent_decode(k) == key).then(|| percent_decode(v))
    })
}

fn percent_decode(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).ok();
            if let Some(b) = hex.and_then(|h| u8::from_str_radix(h, 16).ok()) {
                out.push(b);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// A host's name as `fugue --host NAME` takes it: lowercase `a-z 0-9 - _ .`, at most 32
/// characters (Deck's `DeckPeerBridge.remoteName(for:)`, so both write the same names).
pub fn cli_name(name: &str) -> String {
    let mut out = String::new();
    let mut last_dash = false;
    for c in name.to_lowercase().chars() {
        if c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_' || c == '.' {
            out.push(c);
            last_dash = false;
        } else if !last_dash && !out.is_empty() {
            out.push('-');
            last_dash = true;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    let trimmed: String = out.chars().take(32).collect();
    if trimmed.is_empty() {
        "host".to_string()
    } else {
        trimmed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(raw: &str) -> ParsedAddress {
        parse(raw, Some("/Users/me")).unwrap_or_else(|e| panic!("{raw}: {e}"))
    }

    #[test]
    fn http_addresses_keep_host_port_and_relay_route_and_take_the_token() {
        let p = ok("http://192.0.2.22:17777/mobile?token=abc%2Bd");
        assert_eq!(p.kind, AddressKind::Http);
        assert_eq!(p.normalized, "http://192.0.2.22:17777");
        assert_eq!(p.display_host, "192.0.2.22:17777");
        assert_eq!(p.ws_url.as_deref(), Some("ws://192.0.2.22:17777/v1/ws"));
        assert_eq!(p.extracted_token.as_deref(), Some("abc+d"));

        let p = ok("HTTPS://relay.example/t/win-12345678/mobile?token=t");
        assert_eq!(p.kind, AddressKind::Https);
        assert_eq!(p.normalized, "https://relay.example/t/win-12345678");
        assert_eq!(p.display_host, "win-12345678");
        assert_eq!(p.relay_tunnel_id.as_deref(), Some("win-12345678"));
        assert_eq!(p.ws_url.as_deref(), Some("wss://relay.example/t/win-12345678/v1/ws"));

        assert_eq!(ok("wss://box.example.com/v1/ws").normalized, "https://box.example.com");
        assert_eq!(ok("http://h:8765/x/t/abcdefgh/v1/ws").normalized, "http://h:8765/x/t/abcdefgh");
        // A tunnel id too short is no relay route.
        assert_eq!(ok("http://h/t/short").normalized, "http://h");
        assert_eq!(ok("http://[::1]:17777").normalized, "http://[::1]:17777");
    }

    #[test]
    fn ssh_bare_host_port_and_socket_paths() {
        let p = ok("ssh://me@10.0.0.1:2222");
        assert_eq!((p.kind, p.normalized.as_str(), p.display_host.as_str()), (AddressKind::Ssh, "ssh://me@10.0.0.1:2222", "10.0.0.1"));
        assert_eq!(ok("me@box").normalized, "ssh://me@box");
        assert_eq!(ok("ssh://box").normalized, "ssh://box");

        let p = ok("box.local:17777");
        assert_eq!((p.kind, p.normalized.as_str()), (AddressKind::Http, "http://box.local:17777"));

        let p = ok("/tmp/fugue-501/server.sock");
        assert_eq!((p.kind, p.display_host.as_str()), (AddressKind::UnixSocket, "fugue-501"));
        assert_eq!(ok("~/x.sock").normalized, "/Users/me/x.sock");
    }

    #[test]
    fn what_the_dialog_refuses() {
        assert_eq!(parse("  ", None), Err(AddressError::Empty));
        assert_eq!(parse("http://a b", None), Err(AddressError::ContainsWhitespace));
        assert_eq!(parse("http://", None), Err(AddressError::InvalidUrl));
        assert_eq!(parse("http://box:99999", None), Err(AddressError::InvalidUrl));
        assert_eq!(parse("http://bo<x", None), Err(AddressError::InvalidUrl));
        assert_eq!(parse("me@", None), Err(AddressError::InvalidSsh));
        assert_eq!(parse("/", None), Err(AddressError::InvalidSocket));
        assert!(matches!(parse("box", None), Err(AddressError::InvalidAddress(_))));
        assert!(matches!(parse("box:0", None), Err(AddressError::InvalidAddress(_))));
        assert!(matches!(parse("ftp://box", None), Err(AddressError::InvalidAddress(_))));
    }

    #[test]
    fn cli_names_match_decks() {
        assert_eq!(cli_name("My Devbox (2)"), "my-devbox-2");
        assert_eq!(cli_name("10.0.0.2:17777"), "10.0.0.2-17777");
        assert_eq!(cli_name("!!!"), "host");
        assert_eq!(cli_name(&"a".repeat(40)).len(), 32);
    }
}
