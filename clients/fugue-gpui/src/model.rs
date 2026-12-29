mod focus_order;
pub(crate) use focus_order::TabUpdate;
use crate::config::RemoteHostRecord;
use crate::remote::{FugueClient, ServerInfoSummary};
use crate::terminal::TerminalPane;
use fugue_protocol::{LayoutNode, SessionSnapshot};
use std::collections::HashMap;
use std::sync::Arc;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum SplitAxis {
    Columns,
    Rows,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Left,
    Right,
    Up,
    Down,
}

impl Direction {
    pub const ALL: [Self; 4] = [Self::Left, Self::Right, Self::Up, Self::Down];
    pub fn axis(self) -> SplitAxis {
        match self {
            Self::Left | Self::Right => SplitAxis::Columns,
            Self::Up | Self::Down => SplitAxis::Rows,
        }
    }
    pub fn before(self) -> bool {
        matches!(self, Self::Left | Self::Up)
    }
    pub fn wire(self) -> &'static str {
        match self {
            Self::Left => "left",
            Self::Right => "right",
            Self::Up => "up",
            Self::Down => "down",
        }
    }
}

impl From<SplitAxis> for Direction {
    fn from(axis: SplitAxis) -> Self {
        match axis {
            SplitAxis::Columns => Self::Right,
            SplitAxis::Rows => Self::Down,
        }
    }
}

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum PaneLayout {
    Leaf(Uuid),
    Split {
        id: Uuid,
        axis: SplitAxis,
        ratio: f32,
        first: Box<PaneLayout>,
        second: Box<PaneLayout>,
    },
}

impl PaneLayout {
    pub fn pane_ids(&self) -> Vec<Uuid> {
        match self {
            PaneLayout::Leaf(id) => vec![*id],
            PaneLayout::Split { first, second, .. } => {
                let mut v = first.pane_ids();
                v.extend(second.pane_ids());
                v
            }
        }
    }

    pub fn split_leaf(&self, target: Uuid, axis: SplitAxis, new_pane: Uuid) -> Self {
        self.split_at(target, axis.into(), new_pane, Uuid::new_v4())
    }

    pub fn split_at(
        &self,
        target: Uuid,
        direction: Direction,
        new_pane: Uuid,
        divider: Uuid,
    ) -> Self {
        match self {
            PaneLayout::Leaf(id) if *id == target => PaneLayout::Split {
                id: divider,
                axis: direction.axis(),
                ratio: 0.5,
                first: Box::new(PaneLayout::Leaf(if direction.before() {
                    new_pane
                } else {
                    *id
                })),
                second: Box::new(PaneLayout::Leaf(if direction.before() {
                    *id
                } else {
                    new_pane
                })),
            },
            PaneLayout::Leaf(id) => PaneLayout::Leaf(*id),
            PaneLayout::Split {
                id,
                axis: a,
                ratio,
                first,
                second,
            } => PaneLayout::Split {
                id: *id,
                axis: *a,
                ratio: *ratio,
                first: Box::new(first.split_at(target, direction, new_pane, divider)),
                second: Box::new(second.split_at(target, direction, new_pane, divider)),
            },
        }
    }

    pub fn swap(&mut self, a: Uuid, b: Uuid) {
        match self {
            Self::Leaf(id) if *id == a => *id = b,
            Self::Leaf(id) if *id == b => *id = a,
            Self::Leaf(_) => {}
            Self::Split { first, second, .. } => {
                first.swap(a, b);
                second.swap(a, b);
            }
        }
    }

    pub fn remove_leaf(&self, target: Uuid) -> Option<Self> {
        match self {
            PaneLayout::Leaf(id) => {
                if *id == target {
                    None
                } else {
                    Some(PaneLayout::Leaf(*id))
                }
            }
            PaneLayout::Split {
                id,
                axis,
                ratio,
                first,
                second,
            } => match (first.remove_leaf(target), second.remove_leaf(target)) {
                (Some(l), Some(r)) => Some(PaneLayout::Split {
                    id: *id,
                    axis: *axis,
                    ratio: *ratio,
                    first: Box::new(l),
                    second: Box::new(r),
                }),
                (Some(only), None) | (None, Some(only)) => Some(only),
                (None, None) => None,
            },
        }
    }

    // As on macOS, a perpendicular split occupies one region along this axis.
    fn regions(&self, along: SplitAxis) -> usize {
        match self {
            Self::Split {
                axis,
                first,
                second,
                ..
            } if *axis == along => first.regions(along) + second.regions(along),
            _ => 1,
        }
    }

