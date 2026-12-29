use super::*;
use std::sync::Weak;
use std::time::Instant;

pub(super) struct Drag {
    id: Uuid,
    owner: Weak<TerminalPane>,
    anchor: crate::terminal::SelectionAnchor,
    clicks: usize,
    point: Point<Pixels>,
    rectangle: bool,
    timer: Option<gpui::Task<()>>,
}

// Each visible TerminalView has a separate 360 ms copy timer. A mirror
// or replacement can reuse a pane ID without inheriting the animation.
pub(super) struct Shine {
    owner: Weak<TerminalPane>,
    started: Instant,
}

impl Shine {
    fn new(pane: &Arc<TerminalPane>, started: Instant) -> Self {
        Self { owner: Arc::downgrade(pane), started }
    }

    fn progress(&self, now: Instant) -> Option<f32> {
        let elapsed = now.saturating_duration_since(self.started);
        (elapsed < Duration::from_millis(360)).then(|| elapsed.as_secs_f32() / 0.36)
    }

    fn visible(&self, id: Uuid, session: &SessionModel, grid: TerminalCanvasMetrics) -> bool {
        session.active_tab().is_some_and(|tab| tab.presents_pane(id))
            && session.panes.get(&id).is_some_and(|pane| {
                self.owner.ptr_eq(&Arc::downgrade(pane)) && pane.selection_in_view(grid)
            })
    }
}

fn scroll_step(m: TerminalCanvasMetrics, y: f32) -> isize {
    let top = m.origin_y;
    let bottom = top + m.line_h * m.rows as f32;
    if m.line_h <= 0. || m.rows == 0 {
        return 0;
    }
    let speed = |d: f32| 1 + (d / m.line_h).min(7.) as isize;
    if y < top {
        speed(top - y)
    } else if y > bottom {
        -speed(y - bottom)
    } else {
        0
    }
}

impl FugueWorkspace {
    fn selection_target(&self) -> Option<Arc<TerminalPane>> {
        if !self.terminal_motion_allowed() || !matches!(self.overlay, ActiveOverlay::None) {
            return None;
        }
        let tab = self.active_session()?.active_tab()?;
        self.focused_pane().filter(|p| tab.presents_pane(p.id))
    }

    // Cancelling a gesture leaves its already-selected text on the terminal.
    // A click may have started a new gesture before the next focus render.
    pub(super) fn retain_local_drag(&mut self, next: Option<Uuid>) {
        if self.selection_drag.as_ref().is_some_and(|drag| Some(drag.id) != next) {
            self.selection_drag = None;
        }
        self.retain_link_press(next);
    }

