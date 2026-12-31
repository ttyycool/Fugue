//! The agent picker has the selected program's icon. Unsent conversations
//! have a neutral sparkles tile, including during inline editing.
use super::*;

fn caption(zh: bool, busy: bool) -> &'static str {
    match (zh, busy) {
        (true, true) => "启动中",
        (true, false) => "选择 Agent",
        (false, true) => "Starting",
        (false, false) => "Choose Agent",
    }
}
impl Tab {
    pub(in crate::workspace_view::deck) fn sidebar_caption(
        &self,
        zh: bool,
        selected: bool,
        p: Palette,
    ) -> gpui::Div {
        let hint = if matches!(self.status,Status::Rejected(_)) { "⚠" } else { caption(zh, self.busy()) };
        let color = if selected {
            p.accent().opacity(0.85)
        } else {
            p.ink.opacity(0.6)
        };
        tab_attention::draft_caption(self.row.title.clone(), hint, p.ink, color)
    }
}
impl Agents {
    pub(in crate::workspace_view::deck) fn conversation_tile(
        &self,
        row: &Row,
        header: bool,
        p: Palette,
    ) -> gpui::AnyElement {
        let side = if header { 16. } else { 20. };
        if let Some(tab) = self.pending.tab(row.key) {
            if let Status::Rejected(failure) = &tab.status {
                return crate::program::command_tile(tab.selected.icon(), self.theme.dark,
                    &failure.name, side, p.ink, if header { p.canvas } else { p.sidebar }).into_any_element();
            }
        }
        let Some(tab) = self.pending.tab(row.key).filter(|t| !t.initial_draft) else {
            if let Some((_, name)) = row.pane.upgrade().and_then(|pane| pane.agent_command()) {
                let paper = if header { p.canvas } else { p.sidebar };
                return crate::program::command_tile(row.icon, self.theme.dark, &name, side, p.ink, paper)
                    .into_any_element();
            }
            return crate::program::tile(row.icon, self.theme.dark, false, true)
                .size(px(side))
                .flex_shrink_0()
                .into_any_element();
        };
        let selected = !header && self.selection == Some(row.key);
        let (width, height, radius) = if header {
            (16., 16., 4.)
        } else {
            (21., 17., 5.)
        };
        let dark = self.theme.dark;
        let plain = if dark {
            hsla(0., 0., 1., 1.)
        } else {
            hsla(0., 0., 0., 1.)
        };
        let ink = if selected { p.accent() } else { p.tertiary() };
        let tile = div()
            .w(px(width))
            .h(px(height))
            .flex_shrink_0()
            .rounded(px(radius))
            .flex()
            .items_center()
            .justify_center()
            .bg(if selected {
                p.accent().opacity(if dark { 0.14 } else { 0.11 })
            } else {
                plain.opacity(if dark { 0.06 } else { 0.05 })
            })
            .border(px(0.65))
            .border_color(if selected {
                p.accent().opacity(0.42)
            } else {
                plain.opacity(if dark { 0.075 } else { 0.08 })
            });
        let tile = if !header && tab.busy() {
            let since = self
                .pending
                .launches
                .get(&row.key)
                .map(|(at, _)| *at)
                .unwrap_or_else(|| {
                    static EPOCH: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
                    *EPOCH.get_or_init(Instant::now)
                });
            tile.child(empty::progress_wheel(since, ink, self.motion, 10.))
        } else {
            let hex = crate::theme::hex(ink);
            let svg = format!(
                r##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" width="40" height="40"><path fill="#{hex:06x}" d="M9 1C10 7 10 7 16 8.5C10 10 10 10 9 16C7.6 10 7.6 10 2 8.5C7.6 7 7.6 7 9 1ZM3 0Q3.4 2.6 6 3Q3.4 3.4 3 6Q2.6 3.4 0 3Q2.6 2.6 3 0ZM2 11Q2.3 12.7 4 13Q2.3 13.3 2 15Q1.7 13.3 0 13Q1.7 12.7 2 11Z"/></svg>"##
            );
            tile.child(server_ui::svg_image(svg.into_bytes()).size(px(if header {
                9.
            } else {
                11.
            })))
        };
        div()
            .size(px(side))
            .flex_shrink_0()
            .flex()
            .items_center()
            .justify_center()
            .child(tile)
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn draft_caption_has_distinct_picker_and_starting_states() {
        assert_eq!(caption(false, false), "Choose Agent");
        assert_eq!(caption(false, true), "Starting");
        assert_eq!(caption(true, false), "选择 Agent");
        assert_eq!(caption(true, true), "启动中");
    }
}
