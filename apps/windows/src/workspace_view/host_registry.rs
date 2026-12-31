//! Shared host identities belong to the local server. Keep legacy, client-only
//! records available when the server is unavailable or does not support them.
use super::*;
use crate::remote::RegistrySnapshot;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

impl HostOrigin {
    pub(super) fn resolve_label(self, answer: &mut RemoteHostRecord, current: &RemoteHostRecord) {
        // A saved host can be renamed while a handshake is in flight.
        // Only the host editor returns an explicitly submitted new name.
        if self != Self::Editor {
            answer.label.clone_from(&current.label);
        }
    }
}

#[derive(Default)]
pub(super) struct Registry {
    #[cfg(windows)]
    network_epoch: reconnect_events::Epoch,
    shared: HashSet<Uuid>,
    peer_control: HashSet<Uuid>,
    pub(super) sync_failed: bool,
    revision: Option<u64>,
    attempts: HashMap<Uuid, Uuid>,
    refreshes: HashMap<Uuid, Uuid>,
    retry: HashMap<Uuid, Retry>,
    next_ping: HashMap<Uuid, Instant>,
    writes: usize,
    deferred: Option<RegistrySnapshot>,
}
impl Registry {
    pub(super) fn for_window(&self) -> Self {
        Self {
            shared: self.shared.clone(),
            peer_control: self.peer_control.clone(),
            revision: self.revision,
            next_ping: self.next_ping.clone(),
            ..Self::default()
        }
    }

    // A different daemon can start its revision counter at zero. Keep ownership
    // and live remote connections so the first fresh list can diff them.
    pub(super) fn new_connection(&mut self) {
        self.revision = None;
        self.deferred = None;
        self.sync_failed = false;
    }
    pub(super) fn begin_write(&mut self) {
        self.writes += 1;
    }
    pub(super) fn end_write(&mut self) -> Option<RegistrySnapshot> {
        self.writes -= 1;
        if self.writes == 0 {
            self.deferred.take()
        } else {
            None
        }
    }
    fn defer(&mut self, snapshot: RegistrySnapshot) -> Option<RegistrySnapshot> {
        if self.writes == 0 {
            return Some(snapshot);
        }
        if self
            .deferred
            .as_ref()
            .is_none_or(|queued| snapshot.revision > queued.revision)
        {
            self.deferred = Some(snapshot);
        }
        None
    }
    pub(super) fn begin(&mut self, id: Uuid) -> Uuid {
        let attempt = Uuid::new_v4();
        if let Some(state) = self.retry.get_mut(&id) {
            state.due = None;
            state.last = Instant::now();
        }
        self.attempts.insert(id, attempt);
        attempt
    }
    pub(super) fn cancel(&mut self, id: Uuid) {
        self.attempts.remove(&id);
        self.refreshes.remove(&id);
        self.retry.remove(&id);
        self.next_ping.remove(&id);
    }
    pub(super) fn finish(&mut self, id: Uuid, attempt: Uuid) -> bool {
        if self.attempts.get(&id) != Some(&attempt) {
            return false;
        }
        self.attempts.remove(&id);
        true
    }
    // No session RPC is allowed before consuming the winning attempt.
    // A retry restores the host list even when the remote has no sessions.
    pub(super) fn accept_connection(
        &mut self,
        id: Uuid,
        attempt: Uuid,
        requested: HostSession,
        empty: bool,
        settings_only: bool,
    ) -> Option<HostSession> {
        if !self.finish(id, attempt) {
            return None;
        }
        self.connected(id);
        Some(match requested {
            _ if settings_only => HostSession::Attach,
            HostSession::OpenFirst if empty => HostSession::Create,
            other => other,
        })
    }
    pub(super) fn allows_peer_control(&self, id: Uuid) -> bool {
        self.peer_control.contains(&id)
    }
    pub(super) fn shared(&self, id: Uuid) -> bool {
        self.shared.contains(&id)
    }
    fn diff(
        &mut self,
        snapshot: &RegistrySnapshot,
        current: &[RemoteHostRuntime],
    ) -> Option<Vec<Uuid>> {
        if self.revision.is_some_and(|rev| rev >= snapshot.revision) {
            return None;
        }
        let removed = current
            .iter()
            .filter(|h| {
                let r = &h.record;
                let same_id = snapshot.hosts.iter().find(|new| new.id == r.id);
                if let Some(new) = same_id {
                    // Only rebuild a live or pending connection. A manually
                    // disconnected host accepts edits in place and stays offline.
                    // A retry may display Disconnected after several failures.
                    !new.same_connection(r)
                        && (h.status.is_connected()
                            || self.retry.contains_key(&r.id)
                            || self.attempts.contains_key(&r.id))
                } else {
                    self.shared(r.id) || snapshot.hosts.iter().any(|new| new.address == r.address)
                }
            })
            .map(|h| h.record.id)
            .collect();
        self.revision = Some(snapshot.revision);
        self.peer_control.clone_from(&snapshot.peer_control);
        self.shared = snapshot.hosts.iter().map(|h| h.id).collect();
        Some(removed)
    }
}
// This is the same one-time source used by remoteHostsImportTerminalHosts
// on macOS. Only Terminal's own saved records belong in the import. A live
// connection (including --connect) does not itself grant registry ownership.
fn terminal_import(
    saved: &[RemoteHostRecord], registry: &Registry, server_only: bool,
) -> Option<Value> {
    if server_only {
        return None;
    }
    let hosts: Vec<_> = saved.iter().filter(|h| !registry.shared(h.id)).map(|record| {
        let mut host = RegistrySnapshot::params(record);
        host["kind"] = json!(record.kind);
        host
    }).collect();
    (!hosts.is_empty()).then(|| json!({
        "source": "terminal", "prefer_ids": true, "hosts": hosts,
    }))
}

