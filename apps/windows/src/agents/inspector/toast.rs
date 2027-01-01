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
enum Notice {
    Download(String, bool),
    DownloadFailed(&'static str),
    Copied(Copied),
    AttachmentsElsewhere,
    AttachmentFailed(crate::terminal::remote_attachment::UploadError),
    MoveFailed,
    PinFailed,
    Side(&'static str),
}
pub(super) struct Toast {
    start: Instant,
    kind: Notice,
    hold: Duration,
}
impl Toast {
    fn next(previous: Option<&Toast>, kind: Notice, now: Instant) -> Self {
        let interval = match kind {
            Notice::Download(_, true) => Duration::from_secs(60),
            Notice::Download(_, false) => Duration::from_secs(4),
            Notice::DownloadFailed(_) | Notice::AttachmentFailed(_) => Duration::from_secs(5),
            _ => HOLD,
        };
        let start = previous.filter(|t| {
            matches!(t.kind, Notice::Download(_, true))
                && matches!(kind, Notice::Download(..) | Notice::DownloadFailed(_))
                && now < t.start + t.hold
        }).map_or(now, |t| t.start);
        Self { start, hold: now.duration_since(start) + interval, kind }
    }
}
fn fraction(age: Duration, hold: Duration, animated: bool) -> f32 {
    if !animated {
        return if age < hold { 1. } else { 0. };
    }
    let t = age.min((hold + FADE).saturating_sub(age));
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
    pub(in crate::workspace_view::deck) fn attachments_elsewhere_notice(
        &mut self,
        cx: &mut Context<Self>,
    ) {
        self.notify_deck(Notice::AttachmentsElsewhere, cx);
    }
    pub(in crate::workspace_view::deck) fn attachment_failed(
        &mut self,
        error: crate::terminal::remote_attachment::UploadError,
        cx: &mut Context<Self>,
    ) {
        self.notify_deck(Notice::AttachmentFailed(error), cx);
    }
    pub(in crate::workspace_view::deck) fn pin_failed(&mut self, cx: &mut Context<Self>) {
        self.notify_deck(Notice::PinFailed, cx);
    }
    pub(in crate::workspace_view::deck) fn move_failed(&mut self, cx: &mut Context<Self>) {
        self.notify_deck(Notice::MoveFailed, cx);
    }
    pub(in crate::workspace_view::deck) fn side_warning(&mut self, text: &'static str, cx: &mut Context<Self>) {
        self.notify_deck(Notice::Side(text), cx);
    }
    pub(in crate::workspace_view::deck) fn download_notice(&mut self, message: String, running: bool, cx: &mut Context<Self>) {
        self.notify_deck(Notice::Download(message, running), cx);
    }
    pub(in crate::workspace_view::deck) fn download_failed(&mut self, text: &'static str, cx: &mut Context<Self>) {
        self.notify_deck(Notice::DownloadFailed(text), cx);
    }
    fn notify_deck(&mut self, kind: Notice, cx: &mut Context<Self>) {
        let now = Instant::now();
        let toast = Toast::next(self.inspector.toast.as_ref(), kind, now);
        let deadline = toast.start + toast.hold;
        let hold = deadline.duration_since(now);
        self.inspector.toast = Some(toast);
        cx.notify();
        cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(hold).await;
            let _ = weak.update(cx, |v, cx| {
                if v.inspector.toast.as_ref().is_some_and(|t| t.start + t.hold == deadline) {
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
        if age >= toast.hold + if animated { FADE } else { Duration::ZERO } {
            self.inspector.toast = None;
            return None;
        }
        if animated && (age < FADE || age >= toast.hold) {
            w.request_animation_frame();
        }
        let amount = fraction(age, toast.hold, animated);
        let zh = self.language.is_chinese();
        let label: &str = match &toast.kind {
            Notice::Download(message, _) => message.as_str(),
            Notice::Side(text) | Notice::DownloadFailed(text) => text,
            Notice::PinFailed if zh => "无法保存置顶设置",
            Notice::PinFailed => "Could not save pinned tabs.",
            Notice::MoveFailed if zh => "标签页移动失败，请重试",
            Notice::MoveFailed => "Could not move the tab. Try again.",
            Notice::AttachmentFailed(error) => error.message(zh),
            Notice::AttachmentsElsewhere if zh => "附件是为另一台电脑添加的，请移除后重新添加",
            Notice::AttachmentsElsewhere => "These attachments were added for another computer. Remove them and add them again.",
            Notice::Copied(kind) => match (*kind, zh) {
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
        let local_only = matches!(toast.kind, Notice::DownloadFailed(_) | Notice::Side(_) | Notice::AttachmentsElsewhere | Notice::AttachmentFailed(_) | Notice::MoveFailed | Notice::PinFailed);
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
                                .child(if local_only { "!" } else if matches!(toast.kind, Notice::Download(_, true)) { "↓" } else { "✓" }),
                        )
                        .child(label.to_owned()),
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
    fn download_updates_do_not_restart_motion_and_keep_their_own_timeouts() {
        let now = Instant::now();
        let initial = Toast::next(None, Notice::Download("A".into(), true), now);
        let update = Toast::next(Some(&initial), Notice::Download("A 30%".into(), true), now + Duration::from_secs(3));
        assert_eq!(update.start, now);
        assert_eq!(update.hold, Duration::from_secs(63));
        for animated in [true, false] {
            assert_eq!(fraction(Duration::from_secs(3), update.hold, animated), 1.);
            assert_eq!(fraction(Duration::from_secs(62), update.hold, animated), 1.);
        }
        let end = now + Duration::from_secs(4);
        let saved = Toast::next(Some(&update), Notice::Download("done".into(), false), end);
        let failed = Toast::next(Some(&update), Notice::DownloadFailed("failed"), end);
        assert_eq!(saved.start + saved.hold, end + Duration::from_secs(4));
        assert_eq!(failed.start + failed.hold, end + Duration::from_secs(5));
        assert_eq!(fraction(saved.hold, saved.hold, false), 0.);
        assert_eq!(fraction(failed.hold + FADE, failed.hold, true), 0.);
    }

    #[test]
    fn copy_confirmation_enters_holds_exits_and_respects_reduced_motion() {
        assert_eq!(fraction(Duration::ZERO, HOLD, true), 0.);
        assert!((fraction(FADE / 2, HOLD, true) - 0.5).abs() < 0.01);
        assert_eq!(fraction(HOLD, HOLD, true), 1.);
        assert!((fraction(HOLD + FADE / 2, HOLD, true) - 0.5).abs() < 0.01);
        assert_eq!(fraction(HOLD + FADE, HOLD, true), 0.);
        assert_eq!(fraction(Duration::ZERO, HOLD, false), 1.);
        assert_eq!(fraction(HOLD, HOLD, false), 0.);
    }
}
