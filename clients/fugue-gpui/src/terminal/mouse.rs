//! Button and motion reporting for programs using DEC mouse modes.
use super::*;
use gpui::Modifiers;
type Cell = (usize, usize);

// Ghostty resets motion deduplication when the mouse encoder's geometry
// changes. Compare physical sizes, independent of the pane's screen origin.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct MouseGeometry {
    size: (u32, u32),
    cell: (u32, u32),
    inset: (u32, u32),
    grid: (u32, u32),
}

impl MouseGeometry {
    pub(super) fn new(
        outer: Bounds<Pixels>,
        grid: Bounds<Pixels>,
        cell: (f32, f32),
        scale: f32,
    ) -> Self {
        let pixels = |v: f32| (v * scale).round() as u32;
        let size = |b: Bounds<Pixels>| (pixels(b.size.width.into()), pixels(b.size.height.into()));
        Self {
            size: size(outer),
            cell: (pixels(cell.0), pixels(cell.1)),
            inset: (
                pixels((grid.origin.x - outer.origin.x).into()),
                pixels((grid.origin.y - outer.origin.y).into()),
            ),
            grid: size(grid),
        }
    }
}

/// Retain the pointer position until the mouse event is encoded. Selection
/// and link hits still use the cells that were actually painted.
#[derive(Clone, Copy, Default)]
pub struct MouseLocation {
    metrics: TerminalCanvasMetrics,
    position: gpui::Point<Pixels>,
}

impl TerminalCanvasMetrics {
    pub fn mouse_at(&self, position: gpui::Point<Pixels>) -> MouseLocation {
        MouseLocation {
            metrics: *self,
            position,
        }
    }
}

impl TermInner {
    pub(super) fn mouse_cell(&self, at: MouseLocation) -> Cell {
        // A resize is in the same FIFO as mouse input. The server applies it
        // first even if its acknowledgement and the next paint are still due.
        let (cols, rows) = self.sizes.pending_size().unwrap_or((self.cols, self.rows));
        let mut m = at.metrics;
        m.cols = cols as usize;
        m.first_row = m.first_row.min((rows as usize).saturating_sub(m.rows));
        m.rows = (rows as usize).saturating_sub(m.first_row);
        let (col, row) = m.cell_at(at.position.x.into(), at.position.y.into());
        (col, row.min(rows.saturating_sub(1) as usize))
    }
}

fn report(
    mode: TermMode,
    base: u8,
    cell: Cell,
    modifiers: Modifiers,
    motion: bool,
    release: bool,
) -> Vec<u8> {
    if !mode.intersects(TermMode::MOUSE_MODE)
        || motion && !mode.intersects(TermMode::MOUSE_DRAG | TermMode::MOUSE_MOTION)
    {
        return vec![];
    }
    let button = base
        + u8::from(modifiers.shift) * 4
        + u8::from(modifiers.alt) * 8
        + u8::from(modifiers.control) * 16
        + u8::from(motion) * 32;
    history::mouse_bytes(mode, button, cell, release)
}

// Deduplicate the event accepted for PTY input. A painted cell
// can refer to a different row after another view claims the shared grid.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MouseHover {
    pub(crate) id: Uuid,
    screen: Uuid,
    target: MotionTarget,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct MotionTarget {
    geometry: MouseGeometry,
    encoding: TermMode,
    cell: Cell,
}

impl MotionTarget {
    fn new(inner: &TermInner, location: MouseLocation) -> Self {
        Self {
            geometry: location.metrics.mouse_geometry,
            encoding: *inner.term.mode() & (TermMode::SGR_MOUSE | TermMode::UTF8_MOUSE),
            cell: inner.mouse_cell(location),
        }
    }
}

// Bind the press to the original PTY even if focus changes during the drag.
pub struct MousePress {
    pane: std::sync::Weak<TerminalPane>,
    pub id: Uuid,
    button: u8,
    reported: bool,
    location: MouseLocation,
    target: MotionTarget,
    modifiers: Modifiers,
}

