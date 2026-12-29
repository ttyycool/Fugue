//! Recover a vanished server session in its existing window. The user can
//! read the last frame before deciding to replace it with fresh shells.
use super::*;
use local_reconnect::lost;
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};

const RESTART_WINDOW: Duration = Duration::from_secs(45);

// A confirmation belongs to one running server. Capture the folders and
// split trees before shutdown, but spend them only after the restart RPC
// actually succeeded without a PTY handoff.
pub(in crate::workspace_view) struct Restart {
    started: i64,
    accepted: Arc<AtomicBool>,
}

struct SavedLayout {
    source: std::sync::Weak<FugueClient>,
    layout: Session,
}

struct Planned {
    pid: u64,
    started: i64,
    socket: String,
    dir: String,
    expires: Instant,
    accepted: Arc<AtomicBool>,
    sessions: HashMap<String, SavedLayout>,
}
impl gpui::Global for Planned {}

impl Restart {
    pub(in crate::workspace_view) fn capture(
        pid: u64, info: &serde_json::Value, cx: &mut App,
    ) -> Option<Self> {
        let started = info["started_at_ms"].as_i64()?;
        let socket = info["server_socket"].as_str()?;
        let dir = info["runtime_dir"].as_str()?;
        if started <= 0 || pid == 0 || socket.is_empty() || dir.is_empty() {
            return None;
        }
        let mut sessions = HashMap::new();
        for handle in cx.windows().into_iter().filter_map(|w| w.downcast::<FugueWorkspace>()) {
            let Ok(view) = handle.read(cx) else { continue };
            let (Some(old), Some(client)) = (&view.local_server_info, &view.local_server) else { continue };
            if u64::from(old.server_pid) != pid || started != old.started_at_ms
                || old.server_socket != socket || old.runtime_dir != dir
                || !client.is_connected() || client.host_id.is_some()
            {
                continue;
            }
            for s in &view.sessions {
                let Some(id) = &s.server_session_id else { continue };
                if sessions.contains_key(id)
                    || !s.client.as_ref().is_some_and(|c| Arc::ptr_eq(c, client))
                    || s.panes.values().all(|p| p.exit.finished())
                {
                    continue;
                }
                if let Some(layout) = Session::capture(s).filter(|l| l.complete_for(s)) {
                    sessions.insert(id.clone(), SavedLayout {
                        source: Arc::downgrade(client), layout,
                    });
                }
            }
        }
        if sessions.is_empty() {
            return None;
        }
        let accepted = Arc::new(AtomicBool::new(false));
        cx.set_global(Planned {
            pid, started, socket: socket.into(), dir: dir.into(),
            expires: Instant::now() + RESTART_WINDOW,
            accepted: accepted.clone(), sessions,
        });
        let token = accepted.clone();
        cx.spawn(async move |cx| {
            cx.background_executor().timer(RESTART_WINDOW).await;
            let _ = cx.update(|cx| {
                if cx.try_global::<Planned>().is_some_and(|p| Arc::ptr_eq(&p.accepted, &token)) {
                    cx.global_mut::<Planned>().sessions.clear();
                }
            });
        }).detach();
        Some(Self { started, accepted })
    }

    pub(in crate::workspace_view) fn matches(&self, info: &serde_json::Value) -> bool {
        info["started_at_ms"].as_i64() == Some(self.started)
    }

    pub(in crate::workspace_view) fn accept(&self) {
        self.accepted.store(true, Ordering::Release);
    }

    pub(in crate::workspace_view) fn cancel(&self) {
        self.accepted.store(false, Ordering::Release);
    }
}

impl Planned {
    fn applies(&self, new: &ServerInfoSummary, now: Instant) -> bool {
        self.accepted.load(Ordering::Acquire) && now < self.expires
            && new.server_pid != 0 && new.started_at_ms > 0
            && (self.pid, self.started) != (u64::from(new.server_pid), new.started_at_ms)
            && self.socket == new.server_socket && self.dir == new.runtime_dir
    }
}

#[derive(Default, Clone)]
struct Running(HashSet<Uuid>);
impl gpui::Global for Running {}

pub(in crate::workspace_view) fn observe(cx: &mut Context<FugueWorkspace>) {
    cx.observe_global::<Running>(|_, cx| cx.notify()).detach();
}
pub(in crate::workspace_view) fn pending(cx: &App) -> bool {
    cx.try_global::<Running>().is_some_and(|s| !s.0.is_empty())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::workspace_view) enum Kind {
    Offline,
    Rejoining,
    Restarted,
    Missing,
    Busy,
    Failed,
}
impl Kind {
    pub(in crate::workspace_view) fn labels(
        self,
    ) -> (&'static str, &'static str, Option<&'static str>) {
        let detail = "Open new shells in the original folders and layout.";
        match self {
            Self::Offline => ("Server offline", "Reconnecting…", Some("Retry")),
            Self::Rejoining => ("Session unavailable", "Reconnecting…", Some("Retry")),
            Self::Restarted => ("Fugue Server Restarted", detail, Some("Restore Session")),
            Self::Missing => ("Session unavailable", detail, Some("Restore Session")),
            Self::Busy => ("Restoring session…", "", None),
            Self::Failed => ("Could not restore session", detail, Some("Retry")),
        }
    }
}

