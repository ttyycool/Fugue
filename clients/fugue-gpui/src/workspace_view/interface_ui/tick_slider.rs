//! Match SettingsForms.TickSlider in logical points, including the two
//! endpoints where the thumb must be flush with the end of the track.
use super::*;
use gpui::point;

const WIDTH: f32 = 160.;
const INSET: f32 = 4.75;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Field {
    Icons,
    Sidebar,
}

impl Field {
    fn steps(self, prefs: &FuguePreferences) -> u8 {
        match self {
            Self::Sidebar => 2,
            Self::Icons if prefs.tab_style == TabStyle::Above => 5,
            Self::Icons => 3,
        }
    }

    fn position(self, prefs: &FuguePreferences) -> u8 {
        match self {
            Self::Sidebar => prefs.sidebar_text_size.unwrap_or(13).clamp(13, 15) - 13,
            Self::Icons => prefs.max_tab_icons.min(self.steps(prefs)),
        }
    }

    fn apply(self, prefs: &mut FuguePreferences, step: u8) -> bool {
        let step = step.min(self.steps(prefs));
        // Clicking the current thumb must preserve System, or the higher
        // horizontal icon limit that is only clamped for display in a sidebar.
        if step == self.position(prefs) {
            return false;
        }
        match self {
            Self::Sidebar => prefs.sidebar_text_size = Some(13 + step),
            Self::Icons => prefs.max_tab_icons = step,
        }
        true
    }
}

#[derive(Clone, Copy)]
pub(super) struct Drag {
    field: Field,
    left: f32,
    width: f32,
    was_system: bool,
}

fn center(width: f32, ticks: u8, step: u8) -> f32 {
    INSET + (width - 2. * INSET) * step as f32 / ticks as f32
}

impl Drag {
    fn step(self, x: f32, ticks: u8) -> u8 {
        let fraction = (x - self.left - INSET) / (self.width - 2. * INSET).max(1.);
        (fraction.clamp(0., 1.) * ticks as f32).round() as u8
    }
}

impl State {
    pub(in crate::workspace_view) fn release_slider(&mut self) -> bool {
        self.drag.take().is_some()
    }
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn track_slider(&mut self, x: Pixels) -> bool {
        let Some(drag) = self.interface.drag else {
            return false;
        };
        let step = drag.step(x.into(), drag.field.steps(&self.prefs));
        if drag.field.apply(&mut self.prefs, step) {
            self.prefs.save();
            return true;
        }
        false
    }

