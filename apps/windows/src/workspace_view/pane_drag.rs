//! Docked pane move handle, tab spring loading and drop preview (PaneDrag.swift).
use super::*;
use crate::model::{Direction, TabModel};
use gpui::{point, size, Bounds};
use std::time::Instant;

const THRESHOLD: f32 = 4.;
const SWITCH: Duration = Duration::from_millis(420);
const RETURN: Duration = Duration::from_millis(180);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Placement {
    Swap,
    Edge(Direction),
}
impl Placement {
    fn at(p: Point<Pixels>, r: Bounds<Pixels>) -> Option<Self> {
        // NSRect excludes the far edges. In compact layouts neighbouring
        // panes share a boundary, so exactly one pane owns that pixel.
        if !tab_drag::inside_strip(r, p) {
            return None;
        }
        let x = f32::from(p.x - r.left()) / f32::from(r.size.width);
        let y = f32::from(p.y - r.top()) / f32::from(r.size.height);
        let (direction, dist) = [
            (Direction::Left, x),
            (Direction::Right, 1. - x),
            (Direction::Up, y),
            (Direction::Down, 1. - y),
        ]
        .into_iter()
        .min_by(|a, b| a.1.total_cmp(&b.1))?;
        Some(if dist < 0.25 {
            Self::Edge(direction)
        } else {
            Self::Swap
        })
    }
    fn preview(self, r: Bounds<Pixels>) -> Bounds<Pixels> {
        let mut b = Bounds::new(
            r.origin + point((r.size.width / 2.).min(px(4.)), (r.size.height / 2.).min(px(4.))),
            size(
                (r.size.width - px(8.)).max(px(0.)),
                (r.size.height - px(8.)).max(px(0.)),
            ),
        );
        if let Self::Edge(d) = self {
            if d.axis() == SplitAxis::Columns {
                b.size.width = b.size.width / 2.;
                if !d.before() {
                    b.origin.x += b.size.width;
                }
            } else {
                b.size.height = b.size.height / 2.;
                if !d.before() {
                    b.origin.y += b.size.height;
                }
            }
        }
        b
    }
}

fn proposed(
    tab: &TabModel,
    pane: Uuid,
    target: Uuid,
    placement: Placement,
    across: bool,
) -> Option<PaneLayout> {
    let ids = tab.layout.pane_ids();
    if pane == target
        || !ids.contains(&target)
        || ids.contains(&pane) == across
        || tab.zoomed_pane.is_some()
    {
        return None;
    }
    if !across && placement == Placement::Swap {
        let mut next = tab.layout.clone();
        next.swap(pane, target);
        return Some(next);
    }
    let reduced = if across {
        tab.layout.clone()
    } else {
        tab.layout.remove_leaf(pane)?
    };
    let direction = match placement {
        Placement::Swap => Direction::Right,
        Placement::Edge(d) => d,
    };
    let mut next = reduced.split_at(target, direction, pane, Uuid::new_v4());
    if tab.autobalance {
        next.balance_unpinned(&tab.pinned_dividers)
    }
    Some(next)
}

// AppKit snapshots the drag image once when the pointer crosses the
// threshold. A running program can change its title or exit mid-drag.
#[derive(Clone, PartialEq)]
pub(super) struct Chip {
    width: f32,
    program: usize,
    title: SharedString,
    path: Option<SharedString>,
    foreground: Hsla,
    secondary: Hsla,
    dark: bool,
}
impl Chip {
    const MARGIN: f32 = 12.;
    const HEIGHT: f32 = 30.;

    fn capture(
        pane: &TerminalPane,
        language: Language,
        colors: (Hsla, Hsla),
        dark: bool,
        measure: impl Fn(&str) -> f32,
    ) -> Self {
        // Like PaneHeaderView.dragLabel, freeze both visible runs at lift.
        let (title, path) = pane.header_caption(language);
        let path = (!path.is_empty()).then(|| format!(" {path}"));
        let text_width = measure(&title) + path.as_deref().map_or(0., measure);
        Self {
            // PaneDragChip measures the two runs once, plus the tile and insets.
            width: 12. + 24. + 9. + text_width.ceil() + 12.,
            program: crate::program::for_pane(pane),
            title: title.into(),
            path: path.map(Into::into),
            foreground: colors.0,
            secondary: colors.1,
            dark,
        }
    }
}

