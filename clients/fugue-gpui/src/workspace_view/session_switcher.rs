//! Session picker shared by the tab strip popover and the sidebar palette.
use super::*;
use crate::language::search_key;
use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Target {
    Existing(Uuid),
    Create(String, Uuid),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum Button {
    Row(usize, Target),
    Footer {
        host: bool,
        owner: Uuid,
        rows: usize,
    },
}

impl Content {
    fn footer(&self, host: bool) -> Button {
        Button::Footer {
            host,
            owner: self.owner,
            rows: self.rows.len(),
        }
    }

    // A directory update can replace a pressed row or move the footer before
    // mouse-up. Once the target disappears, a later refresh must not rearm it.
    pub(super) fn validate_press(&self, pressed: &mut Option<Button>) {
        let valid = match pressed.as_ref() {
            Some(Button::Row(i, target)) => self.rows.get(*i).is_some_and(|r| r.target == *target),
            Some(button @ Button::Footer { host, .. }) => {
                (!host || self.hosts) && *button == self.footer(*host)
            }
            _ => true,
        };
        if !valid {
            *pressed = None;
        }
    }
}

#[derive(Clone)]
struct Row {
    target: Target,
    title: String,
    host: Option<String>,
    current: bool,
}

#[derive(Clone)]
pub(super) struct Content {
    query: String,
    owner: Uuid,
    rows: Vec<Row>,
    pub(super) selected: usize,
    pub(super) anchor: Option<(f32, f32)>,
    hosts: bool,
}

fn create_name(query: &str) -> Option<&str> {
    let name = query.trim();
    (!name.is_empty() && name.chars().count() <= 128 && !name.chars().any(char::is_control))
        .then_some(name)
}

fn rows<'a>(
    sessions: impl IntoIterator<Item = &'a SessionModel>,
    current: Uuid,
    query: &str,
    language: Language,
) -> Vec<Row> {
    let q = search_key(query.trim());
    let mut exact = false;
    let mut rows = Vec::new();
    for s in sessions {
        let host = s.remote_host_name.as_ref().filter(|s| !s.is_empty());
        if !q.is_empty() {
            let name = search_key(&s.name);
            exact |= name == q;
            if !name.contains(&q) && !host.is_some_and(|h| search_key(h).contains(&q)) {
                continue;
            }
        }
        rows.push(Row {
            target: Target::Existing(s.id),
            title: s.name.clone(),
            current: s.id == current,
            host: host.cloned(),
        });
    }
    if let Some(name) = create_name(query).filter(|_| !exact) {
        rows.push(Row {
            target: Target::Create(name.into(), current),
            title: language.text("Create “%@”").replace("%@", name),
            current: false,
            host: None,
        });
    }
    rows
}

// A fresh picker follows the active session, even if a host refresh
// reorders the directory. Once the user navigates, keep their row index.
fn selected_row(rows: &[Row], query: &str, selected: Option<usize>) -> usize {
    match selected {
        Some(i) => i.min(rows.len().saturating_sub(1)),
        None if query.is_empty() => rows.iter().position(|r| r.current).unwrap_or(0),
        None => 0,
    }
}

fn initial(sessions: &[SessionModel], current: Uuid, query: &str) -> usize {
    if query.is_empty() {
        sessions.iter().position(|s| s.id == current).unwrap_or(0)
    } else {
        0
    }
}

// The popover attaches after SwiftUI's negative trailing padding, while
// the button hit target and hover tint include the entire capsule.
pub(super) const TITLE_OVERLAP: f32 = 6.;

fn popover_anchor(x: f32, bottom: f32) -> (f32, f32) {
    ((x - TITLE_OVERLAP / 2.).floor().max(104.), bottom + 13.)
}

// GPUI's hitboxes are rectangular. Return just the four transparent
// corners of the title capsule, in device-pixel rows. The native caption,
// client press fallback, hover fill and shortcut tip all see the same cut.
fn caption_corners(b: gpui::Bounds<Pixels>, scale: f32, mut add: impl FnMut(gpui::Bounds<Pixels>)) {
    let left = f32::from(b.left()) * scale;
    let right = f32::from(b.right()) * scale;
    let top = f32::from(b.top()) * scale;
    let bottom = f32::from(b.bottom()) * scale;
    let radius = ((bottom - top).min(right - left)) * 0.5;
    if radius <= 0. {
        return;
    }
    let center = (top + bottom) * 0.5;
    for y in top.ceil() as i32..=bottom.floor() as i32 {
        let y = y as f32;
        let inset = radius - (radius * radius - (y - center).powi(2)).max(0.).sqrt();
        let mut span = |begin: f32, end: f32| {
            if end < begin {
                return;
            }
            // Half a pixel on either side avoids floating-point boundary
            // ambiguity when Windows converts the mouse position to points.
            add(gpui::Bounds::new(
                gpui::point(px((begin - 0.5) / scale), px((y - 0.5) / scale)),
                gpui::size(px((end - begin + 1.) / scale), px(1. / scale)),
            ));
        };
        span(left.ceil(), (left + inset).ceil() - 1.);
        span((right - inset).floor() + 1., right.floor());
    }
}