    pub fn balance_unpinned(&mut self, pinned: &std::collections::HashSet<Uuid>) {
        if let Self::Split {
            id,
            axis,
            ratio,
            first,
            second,
        } = self
        {
            if !pinned.contains(id) {
                let a = first.regions(*axis);
                let b = second.regions(*axis);
                *ratio = a as f32 / (a + b) as f32;
            }
            first.balance_unpinned(pinned);
            second.balance_unpinned(pinned);
        }
    }

    pub fn balanced(&self) -> Self {
        let mut tree = self.clone();
        tree.balance_unpinned(&Default::default());
        tree
    }

    pub fn resize(&mut self, split: Uuid, value: f32) -> bool {
        match self {
            Self::Leaf(_) => false,
            Self::Split {
                id,
                ratio,
                first,
                second,
                ..
            } => {
                if *id == split {
                    if !value.is_finite() {
                        return false;
                    }
                    *ratio = value.clamp(0.05, 0.95);
                    true
                } else {
                    first.resize(split, value) || second.resize(split, value)
                }
            }
        }
    }

    pub fn from_protocol(node: &LayoutNode) -> Self {
        match node {
            LayoutNode::Terminal { block_id } => {
                let id = block_id
                    .strip_prefix("block:")
                    .and_then(|s| Uuid::parse_str(s).ok())
                    .unwrap_or_else(Uuid::new_v4);
                PaneLayout::Leaf(id)
            }
            LayoutNode::Split {
                split_id,
                axis,
                ratio,
                first,
                second,
            } => PaneLayout::Split {
                id: Uuid::parse_str(split_id).unwrap_or_else(|_| Uuid::new_v4()),
                axis: match axis {
                    fugue_protocol::SplitAxis::Columns => SplitAxis::Columns,
                    fugue_protocol::SplitAxis::Rows => SplitAxis::Rows,
                },
                ratio: (*ratio as f32).clamp(0.05, 0.95),
                first: Box::new(Self::from_protocol(first)),
                second: Box::new(Self::from_protocol(second)),
            },
        }
    }
}

#[derive(Clone, PartialEq)]
pub struct TabModel {
    pub id: Uuid,
    pub(crate) clear: Option<crate::session_clear::Clear>,
    pub label: Option<String>,
    pub server_window_id: Option<String>,
    pub pinned_dividers: std::collections::HashSet<Uuid>,
    pub autobalance: bool,
    pub layout: PaneLayout,
    pub floating: Vec<crate::floating::Layer>,
    pub last_minimized: Vec<String>,
    pub recent_focus: Vec<Uuid>,
    pub(crate) shared_focus: Option<focus_order::SharedFocus>,
    pub focused_pane: Uuid,
    pub zoomed_pane: Option<Uuid>,
    pub muted: bool,
}

impl TabModel {
    pub fn single(pane_id: Uuid) -> Self {
        Self {
            id: Uuid::new_v4(),
            label: None,
            clear: None,
            server_window_id: None,
            pinned_dividers: Default::default(),
            autobalance: true,
            layout: PaneLayout::Leaf(pane_id),
            floating: vec![],
            last_minimized: vec![],
            recent_focus: vec![pane_id],
            shared_focus: None,
            focused_pane: pane_id,
            zoomed_pane: None,
            muted: false,
        }
    }

    // A peer can zoom a different block without updating focused_block_id.
    // Resolve presentation and keyboard input together, without publishing
    // a local focus change back to the server.
    pub(crate) fn resolve_snapshot_focus(
        &mut self,
        previous: Option<Uuid>,
        attached: impl Fn(Uuid) -> bool,
    ) -> bool {
        let visible = self.visible_ids();
        let available = |id: &Uuid| visible.contains(id) && attached(*id);
        self.zoomed_pane = self.zoomed_pane.filter(available);
        let Some(focus) = self.zoomed_pane
            .or_else(|| previous.filter(available))
            .or_else(|| Some(self.focused_pane).filter(available))
            .or_else(|| visible.iter().copied().find(|id| attached(*id)))
        else {
            return false;
        };
        self.focused_pane = focus;
        self.recent_focus.retain(|id| *id != focus);
        self.recent_focus.insert(0, focus);
        true
    }

    pub fn layout_request(&self) -> Option<serde_json::Value> {
        let window = self.server_window_id.as_deref()?;
        Some(serde_json::json!({
            "window_id":window,
            "layout":self.layout.to_protocol(),
            "focused_block_id":crate::floating::block(self.focused_pane),
            "floating":self.floating.iter().map(|l|l.snapshot()).collect::<Vec<_>>(),
        }))
    }

