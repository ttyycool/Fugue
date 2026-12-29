use super::*;
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    Add,
    Edit,
    Session,
    Move(Uuid),
    Transfer(pane_transfer::Source),
}

pub(super) struct Page {
    pub kind: Kind,
    pub query: String,
    pub selected: usize,
    token: Option<String>,
    private_query: Option<String>,
    pub pending: Option<Uuid>,
    pub error: Option<String>,
}

// Store IDs only. A destination can disappear while the menu is open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum TabDestination {
    Here(Uuid),
    Elsewhere(gpui::WindowId, Uuid),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    Local,
    Connect(Uuid),
    Edit(Uuid),
    Add,
    Submit,
    Move(Uuid, Option<TabDestination>),
    Transfer(pane_transfer::Source, Uuid),
    Window(Uuid),
}

#[derive(Clone)]
struct Row {
    action: Action,
    title: String,
    subtitle: String,
    detail: &'static str,
    section: &'static str,
}
impl Row {
    fn new(action: Action, title: impl Into<String>, subtitle: impl Into<String>) -> Self {
        Self {
            action,
            title: title.into(),
            subtitle: subtitle.into(),
            detail: "",
            section: "",
        }
    }
}
impl Page {
    pub fn new(kind: Kind) -> Self {
        Self {
            kind,
            query: String::new(),
            selected: 0,
            token: None,
            private_query: None,
            pending: None,
            error: None,
        }
    }
    fn reset(&mut self) {
        self.token = None;
        self.private_query = None;
        self.error = None;
        self.selected = 0;
    }
    #[cfg(test)]
    fn insert(&mut self, text: &str) {
        let mut line = settings_line::Line::default();
        line.focus(&self.query, false);
        self.commit(&mut line, None, text);
    }

    pub(super) fn commit(
        &mut self,
        line: &mut settings_line::Line,
        range: Option<Range<usize>>,
        text: &str,
    ) {
        if self.pending.is_some() {
            return;
        }
        let text = text.trim_matches(['\r', '\n']);
        if text.is_empty() && range.is_none() {
            line.blur();
            return;
        }
        let selection = line.selected(&self.query);
        if range.is_none() && selection.is_empty() && selection.start == self.query.len() {
            if let Some(raw) = &mut self.private_query {
                raw.push_str(text);
                self.token = ParsedRemoteAddress::parse(raw)
                    .ok()
                    .and_then(|p| p.extracted_token);
                line.blur();
                return;
            }
        }
        line.commit(&mut self.query, range, text, false);
        self.edited(line);
    }

    // Only the previously displayed string enters Line's undo stack. Normalize
    // pasted addresses synchronously before any paint or subsequent edit.
    pub(super) fn edited(&mut self, line: &mut settings_line::Line) {
        self.reset();
        if matches!(self.kind, Kind::Transfer(_)) || !self.query.contains(['?', '#']) {
            return;
        }
        // Pairing URLs are credentials. Only the normalized address belongs in a view.
        if self.kind == Kind::Add {
            match ParsedRemoteAddress::parse(&self.query) {
                Ok(p) if p.kind != RemoteHostKind::Ssh => {
                    if p.extracted_token.is_none() && self.query.contains('?') {
                        self.private_query = Some(self.query.clone());
                    }
                    self.query = p.normalized_address;
                    line.focus(&self.query, false);
                    self.token = p.extracted_token;
                    return;
                }
                Err(e) => {
                    self.query.clear();
                    line.focus(&self.query, false);
                    self.error = Some(e.to_string());
                    return;
                }
                _ => {}
            }
        }
        if let Some(pos) = self.query.find(['?', '#']) {
            self.query.truncate(pos);
            line.focus(&self.query, false);
        }
    }
    fn record(&self, hosts: &[RemoteHostRuntime]) -> anyhow::Result<RemoteHostRecord> {
        let parsed = ParsedRemoteAddress::parse(&self.query)?;
        let old = hosts
            .iter()
            .map(|h| &h.record)
            .find(|r| r.address == parsed.normalized_address);
        Ok(RemoteHostRecord {
            id: old.map_or_else(Uuid::new_v4, |r| r.id),
            label: old.map_or_else(String::new, |r| r.label.clone()),
            token: self
                .token
                .clone()
                .or_else(|| old.and_then(|r| r.token.clone())),
            address: parsed.normalized_address,
            kind: parsed.kind,
        })
    }
    pub fn failed(&mut self, attempt: Uuid, mut error: String) {
        if self.pending != Some(attempt) {
            return;
        }
        self.pending = None;
        if let Some(secret) = self.token.as_deref().filter(|v| !v.is_empty()) {
            error = error.replace(secret, "••••")
        }
        self.error = Some(error);
    }
}

pub(super) fn compatible(source: &SessionModel, target: &SessionModel) -> bool {
    source.id != target.id
        && source.remote_host_id == target.remote_host_id
        && match (&source.client, &target.client) {
            (Some(a), Some(b)) => {
                Arc::ptr_eq(a, b) && a.is_connected() && target.server_session_id.is_some()
            }
            (None, None) => {
                source.remote_host_id.is_none()
                    && source.server_session_id.is_none()
                    && target.server_session_id.is_none()
            }
            _ => false,
        }
}

// Transfer ownership of the original tab and all its pane handles, including floats.
// Validate and commit the server move before touching the local session list.
pub(super) fn move_tab(
    sessions: &mut Vec<SessionModel>,
    tab: Uuid,
    target: Option<Uuid>,
    index: Option<usize>,
) -> anyhow::Result<Uuid> {
    move_tab_named(sessions, tab, target, index, None)
}

pub(super) fn move_tab_named(
    sessions: &mut Vec<SessionModel>,
    tab: Uuid,
    target: Option<Uuid>,
    index: Option<usize>,
    new_name: Option<&str>,
) -> anyhow::Result<Uuid> {
    transfer_tab(sessions, None, tab, target, index, new_name)
}

// Independent windows own separate session lists. Mirror windows still
// commit a single change in the shared list and reconcile their views.
pub(super) fn transfer_tab(
    sessions: &mut Vec<SessionModel>,
    other: Option<&mut Vec<SessionModel>>,
    tab: Uuid,
    target: Option<Uuid>,
    index: Option<usize>,
    new_name: Option<&str>,
) -> anyhow::Result<Uuid> {
    transfer_after(sessions, other, tab, target, index, new_name, None)
}

// Agents waits for window.move off the UI thread. A receipt authorizes
// only the same window, server connection and destination that just moved.
pub(super) struct Receipt {
    pub client: Arc<FugueClient>,
    pub window: String,
    pub dest: String,
}

