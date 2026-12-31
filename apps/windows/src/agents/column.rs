//! Keep the transcript's wrapping stable as the window or either pane moves.
//! The viewport clips immediately. The text takes the new width after the
//! same quiet period as DeckConversationView.columnWidthSettleDelay.
use super::*;

pub(super) const HEADER: f32 = 44.;
pub(super) const ROW_GAP: f32 = 20.;
const SETTLE: Duration = Duration::from_millis(150);
const SIDE: f32 = 26.;

#[derive(Default)]
pub(super) struct Column {
    settled: f32,
    target: f32,
    timer: Option<gpui::Task<()>>,
}

impl Column {
    fn observe(&mut self, width: f32) -> bool {
        if self.settled == 0. {
            self.settled = width;
            self.target = width;
            return false;
        }
        if (self.target - width).abs() <= 0.25 {
            return false;
        }
        self.target = width;
        self.timer = None;
        (width - self.settled).abs() > 0.25
    }

    pub(super) fn text_width(&self) -> f32 {
        (self.settled - 2. * SIDE).max(1.)
    }
    pub(super) fn body(&self) -> gpui::Div {
        div()
            .w(px(self.settled))
            .px(px(SIDE))
            .pt(px(22.))
            // The final 20 point gap and the 23 point clear end row.
            .pb(px(43.))
            .flex()
            .flex_col()
            .gap(px(ROW_GAP))
            .flex_shrink_0()
    }
}

// GPUI converts a wheel delta to the other axis by default. In a vertical
// list that contains a wide code block this moves both views at once.
// Windows delivers horizontal wheel and Shift+wheel as x-only events.
pub(super) fn horizontal(mut view: gpui::Stateful<gpui::Div>) -> gpui::Stateful<gpui::Div> {
    view.style().restrict_scroll_to_axis = Some(true);
    view.overflow_x_scroll()
}
pub(super) fn vertical(mut view: gpui::Stateful<gpui::Div>) -> gpui::Stateful<gpui::Div> {
    view.style().restrict_scroll_to_axis = Some(true);
    view.overflow_y_scroll()
}

pub(super) fn card_width(column: f32, hero: bool) -> f32 {
    let available = if hero { column.min(820.) } else { column };
    (available - 40.).max(240.)
}

impl Agents {
    pub(super) fn update_column(&mut self, width: f32, cx: &mut Context<Self>) {
        if self.terminal
            || self.selection.is_none()
            || (self.pending_tab().is_some() && self.thread.messages.is_empty())
        {
            self.column = Column::default();
        } else if self.column.observe(width) {
            self.column.timer = Some(cx.spawn(async move |weak, cx| {
                cx.background_executor().timer(SETTLE).await;
                let _ = weak.update(cx, |v, cx| {
                    if v.column.target == width {
                        v.column.settled = width;
                        cx.notify();
                    }
                });
            }));
        }
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn column_probe(&self) -> (f32, f32) {
        (self.column.target, self.column.settled)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn nested_scroll_views_use_only_their_native_axis() {
        let mut list = vertical(div().id("list"));
        let mut block = horizontal(div().id("block"));
        for view in [&mut list, &mut block] {
            assert_eq!(view.style().restrict_scroll_to_axis, Some(true));
        }
        assert!(matches!(
            list.style().overflow.y,
            Some(gpui::Overflow::Scroll)
        ));
        assert!(list.style().overflow.x.is_none());
        assert!(matches!(
            block.style().overflow.x,
            Some(gpui::Overflow::Scroll)
        ));
        assert!(block.style().overflow.y.is_none());
    }
    #[test]
    fn initial_layout_is_immediate_and_width_changes_coalesce() {
        let mut col = Column::default();
        assert!(!col.observe(676.));
        assert_eq!(col.text_width(), 624.);
        assert!(col.observe(635.));
        assert!(!col.observe(635.1));
        assert!(col.observe(500.));
        assert_eq!(col.text_width(), 624.);
        assert_eq!(col.target, 500.);
        assert!(!col.observe(676.));
        assert_eq!(col.target, col.settled);
        assert_eq!(SETTLE, Duration::from_millis(150));
    }
    #[test]
    fn only_the_draft_hero_has_a_width_limit() {
        assert_eq!(card_width(1116., false), 1076.);
        assert_eq!(card_width(1116., true), 780.);
        assert_eq!(card_width(676., true), 636.);
        assert_eq!(card_width(676., false), 636.);
        let mut col = Column::default();
        col.observe(1116.);
        assert_eq!(col.text_width(), 1064.);
    }
}
