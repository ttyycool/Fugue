//! App-server approvals are docked immediately above the editor.
use super::*;
use crate::terminal::transcript::approval::{Approval, Decision, Kind};

#[derive(Default, Clone, Copy, Debug, Eq, PartialEq)]
enum Status {
    #[default]
    Ready,
    Sending,
    Unconfirmed,
    Answered,
}

#[derive(Default)]
pub(super) struct Card {
    pub(super) text: conversation::Timeline,
    status: Status,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    fixture: Option<Vec<serde_json::Value>>,
}

impl Card {
    pub(super) fn for_request(request: Option<&Approval>) -> Self {
        let Some(a) = request else {
            return Self::default();
        };
        let doc = markdown::Document {
            pieces: vec![markdown::Piece {
                text: a.detail.clone(),
                ..Default::default()
            }],
            ..Default::default()
        };
        Self {
            text: conversation::Timeline::document(doc),
            ..Default::default()
        }
    }
    fn begin(&mut self) -> bool {
        if matches!(self.status, Status::Sending | Status::Answered) {
            return false;
        }
        self.status = Status::Sending;
        true
    }
}

pub(super) fn shield(ink: Hsla, fg: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::fill();
            path.move_to(at(6., 0.));
            for (x, y) in [
                (11.5, 2.),
                (11.2, 7.),
                (10., 9.5),
                (8.5, 11.),
                (6., 12.5),
                (3.5, 11.),
                (2., 9.5),
                (0.8, 7.),
                (0.5, 2.),
            ] {
                path.line_to(at(x, y));
            }
            path.close();
            if let Ok(p) = path.build() {
                w.paint_path(p, ink);
            }
            let mut mark = gpui::PathBuilder::stroke(px(1.45));
            for (a, b) in [(2.75, 7.), (8., 9.5)] {
                mark.move_to(at(6., a));
                mark.line_to(at(6., b));
            }
            if let Ok(p) = mark.build() {
                w.paint_path(p, fg);
            }
        },
    )
    .w(px(12.))
    .h(px(13.))
}

fn rows(value: &str, width: f32, mono: bool, w: &Window) -> f32 {
    let mut run = w.text_style().to_run(value.len());
    if mono {
        run.font.family = "Consolas".into();
    }
    let size = if mono { 12. } else { 11.5 };
    w.text_system()
        .shape_text(
            value.to_owned().into(),
            px(size),
            &[run],
            Some(px(width.max(1.))),
            None,
        )
        .map(|lines| {
            lines
                .iter()
                .map(|l| 1 + l.wrap_boundaries.len())
                .sum::<usize>()
                .max(1) as f32
        })
        .unwrap_or(1.)
}
fn label(choice: Decision, zh: bool) -> &'static str {
    match (choice, zh) {
        (Decision::Once, true) => "允许一次",
        (Decision::Once, false) => "Allow once",
        (Decision::Session, true) => "本会话允许",
        (Decision::Session, false) => "Allow for session",
        (Decision::Decline, true) => "拒绝",
        (Decision::Decline, false) => "Decline",
        (Decision::Cancel, true) => "取消",
        (Decision::Cancel, false) => "Cancel",
    }
}
fn title(kind: Kind, zh: bool) -> &'static str {
    match (kind, zh) {
        (Kind::Command, true) => "请求执行终端命令",
        (Kind::Command, false) => "Run a terminal command",
        (Kind::Files, true) => "请求修改工作区文件",
        (Kind::Files, false) => "Edit workspace files",
        (Kind::Permissions, true) => "请求沙箱之外的权限",
        (Kind::Permissions, false) => "Request additional permissions",
    }
}

