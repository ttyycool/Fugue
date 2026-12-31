//! Inbound Feishu events passed to the Mac app.
//!
//! fugue-server holds the only Feishu long connection and answers what comes in. One thing needs
//! the Mac app: an event that would make its sender the owner of an unpaired bot, since only the
//! Mac's user can allow that (`bridge::pairing`). While the app is connected it subscribes
//! (`feishu.subscribe_inbound`); the server passes such an event down that connection as a
//! `feishu.inbound` event, and the app claims it (`feishu.inbound_claim`) before it handles it.
//! Messages that nothing in the server takes go the same way; the app takes them and does nothing.
//!
//! Exactly one side handles an event. The app handles it only if its claim arrives while the
//! server still waits for it; the server handles it only when no claim came in time (no app is
//! subscribed, the app went away, or it did not answer). A card action's answer (its toast) comes
//! back with `feishu.inbound_result`, within the time Feishu gives a card callback.

use fugue_protocol::{Frame, FrameKind};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

/// The `event` name of a forwarded Feishu event frame.
pub const INBOUND_EVENT: &str = "feishu.inbound";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InboundKind {
    Message,
    CardAction,
}

impl InboundKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Message => "message",
            Self::CardAction => "card_action",
        }
    }
}

/// What became of an event offered to the app.
#[derive(Debug)]
pub enum Forwarded {
    /// The app took it. A card action's answer arrives on `answer` (dropped if the app goes away).
    Claimed {
        id: String,
        answer: Option<oneshot::Receiver<Option<Value>>>,
    },
    /// No app is subscribed.
    NoApp,
    /// The app was offered it but did not claim it in time, or went away: the server handles it.
    Unclaimed,
}

struct Subscriber {
    sub_id: u64,
    tx: mpsc::Sender<Frame>,
}

struct Pending {
    sub_id: u64,
    claimed: bool,
    claim: Option<oneshot::Sender<()>>,
    answer: Option<oneshot::Sender<Option<Value>>>,
}

#[derive(Default)]
pub struct AppInboundForwarder {
    subscriber: Mutex<Option<Subscriber>>,
    pending: Mutex<HashMap<String, Pending>>,
    next_id: AtomicU64,
}

impl AppInboundForwarder {
    /// The connection `sub_id` takes the inbound events from now on. A newer subscription
    /// replaces an older one (a reconnecting app); what the older one was offered and had not
    /// claimed goes back to the server.
    pub fn subscribe(&self, sub_id: u64, tx: mpsc::Sender<Frame>) {
        let old = self.subscriber.lock().replace(Subscriber { sub_id, tx });
        if let Some(old) = old.filter(|old| old.sub_id != sub_id) {
            self.abandon(old.sub_id);
        }
    }

    /// The connection `sub_id` closed (or unsubscribed).
    pub fn unsubscribe_connection(&self, sub_id: u64) {
        {
            let mut subscriber = self.subscriber.lock();
            if subscriber.as_ref().is_some_and(|s| s.sub_id == sub_id) {
                *subscriber = None;
            }
        }
        self.abandon(sub_id);
    }

    pub fn is_subscribed(&self) -> bool {
        self.subscriber.lock().is_some()
    }

    /// Ends every wait on what `sub_id` was offered: an unclaimed event goes back to the server,
    /// a claimed card action is answered without a toast.
    fn abandon(&self, sub_id: u64) {
        self.pending.lock().retain(|_, p| p.sub_id != sub_id);
    }

