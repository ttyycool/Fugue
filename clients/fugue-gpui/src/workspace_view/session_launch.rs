//! Keep creation replies in their originating window. Mirrors share server
//! notifications, but choosing a session is local to the requesting window.
use super::*;
use std::collections::VecDeque;

pub(super) fn directory(session: &SessionModel) -> Option<String> {
    session
        .focused_pane()
        .map(|p| p.cwd.lock().unwrap().clone())
        .filter(|dir| !dir.is_empty())
        .or_else(|| (!session.cwd.is_empty()).then(|| session.cwd.clone()))
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Focus {
    session: Uuid,
    tab: Uuid,
    pane: Option<Uuid>,
}

impl Focus {
    fn capture(v: &FugueWorkspace) -> Option<Self> {
        let session = v.active_session()?;
        Some(Self {
            session: session.id,
            tab: session.selected_tab,
            pane: session.active_tab().map(|t| t.focused_pane),
        })
    }
}

// Only a request made from the foreground Remote Hosts page may raise
// its terminal. A reconnect or a late reply after Alt-Tab never does.
#[derive(Clone, Copy)]
pub(super) struct SettingsSource {
    window: gpui::WindowId,
    epoch: u64,
    focus: Option<Focus>,
}

impl SettingsSource {
    // The active pane can be identical after the user has left Settings
    // and started typing in the terminal. Check the requesting visit too.
    fn current(self, v: &FugueWorkspace) -> bool {
        v.settings_source().is_some_and(|source| {
            source.window == self.window && source.epoch == self.epoch
        }) && v.workspace_host.is_none()
            && v.close_prompt.is_none() && v.paste_prompt.is_none()
            && !v.imports.alert(true)
    }

    pub(super) fn unchanged(self, v: &FugueWorkspace) -> bool {
        self.current(v) && self.focus == Focus::capture(v)
    }

    pub(super) fn present(self, v: &FugueWorkspace, session: Uuid, cx: &mut Context<FugueWorkspace>) {
        let Some(settings) = v.settings_window.filter(|w| w.window_id() == self.window) else {
            return;
        };
        let owner = v.window_id;
        // A save may finish inside an update of the settings window. Wait
        // until its editor is detached before touching either window.
        cx.defer(move |cx| {
            if !settings.update(cx, |_, w, _| w.is_window_active()).unwrap_or(false) {
                return;
            }
            let Some(handle) = cx.windows().into_iter()
                .find(|w| w.window_id() == owner)
                .and_then(|w| w.downcast::<FugueWorkspace>()) else { return };
            let _ = handle.update(cx, |workspace, w, cx| {
                if !self.current(workspace)
                    || workspace.active_session != session
                    || !workspace.services.can_return_to_session()
                {
                    return;
                }
                workspace.focus_handle.focus(w);
                workspace.focus_navigation_target(w);
                hotkey::show(w, cx);
                cx.notify();
            });
        });
    }
}

// Keep the focus from the original click through both the connection
// and the create RPC. The user can change tabs during either wait.
#[derive(Clone, Copy)]
pub(super) struct Selection {
    pub(super) source: Option<SettingsSource>,
    focus: Option<Focus>,
}

impl Selection {
    pub(super) fn capture(v: &FugueWorkspace, source: Option<SettingsSource>) -> Self {
        Self {
            source,
            focus: source.map_or_else(|| Focus::capture(v), |s| s.focus),
        }
    }

    pub(super) fn unchanged(self, v: &FugueWorkspace) -> bool {
        self.source.map_or_else(
            || self.focus == Focus::capture(v),
            |source| source.unchanged(v),
        )
    }
}

struct Request {
    source: Option<SettingsSource>,
    name: Option<String>,
    cwd: Option<String>,
    focus: Option<Focus>,
    new_window: bool,
    ordinal: usize,
}

struct Flight {
    source: Option<SettingsSource>,
    client: Arc<FugueClient>,
    focus: Option<Focus>,
    new_window: bool,
    result: mpsc::Receiver<anyhow::Result<SessionModel>>,
    waiting: VecDeque<Request>,
    recover_empty_window: bool,
}

impl Flight {
    fn start(client: Arc<FugueClient>, request: Request, waiting: VecDeque<Request>) -> Self {
        let Request {
            source,
            name,
            cwd,
            focus,
            new_window,
            ordinal,
        } = request;
        let (tx, result) = mpsc::channel();
        let worker = client.clone();
        crate::remote::runtime().spawn_blocking(move || {
            let snapshot = match (&name, &cwd) {
                (Some(label), Some(path)) => {
                    session_switcher::create_on_server(&worker, label, path)
                }
                _ => worker.create_session(name.as_deref(), cwd.as_deref(), 100, 30),
            };
            let created = match snapshot {
                Ok(snap) => SessionModel::from_server_snapshot(&snap, worker),
                Err(_) if allows_direct_pty() && worker.host_id.is_none() && name.is_none() => {
                    SessionModel::new_local(format!("Session {ordinal}"), cwd)
                }
                Err(e) => Err(e),
            };
            let _ = tx.send(created);
        });
        Self {
            source,
            client,
            focus,
            new_window,
            result,
            waiting,
            recover_empty_window: false,
        }
    }

    fn current(&self, v: &FugueWorkspace) -> bool {
        let same = |other: &Arc<FugueClient>| Arc::ptr_eq(other, &self.client);
        match self.client.host_id {
            Some(host) => v
                .remote_hosts
                .iter()
                .any(|h| h.record.id == host && h.client.as_ref().is_some_and(same)),
            None => {
                v.local_server.as_ref().is_some_and(same)
                    || v.sessions
                        .iter()
                        .any(|s| s.client.as_ref().is_some_and(same))
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Pending {
    settings_epoch: u64,
    hosts: Vec<Flight>,
    // Preserve the originating window and selection across a cold start.
    local: VecDeque<Request>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) hold: bool,
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Pending {
    pub(super) fn idle(&self) -> bool {
        self.hosts.is_empty() && self.local.is_empty()
    }
}

impl FugueWorkspace {
    pub(super) fn invalidate_settings_return(&mut self) {
        self.session_launches.settings_epoch = self.session_launches.settings_epoch.wrapping_add(1);
    }

    pub(super) fn settings_source(&self) -> Option<SettingsSource> {
        if self.search.server_only || self.settings_page != SettingsTab::RemoteHosts {
            return None;
        }
        Some(SettingsSource {
            window: self.settings_window?.window_id(),
            epoch: self.session_launches.settings_epoch,
            focus: Focus::capture(self),
        })
    }

    pub(super) fn queue_session(
        &mut self,
        client: Arc<FugueClient>,
        name: Option<String>,
        cwd: Option<String>,
        new_window: bool,
        source: Option<SettingsSource>,
    ) {
        self.queue_session_from(client, name, cwd, new_window, Selection::capture(self, source));
    }

    pub(super) fn queue_session_from(
        &mut self,
        client: Arc<FugueClient>,
        name: Option<String>,
        cwd: Option<String>,
        new_window: bool,
        selection: Selection,
    ) {
        let request = Request {
            source: selection.source,
            name,
            cwd,
            focus: selection.focus,
            new_window,
            ordinal: self.sessions.len()
                + 1
                + self
                    .session_launches
                    .hosts
                    .iter()
                    .map(|j| 1 + j.waiting.len())
                    .sum::<usize>(),
        };
        self.enqueue(client, request);
    }

    fn enqueue(&mut self, client: Arc<FugueClient>, request: Request) {
        let hosts = &mut self.session_launches.hosts;
        if let Some(job) = hosts
            .iter_mut()
            .find(|job| Arc::ptr_eq(&job.client, &client))
        {
            job.waiting.push_back(request);
        } else {
            hosts.push(Flight::start(client, request, VecDeque::new()));
        }
    }

    pub(super) fn wait_for_local_session(&mut self, name: Option<String>, cwd: Option<String>, new_window: bool) {
        let request = Request {
            source: None,
            name,
            cwd,
            focus: Focus::capture(self),
            new_window,
            ordinal: self.sessions.len() + self.session_launches.local.len() + 1,
        };
        self.session_launches.local.push_back(request);
    }

    pub(super) fn needs_local_server(&self) -> bool {
        !self.session_launches.local.is_empty()
    }

    pub(super) fn local_start_failed(&mut self) {
        if self.needs_local_server() {
            self.session_launches.local.clear();
            self.server_launch_error();
        }
    }

    // Like AppDelegate.detachRemoteSessions, prefer a server-backed session
    // in the local home directory. Never inherit a remote working directory.
    pub(super) fn recover_after_remote_detach(&mut self) {
        if !self.sessions.is_empty() || self.search.server_only {
            return;
        }
        let Some(client) = self.local_server.clone().filter(|c| c.is_connected()) else {
            if allows_direct_pty() {
                self.open_direct_fallback();
            } else if !self.needs_local_server() {
                self.wait_for_local_session(None, None, false);
            }
            return;
        };
        // A local New Session may already be waiting for its reply. One
        // result is enough to repopulate the window, even if focus changed.
        if let Some(job) = self.session_launches.hosts.iter_mut()
            .find(|job| Arc::ptr_eq(&job.client, &client))
        {
            job.recover_empty_window = true;
            return;
        }
        let request = Request {
            source: None,
            name: None,
            cwd: dirs::home_dir().map(|p| p.to_string_lossy().into_owned()),
            focus: None,
            new_window: false,
            ordinal: 1,
        };
        let mut job = Flight::start(client, request, VecDeque::new());
        job.recover_empty_window = true;
        self.session_launches.hosts.push(job);
    }

    fn open_direct_fallback(&mut self) {
        if !allows_direct_pty() {
            self.server_launch_error();
            return;
        }
        match SessionModel::new_local("Local".into(), None) {
            Ok(session) => {
                self.active_session = session.id;
                self.sessions.push(session);
            }
            Err(error) => self.terminal_launch_error(error),
        }
    }

    pub(super) fn finish_session_launches(&mut self, cx: &mut Context<Self>) -> bool {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.session_launches.hold {
            return false;
        }
        let mut changed = false;
        if self.needs_local_server() {
            if let Some(client) = self.local_server.clone().filter(|c| c.is_connected()) {
                while let Some(request) = self.session_launches.local.pop_front() {
                    self.enqueue(client.clone(), request);
                }
                changed = true;
            }
        }
        for index in (0..self.session_launches.hosts.len()).rev() {
            let result = match self.session_launches.hosts[index].result.try_recv() {
                Ok(result) => result,
                Err(mpsc::TryRecvError::Empty) => continue,
                Err(_) => Err(anyhow::anyhow!("Session launch interrupted")),
            };
            let mut job = self.session_launches.hosts.swap_remove(index);
            // A quick reconnect can list the same UUID before the local
            // response. Only an explicit new selection takes precedence.
            let recovering = job.recover_empty_window
                && !self.sessions.iter().any(|s| s.id == self.active_session);
            let current = job.current(self);
            if !current && !recovering {
                continue;
            }
            let select = recovering || (Focus::capture(self) == job.focus
                && job.source.is_none_or(|source| source.current(self)
                    && self.services.can_return_to_session()));
            match result {
                Ok(session) if session.client.is_none() || current && job.client.is_connected() => {
                    let previous = self.focused_pane().map(|pane| pane.id);
                    let id = self.insert_created_session(session);
                    if job.new_window && !recovering {
                        let owner = self.window_id;
                        cx.defer(move |cx| {
                            if let Some(handle) = cx
                                .windows()
                                .into_iter()
                                .find(|w| w.window_id() == owner)
                                .and_then(|w| w.downcast::<FugueWorkspace>())
                            {
                                let _ = handle.update(cx, |v, w, cx| v.present_session(id, w, cx));
                            }
                        });
                    } else if select {
                        self.active_session = id;
                        self.follow_pane_change(previous);
                        self.tab_preview.clear();
                        if let Some(source) = job.source.filter(|_| !recovering) {
                            source.present(self, id, cx);
                        }
                        let after = Focus::capture(self);
                        for next in &mut job.waiting {
                            if next.focus == job.focus {
                                next.focus = after;
                            }
                        }
                    }
                }
                // A replaced pipe, failed snapshot or interrupted worker must
                // not strand a remote-only window without a terminal.
                _ if recovering && self.sessions.is_empty() => self.open_direct_fallback(),
                _ if recovering => self.active_session = self.sessions[0].id,
                Err(_) if select && job.client.host_id.is_some() => {
                    self.status_toast = Some((
                        self.tr("Could not create a remote session.").into(),
                        std::time::Instant::now(),
                    ));
                }
                Err(e) if select => self.terminal_launch_error(e),
                _ => {}
            }
            if let Some(next) = job
                .waiting
                .pop_front()
                .filter(|_| current && job.client.is_connected())
            {
                self.session_launches
                    .hosts
                    .push(Flight::start(job.client, next, job.waiting));
            }
            changed = true;
        }
        changed
    }

    // A session.created broadcast may already have attached the terminal.
    // Retain its scrollback, focus and subscription, and count it only once.
    fn insert_created_session(&mut self, created: SessionModel) -> Uuid {
        let host = created.remote_host_id;
        if let Some(existing) = self.sessions.iter().find(|s| {
            s.remote_host_id == host
                && created.server_session_id.is_some()
                && s.server_session_id == created.server_session_id
        }) {
            return existing.id;
        }
        let id = created.id;
        let slot = self
            .sessions
            .iter()
            .rposition(|s| s.remote_host_id == host)
            .map_or(self.sessions.len(), |i| i + 1);
        self.sessions.insert(slot, created);
        if let Some(host) = host {
            if let Some(RemoteHostRuntime {
                status: RemoteHostStatus::Connected(info),
                ..
            }) = self.remote_hosts.iter_mut().find(|h| h.record.id == host)
            {
                info.session_count = info.session_count.saturating_add(1);
            }
            self.sync_host_labels();
        }
        id
    }
}