    pub(super) fn begin_selection(
        &mut self,
        id: Uuid,
        cell_at: impl FnOnce(f32) -> (usize, usize),
        clicks: usize,
        rectangle: bool,
        point: Point<Pixels>,
    ) {
        let Some(pane) = self.selection_target().filter(|p| p.id == id) else {
            return;
        };
        self.copy_shine.remove(&id);
        let anchor = pane.start_selection(clicks, cell_at);
        let rectangle = rectangle && clicks == 1;
        self.selection_drag = Some(Drag {
            id,
            owner: Arc::downgrade(&pane),
            anchor,
            clicks,
            point,
            rectangle,
            timer: None,
        });
    }
    pub(super) fn drag_selection(&mut self, ev: &MouseMoveEvent, cx: &mut Context<Self>) -> bool {
        if ev.pressed_button != Some(MouseButton::Left) {
            self.retain_local_drag(None);
            self.reported_left = None;
            return false;
        }
        if let Some(press) = self.reported_left.as_mut() {
            if let Some(m) = self.pane_metrics.get(&press.id) {
                press.motion(
                    m.lock().unwrap().mouse_at(ev.position),
                    ev.modifiers,
                );
            }
            return true;
        }
        self.begin_link_drag(ev.position);
        let Some(d) = self.selection_drag.as_mut() else {
            return false;
        };
        d.rectangle = ev.modifiers.alt && d.clicks == 1;
        d.point = ev.position;
        self.extend_drag(false, cx);
        true
    }
    // Only the first event outside the pane and subsequent clock ticks may scroll.
    fn extend_drag(&mut self, tick: bool, cx: &mut Context<Self>) -> bool {
        self.cancel_interrupted_terminal();
        let pane = self.selection_target();
        let Some(d) = self.selection_drag.as_mut() else {
            return false;
        };
        let Some(p) = pane.filter(|p| d.owner.ptr_eq(&Arc::downgrade(p))) else {
            self.selection_drag = None;
            return false;
        };
        if !d.anchor.valid() {
            self.selection_drag = None;
            return false;
        }
        let Some(metrics) = self.pane_metrics.get(&d.id) else {
            self.selection_drag = None;
            return false;
        };
        let m = *metrics.lock().unwrap();
        let step = scroll_step(m, d.point.y.into());
        let scroll = if tick || d.timer.is_none() { step } else { 0 };
        if step == 0 {
            d.timer = None;
        } else if d.timer.is_none() && !tick {
            d.timer = Some(cx.spawn(async move |weak, cx| loop {
                cx.background_executor()
                    .timer(Duration::from_millis(40))
                    .await;
                if !weak
                    .update(cx, |v, cx| v.extend_drag(true, cx))
                    .unwrap_or(false)
                {
                    break;
                }
            }));
        }
        if !p.extend_selection_at(&d.anchor, m, d.point, d.clicks, d.rectangle, scroll) {
            self.selection_drag = None;
            return false;
        }
        cx.notify();
        step != 0
    }
    pub(super) fn end_selection(&mut self, ev: &MouseUpEvent, cx: &mut Context<Self>) {
        self.cancel_interrupted_terminal();
        let pos = ev.position;
        if let Some(press) = self.reported_left.take() {
            if let Some(m) = self.pane_metrics.get(&press.id) {
                press.release(
                    m.lock().unwrap().mouse_at(pos),
                    ev.modifiers,
                );
            }
            return;
        }
        self.clear_link_press();
        let Some(d) = self.selection_drag.take() else {
            return;
        };
        let Some(p) = self.selection_target().filter(|p| d.owner.ptr_eq(&Arc::downgrade(p))) else {
            return;
        };
        let Some(metrics) = self.pane_metrics.get(&d.id) else { return };
        let m = *metrics.lock().unwrap();
        if !p.extend_selection_at(&d.anchor, m, pos, d.clicks, d.rectangle, 0) {
            return;
        }
        if self.prefs.behavior.copy_on_selection {
            self.copy_from_pane(cx);
        }
        cx.notify();
    }
    pub(super) fn copy_from_pane(&mut self, cx: &mut Context<Self>) {
        let Some(p) = self.focused_pane() else { return };
        let Some(text) = p.selected_text() else {
            return;
        };
        if self.copy_animation_enabled() {
            self.copy_shine.insert(p.id, Shine::new(&p, Instant::now()));
        } else {
            self.copy_shine.clear();
        }
        cx.notify();
        self.copy_text(text, cx);
    }

    fn copy_animation_enabled(&self) -> bool {
        self.prefs.terminal_colors.copy_animation
            && self.prefs.motion != Motion::Off
            && !crate::config::reduce_motion()
    }

    // TerminalView relinquishes its presentation when another tab or a
    // zoomed sibling takes over. Hidden panes no longer call copy_progress.
    pub(super) fn reconcile_copy_shine(&mut self) {
        if self.copy_shine.is_empty() {
            return;
        }
        if !self.copy_animation_enabled() {
            self.copy_shine.clear();
            return;
        }
        let mut effects = std::mem::take(&mut self.copy_shine);
        let Some(session) = self.active_session() else { return };
        let now = Instant::now();
        effects.retain(|id, effect| {
            let Some(metrics) = self.pane_metrics.get(id) else { return false };
            let grid = *metrics.lock().unwrap();
            self.shine_progress(effect, now).is_some() && effect.visible(*id, session, grid)
        });
        self.copy_shine = effects;
    }

    fn shine_progress(&self, effect: &Shine, now: Instant) -> Option<f32> {
        #[cfg(feature = "visual-tests")]
        if let Some(t) = self.fixture_copy_progress {
            return Some(t);
        }
        effect.progress(now)
    }