// Only retire a client-only copy after the local registry has returned the
// same endpoint and credentials. A skipped import must remain recoverable.
fn retire_imported(saved: &mut Vec<RemoteHostRecord>, list: &RegistrySnapshot) -> bool {
    let before = saved.len();
    saved.retain(|old| !list.hosts.iter().any(|shared| {
        shared.address == old.address && shared.kind == old.kind && shared.token == old.token
    }));
    saved.len() != before
}

impl FugueWorkspace {
    pub(super) fn registry_client(&self) -> Option<Arc<FugueClient>> {
        if !self
            .local_server_info
            .as_ref()
            .is_some_and(|i| i.remote_registry)
        {
            return None;
        }
        self.local_server
            .as_ref()
            .filter(|c| c.host_id.is_none())
            .cloned()
    }
    pub(super) fn request_registry(&mut self, method: &'static str, params: Value) {
        let Some(client) = self.registry_client() else {
            return;
        };
        let tx = self.async_tx.clone();
        crate::remote::runtime().spawn(async move {
            let result = async {
                if method != "remote_hosts.list" {
                    client.call_rpc_async(method, params).await?;
                }
                RegistrySnapshot::fetch(&client).await
            }
            .await;
            let _ = tx.send(AsyncEvent::RegistryResult(Arc::downgrade(&client), result));
        });
    }
    pub(super) fn accept_registry(&mut self, snapshot: RegistrySnapshot, initial: bool) {
        let Some(snapshot) = self.registry.borrow_mut().defer(snapshot) else {
            return;
        };
        let Some(removed) = self
            .registry
            .borrow_mut()
            .diff(&snapshot, &self.remote_hosts)
        else {
            return;
        };
        if !self.search.server_only && retire_imported(&mut self.prefs.remote_hosts, &snapshot) {
            self.prefs.save();
        }
        for id in removed {
            self.disconnect_remote_host(id);
            self.remote_hosts.retain(|h| h.record.id != id);
        }
        for record in snapshot.hosts {
            if let Some(host) = self
                .remote_hosts
                .iter_mut()
                .find(|h| h.record.id == record.id)
            {
                host.record = record;
            } else {
                self.remote_hosts.push(RemoteHostRuntime {
                    record: record.clone(),
                    status: RemoteHostStatus::Disconnected(String::new()),
                    client: None,
                });
                if !initial && !self.search.server_only {
                    self.spawn_remote_connect(record, false)
                }
            }
        }
        self.sync_host_labels();
    }
    pub(super) fn sync_host_labels(&mut self) {
        for session in &mut self.sessions {
            if let Some(id) = session.remote_host_id {
                if let Some(host) = self.remote_hosts.iter().find(|h| h.record.id == id) {
                    session.remote_host_name = Some(host.record.display_name());
                }
            }
        }
    }
    fn import_request(&self) -> Option<Value> {
        terminal_import(&self.prefs.remote_hosts, &self.registry.borrow(), self.search.server_only)
    }

