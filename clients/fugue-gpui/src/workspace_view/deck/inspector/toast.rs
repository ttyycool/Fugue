//! Bottom confirmation used by the file and image copy actions.
use super::*;

const HOLD: Duration = Duration::from_millis(2400);
const FADE: Duration = Duration::from_millis(160);

#[derive(Clone, Copy)]
pub(in crate::workspace_view::deck) enum Copied {
    File,
    Picture,
    Path,
    Directory,
    Terminal,
    Link,
}
#[derive(Clone, Copy)]
enum Notice {
    Copied(Copied),
    LocalAttachments,
    RemoteDrop,
    MoveFailed,
    PinFailed,
}
pub(super) struct Toast {
    start: Instant,
    kind: Notice,
}
fn fraction(age: Duration, animated: bool) -> f32 {
    if !animated {
        return if age < HOLD { 1. } else { 0. };
    }
    let t = age.min((HOLD + FADE).saturating_sub(age));
    Motion::ease_in_out((t.as_secs_f32() / FADE.as_secs_f32()).min(1.))
}

impl Agents {
    pub(in crate::workspace_view::deck) fn copy_preview(
        &mut self,
        item: gpui::ClipboardItem,
        kind: Copied,
        cx: &mut Context<Self>,
    ) {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let item = if matches!(
            std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),
            Ok("agents-only"
                | "agents-switch"
                | "agents-context"
                | "agents-links"
                | "agents-sidebar"
                | "agents-pictures")
        ) {
            self.inspector.test_copy = Some(item);
            None
        } else {
            Some(item)
        };
        #[cfg(not(all(windows, debug_assertions, feature = "visual-tests")))]
        let item = Some(item);
        if let Some(item) = item {
            cx.write_to_clipboard(item);
        }
        self.notify_deck(Notice::Copied(kind), cx);
    }
    pub(in crate::workspace_view::deck) fn local_attachment_notice(
        &mut self,
        cx: &mut Context<Self>,
    ) {
        self.notify_deck(Notice::LocalAttachments, cx);
    }
    pub(in crate::workspace_view::deck) fn remote_drop_notice(&mut self, cx: &mut Context<Self>) {
        self.notify_deck(Notice::RemoteDrop, cx);
    }
    pub(in crate::workspace_view::deck) fn pin_failed(&mut self, cx: &mut Context<Self>) {
        self.notify_deck(Notice::PinFailed, cx);
    }
    pub(in crate::workspace_view::deck) fn move_failed(&mut self, cx: &mut Context<Self>) {
        self.notify_deck(Notice::MoveFailed, cx);
    }
    fn notify_deck(&mut self, kind: Notice, cx: &mut Context<Self>) {
        let start = Instant::now();
        self.inspector.toast = Some(Toast { start, kind });
        cx.notify();
        cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(HOLD).await;
            let _ = weak.update(cx, |v, cx| {
                if v.inspector.toast.as_ref().is_some_and(|t| t.start == start) {
                    cx.notify();
                }
            });
        })
        .detach();
    }
    pub(in crate::workspace_view::deck) fn preview_toast(
        &mut self,
        p: Palette,
        w: &mut Window,
    ) -> Option<gpui::AnyElement> {
        let toast = self.inspector.toast.as_ref()?;
        let animated = self.motion != Motion::Off && !crate::config::reduce_motion();
        let age = toast.start.elapsed();
        if age >= HOLD + if animated { FADE } else { Duration::ZERO } {
            self.inspector.toast = None;
            return None;
        }
        if animated && (age < FADE || age >= HOLD) {
            w.request_animation_frame();
        }
        let amount = fraction(age, animated);
        let zh = self.language.is_chinese();
        let label = match toast.kind {
            Notice::PinFailed if zh => "无法保存置顶设置",
            Notice::PinFailed => "Could not save pinned tabs.",
            Notice::MoveFailed if zh => "标签页移动失败，请重试",
            Notice::MoveFailed => "Could not move the tab. Try again.",
            Notice::RemoteDrop if zh => "远端主机上的对话暂不支持附件",
            Notice::RemoteDrop => "Remote conversations don’t support attachments yet.",
            Notice::LocalAttachments if zh => "附件只能发给本机上的对话，请先移除附件",
            Notice::LocalAttachments => "Remove local attachments before sending to a remote host.",
            Notice::Copied(kind) => match (kind, zh) {
                (Copied::Picture, true) => "已复制图片",
                (Copied::Picture, false) => "Image copied",
                (Copied::File, true) => "已复制文件内容",
                (Copied::File, false) => "File contents copied",
                (Copied::Directory, true) => "已复制目录路径",
                (Copied::Directory, false) => "Directory path copied",
                (Copied::Path, true) => "已复制路径",
                (Copied::Path, false) => "Path copied",
                (Copied::Terminal, true) => "已复制终端输出",
                (Copied::Terminal, false) => "Terminal output copied",
                (Copied::Link, true) => "已复制链接",
                (Copied::Link, false) => "Link copied",
            },
        };
        let local_only = matches!(toast.kind, Notice::LocalAttachments | Notice::RemoteDrop | Notice::MoveFailed | Notice::PinFailed);
        let dark = self.theme.dark;
        let c = colors(dark);
        Some(
            div()
                .absolute()
                .bottom(px(22. - 58. * (1. - amount)))
                .left_0()
                .w_full()
                .flex()
                .justify_center()
                .opacity(amount)
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(7.))
                        .px(px(14.))
                        .py(px(8.))
                        .rounded_full()
                        .bg(c.raised.opacity(0.96))
                        .border_1()
                        .border_color(if dark {
                            hsla(0., 0., 1., 0.18)
                        } else {
                            hsla(0., 0., 0., 0.14)
                        })
                        .shadow(vec![gpui::BoxShadow {
                            color: hsla(0., 0., 0., if dark { 0.45 } else { 0.14 }),
                            offset: gpui::point(px(0.), px(4.)),
                            blur_radius: px(14.),
                            spread_radius: px(0.),
                        }])
                        .text_size(px(12.5))
                        .font_weight(FontWeight::MEDIUM)
                        .line_height(px(16.))
                        .text_color(p.ink)
                        .child(
                            div()
                                .size(px(13.))
                                .rounded_full()
                                .bg(if local_only {
                                    Hsla::from(rgb(0xd97706))
                                } else {
                                    c.green
                                })
                                .flex()
                                .items_center()
                                .justify_center()
                                .text_color(gpui::white())
                                .text_size(px(10.))
                                .line_height(px(12.))
                                .child(if local_only { "!" } else { "✓" }),
                        )
                        .child(label),
                )
                .into_any_element(),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn take_preview_copy(&mut self) -> Option<gpui::ClipboardItem> {
        self.inspector.test_copy.take()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn copy_confirmation_enters_holds_exits_and_respects_reduced_motion() {
        assert_eq!(fraction(Duration::ZERO, true), 0.);
        assert!((fraction(FADE / 2, true) - 0.5).abs() < 0.01);
        assert_eq!(fraction(HOLD, true), 1.);
        assert!((fraction(HOLD + FADE / 2, true) - 0.5).abs() < 0.01);
        assert_eq!(fraction(HOLD + FADE, true), 0.);
        assert_eq!(fraction(Duration::ZERO, false), 1.);
        assert_eq!(fraction(HOLD, false), 0.);
    }
}