struct Return {
    chip: Chip,
    from: Point<Pixels>,
    to: Point<Pixels>,
    start: Instant,
}
impl Return {
    fn position(&self, elapsed: Duration) -> Option<Point<Pixels>> {
        let t = elapsed.as_secs_f32() / RETURN.as_secs_f32();
        (t < 1.).then(|| self.to + (self.from - self.to) * (1. - t).powi(3))
    }
}

struct Press {
    #[cfg(windows)]
    capture: Option<std::rc::Rc<std::cell::Cell<bool>>>,
    session: Uuid,
    tab: Uuid,
    pane: Uuid,
    layout: PaneLayout,
    // A reconnect can replace a view while retaining its block and tab IDs.
    // A weak reference must not keep the old PTY alive until mouse-up.
    instance: std::sync::Weak<TerminalPane>,
    selected: Uuid,
    origin: Point<Pixels>,
    pointer: Point<Pixels>,
    colors: (Hsla, Hsla),
    chip: Option<Chip>,
    covered: bool,
    switch: Option<(Uuid, Instant)>,
    preview: Option<Bounds<Pixels>>,
}

impl Press {
    fn capture_lost(&self) -> bool {
        #[cfg(windows)]
        { self.capture.as_ref().is_some_and(|live| !live.get()) }
        #[cfg(not(windows))]
        { false }
    }
}

// Spring loading can leave the source tab unchanged while the visible
// destination disappears or switches to a zoomed pane.
fn drag_tabs_match(tabs: &[TabModel], source: Uuid, layout: &PaneLayout, selected: Uuid) -> bool {
    tabs.iter().any(|t| t.id == source && t.zoomed_pane.is_none() && t.layout == *layout)
        && (selected == source
            || tabs.iter().any(|t| t.id == selected && t.zoomed_pane.is_none()))
}

enum Drop {
    Within(PaneLayout, Bounds<Pixels>),
    Across(Uuid, Uuid, Direction, Option<Bounds<Pixels>>),
    NewTab,
}
#[derive(Default)]
pub(super) struct State {
    pub cards: close_prompt::Anchors,
    #[cfg(windows)]
    pub(super) captions: crate::chrome::caption_clicks::Headers,
    #[cfg(windows)]
    caption_layout: Option<(Uuid, Option<Uuid>, PaneLayout)>,
    pub header: Option<Uuid>,
    pub handle: Option<Uuid>,
    pub button: Option<(Uuid, AppCommand)>,
    pub action: Option<(pane_header::Action, pane_header::Target)>,
    pub canvas: Option<Rect>,
    pub space: Option<pane_actions::Space>,
    press: Option<Press>,
    returning: Option<Return>,
    #[cfg(windows)]
    pub(super) popup: shortcut_tip::popup::Bridge,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) return_elapsed: Option<Duration>,
}
impl State {
    pub fn pressed(&self) -> bool {
        self.press.is_some()
    }
    pub fn dragging(&self) -> Option<Uuid> {
        self.press
            .as_ref()
            .filter(|p| p.chip.is_some())
            .map(|p| p.pane)
    }
    #[cfg(feature = "visual-tests")]
    pub fn is_returning(&self) -> bool {
        self.returning.is_some()
    }
    pub fn reset(&mut self) {
        self.press = None;
        self.returning = None;
        self.clear_header();
    }

    pub(super) fn clear_header(&mut self) {
        self.header = None;
        self.handle = None;
        self.button = None;
        self.action = None;
    }
}

impl FugueWorkspace {
    #[cfg(windows)]
    pub(super) fn begin_caption_frame(&mut self) {
        // Like a pane move, a caption press belongs to one presentation.
        // Splitting a sibling can leave the grabbed header's rect identical.
        let tab = self.active_session().and_then(|s| s.active_tab());
        let previous = self.pane_drag.caption_layout.as_ref();
        let unchanged = match (tab, previous) {
            (Some(tab), Some((id, zoomed, layout))) => {
                tab.id == *id && tab.zoomed_pane == *zoomed && tab.layout == *layout
            }
            (None, None) => true,
            _ => false,
        };
        if !unchanged {
            self.pane_drag.caption_layout =
                tab.map(|t| (t.id, t.zoomed_pane, t.layout.clone()));
            self.pane_drag.captions.invalidate();
        }
        self.pane_drag.captions.clear();
    }