impl Agents {
    fn decide(&mut self, instance: uuid::Uuid, choice: Decision, cx: &mut Context<Self>) {
        let Some(a) = self.thread.snapshot.approval.as_ref() else {
            return;
        };
        if a.instance != instance || !a.choices.contains(&choice) {
            return;
        }
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.thread.approval.fixture.is_some() {
            if self.thread.approval.begin() {
                self.thread
                    .approval
                    .fixture
                    .as_mut()
                    .unwrap()
                    .push(a.params("block:focus", choice).unwrap());
                cx.notify();
            }
            return;
        }
        let Some(target) = self.thread.target.clone() else {
            return;
        };
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        if pane.transcript_target().as_ref() != Some(&target) || !self.thread.approval.begin() {
            return;
        }
        let request = a.clone();
        let key = self.selection;
        cx.notify();
        let job = crate::remote::runtime().spawn_blocking(move || {
            pane.transcript_target().as_ref() == Some(&target) && target.respond(&request, choice)
        });
        cx.spawn(async move |weak, cx| {
            let ok = job.await.unwrap_or(false);
            let _ = weak.update(cx, |v, cx| {
                if v.selection == key {
                    v.finish_decision(instance, ok, cx);
                }
            });
        })
        .detach();
    }
    fn finish_decision(&mut self, instance: uuid::Uuid, ok: bool, cx: &mut Context<Self>) {
        if self
            .thread
            .snapshot
            .approval
            .as_ref()
            .is_none_or(|a| a.instance != instance)
        {
            return;
        }
        self.thread.approval.status = if ok {
            Status::Answered
        } else {
            Status::Unconfirmed
        };
        // Retire any older read so it cannot put an answered card back.
        self.thread.pending = None;
        self.thread.loaded = None;
        self.read_current(cx);
        cx.notify();
    }
    pub(super) fn approval_card(
        &self,
        width: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let Some(a) = self.thread.snapshot.approval.as_ref() else {
            return (0., None);
        };
        let status = self.thread.approval.status;
        if status == Status::Answered {
            return (0., None);
        }
        let zh = self.language.is_chinese();
        let dark = self.theme.dark;
        let color = |light, night| Hsla::from(rgb(if dark { night } else { light }));
        let amber = color(0xd97706, 0xfbbf24);
        let red = color(0xdc2626, 0xf87171);
        let available = width - 34.;
        let reason_h = a
            .reason
            .as_ref()
            .map_or(0., |s| rows(s, available, false, w) * 16. + 9.);
        let detail_h = rows(&a.detail, available - 22., true, w) * 17. + 16.;
        let body_h =
            (detail_h + reason_h).min((f32::from(w.viewport_size().height) * 0.2).max(65.));
        let stacked = available < 320. && a.choices.len() > 2;
        let buttons_h = if stacked {
            a.choices.len() as f32 * 35. - 6.
        } else {
            29.
        };
        let failed = status == Status::Unconfirmed;
        let card_h = 26. + 16. + 9. + body_h + 9. + buttons_h + if failed { 25. } else { 0. };
        let mut body = div()
            .id(gpui::ElementId::Name(
                format!("approval-body-{}", a.instance).into(),
            ))
            .w_full()
            .h(px(body_h))
            .flex_shrink_0()
            .overflow_y_scroll()
            .whitespace_normal()
            .child(
                div()
                    .w_full()
                    .py(px(7.))
                    .px(px(10.))
                    .rounded(px(8.))
                    .bg(color(0xf7f8fa, 0x111215))
                    .border_1()
                    .border_color(p.selected)
                    .font_family("Consolas")
                    .text_size(px(12.))
                    .line_height(px(17.))
                    .text_color(p.ink)
                    .child(self.approval_detail(p, cx)),
            );
        if let Some(reason) = &a.reason {
            body = body.child(
                div()
                    .mt(px(9.))
                    .text_size(px(11.5))
                    .line_height(px(16.))
                    .text_color(p.muted)
                    .child(reason.clone()),
            );
        }
        let mut buttons = div()
            .flex()
            .flex_shrink_0()
            .gap(px(8.))
            .h(px(buttons_h))
            .when(stacked, |s| s.flex_col().gap(px(6.)));
        let instance = a.instance;
        let busy = status == Status::Sending;
        for &choice in &a.choices {
            let primary = choice == Decision::Once;
            let (fg, bg, border) = match choice {
                Decision::Once => (
                    color(0xffffff, 0x0a0a0c),
                    color(0x141518, 0xf3f4f6),
                    p.ink.opacity(0.),
                ),
                Decision::Session => (p.ink, p.hover, p.ink.opacity(0.14)),
                _ => (red, red.opacity(0.10), red.opacity(0.3)),
            };
            buttons = buttons.child(
                div()
                    .id(gpui::ElementId::Name(
                        format!("approval-{instance}-{choice:?}").into(),
                    ))
                    .h(px(29.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .px(px(12.))
                    .rounded(px(8.))
                    .border_1()
                    .border_color(border)
                    .text_size(px(12.))
                    .text_color(fg)
                    .bg(bg)
                    .font_weight(if primary {
                        gpui::FontWeight::SEMIBOLD
                    } else {
                        gpui::FontWeight::MEDIUM
                    })
                    .child(label(choice, zh))
                    .when(busy, |s| s.opacity(0.5))
                    .when(!busy, |s| {
                        s.cursor_pointer()
                            .hover(|s| s.opacity(0.82))
                            .active(|s| s.opacity(0.67))
                            .on_click(
                                cx.listener(move |v, _, _, cx| v.decide(instance, choice, cx)),
                            )
                    }),
            );
        }
        if a.choices.is_empty() {
            buttons = buttons
                .items_center()
                .text_size(px(12.))
                .text_color(p.muted)
                .child(if zh {
                    "请在终端中处理此请求"
                } else {
                    "Review this request in the terminal"
                });
        }
        let card = div()
            .relative()
            .w(px(width))
            .h(px(card_h))
            .flex()
            .flex_col()
            .gap(px(9.))
            .pl(px(18.))
            .pr(px(14.))
            .py(px(12.))
            .mb(px(8.))
            .bg(p.raised())
            .border_1()
            .border_color(amber.opacity(0.45))
            .rounded(px(12.))
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., if dark { 0.3 } else { 0.06 }),
                offset: gpui::point(px(0.), px(2.)),
                blur_radius: px(10.),
                spread_radius: px(0.),
            }])
            .child(
                div()
                    .absolute()
                    .left(px(8.))
                    .top(px(10.))
                    .bottom(px(10.))
                    .w(px(3.))
                    .rounded_full()
                    .bg(amber),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .h(px(16.))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(11.5))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(amber)
                    .child(shield(amber, p.raised()))
                    .child(div().flex_1().min_w_0().truncate().child(format!(
                        "{} · {}",
                        a.provider,
                        title(a.kind, zh)
                    )))
                    .when(busy, |s| {
                        s.child(if zh { "提交中…" } else { "Sending…" })
                    }),
            )
            .child(body)
            .when(failed, |s| {
                s.child(
                    div()
                        .h(px(16.))
                        .text_size(px(11.5))
                        .text_color(red)
                        .child(if zh {
                            "未能确认，请先核对终端状态。"
                        } else {
                            "Reply unconfirmed. Check the terminal."
                        }),
                )
            })
            .child(buttons);
        (card_h + 8., Some(card.into_any_element()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn duplicate_clicks_and_acknowledged_requests_cannot_submit_again() {
        let mut card = Card::default();
        assert!(card.begin());
        assert!(!card.begin());
        card.status = Status::Answered;
        assert!(!card.begin());
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_approval(&mut self, stage: u8, cx: &mut Context<Self>) {
        use serde_json::json;
        let pending = match stage {
            1 => {
                json!({"kind":"command","id":7,"command":"git status --short","reason":"Check the working tree before editing."})
            }
            2 => {
                json!({"kind":"file_change","id":"7","grant_root":"D:/Meridian/app","reason":"Update the layout and window controls."})
            }
            _ => {
                json!({"kind":"permissions","id":7,"permissions":{"network":{"enabled":true}},"reason":"Download the public test fixtures.","available_decisions":["accept","cancel"]})
            }
        };
        let instance = uuid::Uuid::new_v4();
        let state = crate::terminal::transcript::composer::Snapshot::read(&json!({
            "source":"track_a_app_server","conversation_id":"hosted-fixture","approval":{"message":"review"},
            "composer":{"provider":"codex","thread_id":"hosted-fixture","model":"codex","reasoning_effort":"medium",
            "token_usage":{"last":{"totalTokens":45000},"modelContextWindow":100000},
            "plan":[{"step":"Review window layout","status":"in_progress"},{"step":"Run checks","status":"pending"}],
            "request":{"instance":instance,"pending":pending}}
        }));
        let previous = self.thread.snapshot.approval.as_ref().map(|r| r.instance);
        self.set_thread_snapshot(state, cx);
        self.thread.approval.fixture = Some(vec![]);
        if let Some(old) = previous {
            self.finish_decision(old, true, cx);
            self.decide(old, Decision::Once, cx);
            assert_eq!(self.thread.approval.status, Status::Ready);
            assert!(self.thread.approval.fixture.as_ref().unwrap().is_empty());
        }
        self.sync(cx);
    }
    pub(in crate::workspace_view) fn check_approval(
        &mut self,
        expected: &str,
        ok: bool,
        cx: &mut Context<Self>,
    ) {
        let r = self.thread.snapshot.approval.as_ref().unwrap();
        let instance = r.instance;
        assert_eq!(self.thread.approval.status, Status::Sending);
        let values = self.thread.approval.fixture.as_ref().unwrap();
        assert_eq!(values.len(), 1);
        assert_eq!(values[0]["decision"], expected);
        assert_eq!(values[0]["expected_request_instance"], instance.to_string());
        assert_eq!(values[0]["expected_thread_id"], "hosted-fixture");
        self.finish_decision(instance, ok, cx);
        assert_eq!(
            self.thread.approval.status,
            if ok {
                Status::Answered
            } else {
                Status::Unconfirmed
            }
        );
    }
    pub(in crate::workspace_view) fn approval_selected(&self) -> bool {
        self.thread.approval.text.has_selection()
    }
}
