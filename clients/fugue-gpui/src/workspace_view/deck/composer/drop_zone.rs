//! Same target as DeckComposerDropView. Attachment drags cover the whole
//! card. A text selection goes only to the editor, at the pointer.
use super::*;
use crate::workspace_view::paste_ui::drop_target::{Area, Format, Payload};
use gpui::{point, PathBuilder};
use std::path::PathBuf;

fn paths_text(paths: &[PathBuf]) -> Option<String> {
    let mut names = Vec::with_capacity(paths.len());
    for path in paths {
        let s = path.to_str()?;
        if !path.is_absolute() || s.chars().any(char::is_control) {
            return None;
        }
        names.push(s);
    }
    (!names.is_empty()).then(|| names.join("\n"))
}

impl Agents {
    fn editable_card(&self) -> Option<&Destination> {
        let dest = self.composer.active.as_ref()?;
        let draft = self.composer.draft()?;
        (!draft.pending
            && draft.line.composition_id().is_none()
            && !self.composer.attachments.menu
            && !self.gallery.showing()
            && !self.thread.child.open()
            && self.search.is_none()
            && self.link_menu.is_none()
            && self.pending.picker.is_none()
            && !self.folder_drop_blocked()
            && self.header.edit.is_none()
            && self.resize.is_none()
            && self.selection == Some(dest.key))
        .then_some(dest)
    }

    pub(in crate::workspace_view) fn leave_drop(&mut self, cx: &mut Context<Self>) {
        if self.composer.drop_target.take().is_some() {
            cx.notify();
        }
    }

    pub(in crate::workspace_view) fn composer_drop(
        &mut self,
        area: Option<Area>,
        kind: Format,
        pos: Point<Pixels>,
        payload: Option<Payload>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let allowed = self
            .editable_card()
            .filter(|dest| match area {
                Some(Area::Card(id)) => id == dest.key.pane && kind != Format::Text,
                Some(Area::Editor(id)) => id == dest.key.pane,
                _ => false,
            })
            .cloned();
        let Some(dest) = allowed else {
            self.leave_drop(cx);
            return false;
        };
        let Some(payload) = payload else {
            if kind == Format::Text {
                self.leave_drop(cx);
            } else if self
                .composer
                .drop_target
                .as_ref()
                .is_none_or(|(old, _)| old != &dest)
            {
                self.composer.drop_target = Some((dest, Instant::now()));
                cx.notify();
            }
            return true;
        };
        self.leave_drop(cx);
        self.inspector.blur();
        self.drawer.blur();
        self.composer.focused = true;
        self.focus.focus(w);
        if !w.is_window_active() {
            w.activate_window();
        }
        match payload {
            Payload::Files(paths) => self.receive_files(&paths, cx),
            Payload::Image(bytes) => {
                if !self.can_attach() {
                    self.remote_drop_notice(cx);
                    return false;
                }
                self.attach_image(bytes, cx);
                true
            }
            Payload::Text(text) => {
                let Some(d) = self.composer.editor() else {
                    return false;
                };
                d.line.insert_at_point(&mut d.text, pos, &text);
                d.edited();
                cx.notify();
                true
            }
        }
    }

    pub(super) fn receive_files(&mut self, paths: &[PathBuf], cx: &mut Context<Self>) -> bool {
        let Some(text) = paths_text(paths) else {
            return false;
        };
        if self.can_attach() {
            self.attach_paths(paths, cx);
        } else {
            // Match the text fallback for a remote draft. Do not stat, load,
            // or otherwise access the local files on behalf of another host.
            let Some(d) = self.composer.editor().filter(|d| !d.pending) else {
                return false;
            };
            d.line.commit(&mut d.text, None, &text, false);
            d.edited();
            self.remote_drop_notice(cx);
        }
        cx.notify();
        true
    }