pub(super) fn transfer_after(
    sessions: &mut Vec<SessionModel>,
    other: Option<&mut Vec<SessionModel>>,
    tab: Uuid,
    target: Option<Uuid>,
    index: Option<usize>,
    new_name: Option<&str>,
    receipt: Option<&Receipt>,
) -> anyhow::Result<Uuid> {
    use anyhow::{ensure, Context};
    let (src, idx) = sessions
        .iter()
        .enumerate()
        .find_map(|(i, s)| s.tabs.iter().position(|t| t.id == tab).map(|j| (i, j)))
        .context("Missing tab")?;
    let source = &sessions[src];
    let receiving = other.as_deref().unwrap_or(sessions);
    let id = target.or_else(|| receipt.and_then(|r| Uuid::parse_str(r.dest.strip_prefix("session:")?).ok()))
        .unwrap_or_else(Uuid::new_v4);
    let dest = if target.is_some() {
        Some(
            receiving
                .iter()
                .position(|s| s.id == id && compatible(source, s))
                .context("Incompatible destination")?,
        )
    } else {
        ensure!(
            other.is_some() || source.tabs.len() > 1,
            "Cannot move the only tab to a new session"
        );
        None
    };
    let index = dest.and_then(|i| index.map(|slot| slot.min(receiving[i].tabs.len())));
    let ids = source.tabs[idx].pane_ids();
    ensure!(
        ids.iter().all(|p| source.panes.contains_key(p)),
        "Missing terminal"
    );
    if other.is_some() {
        ensure!(
            !receiving.iter().any(|s| {
                s.id == source.id || s.tabs.iter().any(|t| t.id == tab)
                    || ids.iter().any(|pane| s.panes.contains_key(pane))
            }),
            "The receiving window already has this session, tab or terminal"
        );
    }
    let folder = source
        .panes
        .get(&source.tabs[idx].focused_pane)
        .map(|p| p.cwd.lock().unwrap().clone())
        .filter(|cwd| !cwd.is_empty())
        .unwrap_or_else(|| source.cwd.clone());
    let mut name = new_name.map(str::to_owned).unwrap_or_else(|| format!("Session {}", receiving.len() + 1));
    let mut server_session_id = None;
    if let Some(client) = &source.client {
        let wid = source.tabs[idx]
            .server_window_id
            .as_deref()
            .context("Missing server window")?;
        let sid = dest
            .and_then(|i| receiving[i].server_session_id.clone())
            .unwrap_or_else(|| format!("session:{id}"));
        let mut params = serde_json::json!({"window_id":wid,"to_session_id":sid,"create":dest.is_none(),"focus":true,"index":index});
        if let Some(label) = new_name.filter(|_| dest.is_none()) {
            params["label"] = label.into();
        }
        if let Some(r) = receipt {
            ensure!(Arc::ptr_eq(client, &r.client) && wid == r.window && sid == r.dest,
                "The tab destination changed");
        } else {
            let result = client.call_rpc("window.move",params)?;
            if let Some(label) = result["label"].as_str().filter(|s| !s.is_empty()) {
                name = label.to_string()
            }
        }
        server_session_id = Some(sid);
    } else {
        ensure!(receipt.is_none(), "The session disconnected");
        ensure!(
            source.server_session_id.is_none() && source.remote_host_id.is_none(),
            "Disconnected session"
        );
    }
    let source = &mut sessions[src];
    // WorkspaceSessionDomain transfers zoom only with a selected tab.
    // A background window may still carry a zoom from Web Shell.
    if source.selected_tab != tab {
        source.clear_tab_zoom(tab);
    }
    let moved = source.tabs.remove(idx);
    let panes = ids
        .into_iter()
        .filter_map(|pid| source.panes.remove(&pid).map(|p| (pid, p)))
        .collect::<HashMap<_, _>>();
    let empty = source.tabs.is_empty();
    source.select_after_removal(tab, idx);
    if let Some(i) = dest {
        let dest = &mut other.unwrap_or(&mut *sessions)[i];
        dest.clear_tab_zoom(dest.selected_tab);
        dest.tabs.insert(index.unwrap_or(dest.tabs.len()), moved);
        dest.selected_tab = tab;
        dest.collapsed = false;
        dest.panes.extend(panes);
    } else {
        let new = SessionModel {
            id,
            server_session_id,
            name,
            cwd: folder,
            tabs: vec![moved],
            selected_tab: tab,
            collapsed: false,
            remote_host_id: source.remote_host_id,
            remote_host_name: source.remote_host_name.clone(),
            client: source.client.clone(),
            panes,
        };
        other.unwrap_or(&mut *sessions).push(new);
    }
    if empty {
        sessions.remove(src);
    }
    Ok(id)
}

impl FugueWorkspace {
    pub(super) fn open_host_page(&mut self, kind: Kind) {
        self.menu_scroll = gpui::ScrollHandle::new();
        self.filter_focused = false;
        self.palette_query.start_edit("");
        self.overlay = ActiveOverlay::Hosts(Page::new(kind));
    }
    fn host_rows(&self, page: &Page, window: &Window, cx: &gpui::App) -> Vec<Row> {
        let mut rows = vec![];
        let q = crate::language::search_key(page.query.trim());
        let matches = |s: &str| crate::language::search_key(s).contains(&q);
        match page.kind {
            Kind::Add => {
                if let Ok(p) = ParsedRemoteAddress::parse(&page.query) {
                    let busy = page.pending.is_some();
                    let title = if busy {
                        self.tr("Connecting…").to_owned()
                    } else {
                        format!("{} “{}”", self.tr("Add Remote Host"), page.query.trim())
                    };
                    let subtitle = page.error.clone().unwrap_or_else(|| {
                        format!("{} · {}", p.kind.badge(), p.normalized_address)
                    });
                    let mut r = Row::new(Action::Submit, title, subtitle);
                    if !busy {
                        r.detail = "↩"
                    }
                    rows.push(r);
                }
            }
            Kind::Session | Kind::Edit => {
                let create = page.kind == Kind::Session;
                if create
                    && [self.tr("This PC"), "This PC", "local", "本机"]
                        .into_iter()
                        .any(matches)
                {
                    rows.push(Row::new(
                        Action::Local,
                        self.tr("This PC"),
                        self.tr("Create a session on This PC"),
                    ));
                }
                for h in &self.remote_hosts {
                    let name = h.record.display_name();
                    let addr = &h.record.address;
                    if !matches(&name)
                        && !matches(addr)
                        && !(create
                            && [h.record.kind.badge(), "remote", "远程"]
                                .into_iter()
                                .any(matches))
                    {
                        continue;
                    }
                    if create {
                        let online = h.status.is_connected();
                        let status = self.tr(if online {
                            "Connected"
                        } else {
                            "Offline · Reconnect & create session"
                        });
                        let mut r = Row::new(
                            Action::Connect(h.record.id),
                            name,
                            format!("{status} · {addr}"),
                        );
                        if online {
                            r.detail = "●"
                        }
                        rows.push(r);
                    } else {
                        rows.push(Row::new(Action::Edit(h.record.id), name, addr));
                    }
                }
                if create
                    && [
                        self.tr("Add Remote Host…"),
                        "Add Remote Host",
                        "add",
                        "new",
                        "添加",
                    ]
                    .into_iter()
                    .any(matches)
                {
                    let mut r = Row::new(Action::Add, self.tr("Add Remote Host…"), "");
                    r.section = "New";
                    r.detail = "›";
                    rows.push(r);
                }
            }
            Kind::Transfer(source) => {
                for (id, title) in self.pane_destinations(source, window, &page.query) {
                    let mut r = Row::new(Action::Transfer(source, id), title, "");
                    r.detail = "↩";
                    rows.push(r);
                }
            }
            Kind::Move(tab) => {
                let Some(src) = self
                    .sessions
                    .iter()
                    .find(|s| s.tabs.iter().any(|t| t.id == tab))
                else {
                    return rows;
                };
                for (dest, name) in self.tab_destinations(src, cx) {
                    if !matches(name) {
                        continue;
                    }
                    let mut r = Row::new(Action::Move(tab, Some(dest)), name, "");
                    r.section = match dest {
                        TabDestination::Here(_) => "This Window",
                        TabDestination::Elsewhere(..) => "Other Windows",
                    };
                    rows.push(r);
                }
                for (title, enabled, action) in [
                    ("New Session", src.tabs.len() > 1, Action::Move(tab, None)),
                    (
                        "New Window",
                        self.can_present_tab(tab),
                        Action::Window(tab),
                    ),
                ] {
                    if enabled && (matches(title) || matches(self.tr(title))) {
                        let mut r = Row::new(action, self.tr(title), "");
                        r.section = "New";
                        rows.push(r);
                    }
                }
            }
        }
        rows
    }