impl FugueWorkspace {
    pub(super) fn session_title_region(&self, cx: &Context<Self>) -> impl IntoElement {
        let owner = cx.weak_entity();
        let current = self.active_session;
        let shown = match self.overlay {
            ActiveOverlay::SessionSwitcher { anchor, .. } => anchor,
            _ => None,
        };
        gpui::canvas(
            |bounds, w, _| {
                let mut corners = Vec::new();
                caption_corners(bounds, w.scale_factor(), |rect| {
                    corners.push(w.insert_hitbox(rect, gpui::HitboxBehavior::BlockMouse));
                });
                corners
            },
            move |bounds, corners, w, cx| {
                let anchor = popover_anchor(bounds.center().x.into(), bounds.bottom().into());
                if shown.is_some_and(|old| old != anchor) {
                    w.defer(cx, move |_, cx| {
                        let _ = owner.update(cx, |v, cx| {
                            if v.active_session == current {
                                if let ActiveOverlay::SessionSwitcher {
                                    anchor: Some(point),
                                    pressed,
                                    ..
                                } = &mut v.overlay
                                {
                                    if *point != anchor {
                                        *point = anchor;
                                        *pressed = None;
                                        cx.notify();
                                    }
                                }
                            }
                        });
                    });
                }
                #[cfg(windows)]
                let mut ids = Vec::with_capacity(corners.len());
                for hit in corners {
                    #[cfg(windows)]
                    ids.push(hit.id);
                    w.insert_window_control_hitbox(gpui::WindowControlArea::Drag, hit);
                }
                #[cfg(windows)]
                w.on_mouse_event(move |event: &MouseDownEvent, phase, w, cx| {
                    if !phase.capture()
                        && event.button == MouseButton::Left
                        && bounds.contains(&event.position)
                        && ids.iter().any(|id| id.is_hovered(w))
                    {
                        crate::chrome::caption_mouse_down(event, w, cx);
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }

    pub(super) fn open_session_switcher(&mut self, window: &Window) {
        self.blur_find();
        self.filter_focused = false;
        self.dismiss_activity_panel();
        self.palette_return = None;
        self.ime_preedit = None;
        self.palette_query = Default::default();
        self.palette_query.focus("", false);
        self.palette_mouse = Some(window.mouse_position());
        let selected = initial(&self.sessions, self.active_session, "");
        self.menu_scroll.scroll_to_item(selected);
        let anchor = if self.prefs.tab_style.is_sidebar() {
            None
        } else {
            let (x, y) = self
                .close_anchors
                .position(CloseScope::Session(self.active_session))
                .unwrap_or((
                    if self.prefs.pane_style == PaneStyle::Compact { 134. } else { 139. },
                    if self.prefs.pane_style == PaneStyle::Compact {
                        37.
                    } else {
                        40.
                    },
                ));
            Some(popover_anchor(x, y))
        };
        self.overlay = ActiveOverlay::SessionSwitcher {
            query: String::new(),
            pressed: None,
            selected: None,
            anchor,
        };
    }

    pub(super) fn query_changed(&mut self) {
        // A text commit and mouse-up can both precede the next paint.
        // A row from the previous query must not remain armed until then.
        self.palette_transition.cancel_press();
        let index = match &mut self.overlay {
            ActiveOverlay::Choices(c) => {
                c.edit();
                0
            }
            ActiveOverlay::Find { query, pane } => {
                find::cancel_result_press(&mut self.chrome_press, *pane);
                if let Some(bar) = self.find_bars.get_mut(pane) {
                    bar.set_query(query);
                }
                return;
            }
            ActiveOverlay::SessionSwitcher {
                query,
                selected,
                pressed,
                ..
            } => {
                *pressed = None;
                *selected = None;
                // Discard queued end jumps and stale row bounds on a new query.
                self.menu_scroll = gpui::ScrollHandle::new();
                initial(&self.sessions, self.active_session, query)
            }
            ActiveOverlay::Value { selected, .. } => {
                *selected = 0;
                self.menu_scroll = value_page::reset_scroll();
                return;
            }
            ActiveOverlay::Relay(relay_ui::Page { selected, .. })
            | ActiveOverlay::CommandPalette { selected, .. } => {
                *selected = 0;
                // GPUI resolves a top jump against the previous viewport before
                // laying out the new list. A query can arrive in the very frame
                // that opens Relay, when the viewport still starts at (0, 0).
                // Start both lists at their own origin without a queued jump.
                self.menu_scroll = gpui::ScrollHandle::new();
                return;
            }
            _ => return,
        };
        self.menu_scroll.scroll_to_item(index);
    }

    pub(super) fn switcher_content(
        &self,
        query: &str,
        selected: Option<usize>,
        anchor: Option<(f32, f32)>,
        cx: &gpui::App,
    ) -> Content {
        let rows = rows(
            self.open_sessions(cx),
            self.active_session,
            query,
            self.prefs.language,
        );
        Content {
            query: query.into(),
            owner: self.active_session,
            selected: selected_row(&rows, query, selected),
            rows,
            anchor,
            hosts: !self.remote_hosts.is_empty(),
        }
    }

    fn choose_session(
        &mut self,
        index: usize,
        target: Target,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::SessionSwitcher { query, .. } = &self.overlay else {
            return;
        };
        // A host refresh may have replaced the row between pressing and releasing the mouse.
        if !rows(
            self.open_sessions(cx),
            self.active_session,
            query,
            self.prefs.language,
        )
        .get(index)
        .is_some_and(|r| r.target == target)
        {
            return;
        }
        match target {
            Target::Existing(id) => self.visit_destination(id, None, window, cx),
            Target::Create(name, _) => {
                self.overlay = ActiveOverlay::None;
                self.hovered_tab = None;
                self.start_local_session(Some(name), false);
            }
        }
        cx.notify();
    }

    pub(super) fn switcher_key(&mut self, key: &str, window: &mut Window, cx: &mut Context<Self>) {
        let ActiveOverlay::SessionSwitcher {
            query,
            selected,
            anchor,
            ..
        } = &self.overlay
        else {
            return;
        };
        let rows = rows(
            self.open_sessions(cx),
            self.active_session,
            query,
            self.prefs.language,
        );
        if rows.is_empty() {
            return;
        }
        let i = selected_row(&rows, query, *selected);
        match key {
            "up" | "down" => {
                let ActiveOverlay::SessionSwitcher { selected, .. } = &mut self.overlay else {
                    return;
                };
                let next = if key == "up" {
                    (i + rows.len() - 1) % rows.len()
                } else {
                    (i + 1) % rows.len()
                };
                *selected = Some(next);
                self.menu_scroll.scroll_to_item(next);
                self.palette_mouse = Some(window.mouse_position());
                cx.notify();
            }
            "enter" => self.choose_session(i, rows[i].target.clone(), window, cx),
            _ if anchor.is_some() => {
                if let Some(i) = key
                    .strip_prefix("ctrl-")
                    .and_then(|s| s.parse::<usize>().ok())
                    .filter(|i| (1..=9).contains(i))
                    .map(|i| i - 1)
                    .filter(|&i| {
                        rows.get(i)
                            .is_some_and(|r| matches!(r.target, Target::Existing(_)))
                    })
                {
                    self.choose_session(i, rows[i].target.clone(), window, cx);
                }
            }
            _ => {}
        }
    }
}

// Shorten the middle of labels, preserving both ends of similarly named hosts.
// Measure shaped graphemes rather than cutting a path in the middle of a glyph.
fn label(text: String, color: Hsla, size: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, cx| {
            let shape = |s: &str| {
                window.text_system().shape_line(
                    s.to_owned().into(),
                    px(size),
                    &[gpui::TextRun {
                        len: s.len(),
                        font: window.text_style().font(),
                        color,
                        background_color: None,
                        underline: None,
                        strikethrough: None,
                    }],
                    None,
                )
            };
            let mut line = shape(&text);
            if line.width > bounds.size.width {
                let units = text.graphemes(true).collect::<Vec<_>>();
                let (mut low, mut high) = (0, units.len());
                line = shape("…");
                while low + 1 < high {
                    let mid = (low + high) / 2;
                    let s = format!(
                        "{}…{}",
                        units[..mid.div_ceil(2)].concat(),
                        units[units.len() - mid / 2..].concat()
                    );
                    let candidate = shape(&s);
                    if candidate.width <= bounds.size.width {
                        low = mid;
                        line = candidate;
                    } else {
                        high = mid;
                    }
                }
            }
            let _ = line.paint(bounds.origin, bounds.size.height, window, cx);
        },
    )
    .size_full()
}

fn switcher_check(color: Hsla) -> impl IntoElement {
    crate::chrome::toolbar::sized_glyph("switcher-check", color, true, 14.)
}

pub(super) fn tick(color: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.65));
            let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
            path.move_to(p(2., 7.));
            path.line_to(p(6., 11.));
            path.line_to(p(12., 2.));
            if let Ok(path) = path.build() {
                w.paint_path(path, color);
            }
        },
    )
    .size(px(14.))
    .flex_shrink_0()
}