    pub fn display_title(&self, panes: &HashMap<Uuid, Arc<TerminalPane>>) -> String {
        if let Some(lbl) = self.label.as_deref().filter(|s| !s.trim().is_empty()) {
            return lbl.to_string();
        }
        if let Some(p) = panes.get(&self.focused_pane) {
            return p.program_title();
        }
        "Terminal".to_string()
    }
}

#[derive(Clone)]
pub struct SessionModel {
    pub id: Uuid,
    pub server_session_id: Option<String>,
    pub name: String,
    pub cwd: String,
    pub tabs: Vec<TabModel>,
    pub selected_tab: Uuid,
    pub collapsed: bool,
    pub remote_host_id: Option<Uuid>,
    pub remote_host_name: Option<String>,
    pub client: Option<Arc<FugueClient>>,
    pub panes: HashMap<Uuid, Arc<TerminalPane>>,
}

impl SessionModel {
    pub fn new_local(name: String, cwd: Option<String>) -> anyhow::Result<Self> {
        Self::local_with_pane(name, TerminalPane::spawn_local(cwd, 100, 30)?)
    }

    pub(crate) fn local_with_pane(name: String, pane: Arc<TerminalPane>) -> anyhow::Result<Self> {
        let pane_id = pane.id;
        let resolved_cwd = pane.cwd.lock().unwrap().clone();
        let tab = TabModel::single(pane_id);
        let tab_id = tab.id;
        let mut panes = HashMap::new();
        panes.insert(pane_id, pane);
        Ok(Self {
            id: Uuid::new_v4(),
            server_session_id: None,
            name,
            cwd: resolved_cwd,
            tabs: vec![tab],
            selected_tab: tab_id,
            collapsed: false,
            remote_host_id: None,
            remote_host_name: None,
            client: None,
            panes,
        })
    }

    pub fn from_server_snapshot(
        snap: &SessionSnapshot,
        client: Arc<FugueClient>,
    ) -> anyhow::Result<Self> {
        Self::load_snapshot(snap, client, &HashMap::new())
    }

    pub(crate) fn load_snapshot(
        snap: &SessionSnapshot,
        client: Arc<FugueClient>,
        existing: &HashMap<Uuid, Arc<TerminalPane>>,
    ) -> anyhow::Result<Self> {
        client.follow_relays(&snap.session_id);
        let sess_uuid = snap
            .session_id
            .strip_prefix("session:")
            .and_then(|s| Uuid::parse_str(s).ok())
            .unwrap_or_else(Uuid::new_v4);
        let mut panes = HashMap::new();
        let mut tabs = Vec::new();
        for win in &snap.windows {
            let mut attached = std::collections::HashSet::new();
            for b in &win.blocks {
                let kept = b.block_id.strip_prefix("block:")
                    .and_then(|raw| Uuid::parse_str(raw).ok())
                    .and_then(|id| existing.get(&id))
                    .filter(|p| p.block_id.as_ref() == Some(&b.block_id));
                if let Some(pane) = kept {
                    attached.insert(pane.id);
                    panes.insert(pane.id, pane.clone());
                } else if let Ok(pane) = TerminalPane::attach_server_block(client.clone(), b) {
                    attached.insert(pane.id);
                    panes.insert(pane.id, pane);
                }
            }
            let parse_block = |id: &str| Uuid::parse_str(id.strip_prefix("block:")?).ok();
            let mut tab = TabModel {
                id: win.window_id.strip_prefix("window:")
                    .and_then(|s| Uuid::parse_str(s).ok())
                    .unwrap_or_else(Uuid::new_v4),
                clear: None,
                server_window_id: Some(win.window_id.clone()),
                label: (!win.label.trim().is_empty()).then(|| win.label.clone()),
                pinned_dividers: Default::default(),
                autobalance: true,
                layout: PaneLayout::from_protocol(&win.layout),
                floating: win.floating.iter().map(crate::floating::Layer::from_snapshot).collect(),
                last_minimized: vec![],
                recent_focus: vec![],
                shared_focus: focus_order::SharedFocus::snapshot(
                    &win.recent_focus, client.supports_focus_order(),
                ),
                focused_pane: parse_block(&win.focused_block_id).unwrap_or_default(),
                zoomed_pane: win.zoomed_block_id.as_deref().and_then(parse_block),
                muted: win.muted,
            };
            if tab.resolve_snapshot_focus(None, |id| attached.contains(&id)) {
                tabs.push(tab);
            }
        }
        if tabs.is_empty() {
            anyhow::bail!("Remote session `{}` has no attachable windows", snap.label);
        }
        let selected_tab = snap
            .active_window_id
            .as_deref()
            .and_then(|w| w.strip_prefix("window:"))
            .and_then(|s| Uuid::parse_str(s).ok())
            .filter(|id| tabs.iter().any(|t| t.id == *id))
            .unwrap_or(tabs[0].id);

        Ok(Self {
            id: sess_uuid,
            server_session_id: Some(snap.session_id.clone()),
            name: if snap.label.trim().is_empty() {
                "Session".to_string()
            } else {
                snap.label.clone()
            },
            cwd: snap.cwd.clone(),
            tabs,
            selected_tab,
            collapsed: false,
            remote_host_id: client.host_id,
            remote_host_name: client.host_name.clone(),
            client: Some(client),
            panes,
        })
    }

