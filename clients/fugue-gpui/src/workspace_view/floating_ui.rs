use super::*;
use crate::floating::Layer;
use gpui::{CursorStyle, Point};
use std::time::Instant;

/// The source grid is measured at invocation. Its normalized layer frame
/// continues to project into the current canvas if the window was resized.
#[derive(Clone, Copy)]
pub(super) struct Placement {
    bounds: Rect,
    grid: pane_actions::Space,
}

impl Placement {
    pub(super) fn apply(self, tab: &mut crate::model::TabModel, pane: Uuid) -> Option<Transfer> {
        let (source, fallback) = self.grid.float_placement(tab, pane);
        tab.toggle_float_at(pane, self.bounds, self.grid.floating_leaf, source, fallback)
            .then_some(Transfer { pane, source })
    }
}

pub(super) struct Transfer {
    pane: Uuid,
    source: Option<Rect>,
}

#[derive(Clone, Copy)]
pub(super) struct Lift {
    pub(super) pane: Uuid,
    pub(super) from: Option<Rect>,
    pub(super) destination: Rect,
    pub(super) start: Instant,
}

#[derive(Clone, Copy)]
pub(super) struct Drag {
    pub(super) owner: divider::ContextKey,
    pane: Uuid,
    origin: Point<Pixels>,
    edges: (i8, i8),
    canvas: Rect,
    frame: Rect,
    minimum: (f32, f32),
    scale: f32,
    original: Rect,
    last: Rect,
    held_at: Option<Instant>,
}

const EDGES: [(i8, i8); 8] = [
    (-1, 0),
    (1, 0),
    (0, -1),
    (0, 1),
    (-1, -1),
    (1, 1),
    (-1, 1),
    (1, -1),
];

fn cursor(edges: (i8, i8)) -> CursorStyle {
    use CursorStyle::*;
    match edges {
        (0, 0) => Arrow,
        (0, _) => ResizeUpDown,
        (_, 0) => ResizeLeftRight,
        (x, y) if x == y => ResizeUpLeftDownRight,
        _ => ResizeUpRightDownLeft,
    }
}

impl Drag {
    pub(super) fn moving(&self) -> bool {
        self.edges == (0, 0)
    }
    pub(super) fn cursor(&self) -> CursorStyle {
        cursor(self.edges)
    }
    fn position(&self, point: Point<Pixels>) -> Rect {
        let delta = point - self.origin;
        let snap = |d: Pixels| (f32::from(d) * self.scale).round() / self.scale;
        let (dx, dy) = (snap(delta.x), snap(delta.y));
        if !dx.is_finite() || !dy.is_finite() {
            return self.last;
        }
        let next = self
            .frame
            .drag(self.canvas, self.minimum, self.edges, dx, dy);
        // A click must not round the normalized geometry or change the size
        // that will be restored when a temporarily small window grows again.
        if next == self.frame {
            self.original
        } else {
            next.normalized(self.canvas)
        }
    }
}

#[derive(Default)]
pub(super) struct Taskbar {
    hovered: Option<String>,
    frames: close_prompt::Anchors,
    animations: HashMap<String, Capsule>,
}
#[cfg(feature = "visual-tests")]
impl Taskbar {
    pub(super) fn is_hovered(&self) -> bool {
        self.hovered.is_some()
    }
}
// Layer IDs are stable when the first pane of a group closes. Fall back to
// a member only for legacy server snapshots without a UUID layer ID.
fn restore_key(layer: &Layer) -> Option<Uuid> {
    Uuid::parse_str(&layer.id)
        .ok()
        .or_else(|| layer.layout.pane_ids().first().copied())
}

pub(super) fn capsule_contains(bounds: gpui::Bounds<Pixels>, point: Point<Pixels>) -> bool {
    rounded_contains(bounds, point, f32::INFINITY)
}

pub(super) fn rounded_contains(bounds: gpui::Bounds<Pixels>, point: Point<Pixels>, radius: f32) -> bool {
    let width = f32::from(bounds.size.width);
    let height = f32::from(bounds.size.height);
    let r = radius.min(width.min(height) / 2.);
    if r <= 0. {
        return false;
    }
    let x = f32::from(point.x - bounds.left());
    let y = f32::from(point.y - bounds.top());
    let dx = x - x.clamp(r, width - r);
    let dy = y - y.clamp(r, height - r);
    dx * dx + dy * dy <= r * r
}

// A single, tail-truncated line, with only the directory in secondary ink.
// The tooltip uses the same unabridged string even if the title alone fills it.
fn capsule_label(mut title: String, path: &str) -> (String, std::ops::Range<usize>) {
    let start = title.len();
    if !path.is_empty() {
        title.push(' ');
        title.push_str(path);
    }
    let end = title.len();
    (title, start..end)
}