    pub(super) fn reconnect_registry(&mut self) {
        self.registry.borrow_mut().new_connection();
        if self.registry_client().is_none() {
            return;
        }
        if let Some(params) = self.import_request() {
            // request_registry follows a successful write with a fresh list.
            self.request_registry("remote_hosts.import", params);
        } else {
            self.request_registry("remote_hosts.list", json!({}));
        }
    }

    pub(super) fn init_registry(&mut self) {
        let Some(client) = self.registry_client() else {
            return;
        };
        let result = self.import_request()
            .map(|params| client.call_rpc("remote_hosts.import", params))
            .transpose()
            .and_then(|_| client.call_rpc("remote_hosts.list", json!({})))
            .and_then(RegistrySnapshot::decode);
        match result {
            Ok(list) => self.accept_registry(list, true),
            Err(_) => {
                self.status_toast = Some((
                    self.tr("Could not load shared remote hosts.").into(),
                    std::time::Instant::now(),
                ))
            }
        }
    }
    pub(super) fn save_host(&mut self, record: &RemoteHostRecord) {
        if self.registry_client().is_some() {
            self.request_registry("remote_hosts.add", RegistrySnapshot::params(record))
        } else {
            self.persist_remote_hosts()
        }
    }
}
#[test]
fn terminal_import_excludes_shared_hosts_and_waits_for_matching_readback() {
    let old = RemoteHostRecord {
        id: Uuid::new_v4(),
        address: "https://build.example".into(),
        kind: RemoteHostKind::Https,
        label: "Build".into(),
        token: Some("fixture".into()),
    };
    let mut saved = vec![old.clone()];
    let mut registry = Registry::default();
    assert!(terminal_import(&saved, &registry, true).is_none());
    let params = terminal_import(&saved, &registry, false).unwrap();
    assert_eq!(params["source"], "terminal");
    assert_eq!(params["prefer_ids"], true);
    assert_eq!(params["hosts"][0]["id"], json!(old.id));
    assert_eq!(params["hosts"][0]["kind"], "https");
    assert_eq!(params["hosts"][0]["name"], "Build");
    assert!(params["hosts"][0].get("allow_peer_control").is_none());
    registry.shared.insert(old.id);
    assert!(terminal_import(&saved, &registry, false).is_none());
    let mut snapshot = RegistrySnapshot::default();
    assert!(!retire_imported(&mut saved, &snapshot));
    snapshot.hosts.push(RemoteHostRecord { token: None, ..old.clone() });
    assert!(!retire_imported(&mut saved, &snapshot));
    snapshot.hosts[0] = old;
    assert!(retire_imported(&mut saved, &snapshot));
    assert!(saved.is_empty());
}