pub(super) fn tip(bg: Hsla, border: Hsla, left: f32) -> impl IntoElement {
    popover_tip(bg, border, left, 0.)
}

fn popover_tip(bg: Hsla, border: Hsla, left: f32, rise: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            for stroke in [false, true] {
                let mut path = if stroke {
                    gpui::PathBuilder::stroke(px(1.))
                } else {
                    gpui::PathBuilder::fill()
                };
                let p = |x, y| bounds.origin + gpui::point(px(x), px(y * (11. + rise) / 11.));
                path.move_to(p(0., 11.));
                path.curve_to(p(6., 8.), p(3., 11.));
                path.line_to(p(11., 3.));
                path.curve_to(p(17., 3.), p(14., 0.));
                path.line_to(p(22., 8.));
                path.curve_to(p(28., 11.), p(25., 11.));
                if !stroke {
                    path.close();
                }
                if let Ok(path) = path.build() {
                    w.paint_path(path, if stroke { border } else { bg });
                }
            }
        },
    )
    .absolute()
    .w(px(28.))
    .h(px(12. + rise))
    .top(px(-10. - rise))
    .left(px(left))
}

impl FugueWorkspace {
    pub(super) fn cancel_switcher_press(&mut self) -> bool {
        if let ActiveOverlay::SessionSwitcher { pressed, .. } = &mut self.overlay {
            if pressed.take().is_some() {
                self.palette_transition.cancel_press();
                return true;
            }
        }
        false
    }