    #[cfg(windows)]
    pub(super) fn watch_caption_clicks(
        window: &mut Window,
        cx: &mut Context<Self>,
        headers: crate::chrome::caption_clicks::Headers,
    ) {
        let Some(hwnd) = crate::app_icon::native::hwnd(window) else {
            return;
        };
        let mut clicks = crate::chrome::caption_clicks::subscribe(hwnd, headers);
        cx.spawn_in(window, async move |view, cx| {
            while let Some(header) = clicks.recv().await {
                if view
                    .update_in(cx, |v, w, cx| {
                        if !v.accepts_pane_header() || !v.header_layout_current()
                            || !v.pane_drag.captions.current(header)
                            || !w.is_window_active() || v.pane_drag.pressed()
                        {
                            return;
                        }
                        // A queued release can outlive the tab or its presentation.
                        let Some(tab) = v.active_session().and_then(|s| s.active_tab()) else {
                            return;
                        };
                        let caption_visible = if tab.layer_index(header.pane).is_some() {
                            tab.zoomed_pane == Some(header.pane)
                        } else {
                            v.prefs.show_pane_headers
                        };
                        if tab.id != header.tab || !tab.presents_pane(header.pane)
                            || !caption_visible || header.move_handle != tab.zoomed_pane.is_none()
                            || w.scale_factor() != header.scale
                            || v.close_anchors.frame(header.pane) != Some(header.bounds)
                        {
                            return;
                        }
                        v.focus_header(header.pane, w);
                        cx.notify();
                    })
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();
    }

    pub(super) fn focus_header(&mut self, id: Uuid, window: &mut Window) {
        if let Some(t) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
            t.focus(id);
        }
        self.filter_focused = false;
        self.focus_handle.focus(window);
        if !matches!(self.overlay, ActiveOverlay::Find { pane, .. } if pane == id) {
            self.focus_navigation_target(window);
        }
    }

    // Input and server/mirror updates can run in the same turn, before
    // render() has retired the old header and its hit targets.
    pub(super) fn header_layout_current(&self) -> bool {
        self.header_layout == Some(HeaderLayout::new(&self.prefs, self.activity_sidebar.mode()))
    }

    fn accepts_handle(&self) -> bool {
        self.prefs.show_pane_headers && self.accepts_pane_header() && self.header_layout_current()
    }
    // Floating headers remain available when docked headers are hidden.
    pub(super) fn accepts_pane_header(&self) -> bool {
        !self.destination_blocked()
            && self.workspace_host.is_none()
            && !self.panel_open()
            && matches!(
                self.overlay,
                ActiveOverlay::None | ActiveOverlay::Find { .. }
            )
    }
    pub(super) fn press_handle(
        &mut self,
        pane: Uuid,
        colors: (Hsla, Hsla),
        ev: &MouseDownEvent,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // A retired handle must not bubble its press into the header
        // underneath and focus a newly presented pane.
        cx.stop_propagation();
        if !self.accepts_handle() {
            return;
        }
        let Some(session) = self.active_session() else {
            return;
        };
        let Some(tab) = session.active_tab() else {
            return;
        };
        if tab.zoomed_pane.is_some() || !tab.layout.pane_ids().contains(&pane) {
            return;
        }
        let Some(instance) = session.panes.get(&pane) else { return };
        let press = Press {
            instance: Arc::downgrade(instance),
            #[cfg(windows)]
            capture: crate::app_icon::native::hwnd(_window).map(|hwnd| {
                let live = std::rc::Rc::new(std::cell::Cell::new(true));
                let cancelled = crate::chrome::capture_drag(hwnd, &live);
                cx.spawn_in(_window, async move |owner, cx| {
                    if cancelled.await.is_ok() {
                        let _ = owner.update_in(cx, |v, _, cx| {
                            // The next press may already own the handle.
                            if v.pane_drag.press.as_ref().is_some_and(Press::capture_lost) {
                                v.cancel_handle(cx);
                            }
                        });
                    }
                }).detach();
                live
            }),
            session: session.id,
            tab: tab.id,
            selected: tab.id,
            pane,
            layout: tab.layout.clone(),
            origin: ev.position,
            pointer: ev.position,
            colors,
            chip: None,
            covered: false,
            switch: None,
            preview: None,
        };
        self.pane_drag.reset();
        self.pane_drag.press = Some(press);
        cx.notify();
    }
    fn drag_valid(&self, press: &Press) -> bool {
        // A late mouse-up can race the deferred cancellation callback.
        !press.capture_lost() && self.accepts_handle()
            && self.active_session().is_some_and(|s| {
                s.id == press.session
                    && s.selected_tab == press.selected
                    && s.panes.get(&press.pane)
                        .is_some_and(|pane| press.instance.as_ptr() == Arc::as_ptr(pane))
                    && drag_tabs_match(&s.tabs, press.tab, &press.layout, press.selected)
            })
    }
    fn strip_target(&self, p: Point<Pixels>) -> Option<Option<Uuid>> {
        let session = self.active_session()?;
        let vertical = self.prefs.tab_style.is_sidebar();
        let viewport = if vertical {
            if !self.prefs.sidebar_visible {
                return None;
            }
            self.session_headers.scroll.bounds()
        } else {
            self.pane_drag.cards.frame(session.id)?
        };
        // Clip before testing rows, including during spring loading. Scroll
        // documents can retain frames behind the toolbar and footer.
        if !tab_drag::inside_strip(viewport, p) {
            return None;
        }
        let hit = |id| self.close_anchors.frame(id).is_some_and(|r| tab_drag::inside_strip(r, p));
        if vertical && self.sessions.iter().any(|other| {
            other.id != session.id && other.tabs.iter().any(|tab| hit(tab.id))
        }) {
            return None;
        }
        // NativeTabStrip gives the selected tab priority during animation.
        // Empty space in either orientation extracts the pane into a new tab.
        let selected = session.selected_tab;
        let target = if hit(selected) {
            Some(selected)
        } else {
            session.tabs.iter().rev().find(|tab| hit(tab.id)).map(|tab| tab.id)
        };
        Some(target)
    }
    fn proposal(&self, press: &Press) -> Option<Drop> {
        let session = self.active_session()?;
        let space = self.pane_drag.space?;
        if let Some(strip) = self.strip_target(press.pointer) {
            if let Some(id) = strip.filter(|id| *id != press.tab) {
                let tab = session.tabs.iter().find(|t| t.id == id)?;
                let anchor = tab.focused_pane;
                let mut receiver = tab.clone();
                receiver.zoomed_pane = None;
                if proposed(
                    &receiver,
                    press.pane,
                    anchor,
                    Placement::Edge(Direction::Right),
                    true,
                )
                .is_some_and(|layout| space.fits(&layout))
                {
                    return Some(Drop::Across(id, anchor, Direction::Right, None));
                }
            }
            return Some(Drop::NewTab);
        }
        let tab = session.active_tab()?;
        if tab
            .floating
            .iter()
            .filter(|l| !l.minimized)
            .flat_map(|l| l.layout.pane_ids())
            .any(|id| {
                self.pane_drag
                    .cards
                    .frame(id)
                    .is_some_and(|r| tab_drag::inside_strip(r, press.pointer))
            })
        {
            return None;
        }
        let (target, frame) = tab.layout.pane_ids().into_iter().find_map(|id| {
            let frame = self.pane_drag.cards.frame(id)?;
            tab_drag::inside_strip(frame, press.pointer).then_some((id, frame))
        })?;
        let placement = Placement::at(press.pointer, frame)?;
        let preview = placement.preview(frame);
        let across = press.tab != tab.id;
        let next = proposed(tab, press.pane, target, placement, across)?;
        if !space.fits(&next) {
            return None;
        }
        if across {
            let direction = if let Placement::Edge(d) = placement {
                d
            } else {
                Direction::Right
            };
            Some(Drop::Across(tab.id, target, direction, Some(preview)))
        } else {
            Some(Drop::Within(next, preview))
        }
    }
    pub(super) fn handle_motion(
        &mut self, e: &MouseMoveEvent, w: &Window, cx: &mut Context<Self>,
    ) -> bool {
        let Some(mut press) = self.pane_drag.press.take() else {
            return false;
        };
        if !e.dragging() || !self.drag_valid(&press) {
            cx.notify();
            return true;
        }
        press.pointer = e.position;
        let delta = press.pointer - press.origin;
        if press.chip.is_none() && f32::from(delta.x).hypot(delta.y.into()) >= THRESHOLD {
            if press.layout.pane_ids().len() < 2 {
                cx.notify();
                return true;
            }
            let session = self.active_session().unwrap();
            press.chip = Some(Chip::capture(
                &session.panes[&press.pane],
                self.prefs.language,
                press.colors,
                self.theme().dark,
                |text| tab_preview::width(w, text, 13.),
            ));
            self.selection_drag = None;
            self.pane_drag.header = None;
            self.pane_drag.handle = None;
            self.hovered_tab = None;
        }
        let inside = inside_window(press.pointer, w.viewport_size());
        press.covered = press.chip.is_some() && inside && self.pane_drag_covered(press.pointer, cx);
        if press.chip.is_some() && (!inside || press.covered) {
            press.switch = None;
            press.preview = None;
        } else if press.chip.is_some() {
            let over = self
                .strip_target(press.pointer)
                .flatten()
                .filter(|id| *id != press.selected);
            if over != press.switch.map(|a| a.0) {
                press.switch = over.map(|id| (id, Instant::now()));
            }
            press.preview = match self.proposal(&press) {
                Some(Drop::Across(_, _, _, b)) => b,
                Some(Drop::Within(_, b)) => Some(b),
                _ => None,
            };
        }
        self.pane_drag.press = Some(press);
        cx.notify();
        true
    }
    pub(super) fn tick_handle(&mut self, cx: &Context<Self>) -> bool {
        let Some(press) = &self.pane_drag.press else {
            return false;
        };
        if !self.drag_valid(press) {
            self.pane_drag.reset();
            return true;
        }
        let Some((tab, start)) = press.switch else {
            return false;
        };
        if start.elapsed() < SWITCH {
            return false;
        }
        let still_here = self.strip_target(press.pointer) == Some(Some(tab))
            && !self.pane_drag_covered(press.pointer, cx);
        let press = self.pane_drag.press.as_mut().unwrap();
        press.switch = None;
        if !still_here {
            return false;
        }
        press.selected = tab;
        press.preview = None;
        if let Some(s) = self.active_session_mut() {
            s.selected_tab = tab;
            if let Some(t) = s.active_tab_mut() {
                t.zoomed_pane = None;
            }
        }
        self.restore_drag_find();
        true
    }
    fn snap_back(&mut self, p: Press) {
        if self.prefs.motion != Motion::Off && !crate::config::reduce_motion() {
            self.pane_drag.returning = p.chip.map(|chip| Return {
                chip,
                from: p.pointer,
                to: p.origin,
                start: Instant::now(),
            });
        }
    }
    pub(super) fn cancel_handle(&mut self, cx: &mut Context<Self>) {
        if let Some(p) = self.pane_drag.press.take() {
            self.snap_back(p);
            cx.notify();
        }
    }
    pub(super) fn release_handle(
        &mut self,
        position: Point<Pixels>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(mut p) = self.pane_drag.press.take() else {
            return;
        };
        cx.notify();
        if !self.drag_valid(&p) {
            return;
        }
        if p.chip.is_none() {
            self.focus_header(p.pane, w);
            return;
        }
        self.focus_handle.focus(w);
        self.filter_focused = false;
        p.pointer = position;
        // A captured release can arrive far outside the source window.
        // AppKit only accepts drops in the window that began this gesture.
        if !inside_window(position, w.viewport_size())
            || (cfg!(windows) && !w.is_window_hovered())
            || self.pane_drag_covered(position, cx)
        {
            self.snap_back(p);
            return;
        }
        let Some(drop) = self.proposal(&p) else {
            self.snap_back(p);
            return;
        };
        let session = self.active_session_mut().unwrap();
        let result = match drop {
            Drop::Within(layout, _) => commit_layout(session, layout),
            Drop::Across(tab, id, d, _) => {
                pane_transfer::drop_across(session, p.tab, p.pane, Some((tab, id, d)))
            }
            Drop::NewTab => pane_transfer::drop_across(session, p.tab, p.pane, None),
        };
        self.restore_drag_find();
        if let Err(error) = result {
            tracing::warn!("Cannot drop pane: {error}");
            self.status_toast = Some((
                self.tr("The pane could not be moved.").into(),
                Instant::now(),
            ));
            self.snap_back(p);
        }
    }
    pub(super) fn drag_overlay(
        &mut self, w: &mut Window, _cx: &mut Context<Self>,
    ) -> Option<gpui::Div> {
        #[cfg(windows)]
        let popup = self.pane_drag.popup.clone();
        #[cfg(windows)]
        let covered = self.pane_drag.press.as_ref().is_some_and(|p| p.covered);
        let Some((chip, pos, preview)) = self.pane_drag.image(w, self.prefs.motion) else {
            #[cfg(windows)]
            popup.close(_cx);
            return None;
        };
        // Paint the chip in exactly one place. Keep the proposed split in
        // the workspace even when the pointer's image crosses a client edge.
        #[cfg(windows)]
        let external = {
            let external = covered || tab_preview::crosses_window(chip.image_bounds(pos), w.viewport_size());
            let frame = if !popup.failed() && external {
                shortcut_tip::popup::Frame::pane(w, pos, chip, _cx)
            } else {
                None
            };
            let shown = frame.is_some();
            popup.request(frame, _cx);
            shown
        };
        #[cfg(not(windows))]
        let external = false;
        let inline = (!external).then(|| chip.draw(pos + point(px(12.), px(11.))));
        let accent = rgb(0x007aff);
        Some(
            div()
                .absolute()
                .inset_0()
                .overflow_hidden()
                .when_some(preview, |d, r| {
                    d.child(
                        div()
                            .absolute()
                            .left(r.left())
                            .top(r.top())
                            .w(r.size.width)
                            .h(r.size.height)
                            .rounded(px(8.))
                            .bg(gpui::Hsla::from(accent).opacity(0.25))
                            .border_2()
                            .border_color(accent),
                    )
                })
                .children(inline),
        )
    }
}

fn inside_window(p: Point<Pixels>, viewport: gpui::Size<Pixels>) -> bool {
    tab_drag::inside_strip(Bounds::new(point(px(0.), px(0.)), viewport), p)
}

impl State {
    fn image(
        &mut self, w: &Window, motion: Motion,
    ) -> Option<(&Chip, Point<Pixels>, Option<Bounds<Pixels>>)> {
        if let Some(p) = self.press.as_mut() {
            let chip = p.chip.as_ref()?;
            if cfg!(windows) && !w.is_window_hovered() {
                p.switch = None;
                p.preview = None;
                // A leave without an outside move has only a stale point.
                // Subsequent captured moves carry signed client coordinates.
                if !p.covered && inside_window(p.pointer, w.viewport_size()) {
                    return None;
                }
            }
            return Some((chip, p.pointer, p.preview));
        }
        let back = self.returning.as_ref()?;
        let elapsed = back.start.elapsed();
        #[cfg(all(windows, feature = "visual-tests"))]
        let elapsed = self.return_elapsed.unwrap_or(elapsed);
        let Some(pos) = back.position(elapsed)
            .filter(|_| motion != Motion::Off && !crate::config::reduce_motion())
        else {
            self.returning = None;
            return None;
        };
        w.request_animation_frame();
        Some((&self.returning.as_ref()?.chip, pos, None))
    }
}

impl Chip {
    #[cfg(any(windows, test))]
    fn image_bounds(&self, pointer: Point<Pixels>) -> Bounds<Pixels> {
        let pad = Self::MARGIN;
        Bounds::new(
            pointer + point(px(12. - pad), px(11. - pad)),
            size(px(self.width + 2. * pad), px(Self::HEIGHT + 2. * pad)),
        )
    }

    #[cfg(any(windows, test))]
    pub(super) fn desktop_rect(&self, pointer: (i32, i32), scale: f32) -> [i32; 4] {
        // Scale the pointer offset and shadow with the destination display,
        // not with the source window or the desktop's primary monitor.
        let bounds = self.image_bounds(point(px(0.), px(0.)));
        let device = |n: Pixels| (f32::from(n) * scale).round() as i32;
        [
            pointer.0 + device(bounds.left()),
            pointer.1 + device(bounds.top()),
            device(bounds.size.width),
            device(bounds.size.height),
        ]
    }

    #[cfg(windows)]
    pub(super) fn desktop_image(&self) -> gpui::Div {
        self.draw(point(px(Self::MARGIN), px(Self::MARGIN)))
    }

    fn draw(&self, origin: Point<Pixels>) -> gpui::Div {
        let dark = self.dark;
        div()
            .absolute()
            .left(origin.x)
            .top(origin.y)
            .w(px(self.width))
            .h(px(Self::HEIGHT))
            .px(px(11.5))
            .flex()
            .items_center()
            .rounded_full()
            .border(px(0.5))
            .border_color(if dark {
                gpui::white().opacity(0.18)
            } else {
                rgb(0x9e9ca0).into()
            })
            .bg(rgb(if dark { 0x2b2b2e } else { 0xeaeced }))
            .shadow(vec![gpui::BoxShadow {
                color: gpui::black().opacity(if dark { 0.45 } else { 0.22 }),
                offset: point(px(0.), px(3.)),
                blur_radius: px(10.),
                spread_radius: px(0.),
            }])
            .whitespace_nowrap()
            .text_size(px(13.))
            .text_color(self.foreground)
            .child(
                div()
                    .relative()
                    .mr(px(9.))
                    .size(px(24.))
                    .flex_shrink_0()
                    .child(
                        div()
                            .absolute()
                            .left(px(-1.))
                            .top(px(-1.))
                            .size(px(26.))
                            .child(crate::program::rotated_tile(
                                self.program,
                                dark,
                                0,
                                true,
                                0.,
                            )),
                    ),
            )
            .child(div().flex_shrink_0().child(self.title.clone()))
            .when_some(self.path.clone(), |d, path| {
                d.child(
                    div()
                        .flex_shrink_0()
                        .text_color(self.secondary)
                        .child(path),
                )
            })
    }
}

pub(super) fn commit_layout(session: &mut SessionModel, layout: PaneLayout) -> anyhow::Result<()> {
    let mut next = session
        .active_tab()
        .cloned()
        .ok_or_else(|| anyhow::anyhow!("Missing tab"))?;
    next.layout = layout;
    if let Some(client) = &session.client {
        let params = next
            .layout_request()
            .ok_or_else(|| anyhow::anyhow!("Missing window"))?;
        let reply = client.call_rpc("window.set_floating", params)?;
        anyhow::ensure!(reply["ok"] == true, "Server refused pane drop");
    }
    *session.active_tab_mut().unwrap() = next;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pane_image_extends_beyond_its_grip_and_scales_with_the_destination() {
        let chip = Chip {
            width: 156.,
            program: 0,
            title: "Build".into(),
            path: None,
            foreground: gpui::black(),
            secondary: gpui::black(),
            dark: false,
        };
        let viewport = size(px(800.), px(600.));
        let at = |x, y| point(px(x), px(y));
        let crosses = |x, y| tab_preview::crosses_window(chip.image_bounds(at(x, y)), viewport);
        assert!(!crosses(620., 547.));
        assert!(crosses(620.5, 547.) && crosses(620., 547.5));
        assert!(crosses(-0.5, 100.) && crosses(80., 0.));
        assert!(inside_window(at(799., 599.), viewport));
        assert!(!inside_window(at(800., 599.), viewport));
        assert!(!inside_window(at(-1., 50.), viewport));
        assert_eq!(chip.desktop_rect((-600, 200), 1.), [-600, 199, 180, 54]);
        assert_eq!(chip.desktop_rect((-600, 200), 1.5), [-600, 198, 270, 81]);
        assert_eq!(chip.desktop_rect((350, -120), 2.), [350, -122, 360, 108]);
    }

    #[test]
    fn canceled_chip_keeps_the_grip_and_returns_without_overshooting() {
        let from = point(px(844.), px(520.));
        let to = point(px(44.), px(64.));
        let (pane, _wire) = TerminalPane::fixture_focus();
        let back = Return {
            chip: Chip::capture(&pane, Language::English, (gpui::black(), gpui::white()), false, |_| 50.),
            start: Instant::now(),
            from,
            to,
        };
        assert_eq!(back.position(Duration::ZERO), Some(from));
        assert_eq!(back.position(RETURN / 2), Some(point(px(144.), px(121.))));
        assert_eq!(back.position(RETURN), None);
    }

    #[test]
    fn drag_image_keeps_its_program_and_label_while_terminal_updates() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = "codex".into();
        *pane.label.lock().unwrap() = Some("Build".into());
        let chip = Chip::capture(&pane, Language::English, (gpui::black(), gpui::white()), true, |_| 40.);
        *pane.program_name.lock().unwrap() = "powershell".into();
        *pane.label.lock().unwrap() = Some("Review".into());
        assert_eq!(chip.program, crate::program::program("codex"));
        assert!(!crate::program::shell(chip.program));
        assert_eq!(chip.title.as_ref(), "Build");
        assert!(chip.dark);
    }

    #[test]
    fn drag_chip_keeps_the_localized_command_header_when_the_run_changes() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.label.lock().unwrap() = Some("Review".into());
        pane.sample_run(Some(&fugue_protocol::AgentCommandRun {
            id: "cmd_studio".into(),
            name: "Studio".into(),
            state: "failed".into(),
            ..Default::default()
        }));
        let lang = Language::SimplifiedChinese;
        let (title, detail) = pane.header_caption(lang);
        let chip = Chip::capture(&pane, lang, (gpui::black(), gpui::white()), false, |_| 40.);
        pane.sample_run(None);
        assert_eq!(chip.title.as_ref(), "Studio");
        assert_eq!(chip.title.as_ref(), title);
        assert_eq!(chip.path, Some(format!(" {detail}").into()));
        assert_ne!(pane.header_caption(lang).1, detail);
    }

