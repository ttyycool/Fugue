//! Keep server-owned tabs and split trees in step without replacing a running PTY.
//! Mirrors share one queue, but resolve every existing pane through their own view.
use super::*;
use crate::model::TabModel;
use std::{cell::RefCell, collections::HashSet, rc::Rc, sync::Weak, time::Instant};

pub(super) struct Change {
    source: Weak<FugueClient>,
    session: String,
    created: bool,
    closed: bool,
}
impl Change {
    pub(super) fn matches(kind: &str) -> bool {
        matches!(
            kind,
            "window.created"
                | "window.closed"
                | "window.layout_changed"
                | "block.created"
                | "block.closed"
                | "session.created"
                | "session.closed"
        )
    }
    pub(super) fn new(
        source: Weak<FugueClient>,
        event: fugue_protocol::ServerEvent,
    ) -> Option<Self> {
        Some(Self {
            source,
            session: event.session_id?,
            created: event.event == "session.created",
            closed: event.event == "session.closed",
        })
    }

    fn owns(&self, s: &SessionModel) -> bool {
        s.server_session_id.as_ref() == Some(&self.session)
            && s.client
                .as_ref()
                .is_some_and(|c| Weak::ptr_eq(&self.source, &Arc::downgrade(c)))
    }
}

// Only one snapshot can be in flight for each session. Another event marks
// it obsolete, including if the event was drained by a different mirror.
struct Pending {
    change: Change,
    due: Instant,
    flight: Option<Flight>,
    retry: bool,
    rejoin: Option<Rejoin>,
}

struct Rejoin {
    local: Uuid,
    snapshot: Option<SessionSnapshot>,
    failures: u8,
}

impl Rejoin {
    fn retry_after_failure(&mut self) -> Duration {
        self.failures = self.failures.saturating_add(1);
        Duration::from_millis(match self.failures {
            1 => 180,
            2 => 750,
            3 => 2_000,
            4 => 5_000,
            _ => 15_000,
        })
    }
}

struct Flight {
    before: Option<Vec<TabModel>>,
    result: mpsc::Receiver<anyhow::Result<Option<SessionModel>>>,
    obsolete: bool,
}

impl Flight {
    fn start(
        session: Option<&SessionModel>, client: Arc<FugueClient>, id: String,
        rejoin: Option<&mut Rejoin>,
    ) -> Self {
        let reconnecting = rejoin.is_some();
        let confirm_presence = rejoin.as_ref().is_some_and(|r| r.failures >= 2);
        let initial = rejoin.and_then(|r| r.snapshot.take());
        // A reconnect can deliver precisely the same layout with a dead
        // stream behind every old block ID. Only reuse active subscriptions.
        let mut existing = session.map(|s| s.panes.clone()).unwrap_or_default();
        existing.retain(|_, pane| pane.stream_connected());
        let (tx, result) = mpsc::channel();
        crate::remote::runtime().spawn_blocking(move || {
            let fetch = || -> anyhow::Result<Option<SessionModel>> {
                let snap: SessionSnapshot = if let Some(snap) = initial {
                    snap
                } else if confirm_presence {
                    // A transport failure is not proof that a session vanished.
                    // Only a successful enumeration can offer fresh shells.
                    let Some(snap) = client.fetch_state()?.sessions.into_iter().find(|s| s.session_id == id)
                    else { return Ok(None) };
                    snap
                } else {
                    serde_json::from_value(
                        client.call_rpc("session.view", serde_json::json!({"session_id":id}))?,
                    )?
                };
                anyhow::ensure!(snap.session_id == id, "Mismatched session");
                let next = SessionModel::load_snapshot(&snap, client, &existing)?;
                anyhow::ensure!(
                    !next.tabs.is_empty() && next.tabs.len() == snap.windows.len()
                        && next.panes.len() == snap.windows.iter().map(|w| w.blocks.len()).sum::<usize>()
                        && complete(&next),
                    "Incomplete pane layout"
                );
                if reconnecting {
                    // All streams are already subscribed. Share one deadline
                    // across the whole layout, including inactive tabs.
                    let deadline = Instant::now() + Duration::from_secs(6);
                    anyhow::ensure!(
                        next.panes.values().all(|p| p.await_server_screen(deadline)),
                        "Timed out waiting for the terminal snapshot"
                    );
                }
                Ok(Some(next))
            };
            let _ = tx.send(fetch());
        });
        Self {
            before: session.map(|s| s.tabs.clone()),
            result,
            obsolete: false,
        }
    }
}