fn caption_cut(text: &str, fits: impl Fn(usize) -> bool) -> usize {
    use unicode_segmentation::UnicodeSegmentation;
    text.grapheme_indices(true)
        .map(|(i, _)| i)
        .take_while(|&i| fits(i))
        .last()
        .unwrap_or(0)
}

// The measured line includes both text runs. GPUI's StyledText clips
// overlapping runs without adding a trailing ellipsis.
fn capsule_text(text: String, title_end: usize, primary: Hsla, scale: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, cx| {
            let font = window.text_style().font();
            let run = |len: usize, alpha| gpui::TextRun {
                len,
                font: font.clone(),
                color: primary.opacity(alpha),
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            let shape = |value: &str, split: usize| {
                let runs = [run(split, 0.85), run(value.len() - split, 0.55)];
                let count = if split == value.len() { 1 } else { 2 };
                window.text_system().shape_line(
                    value.to_owned().into(),
                    px(13. * scale),
                    &runs[..count],
                    None,
                )
            };
            let mut line = shape(&text, title_end);
            if line.width > bounds.size.width {
                let room = bounds.size.width - shape("…", "…".len()).width - px(1.);
                let cut = caption_cut(&text, |i| line.x_for_index(i) <= room);
                let trimmed = format!("{}…", &text[..cut]);
                let split = if cut <= title_end {
                    trimmed.len()
                } else {
                    title_end
                };
                line = shape(&trimmed, split);
            }
            let _ = line.paint(bounds.origin, bounds.size.height, window, cx);
        },
    )
    .flex_1()
    .min_w_0()
    .h(px(18. * scale))
    // The SwiftUI HStack leaves its final gap before the flexible spacer.
    .mr(px(8. * scale))
}

// FloatingTaskbar uses the tab's shared icon order for its label. Restoring
// the group still uses the local keyboard focus history.
fn representative(icons: &[Uuid], members: &[Uuid]) -> Option<Uuid> {
    icons
        .iter()
        .find(|id| members.contains(id))
        .or(members.first())
        .copied()
}

struct Capsule {
    from_right: f32,
    right: f32,
    moved: Instant,
    shown: bool,
    visibility: f32,
    changed: Instant,
    hover: f32,
    over: bool,
    entered: Instant,
}
impl Capsule {
    fn new(now: Instant, right: f32) -> Self {
        Self {
            from_right: right,
            right,
            moved: now,
            shown: true,
            visibility: 0.,
            changed: now,
            hover: 0.,
            over: false,
            entered: now,
        }
    }
    // A disappearing button fades in place and no longer occupies a slot.
    // When another restore interrupts a slide, continue from its current position.
    fn position(&mut self, now: Instant, target: Option<f32>, motion: Motion) -> (f32, bool) {
        let age = now.saturating_duration_since(self.moved).as_secs_f32();
        let t = if age >= 0.6 {
            1.
        } else {
            motion.progress(age, false)
        };
        let current = self.from_right + (self.right - self.from_right) * t;
        let target = target.unwrap_or(current);
        if self.right != target || motion == Motion::Off {
            self.from_right = if motion == Motion::Off {
                target
            } else {
                current
            };
            self.right = target;
            self.moved = now;
            return (self.from_right, self.from_right != target);
        }
        (current, age < 0.6 && self.from_right != target)
    }

    fn sample(
        &mut self,
        now: Instant,
        shown: bool,
        over: bool,
        motion: Motion,
    ) -> (f32, f32, bool) {
        let sample = |from: f32, to: bool, t: f32| from + ((to as u8 as f32) - from) * t;
        let age = (now - self.changed).as_secs_f32();
        let t = if age >= 0.6 {
            1.
        } else {
            motion.progress(age, false)
        };
        let mut visible = sample(self.visibility, self.shown, t);
        let elapsed = (now - self.entered).as_secs_f32();
        let mut swell = sample(
            self.hover,
            self.over,
            settings_switch::ease_out(elapsed / 0.12),
        );
        if self.shown != shown {
            self.visibility = visible;
            self.shown = shown;
            self.changed = now;
        }
        if self.over != over {
            self.hover = swell;
            self.over = over;
            self.entered = now;
        }
        if motion == Motion::Off {
            visible = shown as u8 as f32;
            swell = over as u8 as f32;
            self.visibility = visible;
            self.hover = swell;
        }
        let running = motion != Motion::Off
            && ((now - self.changed).as_secs_f32() < 0.6
                || (now - self.entered).as_secs_f32() < 0.12);
        (visible, swell, running)
    }
}

