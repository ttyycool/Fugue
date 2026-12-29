//! Move the existing terminal, keeping its PTY, scrollback and identity intact.
use super::*;
use crate::model::TabModel;
use anyhow::{ensure, Context as _};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct Source {
    session: Uuid,
    tab: Uuid,
    pane: Uuid,
}

impl Source {
    fn capture(session: &SessionModel) -> Option<Self> {
        let tab = session.active_tab()?;
        let pane = tab.focused_pane;
        (tab.id == session.selected_tab
            && tab.visible_ids().contains(&pane)
            && session.panes.contains_key(&pane))
        .then_some(Self {
            session: session.id,
            tab: tab.id,
            pane,
        })
    }

    fn accepts(self, session: &SessionModel, tab: &TabModel) -> bool {
        if tab.id == self.tab || session.id != self.session {
            return false;
        }
        let ids = tab.pane_ids();
        !ids.contains(&self.pane)
            && ids.contains(&tab.focused_pane)
            && ids.iter().all(|id| session.panes.contains_key(id))
    }
}

struct Move {
    tabs: Vec<TabModel>,
    selected: Uuid,
    receiver: Uuid,
}

// Work on copies of just the layouts until the server accepts the move.
// Never use close_pane here: that would destroy the process being moved.
fn plan(tabs: &[TabModel], source: Source, to: Option<Uuid>) -> anyhow::Result<Move> {
    let mut tabs = tabs.to_vec();
    let from = tabs
        .iter()
        .position(|tab| tab.id == source.tab)
        .context("Missing source tab")?;
    ensure!(
        tabs[from].focused_pane == source.pane && tabs[from].visible_ids().contains(&source.pane),
        "Source pane changed"
    );
    ensure!(
        tabs.iter()
            .all(|t| t.id == source.tab || !t.pane_ids().contains(&source.pane)),
        "Duplicate pane"
    );
    tabs[from].zoomed_pane = None;
    let empty = tabs[from].remove_pane(source.pane);
    if let Some(target) = to {
        ensure!(target != source.tab, "Already in that tab");
        let receiver = tabs
            .iter_mut()
            .find(|t| t.id == target)
            .context("Missing destination")?;
        ensure!(
            receiver.pane_ids().contains(&receiver.focused_pane),
            "Missing anchor"
        );
        receiver.split_at(
            receiver.focused_pane,
            Direction::Right,
            source.pane,
            Uuid::new_v4(),
        );
        if empty {
            tabs.remove(from);
        }
        Ok(Move {
            tabs,
            selected: target,
            receiver: target,
        })
    } else {
        ensure!(!empty, "A sole pane already has its own tab");
        let mut new = TabModel::single(source.pane);
        if tabs[from].server_window_id.is_some() {
            new.server_window_id = Some(format!("window:{}", new.id.to_string().to_uppercase()));
            if tabs[from].shared_focus.is_some() {
                new.share_focus();
            }
        }
        let receiver = new.id;
        tabs.push(new);
        Ok(Move {
            tabs,
            selected: source.tab,
            receiver,
        })
    }
}

fn transfer(
    session: &mut SessionModel,
    source: Source,
    destination: Option<Uuid>,
) -> anyhow::Result<()> {
    ensure!(Source::capture(session) == Some(source), "Source changed");
    if let Some(id) = destination {
        ensure!(
            session
                .tabs
                .iter()
                .any(|tab| tab.id == id && source.accepts(session, tab)),
            "Invalid destination"
        );
    }
    let next = plan(&session.tabs, source, destination)?;
    commit(session, source, destination, next)
}

// The pointer may have crossed into another tab, and its source need not
// have keyboard focus. Use the press identity, never the current selection.
pub(super) fn drop_across(
    session: &mut SessionModel,
    from: Uuid,
    pane: Uuid,
    destination: Option<(Uuid, Uuid, Direction)>,
) -> anyhow::Result<()> {
    let source = Source {
        session: session.id,
        tab: from,
        pane,
    };
    let mut tabs = session.tabs.clone();
    let sender = tabs
        .iter_mut()
        .find(|t| t.id == from)
        .context("Missing sender")?;
    ensure!(
        sender.layout.pane_ids().contains(&pane) && sender.layout.pane_ids().len() > 1,
        "Invalid source"
    );
    let next = if let Some((receiver, anchor, direction)) = destination {
        ensure!(
            receiver != from && !sender.remove_pane(pane),
            "Invalid receiver"
        );
        let tab = tabs
            .iter_mut()
            .find(|t| t.id == receiver)
            .context("Missing receiver")?;
        ensure!(
            tab.layout.pane_ids().contains(&anchor) && !tab.pane_ids().contains(&pane),
            "Missing destination pane"
        );
        tab.zoomed_pane = None;
        tab.split_at(anchor, direction, pane, Uuid::new_v4());
        Move {
            tabs,
            receiver,
            selected: receiver,
        }
    } else {
        let original = sender.focused_pane;
        sender.focused_pane = pane;
        let mut next = plan(&tabs, source, None)?;
        if pane != original {
            if let Some(t) = next.tabs.iter_mut().find(|t| t.id == from) {
                t.focus(original);
            }
        }
        next.selected = next.receiver;
        next
    };
    commit(session, source, destination.map(|d| d.0), next)
}

