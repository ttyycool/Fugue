//! Keep the cause of a failed host connection across async retries and language
//! changes. Never render a server response, request URL or SSH stderr as a label.
use crate::config::RemoteHostKind;
use std::io::ErrorKind;
use tokio_tungstenite::tungstenite::Error as WebSocketError;

const AUTH: &str = "Access token missing or rejected (401).";
const DENIED: &str = "Access denied by the server (403).";
const PATH: &str = "Server path not found (404). Check the address.";
const GATEWAY: &str = "Gateway cannot reach the server.";
const REFUSED: &str = "Connection refused. Check the port and LAN access.";
const TIMEOUT: &str = "The server did not respond in time.";
const DNS: &str = "The host name could not be resolved.";
const UNREACHABLE: &str = "The network or host is unreachable.";
const TLS: &str = "Secure connection failed. Check HTTPS and the certificate.";
const UPGRADE: &str = "WebSocket handshake failed. Check the server address.";
const CLOSED: &str = "The server closed the connection.";
const STATE: &str = "The server returned an incompatible session list.";
const SSH: &str = "SSH connection failed. Check the host and SSH settings.";
const UNKNOWN: &str = "Could not connect. Check the address and access token.";

pub(crate) fn connection_problem(kind: RemoteHostKind, error: &anyhow::Error) -> &'static str {
    if error.is::<tokio::time::error::Elapsed>() {
        return TIMEOUT;
    }
    if error.is::<serde_json::Error>() {
        return STATE;
    }
    let Some(ws) = error.downcast_ref::<WebSocketError>() else {
        return if matches!(kind, RemoteHostKind::Ssh) {
            SSH
        } else {
            UNKNOWN
        };
    };
    match ws {
        WebSocketError::Http(reply) => match reply.status().as_u16() {
            401 => AUTH,
            403 => DENIED,
            404 => PATH,
            408 | 504 => TIMEOUT,
            502 | 503 => GATEWAY,
            _ => UPGRADE,
        },
        WebSocketError::Tls(_) => TLS,
        WebSocketError::Io(io) => match io.kind() {
            ErrorKind::ConnectionRefused => REFUSED,
            ErrorKind::TimedOut => TIMEOUT,
            ErrorKind::NetworkUnreachable | ErrorKind::HostUnreachable => UNREACHABLE,
            ErrorKind::ConnectionReset
            | ErrorKind::ConnectionAborted
            | ErrorKind::UnexpectedEof => CLOSED,
            // Winsock reports lookup failures as WSAHOST_NOT_FOUND through WSANO_DATA.
            _ if matches!(io.raw_os_error(), Some(11001..=11004)) => DNS,
            _ => UNKNOWN,
        },
        WebSocketError::ConnectionClosed | WebSocketError::AlreadyClosed => CLOSED,
        _ => UPGRADE,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::language::Language;
    use tokio_tungstenite::tungstenite::http::Response;

    fn label(e: WebSocketError) -> &'static str {
        let e = anyhow::Error::new(e).context("WebSocket connection failed");
        connection_problem(RemoteHostKind::Http, &e)
    }

    #[test]
    fn typed_http_status_ignores_response_text_and_headers() {
        for (code, expected) in [
            (401, AUTH),
            (403, DENIED),
            (404, PATH),
            (502, GATEWAY),
            (504, TIMEOUT),
            (200, UPGRADE),
        ] {
            let response = Response::builder()
                .status(code)
                .header("location", "/private")
                .body(Some(b"Connection refused".to_vec()))
                .unwrap();
            assert_eq!(label(WebSocketError::Http(response)), expected);
        }
        let opaque = anyhow::anyhow!("HTTP error: 401 /private?token=example");
        assert_eq!(connection_problem(RemoteHostKind::Https, &opaque), UNKNOWN);
        assert_eq!(connection_problem(RemoteHostKind::Ssh, &opaque), SSH);
    }

    #[test]
    fn winsock_lookup_and_connection_failures_are_distinct() {
        for code in 11001..=11004 {
            assert_eq!(
                label(WebSocketError::Io(std::io::Error::from_raw_os_error(code))),
                DNS
            );
        }
        for (kind, expected) in [
            (ErrorKind::TimedOut, TIMEOUT),
            (ErrorKind::ConnectionRefused, REFUSED),
            (ErrorKind::HostUnreachable, UNREACHABLE),
            (ErrorKind::ConnectionReset, CLOSED),
        ] {
            assert_eq!(label(WebSocketError::Io(kind.into())), expected);
        }
    }

    #[test]
    fn localized_labels_can_change_while_the_host_is_offline() {
        for key in [
            AUTH,
            DENIED,
            PATH,
            GATEWAY,
            REFUSED,
            TIMEOUT,
            DNS,
            UNREACHABLE,
            TLS,
            UPGRADE,
            CLOSED,
            STATE,
            SSH,
            UNKNOWN,
        ] {
            assert_ne!(Language::SimplifiedChinese.text(key), key);
            assert_eq!(Language::English.text(key), key);
        }
    }
}