impl TerminalPane {
    fn mouse_target(&self, location: MouseLocation) -> (TermMode, MotionTarget) {
        let inner = self.inner.lock().unwrap();
        (*inner.term.mode(), MotionTarget::new(&inner, location))
    }
    pub(crate) fn report_hover(
        &self,
        location: MouseLocation,
        modifiers: Modifiers,
        previous: Option<MouseHover>,
    ) -> Option<MouseHover> {
        let (mode, next) = {
            let inner = self.inner.lock().unwrap();
            let mode = *inner.term.mode();
            if modifiers.shift || !mode.contains(TermMode::MOUSE_MOTION) {
                return None;
            }
            let next = MouseHover {
                id: self.id,
                screen: inner.screen_id,
                target: MotionTarget::new(&inner, location),
            };
            (mode, next)
        };
        if previous == Some(next) {
            return previous;
        }
        self.send_bytes(&report(mode, 3, next.target.cell, modifiers, true, false))
            .then_some(next)
    }
    pub fn report_button(
        self: &Arc<Self>,
        button: gpui::MouseButton,
        location: MouseLocation,
        modifiers: Modifiers,
    ) -> Option<MousePress> {
        let button = match button {
            gpui::MouseButton::Left => 0,
            gpui::MouseButton::Middle => 1,
            gpui::MouseButton::Right => 2,
            _ => return None,
        };
        let (mode, target) = self.mouse_target(location);
        if (modifiers.shift && button != 1) || !mode.intersects(TermMode::MOUSE_MODE) {
            return None;
        }
        if button == 0 {
            *self.selection.lock().unwrap() = None;
        }
        // Keep the gesture even when a legacy encoding cannot represent
        // the starting cell. It must not become a selection, paste, or
        // an orphaned drag/release if the pointer re-enters range.
        let reported = self.send_bytes(&report(mode, button, target.cell, modifiers, false, false));
        Some(MousePress {
            pane: Arc::downgrade(self),
            id: self.id,
            button,
            reported,
            location,
            target,
            modifiers,
        })
    }
}
impl MousePress {
    pub fn motion(&mut self, location: MouseLocation, modifiers: Modifiers) {
        self.location = location;
        self.modifiers = modifiers;
        self.send(true);
    }
    pub fn release(mut self, location: MouseLocation, modifiers: Modifiers) {
        self.location = location;
        self.modifiers = modifiers;
        // Drop also handles cancellation and window deactivation.
    }
    fn send(&mut self, motion: bool) {
        if !self.reported {
            return;
        }
        if let Some(pane) = self.pane.upgrade() {
            let (mode, target) = pane.mouse_target(self.location);
            if motion && target == self.target {
                return;
            }
            if pane.send_bytes(&report(
                mode,
                self.button,
                target.cell,
                self.modifiers,
                motion,
                !motion,
            )) {
                self.target = target;
            }
        }
    }
}
impl Drop for MousePress {
    fn drop(&mut self) {
        self.send(false);
    }
}

#[test]
fn normal_sgr_and_motion_follow_terminal_modes() {
    let click = TermMode::MOUSE_REPORT_CLICK;
    let sgr = click | TermMode::SGR_MOUSE;
    let drag = TermMode::MOUSE_DRAG | TermMode::SGR_MOUSE;
    let encode = |mode, motion, up| report(mode, 0, (1, 1), Modifiers::default(), motion, up);
    assert!(encode(TermMode::SGR_MOUSE, false, false).is_empty());
    assert!(encode(click, true, false).is_empty());
    assert_eq!(encode(click, false, false), [27, 91, 77, 32, 34, 34]);
    assert_eq!(encode(click, false, true), [27, 91, 77, 35, 34, 34]);
    assert_eq!(encode(sgr, false, false), b"\x1b[<0;2;2M");
    assert_eq!(encode(sgr, false, true), b"\x1b[<0;2;2m");
    assert_eq!(encode(drag, true, false), b"\x1b[<32;2;2M");
    let modifiers = Modifiers {
        alt: true,
        control: true,
        ..Default::default()
    };
    assert_eq!(
        report(drag, 0, (4, 2), modifiers, true, false),
        b"\x1b[<56;5;3M"
    );
}

#[test]
fn right_middle_and_unheld_motion_use_distinct_codes() {
    let mode = TermMode::MOUSE_MOTION | TermMode::SGR_MOUSE;
    let encode = |button, moving, up| report(mode, button, (1, 1), Default::default(), moving, up);
    assert_eq!(encode(1, false, false), b"\x1b[<1;2;2M");
    assert_eq!(encode(2, false, false), b"\x1b[<2;2;2M");
    assert_eq!(encode(2, true, false), b"\x1b[<34;2;2M");
    assert_eq!(encode(2, false, true), b"\x1b[<2;2;2m");
    assert_eq!(encode(3, true, false), b"\x1b[<35;2;2M");
}

