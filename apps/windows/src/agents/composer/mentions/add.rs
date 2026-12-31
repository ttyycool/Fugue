//! The add menu and its list of changes share one outside-click boundary.
use super::*;

const ROW: f32 = 26.;
const DIVIDER: f32 = 9.;

struct Layout {
    root: f32,
    child: f32,
    flip: bool,
}
impl Layout {
    fn new(width: f32, left: f32, expanded: bool) -> Self {
        let root = width.min(264.);
        // Keep the parent under the pointer. In a narrow conversation the
        // sidebar gives us room on the left of the button instead.
        let flip = expanded && width - root < 200. && left >= 200.;
        let child = if !expanded {
            0.
        } else if flip {
            left.min(320.)
        } else {
            (width - root).clamp(200., 320.)
        };
        Self { root, child, flip }
    }
}

impl Add {
    fn row_id(&self, ticket: Uuid, row: usize) -> gpui::ElementId {
        // A click spans two frames. Neither a different file in the same
        // slot nor a reopened menu may inherit the old mouse-down.
        gpui::ElementId::named_usize(format!("add-{ticket}-{self:?}"), row)
    }

    fn symbol(&self) -> Option<&'static str> {
        match self {
            Self::Mention => Some("mention"),
            Self::File => Some("paperclip"),
            Self::Changes => Some("plusminus"),
            Self::Commands => Some("slash-circle"),
            Self::Path(_) | Self::All => None,
        }
    }
}

impl Agents {
    pub(super) fn add_panels(
        &self,
        width: f32,
        left: f32,
        changed: &[String],
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let state = &self.composer.attachments;
        let ticket = state.ticket;
        let expanded = state.changes && !changed.is_empty();
        let layout = Layout::new(width, left, expanded);
        let dismiss = move |v: &mut Agents, _: &MouseDownEvent, _: &mut Window, cx: &mut Context<Agents>| {
            if v.composer.attachments.ticket == ticket {
                v.composer.attachments = Default::default();
                cx.stop_propagation();
                cx.notify();
            }
        };
        let mut group = div()
            .relative()
            .w(px(layout.root + layout.child))
            .when(layout.flip, |s| s.left(px(-layout.child)))
            .flex()
            .items_end()
            .occlude()
            .on_mouse_down_out(cx.listener(dismiss))
            .on_mouse_down(MouseButton::Left, cx.listener(dismiss));
        for child in [layout.flip, !layout.flip] {
            if child && !expanded {
                continue;
            }
            let actions = self.add_actions(changed, child);
            let separator = actions.iter().any(|(a, _, _)| *a == Add::Commands) || child;
            let height = actions.len().min(8) as f32 * ROW + if separator { DIVIDER } else { 0. };
            let mut list = div()
                .id(if child { "add-changes" } else { "attachment-actions" })
                .flex()
                .flex_col()
                .w_full()
                .h(px(height))
                .when(child, |s| s.overflow_y_scroll().track_scroll(&state.scroll));
            for (n, (action, label, enabled)) in actions.into_iter().enumerate() {
                let selected = enabled && if expanded && !child {
                    action == Add::Changes
                } else {
                    state.selected.as_ref() == Some(&action)
                };
                let ink = if selected { self.theme.accent_on_solid } else { p.ink };
                let divider = action == Add::Commands || (child && n == 1);
                let hover = action.clone();
                let row = div()
                    .id(action.row_id(ticket, n))
                    .h(px(ROW))
                    .flex()
                    .items_center()
                    .rounded(px(5.))
                    .px(px(8.))
                    .gap(px(7.))
                    .text_color(ink)
                    .text_size(px(13.))
                    .when(selected, |s| s.bg(self.theme.accent_solid))
                    .when(!enabled, |s| s.opacity(0.4))
                    .when_some(action.symbol(), |s, name| {
                        s.child(div().flex_none().w(px(16.)).children(tab_menu::icon(name, ink)))
                    })
                    .child(div().min_w_0().flex_1().truncate().child(label))
                    .when(action == Add::Changes, |s| s.children(tab_menu::icon("chevron", ink)))
                    .on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                        let a = &mut v.composer.attachments;
                        if a.ticket == ticket && a.pointer != Some(e.position) {
                            a.pointer = Some(e.position);
                            if a.hover(child, &hover, enabled) {
                                cx.notify();
                            }
                        }
                    }))
                    .when(enabled, |s| {
                        s.cursor_pointer().on_click(cx.listener(move |v, _, w, cx| {
                            cx.stop_propagation();
                            let a = &v.composer.attachments;
                            if a.ticket != ticket || (child && !a.changes) {
                                return;
                            }
                            // Git or the draft may have changed between down and up.
                            let rows = v.add_actions(&v.inspector.changed_paths(), child);
                            if rows.get(n).is_some_and(|(current, _, ok)| *ok && current == &action) {
                                v.add_action(action.clone(), w, cx);
                            }
                        }))
                    });
                list = list.child(
                    div()
                        .flex_none()
                        .when(divider, |s| {
                            s.child(
                                div()
                                    .h(px(DIVIDER))
                                    .px(px(6.))
                                    .flex()
                                    .items_center()
                                    .child(div().w_full().h(px(1.)).bg(p.card_border())),
                            )
                        })
                        .child(row),
                );
            }
            group = group.child(
                completion_panel(if child { layout.child } else { layout.root }, p)
                    .flex_none()
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .child(list),
            );
        }
        div().w(px(width)).child(group).into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pressed_path_cannot_be_replaced_by_another_item_or_another_menu() {
        let ticket = Uuid::new_v4();
        let path = Add::Path("src/a.rs".into());
        let old = path.row_id(ticket, 1);
        assert_eq!(old, path.row_id(ticket, 1));
        assert_ne!(old, path.row_id(ticket, 2));
        assert_ne!(old, path.row_id(Uuid::new_v4(), 1));
        assert_ne!(old, Add::Path("src/b.rs".into()).row_id(ticket, 1));
    }

    #[test]
    fn changing_levels_preserves_the_parent_anchor_and_uses_the_wider_side() {
        let wide = Layout::new(960., 264., true);
        assert!(!wide.flip);
        assert_eq!((wide.root, wide.child), (264., 320.));
        let narrow = Layout::new(320., 224., true);
        assert!(narrow.flip);
        assert_eq!((narrow.root, narrow.child), (264., 224.));
        let closed = Layout::new(320., 224., false);
        assert_eq!(closed.root, narrow.root);
        assert_eq!(closed.child, 0.);
    }
}