impl FugueWorkspace {
    pub(super) fn validate_restore_press(&mut self) {
        let Some(ChromeControl::RestoreFloating(key)) = self.chrome_press else {
            return;
        };
        let present = self
            .active_session()
            .and_then(|s| s.active_tab())
            .is_some_and(|tab| {
                tab.zoomed_pane.is_none()
                    && tab
                        .floating
                        .iter()
                        .any(|l| l.minimized && restore_key(l) == Some(key))
            });
        if !present || !self.can_restore_floating() {
            self.chrome_press = None;
        }
    }

    fn can_restore_floating(&self) -> bool {
        self.window_active && self.accepts_pane_header() && self.header_layout_current()
            && !self.settings_sheet_visible() && self.footer.popup.is_none()
    }

    pub(super) fn float_state(&self) -> Option<bool> {
        let tab = self.active_session()?.active_tab()?;
        if tab.layer_index(tab.focused_pane).is_some() {
            Some(true)
        } else if tab.layout.pane_ids().len() > 1 {
            Some(false)
        } else {
            None
        }
    }

    // Coordinates relative to the padded pane area, in logical pixels.
    pub(super) fn floating_canvas(&self, window: &Window) -> Rect {
        let pad = self.prefs.pane_style.gap_px();
        let above = self.prefs.tab_style == TabStyle::Above;
        let sidebar = if above {
            0.
        } else {
            self.sidebar_fraction.max(0.) * self.prefs.sidebar_width
        };
        let top = if above {
            if pad == 0. {
                40.
            } else {
                46.
            }
        } else {
            pad
        };
        let overhang = if pad == 0. && sidebar > 0.5 { 1. } else { 0. };
        let inset = (4. - pad).max(0.);
        let w = f32::from(window.viewport_size().width) + 2. * overhang
            - sidebar
            - pad * (if sidebar > 0.5 { 1. } else { 2. });
        let h = f32::from(window.viewport_size().height) - top - pad;
        Rect::new(
            inset + overhang,
            inset,
            (w - (inset + overhang) * 2.).max(1.),
            (h - inset * 2.).max(1.),
        )
    }

    pub(super) fn change_floating(
        &mut self, cmd: AppCommand, window: &mut Window, cx: &mut Context<Self>,
    ) {
        // PaneActions.swift creates a right split, then toggles the new
        // terminal. From a floating group this docks the new leaf and
        // leaves the original group intact.
        let create = cmd == AppCommand::NewFloatingPane;
        if create
            && self
                .pane_actions(window)
                .split(AppCommand::SplitColumns)
                .is_none()
        {
            return;
        }
        let bounds = self.floating_canvas(window);
        let tiled = pane_actions::Space::tiled(
            bounds,
            self.prefs.pane_style.gap_px(),
            window.scale_factor(),
            &self.prefs,
        );
        let placement = Placement { bounds, grid: tiled };
        if create && self.active_session().is_some_and(|s| s.client.is_some()) {
            self.queue_floating_terminal(placement, cx);
            return;
        }
        self.float_motion = None;
        let Some(session) = self.active_session_mut() else {
            return;
        };
        if create {
            if let Err(err) = session.split_focused(SplitAxis::Columns) {
                self.terminal_launch_error(err);
                return;
            }
        }
        let Some(tab) = session.active_tab_mut() else {
            return;
        };
        let previous = tab.focused_pane;
        let mut transfer = None;
        match cmd {
            AppCommand::ToggleFloating | AppCommand::NewFloatingPane => {
                transfer = placement.apply(tab, tab.focused_pane);
                if transfer.is_none() {
                    return;
                }
            }
            AppCommand::MinimizeFloating | AppCommand::MinimizeAllFloating => {
                tab.toggle_minimize(cmd == AppCommand::MinimizeAllFloating);
            }
            _ => return,
        }
        // WorkspaceSessionDomain returns no focus request when a visible
        // tiled pane keeps focus during a minimize/restore-all toggle.
        // Selecting its Find query again would discard the current caret.
        let request_focus = transfer.is_some() || previous != tab.focused_pane;
        session.save_layers();
        if let Some(transfer) = transfer {
            self.animate_transfer(transfer, create);
        }
        if request_focus {
            self.focus_navigation_target(window);
        }
    }

    pub(super) fn animate_transfer(&mut self, transfer: Transfer, create: bool) {
        let Transfer { pane, source } = transfer;
        let current = self.pane_motion.transfer(pane, source.is_none(), self.prefs.motion);
        self.float_motion = source.map(|rect| Lift {
            pane,
            from: (!create).then_some(current.unwrap_or(rect)),
            destination: rect,
            start: self.pane_motion.now(),
        });
    }