    fn activate_host_row(&mut self, action: Action, window: &mut Window, cx: &mut Context<Self>) {
        let ActiveOverlay::Hosts(page) = &self.overlay else {
            return;
        };
        if page.pending.is_some()
            || !self
                .host_rows(page, window, cx)
                .iter()
                .any(|r| r.action == action)
        {
            return;
        }
        match action {
            Action::Submit => {
                if let Ok(record) = page.record(&self.remote_hosts) {
                    self.submit_palette_host(record, cx);
                }
            }
            Action::Add => self.open_host_page(Kind::Add),
            Action::Local => {
                self.overlay = ActiveOverlay::None;
                self.create_local_session(false)
            }
            Action::Connect(id) => {
                self.overlay = ActiveOverlay::None;
                self.create_session_on_remote_host(id);
            }
            Action::Edit(id) => self.begin_host_edit(id),
            Action::Transfer(source, id) => self.move_terminal(source, Some(id), window),
            Action::Move(tab, dest) => self.move_to(tab, dest, cx),
            Action::Window(tab) => self.present_tab(tab, window, cx),
        }
        cx.notify()
    }

    pub(super) fn move_to(
        &mut self,
        tab: Uuid,
        dest: Option<TabDestination>,
        cx: &mut Context<Self>,
    ) {
        let prev = self.active_session;
        let previous = self.focused_pane().map(|pane| pane.id);
        let follows = self.active_session().is_some_and(|s| s.selected_tab == tab);
        let moved = match dest {
            Some(TabDestination::Elsewhere(window, session)) => self.move_to_peer(window, session, tab, cx),
            Some(TabDestination::Here(session)) => move_tab(&mut self.sessions, tab, Some(session), None),
            None => move_tab(&mut self.sessions, tab, None, None),
        };
        match moved {
            Ok(id) => {
                if !matches!(self.overlay, ActiveOverlay::Find { .. }) {
                    self.overlay = ActiveOverlay::None;
                }
                if !matches!(dest, Some(TabDestination::Elsewhere(..)))
                    && (follows || dest.is_none() || !self.sessions.iter().any(|s| s.id == prev))
                {
                    self.active_session = id;
                }
                self.follow_pane_change(previous);
                if self.sessions.is_empty() {
                    self.close_mirror_group(cx);
                }
            }
            Err(_) => {
                self.status_toast = Some((
                    self.tr("The tab could not be moved.").into(),
                    Instant::now(),
                ))
            }
        }
    }

    pub(super) fn host_palette_key(
        &mut self,
        ks: &gpui::Keystroke,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::Hosts(page) = &self.overlay else {
            return;
        };
        let rows = self.host_rows(page, window, cx);
        let ActiveOverlay::Hosts(page) = &mut self.overlay else {
            return;
        };
        if page.pending.is_some() && ks.key != "escape" {
            return;
        }
        // A peer may close between the last paint and Return. Never apply
        // the row that has just taken the old destination's place.
        if matches!(page.kind, Kind::Move(_)) && matches!(ks.key.as_str(), "enter" | "return")
            && !self.palette_transition.same_move_target(page, &rows)
        {
            cx.notify();
            return;
        }
        let last = rows.len().saturating_sub(1);
        page.selected = page.selected.min(last);
        match ks.key.as_str() {
            "escape"
                if page.query.is_empty() && self.palette_query.marked(&page.query).is_none()
                    || page.pending.is_some() =>
            {
                self.return_to_palette()
            }
            "escape" => {
                self.palette_transition.cancel_press();
                page.query.clear();
                self.palette_query.start_edit("");
                page.reset();
                self.menu_scroll.scroll_to_item(0)
            }
            "backspace" if page.query.is_empty() && matches!(page.kind, Kind::Transfer(_)) => {
                self.return_to_palette()
            }
            "backspace" if page.query.is_empty() => {
                if self.palette_return.is_some() {
                    self.return_to_palette()
                } else {
                    self.execute_command(AppCommand::OpenCommandPalette, window, cx)
                }
            }
            "up" | "down" => {
                self.palette_mouse = Some(window.mouse_position());
                page.selected =
                    palette_results::navigate(page.selected, rows.len(), ks.key == "down");
                let headings = rows
                    .iter()
                    .take(page.selected + 1)
                    .enumerate()
                    .filter(|(i, r)| {
                        !r.section.is_empty() && (*i == 0 || r.section != rows[*i - 1].section)
                    })
                    .count();
                let starts_section = rows.get(page.selected).is_some_and(|row| {
                    !row.section.is_empty()
                        && (page.selected == 0 || row.section != rows[page.selected - 1].section)
                });
                let item = page.selected + headings;
                // Include the section label when navigating back up into it.
                let show_heading = starts_section
                    && (ks.key == "up" && page.selected < last || page.selected == 0);
                self.menu_scroll
                    .scroll_to_item(item - usize::from(show_heading));
            }
            "enter" | "return" => {
                if let Some(row) = rows.get(page.selected) {
                    self.activate_host_row(row.action, window, cx)
                }
            }
            _ => {
                if let Some(ch) = ks.key_char.as_deref().filter(|_| {
                    !ks.modifiers.control && !ks.modifiers.alt && !ks.modifiers.platform
                }) {
                    self.palette_transition.cancel_press();
                    page.commit(&mut self.palette_query, None, ch);
                    self.menu_scroll.scroll_to_item(0)
                }
            }
        }
        cx.notify();
    }

    fn host_content(&self, page: &Page, window: &Window, cx: &gpui::App) -> Content {
        let (title, hint) = match page.kind {
            Kind::Add => ("Add Remote Host", "host:17777, https://host, ssh://me@host"),
            Kind::Edit => ("Edit Remote Host", "Choose a host"),
            Kind::Session => ("New Session on Host", "Choose a host"),
            Kind::Transfer(_) => ("", "Move pane to tab…"),
            Kind::Move(_) => ("Move Tab to", "Move tab to…"),
        };
        let empty = match page.kind {
            Kind::Add => page
                .error
                .as_deref()
                .map(|message| self.prefs.language.text(message).to_owned())
                .or_else(|| {
                    ParsedRemoteAddress::parse(&page.query)
                        .err()
                        .filter(|_| !page.query.is_empty())
                        .map(|e| self.prefs.language.text(&e.to_string()).to_owned())
                })
                .unwrap_or_else(|| {
                    self.tr("Enter host:port, an HTTP or HTTPS URL, or an ssh:// login.").into()
                }),
            Kind::Edit if self.remote_hosts.is_empty() => {
                self.tr("No remote hosts configured").into()
            }
            Kind::Transfer(_) => self.tr("No matching tabs").into(),
            _ => self.tr("No matching options").into(),
        };
        Content {
            title: self.tr(title),
            editable: page.pending.is_none(),
            hint: if hint.starts_with("Select ") {
                self.tr("Select <chip>…").replace("<chip>", self.tr(title))
            } else {
                self.tr(hint).to_owned()
            },
            empty,
            query: page.query.clone(),
            selected: page.selected,
            rows: self.host_rows(page, window, cx),
        }
    }