fn complete(s: &SessionModel) -> bool {
    let ids = s.tabs.iter().flat_map(|t| t.pane_ids()).collect::<Vec<_>>();
    ids.len() == s.panes.len()
        && ids.iter().all(|id| s.panes.contains_key(id))
        && ids.iter().collect::<HashSet<_>>().len() == ids.len()
}

#[derive(Default, Clone)]
pub(super) struct Updates(Rc<RefCell<Vec<Pending>>>);
impl Updates {
    // Metadata can arrive while the first snapshot of a new tab is being
    // read. Its normal handler cannot find that tab yet. Invalidate only
    // an in-flight read, never schedule extra reads for ordinary activity.
    pub(super) fn metadata(&self, host: Option<Uuid>, session: &str) {
        for job in self.0.borrow_mut().iter_mut() {
            if job.change.session == session
                && job
                    .change
                    .source
                    .upgrade()
                    .is_some_and(|c| c.host_id == host)
            {
                if let Some(rejoin) = &mut job.rejoin {
                    rejoin.snapshot = None;
                }
                if let Some(f) = &mut job.flight {
                    f.obsolete = true;
                }
            }
        }
    }

    pub(super) fn discover(&self, client: &Arc<FugueClient>, session: String, sessions: &[SessionModel]) {
        // As for session.created, confirm the session still exists before
        // listing it. A simultaneous broadcast shares the same pending job.
        self.note(Change {
            source: Arc::downgrade(client),
            session,
            created: true,
            closed: false,
        }, sessions);
    }

    pub(super) fn rejoin(&self, client: &Arc<FugueClient>, local: Uuid, snapshot: SessionSnapshot) {
        let mut jobs = self.0.borrow_mut();
        jobs.retain(|job| job.rejoin.as_ref().is_none_or(|r| r.local != local));
        jobs.push(Pending {
            change: Change {
                source: Arc::downgrade(client), session: snapshot.session_id.clone(),
                created: false, closed: false,
            },
            due: Instant::now(),
            flight: None,
            retry: true,
            rejoin: Some(Rejoin { local, snapshot: Some(snapshot), failures: 0 }),
        });
    }

    // None means no surviving session is known. Do not offer to recreate a
    // session while its original terminals are still being subscribed.
    pub(super) fn rejoin_failures(&self, id: Uuid, client: &Arc<FugueClient>) -> Option<u8> {
        self.0.borrow().iter().find_map(|job| {
            let r = job.rejoin.as_ref()?;
            (r.local == id && job.change.source.ptr_eq(&Arc::downgrade(client))).then_some(r.failures)
        })
    }

    pub(super) fn retry_rejoin(&self, id: Uuid) {
        for job in self.0.borrow_mut().iter_mut() {
            if job.rejoin.as_ref().is_some_and(|r| r.local == id) {
                job.due = Instant::now();
            }
        }
    }

    pub(super) fn reattach(&self, client: &Arc<FugueClient>, id: &str, sessions: &[SessionModel]) {
        self.note(Change { source: Arc::downgrade(client), session: id.to_owned(), created: false, closed: false },sessions);
    }
    pub(super) fn note(&self, change: Change, sessions: &[SessionModel]) {
        let mut jobs = self.0.borrow_mut();
        if let Some(job) = jobs.iter_mut().find(|job| {
            job.change.session == change.session && Weak::ptr_eq(&job.change.source, &change.source)
        }) {
            job.change.closed |= change.closed;
            if let Some(rejoin) = &mut job.rejoin {
                rejoin.snapshot = None;
                job.due = Instant::now();
            }
            if let Some(f) = &mut job.flight {
                f.obsolete = true;
            }
            job.retry = true;
            return;
        }
        // Existing sessions only need structural refreshes. An unknown
        // session is eligible for adoption only on session.created.
        let known = sessions.iter().any(|s| change.owns(s));
        if (known && change.created) || (!known && !change.created) {
            return;
        }
        jobs.push(Pending {
            change,
            due: Instant::now() + Duration::from_millis(24),
            flight: None,
            retry: true,
            rejoin: None,
        });
    }
}