    fn switcher_button(
        &self,
        element: gpui::Stateful<gpui::Div>,
        button: Button,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let held = self.palette_transition.capture_live() && matches!(&self.overlay,
            ActiveOverlay::SessionSwitcher { pressed: Some(p), .. } if p == &button);
        let start = button.clone();
        let outside = button.clone();
        element
            .when(held, |d| d.hover(|h| h.opacity(0.6)))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, _, w, cx| {
                    if let ActiveOverlay::SessionSwitcher { pressed, .. } = &mut v.overlay {
                        v.palette_transition.begin_press(None, w, cx);
                        *pressed = Some(start.clone());
                        cx.stop_propagation();
                        cx.notify();
                    }
                }),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(move |v, _, _, cx| {
                    if let ActiveOverlay::SessionSwitcher { pressed, .. } = &mut v.overlay {
                        if pressed.as_ref() == Some(&outside) {
                            *pressed = None;
                            v.palette_transition.cancel_press();
                            cx.notify();
                        }
                    }
                }),
            )
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(move |v, _, w, cx| {
                    let ActiveOverlay::SessionSwitcher { pressed, .. } = &mut v.overlay else {
                        return;
                    };
                    if pressed.as_ref() != Some(&button) {
                        return;
                    }
                    *pressed = None;
                    let live = v.palette_transition.capture_live();
                    v.palette_transition.cancel_press();
                    cx.stop_propagation();
                    if !live {
                        cx.notify();
                        return;
                    }
                    match &button {
                        Button::Row(index, target) => {
                            v.choose_session(*index, target.clone(), w, cx)
                        }
                        Button::Footer { host, .. } => {
                            // The directory may change after the last paint and before mouse-up.
                            let ActiveOverlay::SessionSwitcher {
                                query,
                                selected,
                                anchor,
                                ..
                            } = &v.overlay
                            else {
                                return;
                            };
                            let page = v.switcher_content(query, *selected, *anchor, cx);
                            if page.footer(*host) != button || (*host && !page.hosts) {
                                return;
                            }
                            let command = if *host {
                                AppCommand::NewSessionOnHost
                            } else {
                                AppCommand::NewSession
                            };
                            v.execute_command(command, w, cx);
                        }
                    }
                    cx.notify();
                }),
            )
    }

    fn switcher_action(
        &self,
        host: bool,
        content: &Content,
        live: bool,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let popover = content.anchor.is_some();
        let (cmd, title, shortcut) = if host {
            (
                AppCommand::NewSessionOnHost,
                "New Session on Host…",
                "Ctrl+Alt+Shift+N",
            )
        } else {
            (AppCommand::NewSession, "New Session", "Ctrl+Shift+N")
        };
        let mut key = self.prefs.shortcuts.display(cmd, shortcut);
        if popover {
            key = key.replace("+Shift+", "⇧").replace("Shift+", "⇧");
        }
        let title = self.tr(title);
        div()
            .id(if host {
                "switcher-new-host"
            } else {
                "switcher-new"
            })
            .w_full()
            .flex()
            .items_center()
            .px(px(10.))
            .min_h(px(28.))
            .flex_shrink_0()
            .text_color(theme.foreground)
            .when(live, |d| self.switcher_button(d, content.footer(host), cx))
            .when(popover || host, |d| {
                d.child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .w(px(14.))
                        .mr(px(8.))
                        .flex_shrink_0()
                        .child(if host {
                            symbol("globe", theme.foreground).into_any_element()
                        } else {
                            crate::chrome::toolbar::glyph("switcher-new", theme.foreground, true)
                                .into_any_element()
                        }),
                )
            })
            .child(
                div()
                    .min_w_0()
                    .flex_1()
                    .line_height(px(16.))
                    .when(host && popover, |d| d.text_size(px(12.)))
                    .child(title),
            )
            .when(!key.is_empty(), |d| {
                d.child(
                    div()
                        .ml(px(4.))
                        .max_w(px(if popover { 76. } else { 125. }))
                        .flex_shrink_0()
                        .truncate()
                        .text_size(px(if host && popover { 10.5 } else { 12. }))
                        .text_color(theme.tertiary)
                        .child(key),
                )
            })
    }

    fn switcher_row(
        &self,
        row: &Row,
        index: usize,
        selected: bool,
        popover: bool,
        live: bool,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.palette_colors();
        let ink = if selected {
            t.accent_on_solid
        } else {
            t.foreground
        };
        let hint = if selected {
            Hsla { a: 0.85, ..ink }
        } else {
            t.tertiary
        };
        let create = matches!(row.target, Target::Create(..));
        let key = if create {
            "↩".into()
        } else if popover && index < 9 {
            format!("Ctrl+{}", index + 1)
        } else {
            String::new()
        };
        let measure = |text: &str, size: f32, weight| {
            let mut font = window.text_style().font();
            font.weight = weight;
            let run = gpui::TextRun {
                len: text.len(),
                font,
                color: ink,
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            let line =
                window
                    .text_system()
                    .shape_line(text.to_owned().into(), px(size), &[run], None);
            f32::from(line.width).ceil()
        };
        let target = row.target.clone();
        let identity = match &target {
            Target::Existing(id) => format!("switch-session-{id}"),
            Target::Create(name, _) => format!("switch-create-{name}"),
        };
        div()
            .id(SharedString::from(identity))
            .flex()
            .w_full()
            .items_center()
            .h(px(28.))
            .flex_shrink_0()
            .px(px(10.))
            .rounded(px(8.))
            .when(selected, |d| d.bg(t.accent_solid))
            .when(live, |d| {
                d.on_mouse_move(
                    cx.listener(move |this, e, _, cx| this.hover_palette_row(index, e, cx)),
                )
                .map(|d| self.switcher_button(d, Button::Row(index, target), cx))
            })
            .when(popover, |d| {
                d.child(
                    div()
                        .w(px(14.))
                        .mr(px(8.))
                        .flex_shrink_0()
                        .when(row.current, |d| d.child(switcher_check(ink))),
                )
            })
            .child(
                div()
                    // The badge belongs next to the name. Only the space
                    // after it expands to push the shortcut to the edge.
                    .map(|d| {
                        if row.host.is_some() {
                            d.w(px(measure(&row.title, 13., FontWeight::NORMAL)))
                        } else {
                            d.flex_1()
                        }
                    })
                    .min_w_0()
                    .h(px(20.))
                    .overflow_hidden()
                    .relative()
                    .top(px(1.))
                    .child(label(row.title.clone(), ink, 13.)),
            )
            .when_some(row.host.clone(), |d, h| {
                let width = (measure(&h, 10., FontWeight::MEDIUM) + 10.).min(if popover {
                    54.
                } else {
                    112.
                });
                d.child(
                    div()
                        .flex_shrink_0()
                        .w(px(width))
                        .h(px(15.))
                        .ml(px(8.))
                        .px(px(5.))
                        .rounded_full()
                        .bg(Hsla { a: 0.1, ..ink })
                        .overflow_hidden()
                        .font_weight(FontWeight::MEDIUM)
                        .child(label(h, hint, 10.)),
                )
                .child(div().flex_1().min_w_0())
            })
            .when(!key.is_empty(), |d| {
                d.child(
                    div()
                        .ml(px(5.))
                        .flex_shrink_0()
                        .text_size(px(12.))
                        .text_color(hint)
                        .child(key),
                )
            })
            .when(!popover && row.current, |d| {
                d.child(div().ml(px(8.)).child(switcher_check(ink)))
            })
    }

    pub(super) fn render_session_switcher(
        &self,
        content: &Content,
        live: bool,
        alpha: f32,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let height = f32::from(window.viewport_size().height);
        let t = self.theme();
        let popover = content.anchor.is_some();
        // The sidebar sheet appears immediately. Only its backdrop fades.
        if !live && !popover {
            return gpui::Empty.into_any_element();
        }
        let top = content.anchor.map_or(92., |(_, y)| y);
        let surface = if popover {
            t.raised_surface
        } else {
            t.palette_surface()
        };
        let border = hsla(0., 0., 1., if t.dark { 0.14 } else { 0.54 });
        let radius = if popover { 20. } else { 14. };
        let input = t.palette_input();
        let visible_height =
            (height - top - if content.hosts { 144. } else { 91. }).clamp(36., 340.);
        let panel = div()
            .relative()
            .w(px(if popover { 194. } else { 330. }))
            .max_h_full()
            .rounded(px(radius))
            .bg(surface)
            .flex()
            .flex_col()
            .text_size(px(13.))
            .when(popover, |d| {
                d.shadow(vec![gpui::BoxShadow {
                    color: hsla(0., 0., 0., 0.035),
                    offset: gpui::point(px(0.), px(1.)),
                    blur_radius: px(9.),
                    spread_radius: px(0.),
                }])
            })
            .when(!popover, |d| {
                d.shadow(t.command_palette_shadow())
                    .child(self.palette_material.layer(t, radius))
                    .child(palette_results::palette_rim(t.dark))
            })
            .when(popover, |d| {
                d.child(
                    div()
                        .absolute()
                        .inset_0()
                        .rounded(px(radius))
                        .border_1()
                        .border_color(border),
                )
                .child(popover_tip(surface, border, 83., 2.))
            })
            .when(live, |d| {
                Self::track_query_drag(Self::transient_panel(d, cx), cx)
            })
            .child(
                div()
                    .mx(px(6.))
                    .mt(px(6.))
                    .mb(px(4.))
                    .h(px(30.))
                    .flex_shrink_0()
                    .rounded(px(9.))
                    .bg(input)
                    .flex()
                    .items_center()
                    .px(px(10.))
                    .gap(px(8.))
                    .when(live, |d| {
                        d.cursor_text().on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|this, e: &MouseDownEvent, _, cx| {
                                if let ActiveOverlay::SessionSwitcher { query, .. } = &this.overlay
                                {
                                    this.palette_query.down(query, e);
                                    cx.stop_propagation();
                                    cx.notify();
                                }
                            }),
                        )
                    })
                    .child(
                        div()
                            .w(px(15.))
                            .flex_shrink_0()
                            .flex()
                            .justify_center()
                            .child(crate::chrome::toolbar::glyph(
                                "switcher-search",
                                t.foreground,
                                true,
                            )),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .h(px(20.))
                            .relative()
                            .top(px(1.))
                            .overflow_hidden()
                            .child(self.palette_query.session_field(
                                &content.query,
                                self.tr("Filter or create..."),
                                live && self.window_active,
                                t,
                            )),
                    ),
            )
            .child(
                div()
                    .id("session-list")
                    // Keep the top and bottom gutters fixed while rows scroll underneath.
                    .max_h(px(visible_height - 8.))
                    .px(px(6.))
                    .my(px(4.))
                    .flex()
                    .flex_col()
                    .map(|d| self.palette_transition.list(d, live, 1.))
                    .children(content.rows.iter().enumerate().map(|(i, row)| {
                        self.switcher_row(row, i, i == content.selected, popover, live, window, cx)
                    })),
            )
            .child(
                div()
                    .h(px(1.))
                    .flex_shrink_0()
                    .when(popover, |d| d.mx(px(12.)))
                    .bg(t.fg_alpha(0.12)),
            )
            .child(
                div()
                    .px(px(6.))
                    .py(px(4.))
                    .flex_shrink_0()
                    .flex()
                    .flex_col()
                    .child(self.switcher_action(false, content, live, cx))
                    .when(content.hosts, |d| {
                        d.child(self.switcher_action(true, content, live, cx))
                    }),
            );
        div()
            .id("switcher-backdrop")
            .absolute()
            .inset_0()
            .flex()
            .items_start()
            .pt(px(top))
            .when_some(content.anchor, |d, (x, _)| d.pl(px(x - 97.)))
            .when(!popover, |d| d.justify_center())
            .when(live && popover, |d| d.occlude())
            .when(live, |d| Self::track_query_drag(d, cx))
            .child(panel)
            .when(popover, |d| d.opacity(alpha))
            .into_any_element()
    }
}