#[test]
fn stale_replies_and_replaced_connections() {
    let mut reg = Registry::default();
    let id = Uuid::new_v4();
    let record = RemoteHostRecord {
        id,
        label: "Studio".into(),
        address: "https://studio.example".into(),
        kind: RemoteHostKind::Https,
        token: None,
    };
    let current = [RemoteHostRuntime {
        record: record.clone(),
        status: RemoteHostStatus::Connecting,
        client: None,
    }];
    let snap = |revision, hosts| RegistrySnapshot { revision, hosts, ..Default::default() };
    assert!(reg
        .diff(&snap(2, vec![record.clone()]), &current)
        .unwrap()
        .is_empty());
    assert!(reg.diff(&snap(1, vec![]), &current).is_none());
    reg.new_connection();
    assert!(reg.shared(id));
    assert!(reg.diff(&snap(0, vec![record.clone()]), &current).unwrap().is_empty());
    let first = reg.begin(id);
    let second = reg.begin(id);
    assert!(!reg.finish(id, first));
    assert!(reg.finish(id, second));
    let last = reg.begin(id);
    assert_eq!(reg.diff(&snap(3, vec![]), &current).unwrap(), [id]);
    reg.cancel(id);
    assert!(!reg.finish(id, last));
    assert!(reg.diff(&snap(4, vec![]), &current).unwrap().is_empty());
}

#[test]
fn cancelled_replaced_and_replayed_connections_cannot_create_an_empty_host_session() {
    use HostSession::*;
    let mut reg = Registry::default();
    let id = Uuid::new_v4();
    let old = reg.begin(id);
    let current = reg.begin(id);
    assert_eq!(reg.accept_connection(id, old, OpenFirst, true, false), None);
    assert!(!reg.next_ping.contains_key(&id));
    assert_eq!(reg.accept_connection(id, current, OpenFirst, true, false), Some(Create));
    assert!(reg.next_ping.contains_key(&id));
    assert_eq!(reg.accept_connection(id, current, OpenFirst, true, false), None);
    let pending = reg.begin(id);
    reg.cancel(id);
    assert_eq!(reg.accept_connection(id, pending, Create, false, false), None);
    assert!(!reg.next_ping.contains_key(&id));
}

#[test]
fn automatic_retries_manual_open_and_explicit_creation_have_distinct_outcomes() {
    use HostSession::*;
    let mut reg = Registry::default();
    for (request, empty, expected) in [
        (Attach, true, Attach), (Attach, false, Attach),
        (OpenFirst, true, Create), (OpenFirst, false, OpenFirst),
        (Create, true, Create), (Create, false, Create),
    ] {
        for settings_only in [true, false] {
            let id = Uuid::new_v4();
            reg.failed(id, String::new(), true);
            let attempt = reg.begin(id);
            assert_eq!(
                reg.accept_connection(id, attempt, request, empty, settings_only),
                Some(if settings_only { Attach } else { expected })
            );
            assert!(!reg.retry.contains_key(&id));
        }
    }
}

#[test]
fn endpoint_edits_preserve_manual_disconnect_and_replace_active_connections() {
    let mut registry = Registry::default();
    let id = Uuid::new_v4();
    let mut current = [RemoteHostRuntime {
        record: RemoteHostRecord {
            id,
            label: "Studio".into(),
            address: "https://studio.example".into(),
            kind: RemoteHostKind::Https,
            token: None,
        },
        status: RemoteHostStatus::Disconnected("Disconnected".into()),
        client: None,
    }];
    let mut changed = current[0].record.clone();
    changed.address = "https://build.example".into();
    let snapshot = |revision| RegistrySnapshot {
        revision,
        hosts: vec![changed.clone()],
        ..Default::default()
    };
    registry.failed(id, "offline".into(), false);
    registry.cancel(id);
    assert!(registry.diff(&snapshot(1), &current).unwrap().is_empty());
    current[0].status = registry.failed(id, "offline".into(), false);
    assert_eq!(registry.diff(&snapshot(2), &current).unwrap(), [id]);
    registry.cancel(id);
    let attempt = registry.begin(id);
    current[0].status = RemoteHostStatus::Connecting;
    assert_eq!(registry.diff(&snapshot(3), &current).unwrap(), [id]);
    assert!(registry.finish(id, attempt));
    registry.connected(id);
    current[0].status = RemoteHostStatus::Connected(Default::default());
    assert_eq!(registry.diff(&snapshot(4), &current).unwrap(), [id]);
    current[0].record = changed.clone();
    current[0].record.label = "Renamed".into();
    assert!(registry.diff(&snapshot(5), &current).unwrap().is_empty());
}

