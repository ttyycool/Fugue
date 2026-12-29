//! Peers: clients that serve control requests for another machine's terminals.
//!
//! A Mac behind NAT cannot accept connections from a devbox, but Fugue Agents on that Mac keeps a
//! WebSocket open to the devbox's server. Deck registers itself here as a named peer (`mac`);
//! `fugue --host mac …` on the devbox then sends `peer.call`, the server passes the request down
//! that open connection as a `peer.request` event, and Deck answers with `peer.reply`.
//!
//! The server only relays. What a peer accepts is the peer's decision: Deck forwards nothing
//! unless the user allowed this host, and then only listing, reading and typing requests.

use fugue_protocol::{Frame, FrameKind};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

/// How long `peer.call` waits for the peer's reply.
pub const PEER_CALL_TIMEOUT: Duration = Duration::from_secs(20);

struct PeerEntry {
    sub_id: u64,
    tx: mpsc::Sender<Frame>,
}

struct Pending {
    peer: String,
    reply: oneshot::Sender<Result<Value, String>>,
}

#[derive(Default)]
pub struct PeerRegistry {
    peers: Mutex<HashMap<String, PeerEntry>>,
    pending: Mutex<HashMap<String, Pending>>,
    next_id: AtomicU64,
}

/// A peer name: 1–32 of `a-z 0-9 - _ .`, so it reads well after `--host`.
pub fn valid_peer_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 32
        && name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '-' | '_' | '.'))
}

impl PeerRegistry {
    /// Registers `name` for the connection `sub_id`. A newer registration replaces an older one
    /// (a reconnecting Deck), and the older connection's waiting calls fail.
    pub fn register(&self, name: &str, sub_id: u64, tx: mpsc::Sender<Frame>) -> anyhow::Result<()> {
        if !valid_peer_name(name) {
            return Err(anyhow::anyhow!(
                "peer name must be 1-32 characters of a-z, 0-9, '-', '_' or '.'"
            ));
        }
        let replaced = self
            .peers
            .lock()
            .insert(name.to_string(), PeerEntry { sub_id, tx });
        if replaced.is_some_and(|old| old.sub_id != sub_id) {
            self.fail_pending(|p| p.peer == name, "the peer reconnected");
        }
        Ok(())
    }

    /// Drops every peer the connection `sub_id` registered; their waiting calls fail.
    pub fn unregister_connection(&self, sub_id: u64) {
        let removed: Vec<String> = {
            let mut peers = self.peers.lock();
            let names: Vec<String> = peers
                .iter()
                .filter(|(_, e)| e.sub_id == sub_id)
                .map(|(n, _)| n.clone())
                .collect();
            for n in &names {
                peers.remove(n);
            }
            names
        };
        if !removed.is_empty() {
            self.fail_pending(|p| removed.contains(&p.peer), "the peer disconnected");
        }
    }

    pub fn names(&self) -> Vec<String> {
        let mut names: Vec<String> = self.peers.lock().keys().cloned().collect();
        names.sort();
        names
    }

    /// Sends `request` (a `fugue` CLI op request) to the peer and waits for its reply.
    pub async fn call(&self, name: &str, request: Value, timeout: Duration) -> anyhow::Result<Value> {
        let found = self.peers.lock().get(name).map(|e| e.tx.clone());
        let tx = found.ok_or_else(|| {
                let known = self.names();
                if known.is_empty() {
                    anyhow::anyhow!("no peer named '{name}' is connected (none are)")
                } else {
                    anyhow::anyhow!(
                        "no peer named '{name}' is connected (connected: {})",
                        known.join(", ")
                    )
                }
            })?;
        let id = format!("p{}", self.next_id.fetch_add(1, Ordering::Relaxed) + 1);
        let (reply_tx, reply_rx) = oneshot::channel();
        self.pending.lock().insert(
            id.clone(),
            Pending {
                peer: name.to_string(),
                reply: reply_tx,
            },
        );
        let event = json!({ "event": "peer.request", "peer": name, "id": id, "request": request });
        let frame = Frame::json(FrameKind::Event, 0, &event)?;
        if tx.send(frame).await.is_err() {
            self.pending.lock().remove(&id);
            return Err(anyhow::anyhow!("the peer '{name}' disconnected"));
        }
        match tokio::time::timeout(timeout, reply_rx).await {
            Ok(Ok(Ok(value))) => Ok(value),
            Ok(Ok(Err(message))) => Err(anyhow::anyhow!("{message}")),
            Ok(Err(_)) => Err(anyhow::anyhow!("the peer '{name}' dropped the request")),
            Err(_) => {
                self.pending.lock().remove(&id);
                Err(anyhow::anyhow!(
                    "the peer '{name}' did not answer within {}s",
                    timeout.as_secs()
                ))
            }
        }
    }