pub(super) fn create_on_server(
    client: &FugueClient,
    name: &str,
    cwd: &str,
) -> anyhow::Result<SessionSnapshot> {
    client.create_session(Some(name), Some(cwd), 100, 30)
}

#[cfg(all(test, windows))]
pub(crate) fn probe_named_session(client: &Arc<FugueClient>) -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let label = "Build 构建";
    let cwd = dir.path().to_string_lossy();
    let snap = create_on_server(client, label, &cwd)?;
    let mut session = SessionModel::from_server_snapshot(&snap, client.clone())?;
    assert_eq!(session.name, label);
    assert_eq!(std::path::Path::new(&session.cwd), dir.path());
    let server = client.fetch_state()?;
    let remote = server
        .sessions
        .iter()
        .find(|s| s.session_id == snap.session_id)
        .unwrap();
    assert_eq!(remote.label, label);
    assert_eq!(std::path::Path::new(&remote.cwd), dir.path());
    session.detach_all();
    client.destroy_session(&snap.session_id);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn session(name: &str, host: Option<&str>) -> SessionModel {
        SessionModel {
            id: Uuid::new_v4(),
            server_session_id: None,
            name: name.into(),
            cwd: String::new(),
            tabs: vec![],
            selected_tab: Uuid::nil(),
            collapsed: false,
            remote_host_id: None,
            remote_host_name: host.map(str::to_string),
            client: None,
            panes: HashMap::new(),
        }
    }

    #[test]
    fn caption_hit_is_the_complement_of_the_title_capsule_at_each_dpi() {
        for scale in [1., 1.25, 1.5, 2.] {
            for (x, y, width) in [(85., 6., 108.), (81., 3., 106.), (85., 6., 157.), (81., 3., 155.)] {
                let b =
                    gpui::Bounds::new(gpui::point(px(x), px(y)), gpui::size(px(width), px(34.)));
                let mut rects = Vec::new();
                caption_corners(b, scale, |rect| rects.push(rect));
                for py in (y * scale).ceil() as i32..=((y + 34.) * scale).floor() as i32 {
                    for dx in 0..=(17. * scale).ceil() as i32 {
                        for px_x in [
                            (x * scale).ceil() as i32 + dx,
                            ((x + width) * scale).floor() as i32 - dx,
                        ] {
                            let p = gpui::point(px(px_x as f32 / scale), px(py as f32 / scale));
                            // Compare squared distances in exact quarter-pixel
                            // units, including samples right on the circular edge.
                            let unit = (scale * 4.) as i32;
                            let left = (x as i32 + 17) * unit;
                            let right = (x as i32 + width as i32 - 17) * unit;
                            let rx = px_x * 4 - (px_x * 4).clamp(left, right);
                            let ry = py * 4 - (y as i32 + 17) * unit;
                            assert_eq!(
                                rects.iter().any(|r| r.contains(&p)),
                                rx * rx + ry * ry > (17 * unit).pow(2),
                                "{scale} {p:?}"
                            );
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn popover_arrow_follows_title_and_compact_height() {
        assert_eq!(popover_anchor(100.5, 40.), (104., 53.));
        assert_eq!(popover_anchor(139., 40.), (136., 53.));
        assert_eq!(popover_anchor(134., 37.), (131., 50.));
        assert_eq!(popover_anchor(163.5, 40.), (160., 53.));
    }

    #[test]
    fn refresh_cancels_displaced_buttons_even_if_the_original_row_returns() {
        let sessions = [session("Editor", None), session("Build", Some("Studio"))];
        let mut page = Content {
            query: "".into(),
            owner: sessions[0].id,
            rows: rows(&sessions, sessions[0].id, "", Language::English),
            selected: 0,
            anchor: None,
            hosts: true,
        };
        let mut pressed = Some(Button::Row(1, Target::Existing(sessions[1].id)));
        page.validate_press(&mut pressed);
        assert!(pressed.is_some());
        page.rows.swap(0, 1);
        page.validate_press(&mut pressed);
        page.rows.swap(0, 1);
        page.validate_press(&mut pressed);
        assert!(pressed.is_none());
        pressed = Some(Button::Row(0, Target::Create("Editor".into(), page.owner)));
        page.validate_press(&mut pressed);
        assert!(pressed.is_none());
        pressed = Some(page.footer(true));
        page.hosts = false;
        page.validate_press(&mut pressed);
        assert!(pressed.is_none());
        pressed = Some(page.footer(false));
        page.validate_press(&mut pressed);
        assert_eq!(pressed, Some(page.footer(false)));
        let last = page.rows.pop().unwrap();
        page.validate_press(&mut pressed);
        page.rows.push(last);
        page.validate_press(&mut pressed);
        assert!(pressed.is_none());
    }

    #[test]
    fn creation_buttons_do_not_follow_a_change_of_active_session() {
        let sessions = [session("Editor", None), session("Build", Some("Studio"))];
        let page = |owner| Content {
            query: "other".into(),
            owner,
            rows: rows(&sessions, owner, "other", Language::English),
            selected: 0,
            anchor: None,
            hosts: true,
        };
        let before = page(sessions[0].id);
        let after = page(sessions[1].id);
        for button in [
            before.footer(true),
            before.footer(false),
            Button::Row(0, before.rows[0].target.clone()),
        ] {
            let mut held = Some(button);
            before.validate_press(&mut held);
            assert!(held.is_some());
            after.validate_press(&mut held);
            assert!(held.is_none());
        }
    }

    #[test]
    fn name_limits_use_unicode_scalars_and_reject_controls() {
        assert_eq!(create_name(" \t 标题 \r\n"), Some("标题"));
        for invalid in [" ", "a\nb", "a\tB", "a\u{80}b"] {
            assert!(create_name(invalid).is_none());
        }
        assert!(create_name(&"🧑".repeat(128)).is_some());
        assert!(create_name(&"a\u{301}".repeat(65)).is_none());
    }

    #[test]
    fn normalized_search_keeps_typed_text_and_distinct_accents() {
        let sessions = [session("Café", Some("Zu\u{308}rich"))];
        let current = sessions[0].id;
        let find = |q| rows(&sessions, current, q, Language::English);
        let hits = find("  CAFE\u{301} ");
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].target, Target::Existing(current));
        assert_eq!(hits[0].title, "Café");
        for query in ["ZÜR", "Zu\u{308}r"] {
            let hits = find(query);
            assert_eq!(hits[0].target, Target::Existing(current));
            assert_eq!(hits[0].host.as_deref(), Some("Zu\u{308}rich"));
            assert_eq!(hits[1].target, Target::Create(query.into(), current));
        }
        assert_eq!(
            find("Cafe")[0].target,
            Target::Create("Cafe".into(), current)
        );
    }

    #[test]
    fn default_selection_follows_current_until_user_moves() {
        let sessions = [session("Lab 1", None), session("Lab 2", None)];
        let current = sessions[0].id;
        let hits = rows(sessions.iter().rev(), current, "", Language::English);
        assert_eq!(selected_row(&hits, "", None), 1);
        assert_eq!(selected_row(&hits, "", Some(0)), 0);
        assert_eq!(selected_row(&hits, "lab", None), 0);
        assert_eq!(selected_row(&hits[..1], "", Some(1)), 0);
        assert_eq!(selected_row(&[], "", Some(1)), 0);
    }

    #[test]
    fn existing_and_new_rows_coexist_except_for_exact_names() {
        let s = [
            session("Alpha", None),
            session("Alpha Beta", Some("Studio")),
            session("Alpha", Some("Work")),
        ];
        let current = s[2].id;
        assert_eq!(initial(&s, current, ""), 2);
        assert_eq!(initial(&s, current, "alpha"), 0);
        let r = rows(&s, current, " AlPhA ", Language::English);
        assert_eq!(r.len(), 3);
        assert!(r[2].current && !r[0].current);
        assert_ne!(r[2].target, r[0].target);
        let r = rows(&s, current, "studio", Language::English);
        assert_eq!(r.len(), 2);
        assert_eq!(r[0].target, Target::Existing(s[1].id));
        assert_eq!(r[0].host.as_deref(), Some("Studio"));
        assert_eq!(r[1].title, "Create “studio”");
        let r = rows(&s, current, "  构建 ", Language::SimplifiedChinese);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].title, "创建“构建”");
        assert_eq!(r[0].target, Target::Create("构建".into(), current));
        assert!(rows(&s, current, &"k".repeat(129), Language::English).is_empty());
    }
}