fn commit(
    session: &mut SessionModel,
    source: Source,
    destination: Option<Uuid>,
    next: Move,
) -> anyhow::Result<()> {
    if let Some(client) = &session.client {
        let target = next
            .tabs
            .iter()
            .find(|t| t.id == next.receiver)
            .context("Missing receiving tab")?;
        let window = target
            .server_window_id
            .as_deref()
            .context("Missing server window")?;
        let mut layouts = vec![];
        for tab in next
            .tabs
            .iter()
            .filter(|t| t.id == source.tab || t.id == next.receiver)
        {
            layouts.push(tab.layout_request().context("Missing server layout")?);
        }
        let mut params = serde_json::json!({
            "block_id":crate::floating::block(source.pane),"layouts":layouts
        });
        params[if destination.is_some() {
            "window_id"
        } else {
            "new_window_id"
        }] = window.into();
        let reply = client.call_rpc("block.move_to_window", params)?;
        ensure!(
            reply["ok"].as_bool() == Some(true) && reply["window_id"].as_str() == Some(window),
            "Unexpected window after transfer"
        );
    }
    session.tabs = next.tabs;
    session.selected_tab = next.selected;
    Ok(())
}

impl FugueWorkspace {
    pub(super) fn pane_source(&self) -> Option<Source> {
        Source::capture(self.active_session()?)
    }

    fn valid_destination(
        &self,
        session: &SessionModel,
        source: Source,
        tab: &TabModel,
        window: &Window,
    ) -> bool {
        source.accepts(session, tab)
            && PaneActions::for_tab(
                tab,
                self.floating_canvas(window),
                self.prefs.pane_style.gap_px(),
                window.scale_factor(),
                &self.prefs,
            )
            .allowed(AppCommand::SplitColumns)
    }
    pub(super) fn has_destination(&self, source: Source, window: &Window) -> bool {
        self.active_session().is_some_and(|s| {
            s.tabs
                .iter()
                .any(|t| self.valid_destination(s, source, t, window))
        })
    }
    pub(super) fn pane_destinations(
        &self,
        source: Source,
        window: &Window,
        query: &str,
    ) -> Vec<(Uuid, String)> {
        let Some(session) = self.active_session() else {
            return vec![];
        };
        if self.pane_source() != Some(source) {
            return vec![];
        }
        let query = query.to_lowercase();
        session
            .tabs
            .iter()
            .filter(|t| self.valid_destination(session, source, t, window))
            .filter_map(|tab| {
                let pane = session.panes.get(&tab.focused_pane)?;
                let title = tab
                    .label
                    .clone()
                    .unwrap_or_else(|| format!("{} {}", pane.program_title(), pane.short_cwd()));
                title
                    .to_lowercase()
                    .contains(&query)
                    .then_some((tab.id, title))
            })
            .collect()
    }

    pub(super) fn move_terminal(&mut self, source: Source, to: Option<Uuid>, window: &mut Window) {
        if self.pane_source() != Some(source) {
            return;
        }
        if let Some(id) = to {
            if !self.active_session().is_some_and(|s| {
                s.tabs
                    .iter()
                    .any(|tab| tab.id == id && self.valid_destination(s, source, tab, window))
            }) {
                return;
            }
        }
        let Some(session) = self.active_session_mut() else {
            return;
        };
        match transfer(session, source, to) {
            Ok(()) => {
                self.overlay = ActiveOverlay::None;
                self.palette_return = None;
                self.dismiss_activity_panel();
                self.filter_focused = false;
                self.resizing = None;
                self.float_motion = None;
                self.focus_handle.focus(window);
            }
            Err(e) => {
                tracing::warn!("Cannot move pane: {e}");
                self.status_toast = Some((
                    self.tr("The pane could not be moved.").into(),
                    std::time::Instant::now(),
                ));
            }
        }
    }
}

