//! DeckGoalBannerView. Only live terminal rows and the selected conversation's
//! metadata drive this card. Scrolling through past messages cannot reopen it.
use super::*;
use fugue_conversations::dual_track::{merged_goal_state, GoalStateSnapshot as Goal};
use unicode_segmentation::UnicodeSegmentation;

fn expandable(text: &str) -> bool {
    text.graphemes(true).nth(90).is_some()
}

#[derive(Default)]
pub(super) struct Card {
    current: Option<Goal>,
    thread: Option<String>,
    expanded: bool,
    pub(super) motion: Option<transition::Expansion>,
    scroll: ScrollHandle,
}
impl Card {
    pub(super) fn paused(&self) -> Option<&str> {
        self.current
            .as_ref()
            .filter(|g| g.status == "paused")
            .map(|g| g.objective.as_str())
    }
    fn set(&mut self, thread: Option<String>, goal: Option<Goal>) {
        if self.thread != thread
            || self.current.as_ref().map(|g| &g.objective) != goal.as_ref().map(|g| &g.objective)
        {
            *self = Self {
                thread,
                ..Default::default()
            };
        }
        self.current = goal;
    }
    fn fraction(&self, animate: bool) -> f32 {
        transition::Expansion::frame(self.motion, self.expanded, animate).0
    }
}

fn status_symbol(status: &str, ink: Hsla) -> gpui::AnyElement {
    let circle = div()
        .size(px(12.))
        .rounded_full()
        .flex_shrink_0()
        .flex()
        .items_center()
        .justify_center();
    match status {
        "paused" => circle
            .bg(ink)
            .gap(px(1.6))
            .children((0..2).map(|_| {
                div()
                    .bg(rgb(0xffffff))
                    .rounded(px(0.4))
                    .w(px(1.5))
                    .h(px(5.5))
            }))
            .into_any_element(),
        "complete" => circle
            .bg(ink)
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |b, _, w, _| {
                        let pt = |x, y| b.origin + gpui::point(px(x), px(y));
                        let mut path = gpui::PathBuilder::stroke(px(1.4));
                        path.move_to(pt(0.4, 3.));
                        path.line_to(pt(2.7, 5.3));
                        path.line_to(pt(7., 0.8));
                        if let Ok(path) = path.build() {
                            w.paint_path(path, rgb(0xffffff))
                        }
                    },
                )
                .w(px(7.5))
                .h(px(6.)),
            )
            .into_any_element(),
        _ => circle
            .border_1()
            .border_color(ink)
            .child(
                div()
                    .size(px(7.))
                    .rounded_full()
                    .border_1()
                    .border_color(ink)
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(div().size(px(2.)).rounded_full().bg(ink)),
            )
            .into_any_element(),
    }
}

impl Agents {
    pub(super) fn sync_goal(&mut self) {
        let s = &self.thread.snapshot;
        let goal = merged_goal_state(s.goal.clone(), &self.screen.text);
        let id = s.goal_thread.clone();
        if let Some(d) = self.composer.draft_mut() {
            if let Some(g) = goal.as_ref() {
                if g.status == "complete"
                    && d.dismissed_goal
                        .as_ref()
                        .is_some_and(|(thread, obj)| *thread == id && obj == &g.objective)
                {
                    self.thread.goal.set(id, None);
                    return;
                }
                if g.status != "complete" {
                    d.dismissed_goal = None;
                }
            }
        }
        self.thread.goal.set(id, goal);
    }

