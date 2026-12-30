//! TabHoverCard.swift. The pointer can cross the gap to a card without
//! activating the tab, including rows owned by a different session.
use super::*;
use crate::theme::ThemeColors;
use fugue_protocol::{TodoList, TodoStatus};
use std::time::Instant;
#[cfg(windows)]
use super::shortcut_tip::popup;
#[cfg(windows)]
pub(super) const SHADOW: f32 = 13.;

const DELAY: Duration = Duration::from_millis(720);
const LINGER: Duration = Duration::from_millis(330);
const FADE: Duration = Duration::from_millis(100);
const ROW_RADIUS: f32 = 5.;

// TabHoverPaneRow uses the same shape for the button and its hover wash.
// Keep the bounds in the window that actually painted this row. A desktop
// preview and an inline preview use different coordinate systems.
#[derive(Clone, Default)]
struct PaneRow(std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>);

impl PaneRow {
    fn contains(&self, point: Point<Pixels>) -> bool {
        self.0.get().is_some_and(|bounds| {
            floating_ui::rounded_contains(bounds, point, ROW_RADIUS)
        })
    }

    fn background(self, wash: Hsla) -> impl IntoElement {
        gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |bounds, hit, w, _| {
                self.0.set(Some(bounds));
                let hovered = hit.is_hovered(w) && self.contains(w.mouse_position());
                if hovered {
                    w.set_cursor_style(gpui::CursorStyle::PointingHand, &hit);
                    w.paint_quad(interface_ui::track_fill(bounds, ROW_RADIUS, wash));
                }
                // Crossing the arc does not change GPUI's rectangular hitbox.
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, _| {
                    if phase.capture() && hovered != (hit.is_hovered(w) && self.contains(e.position)) {
                        w.refresh();
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) struct Target {
    pub(super) session: Uuid,
    pub(super) tab: Uuid,
    pub(super) activity: Option<Uuid>,
}
#[derive(Default)]
pub(super) struct Preview {
    waiting: Option<(Target, Instant)>,
    shown: Option<Target>,
    leaving: Option<Instant>,
    inside: bool,
    over_close: Option<Uuid>,
    // Inline cards share the workspace's mouse stream. Keep the actual
    // painted bounds so a click need not be preceded by a move event.
    inline: std::rc::Rc<std::cell::Cell<Option<(Target, gpui::Bounds<Pixels>)>>>,
    pub(super) rows: close_prompt::Anchors,
    #[cfg(windows)]
    pub(super) popup: popup::Bridge,
}
impl Preview {
    // TabReorderInput dismisses its own card on key-down and geometry
    // changes. The Activity popover has an independent hover controller.
    pub(super) fn interrupt_strip(&mut self) -> bool {
        let active = self.shown.or_else(|| self.waiting.map(|(id, _)| id));
        if !active.is_some_and(|id| id.activity.is_none()) {
            return false;
        }
        self.clear();
        true
    }

    pub(super) fn clear(&mut self) {
        self.waiting = None;
        self.retire_card();
    }

    // A fading panel has no presentedTabID on macOS. Its final frame and
    // the next tab's dwell timer can both be live for up to 100 ms.
    fn retire_card(&mut self) {
        self.inline.set(None);
        self.shown = None;
        self.inside = false;
        self.leaving = None;
    }

    // During fade-out the old row can disappear while the pointer is
    // already dwelling on another tab. Only invalidate the missing row.
    fn remove_target(&mut self, target: Target) {
        if self.shown == Some(target) {
            self.retire_card();
        }
        if self.waiting.is_some_and(|(id, _)| id == target) {
            self.waiting = None;
        }
    }

    pub(super) fn workspace_press(&mut self, button: MouseButton, point: Point<Pixels>) -> bool {
        // A native card receives presses in its own non-activating HWND.
        // Only a live inline card should retain an in-workspace press.
        if button == MouseButton::Left && !self.inline.get().is_some_and(|(id, bounds)| {
            self.shown == Some(id) && bounds.contains(&point)
        }) {
            if self.interrupt_strip() {
                return true;
            }
        }
        self.waiting.take().is_some()
    }

    // WM_MOUSELEAVE may be the only notification, even with a pending
    // dwell or a pointer that was last inside an interactive card.
    fn leave_window(&mut self, now: Instant) {
        self.waiting = None;
        self.over_close = None;
        // Crossing to an owned HWND sends WM_MOUSELEAVE to the workspace.
        // Once inside, only the card itself can report the corresponding exit.
        #[cfg(windows)]
        if self.inside && self.popup.tracking() {
            return;
        }
        self.inside = false;
        if self.shown.is_some() {
            self.leaving.get_or_insert(now);
        }
    }

    pub(super) fn hover(&mut self, target: Target, over: bool, now: Instant) {
        if over {
            if self.shown.is_some() && !self.fading(now) {
                self.leaving = None;
                self.inside = false;
                self.shown = Some(target);
            } else if self.waiting.map(|(id, _)| id) != Some(target) {
                self.waiting = Some((target, now + DELAY));
            }
        } else {
            if self.waiting.map(|(id, _)| id) == Some(target) {
                self.waiting = None;
            }
            if self.shown == Some(target) && !self.inside {
                self.leaving.get_or_insert(now);
            }
        }
    }
    fn fading(&self, now: Instant) -> bool {
        self.leaving.is_some_and(|at| now >= at + LINGER)
    }

    fn tracking(&self, target: Target) -> bool {
        self.interactive(target, Instant::now()) || self.waiting.is_some_and(|(id, _)| id == target)
    }

    // TabReorderInput.geometryChanged may transfer an open preview, but
    // layout alone must never start (or restart) the 720 ms dwell.
    fn layout_hover(&mut self, target: Target, body: bool, now: Instant) {
        if !body {
            self.hover(target, false, now);
        } else if !self.inside && !self.fading(now)
            && self.shown.is_some_and(|id| id.activity.is_none())
        {
            self.shown = Some(target);
            self.leaving = None;
        } else if self
            .waiting
            .is_some_and(|(id, _)| id.activity.is_none() && id != target)
        {
            self.waiting = None;
        }
    }

    fn accepts_surface(&self, desktop: bool) -> bool {
        #[cfg(windows)]
        { self.popup.tracking() == desktop }
        #[cfg(not(windows))]
        { !desktop }
    }

    // AppKit clears presentedTabID at the start of the fade. Keep the
    // outgoing pixels for 100 ms without accepting hover or pane actions.
    fn interactive(&self, target: Target, now: Instant) -> bool {
        self.shown == Some(target) && !self.fading(now)
    }

    fn enter_card(&mut self, target: Target, inside: bool, now: Instant) {
        if !self.interactive(target, now) || self.inside == inside {
            return;
        }
        self.inside = inside;
        self.leaving = if inside { None } else { Some(now) };
    }
    pub(super) fn tick(&mut self, now: Instant) -> bool {
        // If the event loop stalled, both deadlines can pass before one tick.
        if let Some((target, _)) = self.waiting.filter(|(_, at)| now >= *at) {
            self.retire_card();
            self.waiting = None;
            self.shown = Some(target);
            return true;
        }
        if self.leaving.is_some_and(|at| now >= at + LINGER + FADE) {
            self.retire_card();
            return true;
        }
        self.fading(now)
    }
    fn opacity(&self, now: Instant) -> f32 {
        self.leaving.map_or(1., |at| {
            (1. - now.saturating_duration_since(at + LINGER).as_secs_f32() / FADE.as_secs_f32())
                .max(0.)
        })
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn visible(&self) -> Option<Uuid> {
        self.shown.map(|t| t.tab)
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn fading_tab(&self) -> Option<Uuid> {
        self.visible().filter(|_| self.fading(Instant::now()))
    }
}

#[derive(Clone, PartialEq)]
struct Todos {
    items: Vec<(TodoStatus, String)>,
    skipped: usize,
    more: usize,
    done: u32,
    total: u32,
    complete: bool,
}
impl Todos {
    const BAR_WIDTH: f32 = 44.;
    const BAR_HEIGHT: f32 = 3.;

    fn fill_width(&self) -> f32 {
        if self.total == 0 || self.done == 0 {
            return 0.;
        }
        // Keep the first nonzero step visible as a complete round cap.
        (Self::BAR_WIDTH * self.done as f32 / self.total as f32)
            .clamp(Self::BAR_HEIGHT, Self::BAR_WIDTH)
    }

    fn from(list: &TodoList, turn: u64) -> Option<Self> {
        const LIMIT: usize = 8;
        let complete = list.total > 0 && list.done >= list.total;
        if complete && turn > list.turn {
            return None;
        }
        let shown = list
            .items
            .iter()
            .filter(|t| t.status != TodoStatus::Cancelled)
            .collect::<Vec<_>>();
        if shown.is_empty() {
            return None;
        }
        let first = shown
            .iter()
            .position(|t| t.status != TodoStatus::Completed)
            .unwrap_or(shown.len());
        let skipped = first
            .saturating_sub(1)
            .min(shown.len().saturating_sub(LIMIT));
        let end = (skipped + LIMIT - usize::from(skipped > 0)).min(shown.len());
        let items = shown[skipped..end]
            .iter()
            .map(|t| {
                let label = if t.status == TodoStatus::InProgress {
                    t.active_text
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(&t.text)
                } else {
                    &t.text
                };
                (t.status, label.to_owned())
            })
            .collect();
        Some(Self {
            items,
            skipped,
            more: shown.len() - end,
            done: list.done,
            total: list.total,
            complete,
        })
    }
}
#[derive(Clone, PartialEq)]
struct Entry {
    id: Uuid,
    title: String,
    path: String,
    program: usize,
    phase: Phase,
    status: String,
    title_width: f32,
    status_width: f32,
}

// The owner collects live terminal state once. Both the inline element
// and the owned window paint the same rows, progress, labels and theme.
#[derive(Clone, PartialEq)]
struct Card {
    target: Target,
    full: String,
    title_len: usize,
    session: Option<String>,
    entries: Vec<Entry>,
    todos: Option<Todos>,
    show_rows: bool,
    interactive: bool,
    card_width: f32,
    height_limit: Pixels,
    theme: ThemeColors,
    language: Language,
}

#[cfg(windows)]
#[derive(Clone, PartialEq)]
pub(super) struct DesktopCard {
    owner: gpui::WeakEntity<FugueWorkspace>,
    parent: gpui::WindowHandle<FugueWorkspace>,
    content: std::rc::Rc<Card>,
    inside: bool,
}

#[cfg(windows)]
impl DesktopCard {
    pub(super) fn accepts_pointer(&self) -> bool {
        self.content.show_rows && self.content.interactive
    }

    pub(super) fn render(&self, w: &Window, cx: &mut gpui::App) -> Option<gpui::AnyElement> {
        self.owner.update(cx, |v, cx| {
            v.draw_preview_card((*self.content).clone(), w, cx, Some(self.parent), 1.)
        }).ok()
    }
}

// Two 5 pt insets on either side, a 12 pt icon, 4 pt HStack gaps
// and an 8 pt minimum spacer. A short label leaves its spare room to
// its neighbour, while two long labels share the available width.
const PANE_FIXED: f32 = 2. * (5. + 5.) + 12. + 2. * 4. + 8.;
const STATUS_FIXED: f32 = PANE_FIXED + 4.;

fn status_limit(card_width: f32, title_width: f32) -> f32 {
    let room = (card_width - STATUS_FIXED).max(0.);
    room - title_width.min((room / 2.).ceil())
}

// Server activity has already been resolved. A report can supply its
// missing message, but only when the phases agree. An empty shell has
// synthetic idle activity and no status row.
fn preview_status<'a>(
    activity: Option<&'a BlockActivity>,
    reports: Option<&'a crate::remote::Reports>,
    prefs: &crate::notifications::Notifications,
    finished: bool,
) -> Option<(Phase, &'a str)> {
    use crate::terminal::status::{phase, priority};
    let retain = |p| !finished || matches!(p, Phase::Done | Phase::Error);
    if let Some(a) = activity {
        if !retain(a.phase) {
            return None;
        }
        return Some((a.phase, server_message(a, reports)?));
    }
    // Local and legacy reports prefer tab-visible statuses, then fall
    // back to the highest priority record even when badges are disabled.
    reports?
        .values()
        .filter_map(|r| Some((phase(r.state)?, r)))
        .filter(|(p, _)| retain(*p))
        .min_by_key(|(p, r)| (!prefs.shows(*p, Channel::Tabs), priority(r)))
        .map(|(p, r)| (p, r.message.as_str()))
}

// TerminalPane.activityStatus supplies both the card and the tab ticker.
// Reports are keyed by ID in a BTreeMap, root ("") first.
pub(super) fn server_message<'a>(
    a: &'a BlockActivity,
    reports: Option<&'a crate::remote::Reports>,
) -> Option<&'a str> {
    let text = activity_message(a);
    if !text.is_empty() {
        return Some(text);
    }
    let source = reports.and_then(|map| {
        map.values().find(|r| crate::terminal::status::phase(r.state) == Some(a.phase))
    });
    if a.phase == Phase::Idle && source.is_none() {
        return None;
    }
    Some(source.map_or("", |r| r.message.as_str()))
}

fn activity_message(a: &BlockActivity) -> &str {
    match a.phase {
        Phase::Blocked => a.blocked.as_ref().map(|b| b.message.as_str()),
        Phase::Error => a.error.as_deref(),
        Phase::Working => a.working.as_ref().map(|w| w.message.as_str()),
        _ => None,
    }
    .unwrap_or_default()
}
pub(super) fn width(w: &Window, text: &str, size: f32) -> f32 {
    text_width(w, text, size, FontWeight::NORMAL)
}

fn text_width(w: &Window, text: &str, size: f32, weight: FontWeight) -> f32 {
    if text.is_empty() {
        return 0.;
    }
    f32::from(shape_label(w, text, size, weight).width)
}

fn shape_label(w: &Window, text: &str, size: f32, weight: FontWeight) -> gpui::ShapedLine {
    let mut font = w.text_style().font();
    font.weight = weight;
    let run = gpui::TextRun {
        len: text.len(),
        font,
        color: gpui::black(),
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    w.text_system()
        .shape_line(text.to_owned().into(), px(size), &[run], None)
}

// A flex child can be clipped after GPUI has measured its text at its
// intrinsic width. Reserve the ellipsis before painting a single line.
fn tail_label(w: &Window, text: String, size: f32, weight: FontWeight, limit: f32) -> String {
    if text.is_empty() {
        return text;
    }
    let line = shape_label(w, &text, size, weight);
    if line.width <= px(limit) {
        return text;
    }
    let remaining = px(limit - 1.) - shape_label(w, "…", size, weight).width;
    if remaining < px(0.) {
        return String::new();
    }
    clipped_prefix(&text, |i| line.x_for_index(i) <= remaining)
}

pub(super) fn clipped_prefix(text: &str, fits: impl Fn(usize) -> bool) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    let mut end = 0;
    for (offset, _) in text.grapheme_indices(true).skip(1) {
        if !fits(offset) {
            break;
        }
        end = offset;
    }
    format!("{}…", text[..end].trim_end())
}

// SwiftUI's title and directory wrap together. A plain GPUI line clamp
// clips the last line, while truncating at twice the width ignores words
// that moved to the second line. Measure both font runs before eliding.
fn preview_header(w: &Window, full: String, title_len: usize, width: Pixels) -> (String, usize) {
    let mut title = w.text_style().to_run(title_len);
    title.font.weight = FontWeight::MEDIUM;
    let mut path = w.text_style().to_run(full.len() - title_len);
    path.font.weight = FontWeight::NORMAL;
    let Ok(lines) = w.text_system().shape_text(
        full.clone().into(), px(12.), &[title, path], Some(width), None,
    ) else {
        return (full, title_len);
    };
    if lines.iter().map(|l| 1 + l.wrap_boundaries.len()).sum::<usize>() <= 2 {
        return (full, title_len);
    }
    // The second visual line may follow an explicit newline.
    let first = &lines[0];
    let (line, base, start) = if let Some(b) = first.wrap_boundaries.first() {
        (first, 0, first.runs()[b.run_ix].glyphs[b.glyph_ix].index)
    } else {
        (&lines[1], first.len() + 1, 0)
    };
    let layout = &line.unwrapped_layout;
    let dots = shape_label(w, "…", 12., FontWeight::MEDIUM).width
        .max(shape_label(w, "…", 12., FontWeight::NORMAL).width);
    let limit = layout.x_for_index(start) + width - dots - px(1.);
    elide_header(&full, title_len, base + start, base + line.len(), |i| {
        layout.x_for_index(i - base) <= limit
    })
}

fn elide_header(
    text: &str,
    title_len: usize,
    second: usize,
    end: usize,
    fits: impl Fn(usize) -> bool,
) -> (String, usize) {
    use unicode_segmentation::UnicodeSegmentation;
    // A fallback font may put a wrap boundary inside a joined emoji.
    let start = text.grapheme_indices(true).take_while(|&(i, _)| i <= second)
        .last().map_or(0, |(i, _)| i);
    let first = text[..start].trim_end();
    let tail = &text[start..end];
    let last = if fits(end) {
        format!("{}…", tail.trim_end())
    } else {
        clipped_prefix(tail, |i| fits(start + i))
    };
    let shown = format!("{first}\n{last}");
    let highlight = if title_len <= start {
        title_len.min(first.len())
    } else if title_len - start >= last.len() - '…'.len_utf8() {
        shown.len()
    } else {
        first.len() + 1 + (title_len - start)
    };
    (shown, highlight)
}

fn geometry(row: gpui::Bounds<Pixels>, style: TabStyle, natural: f32) -> (Point<Pixels>, f32) {
    let w = natural.max(f32::from(row.size.width) - 2.).min(280.).ceil();
    let origin = match style {
        TabStyle::Above => gpui::point(
            row.left() + (row.size.width - px(w)) / 2.,
            row.bottom() + px(4.),
        ),
        TabStyle::Left => gpui::point(row.right() + px(4.), row.top() + px(1.)),
        TabStyle::Right => gpui::point(row.left() - px(w + 4.), row.top() + px(1.)),
    };
    (
        gpui::point(
            px(f32::from(origin.x).round()),
            px(f32::from(origin.y).round()),
        ),
        w,
    )
}
// TabHoverCardLogic.frame leaves eight points against the monitor's
// visible frame. The owner can be smaller and its origin can be negative.
#[cfg(any(windows, test))]
fn place_card(
    origin: Point<Pixels>,
    size: gpui::Size<Pixels>,
    [left, top, right, bottom]: [f32; 4],
) -> gpui::Bounds<Pixels> {
    let edge = |p: Pixels, extent: Pixels, min: f32, max: f32| {
        px(f32::from(p).max(min + 8.).min(max - f32::from(extent) - 8.).round())
    };
    gpui::Bounds::new(
        gpui::point(edge(origin.x, size.width, left, right), edge(origin.y, size.height, top, bottom)),
        size,
    )
}

#[cfg(any(windows, test))]
pub(super) fn crosses_window(bounds: gpui::Bounds<Pixels>, viewport: gpui::Size<Pixels>) -> bool {
    bounds.left() < px(0.) || bounds.top() < px(0.)
        || bounds.right() > viewport.width || bounds.bottom() > viewport.height
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TabHit {
    Outside,
    Body,
    Close,
}

impl TabHit {
    fn at(over: bool, close: bool) -> Self {
        if !over {
            Self::Outside
        } else if close {
            Self::Close
        } else {
            Self::Body
        }
    }
}

impl FugueWorkspace {
    // Keep the sidebar wash, Close, and the preview hit test in sync when
    // an overlay or a window activation change arrives without a mouse move.
    pub(super) fn tab_hover_enabled(&self) -> bool {
        self.window_active
            && self.path_panel.is_none()
            && self.footer.popup.is_none()
            && !self.imports.alert(false)
            && self.resizing.is_none()
            && !self.session_headers.moving()
            && !self.tab_drag.owns_preview()
            && !self.pane_drag.pressed()
            && !self.panel_open()
            && !self.lights.tiles.showing()
            && self.paste_prompt.is_none()
            && self.close_prompt.is_none()
            && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
    }

    // The per-frame anchor table is empty during render. Use the last
    // classified hover (including clipped hitboxes) when recording a label.
    pub(super) fn tab_close_snapshot(&self, id: Uuid) -> Option<bool> {
        self.tab_close_visible(id).then_some(self.tab_preview.over_close == Some(id))
    }

    pub(super) fn tab_hover_region(
        &self,
        session: Uuid,
        id: Uuid,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let target = Target {
            session,
            tab: id,
            activity: None,
        };
        let previous = TabHit::at(
            self.hovered_tab == Some(id),
            self.tab_preview.over_close == Some(id),
        );
        let tracking = self.tab_preview.tracking(target);
        let enabled = self.tab_hover_enabled();
        let held = self.tips.button_held();
        let close = self.close_controls.clone();
        let owner = cx.weak_entity();
        gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |_, hit, w, cx| {
                // GPUI recomputes hitboxes before paint, including clipping
                // and occlusion. A wheel or a spring can change the target
                // without dispatching any MouseMoveEvent.
                let classify = move |w: &Window, free: bool| {
                    let over = enabled
                        && free
                        && hit.is_hovered(w)
                        && (!cfg!(windows) || w.is_window_hovered());
                    TabHit::at(
                        over,
                        over && close
                            .frame(id)
                            .is_some_and(|b| tab_drag::inside_strip(b, w.mouse_position())),
                    )
                };
                // A captured button is not a GPUI drag. A repaint over a
                // different row must not undo the drag event's hover exit.
                let mut last = classify(w, !held && !cx.has_active_drag());
                if previous != last {
                    let owner = owner.clone();
                    let point = w.mouse_position();
                    w.defer(cx, move |w, cx| {
                        if w.mouse_position() == point {
                            let _ = owner
                                .update(cx, |v, cx| v.apply_tab_hover(target, last, false, cx));
                        }
                    });
                }
                // The first movement within a newly positioned row must
                // start its dwell even though the close glyph is already up.
                let mut arm = last == TabHit::Body && !tracking;
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if !phase.capture() {
                        return;
                    }
                    let next = classify(w, e.pressed_button.is_none() && !cx.has_active_drag());
                    if last != next || (arm && next == TabHit::Body) {
                        arm = false;
                        last = next;
                        let _ = owner.update(cx, |v, cx| v.apply_tab_hover(target, next, true, cx));
                    }
                });
            },
        )
        .absolute()
        .inset_0()
        .into_any_element()
    }

    fn apply_tab_hover(
        &mut self,
        target: Target,
        hit: TabHit,
        moved: bool,
        cx: &mut Context<Self>,
    ) {
        // TabReorderInput keeps the pressed row's hover until release or
        // lift. A layout callback from before the down or the return spring
        // must not arm a new preview or transfer Close during capture.
        if self.tab_input.pending() || self.tab_drag.owns_preview() {
            return;
        }
        // A queued layout result may predate a press or an interruption.
        if hit != TabHit::Outside && (self.tips.button_held() || !self.tab_hover_enabled()) {
            return;
        }
        if hit != TabHit::Outside {
            self.hovered_tab = Some(target.tab);
            self.tab_preview.over_close = (hit == TabHit::Close).then_some(target.tab);
        } else if self.hovered_tab == Some(target.tab) {
            self.hovered_tab = None;
            self.tab_preview.over_close = None;
        }
        let now = Instant::now();
        if moved {
            self.tab_preview.hover(target, hit == TabHit::Body, now);
        } else {
            self.tab_preview
                .layout_hover(target, hit == TabHit::Body, now);
        }
        cx.notify();
    }

    fn show_preview_pane(
        &mut self,
        target: Target,
        id: Uuid,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.tab_preview.clear();
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == target.session) else {
            return;
        };
        if !s.panes.contains_key(&id)
            || !s.tabs.iter().any(|t| t.id == target.tab && t.pane_ids().contains(&id))
        {
            return;
        }
        self.active_session = s.id;
        // TabHoverCardLogic explicitly selects even the currently zoomed pane.
        s.select_tab_unzoomed(target.tab);
        if let Some(tab) = s.active_tab_mut() {
            tab.focus(id);
        }
        self.focus_destination(w);
        cx.notify();
    }
    fn card_hover_region(&self, target: Target, desktop: bool, cx: &Context<Self>) -> impl IntoElement {
        let mut inside = self.tab_preview.inside;
        let owner = cx.weak_entity();
        let inline = self.tab_preview.inline.clone();
        gpui::canvas(
            move |bounds, w, _| {
                if !desktop {
                    inline.set(Some((target, bounds)));
                }
                w.insert_hitbox(bounds, Default::default())
            },
            move |_, hit, w, cx| {
                // Completing a plan or starting a turn can shrink the card
                // from under a stationary pointer without a mouse event.
                if inside && (!hit.is_hovered(w) || (desktop && !w.is_window_hovered())) {
                    let point = w.mouse_position();
                    let owner = owner.clone();
                    w.defer(cx, move |w, cx| {
                        if w.mouse_position() == point {
                            let _ = owner.update(cx, |v, cx| {
                                // An exit queued by the old surface must not retire
                                // a card that has already moved to the other window.
                                if v.tab_preview.accepts_surface(desktop) {
                                    v.tab_preview.enter_card(target, false, Instant::now());
                                    cx.notify();
                                }
                            });
                        }
                    });
                }
                if desktop {
                    // A release on the shadow or outside the popup cannot
                    // complete the next press. Let the row handle its up first.
                    let weak = owner.clone();
                    w.on_mouse_event(move |e: &MouseUpEvent, phase, _, cx| {
                        if phase.capture() && e.button == MouseButton::Left {
                            let weak = weak.clone();
                            cx.defer(move |cx| {
                                let _ = weak.update(cx, |v, _| {
                                    if matches!(v.chrome_press, Some(ChromeControl::PreviewPane(t, _)) if t == target) {
                                        v.chrome_press = None;
                                    }
                                });
                            });
                        }
                    });
                }
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if !phase.capture() {
                        return;
                    }
                    // A press that started on a pane can stay down longer
                    // than the linger time. Only a real exit starts dismissal.
                    let over = hit.is_hovered(w)
                        && (inside || e.pressed_button.is_none())
                        && !cx.has_active_drag();
                    if inside != over {
                        inside = over;
                        let _ = owner.update(cx, |v, cx| {
                            if v.tab_preview.accepts_surface(desktop) {
                                v.tab_preview.enter_card(target, over, Instant::now());
                                cx.notify();
                            }
                        });
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }

    fn preview_todos(&self, todos: Todos, t: ThemeColors, w: &Window, card_width: f32) -> gpui::Div {
        let green: Hsla = rgb(0x599578).into();
        let accent = if todos.complete {
            green
        } else {
            t.accent_solid
        };
        let fill = todos.fill_width();
        let mut block = div()
            .mx(px(10.))
            .mt(px(3.))
            .flex()
            .flex_col()
            .gap(px(3.))
            .text_size(px(11.5))
            .line_height(px(14.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(t.fg_alpha(0.5))
                    .child(
                        div()
                            .when(todos.complete, |d| d.text_color(green))
                            .child(self.tr(if todos.complete {
                                "All to-dos done"
                            } else {
                                "To-dos"
                            })),
                    )
                    .child(activity_panel::todo_counts(todos.done, todos.total))
                    .child(
                        div()
                            .flex_shrink_0()
                            .w(px(Todos::BAR_WIDTH))
                            .h(px(Todos::BAR_HEIGHT))
                            .rounded_full()
                            .bg(t.fg_alpha(if t.dark { 0.14 } else { 0.09 }))
                            .when(fill > 0., |bar| {
                                bar.child(div().h_full().w(px(fill)).rounded_full().bg(accent))
                            }),
                    ),
            );
        let row = |state, text: String, struck| {
            let weight = todo_weight(state);
            let text = tail_label(w, text, 11.5, weight, card_width - 47.);
            let (ink, color) = match state {
                TodoStatus::Completed => (green.opacity(0.75), t.tertiary),
                TodoStatus::InProgress => (t.accent_solid, t.accent_solid),
                _ => (t.tertiary, t.secondary),
            };
            div()
                .flex()
                .items_center()
                .gap(px(5.))
                .text_color(color)
                .child(todo_mark(state, ink))
                .child(
                    div()
                        .min_w_0()
                        .flex_1()
                        .truncate()
                        .when(struck, |mut d| {
                            d.text_style()
                                .get_or_insert_with(Default::default)
                                .strikethrough = Some(gpui::StrikethroughStyle {
                                thickness: px(1.),
                                color: Some(color.opacity(0.6)),
                            });
                            d
                        })
                        .font_weight(weight)
                        .child(text),
                )
        };
        if todos.skipped > 0 {
            block = block.child(row(
                TodoStatus::Completed,
                self.tr("%d done").replace("%d", &todos.skipped.to_string()),
                false,
            ));
        }
        for (state, text) in todos.items {
            block = block.child(row(state, text, state == TodoStatus::Completed));
        }
        if todos.more > 0 {
            block = block.child(
                div()
                    .pl(px(17.))
                    .text_size(px(11.))
                    .text_color(t.tertiary)
                    .child(self.tr("%d more").replace("%d", &todos.more.to_string())),
            );
        }
        block
    }

    pub(super) fn render_tab_preview(
        &mut self,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        self.tab_preview.inline.set(None);
        // A live report can remove a button and recreate it before mouse-up.
        // Only carry its press across frames where that same button survives.
        let pressed = self.chrome_press.take_if(|p| matches!(p, ChromeControl::PreviewPane(..)));
        if self.tab_drag.owns_preview() {
            self.hovered_tab = None;
            self.tab_preview.over_close = None;
            self.tab_preview.interrupt_strip();
        }
        // A removed row no longer has a canvas to report its own exit.
        if self
            .hovered_tab
            .is_some_and(|id| self.close_anchors.frame(id).is_none())
        {
            self.hovered_tab = None;
            self.tab_preview.over_close = None;
        }
        if cfg!(windows) && !w.is_window_hovered() {
            self.hovered_tab = None;
            self.activity_panel.hover = None;
            self.tab_preview.leave_window(Instant::now());
        }
        if !self.window_active
            || self.path_panel.is_some()
            || self.footer.popup.is_some()
            || self.imports.alert(false)
            || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
            || self.close_prompt.is_some()
            || self.paste_prompt.is_some()
            || self.resizing.is_some()
            || self.lights.tiles.showing()
            || cx.has_active_drag()
            || self.pane_drag.pressed()
        {
            self.tab_preview.clear();
            return None;
        }
        let target = self
            .tab_preview
            .shown
            .or_else(|| self.tab_preview.waiting.map(|(target, _)| target))?;
        let activity = target.activity.is_some();
        let side = if activity {
            TabStyle::Right
        } else {
            self.prefs.tab_style
        };
        // TabHoverCardController checks showSettings on the tab's owner,
        // even after the workspace regains input. Other groups keep previews.
        if activity != self.panel_open()
            || self.settings_sheet_visible()
            || (self.settings_window.is_some() && target.session == self.active_session)
            || (!activity && side.is_sidebar() && !self.prefs.sidebar_visible)
        {
            self.tab_preview.clear();
            return None;
        }
        let row = if let Some(pid) = target.activity {
            self.tab_preview.rows.frame(pid)
        } else {
            self.close_anchors.frame(target.tab)
        };
        let Some(row) = row else {
            self.tab_preview.remove_target(target);
            return None;
        };
        // The tab may have moved under a stationary pointer while the
        // dwell timer was running. Never open a stale preview at its new location.
        if !self.tab_preview.inside
            && self.tab_preview.leaving.is_none()
            && (if activity {
                !row.contains(&w.mouse_position())
            } else {
                self.tab_at_pointer(w.mouse_position()) != Some(target.tab)
            })
        {
            self.tab_preview.clear();
            if activity {
                self.activity_panel.hover = None;
            } else if self.hovered_tab == Some(target.tab) {
                self.hovered_tab = None;
            }
            return None;
        }
        self.tab_preview.shown?;
        let Some((s, tab)) = self.sessions.iter().find(|s| s.id == target.session)
            .and_then(|s| s.tabs.iter().find(|tab| tab.id == target.tab).map(|tab| (s, tab)))
        else {
            self.tab_preview.remove_target(target);
            return None;
        };
        let t = self.theme();
        let mut entries = Vec::new();
        let mut todos = None;
        for id in tab.pane_ids() {
            let Some(p) = s.panes.get(&id) else { continue };
            let (phase, label) = {
                let finished = p.exit.finished();
                let raw = p.reports.lock().unwrap();
                let activity = p.activity.lock().unwrap();
                let a = activity
                    .as_ref()
                    .filter(|_| p.local_status.is_none() || raw.is_none());
                if !finished && (todos.is_none() || id == tab.focused_pane) {
                    if let Some(list) = a.and_then(|a| Todos::from(a.todos.as_ref()?, a.turn)) {
                        todos = Some(list);
                    }
                }
                match preview_status(a, raw.as_ref(), &self.prefs.notifications, finished) {
                    None => (Phase::Idle, String::new()),
                    Some((phase, "")) => (
                        phase,
                        self.tr(match phase {
                            Phase::Idle => "Idle",
                            Phase::Working => "Running",
                            Phase::Error => "Failed",
                            Phase::Blocked => "Waiting for you",
                            Phase::Done => "Done",
                        })
                        .to_owned(),
                    ),
                    Some((phase, text)) => (phase, text.to_owned()),
                }
            };
            let title = p.display_title();
            entries.push(Entry {
                id,
                title_width: width(w, &title, 11.5).ceil(),
                status_width: text_width(w, &label, 11., FontWeight::MEDIUM).ceil(),
                title,
                // Hover cards use displayPath, even when an OSC title
                // suppresses the directory in the compact pane header.
                path: p.short_cwd(),
                // TabHoverPaneRow describes the process that is actually in
                // the pane, even before a registered agent has launched.
                program: pane_program(p),
                phase,
                status: label,
            });
        }
        let Some(focused) = entries
            .iter()
            .find(|e| e.id == tab.focused_pane)
            .or(entries.first())
        else {
            self.tab_preview.remove_target(target);
            return None;
        };
        let (title, path) = if let Some(label) = tab.label.as_ref().filter(|s| !s.is_empty()) {
            (label.as_str(), "")
        } else {
            (focused.title.as_str(), focused.path.as_str())
        };
        let full = if path.is_empty() {
            title.to_owned()
        } else {
            format!("{title} {path}")
        };
        let title_len = title.len();
        let show_rows = entries.len() > 1 || entries.iter().any(|e| !e.status.is_empty());
        // If the final process report goes away, the title-only card no
        // longer has a pointer listener that can deliver its own exit.
        let now = Instant::now();
        if !show_rows && self.tab_preview.inside {
            self.tab_preview.enter_card(target, false, now);
        }
        let interactive = self.tab_preview.interactive(target, now);
        if let Some(ChromeControl::PreviewPane(start, pane)) = pressed {
            if interactive && show_rows && start == target && entries.iter().any(|e| e.id == pane) {
                self.chrome_press = pressed;
            }
        }
        let header_width = full.split('\n').scan(0usize, |offset, line| {
            let split = title_len.saturating_sub(*offset).min(line.len());
            *offset += line.len() + 1;
            Some(text_width(w, &line[..split], 12., FontWeight::MEDIUM)
                + width(w, &line[split..], 12.))
        }).fold(0f32, f32::max);
        let mut natural = header_width + 31.;
        if activity {
            natural = natural.max(text_width(w, &s.name, 11., FontWeight::MEDIUM) + 30.);
        }
        if show_rows {
            for e in &entries {
                let fixed = if e.status.is_empty() { PANE_FIXED } else { STATUS_FIXED };
                natural = natural
                    .max(fixed + e.title_width + e.status_width)
                    .max(36. + width(w, &e.path, 11.));
            }
        }
        if let Some(todo) = &todos {
            natural = natural.max(188.);
            for (state, line) in &todo.items {
                natural = natural.max(47. + text_width(w, line, 11.5, todo_weight(*state)));
            }
        }
        let (origin, card_width) = geometry(row, side, natural);
        let (full, title_len) = if header_width > card_width - 30. || full.contains('\n') {
            preview_header(w, full, title_len, px(card_width - 30.))
        } else {
            (full, title_len)
        };
        let alpha = self.tab_preview.opacity(now);
        let content = Card {
            target, full, title_len,
            session: activity.then(|| s.name.clone()),
            entries, todos, show_rows, interactive, card_width,
            height_limit: (w.viewport_size().height - px(16.)).max(px(24.)),
            theme: t,
            language: self.prefs.language,
        };

        #[cfg(windows)]
        if !self.tab_preview.popup.failed() {
            if let (Some(screen), Some(parent)) = (
                popup::Screen::read(w, cx),
                w.window_handle().downcast::<FugueWorkspace>(),
            ) {
                return Some(self.position_preview_card(content, origin, alpha, screen, parent, w, cx));
            }
            self.tab_preview.popup.close(cx);
        }
        // Non-Windows and the fallback if native window creation failed.
        Some(gpui::anchored()
            .position(origin)
            .snap_to_window_with_margin(px(8.))
            .child(self.draw_preview_card(content, w, cx, None, alpha))
            .into_any_element())
    }

    #[cfg(windows)]
    fn position_preview_card(
        &self,
        mut content: Card,
        origin: Point<Pixels>,
        alpha: f32,
        screen: popup::Screen,
        parent: gpui::WindowHandle<FugueWorkspace>,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        content.height_limit = px((screen.work[3] - screen.work[1] - 16.).max(24.));
        let mut inline = self.draw_preview_card(content.clone(), w, cx, None, alpha);
        let owner = cx.weak_entity();
        let desktop = DesktopCard {
            owner: owner.clone(),
            parent,
            content: std::rc::Rc::new(content),
            inside: self.tab_preview.inside,
        };
        // The header can wrap and a running plan can change height without
        // a pointer event. Use GPUI's actual line and row layout before
        // deciding which window should paint, so the two never overlap.
        gpui::canvas(
            move |_, window, cx| {
                let size = inline.layout_as_root(
                    gpui::size(
                        gpui::AvailableSpace::Definite(px(desktop.content.card_width)),
                        gpui::AvailableSpace::MaxContent,
                    ),
                    window,
                    cx,
                );
                let bounds = place_card(origin, size, screen.work);
                let external = crosses_window(bounds, window.viewport_size());
                let next = external.then(|| screen.card(bounds, desktop, alpha));
                let _ = owner.update(cx, |v, cx| v.tab_preview.popup.request(next, cx));
                if external {
                    None
                } else {
                    inline.prepaint_at(bounds.origin, window, cx);
                    Some(inline)
                }
            },
            |_, inline, window, cx| {
                if let Some(mut card) = inline {
                    card.paint(window, cx);
                }
            },
        )
        .absolute()
        .inset_0()
        .into_any_element()
    }

    fn draw_preview_card(
        &self,
        content: Card,
        w: &Window,
        cx: &mut Context<Self>,
        parent: Option<gpui::WindowHandle<FugueWorkspace>>,
        alpha: f32,
    ) -> gpui::AnyElement {
        let Card {
            target, full, title_len, session, entries, todos, show_rows,
            interactive, card_width, height_limit, theme: t, ..
        } = content;
        let mut card = div()
            .id("tab-preview")
            .flex()
            .flex_col()
            .gap(px(2.5))
            .w(px(card_width))
            .max_h(height_limit)
            .rounded(px(10.))
            .bg(t.raised_surface)
            .pt(px(if show_rows { 8.5 } else { 4.5 }))
            .pb(px(if show_rows {
                5.
            } else if todos.is_some() {
                8.5
            } else {
                5.5
            }))
            .px(px(5.))
            .shadow(vec![
                gpui::BoxShadow {
                    color: hsla(0., 0., 0., if t.dark { 0.16 } else { 0.08 }),
                    blur_radius: px(0.),
                    spread_radius: px(0.5),
                    offset: Default::default(),
                },
                gpui::BoxShadow {
                    color: hsla(0., 0., 0., 0.12),
                    blur_radius: px(4.),
                    spread_radius: px(0.),
                    offset: gpui::point(px(0.), px(2.)),
                },
            ])
            .opacity(alpha)
            .child(
                div()
                    .absolute()
                    .inset_0()
                    .rounded(px(10.))
                    .border_1()
                    .border_color(hsla(0., 0., 1., if t.dark { 0.08 } else { 0.5 })),
            )
            .child(
                div()
                    .mx(px(10.))
                    .text_color(t.tertiary)
                    .text_size(px(12.))
                    .line_height(px(15.))
                    .line_clamp(2)
                    .flex_shrink_0()
                    .child(gpui::StyledText::new(full).with_highlights([(
                        0..title_len,
                        gpui::HighlightStyle {
                            font_weight: Some(FontWeight::MEDIUM),
                            color: Some(t.foreground),
                            ..Default::default()
                        },
                    )])),
            )
            .when_some(session, |d, name| {
                d.child(
                    div()
                        .mx(px(10.))
                        .mt(px(-0.5))
                        .text_size(px(11.))
                        .line_height(px(14.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(t.fg_alpha(0.5))
                        .truncate()
                        .child(tail_label(w, name, 11., FontWeight::MEDIUM, card_width - 30.)),
                )
            })
            .when_some(todos, |d, todos| {
                d.child(
                    self.preview_todos(todos, t, w, card_width)
                        .when(show_rows, |d| d.mb(px(2.))),
                )
            });
        if show_rows {
            let mut rows = div().flex().flex_col();
            for e in entries {
                let id = e.id;
                let ink = match e.phase {
                    Phase::Error => rgb(0xc75e73).into(),
                    Phase::Blocked => rgb(0xb18a4c).into(),
                    Phase::Done => rgb(0x599578).into(),
                    _ => t.secondary,
                };
                let path = caption::middle_label(w, &e.path, 11., card_width - 36.);
                let status_width = e.status_width.min(status_limit(card_width, e.title_width));
                let fixed = if e.status.is_empty() { PANE_FIXED } else { STATUS_FIXED };
                let available = card_width - fixed - status_width;
                let title = if e.title_width > available {
                    tail_label(w, e.title, 11.5, FontWeight::NORMAL, available)
                } else {
                    e.title
                };
                let status = if e.status_width > status_width {
                    tail_label(w, e.status, 11., FontWeight::MEDIUM, status_width)
                } else {
                    e.status
                };
                rows = rows.child(
                    div()
                        .id(("preview-pane", id.as_u128() as u64))
                        .rounded(px(ROW_RADIUS))
                        .px(px(5.))
                        .py(px(4.5))
                        .flex()
                        .flex_col()
                        .gap(px(1.))
                        .when(interactive, |row| {
                            let area = PaneRow::default();
                            let wash = t.fg_alpha(if t.dark { 0.12 } else { 0.06 });
                            row.child(area.clone().background(wash))
                                .primary_action_if(
                                    ChromeControl::PreviewPane(target, id),
                                    cx,
                                    move |p| area.contains(p),
                                    move |this, w, cx| {
                                        if !this.tab_preview.interactive(target, Instant::now())
                                            || !this.tab_preview.accepts_surface(parent.is_some())
                                        {
                                            return;
                                        }
                                        if let Some(parent) = parent {
                                            // Mouse input belongs to the non-activating card.
                                            // The focus handle must be applied to the workspace.
                                            cx.defer(move |cx| {
                                                let _ = parent.update(cx, |v, window, cx| {
                                                    if v.window_active && v.tab_preview.accepts_surface(true)
                                                        && v.tab_preview.interactive(target, Instant::now())
                                                    {
                                                        v.show_preview_pane(target, id, window, cx);
                                                    }
                                                });
                                            });
                                        } else {
                                            this.show_preview_pane(target, id, w, cx);
                                        }
                                    },
                                )
                        })
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .h(px(14.))
                                .gap(px(4.))
                                .child(preview_icon(e.program, t.foreground))
                                .child(
                                    div()
                                        .text_size(px(11.5))
                                        .line_height(px(14.))
                                        .text_color(t.foreground)
                                        .flex_1()
                                        .min_w_0()
                                        .truncate()
                                        .child(title),
                                )
                                .child(div().w(px(8.)).flex_shrink_0())
                                .when(!status.is_empty(), |d| {
                                    d.child(
                                        div()
                                            .text_color(ink)
                                            .flex_shrink_0()
                                            .w(px(status_width))
                                            .text_right()
                                            .text_size(px(11.))
                                            .line_height(px(14.))
                                            .font_weight(FontWeight::MEDIUM)
                                            .truncate()
                                            .child(status),
                                    )
                                }),
                        )
                        .when(!path.is_empty(), |d| {
                            d.child(
                                div()
                                    .pl(px(16.))
                                    .text_size(px(11.))
                                    .line_height(px(13.))
                                    .text_color(t.secondary)
                                    .truncate()
                                    .child(path),
                            )
                        }),
                );
            }
            card = card
                .overflow_y_scroll()
                .when(interactive, |card| {
                    card.occlude()
                        .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                        .child(self.card_hover_region(target, parent.is_some(), cx))
                })
                .child(rows.flex_shrink_0());
        }
        card.into_any_element()
    }
}
// AgentTodoStatus uses a checked disc, a left-filled circle and an empty
// circle. Cut out the check and the inner arcs so the surface shows through.
pub(super) fn todo_mark(state: TodoStatus, ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let p = |x, y| b.center() + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::fill();
            let radius = |r| gpui::point(px(r), px(r));
            path.move_to(p(0., -5.));
            path.arc_to(radius(5.), px(0.), false, true, p(0., 5.));
            path.arc_to(radius(5.), px(0.), false, true, p(0., -5.));
            path.close();
            if state == TodoStatus::Completed {
                path.move_to(p(-3.1, -0.1));
                for (x, y) in [
                    (-2.2, -1.),
                    (-0.6, 0.7),
                    (2.25, -2.6),
                    (3.15, -1.8),
                    (-0.55, 2.6),
                ] {
                    path.line_to(p(x, y));
                }
            } else {
                path.move_to(p(0., -3.9));
                if state == TodoStatus::InProgress {
                    path.line_to(p(0., 3.9));
                } else {
                    path.arc_to(radius(3.9), px(0.), false, false, p(0., 3.9));
                }
                path.arc_to(radius(3.9), px(0.), false, false, p(0., -3.9));
            }
            path.close();
            if let Ok(mark) = path.build() {
                w.paint_path(mark, ink);
            }
        },
    )
    .w(px(12.))
    .h(px(12.))
    .flex_shrink_0()
}

fn todo_weight(state: TodoStatus) -> FontWeight {
    if state == TodoStatus::InProgress {
        FontWeight::MEDIUM
    } else {
        FontWeight::NORMAL
    }
}

fn pane_program(pane: &TerminalPane) -> usize {
    crate::program::program(&pane.program_name.lock().unwrap())
}

fn preview_icon(program: usize, ink: Hsla) -> impl IntoElement {
    crate::program::header(program, ink)
        .size(px(12.))
        .flex_shrink_0()
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::{TodoItem, TodoSource};

    #[test]
    fn split_rows_follow_the_process_while_the_tab_advertises_the_command() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = "pwsh.exe".into();
        pane.sample_run(Some(&fugue_protocol::AgentCommandRun {
            id: "cmd_studio".into(),
            name: "Studio".into(),
            agent: Some("codex".into()),
            state: "starting".into(),
            ..Default::default()
        }));
        assert!(crate::program::shell(pane_program(&pane)));
        assert_eq!(crate::program::for_pane(&pane), crate::program::program("codex"));
        *pane.program_name.lock().unwrap() = "codex.exe".into();
        assert_eq!(pane_program(&pane), crate::program::program("codex"));
    }

    fn reports(rows: &[(&str, i32, &str)]) -> crate::remote::Reports {
        rows.iter()
            .map(|&(id, state, text)| {
                (
                    id.to_owned(),
                    fugue_protocol::ProgramStatusRecord {
                        id: id.into(),
                        state,
                        kind: 0,
                        app: "agent".into(),
                        progress: -1,
                        message: text.into(),
                        title: String::new(),
                        updated_at_ms: 123,
                        seen: false,
                    },
                )
            })
            .collect()
    }
    #[test]
    fn synthetic_idle_is_hidden_but_explicit_idle_is_visible() {
        let prefs = Default::default();
        let a = BlockActivity::idle(0);
        let raw = reports(&[("other", 3, "Old")]);
        assert_eq!(preview_status(Some(&a), Some(&raw), &prefs, false), None);
        let raw = reports(&[("", 0, "")]);
        assert_eq!(
            preview_status(Some(&a), Some(&raw), &prefs, false),
            Some((Phase::Idle, ""))
        );
    }
    #[test]
    fn server_prefers_own_text_then_matching_root_then_smallest_id() {
        let prefs = Default::default();
        let mut a = BlockActivity::idle(0);
        a.phase = Phase::Error;
        let mut raw = reports(&[
            ("z", 4, "Z"),
            ("a", 4, "A"),
            ("", 4, "Root"),
            ("b", 3, "Ask"),
        ]);
        assert_eq!(
            preview_status(Some(&a), Some(&raw), &prefs, false),
            Some((Phase::Error, "Root"))
        );
        raw.remove("");
        assert_eq!(
            preview_status(Some(&a), Some(&raw), &prefs, false),
            Some((Phase::Error, "A"))
        );
        a.error = Some("Server".into());
        assert_eq!(
            preview_status(Some(&a), Some(&raw), &prefs, true),
            Some((Phase::Error, "Server"))
        );
        a.phase = Phase::Working;
        assert_eq!(
            preview_status(Some(&a), Some(&raw), &prefs, false),
            Some((Phase::Working, ""))
        );
        assert_eq!(preview_status(Some(&a), Some(&raw), &prefs, true), None);
    }
    #[test]
    fn local_reports_follow_tab_policy_then_fall_back_and_drop_transient_on_exit() {
        let mut prefs = crate::notifications::Notifications::default();
        let raw = reports(&[
            ("z", 3, "Z"),
            ("a", 3, "A"),
            ("c", 2, "Done"),
            ("", 8, "Unknown"),
        ]);
        assert_eq!(
            preview_status(None, Some(&raw), &prefs, false),
            Some((Phase::Blocked, "A"))
        );
        prefs.toggle(
            Some(crate::notifications::Status::Blocked),
            Some(Channel::Tabs),
        );
        assert_eq!(
            preview_status(None, Some(&raw), &prefs, false),
            Some((Phase::Done, "Done"))
        );
        prefs.toggle(None, Some(Channel::Tabs));
        assert_eq!(
            preview_status(None, Some(&raw), &prefs, false),
            Some((Phase::Blocked, "A"))
        );
        assert_eq!(
            preview_status(None, Some(&raw), &prefs, true),
            Some((Phase::Done, "Done"))
        );
    }

    fn target(tab: u128) -> Target {
        Target {
            session: Uuid::from_u128(1),
            tab: Uuid::from_u128(tab),
            activity: None,
        }
    }
    #[test]
    fn pane_button_follows_rounded_corners_and_changed_row_height() {
        let row = PaneRow::default();
        let at = |x, y| gpui::point(px(x), px(y));
        let top = at(18., 64.5);
        assert!(!row.contains(at(27., 70.)));
        for h in [37., 23.] {
            row.0.set(Some(gpui::Bounds::new(top, gpui::size(px(208.), px(h)))));
            for x in [18.5, 225.5] {
                assert!(!row.contains(at(x, 65.)));
                assert!(!row.contains(at(x, 64. + h)));
                assert!(row.contains(at(x, 70.)));
            }
            assert!(row.contains(at(24., 65.)));
            assert_eq!(row.contains(at(24., 96.)), h == 37.);
        }
    }

    #[test]
    fn only_continuous_hover_satisfies_delay() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        p.hover(target(1), false, now + DELAY / 2);
        assert!(!p.tick(now + DELAY));
        p.hover(target(2), true, now + DELAY);
        p.hover(target(2), true, now + DELAY + DELAY / 2);
        assert!(!p.tick(now + DELAY * 2 - Duration::from_millis(1)));
        assert!(p.tick(now + DELAY * 2));
        assert_eq!(p.shown, Some(target(2)));
    }
    #[test]
    fn pressing_cancels_a_pending_card_but_preserves_an_interactive_row() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        let point = gpui::point(px(60.), px(42.));
        assert!(p.workspace_press(MouseButton::Left, point));
        p.layout_hover(target(1), true, now + DELAY);
        assert!(!p.tick(now + DELAY));
        p.hover(target(1), true, now + DELAY);
        assert!(p.tick(now + DELAY * 2));
        let bounds = gpui::Bounds::new(gpui::point(px(50.), px(20.)), gpui::size(px(100.), px(60.)));
        p.inline.set(Some((target(1), bounds)));
        // The down can arrive before a move into the card.
        assert!(!p.workspace_press(MouseButton::Left, point));
        p.enter_card(target(1), true, now + DELAY * 2);
        assert!(p.interactive(target(1), now + DELAY * 3));
        assert!(p.workspace_press(MouseButton::Left, gpui::point(px(45.), px(40.))));
        assert!(p.shown.is_none() && p.inline.get().is_none());
    }

