//! Docked plan and context usage from the current transcript revision.
use super::*;
use crate::terminal::transcript::composer::Usage;
use std::f32::consts::TAU;

// Plan is a preference for the next hosted turn. It is independent of
// whether the previous turn published a checklist or the user folded it.
#[derive(Default)]
pub(super) struct Modes {
    threads: HashMap<Option<Uuid>, std::collections::HashSet<String>>,
}

impl Modes {
    pub(super) fn enabled(&self, host: Option<Uuid>, thread: &str) -> bool {
        self.threads.get(&host).is_some_and(|set| set.contains(thread))
    }

    fn toggle(&mut self, host: Option<Uuid>, thread: &str) {
        let set = self.threads.entry(host).or_default();
        if !set.remove(thread) {
            set.insert(thread.to_owned());
        }
    }
}

#[derive(Default)]
pub(super) struct Checklist {
    manual: Option<bool>,
    pub(super) transition: Option<transition::Expansion>,
    rotation: Option<Instant>,
}

impl Checklist {
    fn expanded(&self, gated: bool) -> bool {
        self.manual.unwrap_or(!gated)
    }
    fn progress(&self, gated: bool, animate: bool) -> f32 {
        transition::Expansion::frame(self.transition, self.expanded(gated), animate).0
    }
    fn toggle(&mut self, gated: bool, animate: bool) {
        self.transition = animate.then(|| transition::Expansion::start(self.progress(gated, true), 0.14));
        self.manual = Some(!self.expanded(gated));
    }
    pub(super) fn set_active(&mut self, active: bool) {
        if active {
            self.rotation.get_or_insert_with(Instant::now);
        } else {
            self.rotation = None;
        }
    }
}

pub(super) fn arc(d: f32, width: f32, ink: Hsla, offset: f32, amount: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            if amount <= 0. {
                return;
            }
            let mut path = gpui::PathBuilder::stroke(px(width));
            let r = (d - width) * 0.5;
            let segments = (amount * 48.).ceil() as usize;
            for i in 0..=segments {
                let angle = TAU * (offset + amount * i as f32 / segments as f32);
                let q = b.origin
                    + gpui::point(px(d * 0.5 + r * angle.sin()), px(d * 0.5 - r * angle.cos()));
                if i == 0 {
                    path.move_to(q);
                } else {
                    path.line_to(q);
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    )
    .size(px(d))
}

pub(super) fn checklist_icon(ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let pt = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.15));
            for y in [3., 9.] {
                path.move_to(pt(0.5, y));
                path.line_to(pt(2., y + 1.5));
                path.line_to(pt(4.5, y - 1.5));
                path.move_to(pt(6., y));
                path.line_to(pt(13., y));
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    )
    .w(px(14.))
    .h(px(12.))
}

pub(super) fn plan_icon(ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let pt = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.1));
            path.move_to(pt(2.5, 1.));
            path.line_to(pt(11.5, 1.));
            path.curve_to(pt(13.5, 3.), pt(13.5, 1.));
            path.line_to(pt(13.5, 9.));
            path.curve_to(pt(11.5, 11.), pt(13.5, 11.));
            path.line_to(pt(2.5, 11.));
            path.curve_to(pt(0.5, 9.), pt(0.5, 11.));
            path.line_to(pt(0.5, 3.));
            path.curve_to(pt(2.5, 1.), pt(0.5, 1.));
            path.close();
            for y in [4.3, 7.7] {
                path.move_to(pt(3., y));
                path.line_to(pt(4.3, y));
                path.move_to(pt(6., y));
                path.line_to(pt(11., y));
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    )
    .w(px(14.))
    .h(px(12.))
}

impl Agents {
    pub(super) fn plan_control(&self, p: Palette, cx: &Context<Self>) -> Option<gpui::AnyElement> {
        if self.pending_tab().is_some() || self.handoff_tab().is_some() {
            return None;
        }
        let owner = self.selection?;
        let thread = self.thread.snapshot.hosted.clone()?;
        let on = self.composer.plans.enabled(owner.host, &thread);
        let ink = if on { p.accent() } else { p.muted };
        let theme = self.theme;
        let tip = match (self.language.is_chinese(), on) {
            (true, true) => "Plan 协作规划模式已开启（只规划不直接改动）",
            (true, false) => "开启 Plan 协作规划模式",
            (false, true) => "Plan mode is on. The next turn will plan without making changes.",
            (false, false) => "Plan the next turn before making changes",
        };
        Some(
            div()
                .id("agent-plan-mode")
                .flex()
                .flex_shrink_0()
                .items_center()
                .gap(px(5.))
                .px(px(8.))
                .h(px(28.))
                .rounded(px(8.))
                .when(on, |s| s.bg(p.selected))
                .when(!on, |s| s.hover(move |s| s.bg(p.hover)))
                .text_color(ink)
                .text_size(px(12.5))
                .font_weight(FontWeight::MEDIUM)
                .child(plan_icon(ink))
                .child("Plan")
                .tooltip(move |_, cx| super::super::update_notice::detail(tip, theme, cx))
                .on_click(cx.listener(move |v, _, _, cx| {
                    if v.selection == Some(owner)
                        && v.thread.snapshot.hosted.as_ref() == Some(&thread)
                        && v.handoff_tab().is_none()
                        && v.pending_tab().is_none()
                    {
                        v.composer.plans.toggle(owner.host, &thread);
                        cx.notify();
                    }
                    cx.stop_propagation();
                }))
                .into_any_element(),
        )
    }

