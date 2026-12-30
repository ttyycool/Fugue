//! A pending tab belongs to a host and session, but has no PTY. Send one
//! agent.launch request, then wait for the corresponding workspace notification.
use super::*;
mod hero;
mod rejection;
mod models;
mod session;
mod tile;
use crate::remote::FugueClient;
use serde_json::{json, Value};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Preset {
    id: &'static str,
    title: &'static str,
}
const fn preset(id: &'static str, title: &'static str) -> Preset {
    Preset { id, title }
}
const PRESETS: [Preset; 5] = [
    preset("claude", "Claude Code"),
    preset("codex", "Codex"),
    preset("traex", "TRAE (traex)"),
    preset("agy", "Antigravity (agy)"),
    preset("cursor", "Cursor (cursor-agent)"),
];
impl Preset {
    fn executable(self) -> &'static str {
        if self.id == "cursor" {
            "cursor-agent"
        } else {
            self.id
        }
    }
    fn icon(self) -> usize {
        crate::program::program(self.executable())
    }
}
fn installed(data: &Value) -> Option<Vec<Preset>> {
    let agents = data.get("agents")?.as_array()?;
    Some(
        PRESETS
            .into_iter()
            .filter(|p| {
                agents
                    .iter()
                    .any(|a| a["installed"] == true && a["id"] == p.id)
            })
            .collect(),
    )
}
fn request(agent: Preset, session: Option<&str>, cwd: &str, prompt: &str) -> Value {
    let target = session.map_or(
        json!("new_session"),
        |id| json!({"kind":"new_window","session_id":id}),
    );
    let mut params = json!({"target":target,"agent":agent.id,"focus":false});
    if !cwd.trim().is_empty() {
        params["cwd"] = json!(cwd);
        params["require_cwd"] = json!(true);
    }
    if !prompt.trim().is_empty() {
        params["prompt"] = json!(prompt.trim());
    }
    if matches!(agent.id, "codex" | "traex") {
        params["skip_update_check"] = json!(true);
    }
    params
}

