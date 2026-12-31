//! Windows keeps mouse capture in the source HWND for the entire drag.
//! Resolve the frontmost destination in physical pixels, then use the
//! receiving strip's own logical coordinates for hit testing.
use super::*;
use gpui::WindowId;

#[derive(Clone, Copy, Default)]
pub(super) struct Space {
    #[cfg(windows)]
    hwnd: isize,
    scale: f32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Delivery {
    pub(super) owner: WindowId,
    pub(super) destination: WindowId,
    pub(super) independent: bool,
    pub(super) pointer: P,
    pub(super) target: Target,
    pub(super) since: Instant,
}

pub(super) enum Hit {
    Local,
    Covered,
    Strip(Delivery),
}

impl State {
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn drop_trace(&self) -> String {
        format!("window={} strip={:?} track={:?} sent={:?} received={:?}",
            self.space.hwnd, self.top.bounds(),
            self.track.as_ref().map(|t| (t.pointer, t.target)),
            self.published, self.incoming)
    }

    pub(in crate::workspace_view) fn remember_window(&mut self, window: &Window) {
        self.space = Space {
            #[cfg(windows)]
            hwnd: crate::app_icon::native::hwnd(window).unwrap_or_default(),
            scale: window.scale_factor(),
        };
    }

    // GPUI draws the global drag view in each refreshed window. Only the
    // destination and source may show it. The peer's mouse position is stale
    // while the source has capture.
    pub(in crate::workspace_view) fn preview_shift(
        &self,
        owner: WindowId,
        window: &Window,
        expansion: f32,
    ) -> Option<P> {
        let id = window.window_handle().window_id();
        if id == owner {
            return Some(self.correction() * (1. - expansion));
        }
        self.outgoing
            .filter(|d| d.destination == id && d.target != Target::Invalid)
            .map(|d| d.pointer - window.mouse_position())
    }
}

impl FugueWorkspace {
    // Sharing a drop indicator does not imply sharing sessions. Notify
    // only the previous and current strip, including independent windows.
    pub(in crate::workspace_view) fn publish_tab_drop(&mut self, cx: &mut Context<Self>) {
        let next = self.tab_drag.outgoing;
        let old = self.tab_drag.published;
        if old == next {
            return;
        }
        self.tab_drag.published = next;
        for handle in cx.windows() {
            let id = handle.window_id();
            if !old.is_some_and(|d| d.destination == id) && !next.is_some_and(|d| d.destination == id) {
                continue;
            }
            let Some(handle) = handle.downcast::<Self>() else { continue };
            let Ok(entity) = handle.entity(cx) else { continue };
            entity.update(cx, |peer, cx| {
                let incoming = next.filter(|d| d.destination == id);
                if incoming.is_none() && peer.tab_drag.incoming.is_none_or(|d| d.owner != self.window_id) {
                    return;
                }
                if peer.tab_drag.incoming != incoming {
                    peer.tab_drag.incoming = incoming;
                    cx.notify();
                }
            });
        }
    }
}

// A newly created session must still have a live event subscription in
// its destination. Never hand a server tab to a different client by name.
fn accepts_source(peer: &FugueWorkspace, src: &SessionModel) -> bool {
    if peer.sessions.iter().any(|s| s.id == src.id) {
        return false;
    }
    let Some(client) = &src.client else {
        return src.server_session_id.is_none() && src.remote_host_id.is_none();
    };
    client.is_connected() && peer.local_server.iter()
        .chain(peer.remote_hosts.iter().filter_map(|h| h.client.as_ref()))
        .chain(peer.sessions.iter().filter_map(|s| s.client.as_ref()))
        .any(|c| Arc::ptr_eq(c, client))
}

fn map_coordinate(value: f32, from: f32, origin: i32, to: f32) -> f32 {
    ((value * from).round() + origin as f32) / to
}

#[cfg(windows)]
fn under_pointer(
    space: Space, point: P, workspaces: &[isize],
) -> Option<(isize, i32, i32)> {
    use windows_sys::Win32::{
        Foundation::{HWND, POINT, RECT},
        Graphics::Gdi::{ClientToScreen, ScreenToClient},
        UI::WindowsAndMessaging::{EnumWindows, GetWindowRect, IsIconic, IsWindowVisible},
    };
    struct Search<'a> {
        windows: &'a [isize],
        point: POINT,
        found: isize,
    }
    // Match NSApp.orderedWindows: only a visible workspace can claim a
    // drop. Tooltips, drag previews and native shadow windows can all sit
    // above it. Do not dispatch WM_NCHITTEST while GPUI is handling input.
    unsafe extern "system" fn visit(hwnd: HWND, data: isize) -> i32 {
        let search = &mut *(data as *mut Search<'_>);
        if !search.windows.contains(&(hwnd as isize))
            || IsWindowVisible(hwnd) == 0 || IsIconic(hwnd) != 0
        {
            return 1;
        }
        let mut rect = RECT { left: 0, top: 0, right: 0, bottom: 0 };
        let p = &search.point;
        if GetWindowRect(hwnd, &mut rect) != 0
            && p.x >= rect.left && p.x < rect.right && p.y >= rect.top && p.y < rect.bottom
        {
            search.found = hwnd as isize;
            return 0;
        }
        1
    }
    if space.hwnd == 0 || workspaces.len() < 2 {
        return None;
    }
    let mut screen = POINT {
        x: (f32::from(point.x) * space.scale).round() as i32,
        y: (f32::from(point.y) * space.scale).round() as i32,
    };
    unsafe {
        if ClientToScreen(space.hwnd as _, &mut screen) == 0 {
            return None;
        }
        let mut search = Search { windows: workspaces, point: screen, found: 0 };
        EnumWindows(Some(visit), &mut search as *mut Search<'_> as isize);
        if search.found == 0 || search.found == space.hwnd {
            return None;
        }
        let mut origin = POINT { x: 0, y: 0 };
        if ClientToScreen(space.hwnd as _, &mut origin) == 0
            || ScreenToClient(search.found as _, &mut origin) == 0
        {
            return None;
        }
        Some((search.found, origin.x, origin.y))
    }
}

#[cfg(windows)]
fn covering_workspace<'a>(
    view: &FugueWorkspace, pointer: P, cx: &'a gpui::App,
) -> Option<(&'a FugueWorkspace, i32, i32)> {
    let space = view.tab_drag.space;
    let peers: Vec<_> = cx.windows().into_iter()
        .filter(|h| h.window_id() != view.window_id)
        .filter_map(|h| h.downcast::<FugueWorkspace>()?.read(cx).ok())
        .filter(|v| v.tab_drag.space.hwnd != 0)
        .collect();
    if peers.is_empty() {
        return None;
    }
    let handles: Vec<_> = std::iter::once(space.hwnd)
        .chain(peers.iter().map(|v| v.tab_drag.space.hwnd)).collect();
    let (front, x, y) = under_pointer(space, pointer, &handles)?;
    let peer = peers.into_iter().find(|v| v.tab_drag.space.hwnd == front)?;
    Some((peer, x, y))
}

impl FugueWorkspace {
    // The source keeps native capture even behind a second workspace.
    // Only tab drags may transfer to it. A pane drag has no target there.
    pub(in crate::workspace_view) fn pane_drag_covered(&self, _pointer: P, _cx: &gpui::App) -> bool {
        #[cfg(windows)]
        { covering_workspace(self, _pointer, _cx).is_some() }
        #[cfg(not(windows))]
        { false }
    }
}

#[cfg(windows)]
pub(super) fn locate(
    view: &FugueWorkspace,
    t: &Track,
    cx: &Context<FugueWorkspace>,
) -> Hit {
    let space = view.tab_drag.space;
    let Some(src) = view.active_session() else { return Hit::Covered };
    let Some((peer, x, y)) = covering_workspace(view, t.pointer, cx) else {
        return Hit::Local;
    };
    let dest = peer.tab_drag.space;
    if dest.scale <= 0. {
        return Hit::Local;
    }
    let pointer = gpui::point(
        px(map_coordinate(
            t.pointer.x.into(),
            space.scale,
            x,
            dest.scale,
        )),
        px(map_coordinate(
            t.pointer.y.into(),
            space.scale,
            y,
            dest.scale,
        )),
    );
    if !accepts_strip(peer) {
        return Hit::Covered;
    }
    let independent = !std::rc::Rc::ptr_eq(&view.mirrors, &peer.mirrors);
    // Each window owns its strip geometry, including its orientation.
    let target = if peer.prefs.tab_style.is_sidebar() {
        t.sidebar_target(peer, pointer, src, independent)
    } else if inside_strip(peer.above_strip_bounds(), pointer) {
        Some(above_target(peer, src, pointer).unwrap_or(Target::Invalid))
    } else {
        None
    };
    let Some(target) = target else { return Hit::Covered };
    // A real, incompatible slot must never silently detach the tab.
    let valid = if independent { accepts_source(peer, src) } else { t.source_unchanged(peer) };
    Hit::Strip(Delivery {
        owner: view.window_id,
        destination: peer.window_id,
        independent,
        pointer,
        target: if valid { target } else { Target::Invalid },
        since: t.since,
    })
}

#[cfg(not(windows))]
pub(super) fn locate(
    _: &FugueWorkspace,
    _: &Track,
    _: &Context<FugueWorkspace>,
) -> Hit {
    Hit::Local
}

fn above_target(peer: &FugueWorkspace, src: &SessionModel, p: P) -> Option<Target> {
    let dest = peer.active_session()?;
    if !host_palette::compatible(src, dest) {
        return None;
    }
    let mut index = 0;
    for tab in &dest.tabs {
        if peer.close_anchors.frame(tab.id)?.center().x < p.x {
            index += 1
        }
    }
    Some(Target::Session(dest.id, index))
}

// Menu and palette moves address a session, so neither a visible strip
// nor an expanded sidebar group is required. Never replace a pending edit.
fn accepts_command(peer: &FugueWorkspace) -> bool {
    !peer.destination_blocked()
        && !peer.tab_drag.pressed()
        && !peer.pane_drag.pressed()
        && !peer.panel_open()
        && matches!(peer.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn tab_destinations<'a>(
        &'a self,
        from: &SessionModel,
        cx: &'a gpui::App,
    ) -> Vec<(host_palette::TabDestination, &'a str)> {
        use host_palette::TabDestination;
        let mut rows = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for session in &self.sessions {
            seen.insert(session.id);
            if host_palette::compatible(from, session) {
                rows.push((TabDestination::Here(session.id), session.name.as_str()));
            }
        }
        for handle in self.other_workspaces(cx) {
            let Ok(peer) = handle.read(cx) else { continue };
            if std::rc::Rc::ptr_eq(&self.mirrors, &peer.mirrors)
                || !accepts_command(peer) || !accepts_source(peer, from)
            {
                continue;
            }
            for session in &peer.sessions {
                if host_palette::compatible(from, session) && seen.insert(session.id) {
                    rows.push((
                        TabDestination::Elsewhere(peer.window_id, session.id),
                        session.name.as_str(),
                    ));
                }
            }
        }
        rows
    }

    pub(in crate::workspace_view) fn move_to_peer(
        &mut self,
        window: WindowId,
        session: Uuid,
        tab: Uuid,
        cx: &mut Context<Self>,
    ) -> anyhow::Result<Uuid> {
        let id = transfer(self, Route::Command(window), tab, Some(session), None, cx)?;
        // CommandPaletteView selects the destination. A context-menu move
        // leaves the source window in front, even for a background tab.
        if matches!(self.overlay, ActiveOverlay::Hosts(_)) {
            focus_target(window, id, tab, cx);
        }
        Ok(id)
    }
}

#[derive(Clone, Copy)]
pub(super) enum Route {
    Drag(WindowId),
    Command(WindowId),
}

pub(super) fn transfer(
    source: &mut FugueWorkspace,
    route: Route,
    tab: Uuid,
    dest: Option<Uuid>,
    index: Option<usize>,
    cx: &mut Context<FugueWorkspace>,
) -> anyhow::Result<Uuid> {
    transfer_after(source, route, tab, dest, index, None, cx)
}

pub(in crate::workspace_view) fn move_from_agents(
    source: &mut FugueWorkspace, peer: WindowId, tab: Uuid, dest: Uuid,
    index: Option<usize>, receipt: Option<&host_palette::Receipt>, cx: &mut Context<FugueWorkspace>,
) -> anyhow::Result<Uuid> {
    transfer_after(source, Route::Command(peer), tab, Some(dest), index, receipt, cx)
}

fn transfer_after(
    source: &mut FugueWorkspace,
    route: Route,
    tab: Uuid,
    dest: Option<Uuid>,
    index: Option<usize>,
    receipt: Option<&host_palette::Receipt>,
    cx: &mut Context<FugueWorkspace>,
) -> anyhow::Result<Uuid> {
    use anyhow::{ensure, Context as _};
    let destination = match route {
        Route::Drag(window) | Route::Command(window) => window,
    };
    let handle = cx.windows().into_iter()
        .find(|w| w.window_id() == destination && w.window_id() != source.window_id)
        .and_then(|w| w.downcast::<FugueWorkspace>())
        .context("The destination window closed")?;
    let entity = handle.entity(cx)?;
    entity.update(cx, |peer, cx| {
        let from = match route {
            Route::Drag(_) => source.active_session(),
            Route::Command(_) => source.sessions.iter().find(|s| s.tabs.iter().any(|t| t.id == tab)),
        }.context("Missing source session")?;
        let available = match route {
            Route::Drag(_) => accepts_strip(peer),
            Route::Command(_) => accepts_command(peer),
        };
        ensure!(
            !std::rc::Rc::ptr_eq(&source.mirrors, &peer.mirrors)
                && available && accepts_source(peer, from),
            "The destination is no longer available"
        );
        let previous = peer.focused_pane().map(|p| p.id);
        let tabs = from.tabs.iter().find(|t| t.id == tab).context("Missing source tab")?;
        let panes = tabs.pane_ids();
        let moving_input = panes.iter().any(|id| {
            from.panes.get(id).is_some_and(|pane| source.terminal_focus.owns(pane))
        });
        let slot = source.sessions.iter().position(|s| s.id == from.id).unwrap();
        // Keep both lists unchanged until window.move has succeeded. The
        // destination takes the existing terminal objects and their streams.
        let id = host_palette::transfer_after(
            &mut source.sessions, Some(&mut peer.sessions), tab, dest, index, None, receipt,
        )?;
        // Release held keys and mouse buttons only after window.move
        // succeeds, before the receiving window can claim the same PTY.
        if moving_input {
            source.update_terminal_focus(None);
        }
        if !source.sessions.is_empty() && !source.sessions.iter().any(|s| s.id == source.active_session) {
            source.active_session = source.sessions[slot.min(source.sessions.len() - 1)].id;
        }
        if let Some(guide) = source.guides.remove(&tab) {
            peer.guides.insert(tab, guide);
        }
        peer.find_bars.extend(source.take_find_bars(panes));
        if matches!(route, Route::Command(_)) {
            peer.follow_pane_change(previous);
        }
        cx.notify();
        Ok(id)
    })
}

pub(super) fn focus_target(
    id: WindowId,
    session: Uuid,
    tab: Uuid,
    cx: &mut Context<FugueWorkspace>,
) {
    // Mirror reconciliation runs before focus changes. Only the receiving
    // window follows the moved tab, other windows retain their selection.
    cx.defer(move |cx| {
        let Some(handle) = cx
            .windows()
            .into_iter()
            .find(|w| w.window_id() == id)
            .and_then(|w| w.downcast::<FugueWorkspace>())
        else {
            return;
        };
        let _ = handle.update(cx, move |peer, window, cx| {
            let Some(group) = peer
                .sessions
                .iter_mut()
                .find(|s| s.id == session && s.tabs.iter().any(|t| t.id == tab))
            else {
                return;
            };
            group.selected_tab = tab;
            group.collapsed = false;
            peer.active_session = session;
            peer.filter_focused = false;
            peer.tab_preview.clear();
            peer.hovered_tab = None;
            // Palette destinations may be minimized or hidden by the
            // global hotkey. Restore the owning HWND before bringing it forward.
            hotkey::show(window, cx);
            peer.focus_handle.focus(window);
            peer.focus_navigation_target(window);
            cx.notify();
        });
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn screen_conversion_preserves_negative_origins_and_fractional_dpi() {
        assert_eq!(map_coordinate(-80., 1.5, 300, 1.25), 144.);
        assert_eq!(map_coordinate(420., 1.25, -600, 1.5), -50.);
        assert_eq!(map_coordinate(49.5, 1.25, 0, 2.), 31.);
    }
}
