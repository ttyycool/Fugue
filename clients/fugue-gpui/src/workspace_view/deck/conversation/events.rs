//! Non-dialogue turns have their own copy targets and no assistant footer.
use super::*;

fn warning(color: Hsla, ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
            let mut triangle = gpui::PathBuilder::fill();
            triangle.move_to(p(5.3, 1.9));
            triangle.curve_to(p(7.7, 1.9), p(6.5, -0.15));
            triangle.line_to(p(12.7, 10.5));
            triangle.curve_to(p(11.6, 12.3), p(13.5, 12.3));
            triangle.line_to(p(1.4, 12.3));
            triangle.curve_to(p(0.3, 10.5), p(-0.5, 12.3));
            triangle.close();
            if let Ok(path) = triangle.build() {
                w.paint_path(path, color)
            }
            let mut mark = gpui::PathBuilder::stroke(px(1.4));
            for (a, b) in [(4., 8.), (9., 10.4)] {
                mark.move_to(p(6.5, a));
                mark.line_to(p(6.5, b))
            }
            if let Ok(path) = mark.build() {
                w.paint_path(path, ink)
            }
        },
    )
    .size(px(13.))
}

impl Agents {
    pub(super) fn event_row(
        &self,
        row: usize,
        c: Paint,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let msg = &self.thread.messages[row];
        let origin = Origin::Reply(row);
        let copy = self.thread.timeline.hover.get(&row).is_some_and(|h| h.2);
        let button = |cx: &mut Context<Self>| {
            div()
                .flex_shrink_0()
                .child(self.copy_control(origin, None, c, cx))
        };
        let panel = div()
            .w_full()
            .flex()
            .flex_shrink_0()
            .rounded(px(9.))
            .border_1()
            .px(px(12.));
        match &msg.role {
            Role::Notice => {
                let text = match (msg.text.as_str(), c.zh) {
                    ("已中断", false) => "Interrupted",
                    ("上下文已压缩", false) => "Context compacted",
                    (text, _) => text,
                };
                div()
                    .py(px(2.))
                    .font_weight(FontWeight::MEDIUM)
                    .child(handoff_history::divider(text, c.p))
                    .into_any_element()
            }
            Role::System => {
                let red = Hsla::from(rgb(if c.dark { 0xf87171 } else { 0xdc2626 }));
                panel
                    .items_start()
                    .gap(px(9.))
                    .py(px(9.))
                    .text_color(c.p.ink)
                    .text_size(px(12.5))
                    .line_height(px(18.))
                    .bg(red.opacity(0.07))
                    .border_color(red.opacity(0.32))
                    .child(
                        div()
                            .pt(px(2.))
                            .flex_shrink_0()
                            .child(warning(red, c.p.canvas)),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .child(self.rich_text(origin, 0, c, cx)),
                    )
                    .when(copy, |s| s.child(button(cx)))
                    .into_any_element()
            }
            Role::Command(output) => {
                let slash = msg.text.starts_with('/');
                let head = div()
                    .flex()
                    .gap(px(8.))
                    .items_center()
                    .text_color(c.p.muted)
                    .when(!slash, |s| {
                        s.child(
                            div()
                                .font_family("Consolas")
                                .font_weight(FontWeight::BOLD)
                                .text_size(px(12.))
                                .text_color(c.p.tertiary())
                                .child("$"),
                        )
                    })
                    .child(
                        div()
                            .font_family("Consolas")
                            .text_size(px(12.2))
                            .min_w_0()
                            .flex_1()
                            .line_clamp(2)
                            .when(slash, |s| s.font_weight(FontWeight::MEDIUM))
                            .child(self.rich_text(origin, 0, c, cx)),
                    )
                    .when(copy, |s| s.child(button(cx)));
                panel
                    .flex_col()
                    .py(px(8.))
                    .gap(px(5.))
                    .border_color(c.border)
                    .bg(c.code)
                    .line_height(px(17.))
                    .child(head)
                    .when(output.is_some(), |s| {
                        s.child(
                            div()
                                .line_clamp(4)
                                .text_size(px(11.8))
                                .text_color(c.p.tertiary())
                                .child(self.rich_text(origin, 1, c, cx)),
                        )
                    })
                    .into_any_element()
            }
            _ => unreachable!(),
        }
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn transcript_point(
        &self,
        needle: &str,
        byte: usize,
    ) -> Option<(f32, f32)> {
        let t = &self.thread.timeline;
        for (row, doc) in t.docs.iter().enumerate().rev() {
            if let Some(piece) = doc.pieces.iter().position(|p| p.text.starts_with(needle)) {
                let layouts = t.sample_layouts.borrow();
                let pos = layouts.get(&(row, piece))?.position_for_index(byte)?;
                return Some((f32::from(pos.x) + 0.5, f32::from(pos.y) + 7.));
            }
        }
        None
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn document_link_position(
        &self,
        needle: &str,
    ) -> Option<(f32, f32)> {
        let t = &self.inspector.preview.file_text;
        let doc = t.docs.first()?;
        let n = doc.pieces.iter().position(|p| p.text.starts_with(needle))?;
        let pos = t
            .sample_layouts
            .borrow()
            .get(&(0, n))?
            .position_for_index(2)?;
        Some((f32::from(pos.x) + 1., f32::from(pos.y) + 7.))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn transcript_selection(&self) -> Option<String> {
        self.thread.timeline.selection_text(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn error_command_and_notice_do_not_become_markdown_or_prompt_history() {
        let list = [
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::Command(Some("printed".into())),
                text: "/usage".into(),
            },
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::System,
                text: "**model** failed".into(),
            },
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::Notice,
                text: "已中断".into(),
            },
        ];
        let mut t = Timeline::default();
        t.update(&[], &list);
        assert_eq!(t.docs[0].pieces[1].text, "printed");
        assert_eq!(t.docs[1].pieces[0].text, "**model** failed");
        assert!(t.docs[1].pieces[0].styles.is_empty());
        assert!(t.docs[2].pieces.is_empty());
        assert_eq!(
            handoff_history::summary("next", "Codex", "", None, None, &list),
            "next"
        );
    }
}