    fn host_palette(
        &self,
        page: &Content,
        alpha: f32,
        live: bool,
        height: f32,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.palette_colors();
        let scale = 0.98 + 0.02 * alpha;
        let mut list = div()
            .id("host-options")
            .flex()
            .flex_col()
            .px(px(6. * scale))
            .pt(px(8. * scale))
            .pb(px(4. * scale))
            .gap(px(2. * scale))
            .max_h(px((height - 175.).clamp(100., 426.) * scale))
            .map(|d| self.palette_transition.list(d, live, scale));
        if page.rows.is_empty() {
            list = list.child(
                div()
                    .min_h(px(56. * scale))
                    .px(px(10. * scale))
                    .py(px(8. * scale))
                    .flex()
                    .justify_center()
                    .items_center()
                    .text_size(px(13. * scale))
                    .text_color(t.secondary)
                    .child(page.empty.clone()),
            );
        }
        let mut previous = "";
        for (i, row) in page.rows.iter().enumerate() {
            if !row.section.is_empty() && row.section != previous {
                list = list.child(
                    div()
                        .h(px(18. * scale))
                        .flex_shrink_0()
                        .pl(px(12. * scale))
                        .text_size(px(11. * scale))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(t.tertiary)
                        .child(self.tr(row.section)),
                );
            }
            previous = row.section;
            let selected = i == page.selected.min(page.rows.len() - 1);
            let ink = if selected {
                t.accent_on_solid
            } else {
                t.foreground
            };
            let detail = if selected {
                Hsla { a: 0.8, ..ink }
            } else {
                t.secondary
            };
            let action = row.action;
            let icon = match action {
                Action::Add | Action::Submit => Some("globe-plus"),
                Action::Move(_, Some(TabDestination::Here(_))) => Some("session-stack"),
                Action::Move(_, Some(TabDestination::Elsewhere(..))) => Some("peer-window"),
                Action::Move(_, None) => Some("session-plus"),
                Action::Window(_) => Some("window"),
                _ => None,
            };
            let mut line = div()
                .id(("host-option", i))
                .flex()
                .items_center()
                .flex_shrink_0()
                .gap(px(8. * scale))
                .px(px(10. * scale))
                .rounded(px(8. * scale))
                .min_h(px(if row.subtitle.is_empty() { 28. } else { 42. } * scale))
                .text_color(ink)
                .when(selected, |d| d.bg(t.accent_solid))
                .when(live && page.editable, |d| {
                    self.palette_button(d, i, cx, move |this, window, cx| {
                        this.activate_host_row(action, window, cx);
                    })
                });
            if let Some(icon) = icon.and_then(|key| tab_menu::icon(key, ink)) {
                line = line.child(icon);
            }
            list = list.child(
                line.child(
                    div()
                        .min_w_0()
                        .flex_1()
                        .flex()
                        .flex_col()
                        .gap(px(2. * scale))
                        .py(px(4. * scale))
                        .child(
                            div()
                                .truncate()
                                .text_size(px(13. * scale))
                                .line_height(px(16. * scale))
                                .child(row.title.clone()),
                        )
                        .when(!row.subtitle.is_empty(), |d| {
                            d.child(
                                div()
                                    .text_size(px(11. * scale))
                                    .line_height(px(14. * scale))
                                    .line_clamp(2)
                                    .text_color(detail)
                                    .child(row.subtitle.clone()),
                            )
                        }),
                )
                .when(action == Action::Add, |d| {
                    d.child(palette_results::more(if selected { ink } else { t.secondary }, scale))
                })
                .when(action != Action::Add && !row.detail.is_empty(), |d| {
                    d.child(
                        div()
                            .text_size(px(12. * scale))
                            .text_color(if selected { ink.opacity(0.85) } else { t.tertiary })
                            .child(row.detail),
                    )
                }),
            );
        }
        div()
            .absolute()
            .inset_0()
            .opacity(alpha)
            .flex()
            .justify_center()
            .items_start()
            .pt(px(92. * scale))
            .when(live, |d| Self::track_query_drag(d, cx))
            .child(
                self.palette_panel(scale)
                    .when(live, |d| {
                        Self::track_query_drag(Self::transient_panel(d, cx), cx)
                    })
                    .child(
                        self.subpage_field(
                            page.title,
                            &page.query,
                            &page.hint,
                            scale,
                            live && page.editable,
                            cx,
                        )
                        .mx(px(6. * scale))
                        .mt(px(6. * scale)),
                    )
                    .child(list),
            )
            .into_any_element()
    }
}
#[derive(Clone)]
pub(super) struct Content {
    title: &'static str,
    editable: bool,
    hint: String,
    query: String,
    empty: String,
    rows: Vec<Row>,
    selected: usize,
}

#[derive(Clone)]
enum Snapshot {
    Root(String, usize, Vec<palette_results::Row>),
    Relay(String, usize, Vec<palette_results::Row>),
    Host(Content),
    Value(value_page::Content),
    Switcher(session_switcher::Content),
    Shortcuts(shortcut_ui::Content),
}
impl Snapshot {
    // GPUI retains element state by index in most lists. A new result at
    // the same index must never inherit a press from a different action.
    fn same_button(&self, next: &Self, i: usize) -> bool {
        match (self, next) {
            (Self::Root(q, _, old), Self::Root(r, _, new))
            | (Self::Relay(q, _, old), Self::Relay(r, _, new)) => {
                q == r && old.get(i).zip(new.get(i)).is_some_and(|(a, b)| {
                    a.target == b.target && a.title == b.title && a.checked == b.checked
                })
            }
            (Self::Value(a), Self::Value(b)) => {
                a.title == b.title && a.text == b.text
                    && a.rows.get(i).zip(b.rows.get(i)).is_some_and(|(a, b)| {
                        a.action == b.action && a.title == b.title && a.checked == b.checked
                    })
            }
            (Self::Host(a), Self::Host(b)) => {
                a.editable && b.editable && a.title == b.title && a.query == b.query
                    && a.rows.get(i).zip(b.rows.get(i)).is_some_and(|(a, b)| {
                        a.action == b.action && a.title == b.title && a.subtitle == b.subtitle
                    })
            }
            (Self::Shortcuts(a), Self::Shortcuts(b)) => a.same_button(b, i),
            _ => false,
        }
    }

    // Group labels in the root and shortcut lists are part of the row.
    // Host and directory headings are separate scroll children.
    fn selected_child(&self) -> Option<usize> {
        let index = match self {
            Self::Root(_, i, _) | Self::Relay(_, i, _) => *i,
            Self::Shortcuts(page) => page.selected,
            Self::Value(page) => page.selected,
            Self::Host(page) => page.selected,
            Self::Switcher(_) => return None,
        };
        self.row_child(index)
    }

    fn row_child(&self, index: usize) -> Option<usize> {
        match self {
            Self::Root(..) | Self::Relay(..) | Self::Shortcuts(_) => Some(index),
            Self::Value(page) => {
                let directory = matches!(page.rows.first().map(|r| r.action), Some(value_page::Action::Folder(_)));
                Some(index + usize::from(directory && index > 0))
            }
            Self::Host(page) => {
                let headings = page.rows.iter().take(index + 1).enumerate()
                    .filter(|(i, row)| !row.section.is_empty()
                        && (*i == 0 || row.section != page.rows[*i - 1].section))
                    .count();
                Some(index + headings)
            }
            Self::Switcher(_) => None,
        }
    }
}