    /// Offers `payload` (the Feishu event as the long connection delivered it) to the app and
    /// waits up to `claim_timeout` for its claim.
    pub async fn forward(&self, kind: InboundKind, payload: &Value, claim_timeout: Duration) -> Forwarded {
        let Some((sub_id, tx)) = self
            .subscriber
            .lock()
            .as_ref()
            .map(|s| (s.sub_id, s.tx.clone()))
        else {
            return Forwarded::NoApp;
        };
        let id = format!("f{}", self.next_id.fetch_add(1, Ordering::Relaxed) + 1);
        let (claim_tx, claim_rx) = oneshot::channel();
        let (answer_tx, answer_rx) = match kind {
            InboundKind::CardAction => {
                let (tx, rx) = oneshot::channel();
                (Some(tx), Some(rx))
            }
            InboundKind::Message => (None, None),
        };
        self.pending.lock().insert(
            id.clone(),
            Pending {
                sub_id,
                claimed: false,
                claim: Some(claim_tx),
                answer: answer_tx,
            },
        );
        let event = json!({
            "event": INBOUND_EVENT,
            "id": id,
            "kind": kind.as_str(),
            "payload": payload,
        });
        // A full queue means a client that stopped reading: the server handles the event.
        let sent = Frame::json(FrameKind::Event, 0, &event)
            .map(|frame| tx.try_send(frame).is_ok())
            .unwrap_or(false);
        if !sent {
            self.pending.lock().remove(&id);
            return Forwarded::Unclaimed;
        }
        let claimed_in_time = matches!(tokio::time::timeout(claim_timeout, claim_rx).await, Ok(Ok(())));
        // Decided under the lock that `claim` takes: a claim that raced the timeout still wins,
        // and once the entry is gone a late claim is refused.
        let mut pending = self.pending.lock();
        let claimed = claimed_in_time || pending.get(&id).is_some_and(|p| p.claimed);
        if !claimed {
            pending.remove(&id);
            return Forwarded::Unclaimed;
        }
        if kind == InboundKind::Message {
            pending.remove(&id);
        }
        Forwarded::Claimed { id, answer: answer_rx }
    }

    /// The app takes event `id`. Refused when the server no longer waits for it (it handled the
    /// event itself) or when it was offered to another connection: the app must then leave it.
    pub fn claim(&self, sub_id: u64, id: &str) -> anyhow::Result<()> {
        let mut pending = self.pending.lock();
        let Some(entry) = pending.get_mut(id) else {
            return Err(anyhow::anyhow!(
                "inbound event {id} is not waiting for a claim (fugue-server handled it)"
            ));
        };
        if entry.sub_id != sub_id {
            return Err(anyhow::anyhow!("inbound event {id} was not offered to this connection"));
        }
        entry.claimed = true;
        if let Some(tx) = entry.claim.take() {
            let _ = tx.send(());
        }
        Ok(())
    }

    /// The app's answer to the card action `id` it claimed (its toast, or none).
    pub fn answer(&self, sub_id: u64, id: &str, response: Option<Value>) -> anyhow::Result<()> {
        let mut pending = self.pending.lock();
        let valid = pending
            .get(id)
            .is_some_and(|p| p.sub_id == sub_id && p.claimed && p.answer.is_some());
        if !valid {
            return Err(anyhow::anyhow!("no answer is awaited for inbound event {id}"));
        }
        if let Some(tx) = pending.remove(id).and_then(|mut p| p.answer.take()) {
            let _ = tx.send(response);
        }
        Ok(())
    }

    /// Stops waiting for the answer to `id` (Feishu's time for it ran out).
    pub fn forget(&self, id: &str) {
        self.pending.lock().remove(id);
    }