#[test]
fn reconnect_uses_latest_name_without_losing_an_explicit_edit() {
    let mut saved = RemoteHostRecord {
        id: Uuid::new_v4(),
        label: "Studio".into(),
        address: "https://studio.example".into(),
        kind: RemoteHostKind::Https,
        token: None,
    };
    let mut pending = saved.clone();
    saved.label = "Build".into();
    assert!(pending.same_connection(&saved));
    HostOrigin::Saved.resolve_label(&mut pending, &saved);
    assert_eq!(pending.label, "Build");
    pending.label = "Office".into();
    HostOrigin::Editor.resolve_label(&mut pending, &saved);
    assert_eq!(pending.label, "Office");
    pending.token = Some("fixture".into());
    assert!(!pending.same_connection(&saved));
}

#[test]
fn refresh_is_coalesced_and_scoped_to_one_connection() {
    let mut registry = Registry::default();
    let id = Uuid::new_v4();
    let attempt = registry.begin(id);
    assert!(registry.begin_refresh(id).is_none());
    assert!(registry.finish(id, attempt));
    registry.connected(id);
    let old = registry.begin_refresh(id).unwrap();
    assert!(registry.begin_refresh(id).is_none());
    registry.failed(id, String::new(), true);
    registry.connected(id);
    let current = registry.begin_refresh(id).unwrap();
    assert!(!registry.finish_refresh(id, old));
    assert!(registry.finish_refresh(id, current));
    let last = registry.begin_refresh(id).unwrap();
    registry.cancel(id);
    assert!(!registry.finish_refresh(id, last));
}

#[test]
fn pending_writes_coalesce_registry_notifications() {
    let mut r = Registry::default();
    r.begin_write();
    r.begin_write();
    for revision in [3, 5, 4] {
        assert!(r
            .defer(RegistrySnapshot {
                revision,
                ..Default::default()
            })
            .is_none());
    }
    assert!(r.end_write().is_none());
    assert_eq!(r.end_write().unwrap().revision, 5);
    assert!(r
        .defer(RegistrySnapshot {
            revision: 6,
            ..Default::default()
        })
        .is_some());
}

// Deadlines belong to the registry shared by mirrored windows. Taking a
// deadline before starting I/O prevents each view from reconnecting separately.
use std::time::Instant;

struct Retry {
    after_drop: bool,
    attempt: usize,
    last: Instant,
    due: Option<Instant>,
}

fn wait(attempt: usize, sample: f64) -> Duration {
    let seconds = [2., 4., 8., 16., 30., 60.][attempt.saturating_sub(1).min(5)];
    Duration::from_secs_f64(seconds * (0.8 + sample.clamp(0., 1.) * 0.4))
}

impl Registry {
    pub(super) fn failed(&mut self, id: Uuid, reason: String, dropped: bool) -> RemoteHostStatus {
        let now = Instant::now();
        self.refreshes.remove(&id);
        self.next_ping.remove(&id);
        let state = self.retry.entry(id).or_insert(Retry {
            after_drop: dropped,
            attempt: 0,
            last: now,
            due: None,
        });
        state.attempt = state.attempt.saturating_add(1);
        let random = Uuid::new_v4().as_bytes()[0] as f64 / 255.;
        state.due = Some(now + wait(state.attempt, random));
        if state.after_drop && state.attempt <= 5 {
            RemoteHostStatus::Reconnecting(state.attempt)
        } else {
            RemoteHostStatus::Disconnected(if state.after_drop {
                "Connection lost".into()
            } else {
                reason
            })
        }
    }
    pub(super) fn connected(&mut self, id: Uuid) {
        self.refreshes.remove(&id);
        self.retry.remove(&id);
        self.next_ping.insert(id, Instant::now() + Duration::from_secs(15));
    }