impl FugueWorkspace {
    pub(super) fn sync_structure(&mut self, cx: &mut Context<Self>) -> bool {
        if self.structures.0.borrow().is_empty() {
            return false;
        }
        // A snapshot taken during a local drag must not change the divider
        // under the pointer. Start again after the final mouse-up is sent.
        let busy = |v: &FugueWorkspace| {
            v.resizing.is_some() || v.pane_drag.pressed() || v.tab_drag.pressed()
        };
        if busy(self)
            || self
                .mirrors
                .borrow()
                .iter()
                .filter_map(|e| e.upgrade())
                .any(|e| e.entity_id() != cx.entity_id() && busy(e.read(cx)))
        {
            for job in self.structures.0.borrow_mut().iter_mut() {
                if let Some(f) = &mut job.flight {
                    f.obsolete = true;
                }
            }
            return false;
        }
        let mut changed = false;
        let now = Instant::now();
        let previous = self.focused_pane().map(|pane| pane.id);
        let queue = self.structures.clone();
        queue.0.borrow_mut().retain_mut(|job| {
            let index = if let Some(rejoin) = &job.rejoin {
                if !self.local_server.as_ref().is_some_and(|c| {
                    c.is_connected() && job.change.source.ptr_eq(&Arc::downgrade(c))
                }) {
                    return false;
                }
                self.sessions.iter().position(|s| s.id == rejoin.local
                    && s.server_session_id.as_ref() == Some(&job.change.session)
                    && local_reconnect::lost(s))
            } else {
                self.sessions.iter().position(|s| job.change.owns(s))
            };
            if job.change.closed {
                let Some(index) = index else { return false };
                let removed = self.remove_session_at(index);
                if let Some(host) = removed.remote_host_id {
                    if let Some(RemoteHostRuntime {
                        status: RemoteHostStatus::Connected(info),
                        ..
                    }) = self.remote_hosts.iter_mut().find(|h| h.record.id == host)
                    {
                        info.session_count = info.session_count.saturating_sub(1);
                    }
                }
                // The peer already removed the session. Dropping the last
                // subscriber detaches it without issuing another destroy RPC.
                if self.sessions.is_empty() {
                    self.close_mirror_group(cx);
                }
                changed = true;
                return false;
            }
            // New Floating Pane first creates a server split, then sends
            // window.set_floating. Do not paint that temporary tiled split
            // in this window or its mirrors. Session closes still win above.
            if index.is_some_and(|i| {
                let id = self.sessions[i].id;
                self.tab_launches.placing_layer(id) || self.mirrors.borrow().iter()
                    .filter_map(|e| e.upgrade())
                    .any(|e| e.entity_id() != cx.entity_id() && e.read(cx).tab_launches.placing_layer(id))
            }) {
                if let Some(flight) = &mut job.flight {
                    flight.obsolete = true;
                }
                return true;
            }
            // An independent attachment or a local close won the race.
            if (job.change.created && index.is_some()) || (!job.change.created && index.is_none()) {
                return false;
            }
            let Some(client) = job.change.source.upgrade().filter(|c| c.is_connected()) else {
                return false;
            };
            // A layout restore creates its session before populating the tabs.
            // Let it claim that ID first. Unrelated creations remain queued.
            if job.change.created && client.host_id.is_none() && restore::restart::pending(cx) {
                return true;
            }
            if let Some(f) = job.flight.take() {
                let result = match f.result.try_recv() {
                    Ok(value) => value,
                    Err(mpsc::TryRecvError::Empty) => {
                        job.flight = Some(f);
                        return true;
                    }
                    Err(_) => Err(anyhow::anyhow!("Session refresh worker ended")),
                };
                if !f.obsolete && index.map(|i| &self.sessions[i].tabs) == f.before.as_ref() {
                    match result {
                        Ok(None) => {
                            changed = true;
                            return false;
                        }
                        Ok(Some(next)) => {
                            if let Some(i) = index {
                                if job.rejoin.is_some() {
                                    let current = &mut self.sessions[i];
                                    current.client = next.client.clone();
                                    current.name.clone_from(&next.name);
                                    current.cwd.clone_from(&next.cwd);
                                    changed = true;
                                }
                                changed |= reconcile(&mut self.sessions[i], next);
                            } else {
                                cx.defer(move |cx| list_new_session(next, cx));
                            }
                            return false;
                        }
                        Err(error) => {
                            if let Some(rejoin) = &mut job.rejoin {
                                job.due = now + rejoin.retry_after_failure();
                                if rejoin.failures == 2 {
                                    tracing::warn!("Retrying terminal subscriptions: {error}");
                                    changed = true;
                                }
                                return true;
                            }
                            if !job.retry {
                                tracing::warn!("Unable to update session layout: {error}");
                                return false;
                            }
                            job.retry = false;
                            job.due = now + Duration::from_millis(180);
                        }
                    }
                }
            }
            if now >= job.due {
                job.flight = Some(Flight::start(
                    index.map(|i| &self.sessions[i]),
                    client,
                    job.change.session.clone(),
                    job.rejoin.as_mut(),
                ));
            }
            true
        });
        if changed {
            self.follow_pane_change(previous);
            self.tab_preview.clear();
            self.last_rendered_revs
                .retain(|id, _| self.sessions.iter().any(|s| s.panes.contains_key(id)));
        }
        changed
    }
}

