//! Connection-local history for Return Findings. Keep only IDs, never
//! packet text. A live event may arrive before the initial list reply.
use super::*;
use time::{format_description::well_known::Rfc3339, OffsetDateTime};
use uuid::Uuid;

const LIMIT: usize = 20;

#[derive(Default)]
pub(super) struct History {
    records: Vec<Link>,
    requested: bool,
}

struct Link {
    id: Uuid,
    at: OffsetDateTime,
    a: Uuid,
    b: Uuid,
    origin: Option<crate::agents::Agent>,
}

impl Link {
    fn read(record: &Value) -> Option<Self> {
        fn block(s: &str) -> Option<Uuid> {
            Uuid::parse_str(s.strip_prefix("block:").unwrap_or(s)).ok()
        }
        let a = block(record["sourceBlockId"].as_str()?)?;
        let b = block(record["targetBlockId"].as_str()?)?;
        if a == b
            || !matches!(
                record["disposition"].as_str()?,
                "splitRight" | "newTab" | "siblingPane"
            )
        {
            return None;
        }
        crate::agents::Agent::parse(record["targetHarness"].as_str()?)?;
        serde_json::from_value::<crate::relay::Role>(record["role"].clone()).ok()?;
        Some(Self {
            id: Uuid::parse_str(record["id"].as_str()?).ok()?,
            at: OffsetDateTime::parse(record["timestamp"].as_str()?, &Rfc3339).ok()?,
            a,
            b,
            origin: record["sourceAgentLabel"]
                .as_str()
                .and_then(crate::agents::Agent::parse),
        })
    }
}

impl History {
    pub(super) fn add(&mut self, record: &Value) {
        let Some(link) = Link::read(record) else {
            return;
        };
        if self.records.iter().any(|r| r.id == link.id) {
            return;
        }
        let pos = self.records.partition_point(|r| r.at >= link.at);
        if pos < LIMIT {
            self.records.insert(pos, link);
            self.records.truncate(LIMIT);
        }
    }

    fn partners(&self, source: Uuid) -> Vec<Uuid> {
        self.records
            .iter()
            .filter_map(|r| {
                if r.a == source {
                    Some(r.b)
                } else if r.b == source {
                    Some(r.a)
                } else {
                    None
                }
            })
            .collect()
    }
}

impl FugueClient {
    pub(crate) fn follow_relays(self: &Arc<Self>, session: &str) {
        if !self.notifications.relay_enabled.load(Ordering::Acquire) {
            return;
        }
        {
            let mut sessions = self.notifications.relays.lock().unwrap();
            let history = sessions.entry(session.to_owned()).or_default();
            if history.requested {
                return;
            }
            history.requested = true;
        }
        let client = self.clone();
        let session = session.to_owned();
        runtime().spawn(async move {
            let result = client
                .call_rpc_async("relay.list", json!({"session_id":session}))
                .await;
            let mut sessions = client.notifications.relays.lock().unwrap();
            let Some(history) = sessions.get_mut(&session) else {
                return;
            };
            match result {
                Ok(v) => {
                    for record in v["relays"].as_array().into_iter().flatten() {
                        history.add(record);
                    }
                }
                Err(_) => history.requested = false,
            }
        });
    }

    pub(crate) fn relay_partners(&self, session: &str, source: Uuid) -> Vec<Uuid> {
        self.notifications
            .relays
            .lock()
            .unwrap()
            .get(session)
            .map_or_else(Vec::new, |h| h.partners(source))
    }

    pub(crate) fn relay_origin(
        &self,
        session: &str,
        a: Uuid,
        b: Uuid,
    ) -> Option<crate::agents::Agent> {
        self.notifications
            .relays
            .lock()
            .unwrap()
            .get(session)?
            .records
            .iter()
            .find(|r| (r.a == a && r.b == b) || (r.a == b && r.b == a))
            .and_then(|r| r.origin)
    }

    pub(crate) fn note_relay(self: &Arc<Self>, session: &str, mut note: Value) {
        note["id"] = json!(Uuid::new_v4().to_string());
        note["timestamp"] = json!(OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_default());
        self.notifications
            .relays
            .lock()
            .unwrap()
            .entry(session.to_owned())
            .or_default()
            .add(&note);
        if !self.notifications.relay_enabled.load(Ordering::Acquire) {
            return;
        }
        let client = self.clone();
        runtime().spawn(async move {
            if let Err(err) = client.call_rpc_async("relay.note", note).await {
                tracing::debug!("Could not record agent relay: {err}");
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn note(i: u128) -> Value {
        json!({
            "id":Uuid::from_u128(i+100).to_string(),
            "timestamp":format!("2026-06-04T13:01:{i:02}.123456Z"),
            "sourceBlockId":format!("block:{}",Uuid::nil()),
            "targetBlockId":Uuid::from_u128(i).to_string(),
            "targetHarness":"antigravity","role":"continueTask","disposition":"newTab"
        })
    }
    #[test]
    fn late_listing_cannot_replace_a_newer_event_or_duplicate_an_echo() {
        let mut h = History::default();
        h.add(&note(25));
        for i in 1..=25 {
            h.add(&note(i));
        }
        let partners = h.partners(Uuid::nil());
        assert_eq!(partners.len(), 20);
        assert_eq!(partners[0], Uuid::from_u128(25));
        assert_eq!(partners[19], Uuid::from_u128(6));
        assert_eq!(h.partners(Uuid::from_u128(24)), [Uuid::nil()]);
    }
    #[test]
    fn invalid_and_self_links_are_ignored() {
        let mut h = History::default();
        h.add(&note(0));
        for field in [
            "sourceBlockId",
            "id",
            "disposition",
            "role",
            "targetHarness",
            "timestamp",
        ] {
            let mut bad = note(1);
            bad[field] = json!("unknown");
            h.add(&bad);
        }
        assert!(h.records.is_empty());
    }
}