    pub(super) fn usage_meter(&self, p: Palette, compact: bool) -> Option<gpui::AnyElement> {
        let u = self.thread.snapshot.usage?;
        let f = u.fraction().unwrap_or(0.25);
        let theme = self.theme;
        let ink = if f > 0.85 {
            p.amber()
        } else {
            p.accent()
        };
        let used = Usage::compact(u.used);
        let title = if self.language.is_chinese() {
            "上下文已用"
        } else {
            "Context used"
        };
        let tip = match u.total {
            Some(n) => format!("{title} {used} / {} ({})", Usage::compact(n), u.label()),
            None => format!("{title} {used} tokens"),
        };
        Some(
            div()
                .id("agent-token-usage")
                .flex()
                .flex_shrink_0()
                .items_center()
                .gap(px(5.))
                .px(px(6.))
                .h(px(28.))
                .child(
                    div()
                        .relative()
                        .size(px(13.))
                        .child(arc(13., 2., p.strong_border(), 0., 1.))
                        .child(
                            div()
                                .absolute()
                                .top_0()
                                .left_0()
                                .child(arc(13., 2., ink, 0., f)),
                        ),
                )
                .text_size(px(11.))
                .font_weight(gpui::FontWeight::MEDIUM)
                .text_color(p.tertiary())
                .when(!compact, |s| s.child(u.label()))
                .tooltip(move |_, cx| super::super::update_notice::detail(tip.clone(), theme, cx))
                .into_any_element(),
        )
    }