// Independent windows may receive the same broadcast. Only one owns the
// new session. Prefer a foreground window already listing this connection.
fn list_new_session(next: SessionModel, cx: &mut gpui::App) {
    let Some(client) = next.client.as_ref().filter(|c| c.is_connected()) else {
        return;
    };
    let preferred = desktop::workspace(cx);
    let mut candidates = Vec::new();
    for handle in cx
        .windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
    {
        let Ok(v) = handle.read(cx) else { continue };
        if v.sessions.iter().any(|s| {
            s.remote_host_id == next.remote_host_id && s.server_session_id == next.server_session_id
        }) {
            return;
        }
        let same = |c: &Arc<FugueClient>| Arc::ptr_eq(c, client);
        let lists = v
            .sessions
            .iter()
            .any(|s| s.client.as_ref().is_some_and(same));
        if lists
            || v.local_server.as_ref().is_some_and(same)
            || v.remote_hosts
                .iter()
                .any(|h| h.client.as_ref().is_some_and(same))
        {
            let active = preferred.is_some_and(|p| p.window_id() == handle.window_id());
            candidates.push(((lists, active), handle));
        }
    }
    let Some((_, owner)) = candidates.into_iter().max_by_key(|(rank, _)| *rank) else {
        return;
    };
    let _ = owner.update(cx, |v, _, cx| {
        let host = next.remote_host_id;
        let slot = v
            .sessions
            .iter()
            .rposition(|s| s.remote_host_id == host)
            .map_or(v.sessions.len(), |i| i + 1);
        if v.sessions.is_empty() {
            v.active_session = next.id;
        }
        v.sessions.insert(slot, next);
        if let Some(host) = host {
            if let Some(RemoteHostRuntime {
                status: RemoteHostStatus::Connected(info),
                ..
            }) = v.remote_hosts.iter_mut().find(|h| h.record.id == host)
            {
                info.session_count = info.session_count.saturating_add(1);
            }
            v.sync_host_labels();
        }
        cx.notify();
    });
}

