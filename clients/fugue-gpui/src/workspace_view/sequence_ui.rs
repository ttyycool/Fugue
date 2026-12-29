//! A pending key path belongs to one terminal. Delay the hint so fast
//! sequences finish without flashing an overlay or blocking terminal input.
use super::keymap::{Hit, Scope};
use super::*;
use crate::shortcuts::{label, Action, NextKey};
use std::time::{Duration, Instant};

const DELAY: Duration = Duration::from_millis(300);
pub(super) const TIMEOUT: Duration = Duration::from_secs(3);

pub(super) struct Pending {
    id: Uuid,
    buttons: settings_switch::Buttons,
    scope: Scope,
    prefix: String,
    choices: Vec<NextKey>,
    started: Instant,
    pub(super) expanded: bool,
    expansion: Option<(Instant, f32)>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) frames: std::rc::Rc<std::cell::RefCell<Vec<(Duration, f32)>>>,
    compact_width: std::rc::Rc<std::cell::Cell<f32>>,
    pane: Uuid,
    _timer: gpui::Task<()>,
}

fn expansion_progress(expanded: bool, animation: Option<(Instant, f32)>, now: Instant) -> f32 {
    let target = if expanded { 1. } else { 0. };
    let Some((start, from)) = animation else {
        return target;
    };
    let progress = settings_switch::ease_out(now.saturating_duration_since(start).as_secs_f32() / 0.15);
    from + (target - from) * progress
}

// Truncate the action name in the middle, keeping its argument and any
// continuation arrow intact. Shape against the space left by the key.
fn middle_label(text: &str, left: usize, right: usize) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    let mut prefix = 0;
    let mut suffix = text.len();
    for (index, _) in text.grapheme_indices(true) {
        if index <= left {
            prefix = index;
        } else if index >= right {
            suffix = index;
            break;
        }
    }
    format!("{}…{}", &text[..prefix], &text[suffix..])
}

fn choice_text(text: String, scale: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, cx| {
            let shape = |s: &str| {
                let run = window.text_style().to_run(s.len());
                window.text_system().shape_line(s.to_owned().into(), px(12. * scale), &[run], None)
            };
            let mut line = shape(&text);
            if line.width > bounds.size.width {
                let room = (bounds.size.width - shape("…").width - px(1.)).max(px(0.));
                let head = line.index_for_x(room * 0.5).unwrap_or(0);
                let remaining = room - line.x_for_index(head);
                let tail = line.index_for_x(line.width - remaining).unwrap_or(text.len());
                line = shape(&middle_label(&text, head, tail.saturating_add(1)));
            }
            let _ = line.paint(bounds.origin, bounds.size.height, window, cx);
        },
    ).flex_1().min_w_0().h(px(15. * scale))
}

pub(super) enum Resolution {
    Pass,
    Forward,
    Wait,
    Run(Action),
}