    // WorkspaceSessionDomain has one zoom per session. A server snapshot may
    // also carry a zoom for an inactive window. Clear both on local selection,
    // without echoing a snapshot or expanding a collapsed session on close.
    pub(crate) fn select_tab_unzoomed(&mut self, id: Uuid) -> bool {
        if !self.tabs.iter().any(|tab| tab.id == id) {
            return false;
        }
        if self.selected_tab != id {
            self.clear_tab_zoom(self.selected_tab);
        }
        self.clear_tab_zoom(id);
        self.selected_tab = id;
        true
    }

    // A direct focus request for the already zoomed pane keeps it zoomed.
    // Explicit tab selections instead call select_tab_unzoomed first.
    pub(crate) fn focus_in_tab(&mut self, id: Uuid, pane: Uuid) -> bool {
        let Some(index) = self.tabs.iter().position(|tab| tab.id == id && tab.pane_ids().contains(&pane)) else {
            return false;
        };
        if self.selected_tab != id || self.tabs[index].zoomed_pane.is_some_and(|p| p != pane) {
            self.select_tab_unzoomed(id);
        }
        self.tabs[index].focus(pane);
        true
    }

    pub(crate) fn clear_tab_zoom(&mut self, id: Uuid) {
        let Some(tab) = self.tabs.iter_mut().find(|tab| tab.id == id) else { return };
        if let Some(pane) = tab.zoomed_pane.take() {
            if tab.server_window_id.is_some() {
                self.publish_zoom(pane, false);
            }
        }
    }

    pub(crate) fn select_after_removal(&mut self, removed: Uuid, index: usize) {
        if self.selected_tab == removed && !self.tabs.is_empty() {
            self.select_tab_unzoomed(self.tabs[index.min(self.tabs.len() - 1)].id);
        }
    }

    // WorkspaceSessionDomain.nextTab selects even the only tab. Unlike
    // clicking its title again, this exits pane zoom and retains pane focus.
    pub(crate) fn cycle_tab(&mut self, direction: isize) -> bool {
        let Some(index) = self.tabs.iter().position(|t| t.id == self.selected_tab) else {
            return false;
        };
        let next = (index as isize + direction).rem_euclid(self.tabs.len() as isize);
        self.choose_tab(next as i32)
    }

    // AppKit uses zero-based menu tags, with -1 always targeting the last tab.
    pub fn choose_tab(&mut self, tag: i32) -> bool {
        let Some(tab) = (if tag == -1 {
            self.tabs.last()
        } else {
            usize::try_from(tag).ok().and_then(|i| self.tabs.get(i))
        }) else {
            return false;
        };
        self.select_tab_unzoomed(tab.id);
        self.collapsed = false;
        true
    }

    pub fn active_tab(&self) -> Option<&TabModel> {
        self.tabs
            .iter()
            .find(|t| t.id == self.selected_tab)
            .or_else(|| self.tabs.first())
    }

    pub fn active_tab_mut(&mut self) -> Option<&mut TabModel> {
        let sel = self.selected_tab;
        if let Some(idx) = self.tabs.iter().position(|t| t.id == sel) {
            return self.tabs.get_mut(idx);
        }
        self.tabs.first_mut()
    }

    pub fn focused_pane(&self) -> Option<Arc<TerminalPane>> {
        let tab = self.active_tab()?;
        self.panes.get(&tab.focused_pane).cloned()
    }

    pub fn new_tab(&mut self) -> anyhow::Result<()> {
        self.new_tab_at(None)
    }