#[cfg(test)]
fn shared_mouse() -> (
    Arc<TerminalPane>,
    tokio::io::DuplexStream,
    TerminalCanvasMetrics,
) {
    let (pane, wire) = TerminalPane::fixture_focus();
    pane.resize(120, 36);
    {
        let mut inner = pane.inner.lock().unwrap();
        inner.sizes.reported(test_grid(120, 36));
        inner.sizes.reported(test_grid(80, 48));
        inner.resize_grid(80, 48);
    }
    pane.fixture_output(b"\x1b[?1003h\x1b[?1006h");
    let metrics = TerminalCanvasMetrics {
        cell_w: 8.,
        line_h: 14.,
        rows: 36,
        cols: 80,
        first_row: 12,
        ..Default::default()
    };
    (pane, wire, metrics)
}

#[test]
fn hover_tracks_the_encoded_row_screen_and_mouse_protocol() {
    let (pane, mut wire, m) = shared_mouse();
    let pos = m.mouse_at(point(px(12.), px(7.)));
    let hover = |previous| pane.report_hover(pos, Default::default(), previous);
    let last = hover(None);
    assert!(last.is_some());
    assert_eq!(hover(last), last);
    pane.expect_input(&mut wire, &[b"\x1b[<35;2;13M"]);

    pane.claim_server_grid();
    let last = hover(last);
    assert_eq!(hover(last), last);
    pane.expect_input(&mut wire, &[b"\x1b[<35;2;1M"]);

    pane.fixture_output(b"\x1b[?1003l");
    let last = hover(last);
    assert!(last.is_none());
    pane.fixture_output(b"\x1b[?1003h");
    let last = hover(last);
    pane.fixture_output(b"\x1b[?1006l");
    let last = hover(last);
    pane.fixture_output(b"\x1b[?1006h");
    let last = hover(last);
    pane.fixture_output(b"\x1b[?1049h\x1b[?1003h\x1b[?1006h");
    let last = hover(last);
    assert_eq!(hover(last), last);
    pane.expect_input(
        &mut wire,
        &[b"\x1b[<35;2;1M", b"\x1b[MC\"!", b"\x1b[<35;2;1M", b"\x1b[<35;2;1M"],
    );
}

#[test]
fn translating_the_pane_preserves_motion_but_dpi_and_padding_changes_reset_it() {
    let (pane, mut wire, m) = shared_mouse();
    let at = |x: f32, scale, inset: f32| {
        let outer = Bounds::new(point(px(x), px(0.)), size(px(660.), px(520.)));
        let grid = Bounds::new(point(px(x + inset), px(8.)), size(px(640.), px(504.)));
        let metrics = TerminalCanvasMetrics {
            origin_x: x + inset,
            origin_y: 8.,
            mouse_geometry: MouseGeometry::new(outer, grid, (m.cell_w, m.line_h), scale),
            ..m
        };
        metrics.mouse_at(point(px(x + inset + 12.), px(15.)))
    };
    let initial = at(0., 1., 10.);
    let moved = at(180., 1., 10.);
    let scaled = at(180., 1.5, 10.);
    let padded = at(180., 1.5, 11.);
    let mut last = None;
    for pos in [initial, moved, scaled, scaled, padded, padded] {
        last = pane.report_hover(pos, Default::default(), last);
    }
    pane.expect_input(
        &mut wire,
        &[b"\x1b[<35;2;13M", b"\x1b[<35;2;13M", b"\x1b[<35;2;13M"],
    );
    let mut press = pane
        .report_button(gpui::MouseButton::Left, initial, Default::default())
        .unwrap();
    for pos in [moved, scaled, scaled, padded, padded] {
        press.motion(pos, Default::default());
    }
    press.release(padded, Default::default());
    pane.expect_input(
        &mut wire,
        &[b"\x1b[<0;2;13M", b"\x1b[<32;2;13M", b"\x1b[<32;2;13M", b"\x1b[<0;2;13m"],
    );
}

