//! The Windows development build has no signed release feed. As in
//! FugueAppUpdater, an explicit check surfaces the configuration error for
//! six seconds, shared between all workspaces and the About window.
use super::*;
use restore::restart::Kind;
use std::time::Instant;

pub(super) const MESSAGE: &str = "This build of Fugue has no update feed configured.";
const LIFETIME: Duration = Duration::from_secs(6);

#[derive(Default)]
struct State {
    started: Option<Instant>,
}
impl gpui::Global for State {}
pub(super) fn observe<T: 'static>(cx: &mut Context<T>) {
    cx.observe_global::<State>(|_, cx| cx.notify()).detach();
}
pub(super) fn visible(cx: &gpui::App) -> bool {
    cx.try_global::<State>()
        .is_some_and(|s| s.started.is_some())
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
pub(super) fn started(cx: &gpui::App) -> Option<Instant> {
    cx.try_global::<State>().and_then(|s| s.started)
}
pub(super) fn check(cx: &mut gpui::App) {
    let started = Instant::now();
    cx.set_global(State {
        started: Some(started),
    });
    cx.spawn(async move |cx| {
        cx.background_executor().timer(LIFETIME).await;
        let _ = cx.update(|cx| {
            // A retry owns its own timeout.
            if cx.global::<State>().started == Some(started) {
                dismiss(cx);
            }
        });
    })
    .detach();
}
pub(super) fn dismiss(cx: &mut gpui::App) -> bool {
    if !visible(cx) {
        return false;
    }
    cx.set_global(State::default());
    true
}

#[derive(Default)]
pub(super) struct Transition {
    recovery: Option<Kind>,
    progress: f32,
    velocity: f32,
    last: Option<Instant>,
    #[cfg(feature = "visual-tests")]
    pub(super) intermediate: bool,
}

impl Transition {
    pub(super) fn frame(&mut self, showing: bool, motion: Motion, w: &mut Window) -> f32 {
        if self.step(showing, motion != Motion::Off && !crate::config::reduce_motion(), Instant::now()) {
            w.request_animation_frame();
        }
        self.progress.clamp(0., 1.)
    }

    fn step(&mut self, target: bool, animate: bool, now: Instant) -> bool {
        let goal = if target { 1. } else { 0. };
        if !animate || (self.progress == goal && self.velocity == 0.) {
            self.progress = goal;
            self.velocity = 0.;
            self.last = None;
            return false;
        }
        let elapsed = self
            .last
            .replace(now)
            .map_or(0., |start| now.duration_since(start).as_secs_f32());
        // Exact underdamped response. Preserve velocity when dismissing mid-flight.
        let omega = std::f32::consts::TAU / 0.24;
        let decay = omega * 0.92;
        let damped = (omega * omega - decay * decay).sqrt();
        let (sin, cos) = (elapsed * damped).sin_cos();
        let envelope = (-decay * elapsed).exp();
        let x = self.progress - goal;
        let v = self.velocity;
        self.progress = goal + envelope * (x * cos + (v + decay * x) * sin / damped);
        self.velocity = envelope * (v * cos - (decay * v + omega * omega * x) * sin / damped);
        #[cfg(feature = "visual-tests")]
        if self.progress > 0.01 && self.progress < 0.99 {
            self.intermediate = true;
        }
        if (self.progress - goal).abs() < 0.0005 && self.velocity.abs() < 0.02 {
            self.progress = goal;
            self.velocity = 0.;
            self.last = None;
            return false;
        }
        true
    }
}

// WorkspaceView positions all interactive notices in the same overlay.
pub(super) fn layer(pos: u8, progress: f32) -> gpui::Div {
    layer_with_height(pos, progress, 56.)
}

pub(super) fn layer_with_height(pos: u8, progress: f32, height: f32) -> gpui::Div {
    let pos = pos.min(5);
    let offset = height * (1. - progress);
    div()
        .absolute()
        .left(px(12.))
        .right(px(12.))
        .flex()
        .opacity(progress)
        .when(pos < 3, |d| d.top(px(60. - offset)))
        .when(pos >= 3, |d| d.bottom(px(12. - offset)))
        .when(pos % 3 == 1, |d| d.justify_center())
        .when(pos % 3 == 2, |d| d.justify_end())
}

struct Detail {
    message: SharedString,
    theme: crate::theme::ThemeColors,
}
impl Render for Detail {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div()
            .max_w(px(280.))
            .px(px(8.))
            .py(px(5.))
            .rounded(px(5.))
            .shadow_sm()
            .bg(self.theme.raised_surface)
            .text_color(self.theme.foreground)
            .border_1()
            .border_color(self.theme.border)
            .text_size(px(11.))
            .line_height(px(14.))
            .child(self.message.clone())
    }
}
pub(super) fn detail(
    message: impl Into<SharedString>,
    theme: crate::theme::ThemeColors,
    cx: &mut gpui::App,
) -> gpui::AnyView {
    cx.new(|_| Detail {
        message: message.into(),
        theme,
    })
    .into()
}