    #[test]
    fn keyboard_or_window_change_interrupts_only_strip_previews() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        assert!(p.interrupt_strip());
        assert!(!p.tick(now + DELAY));
        p.hover(target(1), true, now + DELAY);
        assert!(p.tick(now + DELAY * 2));
        assert!(p.interrupt_strip());
        p.layout_hover(target(1), true, now + DELAY * 2);
        assert!(!p.tracking(target(1)));
        let activity = Target { activity: Some(Uuid::from_u128(7)), ..target(2) };
        p.hover(activity, true, now + DELAY * 3);
        assert!(!p.interrupt_strip());
        assert!(p.tick(now + DELAY * 4));
        assert!(!p.interrupt_strip());
        assert_eq!(p.shown, Some(activity));
    }

    #[test]
    fn only_pointer_motion_arms_a_new_dwell_after_layout_changes() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.layout_hover(target(1), true, now);
        assert!(!p.tracking(target(1)));
        p.hover(target(1), true, now);
        p.layout_hover(target(1), true, now + DELAY / 2);
        assert_eq!(p.waiting, Some((target(1), now + DELAY)));
        p.layout_hover(target(2), true, now + DELAY / 2);
        assert!(!p.tick(now + DELAY * 2));
        assert!(p.waiting.is_none() && p.shown.is_none());
        p.hover(target(2), true, now + DELAY * 2);
        assert!(p.tick(now + DELAY * 3));
        assert_eq!(p.shown, Some(target(2)));
    }

    #[test]
    fn geometry_retargets_a_visible_card_without_interrupting_card_input() {
        let now = Instant::now();
        for old_exits_first in [false, true] {
            let mut p = Preview::default();
            p.hover(target(1), true, now);
            let at = now + DELAY;
            p.tick(at);
            if old_exits_first {
                p.layout_hover(target(1), false, at);
            }
            p.layout_hover(target(2), true, at);
            p.layout_hover(target(1), false, at);
            assert_eq!(p.shown, Some(target(2)));
            assert!(p.leaving.is_none() && p.waiting.is_none());
            p.enter_card(target(2), true, at);
            p.layout_hover(target(3), true, at);
            assert_eq!(p.shown, Some(target(2)));
            p.enter_card(target(2), false, at);
            p.layout_hover(target(2), false, at + LINGER / 2);
            assert!(p.tick(at + LINGER + FADE));
            p.layout_hover(target(3), true, at + LINGER + FADE);
            assert!(p.waiting.is_none() && p.shown.is_none());
        }
    }

    #[test]
    fn leaving_window_restarts_dwell_even_on_the_same_row() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        p.leave_window(now + DELAY / 2);
        p.hover(target(1), true, now + DELAY / 2);
        assert!(!p.tick(now + DELAY));
        assert!(p.tick(now + DELAY + DELAY / 2));
        assert_eq!(p.shown, Some(target(1)));
    }

    #[test]
    fn leaving_window_from_a_card_starts_one_fade() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        let start = now + DELAY;
        assert!(p.tick(start));
        p.enter_card(target(1), true, start);
        p.leave_window(start);
        p.leave_window(start + LINGER / 2);
        assert!(!p.inside);
        assert!(p.tick(start + LINGER + FADE));
        assert_eq!(p.shown, None);
    }

    #[test]
    fn crossing_gap_keeps_target_and_late_events_cannot_hide_new_card() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        let t = now + DELAY;
        p.tick(t);
        p.hover(target(1), false, t);
        p.hover(target(2), true, t);
        p.enter_card(target(1), false, t);
        p.hover(target(2), false, t);
        p.enter_card(target(2), true, t + LINGER / 2);
        assert!(!p.tick(t + LINGER + FADE));
        assert_eq!(p.shown, Some(target(2)));
        let end = t + LINGER + FADE;
        p.enter_card(target(2), false, end);
        assert_eq!(p.opacity(end + LINGER), 1.);
        assert!((p.opacity(end + LINGER + FADE / 2) - 0.5).abs() < 0.001);
        assert!(p.tick(end + LINGER + FADE));
        assert_eq!(p.shown, None);
    }
    #[test]
    fn outgoing_card_cannot_be_reactivated_by_a_late_pointer_event() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        let t = now + DELAY;
        p.tick(t);
        p.hover(target(1), false, t);
        assert!(p.interactive(target(1), t + LINGER / 2));
        let fade = t + LINGER;
        assert!(!p.interactive(target(1), fade));
        p.enter_card(target(1), true, fade + FADE / 2);
        assert!(!p.inside);
        assert!(p.tick(fade + FADE));
        assert!(p.shown.is_none());
    }

    #[test]
    fn crossing_during_fade_preserves_pixels_and_starts_a_fresh_dwell() {
        let now = Instant::now();
        for next in [target(1), target(2), Target { activity: Some(Uuid::nil()), ..target(2) }] {
            let mut p = Preview::default();
            let old = Target { activity: next.activity, ..target(1) };
            p.hover(old, true, now);
            let at = now + DELAY;
            assert!(p.tick(at));
            p.hover(old, false, at);
            let halfway = at + LINGER + FADE / 2;
            p.hover(next, true, halfway);
            p.hover(next, true, halfway + FADE / 4);
            p.layout_hover(next, true, halfway + FADE / 4);
            assert_eq!(p.shown, Some(old));
            assert!(!p.interactive(old, halfway));
            assert!((p.opacity(halfway) - 0.5).abs() < 0.001);
            assert!(p.tick(at + LINGER + FADE));
            assert!(p.shown.is_none());
            assert!(!p.tick(halfway + DELAY - Duration::from_millis(1)));
            assert!(p.tick(halfway + DELAY));
            assert_eq!(p.shown, Some(next));
            assert!(p.interactive(next, halfway + DELAY));
            assert_eq!(p.opacity(halfway + DELAY), 1.);
        }
    }

    #[test]
    fn losing_the_outgoing_row_does_not_cancel_or_restart_a_different_dwell() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        let at = now + DELAY;
        p.tick(at);
        p.hover(target(1), false, at);
        let fade = at + LINGER;
        p.hover(target(2), true, fade);
        p.remove_target(target(1));
        assert!(p.shown.is_none() && p.leaving.is_none());
        assert!(!p.tick(fade + DELAY - Duration::from_millis(1)));
        assert!(p.tick(fade + DELAY));
        p.remove_target(target(1));
        assert!(p.interactive(target(2), fade + DELAY));
        p.hover(target(2), false, fade + DELAY);
        p.hover(target(2), true, fade + DELAY + LINGER);
        p.remove_target(target(2));
        assert!(p.shown.is_none() && p.waiting.is_none());
    }

    #[test]
    fn a_layout_change_or_a_press_can_cancel_the_next_dwell_during_fade() {
        let now = Instant::now();
        for press in [false, true] {
            let mut p = Preview::default();
            p.hover(target(1), true, now);
            let at = now + DELAY;
            p.tick(at);
            p.hover(target(1), false, at);
            let fade = at + LINGER;
            p.hover(target(2), true, fade);
            if press {
                assert!(p.interrupt_strip());
            } else {
                p.layout_hover(target(3), true, fade);
                assert_eq!(p.shown, Some(target(1)));
                assert!(p.tick(fade + FADE));
            }
            assert!(!p.tick(fade + DELAY));
            assert!(p.shown.is_none() && p.waiting.is_none());
        }
    }

    #[test]
    fn late_frame_cannot_transfer_fade_to_a_new_preview() {
        let now = Instant::now();
        let mut p = Preview::default();
        p.hover(target(1), true, now);
        let at = now + DELAY;
        p.tick(at);
        p.hover(target(1), false, at);
        p.hover(target(2), true, at + LINGER);
        p.hover(target(3), true, at + LINGER + FADE / 2);
        let resumed = at + LINGER + FADE + DELAY;
        assert!(p.tick(resumed));
        assert_eq!(p.shown, Some(target(3)));
        assert_eq!(p.opacity(resumed), 1.);
        assert!(p.interactive(target(3), resumed));
        assert!(!p.tick(resumed + DELAY));
    }

    #[test]
    fn a_duplicate_exit_does_not_extend_linger() {
        let mut p = Preview::default();
        let now = Instant::now();
        p.hover(target(1), true, now);
        let t = now + DELAY;
        p.tick(t);
        p.enter_card(target(1), true, t);
        p.enter_card(target(1), false, t);
        p.enter_card(target(1), false, t + LINGER / 2);
        assert!(p.tick(t + LINGER + FADE));
        assert!(p.shown.is_none());
    }

    #[test]
    fn clipped_labels_keep_joined_emoji_and_combining_marks_intact() {
        let text = "中👩‍💻é file";
        assert_eq!(clipped_prefix(text, |i| i <= "中👩".len()), "中…");
        assert_eq!(clipped_prefix(text, |i| i <= "中👩‍💻e".len()), "中👩‍💻…");
        assert_eq!(clipped_prefix(text, |i| i <= "中👩‍💻é ".len()), "中👩‍💻é…");
        assert_eq!(clipped_prefix(text, |_| false), "…");
    }

    #[test]
    fn header_ellipsis_follows_the_title_or_directory_that_overflows() {
        let text = "Build artifacts D:/Fugue/clients";
        let split = "Build ".len();
        let title = "Build artifacts".len();
        let (shown, bold) = elide_header(text, title, split, text.len(), |i| i <= title - 2);
        assert_eq!(shown, "Build\nartifac…");
        assert_eq!(bold, shown.len());
        let (shown, bold) = elide_header(text, title, split, text.len(), |i| i <= title + 9);
        assert_eq!(shown, "Build\nartifacts D:/Fugue…");
        assert_eq!(&shown[..bold], "Build\nartifacts");
        let (shown, bold) = elide_header(text, title, title + 1, text.len(), |i| i <= title + 9);
        assert_eq!(shown, "Build artifacts\nD:/Fugue…");
        assert_eq!(&shown[..bold], "Build artifacts");
    }

    #[test]
    fn header_keeps_composed_characters_and_stops_at_the_second_explicit_line() {
        let text = "Go👩‍💻énow";
        let (shown, bold) = elide_header(text, text.len(), "Go👩".len(), text.len(), |i| {
            i <= "Go👩‍💻e".len()
        });
        assert_eq!(shown, "Go\n👩‍💻…");
        assert_eq!(bold, shown.len());
        let (shown, bold) = elide_header("Run\nQA\nlater", 3, 4, 6, |_| true);
        assert_eq!(shown, "Run\nQA…");
        assert_eq!(bold, 3);
    }

    #[test]
    fn pane_row_fits_short_status_and_protects_two_long_labels() {
        assert_eq!(PANE_FIXED, 48.);
        assert_eq!(STATUS_FIXED, 52.);
        // A 180 pt title and 36 pt status fit together on a 280 pt card.
        let room = 280. - STATUS_FIXED;
        assert!(room - status_limit(280., 180.).min(36.) >= 180.);
        assert_eq!(status_limit(280., 32.), 196.);
        assert_eq!(status_limit(280., 300.), 114.);
        assert_eq!(status_limit(201., 99.), 74.);
        assert_eq!(status_limit(40., 300.), 0.);
    }

    #[test]
    fn placement_tracks_the_work_area_instead_of_the_workspace_bottom() {
        let origin = gpui::point(px(234.), px(716.));
        let size = gpui::size(px(280.), px(130.));
        let viewport = gpui::size(px(1280.), px(800.));
        let floating = place_card(origin, size, [-80., -120., 1840., 940.]);
        assert_eq!(floating.origin, origin);
        assert!(crosses_window(floating, viewport));
        let flush = place_card(origin, size, [0., 0., 1280., 800.]);
        assert_eq!(flush.bottom(), px(792.));
        assert!(!crosses_window(flush, viewport));
        let compact = place_card(origin, gpui::size(px(218.), px(25.)), [-80., -120., 1840., 940.]);
        assert!(!crosses_window(compact, viewport));
    }

    #[test]
    fn a_right_hand_strip_can_project_onto_the_desktop_to_its_left() {
        let size = gpui::size(px(280.), px(94.));
        let row = gpui::Bounds::new(gpui::point(px(248.), px(50.)), gpui::size(px(220.), px(30.)));
        let (origin, _) = geometry(row, TabStyle::Right, 280.);
        let free = place_card(origin, size, [-710., -400., 600., 800.]);
        assert_eq!(free.origin, gpui::point(px(-36.), px(51.)));
        assert!(crosses_window(free, gpui::size(px(480.), px(800.))));
        let edge = place_card(origin, size, [0., 0., 600., 800.]);
        assert_eq!(edge.left(), px(8.));
        let top = place_card(gpui::point(px(440.), px(-100.)), size, [0., -80., 600., 800.]);
        assert_eq!(top.top(), px(-72.));
        assert_eq!(top.right(), px(592.));
    }

    #[test]
    fn placement_follows_strip_edge_and_caps_width() {
        let row = gpui::Bounds::new(
            gpui::point(px(400.), px(50.)),
            gpui::size(px(180.), px(30.)),
        );
        assert_eq!(
            geometry(row, TabStyle::Left, 60.),
            (gpui::point(px(584.), px(51.)), 178.)
        );
        assert_eq!(
            geometry(row, TabStyle::Right, 450.),
            (gpui::point(px(116.), px(51.)), 280.)
        );
        assert_eq!(
            geometry(row, TabStyle::Above, 220.),
            (gpui::point(px(380.), px(84.)), 220.)
        );
    }
    fn tasks(done: u32) -> TodoList {
        TodoList {
            done,
            total: 14,
            items: (0..15)
                .map(|i| TodoItem {
                    id: None,
                    text: format!("step {i}"),
                    active_text: Some("Running".into()),
                    since_ms: 0,
                    status: if i == 14 {
                        TodoStatus::Cancelled
                    } else if i < done {
                        TodoStatus::Completed
                    } else if i == done {
                        TodoStatus::InProgress
                    } else {
                        TodoStatus::Pending
                    },
                })
                .collect(),
            current: None,
            explanation: None,
            updated_ms: 0,
            source: TodoSource::CodexPlan,
            turn: 3,
            rev: 1,
        }
    }
    #[test]
    fn first_step_fills_at_least_a_round_cap_and_never_overflows() {
        let mut t = Todos::from(&tasks(0), 3).unwrap();
        t.total = 100;
        for (done, width) in [(0, 0.), (1, 3.), (25, 11.), (100, 44.), (101, 44.)] {
            t.done = done;
            assert_eq!(t.fill_width(), width);
        }
        t.total = 0;
        assert_eq!(t.fill_width(), 0.);
    }

    #[test]
    fn active_text_trims_whitespace_and_falls_back_to_the_original_task() {
        let mut list = tasks(0);
        list.items[0].active_text = Some(" \n  Working now\t ".into());
        assert_eq!(Todos::from(&list, 3).unwrap().items[0].1, "Working now");
        list.items[0].active_text = Some(" \n\u{3000}".into());
        assert_eq!(Todos::from(&list, 3).unwrap().items[0].1, "step 0");
    }

    #[test]
    fn long_plan_keeps_current_step_and_ignores_cancellations() {
        let t = Todos::from(&tasks(6), 4).unwrap();
        assert_eq!((t.skipped, t.items.len(), t.more), (5, 7, 2));
        assert_eq!(t.items[0].1, "step 5");
        assert_eq!(t.items[1], (TodoStatus::InProgress, "Running".to_owned()));
        let mut list = tasks(0);
        list.items.truncate(0);
        assert!(Todos::from(&list, 3).is_none());
    }
    #[test]
    fn completed_plan_expires_on_the_next_turn() {
        let list = tasks(14);
        assert!(Todos::from(&list, 3).unwrap().complete);
        assert!(Todos::from(&list, 4).is_none());
    }
}