    pub(super) fn held_floating_motion(&self) -> Option<(Uuid, Instant)> {
        let ResizeDrag::Layer(d) = self.resizing? else {
            return None;
        };
        Some((d.pane, d.held_at?))
    }

    pub(super) fn hold_grid_for_drag(&self) -> bool {
        match self.resizing {
            Some(ResizeDrag::Layer(d)) => !d.moving(),
            other => other.is_some(),
        }
    }

    pub(super) fn start_drag(
        &mut self,
        pane: Uuid,
        origin: Point<Pixels>,
        edges: (i8, i8),
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(owner) = self.resize_context(window) else {
            return;
        };
        self.end_resize(cx);
        let canvas = self.floating_canvas(window);
        let leaf = self
            .prefs
            .terminal_cell(window.scale_factor())
            .pane_minimum(true);
        let Some(tab) = self.active_session().and_then(|s| s.active_tab()) else {
            return;
        };
        let Some(index) = tab.layer_index(pane) else {
            return;
        };
        let layer = &tab.floating[index];
        if layer.minimized {
            return;
        }
        let minimum = layer.layout.minimum(leaf);
        let scale = window.scale_factor();
        let original = layer.unit;
        let target = original.project(canvas, minimum, scale);
        // While returning from zoom or lifting a tile, a grip follows the
        // visible group. Do not write this transient size into the model
        // unless the press turns into a drag.
        let (frame, held_at) = self
            .pane_motion
            .backdrop(&layer.id, self.prefs.motion)
            .filter(|(shown, _, _)| *shown != target)
            .map_or((target, None), |(shown, _, at)| {
                (
                    shown.normalized(canvas).project(canvas, minimum, scale),
                    Some(at),
                )
            });
        if let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
            tab.focus(pane);
        }
        self.filter_focused = false;
        self.focus_handle.focus(window);
        // Edge grips focus the floating member just like its header.
        self.focus_navigation_target(window);
        self.tab_preview.clear();
        if held_at.is_none() {
            self.float_motion = None;
        }
        self.resizing = Some(ResizeDrag::Layer(Drag {
            owner,
            pane,
            origin,
            edges,
            canvas,
            frame,
            minimum,
            scale,
            original,
            last: original,
            held_at,
        }));
        cx.notify();
    }

    pub(super) fn validate_layer(&mut self, window: &Window, cx: &mut Context<Self>) {
        let Some(ResizeDrag::Layer(d)) = self.resizing else {
            return;
        };
        let valid = self.resize_context(window) == Some(d.owner)
            && self.floating_canvas(window) == d.canvas
            && window.scale_factor() == d.scale
            && self
                .active_session()
                .and_then(|s| s.active_tab())
                .is_some_and(|tab| {
                    tab.focused_pane == d.pane
                        && tab.layer_index(d.pane).is_some_and(|i| {
                            let layer = &tab.floating[i];
                            !layer.minimized
                                && layer.unit == d.last
                                && layer
                                    .layout
                                    .minimum(self.prefs.terminal_cell(d.scale).pane_minimum(true))
                                    == d.minimum
                        })
                });
        if !valid {
            self.end_resize(cx)
        }
    }

    pub(super) fn track_layer(
        &mut self,
        point: Point<Pixels>,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        self.validate_layer(window, cx);
        let Some(ResizeDrag::Layer(mut d)) = self.resizing else {
            return;
        };
        let next = d.position(point);
        if next == d.last {
            return;
        }
        if let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
            if let Some(index) = tab.layer_index(d.pane) {
                tab.floating[index].unit = next;
                d.last = next;
                d.held_at = None;
                self.float_motion = None;
                self.resizing = Some(ResizeDrag::Layer(d));
                cx.notify()
            }
        }
    }
    pub(super) fn restore_floating(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        // Resolve the group again on release. A zoom, sheet or server
        // update can arrive before the next render validates the press.
        if !self.can_restore_floating() {
            return;
        }
        let Some(session) = self.active_session_mut() else { return };
        let Some(tab) = session.active_tab_mut().filter(|t| t.zoomed_pane.is_none()) else {
            return;
        };
        let Some(index) = tab.floating.iter().position(|l| l.id == id && l.minimized) else {
            return;
        };
        tab.restore_layer(index);
        session.save_layers();
        self.filter_focused = false;
        self.focus_handle.focus(window);
        // The restored member may own an open Find editor. Route input
        // now, before the next keystroke can reach either terminal.
        self.focus_navigation_target(window);
        cx.notify();
    }

    fn handles(
        &self,
        pane: Uuid,
        frame: Rect,
        cx: &Context<Self>,
    ) -> Vec<gpui::Stateful<gpui::Div>> {
        let mut handles = Vec::with_capacity(8);
        for (x, y) in EDGES {
            let cursor = cursor((x, y));
            let thickness = if x != 0 && y != 0 { 16. } else { 8. };
            let axis = |p: f32, length: f32, edge: i8| match edge {
                -1 => (p - thickness / 2., thickness),
                1 => (p + length - thickness / 2., thickness),
                _ => (p + 8., (length - 16.).max(0.)),
            };
            let (left, w) = axis(frame.x, frame.w, x);
            let (top, h) = axis(frame.y, frame.h, y);
            handles.push(
                div()
                    .id(SharedString::from(format!("resize-{pane}-{x}-{y}")))
                    .map(|d| self.block_terminal_drop(d))
                    .absolute()
                    .left(px(left))
                    .top(px(top))
                    .w(px(w))
                    .h(px(h))
                    .occlude()
                    .cursor(cursor)
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                            cx.stop_propagation();
                            this.start_drag(pane, ev.position, (x, y), window, cx);
                            cx.notify();
                        }),
                    ),
            );
        }
        handles
    }

    pub(super) fn render_layers(
        &mut self,
        base: gpui::AnyElement,
        layers: &[Layer],
        focused: Uuid,
        zoomed: Option<Uuid>,
        panes: &HashMap<Uuid, Arc<TerminalPane>>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        if layers.is_empty() {
            self.floating_bar = Default::default()
        }
        let departing = self.departing_layers(panes, window, cx);
        if layers.is_empty() && departing.is_empty() && !self.prefs.highlight_active_pane {
            return base;
        }
        let canvas = self.floating_canvas(window);
        let theme = self.theme();
        let mut content = div()
            .size_full()
            .relative()
            .child(base)
            .children(self.pane_border.overlay(None))
            .children(departing);
        let mut order = layers.iter().collect::<Vec<_>>();
        order.sort_by_key(|l| l.layout.pane_ids().contains(&focused));
        let leaf = self
            .prefs
            .terminal_cell(window.scale_factor())
            .pane_minimum(true);
        for layer in order {
            let ids = layer.layout.pane_ids();
            let target = if ids.contains(&focused) {
                focused
            } else {
                ids[0]
            };
            let mut frame =
                layer
                    .unit
                    .project(canvas, layer.layout.minimum(leaf), window.scale_factor());
            let mode = if layer.minimized {
                pane_motion::Mode::Minimized
            } else if let Some(id) = zoomed {
                if ids.contains(&id) {
                    frame = Rect::new(0., 0., canvas.w + 2. * canvas.x, canvas.h + 2. * canvas.y);
                    pane_motion::Mode::Zoomed
                } else {
                    pane_motion::Mode::Sibling
                }
            } else {
                pane_motion::Mode::Normal
            };
            let mut alpha = 1.;
            let held = self
                .held_floating_motion()
                .filter(|(id, _)| ids.contains(id));
            if let Some(lift) = self
                .float_motion
                .as_mut()
                .filter(|_| mode == pane_motion::Mode::Normal)
            {
                if ids.as_slice() == [lift.pane] {
                    let start = lift.from.unwrap_or(frame);
                    lift.destination = frame;
                    let now = held.map_or_else(|| self.pane_motion.now(), |(_, at)| at);
                    let elapsed = now.saturating_duration_since(lift.start);
                    let t = self.prefs.motion.progress(elapsed.as_secs_f32(), false);
                    let lerp = |a: f32, b: f32| a + (b - a) * t;
                    frame = Rect::new(
                        lerp(start.x, frame.x),
                        lerp(start.y, frame.y),
                        lerp(start.w, frame.w),
                        lerp(start.h, frame.h),
                    );
                    alpha = t.clamp(0., 1.);
                }
            }
            let body = self.present_panes(
                Some(layer.id.clone()),
                mode,
                &layer.layout,
                pane_actions::Space::floating(frame, leaf),
                focused,
                panes,
                false,
                window,
                cx,
            );
            let (surface, opacity) = self
                .pane_motion
                .backdrop(&layer.id, self.prefs.motion)
                .map(|(rect, alpha, _)| (rect, alpha))
                .unwrap_or((frame, if mode.hidden() { 0. } else { 1. }));
            // The backing surface follows the group. Each pane moves around
            // its own centre and may cross the destination frame on restore.
            if opacity > 0. {
                content = content.child(
                    div()
                        .absolute()
                        .left(px(surface.x))
                        .top(px(surface.y))
                        .w(px(surface.w))
                        .h(px(surface.h))
                        .rounded(px(10.))
                        .bg(theme.background)
                        .opacity(alpha * opacity)
                        // Exiting snapshots never own input, even when a spring
                        // leaves an almost transparent backdrop for one more frame.
                        .when(!mode.hidden(), |d| self.block_terminal_drop(d.occlude()))
                        .shadow(vec![gpui::BoxShadow {
                            color: hsla(0., 0., 0., 0.14),
                            offset: gpui::point(px(0.), px(5.)),
                            blur_radius: px(16.),
                            spread_radius: px(0.),
                        }]),
                );
            }
            content = content.child(
                div()
                    .id(SharedString::from(format!("layer-{}", layer.id)))
                    .absolute()
                    .left(px(frame.x))
                    .top(px(frame.y))
                    .w(px(frame.w))
                    .h(px(frame.h))
                    .child(body),
            );
            // Match the active frame's zIndex. During a focus fade the
            // previous group's stroke remains behind higher floating cards.
            if opacity > 0. {
                content = content.children(self.pane_border.overlay(Some(ids)));
            }
            if mode == pane_motion::Mode::Normal && opacity > 0. {
                content = content.children(self.handles(target, surface, cx));
            }
        }
        if zoomed.is_some() {
            self.floating_bar = Default::default();
            return content.into_any_element();
        }
        let motion = if crate::config::reduce_motion() {
            Motion::Off
        } else {
            self.prefs.motion
        };
        let now = self.pane_motion.now();
        let bar = &mut self.floating_bar;
        bar.animations
            .retain(|id, _| layers.iter().any(|l| l.id == *id));
        if !self.window_active
            || !layers
                .iter()
                .any(|l| l.minimized && Some(&l.id) == bar.hovered.as_ref())
        {
            bar.hovered = None;
        }
        bar.frames.clear();
        let mut remaining = layers.iter().filter(|layer| layer.minimized).count();
        if remaining == 0 && bar.animations.is_empty() {
            return content.into_any_element();
        }
        let icons = self
            .active_session()
            .and_then(|s| s.active_tab())
            .map(|tab| tab.icon_panes(5))
            .unwrap_or_default();
        for layer in layers {
            if !layer.minimized && !self.floating_bar.animations.contains_key(&layer.id) {
                continue;
            }
            let target = layer.minimized.then(|| {
                remaining -= 1;
                remaining as f32 * (176. + 8.)
            });
            let over = self.floating_bar.hovered.as_ref() == Some(&layer.id);
            let capsule = self
                .floating_bar
                .animations
                .entry(layer.id.clone())
                .or_insert_with(|| Capsule::new(now, target.unwrap_or_default()));
            let (offset, moving) = capsule.position(now, target, motion);
            let (visibility, swell, running) = capsule.sample(now, layer.minimized, over, motion);
            if running || moving {
                window.request_animation_frame()
            } else if !layer.minimized {
                self.floating_bar.animations.remove(&layer.id);
                continue;
            }
            let members = layer.layout.pane_ids();
            let Some(pane) = representative(&icons, &members).and_then(|id| panes.get(&id)) else {
                continue;
            };
            let (caption, path) = capsule_label(pane.program_title(), &pane.short_cwd());
            let program = crate::program::for_pane(pane);
            let shortcut = self
                .prefs
                .shortcuts
                .display(AppCommand::MinimizeFloating, "");
            let show = if self.prefs.language.is_chinese() {
                "显示"
            } else {
                "Show"
            };
            let tip = format!("{show} {caption}");
            let primary = if theme.dark {
                gpui::white()
            } else {
                gpui::black()
            };
            let enter = 0.6 + 0.4 * visibility;
            let scale = enter * (1. + 0.03 * swell);
            let Some(key) = restore_key(layer) else {
                continue;
            };
            let control = ChromeControl::RestoreFloating(key);
            let pressed = over && self.chrome_press == Some(control);
            // Scale the hit region as well as the pixels. During insertion the
            // top left of the final slot is still exposed terminal content.
            let animated = div()
                .absolute()
                .right(px(12. + offset - 88. * (scale - enter)))
                .bottom(px(12. - 15. * (scale - enter)))
                .w(px(176. * scale))
                .h(px(30. * scale))
                .rounded_full()
                .flex()
                .items_center()
                .overflow_hidden()
                .gap(px(8. * scale))
                .pl(px(10. * scale))
                .pr(px(12. * scale))
                .opacity(visibility.clamp(0., 1.) * if pressed { 0.5 } else { 1. })
                .border(px(0.5))
                .border_color(primary.opacity(0.1))
                .bg(if self.prefs.glass {
                    theme.surface
                } else if theme.dark {
                    rgb(0x1e1e1e).into()
                } else {
                    gpui::white()
                })
                .shadow(vec![gpui::BoxShadow {
                    color: hsla(0., 0., 0., if theme.dark { 0.3 } else { 0.1 }),
                    offset: gpui::point(px(0.), px(2.)),
                    blur_radius: px(6.),
                    spread_radius: px(0.),
                }])
                .child(
                    // ProgramIconStack reserves 20 points for a single icon.
                    // Its one-point artwork bleed is outside the layout slot.
                    div()
                        .relative()
                        .size(px(20. * scale))
                        .flex_shrink_0()
                        .child(
                            self.tab_art(program, 0, true, 0., 20. * scale)
                                .left(px(-scale))
                                .top_0()
                                .size_full(),
                        ),
                )
                .child(capsule_text(caption, path.start, primary, scale));
            let hover_id = layer.id.clone();
            let id = layer.id.clone();
            let frames = self.floating_bar.frames.clone();
            let update_hover = cx.listener(move |v, inside: &bool, _, cx| {
                if *inside {
                    v.floating_bar.hovered = Some(hover_id.clone());
                } else if v.floating_bar.hovered.as_ref() == Some(&hover_id) {
                    v.floating_bar.hovered = None;
                }
                cx.notify();
            });
            content = content.child(
                animated
                    .id(SharedString::from(format!("restore-{id}")))
                    .map(|d| {
                        #[cfg(windows)]
                        let d = d.child(self.native_drop.measure(paste_ui::drop_target::Area::Restore));
                        d
                    })
                    .when(layer.minimized && visibility > 0., |d| {
                        d.occlude()
                            .cursor_pointer()
                            .child(frames.measure(key))
                            .child(self.tips.tracked_anchor(
                                control,
                                tip,
                                shortcut,
                                move |inside, w, cx| {
                                    if inside != over {
                                        w.defer(cx, move |w, cx| update_hover(&inside, w, cx));
                                    }
                                },
                            ))
                            .primary_action_if(
                                control,
                                cx,
                                move |position| {
                                    frames
                                        .frame(key)
                                        .is_some_and(|bounds| capsule_contains(bounds, position))
                                },
                                move |v, w, cx| v.restore_floating(&id, w, cx),
                            )
                    }),
            );
        }
        content.into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_delayed_float_moves_only_the_new_leaf_and_preserves_zoom() {
        let [a, b, c] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = crate::model::TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        tab.zoomed_pane = Some(b);
        let before = tab.recent_focus.clone();
        let bounds = Rect::new(0., 0., 1600., 900.);
        let placement = Placement {
            bounds,
            grid: pane_actions::Space::tiled(bounds, 8., 1., &FuguePreferences::default()),
        };
        tab.insert_split(a, Direction::Right, c, Uuid::new_v4());
        let transfer = placement.apply(&mut tab, c).unwrap();
        assert_eq!(transfer.pane, c);
        assert!(transfer.source.is_some());
        assert_eq!(tab.focused_pane, b);
        assert_eq!(tab.zoomed_pane, Some(b));
        assert_eq!(tab.recent_focus, before);
        assert_eq!(tab.layout.pane_ids(), [a, b]);
        assert_eq!(tab.floating[0].layout.pane_ids(), [c]);
    }

    #[test]
    fn a_split_from_a_minimized_layer_docks_without_restoring_it() {
        let [a, b, c] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = crate::model::TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        let bounds = Rect::new(0., 0., 1280., 800.);
        let placement = Placement {
            bounds,
            grid: pane_actions::Space::tiled(bounds, 8., 1., &FuguePreferences::default()),
        };
        placement.apply(&mut tab, b).unwrap();
        tab.toggle_minimize(false);
        let before = tab.floating.clone();
        tab.insert_split(b, Direction::Right, c, Uuid::new_v4());
        assert!(placement.apply(&mut tab, c).unwrap().source.is_none());
        assert_eq!(tab.floating, before);
        assert_eq!(tab.focused_pane, a);
        assert_eq!(tab.layout.pane_ids(), [a, c]);
        tab.toggle_minimize(false);
        assert_eq!(tab.focused_pane, b);
    }

    #[test]
    fn floating_caption_keeps_utf8_title_and_directory_in_one_line() {
        let (text, path) = capsule_label("开发 🧪".into(), "~/项目");
        assert_eq!(text, "开发 🧪 ~/项目");
        assert_eq!(&text[path], " ~/项目");
        let (text, path) = capsule_label("Agent".into(), "");
        assert_eq!(text, "Agent");
        assert!(path.is_empty());
    }

    #[test]
    fn caption_ellipsis_does_not_split_composed_characters() {
        let text = "A👩‍💻中e\u{301}b";
        assert_eq!(&text[..caption_cut(text, |i| i < "A👩‍💻".len())], "A");
        assert_eq!(&text[..caption_cut(text, |i| i <= "A👩‍💻中e".len())], "A👩‍💻中");
    }

    #[test]
    fn restore_identity_follows_the_layer_across_member_changes() {
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        let mut tab = crate::model::TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        assert!(tab.toggle_float(Rect::new(0., 0., 1264., 746.), 8., 12.));
        let group = &mut tab.floating[0];
        let key = restore_key(group).unwrap();
        assert_ne!(key, b);
        group.layout = crate::model::PaneLayout::Leaf(a);
        assert_eq!(restore_key(group), Some(key));
        group.id = Uuid::new_v4().to_string();
        assert_ne!(restore_key(group), Some(key));
        group.id = String::from("legacy");
        assert_eq!(restore_key(group), Some(a));
    }

    #[test]
    fn capsule_hover_reverses_without_a_jump_and_respects_disabled_motion() {
        let t = Instant::now();
        let mut c = Capsule::new(t, 0.);
        let at = |ms| t + Duration::from_millis(ms);
        assert_eq!(c.sample(t, true, false, Motion::Natural), (0., 0., true));
        assert_eq!(
            c.sample(at(610), true, true, Motion::Natural),
            (1., 0., true)
        );
        let midway = c.sample(at(670), true, false, Motion::Natural).1;
        assert!(midway > 0.5 && midway < 1.);
        assert_eq!(c.sample(at(670), true, false, Motion::Natural).1, midway);
        assert_eq!(
            c.sample(at(800), true, false, Motion::Natural),
            (1., 0., false)
        );
        assert_eq!(
            c.sample(at(810), false, false, Motion::Off),
            (0., 0., false)
        );
    }
    #[test]
    fn capsule_reflow_retargets_without_a_gap_or_jump() {
        let start = Instant::now();
        let mut c = Capsule::new(start, 368.);
        assert_eq!(c.position(start, Some(184.), Motion::Snappy), (368., true));
        let t = start + Duration::from_millis(50);
        let midway = c.position(t, Some(184.), Motion::Snappy).0;
        assert!((184. ..368.).contains(&midway));
        assert_eq!(c.position(t, Some(0.), Motion::Snappy), (midway, true));
        assert_eq!(c.position(t, None, Motion::Snappy), (midway, false));
        assert_eq!(c.position(t, Some(184.), Motion::Off), (184., false));
    }
    #[test]
    fn restore_hit_excludes_transparent_corners() {
        let b = gpui::Bounds::new(gpui::point(px(30.), px(50.)), gpui::size(px(176.), px(30.)));
        for x in [31., 205.] {
            for y in [51., 79.] {
                assert!(!capsule_contains(b, gpui::point(px(x), px(y))));
                assert!(capsule_contains(b, gpui::point(px(112.), px(y))));
            }
            assert!(capsule_contains(b, gpui::point(px(x), px(65.))));
        }
    }
    #[test]
    fn minimized_icon_order_does_not_steal_local_focus() {
        let [base, a, b] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = crate::model::TabModel::single(base);
        tab.split(base, SplitAxis::Columns, a);
        assert!(tab.toggle_float(Rect::new(0., 0., 1264., 746.), 8., 12.));
        tab.split(a, SplitAxis::Rows, b);
        for recent in [b, a, b] {
            tab.focus(recent);
            tab.toggle_minimize(false);
            assert_eq!(tab.focused_pane, base);
            assert_eq!(tab.layer_focus(&tab.floating[0]), Some(recent));
            let members = tab.floating[0].layout.pane_ids();
            assert_eq!(representative(&tab.icon_panes(5), &members), Some(recent));
            assert_eq!(representative(&[base, a, b], &members), Some(a));
            assert_eq!(representative(&[base], &members), members.first().copied());
            tab.restore_layer(0);
            assert_eq!(tab.focused_pane, recent);
            assert!(!tab.floating[0].minimized);
        }
    }
    #[test]
    fn all_eight_edges_keep_the_opposite_edge_fixed() {
        let canvas = Rect::new(4., 4., 1200., 790.);
        let r = Rect::new(100., 140., 520., 300.);
        for (x, y) in EDGES {
            let a = r.drag(canvas, (260., 79.), (x, y), 55., 39.);
            assert_eq!(a.x, r.x + if x < 0 { 55. } else { 0. });
            assert_eq!(a.y, r.y + if y < 0 { 39. } else { 0. });
            assert_eq!(a.w, r.w + x as f32 * 55.);
            assert_eq!(a.h, r.h + y as f32 * 39.);
            let b = r.drag(
                canvas,
                (260., 79.),
                (x, y),
                -900. * x as f32,
                -900. * y as f32,
            );
            assert_eq!(b.w, if x == 0 { 520. } else { 260. });
            assert_eq!(b.h, if y == 0 { 300. } else { 79. });
        }
    }
}