    #[test]
    fn compact_boundaries_have_a_single_owner_and_tiny_targets_stay_centered() {
        let rect = |x, y| Bounds::new(point(px(x), px(y)), size(px(300.), px(120.)));
        let left = rect(0., 0.);
        let seam = point(px(300.), px(60.));
        assert_eq!(Placement::at(seam, left), None);
        assert_eq!(Placement::at(seam, rect(300., 0.)), Some(Placement::Edge(Direction::Left)));
        let seam = point(px(150.), px(120.));
        assert_eq!(Placement::at(seam, left), None);
        assert_eq!(Placement::at(seam, rect(0., 120.)), Some(Placement::Edge(Direction::Up)));
        let tiny = Bounds::new(point(px(8.), px(5.)), size(px(3.), px(6.)));
        let preview = Placement::Swap.preview(tiny);
        assert_eq!(preview.origin, tiny.center());
        assert_eq!(preview.size, size(px(0.), px(0.)));
    }

    #[test]
    fn drop_uses_normalized_quarters_and_insets_current_target() {
        use Direction::*;
        let r = Bounds::new(point(px(80.), px(20.)), size(px(200.), px(400.)));
        for (x, y, d) in [
            (86., 300., Left),
            (260., 330., Right),
            (119., 40., Up),
            (211., 411., Down),
            (100., 60., Left),
        ] {
            assert_eq!(
                Placement::at(point(px(x), px(y)), r),
                Some(Placement::Edge(d))
            );
        }
        assert_eq!(
            Placement::at(point(px(130.), px(120.)), r),
            Some(Placement::Swap)
        );
        assert_eq!(Placement::at(point(px(79.), px(102.)), r), None);
        assert_eq!(
            Placement::Edge(Down).preview(r),
            Bounds::new(point(px(84.), px(220.)), size(px(192.), px(196.)))
        );
        assert_eq!(
            Placement::Edge(Right).preview(r),
            Bounds::new(point(px(180.), px(24.)), size(px(96.), px(392.)))
        );
    }
    #[test]
    fn local_swap_preserves_divider_and_cross_tab_center_inserts_after() {
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split_at(a, Direction::Right, b, d);
        tab.resize_split(d, 0.34);
        let swapped = proposed(&tab, a, b, Placement::Swap, false).unwrap();
        assert!(
            matches!(swapped,PaneLayout::Split{id,ratio,..} if id==d && (ratio-0.34).abs()<0.001)
        );
        assert_eq!(swapped.pane_ids(), [b, a]);
        let added = proposed(&tab, c, a, Placement::Swap, true).unwrap();
        assert_eq!(added.pane_ids(), [a, c, b]);
        assert_eq!(tab.layout.pane_ids(), [a, b]);
        assert!(
            matches!(added,PaneLayout::Split{id,ratio,..} if id==d && (ratio-0.34).abs()<0.001)
        );
        assert!(proposed(&tab, a, a, Placement::Swap, false).is_none());
        assert!(proposed(&tab, c, b, Placement::Swap, false).is_none());
        assert!(proposed(&tab, b, a, Placement::Swap, true).is_none());
        tab.zoomed_pane = Some(b);
        assert!(proposed(&tab, b, a, Placement::Swap, false).is_none());
    }
    #[test]
    fn spring_loaded_pane_drop_requires_both_tabs_to_still_be_unzoomed() {
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut source = TabModel::single(a);
        source.split_at(a, Direction::Right, b, Uuid::new_v4());
        let mut receiver = TabModel::single(c);
        receiver.split_at(c, Direction::Right, d, Uuid::new_v4());
        let origin = source.id;
        let destination = receiver.id;
        let layout = source.layout.clone();
        let mut tabs = [source, receiver];
        assert!(drag_tabs_match(&tabs, origin, &layout, destination));
        assert!(!drag_tabs_match(&tabs[..1], origin, &layout, destination));
        tabs[1].zoomed_pane = Some(c);
        assert!(!drag_tabs_match(&tabs, origin, &layout, destination));
        assert!(drag_tabs_match(&tabs, origin, &layout, origin));
        tabs[1].zoomed_pane = None;
        tabs[0].zoomed_pane = Some(a);
        assert!(!drag_tabs_match(&tabs, origin, &layout, destination));
    }

    #[test]
    fn each_edge_removes_the_old_leaf_and_inserts_only_once() {
        let (a, b) = (Uuid::new_v4(), Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split_at(a, Direction::Right, b, Uuid::new_v4());
        for d in Direction::ALL {
            let next = proposed(&tab, a, b, Placement::Edge(d), false).unwrap();
            assert!(matches!(next,PaneLayout::Split{axis,..} if axis==d.axis()));
            assert_eq!(next.pane_ids(), if d.before() { [a, b] } else { [b, a] });
        }
    }
}
