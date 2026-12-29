//! A menu move transfers ownership of a live tab. A server-backed tear-off
//! instead uses the existing mirror group and shares its tabs with independent selections.
use super::*;

fn movable(sessions: &[SessionModel], tab: Uuid) -> bool {
    sessions
        .iter()
        .any(|s| (s.tabs.len() > 1 || sessions.len() > 1) && s.tabs.iter().any(|t| t.id == tab))
}

fn separate(sessions: &mut Vec<SessionModel>, tab: Uuid) -> anyhow::Result<Uuid> {
    use anyhow::{ensure, Context};
    ensure!(movable(sessions, tab), "No other tabs left in this window");
    let owner = sessions
        .iter()
        .find(|s| s.tabs.iter().any(|t| t.id == tab))
        .context("Missing tab")?;
    // Already a complete session. No window.move RPC is needed, and keeping
    // its ID preserves server metadata and the existing stream subscriptions.
    if owner.tabs.len() == 1 {
        return Ok(owner.id);
    }
    let name = owner.name.clone();
    host_palette::move_tab_named(sessions, tab, None, None, Some(&name))
}

impl FugueWorkspace {
    pub(super) fn can_present_tab(&self, tab: Uuid) -> bool {
        movable(&self.sessions, tab)
    }

    pub(super) fn can_mirror_tabs(&self) -> bool {
        !self.sessions.is_empty()
            && self
                .sessions
                .iter()
                .all(|s| s.client.as_ref().is_some_and(|c| c.is_connected()))
    }

    pub(super) fn independent_seed(&self, sessions: Vec<SessionModel>) -> mirrors::Seed {
        let (async_tx, rx) = mpsc::channel();
        let mut clients: Vec<Arc<FugueClient>> = Vec::new();
        for client in self
            .local_server
            .iter()
            .chain(self.remote_hosts.iter().filter_map(|h| h.client.as_ref()))
            .chain(sessions.iter().filter_map(|s| s.client.as_ref()))
        {
            if client.is_connected() && !clients.iter().any(|c| Arc::ptr_eq(c, client)) {
                forward_events(client.host_id, client.subscribe_events(), async_tx.clone(), Arc::downgrade(client));
                clients.push(client.clone());
            }
        }
        let mut guides = self.guides.clone();
        guides.retain(|id, _| sessions.iter().any(|s| s.tabs.iter().any(|t| t.id == *id)));
        mirrors::Seed {
            prefs: self.prefs.clone(),
            keymap: self.keymap.mirror(),
            guides,
            moved_find: Default::default(),
            active_session: sessions[0].id,
            sessions,
            local_server: self.local_server.clone(),
            local_server_info: self.local_server_info.clone(),
            remote_hosts: self.remote_hosts.clone(),
            registry: std::rc::Rc::new(std::cell::RefCell::new(
                self.registry.borrow().for_window(),
            )),
            async_tx,
            async_rx: std::rc::Rc::new(rx),
            group: Default::default(),
            structures: Default::default(),
        }
    }

    pub(super) fn present_tab(&mut self, tab: Uuid, w: &mut Window, cx: &mut Context<Self>) {
        self.present_tab_at(tab, None, w, cx)
    }

    pub(super) fn present_tab_at(
        &mut self, tab: Uuid, placement: Option<tearoff::Placement>, w: &mut Window, cx: &mut Context<Self>,
    ) {
        let opening = tearoff::Opening::for_tab(
            placement, self.prefs.motion, crate::config::reduce_motion(),
        );
        if !self.can_present_tab(tab) {
            opening.cancel(self);
            cx.notify();
            return;
        }
        // separate can change selected_tab before the session is detached.
        let previous = self.focused_pane().map(|p| p.id);
        match separate(&mut self.sessions, tab) {
            Ok(id) => self.present_session_at(id, opening, previous, w, cx),
            Err(error) => {
                opening.cancel(self);
                tracing::warn!("Could not move tab: {error}");
                self.status_toast = Some((
                    self.tr("The tab could not be moved.").into(),
                    std::time::Instant::now(),
                ));
                cx.notify();
            }
        }
    }

