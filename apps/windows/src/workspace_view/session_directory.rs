//! Resolve destinations from live workspaces without extending the life of
//! other windows, terminals or server subscriptions.
use super::*;
use gpui::{App, WindowHandle};
use std::collections::HashSet;

fn unique<'a>(sessions: impl IntoIterator<Item = &'a SessionModel>) -> Vec<&'a SessionModel> {
    let mut seen = HashSet::new();
    sessions.into_iter().filter(|s| seen.insert(s.id)).collect()
}

fn select_tab(session: &mut SessionModel, id: Uuid) -> bool {
    if !session.select_tab_unzoomed(id) {
        return false;
    }
    session.collapsed = false;
    true
}

// TabReordering.selectTabImmediately leaves the active title alone. Crossing
// sessions uses selectTabInSession, which also opens a folded destination.
pub(super) fn select_row(session: &mut SessionModel, active: Uuid, id: Uuid) -> bool {
    if session.id != active {
        select_tab(session, id)
    } else if session.selected_tab == id {
        session.tabs.iter().any(|tab| tab.id == id)
    } else {
        session.select_tab_unzoomed(id)
    }
}

impl FugueWorkspace {
    // A second top-level Settings window may remain open during navigation.
    // Only sheets, confirmations and unfinished edits need to keep the target.
    pub(super) fn destination_blocked(&self) -> bool {
        self.close_prompt.is_some()
            || self.paste_prompt.is_some()
            || self.path_panel.is_some()
            || self.settings_sheet_visible()
            || self.imports.alert(false)
            || matches!(
                self.overlay,
                ActiveOverlay::Settings(_)
                    | ActiveOverlay::EditHost(_)
                    | ActiveOverlay::InlineSession { .. }
                    | ActiveOverlay::Value { .. }
            )
    }

    pub(super) fn other_workspaces(&self, cx: &App) -> Vec<WindowHandle<Self>> {
        let mut peers = cx
            .windows()
            .into_iter()
            .filter(|h| h.window_id() != self.window_id)
            .filter_map(|h| h.downcast::<Self>())
            .collect::<Vec<_>>();
        peers.sort_unstable_by_key(|h| h.window_id().as_u64());
        peers
    }

    pub(super) fn open_sessions<'a>(&'a self, cx: &'a App) -> Vec<&'a SessionModel> {
        let others = self
            .other_workspaces(cx)
            .into_iter()
            .filter_map(|h| h.read(cx).ok())
            .filter(|v| !std::rc::Rc::ptr_eq(&v.mirrors, &self.mirrors))
            .flat_map(|v| &v.sessions);
        unique(self.sessions.iter().chain(others))
    }

    fn reveal_destination(
        &mut self,
        id: Uuid,
        tab: Option<Uuid>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(session) = self.sessions.iter_mut().find(|s| s.id == id) else {
            return false;
        };
        if tab.is_some_and(|t| !select_tab(session, t)) {
            return false;
        }
        self.active_session = id;
        self.focus_destination(w);
        cx.notify();
        true
    }

    pub(super) fn focus_destination(&mut self, w: &mut Window) {
        self.leave_directory();
        self.dismiss_activity_panel();
        self.filter_focused = false;
        self.footer.dismiss();
        self.tab_preview.clear();
        self.focus_handle.focus(w);
        self.focus_navigation_target(w);
    }

    fn leave_directory(&mut self) {
        self.blur_find();
        self.palette_query.blur();
        self.palette_mouse = None;
        self.palette_return = None;
        self.overlay = ActiveOverlay::None;
        self.hovered_tab = None;
    }