    fn begin_refresh(&mut self, id: Uuid) -> Option<Uuid> {
        if self.attempts.contains_key(&id) || self.refreshes.contains_key(&id) {
            return None;
        }
        let request = Uuid::new_v4();
        self.refreshes.insert(id, request);
        Some(request)
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn refreshing(&self, id: Uuid) -> bool {
        self.refreshes.contains_key(&id)
    }

    fn finish_refresh(&mut self, id: Uuid, request: Uuid) -> bool {
        if self.refreshes.get(&id) != Some(&request) {
            return false;
        }
        self.refreshes.remove(&id);
        true
    }

    fn take_due(&mut self, id: Uuid, now: Instant, nudge: bool) -> bool {
        if self.attempts.contains_key(&id) {
            return false;
        }
        let Some(retry) = self.retry.get_mut(&id) else {
            return false;
        };
        if retry.due.is_some_and(|due| {
            now >= due
                || (nudge && now.saturating_duration_since(retry.last) >= Duration::from_secs(5))
        }) {
            retry.due = None;
            retry.last = now;
            return true;
        }
        false
    }
}

impl FugueWorkspace {
    // Refresh Sessions applies to connected hosts only. Keep the transport
    // that owns the live PTYs and their event stream, including in mirrors.
    pub(super) fn refresh_remote_sessions(&self) {
        if self.search.server_only {
            return;
        }
        for host in &self.remote_hosts {
            if !host.status.is_connected() {
                continue;
            }
            let Some(client) = host.client.as_ref().filter(|c| c.is_connected()) else {
                continue;
            };
            let id = host.record.id;
            let Some(request) = self.registry.borrow_mut().begin_refresh(id) else {
                continue;
            };
            let client = client.clone();
            let tx = self.async_tx.clone();
            crate::remote::runtime().spawn_blocking(move || {
                let sessions = client.fetch_state().map(|state| {
                    state.sessions.into_iter().map(|s| s.session_id).collect()
                });
                let _ = tx.send(AsyncEvent::RemoteSessions { id, request, sessions });
            });
        }
    }

    pub(super) fn accept_remote_sessions(
        &mut self, id: Uuid, request: Uuid, sessions: anyhow::Result<Vec<String>>,
        cx: &mut Context<Self>,
    ) {
        if !self.registry.borrow_mut().finish_refresh(id, request) {
            return;
        }
        let Some(client) = self.remote_hosts.iter()
            .find(|h| h.record.id == id && h.status.is_connected())
            .and_then(|h| h.client.as_ref()).filter(|c| c.is_connected())
        else { return };
        let Ok(sessions) = sessions else {
            self.status_toast = Some((
                self.tr("Could not refresh sessions.").into(), Instant::now(),
            ));
            return;
        };

        // A detached window may already own one of these sessions. Even
        // a temporary second subscription can replace its PTY handler.
        let mut missing: HashSet<_> = sessions.iter().map(String::as_str).collect();
        for local in self.sessions.iter().filter(|s| s.remote_host_id == Some(id)) {
            let Some(session) = &local.server_session_id else { continue };
            if missing.remove(session.as_str())
                && local.client.as_ref().is_some_and(|c| Arc::ptr_eq(c, client))
                && local.panes.values().any(|p| !p.stream_connected())
            {
                self.structures.reattach(client, session, &self.sessions);
            }
        }
        if missing.is_empty() {
            return;
        }
        for window in cx.windows().into_iter().filter_map(|w| w.downcast::<FugueWorkspace>()) {
            if window.window_id() == self.window_id {
                continue;
            }
            if let Ok(view) = window.read(cx) {
                for session in view.sessions.iter().filter(|s| s.remote_host_id == Some(id)) {
                    if let Some(key) = &session.server_session_id {
                        missing.remove(key.as_str());
                    }
                }
            }
        }
        // Enqueue in the server's order, independent of hash iteration.
        for session in &sessions {
            if missing.remove(session.as_str()) {
                self.structures.discover(client, session.clone(), &self.sessions);
            }
        }
    }