    pub(super) fn attachment_target(&self, p: Palette, w: &mut Window) -> Option<gpui::AnyElement> {
        let (owner, started) = self.composer.drop_target.as_ref()?;
        if self.editable_card() != Some(owner) {
            return None;
        }
        let dark = self.theme.dark;
        let accent = p.accent();
        let label = if self.language.is_chinese() {
            "松开以添加附件"
        } else {
            "Release to add attachments"
        };
        let progress = if self.motion == Motion::Off || crate::config::reduce_motion() {
            1.
        } else {
            settings_switch::ease_out((started.elapsed().as_secs_f32() / 0.12).min(1.))
        };
        if progress < 1. {
            w.request_animation_frame();
        }
        let veil = if dark {
            Hsla::from(rgb(0x16171a)).opacity(0.80)
        } else {
            Hsla::from(rgb(0xffffff)).opacity(0.82)
        };
        let blend = if dark { 0.1 } else { 0.06 };
        let fill = if dark { 0.06 } else { 0.04 };
        let stroke = accent.opacity(if dark { 0.80 } else { 0.70 });
        let badge = div()
            .rounded_full()
            .flex()
            .items_center()
            .gap(px(5.))
            .px(px(11.))
            .py(px(5.))
            .bg(p.raised())
            .border_1()
            .border_color(if dark {
                hsla(0., 0., 1., 0.14)
            } else {
                hsla(0., 0., 0., 0.13)
            })
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., if dark { 0.4 } else { 0.1 }),
                offset: point(px(0.), px(1.)),
                blur_radius: px(4.),
                spread_radius: px(0.),
            }])
            .child(paperclip(accent))
            .child(
                div()
                    .min_w_0()
                    .truncate()
                    .text_size(px(12.5))
                    .line_height(px(16.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.ink)
                    .child(label),
            );
        Some(
            div()
                .absolute()
                .top(px(-1.))
                .bottom(px(-1.))
                .left(px(-1.))
                .right(px(-1.))
                .rounded(px(16.))
                .overflow_hidden()
                .flex()
                .justify_center()
                .items_center()
                .px(px(12.))
                .child(
                    div()
                        .absolute()
                        .inset_0()
                        .rounded(px(16.))
                        .opacity(progress)
                        .bg(veil)
                        .child(
                            div()
                                .absolute()
                                .inset_0()
                                .rounded(px(16.))
                                .bg(accent.opacity(blend + fill - blend * fill)),
                        )
                        .child(
                            gpui::canvas(
                                |_, _, _| (),
                                move |b, _, w, _| {
                                    if let Ok(path) = outline(b).build() {
                                        w.paint_path(path, stroke);
                                    }
                                },
                            )
                            .absolute()
                            .inset_0(),
                        ),
                )
                .child(badge)
                .into_any_element(),
        )
    }
}

fn outline(b: Bounds<Pixels>) -> PathBuilder {
    let mut path = PathBuilder::stroke(px(1.5)).dash_array(&[px(6.), px(4.)]);
    let inset = px(0.75);
    let (l, t, r, b) = (
        b.left() + inset,
        b.top() + inset,
        b.right() - inset,
        b.bottom() - inset,
    );
    let radius = px(15.25).min((r - l) / 2.).min((b - t) / 2.);
    let c = radius * 0.5522848;
    path.move_to(point(l + radius, t));
    path.line_to(point(r - radius, t));
    path.cubic_bezier_to(
        point(r, t + radius),
        point(r - radius + c, t),
        point(r, t + radius - c),
    );
    path.line_to(point(r, b - radius));
    path.cubic_bezier_to(
        point(r - radius, b),
        point(r, b - radius + c),
        point(r - radius + c, b),
    );
    path.line_to(point(l + radius, b));
    path.cubic_bezier_to(
        point(l, b - radius),
        point(l + radius - c, b),
        point(l, b - radius + c),
    );
    path.line_to(point(l, t + radius));
    path.cubic_bezier_to(
        point(l + radius, t),
        point(l, t + radius - c),
        point(l + radius - c, t),
    );
    path.close();
    path
}

fn paperclip(color: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at = |x, y| point(b.left() + px(x), b.top() + px(y));
            let mut path = PathBuilder::stroke(px(1.35));
            path.move_to(at(12.6, 6.2));
            path.line_to(at(6.7, 12.1));
            path.cubic_bezier_to(at(1.9, 7.3), at(3.5, 15.3), at(-1.3, 10.5));
            path.line_to(at(7.7, 1.5));
            path.cubic_bezier_to(at(11.0, 4.8), at(9.9, -0.7), at(13.2, 2.6));
            path.line_to(at(5.2, 10.6));
            path.cubic_bezier_to(at(3.6, 9.0), at(4.1, 11.7), at(2.5, 10.1));
            path.line_to(at(8.9, 3.7));
            if let Ok(path) = path.build() {
                w.paint_path(path, color);
            }
        },
    )
    .size(px(14.))
}

#[cfg(all(debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn drop_site(&self) -> &paste_ui::drop_target::Site {
        &self.native_drop
    }
    pub(in crate::workspace_view) fn drop_status(&self) -> (bool, usize) {
        (
            self.composer.drop_target.is_some(),
            self.composer.draft().unwrap().prompt_photos().len(),
        )
    }
    pub(in crate::workspace_view) fn close_drop_tab(&mut self, cx: &mut Context<Self>) {
        self.close_current_pending(cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn remote_fallback_keeps_unicode_and_rejects_partial_file_lists() {
        let files = [
            PathBuf::from(r"C:\notes\草稿 1.txt"),
            PathBuf::from(r"D:\logs\2.txt"),
        ];
        assert_eq!(
            paths_text(&files).unwrap(),
            "C:\\notes\\草稿 1.txt\nD:\\logs\\2.txt"
        );
        assert!(paths_text(&[files[0].clone(), PathBuf::from("relative")]).is_none());
        assert!(paths_text(&[PathBuf::from("C:\\folder\nline")]).is_none());
        assert!(paths_text(&[]).is_none());
    }
}