    pub(super) fn visit_destination(
        &mut self,
        id: Uuid,
        tab: Option<Uuid>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.sessions.iter().any(|s| s.id == id) {
            self.reveal_destination(id, tab, w, cx);
            return;
        }
        // A session may have moved since the row was drawn. Prefer an already
        // visible copy in its mirror group, and resolve IDs again at activation.
        let destination = self
            .other_workspaces(cx)
            .into_iter()
            .filter_map(|handle| {
                let other = handle.read(cx).ok()?;
                let s = other.sessions.iter().find(|s| s.id == id)?;
                if tab.is_some_and(|tab| !s.tabs.iter().any(|t| t.id == tab)) {
                    return None;
                }
                let rank = (
                    other.destination_blocked(),
                    other.active_session != id,
                    tab.is_some_and(|t| s.selected_tab != t),
                );
                Some((rank, handle))
            })
            .min_by_key(|(rank, _)| *rank);
        let Some((_, handle)) = destination else {
            cx.notify();
            return;
        };
        let visited = handle
            .update(cx, |other, win, cx| {
                // Never discard a pending confirmation or operate behind a sheet.
                if other.destination_blocked() {
                    if other.settings_sheet_visible() {
                        if let Some(settings) = other.settings_window {
                            let _ = settings.update(cx, |_, w, cx| hotkey::show(w, cx));
                            return false;
                        }
                    }
                    hotkey::show(win, cx);
                    return false;
                }
                let found = other.reveal_destination(id, tab, win, cx);
                if found {
                    hotkey::show(win, cx);
                }
                found
            })
            .unwrap_or(false);
        if visited {
            self.leave_directory();
        }
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn session() -> SessionModel {
        SessionModel {
            id: Uuid::new_v4(),
            server_session_id: None,
            name: "Build".into(),
            cwd: String::new(),
            tabs: vec![],
            selected_tab: Uuid::nil(),
            collapsed: false,
            remote_host_id: None,
            remote_host_name: None,
            client: None,
            panes: HashMap::new(),
        }
    }

    #[test]
    fn explicit_selection_reveals_all_panes_even_on_current_tab_and_ignores_stale_ids() {
        let mut s = session();
        let pane = Uuid::new_v4();
        let mut tab = crate::model::TabModel::single(pane);
        tab.zoomed_pane = Some(pane);
        let id = tab.id;
        s.tabs.push(tab);
        s.selected_tab = id;
        s.collapsed = true;
        assert!(!select_tab(&mut s, Uuid::new_v4()));
        assert!(s.collapsed && s.selected_tab == id);
        assert_eq!(s.tabs[0].zoomed_pane, Some(pane));
        assert!(select_tab(&mut s, id));
        assert!(!s.collapsed);
        assert_eq!(s.tabs[0].zoomed_pane, None);
    }

    #[test]
    fn reselecting_a_title_keeps_zoom_but_entering_another_session_expands_its_tab() {
        let mut s = session();
        let pane = Uuid::new_v4();
        let mut tab = crate::model::TabModel::single(pane);
        tab.zoomed_pane = Some(pane);
        let id = tab.id;
        let owner = s.id;
        s.tabs.push(tab);
        s.selected_tab = id;
        s.collapsed = true;
        assert!(select_row(&mut s, owner, id));
        assert_eq!(s.tabs[0].zoomed_pane, Some(pane));
        let other = Uuid::new_v4();
        assert!(!select_row(&mut s, other, Uuid::new_v4()));
        assert!(s.collapsed);
        assert_eq!(s.tabs[0].zoomed_pane, Some(pane));
        assert!(select_row(&mut s, other, id));
        assert!(!s.collapsed);
        assert_eq!(s.tabs[0].zoomed_pane, None);
        assert_eq!(s.tabs[0].focused_pane, pane);
    }

    #[test]
    fn local_copy_wins_while_distinct_namesakes_keep_their_order() {
        let first = session();
        let mut second = first.clone();
        second.id = Uuid::new_v4();
        second.remote_host_name = Some("Staging".into());
        let mirror = first.clone();
        let mirrored_second = second.clone();
        let list = unique([&first, &mirror, &second, &mirrored_second]);
        assert_eq!(list.len(), 2);
        assert!(std::ptr::eq(list[0], &first));
        assert!(std::ptr::eq(list[1], &second));
    }
}
