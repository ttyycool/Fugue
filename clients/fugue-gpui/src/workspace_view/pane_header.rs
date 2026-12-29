//! Header actions can be revealed on a background pane without selecting it.
use super::*;
use crate::theme::ThemeColors;

fn hover<T: Eq + Copy>(slot: &mut Option<T>, value: T, inside: bool) {
    if inside {
        *slot = Some(value)
    } else if *slot == Some(value) {
        *slot = None
    }
}

// Header controls can move under a stationary pointer, and Windows can
// deliver WM_MOUSELEAVE without another mouse move inside the window.
// Resolve the current hit after layout, including any occluding popover.
pub(super) fn hover_region(
    current: bool,
    changed: impl Fn(&bool, &mut Window, &mut gpui::App) + 'static,
) -> gpui::AnyElement {
    gpui::canvas(
        |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
        move |_, hit, w, cx| {
            let over = (!cfg!(windows) || w.is_window_hovered())
                && hit.is_hovered(w)
                && !cx.has_active_drag();
            if current != over {
                w.defer(cx, move |w, cx| changed(&over, w, cx));
            }
            w.on_mouse_event(move |_: &MouseMoveEvent, phase, w, _| {
                if phase.capture() && hit.is_hovered(w) != over {
                    w.refresh();
                }
            });
        },
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

// An open menu or confirmation can outlive a tab change, a server layout
// update or the replacement of a PTY with the same block ID.
#[derive(Clone, Default)]
pub(super) struct Target {
    session: Uuid,
    tab: Uuid,
    pub(super) pane: Uuid,
    instance: std::sync::Weak<TerminalPane>,
    floating: bool,
    zoomed: bool,
}

impl Target {
    pub(super) fn capture(view: &FugueWorkspace, pane: Uuid) -> Option<Self> {
        let session = view.active_session()?;
        let tab = session.active_tab().filter(|tab| tab.presents_pane(pane))?;
        Some(Self {
            session: session.id,
            tab: tab.id,
            pane,
            instance: Arc::downgrade(session.panes.get(&pane)?),
            floating: tab.layer_index(pane).is_some(),
            zoomed: tab.zoomed_pane == Some(pane),
        })
    }

    pub(super) fn current(&self, view: &FugueWorkspace) -> bool {
        Self::capture(view, self.pane).is_some_and(|now| {
            self.session == now.session && self.tab == now.tab
                && self.instance.ptr_eq(&now.instance)
                && self.floating == now.floating && self.zoomed == now.zoomed
        })
    }

    pub(super) fn can_close(&self, view: &FugueWorkspace) -> bool {
        self.current(view) && view.active_session().and_then(|s| s.active_tab())
            .is_some_and(|tab| tab.pane_ids().len() > 1)
    }
}

// GPUI's generic click can finish a pending primary press when another
// mouse button goes up. Bind both ends to one action in one pane.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Action {
    pane: Uuid,
    command: AppCommand,
    floating: bool,
    zoomed: bool,
}

impl Action {
    fn release(self, held: &mut Option<(Self, Target)>) -> Option<Target> {
        let (pressed, target) = held.take()?;
        (pressed == self).then_some(target)
    }
}

#[test]
fn only_the_original_pane_button_can_finish_a_press() {
    let start = Action {
        pane: Uuid::from_u128(1),
        command: AppCommand::ZoomPane,
        floating: false,
        zoomed: false,
    };
    for other in [
        Action {
            pane: Uuid::from_u128(2),
            ..start
        },
        Action {
            command: AppCommand::ClosePane,
            ..start
        },
        Action {
            floating: true,
            ..start
        },
        Action {
            zoomed: true,
            ..start
        },
    ] {
        let mut held = Some((start, Target::default()));
        assert!(other.release(&mut held).is_none());
        assert!(start.release(&mut held).is_none());
    }
    let mut held = Some((start, Target::default()));
    assert!(start.release(&mut held).is_some());
    assert!(start.release(&mut held).is_none());
}

// Coordinates here include the floating group's origin, but exclude the
// sidebar and outer canvas padding. Match WorkspaceModel.headerChromeInsets.
#[derive(Clone, Copy)]
pub(super) struct Geometry {
    pub frame: Rect,
    pub width: f32,
    pub side: TabStyle,
    pub compact: bool,
    pub floating: bool,
}

impl Geometry {
    fn insets(&self, sidebar: f32) -> (f32, f32) {
        let f = self.frame;
        let gap = self.width - f.x - f.w;
        if !self.floating {
            let left = crate::chrome::header_leading(f.y, f.x, self.side, self.compact, sidebar);
            let right = if self.side == TabStyle::Right {
                crate::chrome::right_toggle_clearance(f.y, gap, sidebar)
            } else {
                0.
            };
            return (left, right);
        }
        let left_side = self.side == TabStyle::Left;
        let visible = sidebar > 0.5;
        let padding = if self.compact { 0. } else { 8. };
        let center = if self.compact { 19. } else { 25. };
        if !self.side.is_sidebar() || (f.y + padding + 18. - center).abs() >= 16. {
            return (8., 0.);
        }
        let overhang = if visible && self.compact { 1. } else { 0. };
        let x = f.x + (if visible && left_side { sidebar } else { padding }) - overhang;
        let controls = if self.compact { 83. } else { 90. };
        let toggle = if left_side && !visible { 40. } else { 0. };
        // A floating pane keeps its regular 10pt icon and 6pt drag insets
        // in compact mode. The card and icon slot supply the other 2pt.
        let leading = 8. + (controls + toggle - x - 6.).max(0.);
        let trailing = if self.side == TabStyle::Right && !visible && gap + padding < 40. {
            34.
        } else {
            0.
        };
        (leading, trailing)
    }

    pub(super) fn presented(&self, width: f32, fraction: f32, moving: bool) -> (f32, f32) {
        let live = self.insets(width * fraction.max(0.));
        if !moving || !self.side.is_sidebar() {
            return live;
        }
        // The sidebar already samples the chrome spring, including reversals.
        // Interpolate the two endpoints and keep at least the live clearance
        // so a moving button can never cover the title or pane actions.
        let closed = self.insets(0.);
        let open = self.insets(width);
        let at = |a: f32, b: f32, min: f32| (a + (b - a) * fraction).max(min);
        (at(closed.0, open.0, live.0), at(closed.1, open.1, live.1))
    }
}

#[test]
fn floating_headers_clear_only_the_controls_they_cross() {
    let pane = Geometry {
        frame: Rect::new(0., 0., 1264., 784.),
        width: 1264.,
        side: TabStyle::Left,
        compact: false,
        floating: true,
    };
    assert_eq!(pane.insets(0.), (124., 0.));
    assert_eq!(pane.insets(240.), (8., 0.));
    let right = Geometry { side: TabStyle::Right, ..pane };
    assert_eq!(right.insets(0.), (84., 34.));
    assert_eq!(right.insets(240.), (84., 0.));
    assert_eq!(Geometry { compact: true, ..right }.insets(0.), (85., 34.));
    assert_eq!(Geometry { side: TabStyle::Above, ..pane }.insets(0.), (8., 0.));
    assert_eq!(Geometry { frame: Rect::new(48., 0., 500., 300.), ..pane }.insets(0.), (76., 0.));
    assert_eq!(Geometry { frame: Rect::new(0., 15., 500., 300.), ..pane }.insets(0.), (8., 0.));
}

#[test]
fn sidebar_spring_moves_the_title_and_actions_before_the_edge_reaches_them() {
    for floating in [false, true] {
        let pane = Geometry {
            frame: Rect::new(0., 0., 980., 700.),
            width: 980.,
            side: TabStyle::Left,
            compact: false,
            floating,
        };
        let right = Geometry { side: TabStyle::Right, ..pane };
        assert_eq!(pane.presented(240., 0.5, true).0, 66.);
        assert_eq!(right.presented(240., 0.5, true).1, 17.);
        for f in [-0.01, 0., 0.1, 0.5, 0.9, 1., 1.01] {
            assert!(pane.presented(240., f, true).0 >= pane.presented(240., f, false).0);
            assert!(right.presented(240., f, true).1 >= right.presented(240., f, false).1);
        }
    }
}

// AppKit applies a one-point content offset, plus a negative top inset
// at the top of a compact workspace. Keep the whole header hit area and
// terminal grid in place while centering its controls at the same height.
pub(super) fn content_offset(floating: bool, compact: bool, sidebar: bool, top: bool) -> f32 {
    if floating {
        return 0.;
    }
    let center = match (compact, sidebar) {
        (false, false) => 0.,
        (false, true) | (true, false) => -1.,
        (true, true) => 1.,
    };
    center - if compact && top { 1. } else { 0. }
}

#[test]
fn header_centers_follow_pane_geometry() {
    assert_eq!(content_offset(false, false, false, true), 0.);
    assert_eq!(content_offset(false, false, true, true), -1.);
    assert_eq!(content_offset(false, true, false, true), -2.);
    assert_eq!(content_offset(false, true, false, false), -1.);
    assert_eq!(content_offset(false, true, true, true), 0.);
    assert_eq!(content_offset(false, true, true, false), 1.);
    assert_eq!(content_offset(true, true, false, true), 0.);
    assert_eq!(content_offset(true, false, true, true), 0.);
}

pub(super) fn exit_label(code: Option<i32>, unknown: &str) -> Option<String> {
    code.map(|code| match code {
        -1 => unknown.to_owned(),
        _ => format!("Exited {code}"),
    })
}

const HANDLE_HEIGHT: f32 = 22.;
// The icon's slot is one point inside the nominal leading inset. AppKit
// starts the move capsule six points before the slot.
const HANDLE_OVERHANG: f32 = 5.;

// The card keeps a one-point native border. Everything inside it, including
// the 15 pt icon slot and the two gaps around the caption, scales together.
pub(super) fn text_space(
    width: f32, leading: f32, trailing: f32, controls: f32, right: f32, scale: f32,
) -> f32 {
    (width - 2. - leading - trailing - controls - right - (15. + 7. + 6.) * scale).max(0.)
}

fn margins(scale: f32, offset: f32) -> (f32, f32) {
    let slack = (35. - HANDLE_HEIGHT) * scale;
    let top = (slack * 0.5 + offset * scale).clamp(0., slack);
    (top, slack - top)
}

fn caption_space(moves_float: bool) -> gpui::Div {
    div()
        .flex_shrink_0()
        .when(!moves_float, crate::chrome::draggable)
}

// Keep the native caption hitboxes disjoint from the pane handle, controls
// and sidebar toggle. A full-width caption behind them takes precedence in
// WM_NCHITTEST, even if a child handles mouse-down in GPUI.
pub(super) fn header_row(
    floating: bool,
    moves_float: bool,
    scale: f32,
    offset: f32,
    leading: f32,
    right: f32,
    trailing: f32,
    caption: impl IntoElement,
    buttons: gpui::Div,
) -> gpui::Div {
    let (top, bottom) = margins(scale, offset);
    div()
        .size_full()
        .pr(px(trailing))
        .flex()
        .flex_col()
        .child(caption_space(moves_float).w_full().h(px(top)))
        .child(
            div()
                .flex()
                .items_center()
                .w_full()
                .h(px(HANDLE_HEIGHT * scale))
                .flex_shrink_0()
                .child(
                    // On a narrow floating pane, the action group stays pinned
                    // to the right even when no space remains for the caption.
                    caption_space(moves_float)
                        .h_full()
                        .when(floating, |d| d.flex_shrink())
                        .w(px((leading - HANDLE_OVERHANG * scale).max(0.))),
                )
                .child(caption)
                .child(caption_space(moves_float).h_full().w(px(6. * scale)))
                .child(buttons)
                .child(caption_space(moves_float).h_full().w(px(right))),
        )
        .child(caption_space(moves_float).w_full().h(px(bottom)))
}

#[test]
fn header_text_and_button_slots_scale_inside_the_native_border() {
    let unscaled = text_space(628., 8., 0., 142., 6., 1.);
    assert_eq!(unscaled, 442.);
    for scale in [0.9, 0.943, 1., 1.002] {
        let slots = (6. * HANDLE_HEIGHT + 5. * 2.) * scale;
        let width = text_space(628. * scale, 8. * scale, 0., slots, 6. * scale, scale);
        assert!((width + 2. - (unscaled + 2.) * scale).abs() < 0.001);
        assert_eq!(text_space(90., 8., 34., slots, 6., scale), 0.);
    }
}

#[test]
fn drag_bands_follow_the_header_center() {
    for scale in [0.9, 1., 1.1] {
        for offset in [-2., -1., 0., 1.] {
            let (top, bottom) = margins(scale, offset);
            assert!((top + bottom + HANDLE_HEIGHT * scale - 35. * scale).abs() < 0.001);
            assert!((top + HANDLE_HEIGHT * scale / 2. - (17.5 + offset) * scale).abs() < 0.001);
        }
    }
    assert_eq!(margins(0.5, 0.), (3.25, 3.25));
}
pub(super) fn exit_field(label: String, theme: ThemeColors, scale: f32) -> impl IntoElement {
    div()
        .relative()
        .top(px(-scale))
        .flex_shrink_0()
        .text_size(px(10. * scale))
        .text_color(theme.secondary)
        .whitespace_nowrap()
        .child(label)
}

#[test]
fn exit_label_matches_pane_header_for_live_unknown_and_numeric_codes() {
    assert_eq!(exit_label(None, "已退出"), None);
    assert_eq!(exit_label(Some(-1), "已退出").as_deref(), Some("已退出"));
    assert_eq!(exit_label(Some(0), "已退出").as_deref(), Some("Exited 0"));
    assert_eq!(exit_label(Some(37), "Exited").as_deref(), Some("Exited 37"));
}

#[derive(Clone)]
struct ButtonArt {
    glyph: &'static str,
    color: Hsla,
    fill: Option<Hsla>,
}

// Closing a local PTY updates its exit code and process name immediately.
// Never let that last notification displace the fading title or directory.
#[derive(Clone, Default)]
pub(super) struct Label {
    pub(super) program: usize,
    pub(super) title: String,
    pub(super) cwd: String,
    pub(super) exit_label: Option<String>,
    pub(super) remote: Option<String>,
}

// Keep the real button slots even on an inactive, unhovered sibling.
// The fading copy paints only artwork, with no tips or caption hit tests.
#[derive(Clone, Default)]
pub(super) struct Snapshot {
    pub(super) label: Label,
    pub(super) focused: bool,
    pub(super) leading: f32,
    pub(super) trailing: f32,
    pub(super) right: f32,
    pub(super) offset: f32,
    pub(super) background: Option<Hsla>,
    width: f32,
    opacity: f32,
    buttons: Vec<ButtonArt>,
}

impl Snapshot {
    pub(super) fn controls(&self, scale: f32) -> (f32, gpui::Div) {
        let width = self.width * scale;
        let buttons = div()
            .w(px(width))
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(2. * scale))
            .opacity(self.opacity)
            .children(self.buttons.iter().map(|art| {
                div()
                    .size(px(HANDLE_HEIGHT * scale))
                    .flex_shrink_0()
                    .rounded_full()
                    .flex()
                    .items_center()
                    .justify_center()
                    .when_some(art.fill, |d, fill| d.bg(fill))
                    .child(crate::chrome::toolbar::sized_glyph(art.glyph, art.color, true, 18. * scale))
            }));
        (width, buttons)
    }
}

