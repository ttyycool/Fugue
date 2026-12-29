//! A blocking connection to a fugue-server socket speaking its framed RPC (12-byte header:
//! version 1, kind, 2 reserved, stream id, little-endian length; then the JSON payload).

use crate::failure::{Failure, Result};
use crate::state_dir::Env;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::time::Duration;

pub const KIND_REQUEST: u8 = 0x01;
pub const KIND_RESPONSE: u8 = 0x81;

pub fn encode_frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = vec![1, kind, 0, 0, 0, 0, 0, 0];
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    out
}

/// `(kind, payload)` of one whole frame.
pub fn decode_frame(data: &[u8]) -> Option<(u8, &[u8])> {
    if data.len() < 12 || data[0] != 1 {
        return None;
    }
    let length = u32::from_le_bytes([data[8], data[9], data[10], data[11]]) as usize;
    (data.len() == 12 + length).then(|| (data[1], &data[12..]))
}

/// The connection failed (not an answer from the server).
#[derive(Debug)]
pub struct Unavailable;

pub enum RpcError {
    Unavailable,
    Refused(Failure),
}

pub struct FramedSocket {
    stream: Box<dyn crate::client::Stream>,
    next_id: u64,
}

impl FramedSocket {
    /// Connects to this user's server socket; None when nothing (of this user's) listens there.
    pub fn open(path: &str, timeout: Duration) -> Option<Self> {
        if !crate::client::owned(path, crate::client::Kind::Socket, false) {
            return None;
        }
        let stream = crate::client::connect(path, Some(timeout)).ok()?;
        Some(FramedSocket { stream, next_id: 0 })
    }

    fn read_exactly(&mut self, count: usize) -> std::result::Result<Vec<u8>, Unavailable> {
        let mut data = vec![0u8; count];
        self.stream.read_exact(&mut data).map_err(|_| Unavailable)?;
        Ok(data)
    }

    /// Sends one request and returns its result; events in between are skipped.
    pub fn rpc(&mut self, method: &str, params: Value) -> std::result::Result<Value, RpcError> {
        self.next_id += 1;
        let id = format!("cli{}", self.next_id);
        let body = serde_json::to_vec(&json!({ "id": id, "method": method, "params": params })).unwrap_or_default();
        self.stream.write_all(&encode_frame(KIND_REQUEST, &body)).map_err(|_| RpcError::Unavailable)?;
        loop {
            let header = self.read_exactly(12).map_err(|_| RpcError::Unavailable)?;
            if header[0] != 1 {
                return Err(RpcError::Unavailable);
            }
            let length = u32::from_le_bytes([header[8], header[9], header[10], header[11]]) as usize;
            if length > 64 << 20 {
                return Err(RpcError::Unavailable);
            }
            let payload = self.read_exactly(length).map_err(|_| RpcError::Unavailable)?;
            if header[1] != KIND_RESPONSE {
                continue;
            }
            let Ok(reply) = serde_json::from_slice::<Value>(&payload) else { continue };
            if reply.get("id").and_then(Value::as_str) != Some(id.as_str()) {
                continue;
            }
            if reply.get("ok").and_then(Value::as_bool) == Some(true) {
                return Ok(reply.get("result").cloned().unwrap_or(Value::Null));
            }
            let message = reply.get("error").and_then(Value::as_str).unwrap_or("fugue-server refused the request");
            return Err(RpcError::Refused(Failure::new(message)));
        }
    }
}

/// This machine's fugue-server socket (`server.sock`): `FUGUE_SERVER_SOCKET` (`none` turns the
/// lookup off), else the first that exists of `/tmp/fugue-<uid>/server.sock`, the platform's
/// runtime and state directories and `~/.local/state/fugue/server.sock`; on Windows the default
/// server's named pipe.
pub fn server_socket_path(env: &Env) -> Option<String> {
    if let Some(explicit) = env.get("FUGUE_SERVER_SOCKET").filter(|s| !s.is_empty()) {
        return (explicit != "none").then(|| explicit.clone());
    }
    #[cfg(windows)]
    {
        let user: String = std::env::var("USERNAME")
            .unwrap_or_else(|_| "user".to_string())
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
            .collect();
        return Some(format!(r"\\.\pipe\fugue-{user}-server"));
    }
    #[cfg(not(windows))]
    {
        let home = std::env::var("HOME").unwrap_or_default();
        let mut candidates = vec![format!("{}/server.sock", crate::client::directory())];
        if cfg!(target_os = "linux") {
            if let Ok(rt) = std::env::var("XDG_RUNTIME_DIR") {
                if rt.starts_with('/') {
                    candidates.insert(0, format!("{}/fugue/server.sock", rt.trim_end_matches('/')));
                }
            }
            if let Ok(state) = std::env::var("XDG_STATE_HOME") {
                if state.starts_with('/') {
                    candidates.push(format!("{}/fugue/server.sock", state.trim_end_matches('/')));
                }
            }
        }
        candidates.push(format!("{home}/.local/state/fugue/server.sock"));
        candidates.into_iter().find(|p| std::path::Path::new(p).exists())
    }
}

/// One RPC to this machine's server: Ok(None) when no server runs here (or it is unreachable).
pub fn local_call(env: &Env, method: &str, params: Value) -> Result<Option<Value>> {
    let Some(path) = server_socket_path(env) else { return Ok(None) };
    let Some(mut socket) = FramedSocket::open(&path, Duration::from_secs(5)) else { return Ok(None) };
    match socket.rpc(method, params) {
        Ok(v) => Ok(Some(v)),
        Err(RpcError::Unavailable) => Ok(None),
        Err(RpcError::Refused(f)) => Err(f),
    }
}