    pub(super) fn copy_progress(&self, id: Uuid) -> Option<f32> {
        self.shine_progress(self.copy_shine.get(&id)?, Instant::now())
    }
    pub(super) fn selection_settings(&self, cx: &Context<Self>) -> impl IntoElement {
        let p = &self.prefs;
        let opt = p.terminal_colors;
        let th = self.selected_theme().terminal_ink(opt.display_p3);
        let t = self.theme();
        let fg = opt
            .selection_fg
            .resolve(th.selection_foreground, th.foreground, th.background);
        let bg = opt
            .selection_bg
            .resolve(th.selection, th.foreground, th.background);
        let h = p.terminal_cell(self.settings_split.scale).height;
        let preview = div()
            .flex()
            .items_center()
            .rounded(px(9.))
            // The one-point GPUI border is inside the 12 × 8 pt inset.
            .h(px(h + 16.))
            .overflow_hidden()
            .px(px(11.))
            .border_1()
            .border_color(th.fg_alpha(0.1))
            .bg(th.background)
            .text_size(px(p.font_size))
            .line_height(px(h))
            .text_color(th.foreground)
            .whitespace_nowrap()
            .font(p.typography.font(&p.font_family))
            .child("On branch ")
            .child(
                div()
                    .rounded(px(if opt.rounded_selection { 3.5 } else { 0. }))
                    .bg(bg)
                    .text_color(fg)
                    .child("feature/tabs"),
            );
        let row = |label: &'static str| {
            div()
                .flex()
                .items_center()
                .justify_between()
                .h(px(36.))
                .border_b_1()
                .border_color(t.fg_alpha(0.12))
                .child(self.tr(label))
        };
        let toggle = |key: &'static str, on: bool, change: fn(&mut FuguePreferences)| {
            self.settings_switch(key, on, true, cx.listener(move |this, _, _, cx| {
                change(&mut this.prefs);
                this.prefs.save();
                cx.notify();
            }))
        };
        div()
            .flex()
            .flex_col()
            .child(preview.mb(px(8.)))
            .child(row("Copy on selection").child(toggle(
                "Copy on selection",
                p.behavior.copy_on_selection,
                |p| p.behavior.copy_on_selection ^= true,
            )))
            .child(row("Play animation on copy").child(toggle(
                "Play animation on copy",
                opt.copy_animation,
                |p| p.terminal_colors.copy_animation ^= true,
            )))
            .child(
                row("Foreground").child(self.font_dropdown(font_ui::Menu::SelectionForeground, cx)),
            )
            .child(
                row("Background").child(self.font_dropdown(font_ui::Menu::SelectionBackground, cx)),
            )
            .child(row("Rounded corners").border_b_0().child(toggle(
                "Rounded corners",
                opt.rounded_selection,
                |p| p.terminal_colors.rounded_selection ^= true,
            )))
    }
}

#[test]
fn copy_timers_restart_independently_and_only_follow_the_presented_view() {
    let (left, _wire) = TerminalPane::fixture_focus();
    let (right, _other) = TerminalPane::fixture_focus();
    let mut session = SessionModel::local_with_pane("Desktop".into(), left.clone()).unwrap();
    session.panes.insert(right.id, right.clone());
    session.tabs[0].split(left.id, SplitAxis::Columns, right.id);
    let grid = TerminalCanvasMetrics { cols: 100, rows: 24, ..Default::default() };
    for pane in [&left, &right] {
        pane.fixture_output(b"selected");
        pane.select_cells((0, 0), (7, 0));
    }
    let start = Instant::now();
    let first = Shine::new(&left, start);
    let second = Shine::new(&right, start + Duration::from_millis(180));
    let now = start + Duration::from_millis(360);
    assert_eq!(first.progress(now), None);
    assert_eq!(second.progress(now), Some(0.5));
    assert!(first.visible(left.id, &session, grid));
    assert!(second.visible(right.id, &session, grid));
    session.tabs[0].zoomed_pane = Some(right.id);
    assert!(!first.visible(left.id, &session, grid));
    assert!(second.visible(right.id, &session, grid));
    session.tabs[0].zoomed_pane = None;
    let canvas = crate::floating::Rect::new(0., 0., 1264., 746.);
    assert!(session.tabs[0].toggle_float(canvas, 8., 12.));
    session.tabs[0].toggle_minimize(false);
    assert!(!second.visible(right.id, &session, grid));
    let mirror = left.mirror();
    mirror.select_cells((0, 0), (7, 0));
    session.panes.insert(left.id, mirror);
    assert!(!first.visible(left.id, &session, grid));
}

#[test]
fn selection_scroll_speed_is_symmetric_and_bounded() {
    let m = TerminalCanvasMetrics {
        origin_y: 100.,
        line_h: 20.,
        rows: 5,
        ..Default::default()
    };
    for (distance, steps) in [(0., 0), (0.1, 1), (19., 1), (20., 2), (140., 8), (500., 8)] {
        assert_eq!(scroll_step(m, 100. - distance), steps);
        assert_eq!(scroll_step(m, 200. + distance), -steps);
    }
}
