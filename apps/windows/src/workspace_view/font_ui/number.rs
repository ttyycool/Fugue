//! Numeric fields share the settings text editor. A draft only becomes a
//! preference on submission, when leaving the field, or when stepping.
use super::*;
use crate::workspace_view::settings_line::Line;
use std::{cell::Cell, rc::Rc};

struct Held {
    field: Field,
    up: bool,
    bounds: gpui::Bounds<Pixels>,
    inside: bool,
    _repeat: gpui::Task<()>,
}

#[derive(Default)]
pub(super) struct Numbers {
    draft: Option<(Field, String)>,
    // Keep each control's last DirectWrite layout for the first click.
    lines: [Line; Field::Blink as usize + 1],
    held: Option<Held>,
}

impl Field {
    fn step(self) -> f32 {
        if self == Self::Blink {
            50.
        } else {
            1.
        }
    }
    fn next(self, prefs: &FuguePreferences, up: bool) -> Option<f32> {
        self.next_from(prefs, self.value(prefs), up)
    }
    fn next_from(self, prefs: &FuguePreferences, current: f32, up: bool) -> Option<f32> {
        let (lo, hi) = self.bounds(prefs);
        let current = current.clamp(lo, hi);
        let delta = if up { self.step() } else { -self.step() };
        let next = (current + delta).clamp(lo, hi);
        (next != current).then_some(next)
    }
    fn neighbor(self, reverse: bool) -> Option<Self> {
        match (self, reverse) {
            (Self::Horizontal, false) => Some(Self::Vertical),
            (Self::Vertical, true) => Some(Self::Horizontal),
            (Self::Spacing, false) => Some(Self::Line),
            (Self::Line, true) => Some(Self::Spacing),
            _ => None,
        }
    }
    fn dimensions(self) -> (f32, f32) {
        match self {
            Self::Horizontal | Self::Vertical | Self::Blink => (76., 23.),
            Self::Size => (63., 23.),
            Self::Spacing | Self::Line => (62., 23.),
        }
    }
}

fn parsed(text: &str) -> Option<f32> {
    text.trim().parse::<f32>().ok().filter(|n| n.is_finite())
}

impl Numbers {
    pub(super) fn begin(&mut self, field: Field, text: String) {
        self.lines[field as usize].start_edit(&text);
        self.draft = Some((field, text));
    }
    fn take(&mut self) -> Option<(Field, String)> {
        let (field, value) = self.draft.take()?;
        self.lines[field as usize].blur();
        Some((field, value))
    }
    fn commit(&mut self, prefs: &mut FuguePreferences) -> bool {
        let Some((field, value)) = self.take() else {
            return false;
        };
        let Some(value) = parsed(&value) else {
            return false;
        };
        let before = field.value(prefs);
        field.apply(prefs, value);
        field.value(prefs) != before
    }
}

