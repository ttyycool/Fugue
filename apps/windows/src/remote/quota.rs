//! Account readings belong to a server connection, shared by its windows.
use super::*;
use fugue_protocol::{
    AgentQuotaChangedPayload, AgentQuotaResponse, AgentQuotaSnapshot, SUPPORTED_QUOTA_AGENTS,
};

#[derive(Default)]
pub(super) struct Accounts {
    pub(super) supported: AtomicBool,
    fetching: AtomicBool,
    readings: Mutex<HashMap<String, Arc<AgentQuotaSnapshot>>>,
    revision: AtomicU64,
}

impl Accounts {
    pub(super) fn push(&self, payload: &Value) {
        if let Ok(event) = serde_json::from_value::<AgentQuotaChangedPayload>(payload.clone()) {
            self.merge(event.agent, event.quota, None);
        }
    }

    fn merge(
        &self,
        id: String,
        reading: AgentQuotaSnapshot,
        before: Option<&HashMap<String, Arc<AgentQuotaSnapshot>>>,
    ) {
        if reading.agent != id || !SUPPORTED_QUOTA_AGENTS.contains(&id.as_str()) {
            return;
        }
        let mut readings = self.readings.lock().unwrap();
        // An event may supersede the in-flight snapshot, including a sign-out
        // with timestamp zero. Compare that agent alone.
        if let Some(old) = readings.get(&id) {
            if **old == reading
                || before.is_some_and(|map| !map.get(&id).is_some_and(|s| Arc::ptr_eq(old, s)))
                || (reading.updated_at_ms > 0 && old.updated_at_ms > reading.updated_at_ms)
            {
                return;
            }
        }
        readings.insert(id, Arc::new(reading));
        self.revision.fetch_add(1, Ordering::Release);
    }
}

impl FugueClient {
    pub(crate) fn quota_version(&self) -> (bool, u64) {
        let q = &self.notifications.quota;
        (
            q.supported.load(Ordering::Acquire),
            q.revision.load(Ordering::Acquire),
        )
    }

    pub(crate) fn quota(&self, id: &str) -> Option<Arc<AgentQuotaSnapshot>> {
        self.notifications
            .quota
            .readings
            .lock()
            .unwrap()
            .get(id)
            .cloned()
    }

    pub(crate) fn refresh_quota(self: &Arc<Self>) {
        let q = &self.notifications.quota;
        if !q.supported.load(Ordering::Acquire) || q.fetching.swap(true, Ordering::AcqRel) {
            return;
        }
        let client = self.clone();
        runtime().spawn(async move {
            let q = &client.notifications.quota;
            let before = q.readings.lock().unwrap().clone();
            if let Ok(raw) = client.call_rpc_async("agent.quota", json!({})).await {
                if let Ok(response) = serde_json::from_value::<AgentQuotaResponse>(raw) {
                    for (id, reading) in response.quotas {
                        q.merge(id, reading, Some(&before));
                    }
                }
            }
            q.fetching.store(false, Ordering::Release);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn events_supersede_inflight_reads_and_clear_on_sign_out() {
        let q = Accounts::default();
        let read = |ms| AgentQuotaSnapshot {
            agent: "codex".into(),
            updated_at_ms: ms,
            ..Default::default()
        };
        let before = HashMap::new();
        q.push(&json!({"agent":"codex","quota":read(20)}));
        q.merge("codex".into(), read(10), None);
        q.merge("claude".into(), read(30), None);
        q.merge("codex".into(), read(20), None);
        assert_eq!(q.revision.load(Ordering::Acquire), 1);
        q.merge("codex".into(), read(0), None);
        q.merge("codex".into(), read(20), Some(&before));
        assert_eq!(q.readings.lock().unwrap()["codex"].updated_at_ms, 0);
        assert_eq!(q.revision.load(Ordering::Acquire), 2);
    }
}