    fn toggle_goal(&mut self, cx: &mut Context<Self>) {
        let animate = self.motion != Motion::Off && !crate::config::reduce_motion();
        let card = &mut self.thread.goal;
        card.motion = animate.then(|| transition::Expansion::start(card.fraction(true), 0.15));
        card.expanded = !card.expanded;
        card.scroll = Default::default();
        cx.notify()
    }
    fn dismiss_goal(&mut self, cx: &mut Context<Self>) {
        let card = &mut self.thread.goal;
        let Some(g) = card.current.as_ref().filter(|g| g.status == "complete") else {
            return;
        };
        if let Some(d) = self.composer.draft_mut() {
            d.dismissed_goal = Some((card.thread.clone(), g.objective.clone()));
            *card = Card::default();
            cx.notify()
        }
    }
    pub(super) fn goal_card(
        &self,
        width: f32,
        occupied: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let card = &self.thread.goal;
        let Some(goal) = &card.current else {
            return (0., None);
        };
        let zh = self.language.is_chinese();
        let dark = self.theme.dark;
        let (ink, title) = match goal.status.as_str() {
            "paused" => (
                Hsla::from(rgb(if dark { 0xfbbf24 } else { 0xd97706 })),
                if zh { "Goal 已暂停" } else { "Goal paused" },
            ),
            "complete" => (
                Hsla::from(rgb(if dark { 0x34d399 } else { 0x16a34a })),
                if zh {
                    "Goal 已完成"
                } else {
                    "Goal complete"
                },
            ),
            _ => (p.accent(), if zh { "Goal 进行中" } else { "Goal active" }),
        };
        let mut header = div()
            .flex()
            .items_center()
            .w_full()
            .flex_shrink_0()
            .h(px(19.))
            .gap(px(7.))
            .child(status_symbol(&goal.status, ink))
            .child(
                div()
                    .flex_shrink_0()
                    .text_size(px(11.5))
                    .line_height(px(15.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(ink)
                    .child(title),
            );
        if let Some(duration) = goal
            .duration_label
            .as_deref()
            .filter(|s| !s.is_empty() && !s.starts_with('/'))
        {
            header = header.child(
                div()
                    .min_w_0()
                    .truncate()
                    .px(px(6.))
                    .py(px(1.5))
                    .font_family("Consolas")
                    .text_size(px(10.5))
                    .line_height(px(13.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.tertiary())
                    .bg(p.pill())
                    .rounded_full()
                    .child(duration.to_string()),
            );
        }
        header = header.child(div().flex_1());
        let key = self.selection;
        if goal.status == "paused" {
            let enabled = !self.thread.terminal_blocked()
                && !self.thread.snapshot.gated
                && !self.thread.side_panel
                && self.composer.switch_draft().is_some();
            header = header.child(
                div()
                    .id("resume-goal")
                    .flex_shrink_0()
                    .px(px(8.))
                    .py(px(3.))
                    .rounded_full()
                    .text_size(px(11.))
                    .line_height(px(13.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.accent())
                    .bg(p.accent().opacity(if dark { 0.14 } else { 0.11 }))
                    .child(if zh { "继续目标" } else { "Resume goal" })
                    .when(!enabled, |s| s.opacity(0.45))
                    .when(enabled, |s| {
                        s.cursor_pointer()
                            .hover(move |s| s.bg(p.accent().opacity(0.16)))
                            .on_click(cx.listener(move |v, _, _, cx| {
                                if v.selection == key {
                                    v.resume_goal(cx)
                                }
                            }))
                    }),
            );
        }
        let long = expandable(&goal.objective);
        let animate = self.motion != Motion::Off && !crate::config::reduce_motion();
        let (f, running) = transition::Expansion::frame(card.motion, card.expanded, animate);
        if running {
            w.request_animation_frame();
        }
        if long {
            header = header.child(
                div()
                    .id("expand-goal")
                    .cursor_pointer()
                    .size(px(16.))
                    .flex_shrink_0()
                    .rounded(px(4.))
                    .hover(move |s| s.bg(p.hover))
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if v.selection == key {
                            v.toggle_goal(cx)
                        }
                    }))
                    .child(
                        gpui::canvas(
                            |_, _, _| (),
                            move |b, _, w, _| {
                                let pt =
                                    |x, y| b.center() + gpui::point(px(x), px(y * (1. - 2. * f)));
                                let mut path = gpui::PathBuilder::stroke(px(1.35));
                                path.move_to(pt(-3.6, -1.8));
                                path.line_to(pt(0., 1.8));
                                path.line_to(pt(3.6, -1.8));
                                if let Ok(path) = path.build() {
                                    w.paint_path(path, p.tertiary())
                                }
                            },
                        )
                        .size(px(16.)),
                    ),
            );
        }
        if goal.status == "complete" {
            header = header.child(
                div()
                    .id("dismiss-goal")
                    .cursor_pointer()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(16.))
                    .flex_shrink_0()
                    .rounded(px(4.))
                    .hover(move |s| s.bg(p.hover))
                    .child(crate::chrome::toolbar::sized_glyph(
                        "close-pane",
                        p.tertiary(),
                        false,
                        13.,
                    ))
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if v.selection == key {
                            v.dismiss_goal(cx)
                        }
                    })),
            );
        }
        let mut view = div()
            .relative()
            .w(px(width))
            .mb(px(8.))
            .flex()
            .flex_col()
            .gap(px(6.))
            .px(px(12.))
            .py(px(8.))
            .border_1()
            .rounded(px(10.))
            .border_color(p.card_border())
            .bg(p.raised())
            .child(
                div()
                    .absolute()
                    .left(px(5.))
                    .top(px(7.))
                    .bottom(px(7.))
                    .w(px(3.))
                    .rounded(px(1.5))
                    .bg(ink),
            )
            .child(header);
        let mut height = 37.;
        let text = &goal.objective;
        if !text.is_empty() {
            let run = w.text_style().to_run(text.len());
            let lines = w
                .text_system()
                .shape_text(
                    text.clone().into(),
                    px(12.),
                    &[run],
                    Some(px((width - 26.).max(1.))),
                    None,
                )
                .map(|lines| {
                    lines
                        .iter()
                        .map(|l| 1 + l.wrap_boundaries.len())
                        .sum::<usize>()
                })
                .unwrap_or(1)
                .max(1);
            let full = lines as f32 * 16.;
            let collapsed = full.min(32.);
            let limit = (f32::from(w.viewport_size().height) - occupied - 230.).clamp(32., 272.);
            let body = collapsed + (full.min(limit) - collapsed) * f;
            height += 6. + body;
            view = view.child(
                div()
                    .id("goal-objective")
                    .h(px(body))
                    .w_full()
                    .overflow_hidden()
                    .when(long, |s| {
                        s.cursor_pointer().on_click(cx.listener(move |v, _, _, cx| {
                            if v.selection == key {
                                v.toggle_goal(cx)
                            }
                        }))
                    })
                    .when(f >= 1. && full > limit, |s| {
                        s.overflow_y_scroll().track_scroll(&card.scroll)
                    })
                    .child(
                        div()
                            .text_size(px(12.))
                            .line_height(px(16.))
                            .text_color(p.muted)
                            .when(f == 0., |s| s.line_clamp(2))
                            .child(text.clone()),
                    ),
            ).when(f >= 1. && full > limit, |s| {
                s.child(Self::rail(&card.scroll, RailAxis::Vertical, p, cx))
            });
        }
        (height + 8., Some(view.h(px(height)).into_any_element()))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_goal(
        &mut self,
        text: Option<&str>,
        cx: &mut Context<Self>,
    ) {
        self.thread.snapshot.goal = text.map(|s| Goal {
            objective: s.to_string(),
            status: "active".into(),
            duration_label: None,
        });
        self.sync_goal();
        cx.notify()
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn goal_state(&self) -> Option<(String, bool)> {
        let card = &self.thread.goal;
        Some((card.current.as_ref()?.status.clone(), card.expanded))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn the_goal_toggle_counts_graphemes_like_swift_strings() {
        let text = "🧑‍💻".repeat(90);
        assert!(!expandable(&text));
        assert!(expandable(&format!("{text}好")));
    }
    #[test]
    fn expansion_survives_live_ticks_but_not_changes_of_thread_or_objective() {
        let mut c = Card::default();
        let goal = |text: &str| {
            Some(Goal {
                objective: text.into(),
                status: "paused".into(),
                duration_label: None,
            })
        };
        c.set(Some("a".into()), goal("A"));
        c.expanded = true;
        let mut tick = goal("A");
        tick.as_mut().unwrap().duration_label = Some("15m".into());
        c.set(Some("a".into()), tick);
        assert!(c.expanded);
        assert_eq!(c.paused(), Some("A"));
        c.set(Some("a".into()), goal("B"));
        assert!(!c.expanded);
        c.expanded = true;
        c.set(Some("b".into()), goal("B"));
        assert!(!c.expanded);
    }
}
