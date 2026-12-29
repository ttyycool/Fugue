//! Large single-selection controls from SettingsForms.IconSegmentedPicker.
use super::*;
use gpui::{point, size, Bounds};

fn symbol(kind: Segment, index: usize, ink: Hsla) -> impl IntoElement {
    let shape = match (kind, index) {
        (Segment::Tab, 0) => "tabs-above",
        (Segment::Tab, 1) => "tabs-left",
        (Segment::Tab, _) => "tabs-right",
        (Segment::Pane, 0) => "pane-grid",
        (Segment::Pane, _) => "pane-compact",
        (Segment::Motion | Segment::FontScope, _) => unreachable!("text-only segment"),
    };
    crate::chrome::toolbar::glyph(shape, ink, true)
}

fn track(t: ThemeColors, x: f32, width: f32, height: f32, active: bool) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            let origin = bounds.origin + point(px(0.), (bounds.size.height - px(height)) * 0.5);
            let bar = Bounds::new(origin, size(bounds.size.width, px(height)));
            let highlight = Bounds::new(origin + point(px(x), px(0.)), size(px(width), px(height)));
            w.paint_quad(track_fill(
                bar,
                height * 0.5,
                t.fg_alpha(if t.dark { 0.075 } else { 0.10 }),
            ));
            let color = if active {
                rgb(if t.dark { 0x0f7eff } else { 0x0277f8 }).into()
            } else {
                t.fg_alpha(if t.dark { 0.22 } else { 0.18 })
            };
            w.paint_quad(track_fill(highlight, height * 0.5, color));
        },
    )
    .absolute()
    .inset_0()
}

// 288 pt popover, with 5 pt inset and 1 pt border on either side.
const SCOPE_WIDTH: f32 = 138.;

impl FugueWorkspace {
    pub(in crate::workspace_view) fn font_scope(&self, cx: &Context<Self>) -> impl IntoElement {
        self.segments(Segment::FontScope, cx)
    }

    pub(in crate::workspace_view) fn change_font_scope(&mut self, mono: bool) {
        let Some(previous) = self.font_ui.monospaced_only() else {
            return;
        };
        if previous == mono {
            return;
        }
        let old = (if previous { 0. } else { SCOPE_WIDTH }, SCOPE_WIDTH);
        let from = self
            .interface
            .slide
            .filter(|a| a.kind == Segment::FontScope)
            .map_or(old, |a| a.frame(old));
        self.font_ui.select_scope(mono, &self.prefs.font_family);
        self.interface.slide = Some(Slide {
            kind: Segment::FontScope,
            from,
            started: std::time::Instant::now(),
            progress: 0.,
        });
    }