    pub(super) fn check_remote_hosts(&mut self, nudge: bool) {
        if self.remote_hosts.is_empty() {
            return;
        }
        let now = Instant::now();
        let mut registry = self.registry.borrow_mut();
        #[cfg(windows)]
        let nudge = registry.network_epoch.changed() || nudge;
        let mut retry = Vec::new();
        for entry in &self.remote_hosts {
            let id = entry.record.id;
            if registry.take_due(id, now, nudge) {
                retry.push(entry.record.clone());
                continue;
            }
            let Some(client) = entry.client.as_ref().filter(|c| c.is_connected()) else {
                continue;
            };
            let Some(due) = registry.next_ping.get_mut(&id) else {
                continue;
            };
            if now < *due && !(nudge && *due - now <= Duration::from_secs(10)) {
                continue;
            }
            *due = now + Duration::from_secs(15);
            let client = client.clone();
            let tx = self.async_tx.clone();
            crate::remote::runtime().spawn(async move {
                if !client.ping().await && client.is_connected() {
                    client.disconnect();
                    let _ = tx.send(AsyncEvent::RemoteDisconnected {
                        source: Arc::downgrade(&client),
                        host_id: id,
                        reason: "Connection lost".into(),
                    });
                }
            });
        }
        drop(registry);
        for host in retry {
            self.connect_host(host, HostSession::Attach, true, None);
        }
    }
}

#[test]
fn retry_schedule_and_manual_disconnect() {
    let mut registry = Registry::default();
    let id = Uuid::new_v4();
    for (index, secs) in [2, 4, 8, 16, 30, 60, 60].into_iter().enumerate() {
        let n = index + 1;
        assert_eq!(wait(n, 0.5).as_secs(), secs);
        assert_eq!(wait(n, 0.).as_millis(), secs as u128 * 800);
        assert_eq!(wait(n, 1.).as_millis(), secs as u128 * 1200);
        let status = registry.failed(id, "offline".into(), n == 1);
        let expected = if n <= 5 {
            RemoteHostStatus::Reconnecting(n)
        } else {
            RemoteHostStatus::Disconnected("Connection lost".into())
        };
        assert_eq!(status, expected);
        let due = registry.retry[&id].due.unwrap();
        assert!(!registry.take_due(id, due - Duration::from_millis(1), false));
        assert!(registry.take_due(id, due, false));
        assert!(!registry.take_due(id, due, true));
    }
    registry.connected(id);
    assert!(!registry.retry.contains_key(&id));
    assert_eq!(
        registry.failed(id, "offline".into(), false),
        RemoteHostStatus::Disconnected("offline".into())
    );
    let r = registry.retry.get_mut(&id).unwrap();
    let start = r.last;
    r.due = Some(start + Duration::from_secs(60));
    assert!(!registry.take_due(id, start + Duration::from_secs(4), true));
    assert!(registry.take_due(id, start + Duration::from_secs(5), true));
    registry.failed(id, "offline".into(), false);
    registry.cancel(id);
    assert!(!registry.take_due(id, start + Duration::from_secs(120), true));
    assert!(registry.next_ping.is_empty());
}

#[test]
fn peer_control_follows_the_matching_registry_revision() {
    let id = Uuid::new_v4();
    let mut registry = Registry::default();
    let snapshot = |revision, allowed| RegistrySnapshot::decode(json!({
        "revision": revision,
        "hosts": [{"id":id,"address":"https://studio.example","allow_peer_control":allowed}]
    })).unwrap();
    registry.diff(&snapshot(3, true), &[]);
    assert!(registry.for_window().allows_peer_control(id));
    registry.diff(&snapshot(4, false), &[]);
    registry.diff(&snapshot(3, true), &[]);
    assert!(!registry.allows_peer_control(id));
    let absent = RegistrySnapshot::decode(json!({"revision":5,
        "hosts":[{"id":id,"address":"https://studio.example"}]})).unwrap();
    assert!(absent.peer_control.is_empty());
}