#[test]
fn rejected_hover_and_drag_can_retry_in_the_same_cell() {
    let (pane, mut wire, m) = shared_mouse();
    let start = m.mouse_at(point(px(12.), px(7.)));
    let end = m.mouse_at(point(px(28.), px(7.)));
    let backend = pane.backend.lock().unwrap().take();
    let rejected = pane.report_hover(start, Default::default(), None);
    assert!(rejected.is_none());
    *pane.backend.lock().unwrap() = backend;
    assert!(pane.report_hover(start, Default::default(), rejected).is_some());

    let mut press = pane
        .report_button(gpui::MouseButton::Left, start, Default::default())
        .unwrap();
    let backend = pane.backend.lock().unwrap().take();
    press.motion(end, Default::default());
    *pane.backend.lock().unwrap() = backend;
    press.motion(end, Default::default());
    press.motion(end, Default::default());
    press.release(end, Default::default());
    pane.expect_input(
        &mut wire,
        &[b"\x1b[<35;2;13M", b"\x1b[<0;2;13M", b"\x1b[<32;4;13M", b"\x1b[<0;4;13m"],
    );
}

#[test]
fn wheel_uses_the_grid_ahead_of_it_in_the_stream_while_hover_keeps_the_peer_offset() {
    let (pane, mut wire, m) = shared_mouse();
    let pos = point(px(12.), px(497.));
    assert_eq!(m.hit(pos.x.into(), pos.y.into()), Some((1, 47)));
    assert!(pane.report_hover(m.mouse_at(pos), Default::default(), None).is_some());
    pane.wheel(1., false, m.mouse_at(pos), Default::default());
    pane.wheel(
        -1.,
        false,
        m.mouse_at(point(px(812.), px(7.))),
        Default::default(),
    );
    pane.expect_input(
        &mut wire,
        &[b"\x1b[<35;2;48M", b"\x1b[<64;2;36M", b"\x1b[<65;102;1M"],
    );
    assert_eq!(m.cell_at(12., 497.), (1, 47));
}

#[test]
fn drag_survives_the_resize_ack_and_repaint_without_duplicate_motion() {
    let (pane, mut wire, m) = shared_mouse();
    let position = point(px(12.), px(7.));
    let at = m.mouse_at(position);
    pane.claim_server_grid();
    let mut press = pane
        .report_button(gpui::MouseButton::Left, at, Default::default())
        .unwrap();
    let dragged = point(px(28.), px(497.));
    press.motion(m.mouse_at(dragged), Default::default());
    {
        let mut inner = pane.inner.lock().unwrap();
        inner.sizes.reported(test_grid(120, 36));
        inner.resize_grid(120, 36);
    }
    press.motion(m.mouse_at(dragged), Default::default());
    let current = TerminalCanvasMetrics {
        first_row: 0,
        cols: 120,
        ..m
    };
    press.motion(current.mouse_at(dragged), Default::default());
    press.release(current.mouse_at(dragged), Default::default());
    pane.expect_input(
        &mut wire,
        &[b"\x1b[<0;2;1M", b"\x1b[<32;4;36M", b"\x1b[<0;4;36m"],
    );
}

#[test]
fn peer_right_click_and_cancellation_keep_physical_cell_until_desktop_claims_grid() {
    let (pane, mut wire, m) = shared_mouse();
    let at = m.mouse_at(point(px(12.), px(7.)));
    let press = pane
        .report_button(gpui::MouseButton::Right, at, Default::default())
        .unwrap();
    drop(press);
    let middle = pane
        .report_button(gpui::MouseButton::Middle, at, Default::default())
        .unwrap();
    pane.claim_server_grid();
    drop(middle);
    pane.expect_input(
        &mut wire,
        &[
            b"\x1b[<2;2;13M",
            b"\x1b[<2;2;13m",
            b"\x1b[<1;2;13M",
            b"\x1b[<1;2;1m",
        ],
    );
}

#[test]
fn shift_suppresses_hover_and_an_unencoded_press_cannot_leave_a_stray_release() {
    let (pane, mut wire, m) = shared_mouse();
    let inside = m.mouse_at(point(px(4.), px(7.)));
    assert!(pane.report_hover(
        inside,
        Modifiers {
            shift: true,
            ..Default::default()
        },
        None,
    ).is_none());
    pane.fixture_output(b"\x1b[?1006l");
    pane.resize(300, 36);
    let outside = m.mouse_at(point(px(2000.), px(7.)));
    let mut press = pane
        .report_button(gpui::MouseButton::Left, outside, Default::default())
        .unwrap();
    press.motion(inside, Default::default());
    press.release(inside, Default::default());
    pane.expect_input(&mut wire, &[]);
    let valid = pane
        .report_button(gpui::MouseButton::Left, inside, Default::default())
        .unwrap();
    drop(valid);
    pane.expect_input(&mut wire, &[b"\x1b[M !!", b"\x1b[M#!!"]);
}