#[derive(Default)]
pub(super) struct Transition {
    pressed: Option<usize>,
    capture: Option<std::rc::Rc<std::cell::Cell<bool>>>,
    last: Option<Snapshot>,
    // GPUI resolves keyboard scrolling during prepaint, after we build the
    // snapshot. Keep the handle of the last live list until dismissal.
    scroll: gpui::ScrollHandle,
    // Scale when GPUI last resolved the live scroll offset in prepaint.
    scroll_scale: f32,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fixture_open_at: Option<std::time::Duration>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fixture_close_at: Option<std::time::Duration>,
    started: Option<Instant>,
    alpha: f32,
    from: f32,
    open: bool,
}
impl Transition {
    fn arm(&mut self, index: Option<usize>) {
        self.pressed = index;
        self.capture = Some(std::rc::Rc::new(std::cell::Cell::new(true)));
    }

    // The session switcher keeps its own target identity, but shares the
    // same window capture as the other palette pages.
    pub(super) fn begin_press(&mut self, index: Option<usize>, w: &Window, cx: &mut gpui::App) {
        self.arm(index);
        #[cfg(windows)]
        if let Some(live) = &self.capture {
            settings_switch::watch_button_capture(live, w, cx);
        }
        #[cfg(not(windows))]
        let _ = (w, cx);
    }

    pub(super) fn capture_live(&self) -> bool {
        self.capture.as_ref().is_some_and(|live| live.get())
    }

    pub(super) fn holding(&self, index: usize) -> bool {
        self.pressed == Some(index) && self.capture_live()
    }

    pub(super) fn cancel_press(&mut self) -> bool {
        self.pressed = None;
        self.capture.take().is_some()
    }

    pub(super) fn reveal_hovered(&self, index: usize) {
        if let Some(child) = self.last.as_ref().and_then(|page| page.row_child(index)) {
            self.scroll.scroll_to_item(child);
        }
    }

    fn same_move_target(&self, page: &Page, rows: &[Row]) -> bool {
        let Some(Snapshot::Host(old)) = &self.last else { return true };
        if page.query != old.query {
            return true;
        }
        if let Some(first) = old.rows.first() {
            if !matches!(first.action, Action::Move(..) | Action::Window(_)) {
                return true;
            }
        }
        let index = page.selected.min(old.rows.len().saturating_sub(1));
        let live = page.selected.min(rows.len().saturating_sub(1));
        old.rows.get(index).zip(rows.get(live))
            .is_some_and(|(a, b)| a.action == b.action && a.title == b.title)
    }

    fn update_buttons(&mut self, next: Option<Snapshot>) {
        if !self.capture_live() || next.is_none() {
            self.cancel_press();
        } else if let Some(i) = self.pressed {
            if !self.last.as_ref().zip(next.as_ref()).is_some_and(|(a,b)| a.same_button(b, i)) {
                self.cancel_press();
            }
        }
        if next.is_some() {
            self.last = next;
        }
    }

    // The workspace owns the dimmer, below the lights and sidebar toggle.
    // Keep fading it with the outgoing page, except for anchored popovers.
    pub(super) fn backdrop(&self) -> f32 {
        match &self.last {
            None => 0.,
            Some(Snapshot::Switcher(page)) if page.anchor.is_some() => 0.,
            Some(_) => self.alpha * 0.1,
        }
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn progress(&self) -> f32 {
        self.alpha
    }

    fn offset_at(&self, scale: f32) -> gpui::Point<gpui::Pixels> {
        let mut offset = self.scroll.offset();
        let previous = if self.scroll_scale > 0. { self.scroll_scale } else { 1. };
        offset.y *= scale / previous;
        offset
    }

    // scroll_to_item uses the previous viewport until prepaint finishes.
    // A list pinned to its end can instead use this frame's exact scroll
    // limit, including the bottom inset. Do not override an Up/Down request
    // for a different row or undo a user's wheel scroll away from the end.
    fn pinned_to_end(&self) -> bool {
        let max = self.scroll.max_offset().height;
        max > px(0.)
            && (max + self.scroll.offset().y).abs() < px(0.5)
            && self.last.as_ref().and_then(Snapshot::selected_child)
                .is_some_and(|i| i + 1 == self.scroll.children_count())
    }

    // SwiftUI transforms the whole panel after layout. GPUI lays out each
    // frame at its visible size, so rebase even a keyboard scroll made while
    // opening. Keep pending scroll_to_item requests for the next prepaint.
    fn track_live_list(&mut self, scroll: &gpui::ScrollHandle, scale: f32) {
        self.scroll = scroll.clone();
        if scale != self.scroll_scale {
            if self.scroll.bounds().size.height > px(0.) {
                if self.pinned_to_end() {
                    self.scroll.scroll_to_bottom();
                } else {
                    self.scroll.set_offset(self.offset_at(scale));
                }
            }
            self.scroll_scale = scale;
        }
    }

    pub(super) fn list(
        &self,
        list: gpui::Stateful<gpui::Div>,
        live: bool,
        scale: f32,
    ) -> gpui::Stateful<gpui::Div> {
        if live {
            return list.overflow_y_scroll().track_scroll(&self.scroll);
        }
        // Clip the closing rows without accepting wheel events. A separate
        // offset prevents a shrinking viewport from moving the next page.
        let snapshot = gpui::ScrollHandle::new();
        if self.pinned_to_end() {
            snapshot.scroll_to_bottom();
        } else {
            snapshot.set_offset(self.offset_at(scale));
        }
        list.overflow_hidden().track_scroll(&snapshot)
    }

    fn frame(&mut self, now: Instant, open: bool, motion: bool) -> bool {
        if self.open != open {
            self.open = open;
            self.started = Some(now);
            self.from = self.alpha;
        }
        let to = if open { 1. } else { 0. };
        let t = self
            .started
            .map_or(1., |start| now.duration_since(start).as_secs_f32() / 0.15);
        #[cfg(all(windows, feature = "visual-tests"))]
        let (t, motion) = match if open { self.fixture_open_at } else { self.fixture_close_at } {
            Some(elapsed) => (elapsed.as_secs_f32() / 0.15, true),
            _ => (t, motion),
        };
        if !motion || t >= 1. {
            self.alpha = to;
            self.started = None;
            return false;
        }
        // SwiftUI easeOut uses the cubic timing curve (0, 0, 0.58, 1).
        let (mut lo, mut hi) = (0., 1.);
        for _ in 0..16 {
            let u = (lo + hi) * 0.5;
            if u * u * (1.74 - 0.74 * u) < t {
                lo = u;
            } else {
                hi = u;
            }
        }
        self.alpha = self.from + (to - self.from) * lo * lo * (3. - 2. * lo);
        true
    }
}
impl FugueWorkspace {
    // SwiftUI's plain buttons dim only while the initiating left press
    // is inside. Leaving and returning restores feedback, not a new press.
    pub(super) fn palette_button(
        &self,
        row: gpui::Stateful<gpui::Div>,
        index: usize,
        cx: &Context<Self>,
        choose: impl Fn(&mut Self, &mut Window, &mut Context<Self>) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        row.cursor_pointer()
            .when(self.palette_transition.holding(index), |d| {
                d.hover(|h| h.opacity(0.6))
            })
            .on_mouse_move(cx.listener(move |this, e: &MouseMoveEvent, _, cx| {
                this.hover_palette_row(index, e, cx)
            }))
            .on_mouse_down(MouseButton::Left, cx.listener(move |v, _, w, cx| {
                v.palette_transition.begin_press(Some(index), w, cx);
                cx.stop_propagation();
                cx.notify();
            }))
            .on_mouse_up_out(MouseButton::Left, cx.listener(move |v, _, _, cx| {
                if v.palette_transition.pressed == Some(index) {
                    v.palette_transition.cancel_press();
                    cx.notify();
                }
            }))
            .on_mouse_up(MouseButton::Left, cx.listener(move |v, _, w, cx| {
                if v.palette_transition.holding(index) {
                    v.palette_transition.cancel_press();
                    cx.stop_propagation();
                    choose(v, w, cx);
                    cx.notify();
                }
            }))
    }

