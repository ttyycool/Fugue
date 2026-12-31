//! Shared icon order is independent of the local keyboard target and of the
//! focus history used when closing a pane. Matches WorkspaceTab.iconPaneIDs.
use super::{SessionModel, TabModel};
use fugue_protocol::ServerEvent;
use uuid::Uuid;

fn block_id(raw: &str) -> Option<Uuid> {
    Uuid::parse_str(raw.strip_prefix("block:").unwrap_or(raw)).ok()
}

#[derive(Clone, Default, PartialEq)]
pub(crate) struct SharedFocus {
    order: Vec<Uuid>,
    pending: bool,
}

impl SharedFocus {
    pub(super) fn snapshot(raw: &[String], supported: bool) -> Option<Self> {
        if !supported && raw.is_empty() {
            return None;
        }
        Some(Self {
            order: raw.iter().filter_map(|id| block_id(id)).collect(),
            pending: false,
        })
    }

    fn promote(&mut self, pane: Uuid) {
        self.order.retain(|id| *id != pane);
        self.order.insert(0, pane);
        // Same recent history bound as fugue-server's WindowRecord.
        self.order.truncate(16);
    }
}

impl TabModel {
    pub(crate) fn share_focus(&mut self) {
        self.shared_focus = Some(SharedFocus {
            order: vec![self.focused_pane],
            pending: false,
        });
    }

    pub(crate) fn local_focus_changed(&mut self, pane: Uuid) {
        if let Some(shared) = &mut self.shared_focus {
            shared.promote(pane);
            shared.pending = true;
        }
    }

    pub(crate) fn forget_shared_pane(&mut self, pane: Uuid) {
        if let Some(shared) = &mut self.shared_focus {
            shared.order.retain(|id| *id != pane);
        }
    }

    pub(crate) fn icon_panes(&self, limit: usize) -> Vec<Uuid> {
        let limit = limit.min(5);
        if limit == 0 {
            return vec![];
        }
        let live = self.pane_ids();
        let (shared, local) = match &self.shared_focus {
            Some(history) => (history.order.as_slice(), &[][..]),
            None => (&[][..], self.recent_focus.as_slice()),
        };
        let mut ids = Vec::with_capacity(limit);
        for id in shared
            .iter()
            .chain([&self.focused_pane])
            .chain(local)
            .chain(&live)
        {
            if live.contains(id) && !ids.contains(id) {
                ids.push(*id);
                if ids.len() == limit {
                    break;
                }
            }
        }
        ids
    }
}

impl SessionModel {
    /// The server may list windows we have not attached yet. Move only the
    /// matching tabs among their existing slots and keep selection by UUID.
    pub(crate) fn apply_tab_order(&mut self, order: &[String]) {
        let mut ranks = std::collections::HashMap::new();
        for (i, id) in order.iter().enumerate() {
            ranks.entry(id.as_str()).or_insert(i);
        }
        let mut slots = Vec::new();
        let mut sorted = Vec::new();
        for (i, tab) in self.tabs.iter().enumerate() {
            if let Some(&rank) = tab.server_window_id.as_deref().and_then(|id| ranks.get(id)) {
                slots.push(i);
                sorted.push((rank, i));
            }
        }
        sorted.sort_unstable();
        if sorted
            .iter()
            .map(|&(_, index)| index)
            .eq(slots.iter().copied())
        {
            return;
        }
        let tabs: Vec<_> = sorted
            .into_iter()
            .map(|(_, index)| self.tabs[index].clone())
            .collect();
        for (i, tab) in slots.into_iter().zip(tabs) {
            self.tabs[i] = tab;
        }
    }

    pub(crate) fn publish_focus(&mut self) {
        let Some(client) = &self.client else { return };
        for tab in &mut self.tabs {
            let Some(shared) = &mut tab.shared_focus else {
                continue;
            };
            if !std::mem::take(&mut shared.pending) || !client.supports_focus_order() {
                continue;
            }
            let Some(block) = self
                .panes
                .get(&tab.focused_pane)
                .and_then(|p| p.block_id.as_ref())
            else {
                continue;
            };
            client.queue_session_edit(
                "window.note_focus",
                serde_json::json!({"block_id":block}),
                |error| tracing::debug!("Could not report pane focus: {error}"),
            );
        }
    }
}