// Same-window handoffs build a plain request. Only an unsent session
// should supply a new label to agent.launch.
fn draft_request(
    agent: Preset,
    session: Option<&str>,
    group: &str,
    cwd: &str,
    prompt: &str,
) -> Value {
    let mut params = request(agent, session, cwd, prompt);
    if session.is_none() && !group.trim().is_empty() {
        params["session_label"] = json!(group);
    }
    params
}
struct Created {
    session: String,
    window: String,
    block: Option<String>,
    since: Instant,
}
impl Created {
    fn read(reply: &Value) -> Option<Self> {
        let field = |key: &str| {
            reply
                .get(key)?
                .as_str()
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
        };
        Some(Self {
            session: field("session_id")?,
            window: field("window_id")?,
            block: field("block_id"),
            since: Instant::now(),
        })
    }
}
#[derive(Default)]
pub(super) struct Pending {
    quota_tick: Option<(Weak<FugueClient>, bool, u64, i64)>,
    pub(super) switches: models::handoff::Switches,
    tabs: Vec<Tab>,
    pub(super) launches: std::collections::HashMap<Key, (Instant, Message)>,
    running: std::collections::HashMap<Key, models::live::Live>,
    pub picker: Option<models::Picker>,
    permission: models::permissions::Control,
    pub anchor: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    pub edit: Option<composer::Draft>,
    blink: settings_line::CaretTimer,
    folders: hero::Folders,
    checking: Option<Uuid>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    delay_check: Option<tokio::sync::oneshot::Receiver<()>>,
}
#[derive(Clone)]
enum Catalog {
    Loading,
    Offline,
    Ready(Vec<Preset>),
}
enum Status {
    Ready,
    Starting,
    Waiting(Created),
    Failed,
    Rejected(rejection::Failure),
    Unknown,
}
pub(super) struct Tab {
    row: Row,
    pub(super) initial_draft: bool,
    custom_title: Option<String>,
    client: Weak<FugueClient>,
    session: Option<String>,
    pub(super) host_name: Option<String>,
    selected: Preset,
    options: models::Options,
    catalog: Catalog,
    status: Status,
}
impl Tab {
    pub(super) fn busy(&self) -> bool {
        matches!(self.status, Status::Starting | Status::Waiting(_))
    }
    pub(super) fn cli(&self) -> &'static str {
        self.selected.id
    }
    pub(super) fn name(&self) -> &'static str {
        self.selected.title
    }
    pub(super) fn can_send(&self) -> bool {
        matches!(self.status, Status::Ready | Status::Failed | Status::Rejected(_))
            && (!self.options.on_command() || !self.commands_changed())
            && matches!(&self.catalog,Catalog::Ready(agents) if self.options.launchable(self.selected, agents))
    }
    fn target(&self) -> Option<Arc<FugueClient>> {
        self.client
            .upgrade()
            .filter(|c| c.host_id == self.row.key.host && c.is_connected())
    }
}
fn draft_title(zh: bool, initial: bool) -> &'static str {
    match (zh, initial) {
        (true, true) => "新建对话",
        (false, true) => "New conversation",
        (true, false) => "新建 Agent",
        (false, false) => "New Agent",
    }
}
impl Pending {
    pub(super) fn contains(&self, key: Key) -> bool {
        self.tab(key).is_some()
    }
    fn tab_mut(&mut self, key: Key) -> Option<&mut Tab> {
        self.tabs.iter_mut().find(|t| t.row.key == key)
    }
    pub(super) fn tab(&self, key: Key) -> Option<&Tab> {
        self.tabs.iter().find(|t| t.row.key == key)
    }
    pub(super) fn cancel_check(&mut self) {
        self.checking = None;
    }
    // A late reply must not consume a newer send, even if the reader
    // leaves and then returns to the same draft while the RPC is in flight.
    fn finish_check(&mut self, ticket: Uuid) -> bool {
        if self.checking != Some(ticket) {
            return false;
        }
        self.cancel_check();
        true
    }
    pub(super) fn end_edit(&mut self) {
        self.cancel_check();
        self.folders.close();
        self.edit = None;
        self.blink.stop();
    }
}
impl Agents {
    pub(super) fn workspace_window(&self, cx: &App) -> Option<WindowHandle<FugueWorkspace>> {
        let id = self.owner.upgrade().map(|owner| owner.read(cx).window_id);
        self.current()
            .map(|r| r.window)
            .filter(|w| w.read(cx).is_ok())
            .or_else(|| {
                cx.windows()
                    .into_iter()
                    .filter_map(|w| w.downcast::<FugueWorkspace>())
                    .min_by_key(|w| Some(w.window_id()) != id)
            })
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn draft_has_client(&self, client: &Arc<FugueClient>) -> bool {
        self.pending_tab().and_then(Tab::target).is_some_and(|c| Arc::ptr_eq(&c,client))
    }
    pub(super) fn pending_tab(&self) -> Option<&Tab> {
        self.pending.tab(self.selection?)
    }
    pub(super) fn create_pending(
        &mut self,
        new_session: bool,
        source: Option<Key>,
        cx: &mut Context<Self>,
    ) {
        self.create_pending_for(new_session, source, None, cx);
    }

    pub(super) fn create_pending_for(
        &mut self,
        new_session: bool,
        source: Option<Key>,
        destination: Option<(Option<Uuid>, String)>,
        cx: &mut Context<Self>,
    ) {
        // A host can be connected without having any sessions. Never inherit
        // a directory or a client from the active row on a different host.
        let eligible = |r: &&Row| destination.as_ref().is_none_or(|(host, _)| *host == r.key.host);
        let from = source
            .or(self.selection)
            .and_then(|key| self.rows.iter().find(|r| r.key == key).filter(eligible))
            .or_else(|| self.rows.iter().find(eligible));
        let Some(window) = from.map(|r| r.window).or_else(|| self.workspace_window(cx)) else {
            return;
        };
        let Ok(view) = window.read(cx) else { return };
        let previous = from.and_then(|r| self.pending.tab(r.key));
        let host = destination.as_ref().map(|(id, _)| *id)
            .unwrap_or_else(|| from.and_then(|r| r.key.host));
        let session = from.and_then(|r| {
            view.sessions
                .iter()
                .find(|s| s.id == r.session && s.remote_host_id == host)
        });
        let client = session
            .and_then(|s| s.client.clone())
            .or_else(|| previous.and_then(Tab::target))
            .or_else(|| {
                if host.is_none() {
                    view.local_server.clone()
                } else {
                    view.sessions
                        .iter()
                        .find(|s| s.remote_host_id == host)?
                        .client
                        .clone()
                }
            })
            .filter(|c| c.host_id == host);
        let name = session
            .and_then(|s| s.remote_host_name.clone())
            .or_else(|| previous.and_then(|t| t.host_name.clone()))
            .or_else(|| destination.as_ref().filter(|(id, _)| id.is_some()).map(|(_, name)| name.clone()));
        let selected = previous
            .map(|t| t.selected)
            .or_else(|| from.and_then(|r| PRESETS.into_iter().find(|a| a.icon() == r.icon)))
            .unwrap_or(PRESETS[1]);
        let key = Key {
            host,
            pane: Uuid::new_v4(),
        };
        let zh = self.language.is_chinese();
        let directory = previous
            .map(|t| t.row.directory.clone())
            .or_else(|| from?.pane.upgrade()?.cwd.lock().ok().map(|s| s.clone()))
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                session
                    .map(|s| s.cwd.clone())
                    .filter(|s| !s.trim().is_empty())
            })
            .or_else(|| hero::home(host))
            .unwrap_or_default();
        let fresh = new_session || from.is_none();
        let session_id = if fresh {
            Uuid::new_v4()
        } else {
            from.unwrap().session
        };
        let existing = if fresh {
            None
        } else {
            previous
                .and_then(|t| t.session.clone())
                .or_else(|| session.and_then(|s| s.server_session_id.clone()))
        };
        let initial_draft = from.is_none() && destination.is_none();
        let group = if fresh {
            self.next_session_name(host, cx)
        } else {
            from.unwrap().group.clone()
        };
        let row = Row {
            key,
            split: None,
            session_dir: None,
            session: session_id,
            tab: key.pane,
            window,
            pane: Weak::new(),
            session_name: group.clone(),
            group,
            title: draft_title(zh, initial_draft).into(),
            directory,
            icon: selected.icon(),
            phase: None,
            details: Default::default(),
        };
        self.pending.tabs.push(Tab {
            initial_draft,
            custom_title: None,
            row,
            client: client.as_ref().map(Arc::downgrade).unwrap_or_default(),
            session: existing,
            host_name: name,
            selected,
            options: Default::default(),
            catalog: Catalog::Offline,
            status: Status::Ready,
        });
        self.sync(cx);
        self.select(Some(key), cx);
        self.show_selection(cx);
        self.composer.focused = true;
        self.load_presets(key, cx);
        cx.notify();
    }
    fn load_presets(&mut self, key: Key, cx: &mut Context<Self>) {
        let Some(tab) = self.pending.tab_mut(key) else {
            return;
        };
        // A reconnect replaces the client. Retry on the same host only.
        if tab.target().is_none() {
            let host = tab.row.key.host;
            if let Ok(view) = tab.row.window.read(cx) {
                let client = if host.is_none() {
                    view.local_server.as_ref()
                } else {
                    view.sessions
                        .iter()
                        .filter(|s| s.remote_host_id == host)
                        .filter_map(|s| s.client.as_ref())
                        .find(|c| c.host_id == host && c.is_connected())
                        .or_else(|| {
                            view.remote_hosts
                                .iter()
                                .find(|h| Some(h.record.id) == host)?
                                .client
                                .as_ref()
                                .filter(|c| c.host_id == host && c.is_connected())
                        })
                };
                if let Some(client) = client.filter(|c| c.host_id == host) {
                    tab.client = Arc::downgrade(client);
                }
            }
        }
        let Some(client) = tab.target() else {
            tab.catalog = Catalog::Offline;
            cx.notify();
            return;
        };
        tab.catalog = Catalog::Loading;
        cx.notify();
        let worker = crate::remote::runtime().spawn(async move {
            let data = client
                .call_rpc_async("agent.catalog", json!({"models":false}))
                .await
                .ok()?;
            Some((installed(&data)?, models::permissions::Launch::read(&data)))
        });
        cx.spawn(async move |weak, cx| {
            let agents = worker.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                let Some(t) = v.pending.tab_mut(key) else {
                    return;
                };
                t.catalog = if let Some((items, permissions)) = agents {
                    t.options.permissions = permissions;
                    if !t.options.on_command() && !items.contains(&t.selected) {
                        if let Some(first) = items.first() {
                            t.selected = *first;
                            t.row.icon = first.icon();
                        }
                    }
                    Catalog::Ready(items)
                } else {
                    Catalog::Offline
                };
                v.refresh_commands(key, cx);
                v.refresh_models(key, false, cx);
                v.sync(cx);
                cx.notify();
            });
        })
        .detach();
    }
    pub(super) fn close_current_pending(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.selection else { return };
        self.close_pending(key, cx);
    }
    pub(super) fn close_pending(&mut self, key: Key, cx: &mut Context<Self>) {
        let Some(tab) = self.pending.tab(key) else {
            return;
        };
        if matches!(tab.status, Status::Starting)
            || (tab.busy() && tab.session.is_none() && self.pending.tabs.iter().any(|s|
                s.row.key != key && s.row.key.host == key.host && s.row.session == tab.row.session))
        {
            // Keep the launch reply until any remaining tabs have inherited its session.
            return;
        }
        let id = tab.row.session;
        self.pending.tabs.retain(|t| t.row.key != key);
        self.composer.forget(key);
        if self.selection == Some(key) {
            let next = self
                .pending
                .tabs
                .iter()
                .min_by_key(|t| t.row.session != id || t.row.key.host != key.host)
                .map(|t| t.row.key)
                .or_else(|| {
                    self.rows
                        .iter()
                        .find(|r| r.key != key && r.key.host == key.host && r.session == id)
                        .map(|r| r.key)
                });
            if next.is_some() {
                self.select(next, cx);
            }
        }
        self.sync(cx);
        cx.notify();
    }
    fn mark_starting(&mut self, key: Key, prompt: &str, cx: &mut Context<Self>) {
        self.pending.tab_mut(key).unwrap().status = Status::Starting;
        if let Some(message) = self.composer.launch_message(prompt.trim()) {
            self.pending.launches.insert(key, (Instant::now(), message));
            self.sync_launch();
        }
        self.pending.end_edit();
        self.composer.set_busy(key, true);
        self.composer.blur();
        cx.notify();
    }
    fn recover_launch(&mut self, key: Key) {
        self.composer.set_busy(key, false);
        self.pending.launches.remove(&key);
        if self.selection == Some(key) {
            self.refresh_prompts(Some(Vec::new()));
            self.composer.focused = true;
        }
    }
    pub(super) fn start_pending(&mut self, cx: &mut Context<Self>) {
        self.send_pending(None, cx);
    }
    fn send_pending(&mut self, checked: Option<String>, cx: &mut Context<Self>) {
        if self.pending.checking.is_some() {
            return;
        }
        let Some(tab) = self.pending_tab() else {
            return;
        };
        if !tab.can_send() || self.pending.edit.is_some() || self.pending.folders.has_problem() {
            return;
        }
        // Two drafts in a not-yet-created session must not each allocate
        // a different server session while waiting for the first reply.
        if tab.session.is_none() && self.pending.group_busy(&tab.row) {
            return;
        }
        let key = tab.row.key;
        let agent = tab.selected;
        let Some(client) = tab.target() else {
            self.load_presets(key, cx);
            return;
        };
        let Some(prompt) = self.composer.pending_input() else {
            return;
        };
        if prompt.trim().is_empty() {
            return;
        }
        // Keep the editor and its contents visible while the target host
        // resolves the path. No launch message or PTY exists at this point.
        if checked.is_none()
            && client.supports_host_folders()
            && !tab.row.directory.trim().is_empty()
        {
            let cwd = tab.row.directory.clone();
            let ticket = Uuid::new_v4();
            self.pending.checking = Some(ticket);
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            let hold = self.pending.delay_check.take();
            let path = cwd.clone();
            let peer = client.clone();
            let worker = crate::remote::runtime()
                .spawn(async move { hero::check_directory(&peer, &path).await });
            cx.spawn(async move |weak, cx| {
                let result = worker.await;
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                if let Some(hold) = hold {
                    let _ = hold.await;
                }
                let _ = weak.update(cx, |v, cx| {
                    if !v.pending.finish_check(ticket) {
                        return;
                    }
                    cx.notify();
                    let Some(t) = v.pending_tab().filter(|t| {
                        t.row.key == key && t.row.directory == cwd && t.selected == agent
                    }) else {
                        return;
                    };
                    if v.composer.pending_input().as_deref() != Some(&prompt) {
                        return;
                    }
                    if !t.target().is_some_and(|c| Arc::ptr_eq(&c, &client)) {
                        v.load_presets(key, cx);
                        return;
                    }
                    match result {
                        Ok(Ok(path)) => v.send_pending(Some(path), cx),
                        Ok(Err(issue)) => v.present_problem(issue, cx),
                        Err(_) => v.pending.tab_mut(key).unwrap().status = Status::Failed,
                    }
                });
            })
            .detach();
            return;
        }
        let images = self.composer.pending_images();
        let mut params = draft_request(
            agent,
            tab.session.as_deref(),
            &tab.row.group,
            checked.as_deref().unwrap_or(&tab.row.directory),
            &prompt,
        );
        tab.options.apply(agent, &mut params);
        if let Some(label) = &tab.custom_title {
            params["label"] = serde_json::json!(label);
        }
        let command_revision = tab.options.on_command().then(|| client.command_revision());
        let command_name = tab.options.command_name();
        let window = tab.row.window;
        self.mark_starting(key, &prompt, cx);
        let connection = client.clone();
        let worker = crate::remote::runtime().spawn(async move {
            if !prompt.trim().is_empty() {
                let feature = format!("agent_launch.{}_prompt.v1", agent.id);
                if !connection
                    .settings_features()
                    .await
                    .is_ok_and(|f| f.contains(&feature))
                {
                    return Status::Failed;
                }
            }
            if !crate::remote::runtime()
                .spawn_blocking(move || images.prepare(false))
                .await
                .unwrap_or(false)
            {
                return Status::Failed;
            }
            if command_revision.is_some_and(|revision| revision != connection.command_revision()) {
                return Status::Failed;
            }
            match connection.call_rpc_async("agent.launch", params).await {
                Ok(reply) => Created::read(&reply).map_or(Status::Unknown, Status::Waiting),
                Err(error) => rejection::status(command_name, &error.to_string()),
            }
        });
        cx.spawn(async move |weak, cx| {
            let state = worker.await.unwrap_or(Status::Unknown);
            let _ = weak.update(cx, |v, cx| {
                if let Status::Waiting(created) = &state {
                    v.launches.remember(key.host, &created.window, created.block.as_deref());
                    let _ = window.update(cx, |owner, _, cx| {
                        if owner.sessions.iter().any(|s| {
                            s.remote_host_id == client.host_id
                                && s.server_session_id.as_deref() == Some(created.session.as_str())
                        }) {
                            owner
                                .structures
                                .reattach(&client, &created.session, &owner.sessions);
                        } else {
                            owner.structures.discover(
                                &client,
                                created.session.clone(),
                                &owner.sessions,
                            );
                        }
                        cx.notify();
                    });
                } else {
                    v.recover_launch(key);
                }
                if let Some(t) = v.pending.tab_mut(key) {
                    t.status = state;
                }
                v.sync(cx);
                cx.notify();
            });
        })
        .detach();
    }

    // A server broadcast may land before the RPC reply. Match both identifiers
    // on the right host and never take focus back after the user switched away.
    pub(super) fn rename_pending(&mut self, key: Key, title: String, cx: &mut Context<Self>) {
        let Some(tab) = self.pending.tab_mut(key) else {
            return;
        };
        if tab.initial_draft || tab.busy() {
            return;
        }
        tab.custom_title = (!matches!(title.as_str(), "新建 Agent" | "New Agent")).then_some(title);
        self.sync(cx);
    }

    pub(super) fn merge_pending(&mut self, rows: &mut Vec<Row>, cx: &App) -> Option<Key> {
        let mut follow = None;
        let mut completed = Vec::new();
        for t in &self.pending.tabs {
            let Status::Waiting(created) = &t.status else {
                continue;
            };
            let found = rows.iter().find(|r| {
                if r.key.host != t.row.key.host {
                    return false;
                }
                let Some(session) = r
                    .window
                    .read(cx)
                    .ok()
                    .and_then(|v| v.sessions.iter().find(|s| s.id == r.session))
                else {
                    return false;
                };
                session.server_session_id.as_deref() == Some(created.session.as_str())
                    && session.tabs.iter().any(|tab| {
                        tab.id == r.tab
                            && tab.server_window_id.as_deref() == Some(created.window.as_str())
                    })
                    && created.block.as_ref().is_none_or(|id| {
                        r.pane
                            .upgrade()
                            .is_some_and(|p| p.block_id.as_ref() == Some(id))
                    })
            });
            if let Some(row) = found {
                completed.push((
                    t.row.key,
                    t.row.session,
                    created.session.clone(),
                    row.clone(),
                ));
            }
        }
        for (key, id, sid, row) in completed {
            self.pending.tabs.retain(|t| t.row.key != key);
            if let Some(launch) = self.pending.launches.remove(&key) {
                self.pending.launches.insert(row.key, launch);
            }
            self.composer.forget(key);
            if self.selection == Some(key) {
                follow = Some(row.key);
            }
            for sibling in self
                .pending
                .tabs
                .iter_mut()
                .filter(|t| t.row.session == id && t.row.key.host == key.host)
            {
                sibling.row.window = row.window;
                sibling.row.session = row.session;
                sibling.row.group = row.group.clone();
                sibling.session = Some(sid.clone());
            }
        }
        let zh = self.language.is_chinese();
        for tab in &mut self.pending.tabs {
            let title = tab
                .custom_title
                .as_deref()
                .unwrap_or_else(|| draft_title(zh, tab.initial_draft));
            if tab.row.title != title {
                tab.row.title = title.into();
            }
            if let Some(other) = rows.iter().find(|r| {
                r.session == tab.row.session
                    && r.key.host == tab.row.key.host
                    && r.pane.strong_count() > 0
            }) {
                tab.row.window = other.window;
                tab.row.group = other.group.clone();
            }
            rows.push(tab.row.clone());
        }
        self.pending
            .launches
            .retain(|key, _| rows.iter().any(|r| r.key == *key));
        follow
    }
    fn edit_directory(&mut self, cx: &mut Context<Self>) {
        let Some(tab) = self.pending_tab() else {
            return;
        };
        if tab.busy() {
            return;
        }
        let key = tab.row.key;
        if key.host.is_some() {
            self.show_directory(false, cx);
            return;
        }
        let files = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: None,
        });
        cx.spawn(async move |weak, cx| {
            if let Ok(Ok(Some(paths))) = files.await {
                if let Some(path) = paths.first().and_then(|p| p.to_str()) {
                    let _ = weak.update(cx, |v, cx| {
                        if let Some(t) = v.pending.tab_mut(key).filter(|t| !t.busy()) {
                            t.row.directory = path.to_owned();
                            v.sync(cx);
                            cx.notify();
                        }
                    });
                }
            }
        })
        .detach();
    }
    pub(super) fn directory_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.folder_key(e, cx) {
            return true;
        }
        if self.pending.edit.is_none() {
            return false;
        }
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let d = self.pending.edit.as_mut().unwrap();
        if d.line.composition_id().is_some() {
            return true;
        }
        if !self.sheet_key(e, cx) {
            let d = self.pending.edit.as_mut().unwrap();
            if d.line.key(&mut d.text, &e.keystroke, false, cx).is_none() {
                return true;
            }
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
    pub(super) fn directory_blink(&mut self, w: &Window, cx: &mut Context<Self>) {
        let next = if w.is_window_active() {
            self.pending
                .edit
                .as_ref()
                .and_then(|d| d.line.caret_phase().1)
        } else {
            None
        };
        self.pending.blink.schedule(next, cx);
    }
    fn directory_bar(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        let mut bar = div()
            .flex()
            .items_center()
            .px(px(11.))
            .h(px(36.))
            .w_full()
            .rounded(px(8.))
            .bg(p.card())
            .border(px(1.5))
            .border_color(p.accent())
            .text_size(px(12.5))
            .text_color(p.ink)
            .font_family("Consolas");
        if let Some(d) = &self.pending.edit {
            let target = cx.entity();
            let focus = self.focus.clone();
            let field = div()
                .relative()
                .flex_1()
                .min_w_0()
                .h(px(20.))
                .cursor_text()
                .child(d.line.field(
                    &d.text,
                    "~/workspace/project",
                    true,
                    false,
                    false,
                    12.5,
                    p.editor_theme(self.theme),
                ))
                .child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |b, _, w, cx| {
                            w.handle_input(&focus, ElementInputHandler::new(b, target), cx)
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, e: &MouseDownEvent, w, cx| {
                        v.focus.focus(w);
                        if let Some(d) = &mut v.pending.edit {
                            d.line.down(&d.text, e);
                            cx.notify();
                        }
                    }),
                );
            bar = bar.child(field);
        }
        bar.into_any_element()
    }
    fn draft_status(&self, tab: &Tab, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let mut body = div().min_w_0().truncate();
        let message = match (&tab.status, &tab.catalog) {
            (Status::Unknown, _) => {
                if zh {
                    "启动结果未确认，请先在 Fugue 中检查标签。"
                } else {
                    "Launch unconfirmed. Check Fugue before trying again."
                }
            }
            (Status::Failed, _) => {
                if zh {
                    "无法确认主机支持首条消息，请检查服务端版本和连接。"
                } else {
                    "Check the connection and server support for an initial prompt."
                }
            }
            (Status::Waiting(created), _) if created.since.elapsed().as_secs() >= 10 => {
                if zh {
                    "已启动，正在等待终端同步…"
                } else {
                    "Started. Waiting for the terminal to sync…"
                }
            }
            (Status::Starting | Status::Waiting(_), _) => "",
            (_, Catalog::Loading) => {
                if zh {
                    "正在读取 Agent 列表…"
                } else {
                    "Finding agents…"
                }
            }
            (_, Catalog::Ready(agents)) if tab.options.on_command()
                && !tab.options.launchable(tab.selected, agents) => {
                if zh {
                    "请重新选择登记命令和模型。"
                } else {
                    "Select the registered command and model again."
                }
            }
            (_, Catalog::Ready(agents)) if agents.is_empty() && !tab.options.has_commands() => {
                if zh {
                    "未检测到已安装的 Agent"
                } else {
                    "No installed agents found"
                }
            }
            (_, Catalog::Offline) => {
                if zh {
                    "无法读取主机的 Agent 列表"
                } else {
                    "Could not load agents from this host"
                }
            }
            _ => "",
        };
        if !message.is_empty() {
            let key = tab.row.key;
            body = body.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .text_color(p.muted)
                    .text_size(px(12.))
                    .child(message)
                    .when(
                        matches!(&tab.catalog, Catalog::Offline)
                            || matches!(&tab.catalog,Catalog::Ready(items) if items.is_empty()),
                        |b| {
                            b.child(
                                div()
                                    .id("catalog-retry")
                                    .text_color(p.accent())
                                    .child(if zh { "重试" } else { "Retry" })
                                    .on_click(
                                        cx.listener(move |v, _, _, cx| v.load_presets(key, cx)),
                                    ),
                            )
                        },
                    ),
            );
        }
        body.into_any_element()
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn session_drafts(&self) -> Vec<(Uuid,String,String,Option<String>)> {
        self.pending.tabs.iter().map(|t|(t.row.session, t.row.group.clone(), t.row.title.clone(), t.session.clone())).collect()
    }
    pub(in crate::workspace_view) fn draft_launch_ready(&self) -> bool {
        self.pending_tab().is_some_and(|t|t.cli()=="claude" && t.can_send() && t.target().is_some())
    }
    pub(in crate::workspace_view) fn drop_test_tab(&mut self, remote: bool, cx: &mut Context<Self>) {
        if remote || self.pending_tab().is_none() {
            self.create_pending(true, None, cx);
        }
        self.sample_catalog(cx);
        if remote {
            let old = self.selection.unwrap();
            let t = self.pending.tab_mut(old).unwrap();
            let key = Key { host: Some(Uuid::new_v4()), pane: Uuid::new_v4() };
            t.row.key = key;
            t.row.tab = key.pane;
            t.host_name = Some("Studio".into());
            self.composer.move_pending(old, key);
            self.selection = Some(key);
            self.sync(cx);
            cx.notify();
        }
    }

    pub(in crate::workspace_view) fn delay_folder_reply(
        &mut self,
    ) -> tokio::sync::oneshot::Sender<()> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        assert!(self.pending.delay_check.replace(rx).is_none());
        tx
    }
    pub(in crate::workspace_view) fn folder_ticket(&self) -> Option<Uuid> {
        self.pending.checking
    }
    pub(in crate::workspace_view) fn sample_launch(
        &mut self,
        starting: bool,
        cx: &mut Context<Self>,
    ) {
        let key = self.selection.unwrap();
        assert_eq!(
            self.current().unwrap().title,
            draft_title(self.language.is_chinese(), self.pending_tab().unwrap().initial_draft)
        );
        if starting {
            let prompt = self.composer.pending_input().unwrap();
            self.mark_starting(key, &prompt, cx);
        } else {
            self.recover_launch(key);
            self.pending.tab_mut(key).unwrap().status = Status::Failed;
            cx.notify();
        }
    }
    // A deterministic agent catalog, with no live launch target. Do not
    // probe the developer's own CLI installations during a visual run.
    pub(in crate::workspace_view) fn sample_catalog(&mut self, cx: &mut Context<Self>) {
        let t = self.pending.tab_mut(self.selection.unwrap()).unwrap();
        assert!(t.client.upgrade().is_none());
        self.sample_pending_catalog(cx);
    }
    pub(in crate::workspace_view) fn sample_pending_catalog(&mut self, cx: &mut Context<Self>) {
        let t = self.pending.tab_mut(self.selection.unwrap()).unwrap();
        t.selected = PRESETS[1];
        t.row.icon = t.selected.icon();
        t.catalog = Catalog::Ready(PRESETS.to_vec());
        t.options.replace(models::sample(), t.selected);
        t.options.permissions = models::permissions::Launch::sample();
        t.row.directory = "~/Meridian".to_owned();
        self.sync(cx);
        cx.notify();
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stale_directory_check_never_consumes_another_send() {
        let mut pending = Pending::default();
        let old = Uuid::new_v4();
        pending.checking = Some(old);
        pending.end_edit();
        assert!(!pending.finish_check(old));
        let current = Uuid::new_v4();
        pending.checking = Some(current);
        assert!(!pending.finish_check(old));
        assert!(pending.finish_check(current));
        assert!(!pending.finish_check(current));
    }
    #[test]
    fn host_catalog_only_lists_installed_presets_in_deck_order() {
        let raw = json!({"agents":[{"id":"cursor","installed":true},{"id":"future","installed":true},{"id":"claude","installed":true},{"id":"codex","installed":false}]});
        assert_eq!(installed(&raw), Some(vec![PRESETS[0], PRESETS[4]]));
        assert_eq!(installed(&json!({"agents":[]})), Some(vec![]));
        assert!(installed(&json!({})).is_none());
    }
    #[test]
    fn first_message_and_folder_stay_on_the_selected_session() {
        let value = draft_request(PRESETS[1], Some("s"), "Existing", "~/中文 目录", "  继续\n检查  ");
        assert_eq!(
            value["target"],
            json!({"kind":"new_window","session_id":"s"})
        );
        assert_eq!(value["cwd"], "~/中文 目录");
        assert_eq!(value["prompt"], "继续\n检查");
        assert_eq!(value["focus"], false);
        assert!(value.get("permission_mode").is_none());
        assert!(value.get("session_label").is_none());
        let fresh = draft_request(PRESETS[0], None, "分组 · 构建", "", "");
        assert_eq!(fresh["session_label"], "分组 · 构建");
        assert!(fresh.get("label").is_none());
        assert_eq!(fresh["target"], "new_session");
        assert!(fresh.get("prompt").is_none() && fresh.get("cwd").is_none());
    }
    #[test]
    fn incomplete_launch_never_selects_an_arbitrary_terminal() {
        assert!(Created::read(&json!({"session_id":"s","block_id":"b"})).is_none());
        let c = Created::read(&json!({"session_id":"s","window_id":"w","block_id":"b"})).unwrap();
        assert_eq!(c.block.as_deref(), Some("b"));
    }
}