    pub(super) fn tick_slider(&self, field: Field, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let steps = field.steps(&self.prefs);
        let value = field.position(&self.prefs);
        let geometry = std::rc::Rc::new(std::cell::Cell::new((0., WIDTH)));
        let measured = geometry.clone();
        let fill = if self.interface.active {
            self.settings_tint(&t)
        } else {
            gpui::black().opacity(0.23)
        };
        let track = div()
            .id(match field {
                Field::Icons => "icon-count",
                Field::Sidebar => "sidebar-size",
            })
            .relative()
            .flex_shrink_0()
            .w(px(WIDTH))
            // Match the half-point center of the icon count form row.
            .h(px(if field == Field::Icons { 19. } else { 18. }))
            .cursor_pointer()
            .child(
                gpui::canvas(
                    move |bounds, _, _| {
                        measured.set((bounds.origin.x.into(), bounds.size.width.into()));
                    },
                    move |bounds, _, w, _| {
                        // Keep knob and ticks on the exact same scale as drag
                        // snapping, without rounding each child independently.
                        let width: f32 = bounds.size.width.into();
                        let x = center(width, steps, value);
                        let origin =
                            bounds.origin + point(px(0.), (bounds.size.height - px(18.)) * 0.5);
                        let rect = |x, y, width, height| {
                            gpui::Bounds::new(
                                origin + point(px(x), px(y)),
                                gpui::size(px(width), px(height)),
                            )
                        };
                        w.paint_quad(track_fill(
                            rect(0., 7., width, 4.),
                            2.,
                            gpui::black().opacity(0.10),
                        ));
                        w.paint_quad(track_fill(rect(0., 7., x + 2., 4.), 2., fill));
                        for i in 0..=steps {
                            let tick = rect(center(width, steps, i) - 1., 14., 2., 2.);
                            w.paint_quad(track_fill(tick, 1., gpui::black().opacity(0.26)));
                        }
                        let knob = rect(x - INSET, 0., 2. * INSET, 18.);
                        w.paint_shadows(
                            knob,
                            px(INSET).into(),
                            &[gpui::BoxShadow {
                                color: gpui::black().opacity(0.22),
                                offset: point(px(0.), px(0.5)),
                                blur_radius: px(1.5),
                                spread_radius: px(0.),
                            }],
                        );
                        w.paint_quad(gpui::quad(
                            control_edges(knob),
                            px(INSET),
                            gpui::white(),
                            px(0.5),
                            gpui::black().opacity(0.06),
                            Default::default(),
                        ));
                    },
                )
                .absolute()
                .inset_0(),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, event: &MouseDownEvent, _, cx| {
                    let (left, width) = geometry.get();
                    this.interface.drag = Some(Drag {
                        field,
                        left,
                        width,
                        was_system: field == Field::Sidebar
                            && this.prefs.sidebar_text_size.is_none(),
                    });
                    this.track_slider(event.position.x);
                    cx.notify();
                    cx.stop_propagation();
                }),
            );
        let group = div()
            .flex()
            .flex_shrink_0()
            .gap(px(8.))
            .items_center()
            .child(track);
        if field == Field::Icons {
            return group.child(
                div()
                    .text_color(t.secondary)
                    .w(px(9.))
                    .child(value.to_string()),
            );
        }
        // Keep the origin under the pointer while System changes to a
        // shorter reset button. Reflow only when the gesture has ended.
        if self.prefs.sidebar_text_size.is_none() {
            return group.child(div().text_color(t.secondary).child(self.tr("System")));
        }
        let reset_icon = format!(
            r##"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 16 16">
            <path fill="none" stroke="#{:06x}" stroke-width="1.35" stroke-linecap="round"
                stroke-linejoin="round" d="M3 4.7a5.65 5.65 0 1 1-.5 5.5M3 1.4v3.7h3.7"/>
            </svg>"##,
            hex(t.secondary)
        );
        let reset = div()
            .id("sidebar-reset")
            .size(px(18.))
            .flex()
            .items_center()
            .justify_center()
            .cursor_pointer()
            .rounded(px(4.))
            .hover(move |s| s.bg(t.hover_fill()))
            .active(|s| s.opacity(0.65))
            .child(server_ui::svg_image(reset_icon.into_bytes()).size(px(15.)))
            .on_click(cx.listener(|this, _, _, cx| {
                this.prefs.sidebar_text_size = None;
                this.prefs.save();
                cx.notify();
            }));
        if self.interface.drag.is_some_and(|d| d.was_system) {
            group.child(
                div()
                    .relative()
                    .h(px(18.))
                    .child(div().invisible().child(self.tr("System")))
                    .child(reset.absolute().right_0().top_0()),
            )
        } else {
            group.child(reset)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tick_positions_snap_and_clamp_past_both_edges() {
        let drag = Drag {
            field: Field::Icons,
            left: 533.,
            width: WIDTH,
            was_system: false,
        };
        for n in [2, 3, 5] {
            assert_eq!(drag.step(-100., n), 0);
            assert_eq!(drag.step(900., n), n);
            for i in 0..=n {
                assert_eq!(drag.step(drag.left + center(WIDTH, n, i), n), i);
                if i > 0 {
                    let edge = drag.left + (center(WIDTH, n, i - 1) + center(WIDTH, n, i)) / 2.;
                    assert_eq!(drag.step(edge - 0.1, n), i - 1);
                    assert_eq!(drag.step(edge + 0.1, n), i);
                }
            }
        }
        assert_eq!(center(WIDTH, 5, 0), INSET);
        assert_eq!(center(WIDTH, 5, 5), WIDTH - INSET);
    }

    #[test]
    fn untouched_thumb_keeps_system_size_and_horizontal_limit() {
        let mut p = FuguePreferences::default();
        assert!(!Field::Sidebar.apply(&mut p, 0));
        assert_eq!(p.sidebar_text_size, None);
        assert!(Field::Sidebar.apply(&mut p, 1));
        assert_eq!(p.sidebar_text_size, Some(14));
        assert!(Field::Sidebar.apply(&mut p, 0));
        assert_eq!(p.sidebar_text_size, Some(13));
        p.tab_style = TabStyle::Above;
        assert!(Field::Icons.apply(&mut p, 5));
        p.tab_style = TabStyle::Left;
        assert_eq!(Field::Icons.position(&p), 3);
        assert!(!Field::Icons.apply(&mut p, 3));
        assert_eq!(p.max_tab_icons, 5);
        p.tab_style = TabStyle::Right;
        assert!(Field::Icons.apply(&mut p, 2));
        assert_eq!(p.max_tab_icons, 2);
    }
}