#[derive(Default)]
pub(in crate::workspace_view) struct Notice {
    previous_pid: Option<u32>,
    dismissed: Option<(Uuid, Kind)>,
    failed: Option<Uuid>,
}

impl Notice {
    pub(in crate::workspace_view) fn disconnected(&mut self, info: Option<&ServerInfoSummary>) {
        self.previous_pid = info.map(|i| i.server_pid).filter(|id| *id != 0);
        self.dismissed = None;
        self.failed = None;
    }

    fn kind(&self, id: Uuid, current: Option<u32>, busy: bool) -> Option<Kind> {
        let kind = match current {
            None => Kind::Offline,
            Some(_) if busy => Kind::Busy,
            Some(_) if self.failed == Some(id) => Kind::Failed,
            Some(pid) if pid != 0 && self.previous_pid.is_some_and(|old| old != pid) => {
                Kind::Restarted
            }
            Some(_) => Kind::Missing,
        };
        (self.dismissed != Some((id, kind))).then_some(kind)
    }
}
impl FugueWorkspace {
    pub(in crate::workspace_view) fn recovery_kind(&self, cx: &App) -> Option<Kind> {
        let session = self.active_session().filter(|s| lost(s))?;
        if session.panes.values().all(|p| p.exit.finished()) {
            return None;
        }
        // Before the watcher consumes EOF, the old PID is not evidence of
        // a missing session. Wait for a reply from a live replacement.
        if self.local_server.as_ref().is_some_and(|client| !client.is_connected())
            || (self.local_server.is_none() && self.services.connecting())
        {
            return None;
        }
        if let Some(failures) = self.local_server.as_ref()
            .and_then(|c| self.structures.rejoin_failures(session.id, c))
        {
            return (failures >= 2 && self.recovery.dismissed != Some((session.id, Kind::Rejoining)))
                .then_some(Kind::Rejoining);
        }
        let busy = cx
            .try_global::<Running>()
            .is_some_and(|s| s.0.contains(&session.id));
        self.recovery.kind(
            session.id,
            self.local_server_info.as_ref().map(|i| i.server_pid),
            busy,
        )
    }

    // A dismissed notice should not turn a read-only screen into a dead end.
    // A key directed at the lost PTY is never queued for its replacement.
    pub(in crate::workspace_view) fn reveal_recovery(&mut self, cx: &mut Context<Self>) -> bool {
        if !self.active_session().is_some_and(lost) {
            return false;
        }
        if self
            .recovery
            .dismissed
            .is_some_and(|(id, _)| id == self.active_session)
        {
            self.recovery.dismissed = None;
            cx.notify();
        }
        true
    }

    pub(in crate::workspace_view) fn dismiss_recovery(&mut self, cx: &App) -> bool {
        let Some(kind) = self.recovery_kind(cx).filter(|k| *k != Kind::Busy) else {
            return false;
        };
        self.recovery.dismissed = Some((self.active_session, kind));
        true
    }

    pub(in crate::workspace_view) fn recover_session(&mut self, cx: &mut Context<Self>) {
        match self.recovery_kind(cx) {
            None | Some(Kind::Busy) => return,
            Some(Kind::Rejoining) => {
                self.structures.retry_rejoin(self.active_session);
                cx.notify();
                return;
            }
            Some(Kind::Offline) => {
                self.services.begin_connection();
                cx.notify();
                return;
            }
            _ => {}
        }
        let Some(client) = self.local_server.clone().filter(|c| c.is_connected()) else {
            return;
        };
        let Some(saved) = self
            .active_session()
            .and_then(Session::capture)
            .filter(Session::valid)
        else {
            self.recovery.failed = Some(self.active_session);
            cx.notify();
            return;
        };
        self.reopen_layout(saved, client, cx);
    }

    // The caller has just enumerated this connection. Check the whole
    // server before removing any surviving sessions from its map. A block
    // moved into another window must not be recreated under its old name.
    pub(in crate::workspace_view) fn restore_planned(
        &mut self, live: &HashMap<String, SessionSnapshot>, cx: &mut Context<Self>,
    ) {
        let (Some(info), Some(client)) = (&self.local_server_info, self.local_server.clone()) else {
            return;
        };
        if !cx.try_global::<Planned>().is_some_and(|p| p.applies(info, Instant::now())) {
            return;
        }
        let blocks = live.values().flat_map(|s| &s.windows).flat_map(|w| &w.blocks)
            .map(|b| b.block_id.as_str()).collect::<HashSet<_>>();
        let plan = cx.global_mut::<Planned>();
        let mut reopen = Vec::new();
        for old in self.sessions.iter().filter(|s| lost(s)) {
            let Some(id) = &old.server_session_id else { continue };
            let Some(saved) = plan.sessions.get(id) else { continue };
            if saved.layout.id != old.id || !old.client.as_ref()
                .is_some_and(|c| saved.source.ptr_eq(&Arc::downgrade(c)))
            {
                continue;
            }
            let saved = plan.sessions.remove(id).unwrap();
            if !live.contains_key(id) && !old.panes.values()
                .filter_map(|p| p.block_id.as_deref()).any(|block| blocks.contains(block))
            {
                reopen.push(saved.layout);
            }
        }
        for saved in reopen {
            self.reopen_layout(saved, client.clone(), cx);
        }
    }