impl FugueWorkspace {
    fn sequence_context(&self) -> Option<Uuid> {
        if !self.window_active
            || self.filter_focused
            || self.ime_preedit.is_some()
            || !matches!(self.overlay, ActiveOverlay::None)
            || self.destination_blocked()
            || self.workspace_host.is_some()
            || self.footer.popup.is_some()
            || self.panel_open()
        {
            return None;
        }
        self.focused_pane().map(|p| p.id)
    }
    pub(super) fn sequence_key(
        &mut self,
        chord: &str,
        held: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Resolution {
        let Some(pane) = self.sequence_context() else {
            self.sequence = None;
            return Resolution::Pass;
        };
        if let Some(pending) = self.sequence.take() {
            cx.notify();
            if pending.pane == pane && pending.started.elapsed() < TIMEOUT {
                if held {
                    self.sequence = Some(pending);
                    return Resolution::Wait;
                }
                if chord == "escape" {
                    return Resolution::Wait;
                }
                let path = format!("{} {chord}", pending.prefix);
                if let Some(result) =
                    self.resolve_path(&path, Some(pending.scope), pane, false, window, cx)
                {
                    return result;
                }
            }
        }
        self.resolve_path(chord, None, pane, held, window, cx)
            .unwrap_or(Resolution::Pass)
    }
    fn resolve_path(
        &mut self,
        path: &str,
        previous: Option<Scope>,
        pane: Uuid,
        held: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<Resolution> {
        let (scope, hit) = self.keymap.route(&self.prefs.shortcuts, path, previous);
        match hit {
            Hit::Block => return Some(Resolution::Wait),
            Hit::Exit => {
                if !held {
                    self.keymap.modes.pop();
                    cx.notify();
                }
                return Some(Resolution::Wait);
            }
            Hit::Run(r) => return Some(self.run_file_key(scope, &r, held, window, cx)),
            // Single native strokes still go through the focused pane's
            // resolver (including the shared Find Previous equivalent).
            Hit::Native(action) => return Some(if previous.is_some() {
                Resolution::Run(action)
            } else {
                Resolution::Pass
            }),
            Hit::Miss if scope != Scope::Root => return None,
            Hit::Miss if previous.is_some() => {
                if let Some(action) = self.prefs.shortcuts.lookup(path) {
                    return Some(Resolution::Run(action));
                }
            }
            _ => {}
        }
        let choices = self.keymap.choices(&self.prefs.shortcuts, scope, path);
        if choices.is_empty() && !matches!(hit, Hit::Prefix) {
            return None;
        }
        if !held {
            self.sequence = Some(Self::start_hint(scope, path.to_string(), choices, pane, cx));
            self.keymap.hint = None;
            cx.notify();
        }
        Some(Resolution::Wait)
    }
    fn start_hint(
        scope: Scope,
        prefix: String,
        choices: Vec<NextKey>,
        pane: Uuid,
        cx: &mut Context<Self>,
    ) -> Pending {
        let id = Uuid::new_v4();
        let started = Instant::now();
        let expires = !prefix.is_empty();
        let timer = cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(DELAY).await;
            let _ = weak.update(cx, |v, cx| {
                if v.sequence.as_ref().or(v.keymap.hint.as_ref()).is_some_and(|p| p.id == id) {
                    cx.notify();
                }
            });
            if expires {
                cx.background_executor()
                    .timer(TIMEOUT.saturating_sub(started.elapsed()))
                    .await;
                let _ = weak.update(cx, |v, cx| {
                    if v.sequence.as_ref().is_some_and(|p| p.id == id) {
                        v.sequence = None;
                        cx.notify();
                    }
                });
            }
        });
        Pending {
            id,
            buttons: Default::default(),
            scope,
            prefix,
            choices,
            started,
            expanded: false,
            expansion: None,
            #[cfg(all(windows, feature = "visual-tests"))]
            frames: Default::default(),
            compact_width: Default::default(),
            pane,
            _timer: timer,
        }
    }
    pub(super) fn sequence_hint(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let pane = self.sequence_context();
        if self
            .sequence
            .as_ref()
            .is_some_and(|p| Some(p.pane) != pane || p.started.elapsed() >= TIMEOUT)
        {
            self.sequence = None;
        }
        if pane.is_none() || !self.prefs.show_key_sequence_hints {
            if let Some(pending) = self.sequence.as_ref() {
                pending.buttons.cancel();
            }
            self.keymap.hint = None;
            return None;
        }
        if self.sequence.is_none() {
            if let Some(m) = self.keymap.modes.last() {
                let scope = Scope::Mode(m.id);
                if self
                    .keymap
                    .hint
                    .as_ref()
                    .is_none_or(|p| p.scope != scope || Some(p.pane) != pane)
                {
                    self.keymap.hint = Some(Self::start_hint(
                        scope,
                        String::new(),
                        self.keymap.choices(&self.prefs.shortcuts, scope, ""),
                        pane?,
                        cx,
                    ));
                }
            } else {
                self.keymap.hint = None;
            }
        }
        let pending = self.sequence.as_ref().or(self.keymap.hint.as_ref())?;
        let elapsed = pending.started.elapsed();
        if elapsed < DELAY {
            return None;
        }
        let motion = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        let progress = if motion {
            ((elapsed - DELAY).as_secs_f32() / 0.15).min(1.)
        } else {
            1.
        };
        if progress < 1. {
            window.request_animation_frame();
        }
        let opacity = settings_switch::ease_out(progress);
        let scale = 0.96 + opacity * 0.04;
        let pt = |n: f32| px(n * scale);
        let t = self.theme();
        let expandable = pending.choices.len() > 1;
        let expanded = pending.expanded && expandable;
        let fraction = expansion_progress(
            expanded,
            if motion { pending.expansion } else { None },
            Instant::now(),
        );
        let moving = fraction > 0. && fraction < 1.;
        if moving {
            window.request_animation_frame();
        }
        let compact_width = pending.compact_width.clone();
        // The measuring canvas covers the padding box, inside the 1 pt stroke.
        let measured = compact_width.get() + 2.;
        let capsule = |text: String| {
            div()
                .flex_none()
                .px(pt(7.))
                .py(pt(2.))
                .font_weight(FontWeight(500.))
                .text_color(t.secondary)
                .rounded_full()
                .bg(t.fg_alpha(0.065))
                .child(text)
        };
        let prefix = || div()
            .flex()
            .gap(pt(4.))
            .when_some(self.keymap.name(pending.scope), |d, name| {
                d.child(
                    div()
                        .flex_none()
                        .rounded_full()
                        .bg(t.accent_solid.opacity(0.25))
                        .px(pt(7.))
                        .py(pt(2.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(t.foreground)
                        .child(name.to_owned()),
                )
            })
            .children(pending.prefix.split_whitespace().map(|k| capsule(label(k))));
        let cancel = || div()
            .text_color(t.tertiary)
            .child(self.tr(if pending.prefix.is_empty() {
                "Exit"
            } else {
                "Cancel"
            }));
        let title = |c: &NextKey| {
            format!(
                "{}{}",
                self.prefs.language.text(&c.title),
                if c.continues { " ›" } else { "" }
            )
        };
        let list = || {
            let column = |choices: &[NextKey]| {
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(pt(7.))
                    .children(
                        choices
                            .iter()
                            .map(|c| {
                                div()
                                    .flex()
                                    .items_center()
                                    .justify_between()
                                    .gap(pt(8.))
                                    .child(choice_text(title(c), scale))
                                    .child(div().flex_none().text_color(t.secondary).child(label(&c.stroke)))
                            })
                            .collect::<Vec<_>>(),
                    )
            };
            let (first, second) = pending.choices.split_at(pending.choices.len() / 2);
            div()
                .w(pt(438.))
                .flex()
                .flex_col()
                .p(pt(21.))
                .gap(pt(14.))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(pt(8.))
                        .child(prefix())
                        .child(div().flex_1())
                        .child(div().text_color(t.secondary).child("esc"))
                        .child(cancel()),
                )
                .child(
                    div()
                        .flex()
                        .gap(pt(24.))
                        .child(column(first))
                        .child(div().w(px(1.)).bg(t.border))
                        .child(column(second)),
                )
        };
        let compact = || {
            let line = div()
                .flex()
                .items_center()
                .gap(pt(8.))
                .h(pt(29.))
                .px(pt(10.))
                .child(prefix())
                .text_color(t.secondary);
            if let [choice] = &pending.choices[..] {
                line.child(capsule(label(&choice.stroke)))
                    .child(div().min_w_0().truncate().child(title(choice)))
                    .child(capsule("esc".into()))
                    .child(cancel())
            } else {
                line.child(self.tr("Show Keys"))
            }
        };
        let id = pending.id;
        let key = format!("key-sequence-hint-{id}");
        let held = pending.buttons.held(&key) == Some(true);
        let bubble = pending.buttons.target(
            key.into(),
            true,
            settings_switch::ButtonShape::Rounded((18. - 2. * fraction) * scale),
            cx.listener(move |v, _, _, cx| {
                let pane = v.sequence_context();
                if !v.prefs.show_key_sequence_hints {
                    return;
                }
                let Some(p) = v.sequence.as_mut().or(v.keymap.hint.as_mut()) else { return };
                if p.id != id || Some(p.pane) != pane || p.choices.len() <= 1
                    || (!p.prefix.is_empty() && p.started.elapsed() >= TIMEOUT)
                {
                    return;
                }
                let now = Instant::now();
                p.expansion = motion.then(|| (now, expansion_progress(p.expanded, p.expansion, now)));
                p.expanded ^= true;
                cx.notify();
            }),
        )
            .occlude()
            .whitespace_nowrap()
            .text_size(pt(12.))
            .line_height(pt(15.))
            .when(moving, |d| {
                // Interpolate from the measured capsule width, preserving the bottom anchor.
                let rows = pending.choices.len().div_ceil(2);
                let height = 92. + 22. * rows.saturating_sub(1) as f32;
                d.w(pt(measured + (440. - measured) * fraction))
                    .h(pt(31. + (height - 31.) * fraction))
                    .overflow_hidden()
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(compact().flex_none().opacity(1. - fraction))
                    .child(div().absolute().inset_0().flex().items_center().justify_center()
                        .child(list().flex_none().opacity(fraction)))
            })
            .when(!moving && expanded, |d| d.child(list()))
            .when(!moving && !expanded, |d| {
                d.child(compact()).child(
                    gpui::canvas(
                        move |bounds, _, _| compact_width.set(f32::from(bounds.size.width) / scale),
                        |_, _, _, _| {},
                    )
                    .absolute()
                    .inset_0(),
                )
            })
            .bg(t.palette_surface())
            .opacity(opacity * if held { 0.65 } else { 1. })
            .border_1()
            .border_color(hsla(0., 0., 1., if t.dark { 0.12 } else { 0.65 }))
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., 0.04 + fraction * 0.06),
                offset: gpui::point(px(0.), px(3.)),
                blur_radius: px(8. + fraction * 8.),
                spread_radius: px(0.),
            }])
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation());
        #[cfg(all(windows, feature = "visual-tests"))]
        let bubble = {
            let frames = pending.frames.clone();
            let start = pending.started;
            bubble.child(
                gpui::canvas(
                    move |b, _, _| {
                        let mut frames = frames.borrow_mut();
                        let width = f32::from(b.size.width);
                        if frames.len() < 48
                            && frames
                                .last()
                                .is_none_or(|(_, last)| (last - width).abs() > 0.25)
                        {
                            frames.push((start.elapsed(), width));
                        }
                    },
                    |_, _, _, _| {},
                )
                .absolute()
                .inset_0(),
            )
        };
        Some(
            div()
                .absolute()
                .bottom(px(26.))
                .left_0()
                .right_0()
                .flex()
                .justify_center()
                .child(bubble)
                .into_any_element(),
        )
    }
}

#[test]
fn middle_ellipsis_preserves_composed_characters_and_the_continuation_arrow() {
    let title = "按键👩‍💻快捷操作e\u{301}文件 ›";
    let left = title.find('👩').unwrap() + 1;
    let right = title.find('e').unwrap() + 1;
    assert_eq!(middle_label(title, left, right), "按键…文件 ›");
    assert_eq!(middle_label("Open Work Tab ›", 4, 10), "Open…Tab ›");
}

#[test]
fn expansion_reverses_without_jumping_and_respects_reduced_motion() {
    let start = Instant::now();
    let midway = start + Duration::from_millis(75);
    let open = Some((start, 0.));
    let amount = expansion_progress(true, open, midway);
    assert!((amount - 0.68464).abs() < 0.001);
    assert_eq!(
        expansion_progress(true, open, start + Duration::from_millis(151)),
        1.
    );
    let reverse = Some((midway, amount));
    assert_eq!(expansion_progress(false, reverse, midway), amount);
    assert_eq!(
        expansion_progress(false, reverse, midway + Duration::from_millis(150)),
        0.
    );
    assert_eq!(expansion_progress(true, None, start), 1.);
    assert_eq!(expansion_progress(false, None, start), 0.);
}