    pub fn new_tab_at(&mut self, directory: Option<String>) -> anyhow::Result<()> {
        if let Some(path) = directory.as_deref().filter(|_| self.remote_host_id.is_none()) {
            anyhow::ensure!(
                std::path::Path::new(path).is_dir(),
                "Folder no longer exists"
            );
        }
        let mut server_window_id = None;
        let pane = if let (Some(client), Some(sess_id)) =
            (self.client.clone(), self.server_session_id.as_deref())
        {
            let b = client.new_window(sess_id, directory.as_deref(), 100, 30)?;
            server_window_id = Some(b.window_id.clone());
            TerminalPane::attach_server_block(client, &b)?
        } else {
            let cwd = directory
                .or_else(|| self.focused_pane().map(|p| p.cwd.lock().unwrap().clone()))
                .unwrap_or_else(|| self.cwd.clone());
            TerminalPane::spawn_local(Some(cwd), 100, 30)?
        };
        self.add_created_tab(pane, server_window_id, true);
        Ok(())
    }

    pub(crate) fn add_created_tab(
        &mut self, pane: Arc<TerminalPane>, server_window_id: Option<String>, select: bool,
    ) {
        // A structure notification can reach another subscriber before the
        // reply to window.new. Reuse the existing tab in that case.
        if let Some(existing) = self.tabs.iter().find(|tab| {
            server_window_id.is_some() && tab.server_window_id == server_window_id
        }) {
            if select {
                self.select_tab_unzoomed(existing.id);
                self.collapsed = false;
            }
            return;
        }
        let pid = pane.id;
        self.panes.insert(pid, pane);
        let mut tab = TabModel::single(pid);
        tab.server_window_id = server_window_id;
        if self.client.as_ref().is_some_and(|client| client.supports_focus_order()) {
            tab.share_focus();
        }
        let id = tab.id;
        self.tabs.push(tab);
        if select {
            self.select_tab_unzoomed(id);
            self.collapsed = false;
        }
    }

    pub fn navigate(&mut self, target: Uuid, moving: bool) -> anyhow::Result<()> {
        let Some(tab) = self.active_tab() else {
            return Ok(());
        };
        let from = tab.focused_pane;
        if from == target || !tab.visible_ids().contains(&target) {
            return Ok(());
        }
        let layer = tab.layer_index(from);
        if moving && (tab.zoomed_pane.is_some() || tab.layer_index(target) != layer) {
            return Ok(());
        }
        // Directional focus is local. Only moving panes requires a swap.
        if !moving {
            self.focus_in_tab(tab.id, target);
            return Ok(());
        }
        if let Some(client) = &self.client {
            use crate::floating::block;
            client.call_rpc(
                "block.swap",
                serde_json::json!({"block_id":block(from),"other_block_id":block(target)}),
            )?;
        }
        if let Some(tab) = self.active_tab_mut() {
            let tree = match layer {
                Some(i) => &mut tab.floating[i].layout,
                None => &mut tab.layout,
            };
            tree.swap(from, target);
        }
        Ok(())
    }

    pub fn split_focused(&mut self, direction: impl Into<Direction>) -> anyhow::Result<()> {
        let direction = direction.into();
        let divider = Uuid::new_v4();
        let focused_id = match self.active_tab() {
            Some(t) => t.focused_pane,
            None => return Ok(()),
        };
        let new_pane = if let Some(client) = self.client.clone() {
            let anchor_block = self
                .panes
                .get(&focused_id)
                .and_then(|p| p.block_id.clone())
                .ok_or_else(|| anyhow::anyhow!("Missing server block_id"))?;
            let b = client.split_block(&anchor_block, direction.wire(), divider)?;
            TerminalPane::attach_server_block(client, &b)?
        } else {
            let cwd = self
                .panes
                .get(&focused_id)
                .map(|p| p.cwd.lock().unwrap().clone())
                .unwrap_or_else(|| self.cwd.clone());
            TerminalPane::spawn_local(Some(cwd), 80, 24)?
        };
        let new_id = new_pane.id;
        self.panes.insert(new_id, new_pane);
        if let Some(tab) = self.active_tab_mut() {
            tab.split_at(focused_id, direction, new_id, divider);
        }
        Ok(())
    }

    pub fn close_pane(&mut self, pane_id: Uuid) -> bool {
        if let Some(pane) = self.panes.remove(&pane_id) {
            pane.close_and_destroy();
        }
        let Some(tab_idx) = self
            .tabs
            .iter()
            .position(|t| t.pane_ids().contains(&pane_id))
        else {
            return self.tabs.is_empty();
        };
        if self.tabs[tab_idx].close_leaf(pane_id) {
            let id = self.tabs[tab_idx].id;
            self.tabs.remove(tab_idx);
            self.select_after_removal(id, tab_idx);
        }
        self.tabs.is_empty()
    }