    #[cfg(test)]
    fn pending_count(&self) -> usize {
        self.pending.lock().len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn offered(frame: &Frame) -> (String, String, Value) {
        let v: Value = serde_json::from_slice(&frame.payload).unwrap();
        assert_eq!(v["event"], INBOUND_EVENT);
        (
            v["id"].as_str().unwrap().to_string(),
            v["kind"].as_str().unwrap().to_string(),
            v["payload"].clone(),
        )
    }

    fn payload() -> Value {
        json!({ "header": { "event_type": "im.message.receive_v1", "event_id": "ev1" } })
    }

    #[tokio::test]
    async fn without_an_app_nothing_is_offered() {
        let fwd = AppInboundForwarder::default();
        assert!(!fwd.is_subscribed());
        let out = fwd.forward(InboundKind::Message, &payload(), Duration::from_millis(50)).await;
        assert!(matches!(out, Forwarded::NoApp));
    }

    #[tokio::test]
    async fn a_claimed_message_is_the_apps_and_a_second_claim_is_refused() {
        let fwd = Arc::new(AppInboundForwarder::default());
        let (tx, mut rx) = mpsc::channel(4);
        fwd.subscribe(7, tx);
        let f = Arc::clone(&fwd);
        let offer = tokio::spawn(async move {
            f.forward(InboundKind::Message, &payload(), Duration::from_secs(2)).await
        });
        let (id, kind, raw) = offered(&rx.recv().await.unwrap());
        assert_eq!(kind, "message");
        assert_eq!(raw, payload(), "the app gets Feishu's own event");
        assert!(fwd.claim(8, &id).is_err(), "another connection cannot claim it");
        fwd.claim(7, &id).unwrap();
        assert!(matches!(offer.await.unwrap(), Forwarded::Claimed { answer: None, .. }));
        assert!(fwd.claim(7, &id).is_err());
        assert_eq!(fwd.pending_count(), 0);
    }

    #[tokio::test]
    async fn an_unclaimed_event_goes_back_to_the_server_and_a_late_claim_is_refused() {
        let fwd = AppInboundForwarder::default();
        let (tx, mut rx) = mpsc::channel(4);
        fwd.subscribe(1, tx);
        let out = fwd.forward(InboundKind::Message, &payload(), Duration::from_millis(50)).await;
        assert!(matches!(out, Forwarded::Unclaimed));
        let (id, _, _) = offered(&rx.recv().await.unwrap());
        assert!(fwd.claim(1, &id).is_err(), "the server handled it: the app must not");
        assert_eq!(fwd.pending_count(), 0);
    }

    #[tokio::test]
    async fn an_app_that_goes_away_gives_its_events_back() {
        let fwd = Arc::new(AppInboundForwarder::default());
        let (tx, mut rx) = mpsc::channel(4);
        fwd.subscribe(1, tx);
        let f = Arc::clone(&fwd);
        let offer = tokio::spawn(async move {
            f.forward(InboundKind::Message, &payload(), Duration::from_secs(5)).await
        });
        let _ = rx.recv().await.unwrap();
        fwd.unsubscribe_connection(1);
        assert!(matches!(offer.await.unwrap(), Forwarded::Unclaimed));
        assert!(!fwd.is_subscribed());
        let again = fwd.forward(InboundKind::Message, &payload(), Duration::from_millis(10)).await;
        assert!(matches!(again, Forwarded::NoApp));
    }

    #[tokio::test]
    async fn a_new_subscription_replaces_the_old_one() {
        let fwd = Arc::new(AppInboundForwarder::default());
        let (old_tx, mut old_rx) = mpsc::channel(4);
        fwd.subscribe(1, old_tx);
        let f = Arc::clone(&fwd);
        let offer = tokio::spawn(async move {
            f.forward(InboundKind::Message, &payload(), Duration::from_secs(5)).await
        });
        let (old_id, _, _) = offered(&old_rx.recv().await.unwrap());
        let (new_tx, mut new_rx) = mpsc::channel(4);
        fwd.subscribe(2, new_tx);
        assert!(matches!(offer.await.unwrap(), Forwarded::Unclaimed));
        assert!(fwd.claim(1, &old_id).is_err());

        let f = Arc::clone(&fwd);
        let offer = tokio::spawn(async move {
            f.forward(InboundKind::Message, &payload(), Duration::from_secs(2)).await
        });
        let (id, _, _) = offered(&new_rx.recv().await.unwrap());
        fwd.claim(2, &id).unwrap();
        assert!(matches!(offer.await.unwrap(), Forwarded::Claimed { .. }));
    }

    #[tokio::test]
    async fn a_card_actions_answer_comes_back_once() {
        let fwd = Arc::new(AppInboundForwarder::default());
        let (tx, mut rx) = mpsc::channel(4);
        fwd.subscribe(3, tx);
        let f = Arc::clone(&fwd);
        let offer = tokio::spawn(async move {
            f.forward(InboundKind::CardAction, &payload(), Duration::from_secs(2)).await
        });
        let (id, kind, _) = offered(&rx.recv().await.unwrap());
        assert_eq!(kind, "card_action");
        assert!(fwd.answer(3, &id, None).is_err(), "no answer before the claim");
        fwd.claim(3, &id).unwrap();
        let Forwarded::Claimed { answer: Some(answer), .. } = offer.await.unwrap() else {
            panic!("expected a claimed card action");
        };
        let toast = json!({ "toast": { "type": "success", "content": "ok" } });
        fwd.answer(3, &id, Some(toast.clone())).unwrap();
        assert_eq!(answer.await.unwrap(), Some(toast));
        assert!(fwd.answer(3, &id, None).is_err());
        assert_eq!(fwd.pending_count(), 0);
    }

    #[tokio::test]
    async fn a_client_that_stopped_reading_is_passed_over() {
        let fwd = AppInboundForwarder::default();
        let (tx, _rx) = mpsc::channel(1);
        tx.try_send(Frame::new(FrameKind::Pong, 0, Vec::new())).unwrap();
        fwd.subscribe(1, tx);
        let out = fwd.forward(InboundKind::Message, &payload(), Duration::from_secs(5)).await;
        assert!(matches!(out, Forwarded::Unclaimed));
        assert_eq!(fwd.pending_count(), 0);
    }
}