    pub(super) fn palette_frame(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        #[cfg(all(windows, feature = "visual-tests"))]
        palette_results::ROW_COUNTS.set((0, 0));
        if matches!(&self.overlay,ActiveOverlay::Hosts(Page{kind:Kind::Transfer(source),..}) if Some(*source)!=self.pane_source())
        {
            self.overlay = ActiveOverlay::None;
            self.palette_return = None;
        }
        if let ActiveOverlay::Relay(page) = &self.overlay {
            if !self.focused_pane().is_some_and(|p| p.id == page.source && !p.exit.finished()) {
                self.overlay = ActiveOverlay::None;
                self.palette_return = None;
                self.palette_query.blur();
            }
        }
        let mut current = match &self.overlay {
            ActiveOverlay::Relay(page) => Some(Snapshot::Relay(
                page.query.clone(),
                page.selected,
                self.relay_rows(page),
            )),
            ActiveOverlay::CommandPalette { query, selected } => Some(Snapshot::Root(
                query.clone(),
                *selected,
                self.palette_rows(query, window, cx),
            )),
            ActiveOverlay::SessionSwitcher {
                query,
                selected,
                anchor, ..
            } => {
                let page = self.switcher_content(query, *selected, *anchor, cx);
                if selected.is_none() && query.is_empty()
                    && matches!(&self.palette_transition.last, Some(Snapshot::Switcher(old)) if old.selected != page.selected)
                {
                    self.menu_scroll.scroll_to_item(page.selected);
                }
                if let ActiveOverlay::SessionSwitcher { pressed, .. } = &mut self.overlay {
                    page.validate_press(pressed);
                    if !self.palette_transition.capture_live() {
                        *pressed = None;
                    } else if pressed.is_none() {
                        self.palette_transition.cancel_press();
                    }
                }
                Some(Snapshot::Switcher(page))
            }
            ActiveOverlay::Hosts(page) => Some(Snapshot::Host(self.host_content(page, window, cx))),
            ActiveOverlay::Choices(c) => Some(Snapshot::Value(self.choice_content(c))),
            ActiveOverlay::Shortcuts => Some(Snapshot::Shortcuts(self.shortcut_content())),
            ActiveOverlay::Value {
                page,
                text,
                selected,
            } => Some(Snapshot::Value(self.value_content(*page, text, *selected))),
            ActiveOverlay::None => None,
            _ => {
                self.palette_transition = Transition::default();
                return None;
            }
        };
        // A command can disappear between frames without a query change.
        // Keep the visible highlight, Enter and future refreshes in sync.
        if let Some(Snapshot::Root(_, index, rows) | Snapshot::Relay(_, index, rows)) = &mut current {
            if *index >= rows.len() && *index != 0 {
                *index = 0;
                if let ActiveOverlay::CommandPalette { selected, .. }
                    | ActiveOverlay::Relay(relay_ui::Page { selected, .. }) = &mut self.overlay
                {
                    *selected = 0;
                }
                self.menu_scroll = gpui::ScrollHandle::new();
            }
        }
        let live = current.is_some();
        if !live && self.palette_transition.last.is_none() {
            return None;
        }
        let motion = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        let transition = &mut self.palette_transition;
        transition.update_buttons(current);
        if transition.frame(Instant::now(), live, motion) {
            window.request_animation_frame()
        } else if !live {
            transition.last = None;
            return None;
        }
        let alpha = transition.alpha;
        if live {
            // Session popovers and the sidebar session page never scale.
            let scale = if matches!(transition.last, Some(Snapshot::Switcher(_))) {
                1.
            } else {
                0.98 + 0.02 * alpha
            };
            transition.track_live_list(&self.menu_scroll, scale);
        }
        let height = f32::from(window.viewport_size().height);
        let content = self.palette_transition.last.as_ref()?;
        Some(match content {
            Snapshot::Root(q, i, rows) | Snapshot::Relay(q, i, rows) => self
                .render_command_palette(q, *i, rows, matches!(content, Snapshot::Relay(..)), alpha, live, window, cx)
                .opacity(alpha)
                .into_any_element(),
            Snapshot::Value(page) => self.render_value(page, alpha, live, height, cx),
            Snapshot::Switcher(page) => self.render_session_switcher(page, live, alpha, window, cx),
            Snapshot::Host(page) => self.host_palette(page, alpha, live, height, cx),
            Snapshot::Shortcuts(page) => self.shortcut_palette(page, alpha, live, height, cx),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn replacing_a_host_selection_discards_private_pairing_state() {
        let mut page = Page::new(Kind::Add);
        let mut line = settings_line::Line::default();
        page.commit(
            &mut line,
            None,
            "https://demo.example.org/mobile?token=fixture",
        );
        assert_eq!(page.query, "https://demo.example.org");
        assert_eq!(page.token.as_deref(), Some("fixture"));
        page.commit(&mut line, Some(8..12), "本地");
        assert_eq!(page.query, "https://本地.example.org");
        assert!(page.token.is_none() && page.private_query.is_none());
        line.focus(&page.query, true);
        page.commit(&mut line, None, "ssh://demo@localhost");
        assert_eq!(page.query, "ssh://demo@localhost");
        assert!(page.record(&[]).unwrap().token.is_none());
    }

    #[test]
    fn link_token_stays_private_and_scoped_to_original_address() {
        let mut typed = Page::new(Kind::Add);
        for ch in "https://host.example/mobile?token=secret".chars() {
            typed.insert(&ch.to_string());
        }
        assert_eq!(typed.query, "https://host.example");
        assert_eq!(typed.token.as_deref(), Some("secret"));
        let mut p = Page::new(Kind::Add);
        p.insert("https://relay.example.net/t/abcdefgh/mobile?token=abc%2Bxyz");
        assert_eq!(p.query, "https://relay.example.net/t/abcdefgh");
        assert_eq!(p.record(&[]).unwrap().token.as_deref(), Some("abc+xyz"));
        let id = Uuid::new_v4();
        p.pending = Some(id);
        p.insert("z");
        p.failed(Uuid::new_v4(), "stale".into());
        assert_eq!(p.pending, Some(id));
        p.failed(id, "failed abc+xyz".into());
        assert_eq!(p.error.as_deref(), Some("failed ••••"));
        p.insert("z");
        assert!(p.error.is_none() && p.record(&[]).unwrap().token.is_none());
        p.query.clear();
        p.insert("https://relay.example.net/t/bad?token=secret");
        assert!(p.query.is_empty() && p.error.is_some() && p.token.is_none());
    }
    #[test]
    fn readding_an_endpoint_preserves_label_and_never_crosses_tunnels() {
        let mut p = Page::new(Kind::Add);
        p.insert("https://relay.example.net/t/abcdefgh");
        let mut record = p.record(&[]).unwrap();
        record.label = "Staging".into();
        record.token = Some("original".into());
        let id = record.id;
        let hosts = [RemoteHostRuntime {
            record,
            client: None,
            status: RemoteHostStatus::Connecting,
        }];
        let updated = p.record(&hosts).unwrap();
        assert_eq!(updated.id, id);
        assert_eq!(updated.label, "Staging");
        assert_eq!(updated.token.as_deref(), Some("original"));
        p.query = "https://relay.example.net/t/Abcdefgh".into();
        let other = p.record(&hosts).unwrap();
        assert_ne!(other.id, id);
        assert!(other.token.is_none());
        p.query.clear();
        p.insert("https://relay.example.net/t/abcdefgh?token=replaced");
        assert_eq!(p.record(&hosts).unwrap().token.as_deref(), Some("replaced"));
    }
    #[test]
    fn add_palette_only_offers_complete_destinations_and_keeps_the_web_protocol() {
        let mut p = Page::new(Kind::Add);
        p.insert("studio");
        assert!(p.record(&[]).is_err());
        p.insert(":17777");
        let record = p.record(&[]).unwrap();
        assert_eq!(record.kind, RemoteHostKind::Http);
        assert_eq!(record.address, "http://studio:17777");
    }

    #[test]
    fn rejects_bad_ssh_targets() {
        for address in [
            "ftp://example.net",
            "ssh://-arg",
            "-arg",
            "ssh://me:password@host",
            "ssh://",
            "host/name",
        ] {
            assert!(ParsedRemoteAddress::parse(address).is_err(), "{address}");
        }
        assert_eq!(
            ParsedRemoteAddress::parse("me@host:2222")
                .unwrap()
                .normalized_address,
            "ssh://me@host:2222"
        );
    }
    #[test]
    fn a_refresh_cannot_transfer_or_rearm_a_held_command() {
        let page = |cmd, title: &'static str| {
            Snapshot::Root(String::new(), 0, vec![palette_results::Row {
                target: palette_results::Target::Command(cmd),
                section: None,
                title: title.into(),
                subtitle: String::new(),
                detail: String::new(),
                checked: false,
                more: false,
            }])
        };
        let original = page(AppCommand::NewTab, "New Tab");
        let mut t = Transition::default();
        t.update_buttons(Some(original.clone()));
        t.arm(Some(0));
        t.update_buttons(Some(original.clone()));
        assert_eq!(t.pressed, Some(0));
        for replacement in [
            Some(page(AppCommand::NewWindow, "New Tab")),
            Some(page(AppCommand::NewTab, "Changed")),
            None,
        ] {
            t.arm(Some(0));
            t.update_buttons(replacement);
            t.update_buttons(Some(original.clone()));
            assert_eq!(t.pressed, None);
        }
    }

    #[test]
    fn capture_loss_prevents_a_late_release_without_cancelling_the_next_press() {
        let mut transition = Transition::default();
        transition.arm(Some(1));
        let old = transition.capture.clone().unwrap();
        old.set(false);
        assert!(!transition.holding(1));
        transition.arm(Some(1));
        old.set(false);
        assert!(transition.holding(1));
        transition.cancel_press();
        assert!(!transition.holding(1));
    }

    #[test]
    fn transfer_only_carries_the_selected_tabs_zoom() {
        for selected in [false, true] {
            let (a, _a) = TerminalPane::fixture_focus();
            let (b, _b) = TerminalPane::fixture_focus();
            let (c, _c) = TerminalPane::fixture_focus();
            let mut source = SessionModel::local_with_pane("Source".into(), a).unwrap();
            let mut dest = SessionModel::local_with_pane("Destination".into(), b).unwrap();
            let target = dest.id;
            let moved_pane = c.id;
            source.add_created_tab(c, None, selected);
            let moved = source.tabs[1].id;
            for tab in source.tabs.iter_mut().chain(dest.tabs.iter_mut()) {
                tab.zoomed_pane = Some(tab.focused_pane);
            }
            let mut sessions = vec![source, dest];
            transfer_tab(&mut sessions, None, moved, Some(target), None, None).unwrap();
            assert_eq!(sessions[0].tabs[0].zoomed_pane.is_some(), !selected);
            assert_eq!(sessions[1].tabs[0].zoomed_pane, None);
            assert_eq!(sessions[1].selected_tab, moved);
            assert_eq!(sessions[1].tabs[1].zoomed_pane, selected.then_some(moved_pane));
        }
    }

    #[test]
    fn moving_to_a_namesake_or_closing_a_window_cancels_a_stale_selection() {
        let tab = Uuid::new_v4();
        let first = Uuid::new_v4();
        let row = |id| Row::new(Action::Move(tab, Some(TabDestination::Here(id))), "Project", "");
        let snapshot = |id| Snapshot::Host(Content {
            title: "Move Tab to", editable: true, hint: String::new(),
            query: String::new(), empty: String::new(), selected: 0,
            rows: vec![row(id)],
        });
        let page = Page::new(Kind::Move(tab));
        let mut transition = Transition::default();
        transition.update_buttons(Some(snapshot(first)));
        transition.arm(Some(0));
        assert!(transition.same_move_target(&page, &[row(first)]));
        assert!(!transition.same_move_target(&page, &[]));
        assert!(!transition.same_move_target(&page, &[Row::new(Action::Window(tab), "New Window", "")]));
        let other = Uuid::new_v4();
        assert!(!transition.same_move_target(&page, &[row(other)]));
        transition.update_buttons(Some(snapshot(other)));
        assert!(!transition.holding(0));
    }

    #[test]
    fn changed_directory_revision_cancels_even_when_labels_match() {
        let page = |revision| Snapshot::Value(value_page::Content {
            title: "Go to Directory", text: String::new(), placeholder: String::new(),
            empty: String::new(), selected: 0,
            rows: vec![value_page::Row {
                title: "src".into(), detail: String::new(), checked: false,
                action: value_page::Action::Folder(revision),
            }],
        });
        let id = Uuid::new_v4();
        assert!(page(id).same_button(&page(id), 0));
        assert!(!page(id).same_button(&page(Uuid::new_v4()), 0));
        assert!(!page(id).same_button(&page(id), 1));
    }

    #[test]
    fn scroll_stays_on_the_same_row_when_reversing_before_open_finishes() {
        let mut fade = Transition::default();
        let y = -4210.;
        for (from, to) in [(0.98, 0.99), (0.99, 1.), (0.987, 0.983), (1., 0.98)] {
            fade.scroll_scale = from;
            let source = gpui::point(px(-5.), px(y * from));
            fade.scroll.set_offset(source);
            let target = fade.offset_at(to);
            assert!((target.y - px(y * to)).abs() < px(0.001));
            assert_eq!(target.x, source.x);
            assert_eq!(fade.scroll.offset(), source);
        }
    }

    #[test]
    fn palette_eases_and_reverses_without_flashing() {
        let mut fade = Transition::default();
        let t = Instant::now();
        let step = Duration::from_millis(75);
        assert!(fade.frame(t, true, true));
        assert_eq!(fade.alpha, 0.);
        assert_eq!(fade.backdrop(), 0.);
        fade.last = Some(Snapshot::Root(String::new(), 0, Vec::new()));
        assert!(fade.frame(t + step, true, true));
        assert!((fade.backdrop() - 0.068464).abs() < 0.0001);
        assert!((fade.alpha - 0.68464).abs() < 0.0001);
        assert!(!fade.frame(t + step * 2, true, true));
        assert_eq!(fade.alpha, 1.);
        assert!(fade.frame(t + step * 3, false, true));
        assert!(fade.frame(t + step * 4, false, true));
        assert!((fade.backdrop() - 0.031536).abs() < 0.0001);
        assert!((fade.alpha - 0.31536).abs() < 0.0001);
        assert!(fade.frame(t + step * 4, true, true));
        assert!((fade.alpha - 0.31536).abs() < 0.0001);
        assert!(!fade.frame(t + step * 5, false, false));
        assert_eq!(fade.alpha, 0.);
        assert!(!fade.frame(t + step * 6, true, false));
        assert_eq!(fade.alpha, 1.);
    }
    #[test]
    fn first_fourteen_and_host_keywords() {
        use AppCommand::*;
        let root = FugueWorkspace::filtered_palette_items(
            "",
            &FuguePreferences {
                language: Language::English,
                tab_style: TabStyle::Above,
                ..Default::default()
            },
            &PaneActions::sample(),
        );
        assert_eq!(
            root.iter().take(14).map(|x| x.command).collect::<Vec<_>>(),
            [
                OpenSessionSwitcher,
                RenameSession,
                RenameTab,
                NewSession,
                NewSessionOnHost,
                NewLocalSession,
                AddRemoteHost,
                EditRemoteHost,
                ManageRemoteHosts,
                NewTab,
                GoToDirectory,
                NewWindow,
                MoveTabTo,
                CloseTab
            ]
        );
        for (q, cmd) in [
            ("本机", NewLocalSession),
            ("https", AddRemoteHost),
            ("改名", EditRemoteHost),
            ("new session on host", NewSessionOnHost),
        ] {
            assert!(
                FugueWorkspace::filtered_palette_items(
                    q,
                    &FuguePreferences {
                        language: Language::SimplifiedChinese,
                        tab_style: TabStyle::Above,
                        ..Default::default()
                    },
                    &PaneActions::sample(),
                )
                .iter()
                .any(|e| e.command == cmd),
                "{q}"
            );
        }
    }
}

#[cfg(all(test, windows))]
pub(crate) fn probe_server_move(client: Arc<FugueClient>) -> anyhow::Result<()> {
    client.fetch_info()?;
    assert!(client.supports_focus_order());
    let snap = client.create_session(Some("Move check"), None, 100, 30)?;
    let mut original = SessionModel::from_server_snapshot(&snap, client.clone())?;
    let src = original.id;
    original.new_tab()?;
    let background = original.tabs[0].id;
    let foreground = original.selected_tab;
    for muted in [true, false] {
        original.set_tab_muted(background, muted)?;
        original.move_tab(background, foreground)?;
        assert_eq!(original.selected_tab, foreground);
        let fresh = client.fetch_state()?;
        let server = fresh
            .sessions
            .iter()
            .find(|s| s.session_id == snap.session_id)
            .unwrap();
        assert_eq!(server.windows.len(), original.tabs.len());
        for (actual, expected) in server.windows.iter().zip(&original.tabs) {
            assert_eq!(Some(&actual.window_id), expected.server_window_id.as_ref());
            assert_eq!(actual.muted, expected.id == background && muted);
        }
    }
    let pane = original.focused_pane().unwrap().clone();
    let check = |model: &SessionModel, server_focus: Uuid, local_focus: Uuid| -> anyhow::Result<()> {
        let state = client.fetch_state()?;
        let active = model.active_tab().unwrap();
        let win = state
            .sessions
            .iter()
            .find(|s| s.session_id == snap.session_id)
            .unwrap()
            .windows
            .iter()
            .find(|w| Some(&w.window_id) == active.server_window_id.as_ref())
            .unwrap();
        assert_eq!(PaneLayout::from_protocol(&win.layout), active.layout);
        assert_eq!(win.zoomed_block_id, active.zoomed_pane.map(crate::floating::block));
        assert_eq!(active.focused_pane, local_focus);
        assert_eq!(win.focused_block_id, crate::floating::block(server_focus));
        assert_eq!(win.recent_focus.first(), Some(&crate::floating::block(local_focus)));
        Ok(())
    };
    for (index, d) in Direction::ALL.into_iter().enumerate() {
        original.split_focused(d)?;
        let added = original.focused_pane().unwrap();
        check(&original, added.id, added.id)?;
        if index == 0 {
            original.set_zoom(added.id, true);
            check(&original, added.id, added.id)?;
            assert!(original.select_tab_unzoomed(background));
            assert!(original.select_tab_unzoomed(foreground));
            assert_eq!(original.active_tab().unwrap().zoomed_pane, None);
            check(&original, added.id, added.id)?;
        }
        original.navigate(pane.id, true)?;
        check(&original, added.id, added.id)?;
        assert!(Arc::ptr_eq(&added, &original.focused_pane().unwrap()));
        // window.note_focus shares icon order without moving another client's cursor.
        original.navigate(pane.id, false)?;
        original.publish_focus();
        check(&original, added.id, pane.id)?;
        original.close_pane(added.id);
        check(&original, pane.id, pane.id)?;
    }
    pane_transfer::probe(&mut original, &client)?;
    // The drag probe moves this same PTY to a new tab and closes the source.
    assert!(Arc::ptr_eq(&pane, &original.focused_pane().unwrap()));
    let tab = original.selected_tab;
    let mut sessions = vec![original];
    assert!(move_tab(&mut sessions, tab, Some(src), None).is_err());
    assert_eq!(sessions[0].tabs.len(), 2);
    let dest = move_tab(&mut sessions, tab, None, None)?;
    assert_eq!(sessions.len(), 2);
    assert_eq!(sessions[1].id, dest);
    let server = client.fetch_state()?;
    let new = server
        .sessions
        .iter()
        .find(|s| s.session_id == format!("session:{dest}"))
        .unwrap();
    assert_eq!(
        new.windows[0].window_id,
        sessions[1].tabs[0].server_window_id.clone().unwrap()
    );
    // The independent window owns the entire new session. A rejected
    // destination cannot consume the source or open a replacement PTY.
    let mut independent = vec![sessions.pop().unwrap()];
    assert!(transfer_tab(
        &mut independent, Some(&mut sessions), tab, Some(Uuid::new_v4()), Some(0), None,
    ).is_err());
    assert!(Arc::ptr_eq(&pane, &independent[0].focused_pane().unwrap()));
    assert_eq!(sessions[0].tabs.len(), 1);
    // The only tab may still be dropped below the receiving sidebar.
    let received = transfer_tab(&mut independent, Some(&mut sessions), tab, None, None, None)?;
    assert!(independent.is_empty());
    assert_eq!(sessions[1].id, received);
    assert!(Arc::ptr_eq(&pane, &sessions[1].focused_pane().unwrap()));
    let received_id = sessions[1].server_session_id.clone().unwrap();
    let state = client.fetch_state()?;
    assert!(!state.sessions.iter().any(|s| s.session_id == format!("session:{dest}")));
    let received_session = state.sessions.iter().find(|s| s.session_id == received_id).unwrap();
    assert_eq!(received_session.windows.len(), 1);
    assert_eq!(Some(&received_session.windows[0].window_id), sessions[1].tabs[0].server_window_id.as_ref());
    independent.push(sessions.pop().unwrap());
    transfer_tab(&mut independent, Some(&mut sessions), tab, Some(src), Some(0), None)?;
    assert!(independent.is_empty());
    assert_eq!(sessions[0].tabs[0].id, tab);
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].selected_tab, tab);
    assert!(Arc::ptr_eq(&pane, &sessions[0].focused_pane().unwrap()));
    let server = client.fetch_state()?;
    assert!(!server
        .sessions
        .iter()
        .any(|s| s.session_id == format!("session:{dest}")));
    let restored = server
        .sessions
        .iter()
        .find(|s| s.session_id == snap.session_id)
        .unwrap();
    assert!(!server.sessions.iter().any(|s| s.session_id == received_id));
    assert_eq!(
        Some(&restored.windows[0].window_id),
        sessions[0].tabs[0].server_window_id.as_ref()
    );
    assert_eq!(
        server
            .sessions
            .iter()
            .find(|s| s.session_id == snap.session_id)
            .unwrap()
            .windows
            .len(),
        2
    );
    client.destroy_session(&snap.session_id);
    Ok(())
}