    pub(super) fn plan_card(
        &self,
        width: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let state = &self.thread.snapshot;
        if state.steps.is_empty() {
            return (0., None);
        }
        let steps = &state.steps;
        let plan = &self.thread.checklist;
        let gated = self.thread.prompt_gate_visible();
        let expanded = plan.expanded(gated);
        let animate = self.motion != Motion::Off && !crate::config::reduce_motion();
        let (f, running) = transition::Expansion::frame(plan.transition, expanded, animate);
        if running {
            w.request_animation_frame();
        }
        // The rows retain their size as the card opens. Reveal them by
        // clipping the stack instead of squeezing the individual labels.
        let rows = steps.len() as f32 * 19. - 4.;
        let visible = rows.min(f32::from(w.viewport_size().height) * 0.28);
        let height = 36. + (6. + visible) * f;
        let owner = self.selection;
        let done = steps.iter().filter(|s| s.done).count();
        let current = steps
            .iter()
            .find(|s| s.active)
            .or_else(|| steps.last())
            .unwrap();
        let header = div()
            .id("agent-plan-header")
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(7.))
            .h(px(17.))
            .line_height(px(16.))
            .cursor_pointer()
            .on_click(cx.listener(move |v, _, _, cx| {
                if v.selection == owner && !v.thread.snapshot.steps.is_empty() {
                    let gated = v.thread.prompt_gate_visible();
                    v.thread.checklist.toggle(gated, animate);
                    cx.notify();
                }
            }))
            .child(checklist_icon(p.accent()))
            .child(
                div()
                    .text_size(px(11.5))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(p.ink)
                    .child(if self.language.is_chinese() {
                        "执行计划"
                    } else {
                        "Plan"
                    }),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .px(px(6.))
                    .py(px(1.))
                    .rounded_full()
                    .bg(p.pill())
                    .font_family("Consolas")
                    .font_weight(FontWeight::MEDIUM)
                    .line_height(px(13.))
                    .text_size(px(10.5))
                    .text_color(p.muted)
                    .child(format!("{done}/{}", steps.len())),
            )
            .child(
                div()
                    .min_w_0()
                    .flex_1()
                    .truncate()
                    .text_size(px(11.5))
                    .text_color(p.tertiary())
                    .when(f < 1., |s| s.opacity(1. - f).child(current.title.clone())),
            )
            .child(todos::chevron(f, p.tertiary()));
        let mut card = div()
            .w(px(width))
            .h(px(height))
            .mb(px(8.))
            .px(px(12.))
            .py(px(8.5))
            .flex()
            .flex_col()
            .bg(p.card())
            .rounded(px(12.))
            .border_1()
            .border_color(p.card_border())
            .overflow_hidden()
            .child(header);
        if f > 0. {
            let rotation = match plan.rotation {
                Some(start) if animate && w.is_window_active() => {
                    w.request_animation_frame();
                    start.elapsed().as_secs_f32() % 1.
                }
                _ => 0.,
            };
            let mut body = div()
                .id("agent-plan-steps")
                .flex()
                .flex_col()
                .mt(px(6.))
                .gap(px(4.))
                .h(px(visible))
                .flex_shrink_0()
                .when(rows > visible && f == 1., |body| body.overflow_y_scroll())
                .opacity(f);
            for step in steps {
                let mut icon = div().size(px(14.)).flex().items_center().justify_center();
                icon = if step.done {
                    icon.child(
                        div()
                            .size(px(11.))
                            .rounded_full()
                            .bg(rgb(if self.theme.dark { 0x34d399 } else { 0x16a34a }))
                            .flex()
                            .items_center()
                            .justify_center()
                            .child(crate::chrome::toolbar::sized_glyph(
                                "switcher-check",
                                p.raised(),
                                false,
                                9.,
                            )),
                    )
                } else if step.active {
                    icon.child(arc(10., 1.5, p.accent(), rotation, 0.72))
                } else {
                    icon.child(arc(10., 1.2, p.tertiary().opacity(0.6), 0., 1.))
                };
                body = body.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(7.))
                        .h(px(15.))
                        .line_height(px(15.))
                        .flex_shrink_0()
                        .child(icon)
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .truncate()
                                .text_size(px(12.))
                                .text_color(p.muted)
                                .when(step.done, |s| s.line_through().text_color(p.tertiary()))
                                .child(step.title.clone()),
                        ),
                );
            }
            card = card.child(body);
        }
        (height + 8., Some(card.into_any_element()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn plan_preferences_follow_the_host_and_thread_instead_of_the_pane() {
        let mut modes = Modes::default();
        let remote = Some(Uuid::new_v4());
        modes.toggle(None, "thread-a");
        assert!(modes.enabled(None, "thread-a"));
        assert!(!modes.enabled(None, "thread-b"));
        assert!(!modes.enabled(remote, "thread-a"));
        modes.toggle(remote, "thread-a");
        modes.toggle(None, "thread-a");
        assert!(!modes.enabled(None, "thread-a"));
        assert!(modes.enabled(remote, "thread-a"));
    }
    #[test]
    fn gates_collapse_by_default_but_respect_the_readers_choice() {
        let mut ui = Checklist::default();
        assert!(ui.expanded(false));
        assert!(!ui.expanded(true));
        ui.toggle(true, false);
        assert_eq!(ui.progress(true, false), 1.);
        ui.toggle(false, true);
        assert_eq!(ui.progress(false, false), 0.);
        assert!(!ui.expanded(true));
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_hosted(
        &mut self,
        used: i64,
        gated: bool,
        working: bool,
        cx: &mut Context<Self>,
    ) {
        let state = if used < 0 {
            Default::default()
        } else {
            crate::terminal::transcript::composer::Snapshot::read(&serde_json::json!({
                "source":"track_a_app_server","conversation_id":"hosted-fixture",
                "activity":if working { "working" } else { "idle" },
                "approval":gated.then(||serde_json::json!({"id":"review"})),
                "composer":{"thread_id":"hosted-fixture","model":"codex","reasoning_effort":"medium",
                "provider":"codex","supports_access_mode":true,
                "permissions":{"approval_policy":"on-request","sandbox":"workspaceWrite"},
                "plan":[{"step":"检查终端会话","status":"completed"},{"step":"核对窗口边缘和圆角","status":"in_progress"},{"step":"整理验证结果","status":"pending"}],
                "token_usage":{"last":{"totalTokens":used},"modelContextWindow":100000},"service_tier":"default"}
            }))
        };
        self.set_thread_snapshot(state, cx);
        self.sync(cx);
    }
    pub(in crate::workspace_view) fn hosted_plan_on(&self) -> bool {
        self.hosted_target().unwrap().plan
    }

    pub(in crate::workspace_view) fn hosted_state(&self) -> (bool, String, Option<String>) {
        let s = &self.thread.snapshot;
        (
            self.thread.checklist.expanded(self.thread.prompt_gate_visible()),
            s.usage.unwrap().label(),
            self.hosted_target().unwrap().speed,
        )
    }
}