    /// A peer's answer to `peer.request` `id`. Only the connection the request went to may answer.
    pub fn reply(&self, sub_id: u64, id: &str, result: Result<Value, String>) -> anyhow::Result<()> {
        let mut pending = self.pending.lock();
        let Some(entry) = pending.get(id) else {
            return Err(anyhow::anyhow!("no request {id} is waiting"));
        };
        let owner = self.peers.lock().get(&entry.peer).map(|e| e.sub_id);
        if owner != Some(sub_id) {
            return Err(anyhow::anyhow!("request {id} was not sent to this connection"));
        }
        let entry = pending.remove(id).expect("checked above");
        let _ = entry.reply.send(result);
        Ok(())
    }

    fn fail_pending(&self, matches: impl Fn(&Pending) -> bool, message: &str) {
        let mut pending = self.pending.lock();
        let ids: Vec<String> = pending
            .iter()
            .filter(|(_, p)| matches(p))
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            if let Some(p) = pending.remove(&id) {
                let _ = p.reply.send(Err(message.to_string()));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request_id(frame: &Frame) -> String {
        let v: Value = serde_json::from_slice(&frame.payload).unwrap();
        assert_eq!(v["event"], "peer.request");
        v["id"].as_str().unwrap().to_string()
    }

    #[tokio::test]
    async fn a_call_reaches_the_peer_and_returns_its_reply() {
        let reg = std::sync::Arc::new(PeerRegistry::default());
        let (tx, mut rx) = mpsc::channel(4);
        reg.register("mac", 7, tx).unwrap();
        let r = reg.clone();
        let call = tokio::spawn(async move {
            r.call("mac", json!({"op": "list"}), Duration::from_secs(2)).await
        });
        let frame = rx.recv().await.unwrap();
        let v: Value = serde_json::from_slice(&frame.payload).unwrap();
        assert_eq!(v["request"]["op"], "list");
        let id = request_id(&frame);
        assert!(reg.reply(8, &id, Ok(json!({}))).is_err(), "another connection cannot answer");
        reg.reply(7, &id, Ok(json!({"sessions": []}))).unwrap();
        assert_eq!(call.await.unwrap().unwrap(), json!({"sessions": []}));
    }

    #[tokio::test]
    async fn a_peer_error_and_a_disconnect_fail_the_call() {
        let reg = std::sync::Arc::new(PeerRegistry::default());
        let (tx, mut rx) = mpsc::channel(4);
        reg.register("mac", 1, tx).unwrap();
        let r = reg.clone();
        let call = tokio::spawn(async move { r.call("mac", json!({"op": "send"}), Duration::from_secs(2)).await });
        let id = request_id(&rx.recv().await.unwrap());
        reg.reply(1, &id, Err("not allowed".into())).unwrap();
        assert_eq!(call.await.unwrap().unwrap_err().to_string(), "not allowed");

        let r = reg.clone();
        let call = tokio::spawn(async move { r.call("mac", json!({"op": "list"}), Duration::from_secs(2)).await });
        let _ = rx.recv().await.unwrap();
        reg.unregister_connection(1);
        assert!(call.await.unwrap().unwrap_err().to_string().contains("disconnected"));
        assert!(reg.names().is_empty());
    }

    #[tokio::test]
    async fn unknown_peers_and_bad_names_are_refused() {
        let reg = PeerRegistry::default();
        let err = reg.call("mac", json!({}), Duration::from_millis(10)).await.unwrap_err();
        assert!(err.to_string().contains("no peer named 'mac'"));
        let (tx, _rx) = mpsc::channel(1);
        assert!(reg.register("My Mac", 1, tx).is_err());
    }

    #[tokio::test]
    async fn a_silent_peer_times_out() {
        let reg = PeerRegistry::default();
        let (tx, _rx) = mpsc::channel(4);
        reg.register("mac", 1, tx).unwrap();
        let err = reg.call("mac", json!({}), Duration::from_millis(50)).await.unwrap_err();
        assert!(err.to_string().contains("did not answer"));
        assert!(reg.pending.lock().is_empty());
    }
}