    pub(super) fn present_session(&mut self, id: Uuid, w: &mut Window, cx: &mut Context<Self>) {
        let previous = self.focused_pane().map(|p| p.id);
        self.present_session_at(id, tearoff::Opening::Standard, previous, w, cx)
    }

    fn present_session_at(
        &mut self,
        id: Uuid,
        opening: tearoff::Opening,
        previous: Option<Uuid>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.sessions.len() <= 1 {
            return;
        }
        let Some(index) = self.sessions.iter().position(|s| s.id == id) else {
            return;
        };
        let mut moved = self.sessions.remove(index);
        if self.active_session == id {
            self.active_session = self.sessions[index.min(self.sessions.len() - 1)].id;
        }
        moved.collapsed = false;
        let was_focused = previous.is_some_and(|pane| moved.panes.contains_key(&pane));
        // Never let the source's delayed blur release keys already pressed
        // on this same terminal object in the new window.
        if moved.panes.values().any(|p| self.terminal_focus.owns(p)) {
            self.update_terminal_focus(None);
        }
        let editors = find::Handoff::new(self.take_find_bars(moved.panes.keys().copied()));
        // Moving a background row must not dismiss the foreground editor.
        if !matches!(self.overlay, ActiveOverlay::Find { .. }) {
            self.overlay = ActiveOverlay::None;
        }
        self.hovered_tab = None;
        self.tab_preview.clear();
        self.filter_focused = false;
        self.follow_pane_change(previous);
        self.focus_handle.focus(w);
        let mut seed = self.independent_seed(vec![moved.clone()]);
        seed.moved_find = editors.clone();
        let guides = seed.guides.clone();
        self.guides.retain(|id, _| !guides.contains_key(id));
        let source = cx.weak_entity();
        let bounds = Self::next_window_bounds(w, cx);
        w.defer(cx, move |_, cx| {
            let result = desktop::open_presentation(seed, opening, Some(bounds), cx);
            if let Err(error) = result {
                tracing::warn!("Could not open independent window: {error}");
                // The server may already have completed window.move. Retain
                // that live session locally if native window creation fails.
                let _ = source.update(cx, |v, cx| {
                    opening.cancel(v);
                    if !v.sessions.iter().any(|s| s.id == id) {
                        v.sessions.insert(index.min(v.sessions.len()), moved);
                        v.guides.extend(guides);
                    }
                    v.find_bars.extend(editors.take());
                    if was_focused {
                        let current = v.focused_pane().map(|p| p.id);
                        v.active_session = id;
                        v.follow_pane_change(current);
                    }
                    v.status_toast = Some((
                        v.tr("The tab could not be moved.").into(),
                        std::time::Instant::now(),
                    ));
                    cx.notify();
                });
            }
        });
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn moving_uses_existing_streams_and_never_empties_the_source() {
        let (first, _wire) = TerminalPane::fixture_focus();
        let s = SessionModel::local_with_pane("Desktop".into(), first).unwrap();
        let original = s.selected_tab;
        let owner = s.id;
        let mut sessions = vec![s];
        assert!(separate(&mut sessions, original).is_err());
        assert!(separate(&mut sessions, Uuid::new_v4()).is_err());
        let (other, _other_wire) = TerminalPane::fixture_focus();
        let mut tab = crate::model::TabModel::single(other.id);
        tab.label = Some("Agent".into());
        let id = tab.id;
        sessions[0].tabs.push(tab);
        sessions[0].selected_tab = id;
        sessions[0].panes.insert(other.id, other.clone());
        let destination = separate(&mut sessions, id).unwrap();
        assert_ne!(destination, owner);
        assert_eq!(sessions[0].selected_tab, original);
        assert_eq!(sessions[1].name, "Desktop");
        assert_eq!(
            sessions[1].active_tab().unwrap().label.as_deref(),
            Some("Agent")
        );
        assert!(Arc::ptr_eq(&sessions[1].focused_pane().unwrap(), &other));
        assert!(!sessions[0].panes.contains_key(&other.id));
        assert_eq!(separate(&mut sessions, id).unwrap(), destination);
        assert_eq!(sessions.len(), 2);
    }
}