    pub fn save_layers(&self) {
        let (Some(client), Some(tab)) = (&self.client, self.active_tab()) else {
            return;
        };
        if let Some(params) = tab.layout_request() {
            client.queue_layout(params);
        }
    }

    pub(crate) fn set_zoom(&mut self, pane: Uuid, expand: bool) {
        let Some(tab) = self.active_tab_mut() else { return };
        if !tab.visible_ids().contains(&pane) || (expand && tab.pane_ids().len() < 2) {
            return;
        }
        tab.focus(pane);
        tab.zoomed_pane = expand.then_some(pane);
        self.publish_zoom(pane, expand);
    }

    fn publish_zoom(&self, pane: Uuid, expand: bool) {
        if let Some(client) = self.client.as_ref() {
            client.queue_session_edit("block.zoom", serde_json::json!({
                "block_id": crate::floating::block(pane), "zoom": expand
            }), |error| tracing::warn!("Failed to update pane zoom: {error}"));
        }
    }

    // The server owns tab order. Never change local indices after a rejected move.
    pub fn move_tab(&mut self, source: Uuid, target: Uuid) -> anyhow::Result<()> {
        use anyhow::Context;
        if source == target {
            return Ok(());
        }
        let index = |id| self.tabs.iter().position(|t| t.id == id).context("Missing tab");
        let (from, to) = (index(source)?, index(target)?);
        if let Some(sid) = &self.server_session_id {
            let client = self.client.as_ref().context("Disconnected session")?;
            let mut order = self.tabs.iter().map(|t| t.server_window_id.as_deref())
                .collect::<Option<Vec<_>>>().context("Missing server window")?;
            let id = order.remove(from);
            order.insert(to, id);
            client.call_rpc("session.reorder_windows", serde_json::json!({
                "session_id": sid, "window_ids": order
            }))?;
        }
        let tab = self.tabs.remove(from);
        self.tabs.insert(to, tab);
        Ok(())
    }

    pub fn set_tab_muted(&mut self, id: Uuid, muted: bool) -> anyhow::Result<()> {
        use anyhow::Context;
        let tab = self.tabs.iter_mut().find(|t| t.id == id).context("Missing tab")?;
        if let Some(wid) = tab.server_window_id.as_ref() {
            let client = self.client.as_ref().context("Disconnected session")?;
            client.call_rpc("window.set_muted", serde_json::json!({
                "window_id": wid, "muted": muted
            }))?;
        }
        tab.muted = muted;
        Ok(())
    }

    pub fn close_tab(&mut self, tab_id: Uuid) -> bool {
        if let Some(idx) = self.tabs.iter().position(|t| t.id == tab_id) {
            let removed = self.tabs.remove(idx);
            // Match WorkspaceModel.closeTab. One window.close removes the
            // entire server tree, including minimized layers. Per-block
            // requests would expose partial trees to every other client.
            let remote = self.client.as_ref().zip(removed.server_window_id.as_deref());
            for pid in removed.pane_ids() {
                if let Some(p) = self.panes.remove(&pid) {
                    if remote.is_some() {
                        p.detach();
                    } else {
                        p.close_and_destroy();
                    }
                }
            }
            if let Some((client, window)) = remote {
                client.close_window(window);
            }
            if self.tabs.is_empty() {
                return true;
            }
            self.select_after_removal(tab_id, idx);
        }
        false
    }

    pub fn detach_all(&mut self) {
        for (_, p) in self.panes.drain() {
            p.detach();
        }
    }

    pub fn matches_filter(&self, tab: &TabModel, query: &str) -> bool {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return true;
        }
        let tokens: Vec<String> = trimmed
            .split_whitespace()
            .map(|s| s.to_lowercase())
            .collect();
        let mut hay = vec![self.name.to_lowercase()];
        if let Some(host) = &self.remote_host_name {
            hay.push(host.to_lowercase());
        }
        if let Some(lbl) = &tab.label {
            hay.push(lbl.to_lowercase());
        }
        for pid in tab.pane_ids() {
            if let Some(p) = self.panes.get(&pid) {
                // sidebarTabMatchesFilter searches the tab label and the
                // program's titles, even when a pane header has an alias.
                hay.push(p.program_title().to_lowercase());
                hay.push(p.reported_title().to_lowercase());
                hay.push(p.short_cwd().to_lowercase());
                hay.push(p.cwd.lock().unwrap().to_lowercase());
                hay.push(p.program_name.lock().unwrap().to_lowercase());
            }
        }
        tokens.iter().all(|tok| hay.iter().any(|h| h.contains(tok)))
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum RemoteHostStatus {
    Connecting,
    Connected(ServerInfoSummary),
    Reconnecting(usize),
    Disconnected(String),
}

impl RemoteHostStatus {
    pub fn is_connected(&self) -> bool {
        matches!(self, RemoteHostStatus::Connected(_))
    }