    pub(super) fn segments(&self, kind: Segment, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let (id, labels, widths, selected): (&'static str, &[&'static str], &[f32], usize) =
            match kind {
                Segment::Tab => (
                    "tab-segment",
                    &["Above", "Left Side", "Right Side"],
                    &[79., 95., 103.],
                    match self.prefs.tab_style {
                        TabStyle::Above => 0,
                        TabStyle::Left => 1,
                        TabStyle::Right => 2,
                    },
                ),
                Segment::Pane => (
                    "pane-segment",
                    &["Comfortable", "Compact"],
                    &[116., 96.],
                    usize::from(self.prefs.pane_style == PaneStyle::Compact),
                ),
                Segment::FontScope => (
                    "font-scope",
                    &["Monospaced", "All Fonts"],
                    &[SCOPE_WIDTH; 2],
                    usize::from(self.font_ui.monospaced_only() == Some(false)),
                ),
                Segment::Motion => (
                    "motion-segment",
                    &["Snappy", "Natural", "Off"],
                    &[62., 62., 37.],
                    match self.prefs.motion {
                        Motion::Snappy => 0,
                        Motion::Natural => 1,
                        Motion::Off => 2,
                    },
                ),
            };
        let sizes = labels
            .iter()
            .enumerate()
            .map(|(i, label)| {
                let text = self.tr(label);
                if kind == Segment::FontScope || text == *label {
                    widths[i]
                } else {
                    (text.chars().count() as f32 * 13.
                        + if kind == Segment::Motion { 22. } else { 42. })
                    .max(44.)
                }
            })
            .collect::<Vec<_>>();
        let x = sizes[..selected].iter().sum::<f32>();
        let dest = (x, sizes[selected]);
        let (x, width) = self
            .interface
            .slide
            .filter(|a| a.kind == kind)
            .map_or(dest, |a| a.frame(dest));
        let active = self.interface.active;
        let compact = kind == Segment::FontScope;
        let text_only = compact || kind == Segment::Motion;
        div()
            .relative()
            .flex()
            .flex_shrink_0()
            .h(px(if compact { 22. } else { 29. }))
            .child(track(t, x, width, if compact { 22. } else { 28. }, active))
            .children(labels.iter().enumerate().map(|(i, label)| {
                let chosen = selected == i;
                let pressed = self.interface.pressed == Some((kind, i));
                let ink: Hsla = rgb(if (chosen && active) || t.dark {
                    0xffffff
                } else {
                    0x232326
                })
                .into();
                let text = self.tr(label);
                div()
                    .id((id, i))
                    .relative()
                    .flex()
                    .h_full()
                    .w(px(sizes[i]))
                    .rounded_full()
                    .items_center()
                    .text_color(ink)
                    .when_else(
                        text_only,
                        |d| d.justify_center(),
                        |d| d.pl(px(if i == 0 { 4. } else { 5. })).gap(px(9.)),
                    )
                    .when(!chosen || pressed, |d| {
                        d.hover(move |h| {
                            h.bg(if pressed {
                                gpui::black().opacity(0.16)
                            } else {
                                t.hover_fill()
                            })
                        })
                    })
                    .cursor_pointer()
                    .when(i > 0 && selected != i && selected != i - 1, |d| {
                        d.child(
                            div()
                                .absolute()
                                .left_0()
                                .top(px(7.))
                                .w(px(1.))
                                .h(px(14.))
                                .bg(t.fg_alpha(0.15)),
                        )
                    })
                    .when(!text_only, |d| d.child(symbol(kind, i, ink)))
                    .child(text)
                    .when(!compact, |d| {
                        d.tooltip(move |_, cx| update_notice::detail(text, t, cx))
                    })
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |this, _, _, cx| {
                            this.interface.pressed = Some((kind, i));
                            cx.notify();
                        }),
                    )
                    .on_mouse_up_out(
                        MouseButton::Left,
                        cx.listener(move |this, _, _, cx| {
                            if this.interface.pressed == Some((kind, i)) {
                                this.interface.pressed = None;
                                cx.notify();
                            }
                        }),
                    )
                    .on_mouse_up(
                        MouseButton::Left,
                        cx.listener(move |this, _, _, cx| {
                            if this.interface.pressed != Some((kind, i)) {
                                return;
                            }
                            this.interface.pressed = None;
                            cx.notify();
                            if chosen {
                                return;
                            }
                            match kind {
                                Segment::FontScope => {
                                    this.change_font_scope(i == 0);
                                    return;
                                }
                                Segment::Tab => {
                                    this.change_tab_style(
                                        [TabStyle::Above, TabStyle::Left, TabStyle::Right][i],
                                    );
                                }
                                Segment::Pane => {
                                    this.prefs.pane_style =
                                        [PaneStyle::Comfortable, PaneStyle::Compact][i]
                                }
                                Segment::Motion => {
                                    this.prefs.motion =
                                        [Motion::Snappy, Motion::Natural, Motion::Off][i]
                                }
                            }
                            this.interface.slide = Some(Slide {
                                kind,
                                from: (x, width),
                                started: std::time::Instant::now(),
                                progress: 0.,
                            });
                            this.prefs.save();
                        }),
                    )
            }))
    }
}