enum Change {
    Focus(Uuid),
    Muted(bool),
    Label(Option<String>),
}
pub(crate) struct TabUpdate {
    host: Option<Uuid>,
    session: String,
    window: String,
    change: Change,
}

impl TabUpdate {
    pub(crate) fn session(&self) -> (Option<Uuid>, &str) {
        (self.host, &self.session)
    }

    pub(crate) fn from_event(host: Option<Uuid>, event: ServerEvent) -> Option<Self> {
        let session = event.session_id?;
        let window = event.window_id?;
        let change = match event.event.as_str() {
            "window.label_changed" => {
                let label = event.payload["label"].as_str()?.trim();
                Change::Label((!label.is_empty()).then(|| label.to_owned()))
            }
            "window.focus_noted" => Change::Focus(block_id(event.block_id.as_deref()?)?),
            "window.muted_changed" if event.payload["window_id"].as_str() == Some(&window) => {
                Change::Muted(event.payload["muted"].as_bool()?)
            }
            _ => return None,
        };
        Some(Self {
            host,
            session,
            window,
            change,
        })
    }

    pub(crate) fn apply(self, sessions: &mut [SessionModel]) {
        let Some(session) = sessions.iter_mut().find(|s| {
            s.remote_host_id == self.host && s.server_session_id.as_ref() == Some(&self.session)
        }) else {
            return;
        };
        let Some(tab) = session
            .tabs
            .iter_mut()
            .find(|t| t.server_window_id.as_ref() == Some(&self.window))
        else {
            return;
        };
        match self.change {
            Change::Focus(id) => {
                if tab.pane_ids().contains(&id) {
                    if let Some(shared) = &mut tab.shared_focus {
                        shared.promote(id);
                    }
                }
            }
            Change::Muted(value) => tab.muted = value,
            Change::Label(value) => {
                tab.clear = None;
                tab.label = value;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::SplitAxis;

    fn pair() -> (TabModel, Uuid, Uuid) {
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        let mut tab = TabModel::single(a);
        tab.layout = tab.layout.split_leaf(a, SplitAxis::Columns, b);
        tab.server_window_id = Some("window:test".into());
        (tab, a, b)
    }

    #[test]
    fn snapshot_skips_removed_invalid_and_duplicate_panes() {
        let (mut tab, a, b) = pair();
        tab.shared_focus = SharedFocus::snapshot(
            &[
                "no id".into(),
                Uuid::new_v4().to_string(),
                crate::floating::block(b),
                b.to_string(),
            ],
            true,
        );
        assert_eq!(tab.icon_panes(5), [b, a]);
        assert_eq!(tab.icon_panes(1), [b]);
        assert!(tab.icon_panes(0).is_empty());
        assert!(!tab.shared_focus.as_ref().unwrap().pending);
        tab.remove_pane(b);
        assert_eq!(tab.icon_panes(3), [a]);
    }

    #[test]
    fn server_without_feature_keeps_local_order() {
        let (mut tab, a, b) = pair();
        tab.shared_focus = SharedFocus::snapshot(&[], false);
        tab.focus(b);
        assert!(tab.shared_focus.is_none());
        assert_eq!(tab.icon_panes(2), [b, a]);
    }

    #[test]
    fn only_new_local_focus_gets_published() {
        let (mut tab, a, b) = pair();
        tab.share_focus();
        tab.shared_focus.as_mut().unwrap().promote(b);
        tab.focus(a);
        assert_eq!(tab.icon_panes(2), [b, a]);
        assert!(!tab.shared_focus.as_ref().unwrap().pending);
        tab.focus(b);
        tab.focus(a);
        assert_eq!(tab.icon_panes(2), [a, b]);
        assert!(tab.shared_focus.unwrap().pending);
    }

    #[test]
    fn notices_are_scoped_and_do_not_move_the_local_keyboard_target() {
        let (mut tab, a, b) = pair();
        tab.share_focus();
        let host = Some(Uuid::new_v4());
        let mut sessions = [SessionModel {
            id: Uuid::new_v4(),
            server_session_id: Some("session:one".to_owned()),
            name: String::new(),
            cwd: String::new(),
            selected_tab: tab.id,
            tabs: vec![tab],
            collapsed: false,
            remote_host_id: host,
            remote_host_name: None,
            client: None,
            panes: Default::default(),
        }];
        let event = |session: &str, window: &str, pane: Uuid| ServerEvent {
            seq: 1,
            event: "window.focus_noted".into(),
            session_id: Some(session.into()),
            window_id: Some(window.into()),
            block_id: Some(crate::floating::block(pane)),
            payload: serde_json::json!({}),
        };
        let on_tab = || event("session:one", "window:test", b);
        for (source, msg) in [
            (None, on_tab()),
            (Some(Uuid::new_v4()), on_tab()),
            (host, event("session:two", "window:test", b)),
            (host, event("session:one", "window:other", b)),
            (host, event("session:one", "window:test", Uuid::new_v4())),
        ] {
            TabUpdate::from_event(source, msg)
                .unwrap()
                .apply(&mut sessions);
            assert_eq!(sessions[0].tabs[0].icon_panes(2), [a, b]);
        }
        TabUpdate::from_event(host, on_tab())
            .unwrap()
            .apply(&mut sessions);
        let muted = |id: &str| ServerEvent {
            event: "window.muted_changed".into(),
            block_id: None,
            payload: serde_json::json!({"window_id":id,"muted":true}),
            ..on_tab()
        };
        assert!(TabUpdate::from_event(host, muted("window:other")).is_none());
        TabUpdate::from_event(host, muted("window:test"))
            .unwrap()
            .apply(&mut sessions);
        let tab = &sessions[0].tabs[0];
        assert!(tab.muted);
        assert_eq!(tab.icon_panes(2), [b, a]);
        assert_eq!(tab.focused_pane, a);
        assert_eq!(tab.recent_focus, [a]);
        assert!(!tab.shared_focus.as_ref().unwrap().pending);
    }
    #[test]
    fn peer_labels_and_partial_tab_order_keep_selection_and_unlisted_slots() {
        let (a, _, _) = pair();
        let mut b = TabModel::single(Uuid::new_v4());
        b.server_window_id = Some("window:b".into());
        let local = TabModel::single(Uuid::new_v4());
        let (first, middle, last) = (a.id, local.id, b.id);
        let mut sessions = [SessionModel {
            id: Uuid::new_v4(),
            server_session_id: Some("session:one".to_owned()),
            name: String::new(),
            cwd: String::new(),
            selected_tab: first,
            tabs: vec![a, local, b],
            collapsed: false,
            remote_host_id: None,
            remote_host_name: None,
            client: None,
            panes: Default::default(),
        }];
        sessions[0].apply_tab_order(&[
            "window:b".into(),
            "window:missing".into(),
            "window:b".into(),
            "window:test".into(),
        ]);
        assert_eq!(
            sessions[0].tabs.iter().map(|t| t.id).collect::<Vec<_>>(),
            [last, middle, first]
        );
        for (label, expected) in [("  Review  ", Some("Review")), ("  ", None)] {
            let event = ServerEvent {
                seq: 1,
                event: "window.label_changed".into(),
                session_id: Some("session:one".into()),
                window_id: Some("window:test".into()),
                block_id: None,
                payload: serde_json::json!({"label":label}),
            };
            TabUpdate::from_event(None, event)
                .unwrap()
                .apply(&mut sessions);
            assert_eq!(sessions[0].selected_tab, first);
            assert_eq!(sessions[0].tabs[2].label.as_deref(), expected);
        }
    }
}