    pub fn is_disconnected(&self) -> bool {
        matches!(
            self,
            RemoteHostStatus::Disconnected(_) | RemoteHostStatus::Reconnecting(_)
        )
    }
}

#[derive(Clone)]
pub struct RemoteHostRuntime {
    pub record: RemoteHostRecord,
    pub status: RemoteHostStatus,
    pub client: Option<Arc<FugueClient>>,
}

#[test]
fn filter_matches_hidden_terminal_title_and_requires_every_token_in_the_tab() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output(b"\x1b]2;Orchard Build\x07");
    *pane.label.lock().unwrap() = Some("Editor".into());
    let mut session = SessionModel::local_with_pane("Desktop".into(), pane).unwrap();
    session.cwd = "Unrelated".into();
    session.remote_host_name = Some("Notebook".into());
    session.tabs[0].label = Some("终端".into());
    let tab = &session.tabs[0];
    assert!(session.matches_filter(tab, "  NOTEbook  终端  orchard Desk  "));
    assert!(!session.matches_filter(tab, "Editor"));
    assert!(!session.matches_filter(tab, "Orchard Unrelated"));
    assert!(!session.matches_filter(tab, "orchard missing"));
}

#[test]
fn sidebar_filter_includes_home_abbreviation_even_when_osc_hides_the_header_path() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    *pane.program_name.lock().unwrap() = "vim".into();
    pane.fixture_output(b"\x1b]2;Notes\x07");
    let dir = dirs::home_dir().expect("user home").join("preview-tests");
    *pane.cwd.lock().unwrap() = dir.to_string_lossy().into_owned();
    assert_eq!(pane.program_title(), "Notes");
    assert_eq!(pane.title_directory(), "");
    let display = pane.short_cwd();
    assert!(display.starts_with('~'));
    let s = SessionModel::local_with_pane("Studio".into(), pane).unwrap();
    assert!(s.matches_filter(&s.tabs[0], &format!("Notes {display}")));
    assert!(s.matches_filter(&s.tabs[0], &dir.to_string_lossy()));
}

#[test]
fn tab_tags_follow_reordering_clear_zoom_and_preserve_pane_focus() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let mut s = SessionModel::local_with_pane("Desktop".into(), pane).unwrap();
    let first = s.selected_tab;
    let original = s.tabs[0].focused_pane;
    s.tabs[0].zoomed_pane = Some(original);
    let id = Uuid::new_v4();
    let mut last = TabModel::single(id);
    last.zoomed_pane = Some(id);
    s.tabs.push(last);
    s.collapsed = true;
    assert!(!s.choose_tab(8));
    assert!(!s.choose_tab(-2));
    assert!(s.collapsed);
    assert_eq!(s.selected_tab, first);
    assert_eq!(s.tabs[0].zoomed_pane, Some(original));
    assert!(s.choose_tab(-1));
    assert_eq!(s.tabs[0].zoomed_pane, None);
    assert!(!s.collapsed);
    let tab = s.active_tab().unwrap();
    assert_eq!(tab.zoomed_pane, None);
    assert_eq!(tab.focused_pane, id);
    s.tabs.reverse();
    assert!(s.choose_tab(-1));
    assert_eq!(s.selected_tab, first);
    s.tabs.clear();
    assert!(!s.choose_tab(-1));
}