#[cfg(all(test, windows))]
pub(super) fn probe(session: &mut SessionModel, client: &Arc<FugueClient>) -> anyhow::Result<()> {
    let snapshot = |s: &SessionModel| -> anyhow::Result<()> {
        let state = client.fetch_state()?;
        let snap = state
            .sessions
            .iter()
            .find(|item| Some(&item.session_id) == s.server_session_id.as_ref())
            .unwrap();
        assert_eq!(snap.windows.len(), s.tabs.len());
        for tab in &s.tabs {
            let win = snap
                .windows
                .iter()
                .find(|w| Some(&w.window_id) == tab.server_window_id.as_ref())
                .unwrap();
            assert_eq!(PaneLayout::from_protocol(&win.layout), tab.layout);
            assert_eq!(
                win.focused_block_id,
                crate::floating::block(tab.focused_pane)
            );
            assert_eq!(win.floating.len(), tab.floating.len());
            for (actual, layer) in win.floating.iter().zip(&tab.floating) {
                assert_eq!(PaneLayout::from_protocol(&actual.layout), layer.layout);
                assert_eq!(actual.layer_id, layer.id);
            }
        }
        Ok(())
    };
    let previous = session.selected_tab;
    let original = session.focused_pane().unwrap();
    session.split_focused(Direction::Left)?;
    let moving = session.focused_pane().unwrap();
    let mut swapped = session.active_tab().unwrap().layout.clone();
    swapped.swap(moving.id, original.id);
    pane_drag::commit_layout(session, swapped)?;
    snapshot(session)?;
    drop_across(session, previous, original.id, None)?;
    let created = session.selected_tab;
    assert_ne!(previous, created);
    assert!(Arc::ptr_eq(&original, &session.focused_pane().unwrap()));
    snapshot(session)?;
    session.selected_tab = previous;
    session.split_focused(Direction::Right)?;
    let temporary = session.focused_pane().unwrap();
    drop_across(
        session,
        previous,
        moving.id,
        Some((created, original.id, Direction::Up)),
    )?;
    assert_eq!(session.selected_tab, created);
    assert!(Arc::ptr_eq(&moving, &session.focused_pane().unwrap()));
    snapshot(session)?;
    session.close_pane(temporary.id);
    let previous = created;
    let source = Source::capture(session).unwrap();
    transfer(session, source, None)?;
    let new = session.tabs.last().unwrap().id;
    assert_eq!(session.selected_tab, previous);
    assert!(Arc::ptr_eq(&original, &session.focused_pane().unwrap()));
    snapshot(session)?;
    session.selected_tab = new;
    let source = Source::capture(session).unwrap();
    // Simulate a target which another client has closed. The server must refuse
    // without a local commit, including the source tab's removal.
    let idx = session.tabs.iter().position(|t| t.id == previous).unwrap();
    let saved = session.tabs[idx]
        .server_window_id
        .replace(format!("window:{}", Uuid::new_v4()));
    let before = session.tabs.clone();
    assert!(transfer(session, source, Some(previous)).is_err());
    assert!(session.tabs == before);
    session.tabs[idx].server_window_id = saved;
    snapshot(session)?;
    transfer(session, source, Some(previous))?;
    snapshot(session)?;
    assert_eq!(session.selected_tab, previous);
    assert!(Arc::ptr_eq(&moving, &session.focused_pane().unwrap()));
    let canvas = Rect::new(0., 0., 1264., 740.);
    assert!(session
        .active_tab_mut()
        .unwrap()
        .toggle_float(canvas, 8., 12.));
    session.save_layers();
    session.new_tab()?;
    let joining = session.focused_pane().unwrap();
    let source = Source::capture(session).unwrap();
    transfer(session, source, Some(previous))?;
    snapshot(session)?;
    let tab = session.active_tab().unwrap();
    assert_eq!(tab.layout.pane_ids(), [original.id]);
    assert_eq!(tab.floating[0].layout.pane_ids(), [moving.id, joining.id]);
    let source = Source::capture(session).unwrap();
    transfer(session, source, None)?;
    snapshot(session)?;
    assert!(Arc::ptr_eq(&moving, &session.focused_pane().unwrap()));
    session.close_pane(joining.id);
    session.close_pane(moving.id);
    assert!(Arc::ptr_eq(&original, &session.focused_pane().unwrap()));
    snapshot(session)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source(t: &TabModel) -> Source {
        Source {
            session: Uuid::new_v4(),
            tab: t.id,
            pane: t.focused_pane,
        }
    }

    #[test]
    fn new_tab_retains_source_label_selection_and_surviving_pane() {
        let a = Uuid::new_v4();
        let mut tab = TabModel::single(a);
        tab.label = Some("Source".into());
        let b = Uuid::new_v4();
        tab.split(a, SplitAxis::Columns, b);
        tab.zoomed_pane = Some(b);
        let moved = plan(std::slice::from_ref(&tab), source(&tab), None).unwrap();
        assert_eq!(moved.selected, tab.id);
        assert_eq!(moved.tabs[0].label, tab.label);
        assert_eq!(moved.tabs[0].pane_ids(), [a]);
        assert_eq!(moved.tabs[0].focused_pane, a);
        assert_eq!(moved.tabs[0].zoomed_pane, None);
        assert_eq!(moved.tabs[1].pane_ids(), [b]);
        assert!(moved.tabs[1].label.is_none());
        assert_eq!(moved.tabs[1].id, moved.receiver);
        assert_eq!(tab.pane_ids(), [a, b]);
    }

    #[test]
    fn duplicate_titles_keep_distinct_ids_and_destination_ratio() {
        let moving = Uuid::new_v4();
        let tab = TabModel::single(moving);
        let mut first = TabModel::single(Uuid::new_v4());
        let mut second = TabModel::single(Uuid::new_v4());
        first.label = Some("Desktop".into());
        second.label = first.label.clone();
        let (left, right) = (second.focused_pane, Uuid::new_v4());
        let divider = Uuid::new_v4();
        second.split_at(left, Direction::Right, right, divider);
        second.resize_split(divider, 0.4);
        second.zoomed_pane = Some(right);
        let moved = plan(
            &[tab.clone(), first.clone(), second.clone()],
            source(&tab),
            Some(second.id),
        )
        .unwrap();
        assert_eq!(moved.selected, second.id);
        assert_eq!(moved.tabs.len(), 2);
        assert!(moved.tabs[0] == first);
        let target = &moved.tabs[1];
        assert_eq!(target.focused_pane, moving);
        assert_eq!(target.zoomed_pane, None);
        assert_eq!(target.pane_ids(), [left, right, moving]);
        let PaneLayout::Split {
            id,
            ratio,
            second: inner,
            ..
        } = &target.layout
        else {
            panic!()
        };
        assert_eq!((*id, *ratio), (divider, 0.4));
        assert!(
            matches!(inner.as_ref(),PaneLayout::Split{axis:SplitAxis::Columns,ratio,..} if *ratio==0.5)
        );
    }

    #[test]
    fn layer_transfer_drops_anchors_or_promotes_remainder() {
        let canvas = Rect::new(0., 0., 1264., 740.);
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        assert!(tab.toggle_float(canvas, 8., 12.));
        let mut other = TabModel::single(c);
        other.split(c, SplitAxis::Columns, d);
        assert!(other.toggle_float(canvas, 8., 12.));
        let moved = plan(&[tab.clone(), other.clone()], source(&tab), Some(other.id)).unwrap();
        assert!(moved.tabs[0].floating.is_empty());
        assert_eq!(moved.tabs[0].pane_ids(), [a]);
        assert_eq!(moved.tabs[1].layout.pane_ids(), [c]);
        assert_eq!(moved.tabs[1].floating[0].layout.pane_ids(), [d, b]);
        tab.focus(a);
        let detached = plan(std::slice::from_ref(&tab), source(&tab), None).unwrap();
        assert!(detached.tabs[0].floating.is_empty());
        assert_eq!(detached.tabs[0].pane_ids(), [b]);
        assert_eq!(detached.tabs[1].pane_ids(), [a]);
    }

    #[test]
    fn sole_pane_and_stale_operations_are_rejected() {
        let a = Uuid::new_v4();
        let mut tab = TabModel::single(a);
        let context = source(&tab);
        for target in [None, Some(tab.id), Some(Uuid::new_v4())] {
            assert!(plan(std::slice::from_ref(&tab), context, target).is_err());
        }
        tab.split(a, SplitAxis::Rows, Uuid::new_v4());
        assert!(plan(std::slice::from_ref(&tab), context, None).is_err());
        let short = PaneActions::for_tab(
            &tab,
            Rect::new(0., 0., 519., 650.),
            8.,
            1.,
            &FuguePreferences::default(),
        );
        assert!(!short.allowed(AppCommand::SplitColumns));
        assert!(short.allowed(AppCommand::MovePaneToNewTab));
        assert!(!short.allowed(AppCommand::MovePaneToTab));
    }
}