    fn reopen_layout(&mut self, saved: Session, client: Arc<FugueClient>, cx: &mut Context<Self>) {
        let id = saved.id;
        let group = std::rc::Rc::downgrade(&self.mirrors);
        let mut running = cx.try_global::<Running>().cloned().unwrap_or_default();
        if !running.0.insert(id) {
            return;
        }
        cx.set_global(running);
        cx.spawn(async move |_, cx| {
            let source = client.clone();
            let result = cx
                .background_executor()
                .spawn(async move {
                    let mut session = saved.reopen(Some(&source))?;
                    let tabs = saved.map_tabs(&mut session, false);
                    for pane in session.panes.values() {
                        pane.alerts.restored();
                    }
                    Ok::<_, anyhow::Error>((session, tabs))
                })
                .await;
            let _ = cx.update(|cx| {
                let mut running = cx.global::<Running>().clone();
                running.0.remove(&id);
                cx.set_global(running);
                if let Err(error) = &result {
                    tracing::warn!("Could not restore session: {error}");
                }
                let Some(group) = group.upgrade() else { return };
                let peers = group
                    .borrow()
                    .iter()
                    .filter_map(|w| w.upgrade())
                    .collect::<Vec<_>>();
                for peer in peers {
                    peer.update(cx, |v, cx| {
                        if !v
                            .local_server
                            .as_ref()
                            .is_some_and(|c| Arc::ptr_eq(c, &client) && c.is_connected())
                        {
                            return;
                        }
                        let Some(old) = v.sessions.iter_mut().find(|s| s.id == id && lost(s))
                        else {
                            return;
                        };
                        let Ok((fresh, tabs)) = &result else {
                            v.recovery.failed = Some(id);
                            cx.notify();
                            return;
                        };
                        // Each mirror owns its own scroll position and selection.
                        let mut next = fresh.clone();
                        for pane in next.panes.values_mut() {
                            *pane = pane.mirror();
                        }
                        next.collapsed = old.collapsed;
                        if let Some(tab) = tabs.get(&old.selected_tab) {
                            next.selected_tab = *tab;
                        }
                        if v.active_session == id {
                            v.active_session = next.id;
                        }
                        *old = next;
                        v.recovery.failed = None;
                        v.recovery.dismissed = None;
                        v.tab_preview.clear();
                        cx.notify();
                    });
                }
            });
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn planned_restore_requires_an_accepted_restart_and_matching_endpoint() {
        let now = Instant::now();
        let plan = Planned {
            pid: 70, started: 145, dir: "state".into(), socket: "pipe".into(),
            expires: now + Duration::from_secs(45), accepted: Arc::new(AtomicBool::new(false)),
            sessions: HashMap::new(),
        };
        let mut info = ServerInfoSummary {
            server_pid: 71, started_at_ms: 200, runtime_dir: "state".into(),
            server_socket: "pipe".into(), ..Default::default()
        };
        assert!(!plan.applies(&info, now));
        let ticket = Restart { started: plan.started, accepted: plan.accepted.clone() };
        assert!(!ticket.matches(&serde_json::json!({"started_at_ms": 200})));
        ticket.accept();
        assert!(plan.applies(&info, now));
        ticket.cancel();
        assert!(!plan.applies(&info, now));
        ticket.accept();
        assert!(!plan.applies(&info, plan.expires));
        info.runtime_dir = "other".into();
        assert!(!plan.applies(&info, now));
        info.runtime_dir = "state".into();
        info.server_pid = 70;
        info.started_at_ms = 145;
        assert!(!plan.applies(&info, now));
    }

    #[test]
    fn dismissal_is_bound_to_session_and_phase() {
        let id = Uuid::new_v4();
        let n = Notice {
            previous_pid: Some(41),
            dismissed: Some((id, Kind::Offline)),
            ..Default::default()
        };
        assert_eq!(n.kind(id, None, false), None);
        assert_eq!(n.kind(Uuid::new_v4(), None, false), Some(Kind::Offline));
        assert_eq!(n.kind(id, Some(41), false), Some(Kind::Missing));
        assert_eq!(n.kind(id, Some(42), false), Some(Kind::Restarted));
        assert_eq!(n.kind(id, Some(0), false), Some(Kind::Missing));
    }

    #[test]
    fn retry_suppresses_duplicate_actions_until_finished() {
        let id = Uuid::new_v4();
        let n = Notice {
            failed: Some(id),
            ..Default::default()
        };
        assert_eq!(n.kind(id, Some(42), false), Some(Kind::Failed));
        assert_eq!(n.kind(id, Some(42), true).unwrap().labels().2, None);
        assert_eq!(n.kind(id, None, true), Some(Kind::Offline));
    }
}