impl State {
    pub(in crate::workspace_view) fn number_line(
        &mut self,
    ) -> Option<(&mut Line, &mut String, bool)> {
        let (field, text) = self.numbers.draft.as_mut()?;
        Some((&mut self.numbers.lines[*field as usize], text, false))
    }
    pub(in crate::workspace_view) fn editing_number(&self) -> bool {
        self.numbers.draft.is_some()
    }
    pub(in crate::workspace_view) fn release_step(&mut self) -> bool {
        self.numbers.held.take().is_some()
    }
    pub(in crate::workspace_view) fn track_step(&mut self, e: &MouseMoveEvent) -> bool {
        let Some(held) = &mut self.numbers.held else {
            return false;
        };
        if e.pressed_button != Some(MouseButton::Left) {
            return self.release_step();
        }
        let old = held.inside;
        held.inside = held.bounds.contains(&e.position);
        held.inside != old
    }
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn finish_number(&mut self) {
        if self.font_ui.numbers.commit(&mut self.prefs) {
            self.prefs.save();
        }
    }
    fn adjust_number(&mut self, field: Field, up: bool) -> bool {
        let Some(value) = field.next(&self.prefs, up) else {
            return false;
        };
        field.apply(&mut self.prefs, value);
        self.prefs.save();
        true
    }
    pub(super) fn number_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let Some((field, _)) = self.font_ui.numbers.draft.as_ref() else {
            return false;
        };
        let field = *field;
        let (line, text, _) = self.font_ui.number_line().unwrap();
        if line.key(text, key, false, cx).is_some() {
            cx.notify();
            return true;
        }
        match key.key.as_str() {
            "escape" => {
                self.font_ui.numbers.take();
            }
            "enter" => self.finish_number(),
            "tab" => {
                self.finish_number();
                if let Some(next) = field.neighbor(key.modifiers.shift) {
                    self.font_ui
                        .numbers
                        .begin(next, next.formatted(&self.prefs));
                }
            }
            "up" | "down" => {
                self.finish_number();
                self.adjust_number(field, key.key == "up");
                self.font_ui
                    .numbers
                    .begin(field, field.formatted(&self.prefs));
            }
            _ if !key.modifiers.control && !key.modifiers.alt && !key.modifiers.platform => {
                let Some(s) = key.key_char.as_ref() else {
                    return false;
                };
                line.commit(text, None, s, false);
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    fn press_step(
        &mut self,
        field: Field,
        up: bool,
        bounds: gpui::Bounds<Pixels>,
        cx: &mut Context<Self>,
    ) {
        self.search.blur();
        self.blur_startup();
        self.finish_number();
        self.font_ui.release_step();
        if self.adjust_number(field, up) {
            let repeat = cx.spawn(async move |weak, cx| {
                cx.background_executor()
                    .timer(Duration::from_millis(450))
                    .await;
                loop {
                    let keep = weak.update(cx, |this, cx| {
                        let Some(held) = &this.font_ui.numbers.held else {
                            return false;
                        };
                        if !held.inside {
                            return true;
                        }
                        if !this.adjust_number(field, up) {
                            return false;
                        }
                        cx.notify();
                        true
                    });
                    if !matches!(keep, Ok(true)) {
                        break;
                    }
                    cx.background_executor()
                        .timer(Duration::from_millis(85))
                        .await;
                }
            });
            self.font_ui.numbers.held = Some(Held {
                field,
                up,
                bounds,
                inside: true,
                _repeat: repeat,
            });
        }
        cx.notify();
    }

    pub(in crate::workspace_view) fn stepper(
        &self,
        field: Field,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let numbers = &self.font_ui.numbers;
        let edit = numbers.draft.as_ref().filter(|(f, _)| *f == field);
        let text = edit.map_or_else(|| field.formatted(&self.prefs), |(_, v)| v.clone());
        let axis = match field {
            Field::Horizontal => Some("↔"),
            Field::Vertical => Some("↕"),
            _ => None,
        };
        let (width, height) = field.dimensions();
        let line = &numbers.lines[field as usize];
        let invalid = edit.is_some() && parsed(&text).is_none() && line.marked(&text).is_none();
        div()
            .id(("stepper", field as usize))
            .flex()
            .flex_shrink_0()
            .items_center()
            .w(px(width))
            .h(px(height))
            .rounded(px(6.))
            .bg(t.surface)
            .border_1()
            .border_color(if invalid {
                rgb(0xeb4335).into()
            } else if edit.is_some() {
                t.accent_solid
            } else {
                t.fg_alpha(0.18)
            })
            .when_some(axis, |d, glyph| {
                d.pl(px(7.)).child(
                    div()
                        .text_color(t.secondary)
                        .text_size(px(11.))
                        .child(glyph),
                )
            })
            .when(edit.is_some(), |d| {
                d.on_mouse_down_out(cx.listener(move |this, _, _, cx| {
                    if this
                        .font_ui
                        .numbers
                        .draft
                        .as_ref()
                        .is_some_and(|(f, _)| *f == field)
                    {
                        this.finish_number();
                        cx.notify();
                    }
                }))
            })
            .child(
                div()
                    .id(("number", field as usize))
                    .flex()
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .items_center()
                    .pl(px(5.))
                    .pr(px(if axis.is_some() { 4. } else { 6. }))
                    .cursor_text()
                    .child(line.field(&text, "", edit.is_some(), false, axis.is_none(), 13., t))
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                            this.search.blur();
                            this.blur_startup();
                            if !this
                                .font_ui
                                .numbers
                                .draft
                                .as_ref()
                                .is_some_and(|(f, _)| *f == field)
                            {
                                this.finish_number();
                                this.font_ui
                                    .numbers
                                    .begin(field, field.formatted(&this.prefs));
                            }
                            let (line, s, _) = this.font_ui.number_line().unwrap();
                            line.down(s, e);
                            cx.notify();
                        }),
                    ),
            )
            .when(axis.is_none(), |d| {
                d.child(
                    div()
                        .w(px(13.))
                        .h(px(20.))
                        .rounded(px(4.))
                        .overflow_hidden()
                        .bg(t.fg_alpha(0.085))
                        .flex()
                        .flex_col()
                        .children([true, false].into_iter().map(|up| {
                            let pressed = numbers
                                .held
                                .as_ref()
                                .is_some_and(|h| h.field == field && h.up == up && h.inside);
                            let current = edit
                                .and_then(|(_, text)| parsed(text))
                                .unwrap_or_else(|| field.value(&self.prefs));
                            let enabled = field.next_from(&self.prefs, current, up).is_some();
                            let frame = Rc::new(Cell::new(gpui::Bounds::default()));
                            let measured = frame.clone();
                            let arrow = if pressed {
                                t.accent_on_solid
                            } else if enabled {
                                t.foreground
                            } else {
                                t.tertiary
                            };
                            div()
                                .id(("step-arrow", 2 * field as usize + up as usize))
                                .relative()
                                .h(px(10.))
                                .w_full()
                                .flex()
                                .items_center()
                                .justify_center()
                                .when(!pressed, |d| {
                                    d.child(
                                        div()
                                            .absolute()
                                            .when(up, |d| d.bottom_0())
                                            .when(!up, |d| d.top_0())
                                            .w(px(9.))
                                            .h(px(1.))
                                            .bg(t.fg_alpha(0.06)),
                                    )
                                })
                                .when(pressed, |d| d.bg(t.accent_solid))
                                .when(enabled, |d| {
                                    d.cursor_pointer().on_mouse_down(
                                        MouseButton::Left,
                                        cx.listener(move |this, _, _, cx| {
                                            this.press_step(field, up, frame.get(), cx)
                                        }),
                                    )
                                })
                                .child(
                                    gpui::canvas(
                                        move |rect, _, _| measured.set(rect),
                                        |_, _, _, _| {},
                                    )
                                    .absolute()
                                    .inset_0(),
                                )
                                .child(crate::chrome::toolbar::sized_glyph(
                                    if up { "step-up" } else { "step-down" }, arrow, true, 10.,
                                ))
                        })),
                )
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges_and_step_amounts_match_settings() {
        let mut p = FuguePreferences::default();
        for (field, step) in [
            (Field::Size, 1.),
            (Field::Blink, 50.),
            (Field::Line, 1.),
            (Field::Spacing, 1.),
        ] {
            let (lo, hi) = field.bounds(&p);
            field.apply(&mut p, lo);
            assert_eq!(field.next(&p, false), None);
            assert_eq!(field.next(&p, true), Some((lo + step).min(hi)));
            field.apply(&mut p, hi);
            assert_eq!(field.next(&p, true), None);
        }
        assert_eq!(Field::Size.dimensions(), (63., 23.));
        assert_eq!(Field::Spacing.neighbor(false), Some(Field::Line));
        assert_eq!(Field::Line.neighbor(true), Some(Field::Spacing));
    }

    #[test]
    fn invalid_drafts_do_not_change_saved_numbers() {
        let mut p = FuguePreferences::default();
        let mut n = Numbers::default();
        for value in ["", "-", "1..3", "NaN", "inf", "1e90"] {
            n.begin(Field::Size, value.into());
            assert!(!n.commit(&mut p));
            assert_eq!(p.font_size, 12.);
        }
        n.begin(Field::Size, " 15.5 ".into());
        assert!(n.commit(&mut p));
        assert_eq!(p.font_size, 16.);
        n.begin(Field::Line, "-2.555".into());
        assert!(n.commit(&mut p));
        assert_eq!(p.typography.line_adjustment, -2.56);
    }
}