impl FugueWorkspace {
    pub(super) fn header_caption(
        &self,
        pane: Uuid,
        live: bool,
        theme: ThemeColors,
        label: Label,
        floating: bool,
        moves_float: bool,
        can_drag_pane: bool,
        scale: f32,
        available: f32,
        opacity: f32,
        window: &Window,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        // The source keeps its move glyph after lift. Only the hover
        // capsule disappears when the drag preview takes over.
        let Label { title, cwd, exit_label, remote, program } = label;
        let moves_float = moves_float || !live;
        let over = live && self.pane_drag.handle == Some(pane) && !self.pane_drag.pressed();
        let moving = over || (live && self.pane_drag.dragging() == Some(pane));
        let glyph = if moving {
            crate::chrome::header_symbol("move-pane", theme.secondary, scale).into_any_element()
        } else if !crate::program::shell(program) {
            crate::program::header(program, theme.secondary)
                .size(px(14. * scale))
                .flex_shrink_0()
                .into_any_element()
        } else {
            crate::chrome::header_symbol(">_", theme.foreground, scale).into_any_element()
        };
        // PaneHeaderView reserves the measured exit field before applying
        // the 60% title limit. The path yields first in a narrow split.
        let exit_width = exit_label.as_ref().map_or(0., |label| {
            let run = gpui::TextRun {
                len: label.len(),
                font: window.text_style().font(),
                color: theme.secondary,
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            let line = window.text_system().shape_line(
                label.clone().into(),
                px(10. * scale),
                &[run],
                None,
            );
            f32::from(line.width).ceil() + 7. * scale
        });
        // PaneHeaderView reserves the icon, title and path even when a
        // single or zoomed pane cannot move. Only the surrounding blank
        // header is a window caption. Floating headers handle their own drag.
        let limit = title_limit(available - exit_width);
        let size = caption::label_size(&title, 12.) * scale;
        let latin = caption::latin(&title);
        let title = caption::pane_title(window, title, size, limit);
        let handle = div()
            .id(SharedString::from(format!("pane-handle-{pane}")))
            .min_w_0()
            .flex()
            .items_center()
            .h(px(HANDLE_HEIGHT * scale))
            .pl(px((1. + HANDLE_OVERHANG) * scale))
            .pr(px(7. * scale))
            .gap(px(7. * scale))
            .rounded_full()
            .when(over, |d| d.bg(theme.fg_alpha(0.04)))
            .when(live && !self.pane_drag.pressed() && self.accepts_pane_header() && !self.tips.button_held(), |d| {
                d.child(hover_region(
                    over,
                    cx.listener(move |v, over: &bool, _, cx| {
                        hover(&mut v.pane_drag.handle, pane, *over);
                        cx.notify();
                    }),
                ))
            })
            .when(live && can_drag_pane, |d| {
                d.on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                        v.press_handle(pane, (theme.foreground, theme.secondary), e, w, cx)
                    }),
                )
            })
            // Keep one slot for the resting icon and its drag affordance.
            .child(
                div()
                    .relative()
                    .top(px(-scale))
                    .w(px(15. * scale))
                    .h_full()
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(glyph),
            )
            .child(
                div()
                    .relative()
                    .top(px(-scale))
                    .max_w(px(limit))
                    .flex_shrink_0()
                    .when(latin, |d| d.font_family(caption::LATIN_FACE))
                    .text_size(px(size))
                    .text_color(theme.foreground)
                    .whitespace_nowrap()
                    .overflow_hidden()
                    .child(title),
            )
            .when(!cwd.is_empty(), |d| {
                d.child(caption::path(cwd, pane, theme, scale, live))
            });
        div()
            .flex_1()
            .min_w_0()
            .h_full()
            .flex()
            .items_center()
            .opacity(opacity)
            .when(floating, |d| d.overflow_hidden())
            .child(handle)
            // The exit label stays outside the title capsule, so a drag over
            // it belongs to the window even when the directory is truncated.
            .when_some(exit_label, |d, label| {
                d.child(
                    caption_space(moves_float)
                        .h_full()
                        .flex()
                        .items_center()
                        .child(exit_field(label, theme, scale)),
                )
            })
            .when_some(remote, |d, host| {
                d.child(
                    div()
                        .when(!moves_float, crate::chrome::draggable)
                        .px(px(6. * scale))
                        .py(px(1. * scale))
                        .rounded_full()
                        .bg(theme.accent_alpha(0.16))
                        .text_size(px(9.5 * scale))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(theme.accent_solid)
                        .child(host),
                )
            })
            .child(
                div()
                    .flex_1()
                    .h_full()
                    .when(!moves_float, crate::chrome::draggable),
            )
    }

    pub(super) fn header_controls(
        &self,
        pane: Uuid,
        theme: ThemeColors,
        focused: bool,
        floating: bool,
        zoomed: bool,
        can_close: bool,
        can_zoom: bool,
        can_float: bool,
        opacity: f32,
        scale: f32,
        cx: &Context<Self>,
    ) -> (f32, gpui::Div, Snapshot) {
        use AppCommand::*;
        let over = self.pane_drag.header == Some(pane) && !self.pane_drag.pressed();
        let show = focused || over;
        let mut controls = Vec::new();
        if !zoomed {
            let fits = |axis| {
                let Some(t) = self.active_session().and_then(|s| s.active_tab()) else {
                    return false;
                };
                if let Some(i) = t.layer_index(pane) {
                    let Some(space) = self.pane_drag.space else {
                        return false;
                    };
                    let (w, h) = t.floating[i]
                        .layout
                        .split_leaf(pane, axis, Uuid::nil())
                        .minimum(space.floating_leaf);
                    return self.pane_drag.canvas.is_some_and(|c| w <= c.w && h <= c.h);
                }
                self.pane_drag
                    .space
                    .is_some_and(|space| space.fits(&t.layout.split_leaf(pane, axis, Uuid::nil())))
            };
            let right = fits(SplitAxis::Columns);
            let down = fits(SplitAxis::Rows);
            controls.extend([
                (
                    "split-columns",
                    SplitColumns,
                    right,
                    if right {
                        "Split Right"
                    } else {
                        "Widen window to split right"
                    },
                ),
                (
                    "split-rows",
                    SplitRows,
                    down,
                    if down {
                        "Split Down"
                    } else {
                        "Enlarge window to split down"
                    },
                ),
                (
                    "float-pane",
                    ToggleFloating,
                    can_float,
                    if floating { "Dock Pane" } else { "Float Pane" },
                ),
            ]);
        }
        controls.push((
            if zoomed { "restore-pane" } else { "zoom-pane" },
            ZoomPane,
            can_zoom,
            if zoomed { "Restore Pane" } else { "Zoom Pane" },
        ));
        if floating && !zoomed {
            controls.push((
                "minimize-pane",
                MinimizeFloating,
                true,
                "Minimize Floating Window",
            ));
        }
        controls.push(("close-pane", ClosePane, can_close, "Close Pane"));
        controls
            .retain(|(_, cmd, _, _)| !self.prefs.hidden_pane_buttons.iter().any(|b| b.hides(*cmd)));
        let blocked = !self.accepts_pane_header();
        let width = (controls.len() as f32 * 24. - 2.).max(0.);
        let mut snapshot = Snapshot {
            focused,
            width,
            opacity: if over { 1. } else { opacity },
            ..Default::default()
        };
        let buttons = div()
            .flex()
            .flex_shrink_0()
            .when(!show, |d| d.invisible())
            .when(!over, |d| d.opacity(opacity))
            .children(controls.into_iter().enumerate().flat_map(
                |(index, (glyph, cmd, enabled, label))| {
                    let action = Action {
                        pane,
                        command: cmd,
                        floating,
                        zoomed,
                    };
                    let selected = cmd == ToggleFloating && floating;
                    let hovered = !blocked && over && self.pane_drag.button == Some((pane, cmd));
                    let strength = if !enabled {
                        0.2
                    } else if hovered && self.pane_drag.action.as_ref().is_some_and(|(a, _)| *a == action) {
                        0.5
                    } else {
                        1.
                    };
                    let color = if selected {
                        theme.accent_alpha(0.77 * strength)
                    } else {
                        theme.fg_alpha((if hovered { 0.5 } else { 0.35 }) * strength)
                    };
                    let fill = if selected {
                        Some(theme.accent_alpha(0.06))
                    } else if hovered {
                        Some(theme.fg_alpha(0.04))
                    } else {
                        None
                    };
                    if show {
                        snapshot.buttons.push(ButtonArt { glyph, color, fill });
                    }
                    let button = div()
                        .id(SharedString::from(format!("pane-action-{pane}-{cmd:?}")))
                        .size(px(HANDLE_HEIGHT * scale))
                        .rounded_full()
                        .flex()
                        .items_center()
                        .justify_center()
                        .text_size(px(14.))
                        .text_color(color)
                        .when_some(fill, |d, fill| d.bg(fill))
                        .when(show && !blocked && self.window_active, |d| {
                            let shortcut = if !enabled && matches!(cmd, SplitColumns | SplitRows) {
                                String::new()
                            } else {
                                self.prefs.shortcuts.display(cmd, "")
                            };
                            d.child(self.tips.anchor((pane, cmd), self.tr(label), shortcut))
                        })
                        // Disabled actions still reserve the title bar and show their
                        // hover wash and shortcut tip. Only activation is disabled.
                        .when(show && !blocked, |d| {
                            d.child(hover_region(
                                self.pane_drag.button == Some((pane, cmd)),
                                cx.listener(move |v, over: &bool, _, cx| {
                                    hover(&mut v.pane_drag.button, (pane, cmd), *over);
                                    cx.notify();
                                }),
                            ))
                            .on_mouse_down(
                                MouseButton::Left,
                                cx.listener(move |v, _, _w, cx| {
                                    v.pane_drag.action = Target::capture(v, pane)
                                        .filter(|t| enabled && v.accepts_pane_header() && v.header_layout_current()
                                            && t.floating == floating && t.zoomed == zoomed)
                                        .map(|target| (action, target));
                                    if v.pane_drag.action.is_some() {
                                        #[cfg(windows)]
                                        v.watch_control_press(_w, cx);
                                        cx.notify();
                                    }
                                    cx.stop_propagation();
                                }),
                            )
                            .on_mouse_up(
                                MouseButton::Left,
                                cx.listener(move |v, _, w, cx| {
                                    #[cfg(windows)]
                                    v.finish_control_capture(cx);
                                    if v.pane_drag.action.is_some() {
                                        cx.notify();
                                    }
                                    let Some(target) = action.release(&mut v.pane_drag.action) else { return };
                                    cx.stop_propagation();
                                    if !enabled || !v.header_layout_current() || !target.current(v)
                                        || (!floating && !v.prefs.show_pane_headers)
                                        || v.prefs.hidden_pane_buttons.iter().any(|b| b.hides(cmd))
                                        || !v.accepts_pane_header()
                                        || v.pane_drag.pressed()
                                    {
                                        return;
                                    }
                                    if cmd == ClosePane {
                                        v.request_header_close(target, w, cx);
                                        return;
                                    }
                                    if !v.header_action_allowed(pane, cmd, w) {
                                        return;
                                    }
                                    v.filter_focused = false;
                                    v.focus_handle.focus(w);
                                    if let Some(tab) = v.active_session_mut().and_then(|s| s.active_tab_mut()) {
                                        tab.focus(pane);
                                    }
                                    v.execute_command(cmd, w, cx);
                                    cx.notify();
                                }),
                            )
                        })
                        .child(crate::chrome::toolbar::sized_glyph(glyph, color, true, 18. * scale));
                    (index > 0)
                        .then(|| {
                            caption_space(floating && !zoomed)
                                .w(px(2. * scale))
                                .h(px(HANDLE_HEIGHT * scale))
                                .into_any_element()
                        })
                        .into_iter()
                        .chain(std::iter::once(button.into_any_element()))
                },
            ));
        (width * scale, buttons, snapshot)
    }
}

// PaneHeaderView limits the title against the available header strip.
// Basing the percentage on the handle's intrinsic size clips short names.
fn title_limit(available: f32) -> f32 {
    (available.max(0.) * 0.6).floor()
}

#[test]
fn header_title_limit_tracks_available_space() {
    assert_eq!(title_limit(100.), 60.);
    assert_eq!(title_limit(-20.), 0.);
    assert_eq!(title_limit(955.), 573.);
}