fn reconcile(current: &mut SessionModel, mut next: SessionModel) -> bool {
    // A new local tab has a local UUID even after its server window is
    // created. Never invalidate menu anchors, selection or drag identities.
    let mut selected = None;
    for tab in &mut next.tabs {
        let active = tab.id == next.selected_tab;
        if let Some(old) = current
            .tabs
            .iter()
            .find(|old| old.server_window_id == tab.server_window_id)
        {
            tab.id = old.id;
            tab.carry_clear(old);
            tab.pinned_dividers.clone_from(&old.pinned_dividers);
            tab.autobalance = old.autobalance;
            tab.last_minimized = old
                .last_minimized
                .iter()
                .filter(|id| tab.floating.iter().any(|l| l.minimized && &l.id == *id))
                .cloned()
                .collect();
            let live = tab.pane_ids();
            tab.recent_focus = old
                .recent_focus
                .iter()
                .copied()
                .filter(|id| live.contains(id))
                .collect();
            // complete() already checked all panes before reconciliation.
            tab.resolve_snapshot_focus(Some(old.focused_pane), |_| true);
        }
        if active {
            selected = Some(tab.id);
        }
    }
    if current.tabs == next.tabs && current.panes.len() == next.panes.len()
        && current.panes.iter().all(|(id, pane)| next.panes.get(id).is_some_and(|p| p.shares_terminal(pane))) {
        return false;
    }
    if !next.tabs.iter().any(|t| t.id == current.selected_tab) {
        current.selected_tab = selected.unwrap_or(next.tabs[0].id);
    }
    for (id, pane) in &mut next.panes {
        if let Some(local) = current.panes.get(id).filter(|p| p.shares_terminal(pane)) {
            *pane = local.clone();
        }
    }
    current.tabs = next.tabs;
    current.panes = next.panes;
    true
}
#[cfg(test)]
mod tests {
    use super::*;
    fn session(tabs: Vec<TabModel>) -> SessionModel {
        SessionModel {
            id: Uuid::new_v4(),
            server_session_id: Some("session:s".into()),
            name: String::new(),
            cwd: String::new(),
            selected_tab: tabs[0].id,
            tabs,
            collapsed: false,
            remote_host_id: None,
            remote_host_name: None,
            client: None,
            panes: HashMap::new(),
        }
    }
    fn tab(name: &str, pane: Uuid) -> TabModel {
        let mut tab = TabModel::single(pane);
        tab.server_window_id = Some(name.into());
        tab
    }
    #[test]
    fn peer_split_preserves_selection_and_the_existing_view_of_the_pty() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let other = Uuid::new_v4();
        let mut old = session(vec![tab("window:a", pane.id)]);
        let selected = old.selected_tab;
        old.panes.insert(pane.id, pane.clone());
        let mut changed = tab("window:a", other);
        changed.layout = crate::model::PaneLayout::Leaf(pane.id).split_leaf(
            pane.id,
            crate::model::SplitAxis::Columns,
            other,
        );
        let mut next = session(vec![tab("window:b", Uuid::new_v4()), changed]);
        next.panes.insert(pane.id, pane.mirror());
        assert!(reconcile(&mut old, next));
        assert_eq!(old.selected_tab, selected);
        assert_eq!(old.tabs[1].id, selected);
        assert_eq!(old.tabs[1].focused_pane, pane.id);
        assert!(Arc::ptr_eq(old.panes.get(&pane.id).unwrap(), &pane));
    }
    #[test]
    fn server_refresh_keeps_confirmed_clear_until_a_remote_rename() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output("history\r\n› /clear".as_bytes());
        let mut t = tab("window:a", pane.id);
        t.clear = crate::session_clear::Clear::submitted(&pane, None);
        assert!(t.saved_clear().is_none());
        pane.fixture_output(b"\x1b[2J\x1b[H");
        assert!(t.check_clear(&pane, "Dev", "", std::time::Instant::now()+std::time::Duration::from_secs(1)));
        let saved = t.saved_clear().unwrap();
        let remapped = Uuid::new_v4();
        let mut restored = TabModel::single(remapped);
        restored.label = t.label.clone();
        restored.clear = saved.restore(remapped, restored.label.clone());
        assert_eq!(restored.clearing_pane(), Some(remapped));
        let mut old = session(vec![t]);
        reconcile(&mut old, session(vec![tab("window:a", pane.id)]));
        assert_eq!(old.tabs[0].label.as_deref(), Some("new · Dev · Codex"));
        let mut peer = tab("window:a", pane.id);
        peer.label = Some("new task".into());
        reconcile(&mut old, session(vec![peer]));
        assert_eq!(old.tabs[0].label.as_deref(), Some("new task"));
        assert!(old.tabs[0].clear.is_none());
    }

    #[test]
    fn snapshot_zoom_overrides_saved_focus_without_publishing_a_focus_change() {
        let (a, b) = (Uuid::new_v4(), Uuid::new_v4());
        let mut t = tab("window:a", b);
        t.layout = t.layout.split_leaf(b, crate::model::SplitAxis::Columns, a);
        t.share_focus();
        let shared = t.shared_focus.clone();
        t.zoomed_pane = Some(a);
        t.recent_focus.clear();
        assert!(t.resolve_snapshot_focus(None, |_| true));
        assert_eq!(t.focused_pane, a);
        assert_eq!(t.recent_focus, [a]);
        assert!(t.shared_focus == shared);
        assert!(t.presents_pane(t.focused_pane));
        let mut current = session(vec![tab("window:b", Uuid::new_v4())]);
        let next = session(vec![current.tabs[0].clone(), t]);
        assert!(reconcile(&mut current, next));
        assert_eq!(current.tabs[1].focused_pane, a);
    }

    #[test]
    fn snapshot_rejects_minimized_unattached_and_foreign_targets() {
        let (a, b, other) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        let mut t = tab("window:a", a);
        t.floating.push(crate::floating::Layer {
            id: "float".into(), unit: Default::default(),
            layout: crate::model::PaneLayout::Leaf(b),
            minimized: true, anchors: vec![],
        });
        for invalid in [b, other] {
            t.zoomed_pane = Some(invalid);
            t.focused_pane = invalid;
            assert!(t.resolve_snapshot_focus(Some(invalid), |_| true));
            assert_eq!((t.zoomed_pane, t.focused_pane), (None, a));
        }
        t.floating[0].minimized = false;
        t.zoomed_pane = Some(b);
        assert!(t.resolve_snapshot_focus(None, |id| id == a));
        assert_eq!((t.zoomed_pane, t.focused_pane), (None, a));
        assert!(!t.resolve_snapshot_focus(None, |id| id == other));
        t.zoomed_pane = Some(b);
        assert!(t.resolve_snapshot_focus(Some(a), |_| true));
        assert_eq!((t.zoomed_pane, t.focused_pane), (Some(b), b));
    }

    #[test]
    fn zoom_and_close_retarget_only_when_needed() {
        let (a, b, c) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        let mut t = tab("window:a", a);
        t.layout = t.layout.split_leaf(a, crate::model::SplitAxis::Columns, b);
        let mut old = session(vec![t.clone(), tab("window:b", c)]);
        let second = old.tabs[1].id;
        t.zoomed_pane = Some(b);
        reconcile(&mut old, session(vec![t, tab("window:b", c)]));
        assert_eq!(old.active_tab().unwrap().focused_pane, b);
        reconcile(
            &mut old,
            session(vec![tab("window:a", a), tab("window:b", c)]),
        );
        assert_eq!(old.active_tab().unwrap().recent_focus, [a]);
        reconcile(&mut old, session(vec![tab("window:b", c)]));
        assert_eq!(old.selected_tab, second);
        assert_eq!(old.active_tab().unwrap().focused_pane, c);
    }
    #[test]
    fn identical_layout_still_adopts_replacement_stream() {
        let (first, _wire) = TerminalPane::fixture_focus();
        let (replacement, _wire2) = TerminalPane::fixture_focus();
        let t = tab("window:stable", first.id);
        let mut old = session(vec![t.clone()]);
        let mut next = session(vec![t]);
        old.panes.insert(first.id, first.clone());
        next.panes.insert(first.id, replacement.clone());
        assert!(reconcile(&mut old, next));
        assert!(old.panes[&first.id].shares_terminal(&replacement));
        assert!(!old.panes[&first.id].shares_terminal(&first));
    }

    #[test]
    fn rejects_incomplete_or_duplicate_subscriptions() {
        let (p, _wire) = TerminalPane::fixture_focus();
        let mut s = session(vec![tab("window:a", p.id)]);
        assert!(!complete(&s));
        s.panes.insert(p.id, p.clone());
        assert!(complete(&s));
        s.tabs.push(tab("window:other", p.id));
        assert!(!complete(&s));
    }
    #[test]
    fn surviving_session_backoff_never_abandons_the_old_screen() {
        let mut job = Rejoin { local: Uuid::new_v4(), snapshot: None, failures: 0 };
        for ms in [180, 750, 2_000, 5_000, 15_000, 15_000] {
            assert_eq!(job.retry_after_failure(), Duration::from_millis(ms));
        }
        job.failures = u8::MAX;
        assert_eq!(job.retry_after_failure(), Duration::from_secs(15));
        assert_eq!(job.failures, u8::MAX);
    }

    #[test]
    fn consecutive_events_share_a_job_and_close_cancels_its_fetch() {
        let updates = Updates::default();
        let change = |kind: &str| Change {
            source: Weak::new(),
            session: "session:one".into(),
            created: kind == "create",
            closed: kind == "close",
        };
        updates.note(change("create"), &[]);
        let (_tx, rx) = mpsc::channel();
        updates.0.borrow_mut()[0].flight = Some(Flight {
            before: None,
            result: rx,
            obsolete: false,
        });
        updates.note(change("split"), &[]);
        updates.note(change("close"), &[]);
        let jobs = updates.0.borrow();
        assert_eq!(jobs.len(), 1);
        assert!(jobs[0].flight.as_ref().unwrap().obsolete && jobs[0].change.closed);
    }
}