fn warning() -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        |b, _, w, _| {
            let p = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::fill();
            path.move_to(p(9., 1.));
            path.line_to(p(17.5, 16.));
            path.line_to(p(0.5, 16.));
            path.close();
            if let Ok(path) = path.build() {
                w.paint_path(path, rgb(0xff9500));
            }
            for (y, h) in [(6., 5.), (12.5, 1.5)] {
                w.paint_quad(gpui::fill(
                    gpui::Bounds::new(p(8.1, y), gpui::size(px(1.8), px(h))),
                    rgb(0xffffff),
                ));
            }
        },
    )
    .size(px(18.))
    .flex_shrink_0()
}
impl FugueWorkspace {
    pub(super) fn workspace_notice(
        &mut self,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        if let Some(el) = self.link_notice(w, cx) {
            self.update_notice = Default::default();
            self.command_notice = Default::default();
            return Some(el);
        }
        if let Some(el) = self.render_command_notice(w, cx) {
            self.update_notice = Default::default();
            return Some(el);
        }
        let update = visible(cx);
        let recovery = self.recovery_kind(cx).filter(|_| !update);
        let showing = update || recovery.is_some();
        if showing {
            self.update_notice.recovery = recovery;
        }
        let progress = self.update_notice.frame(showing, self.prefs.motion, w);
        if progress == 0. {
            return self.status_notice(w);
        }
        let t = self.theme();
        // Keep the outgoing text mounted until the spring has settled.
        let kind = self.update_notice.recovery;
        let (title, body, action) =
            kind.map(Kind::labels)
                .unwrap_or(("Fugue Update Failed", MESSAGE, Some("Retry")));
        let message = self.tr(body);
        let recover_id = self.active_session;
        let recovery_icon = div()
            .ml(px(3.))
            .size(px(18.))
            .rounded_full()
            .flex()
            .items_center()
            .justify_center()
            .bg(t.accent_solid)
            .text_color(rgb(0xffffff))
            .text_size(px(15.))
            .line_height(px(18.))
            .child("↻");
        let icon = if kind.is_some() {
            recovery_icon.into_any_element()
        } else {
            warning().into_any_element()
        };
        let pill = div()
            .id("update-error")
            .occlude()
            .rounded_full()
            .p(px(12.))
            .gap(px(10.))
            .bg(t.raised_surface)
            .border_1()
            .border_color(t.border)
            .flex()
            .items_center()
            .max_w(px(if kind.is_some() { 640. } else { 560. }))
            .min_w_0()
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., 0.12),
                blur_radius: px(12.),
                spread_radius: px(0.),
                offset: gpui::point(px(0.), px(4.)),
            }])
            .text_color(t.foreground)
            .child(icon)
            .child(
                div()
                    .min_w_0()
                    .max_w(px(if kind.is_some() { 260. } else { 240. }))
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .font_weight(FontWeight::MEDIUM)
                            .text_size(px(12.))
                            .line_height(px(15.))
                            .child(self.tr(title)),
                    )
                    .when(!body.is_empty(), |d| {
                        d.child(
                            div()
                                .when(kind.is_none(), |d| d.truncate())
                                .when(kind.is_some(), |d| d.line_clamp(2))
                                .text_size(px(11.))
                                .line_height(px(14.))
                                .text_color(t.secondary)
                                .id("update-message")
                                .tooltip(move |_, cx| detail(message, t, cx))
                                .child(message),
                        )
                    }),
            )
            .when_some(action, |d, action| {
                d.child(
                    div()
                        .id("retry-update")
                        .rounded_full()
                        .flex_shrink_0()
                        .text_size(px(12.))
                        .line_height(px(15.))
                        .px(px(9.))
                        .py(px(4.))
                        .when(kind.is_some(), |d| d.font_weight(FontWeight::MEDIUM))
                        .bg(if kind.is_some() {
                            t.accent_alpha(0.18)
                        } else {
                            t.fg_alpha(0.055)
                        })
                        .hover(|s| {
                            s.bg(if kind.is_some() {
                                t.accent_alpha(0.26)
                            } else {
                                t.hover_fill()
                            })
                        })
                        .child(self.tr(action))
                        .on_click(cx.listener(move |v, _, w, cx| {
                            if kind.is_some() {
                                if v.active_session != recover_id || v.recovery_kind(cx) != kind {
                                    return;
                                }
                                v.recover_session(cx);
                            } else if update {
                                check(cx);
                            }
                            v.focus_handle.focus(w);
                        })),
                )
            })
            .when(kind != Some(Kind::Busy), |d| {
                d.child(
                    div()
                        .id("dismiss-update")
                        .flex_shrink_0()
                        .size(px(22.))
                        .rounded_full()
                        .flex()
                        .justify_center()
                        .items_center()
                        .hover(|s| s.bg(t.hover_fill()))
                        .text_color(t.secondary)
                        .text_size(px(16.))
                        .child("×")
                        .on_click(cx.listener(move |v, _, w, cx| {
                            if kind.is_some() {
                                if v.active_session != recover_id || v.recovery_kind(cx) != kind {
                                    return;
                                }
                                v.dismiss_recovery(cx);
                                cx.notify();
                            } else {
                                dismiss(cx);
                            }
                            v.focus_handle.focus(w);
                        })),
                )
            });
        Some(
            layer(self.prefs.notifications.position, progress)
                .child(pill)
                .into_any_element(),
        )
    }
}

#[test]
fn update_notice_spring_interrupts_and_respects_reduced_motion() {
    let start = Instant::now();
    let mut a = Transition::default();
    assert!(a.step(true, true, start));
    assert!(a.step(true, true, start + Duration::from_millis(52)));
    assert!((0.2..0.7).contains(&a.progress));
    let (position, velocity) = (a.progress, a.velocity);
    assert!(a.step(false, true, start + Duration::from_millis(52)));
    assert_eq!((a.progress, a.velocity), (position, velocity));
    assert!(!a.step(false, true, start + Duration::from_secs(1)));
    assert_eq!(a.progress, 0.);
    assert!(!a.step(true, false, start + Duration::from_secs(2)));
    assert_eq!(a.progress, 1.);
}