#[test]
fn cycling_the_only_tab_restores_the_split_and_keeps_its_focused_pane() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let mut session = SessionModel::local_with_pane("Desktop".into(), pane).unwrap();
    let first = session.selected_tab;
    let focus = session.tabs[0].focused_pane;
    let sibling = Uuid::new_v4();
    session.tabs[0].layout = PaneLayout::Leaf(focus).split_leaf(focus, SplitAxis::Columns, sibling);
    for direction in [-1, 1] {
        session.set_zoom(focus, true);
        assert_eq!(session.tabs[0].zoomed_pane, Some(focus));
        assert!(session.cycle_tab(direction));
        assert_eq!(session.selected_tab, first);
        assert_eq!(session.tabs[0].focused_pane, focus);
        assert_eq!(session.tabs[0].zoomed_pane, None);
        assert_eq!(session.tabs[0].layout.pane_ids(), [focus, sibling]);
    }
    session.tabs.push(TabModel::single(Uuid::new_v4()));
    session.tabs.push(TabModel::single(Uuid::new_v4()));
    assert!(session.cycle_tab(-1));
    assert_eq!(session.selected_tab, session.tabs[2].id);
    assert!(session.cycle_tab(1));
    assert_eq!(session.selected_tab, first);
    session.selected_tab = Uuid::nil();
    assert!(!session.cycle_tab(1));
    assert_eq!(session.selected_tab, Uuid::nil());
    session.tabs.clear();
    assert!(!session.cycle_tab(-1));
}

#[test]
fn closing_a_background_tab_preserves_selection() {
    let tabs = (0..3)
        .map(|_| TabModel::single(Uuid::new_v4()))
        .collect::<Vec<_>>();
    let selected = tabs[2].id;
    let mut session = SessionModel {
        id: Uuid::new_v4(),
        server_session_id: None,
        name: String::new(),
        cwd: String::new(),
        tabs,
        selected_tab: selected,
        collapsed: false,
        remote_host_id: None,
        remote_host_name: None,
        client: None,
        panes: HashMap::new(),
    };
    let first = session.tabs[0].id;
    let zoom = session.tabs[2].focused_pane;
    session.tabs[2].zoomed_pane = Some(zoom);
    session.move_tab(first, selected).unwrap();
    assert_eq!(session.tabs[2].id, first);
    assert_eq!(session.selected_tab, selected);
    session.move_tab(first, session.tabs[0].id).unwrap();
    assert!(!session.close_tab(session.tabs[0].id));
    assert_eq!(session.selected_tab, selected);
    assert_eq!(session.active_tab().unwrap().zoomed_pane, Some(zoom));
    for tab in &mut session.tabs {
        tab.zoomed_pane = Some(tab.focused_pane);
    }
    session.collapsed = true;
    assert!(!session.close_tab(selected));
    assert!(session.collapsed);
    assert_eq!(session.tabs[0].zoomed_pane, None);
    assert_eq!(session.selected_tab, session.tabs[0].id);
    assert!(session.close_tab(session.selected_tab));
}

#[test]
fn tab_creation_and_last_pane_close_restore_the_split() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let id = pane.id;
    let mut s = SessionModel::local_with_pane("Desktop".into(), pane).unwrap();
    let first = s.selected_tab;
    let sibling = Uuid::new_v4();
    s.tabs[0].layout = PaneLayout::Leaf(id).split_leaf(id, SplitAxis::Columns, sibling);
    s.set_zoom(id, true);
    assert!(s.focus_in_tab(first, id));
    assert_eq!(s.tabs[0].zoomed_pane, Some(id));
    assert!(s.focus_in_tab(first, sibling));
    assert_eq!(s.tabs[0].zoomed_pane, None);
    s.set_zoom(id, true);
    let (next, _other) = TerminalPane::fixture_focus();
    s.add_created_tab(next, None, true);
    assert_ne!(s.selected_tab, first);
    assert_eq!(s.tabs[0].zoomed_pane, None);
    // A background window may have been zoomed in Web Shell since the switch.
    s.tabs[0].zoomed_pane = Some(sibling);
    let closing = s.tabs[1].focused_pane;
    assert!(!s.close_pane(closing));
    assert_eq!(s.selected_tab, first);
    assert_eq!(s.tabs[0].zoomed_pane, None);
    assert_eq!(s.tabs[0].focused_pane, id);
}

#[test]
fn nested_split_drag_only_changes_its_own_ratio() {
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let mut tree = PaneLayout::Leaf(a)
        .split_leaf(a, SplitAxis::Columns, b)
        .split_leaf(b, SplitAxis::Rows, Uuid::new_v4());
    let PaneLayout::Split { second, .. } = &tree else {
        unreachable!()
    };
    let PaneLayout::Split { id, .. } = **second else {
        unreachable!()
    };
    assert!(tree.resize(id, 0.32));
    assert!(!tree.resize(id, f32::NAN));
    let PaneLayout::Split { ratio, second, .. } = tree else {
        unreachable!()
    };
    assert_eq!(ratio, 0.5);
    assert!(matches!(*second, PaneLayout::Split { ratio, .. } if ratio == 0.32));
}
