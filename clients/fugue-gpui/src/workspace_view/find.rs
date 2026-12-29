use super::*;
mod history;
use crate::terminal::{
    transcript::{Target, Transcript},
    Search,
};
use std::time::Instant;
use unicode_segmentation::UnicodeSegmentation;

const COUNT_WIDTH: f32 = 108.;
const DIGIT_WIDTH: f32 = 6.;

// The 8 pt inset on each side includes the pane's one-point border.
// Use the current frame for both the counter and the history snippets.
fn find_width(pane_width: f32) -> f32 {
    (pane_width - 16.).clamp(0., 360.)
}

// TerminalFindView truncates at the head. Reserve fixed digit advances so
// a changing ordinal doesn't move the separator or the total on DirectWrite.
fn count_tail(text: &str, measure: impl Fn(&str) -> f32) -> String {
    let width = |s: &str| {
        s.graphemes(true)
            .map(|g| if g.as_bytes()[0].is_ascii_digit() { DIGIT_WIDTH } else { measure(g) })
            .sum::<f32>()
    };
    let mut remaining = width(text);
    if remaining <= COUNT_WIDTH {
        return text.to_owned();
    }
    remaining += measure("…");
    for (i, part) in text.grapheme_indices(true) {
        remaining -= width(part);
        if remaining <= COUNT_WIDTH {
            return format!("…{}", &text[i + part.len()..]);
        }
    }
    "…".into()
}

fn find_counter(text: &str, ink: Hsla, window: &Window) -> gpui::Div {
    let shown = count_tail(text, |part| {
        let mut run = window.text_style().to_run(part.len());
        run.font.weight = FontWeight::NORMAL;
        window.text_system().shape_line(part.to_owned().into(), px(10.), &[run], None).width.into()
    });
    let mut label = div()
        .ml(px(4.))
        .mr(px(6.))
        .w(px(COUNT_WIDTH))
        .h(px(14.))
        .flex_shrink_0()
        .flex()
        .justify_end()
        .overflow_hidden()
        .whitespace_nowrap()
        .font_weight(FontWeight::NORMAL)
        .text_size(px(10.))
        .line_height(px(14.))
        .text_color(ink);
    let mut start = 0;
    for (i, digit) in shown.match_indices(|c: char| c.is_ascii_digit()) {
        if i > start {
            label = label.child(div().flex_shrink_0().child(shown[start..i].to_owned()));
        }
        label = label.child(
            div().flex_shrink_0().w(px(DIGIT_WIDTH)).text_center().child(digit.to_owned()),
        );
        start = i + digit.len();
    }
    if start < shown.len() {
        label = label.child(div().flex_shrink_0().child(shown[start..].to_owned()));
    }
    label
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Control {
    Previous,
    Next,
    Done,
    Browse,
    Collapse,
    Row(usize),
    Copy(usize),
}

impl Control {
    // Rows can move when a TUI redraws between mouse-down and mouse-up.
    // Neither a different result in the old slot nor the old result in
    // a new slot should receive that click.
    fn still_present(self, old: &Search, new: &Search) -> bool {
        match self {
            Self::Copy(index) | Self::Row(index) => old
                .history
                .hits
                .get(index)
                .zip(new.history.hits.get(index))
                .is_some_and(|(a, b)| {
                    if a.text != b.text {
                        return false;
                    }
                    // A selected row copies its context too. Do not complete
                    // a press if the underlying clipboard payload changed.
                    let selected = old.history.selected == Some(index);
                    !matches!(self, Self::Copy(_))
                        || (selected == (new.history.selected == Some(index))
                            && (!selected || (a.before == b.before && a.after == b.after)))
                }),
            Self::Browse => new.history.alternate && !new.history.hits.is_empty(),
            Self::Collapse => !new.history.hits.is_empty(),
            Self::Previous | Self::Next => !new.failed && new.has_results(),
            Self::Done => true,
        }
    }
}

// The same result or button can return before the next paint. Invalidate
// the gesture at the query/source change, even if search completes immediately.
pub(super) fn cancel_result_press(press: &mut Option<ChromeControl>, id: Uuid) {
    if matches!(press, Some(ChromeControl::Find(owner, action)) if *owner == id && *action != Control::Done)
    {
        *press = None;
    }
}

#[derive(Default)]
pub(super) struct Bar {
    query: String,
    pub(super) search: Search,
    document: Uuid,
    reflow_row: Option<usize>,
    navigated: bool,
    history: history::Panel,
    source: Option<Target>,
    transcript: Option<Arc<Transcript>>,
    loading: Option<gpui::Task<()>>,
    refreshed: Option<Instant>,
    pending: Option<gpui::Task<()>>,
    dirty: bool,
    inactive: settings_line::Line,
    pub(super) bounds: std::rc::Rc<std::cell::Cell<gpui::Bounds<Pixels>>>,
}
// A window seed and its failure handler share one pending transfer. The
// first owner to claim it gets the editors. Mirror seeds never inherit it.
#[derive(Clone, Default)]
pub(super) struct Handoff(Option<std::rc::Rc<std::cell::Cell<HashMap<Uuid, Bar>>>>);

impl Handoff {
    pub(super) fn new(bars: HashMap<Uuid, Bar>) -> Self {
        Self((!bars.is_empty()).then(|| std::rc::Rc::new(std::cell::Cell::new(bars))))
    }

    pub(super) fn take(self) -> HashMap<Uuid, Bar> {
        self.0.map(|bars| bars.take()).unwrap_or_default()
    }
}

impl Bar {
    fn detach_window(&mut self) {
        self.pending = None;
        self.loading = None;
        self.refreshed = None;
        self.bounds = Default::default();
        let collapsed = self.history.collapsed;
        self.history = Default::default();
        self.history.collapsed = collapsed;
        self.inactive.detach_window();
    }

    pub(super) fn set_query(&mut self, query: &str) {
        if self.query == query {
            return;
        }
        self.pending = None;
        self.reflow_row = None;
        // Preserve the disclosure state while refining a query. Completed
        // searches with no history results discard the panel in refresh_find.
        let collapsed = !query.is_empty() && self.history.collapsed;
        self.history = Default::default();
        self.history.collapsed = collapsed;
        self.search = Search::empty_on(self.search.screen);
        self.query = query.to_owned();
        self.dirty = !query.is_empty();
    }
    // The grid owns live match positions. The foreground process owns
    // transcript hits. A late BlockMeta may change just one of the two.
    fn bind_screen(&mut self, (screen, document): (Uuid, Uuid), source: Option<Target>) -> bool {
        let replaced = self.search.screen != screen;
        let retargeted = self.source != source;
        let reflow = replaced && self.document == document && !retargeted;
        self.document = document;
        if !replaced && !retargeted {
            return false;
        }
        self.pending = None;
        if retargeted {
            self.reflow_row = None;
            self.source = source;
            self.transcript = None;
            self.loading = None;
            self.refreshed = None;
        }
        if replaced {
            if reflow {
                // The divider can move several times before a new search
                // finishes. Keep the disclosure and row, never the old spans.
                self.reflow_row = self.search.history.selected.or(self.reflow_row);
            } else {
                self.reflow_row = None;
                self.history = Default::default();
            }
            self.search = Search::empty_on(screen);
            self.dirty = !self.query.is_empty();
        } else {
            // Live spans, the selected match and scroll position are still
            // valid. Discard the mixed list immediately if it contains any
            // lines from the previous conversation. Rebuild from this VT
            // and the new transcript without jumping to the newest match.
            if self.search.history.agent.is_some() {
                self.search.history = Default::default();
                self.history = Default::default();
            }
            self.search.revision = 0;
            self.dirty = !self.query.is_empty() && !self.search.has_results();
        }
        true
    }

    fn resume_history(&mut self, results: &mut Search) {
        if let Some(row) = self.reflow_row.take() {
            results.select_history_row(row);
        }
        if results.history.hits.is_empty() {
            self.history = Default::default();
        }
    }

    fn matches_pane(&self, pane: &TerminalPane) -> bool {
        self.search.screen == pane.search_screen()
            && (self.search.history.agent.is_none() || self.source == pane.transcript_target())
    }

    pub(super) fn enabled(&self, step: i8) -> bool {
        step == 0
            || (!self.dirty
                && !self.search.failed
                && self.search.has_results()
                && (step > 0 || self.navigated))
    }
    #[cfg(any(test, feature = "visual-tests"))]
    pub(super) fn count(&self) -> String {
        self.count_label(|label| label)
    }

    fn count_label(&self, tr: impl Fn(&'static str) -> &'static str) -> String {
        if self.search.failed {
            "Unavailable".into()
        } else if self.dirty
            || (!self.query.is_empty() && self.loading.is_some() && !self.search.has_results())
        {
            "Searching".into()
        } else if self.query.is_empty() {
            String::new()
        } else if !self.search.has_results() {
            "No matches".into()
        } else if let Some(i) = self.search.history.selected {
            tr("History %d of %d")
                .replacen("%d", &(i + 1).to_string(), 1)
                .replacen("%d", &self.search.history.total.to_string(), 1)
        } else if self.search.total() == 0 {
            tr("%d in history").replace("%d", &self.search.history.total.to_string())
        } else if self.search.history.total > 0 {
            format!(
                "{}/{} · +{}",
                self.search.selected + 1,
                self.search.total(),
                self.search.history.total
            )
        } else {
            format!(
                "Match {} of {}",
                self.search.selected + 1,
                self.search.total()
            )
        }
    }
}

impl FugueWorkspace {
    // Independent windows move the actual panes. Keep the Find editor
    // with each pane, but restart work that captured the old view.
    pub(super) fn take_find_bars(
        &mut self,
        panes: impl IntoIterator<Item = Uuid>,
    ) -> HashMap<Uuid, Bar> {
        let mut moved = HashMap::new();
        for id in panes {
            if matches!(self.overlay, ActiveOverlay::Find { pane, .. } if pane == id) {
                self.blur_find();
            }
            if matches!(self.chrome_press, Some(ChromeControl::Find(owner, _)) if owner == id) {
                self.chrome_press = None;
            }
            if let Some(mut bar) = self.find_bars.remove(&id) {
                bar.detach_window();
                moved.insert(id, bar);
            }
        }
        moved
    }

    // An open bar can outlive the keyboard focus. Keep its editor (including
    // undo history and the measured text layout) attached to its own pane.
    pub(super) fn blur_find(&mut self) {
        if let ActiveOverlay::Find { pane, .. } = self.overlay {
            self.palette_query.blur();
            if let Some(bar) = self.find_bars.get_mut(&pane) {
                bar.inactive = std::mem::take(&mut self.palette_query);
            }
            self.overlay = ActiveOverlay::None;
        }
    }

    // WorkspaceModel.requestFocus sends navigation to an open Find editor
    // and selects its query. Do this in the input event, before another key
    // can reach the old pane or be written to the destination PTY. A direct
    // click in the terminal body intentionally bypasses this path.
    pub(super) fn focus_navigation_target(&mut self, window: &mut Window) {
        if !matches!(
            self.overlay,
            ActiveOverlay::None | ActiveOverlay::Find { .. }
        ) || self.close_prompt.is_some()
            || self.paste_prompt.is_some()
            || self.filter_focused
            || self.panel_open()
        {
            return;
        }
        let id = self.focused_pane().map(|p| p.id);
        if let Some(id) = id.filter(|id| self.find_bars.contains_key(id)) {
            self.open_find(id, window);
        } else {
            self.blur_find();
        }
    }

    // The pane may be temporarily hidden by spring-loading a different tab.
    // Reattach its own editor, keeping both selection endpoints and undo
    // history. open_find() intentionally selects all for an explicit Ctrl+F.
    pub(super) fn restore_drag_find(&mut self) {
        let focused = self.pane_behind_alert().map(|pane| pane.id);
        if matches!(self.overlay, ActiveOverlay::Find {pane,..} if Some(pane) != focused) {
            self.blur_find();
        }
        if !matches!(self.overlay, ActiveOverlay::None) || self.filter_focused {
            return;
        }
        let Some(id) = focused else { return };
        let Some(bar) = self.find_bars.get_mut(&id) else {
            return;
        };
        self.palette_query = std::mem::take(&mut bar.inactive);
        self.palette_query.blur();
        self.overlay = ActiveOverlay::Find {
            pane: id,
            query: bar.query.clone(),
        };
    }

    pub(super) fn invoke_find(&mut self, pane: &TerminalPane, window: &mut Window) {
        pane.capture_find_history();
        let id = pane.id;
        cancel_result_press(&mut self.chrome_press, id);
        self.open_find(id, window);
        // Repeating Find resets the history selection, but the same live
        // query can still accept Find Previous on the very next keystroke.
        // Keep in-flight refreshes and let set_query invalidate changed text.
        if let Some(bar) = self.find_bars.get_mut(&id) {
            bar.reflow_row = None;
            if bar.search.failed && !bar.query.is_empty() {
                bar.dirty = true;
            }
            bar.search.history.selected = if bar.search.total() == 0
                && !bar.search.history.hits.is_empty()
            {
                Some(0)
            } else {
                None
            };
        }
    }

    pub(super) fn open_find(&mut self, id: Uuid, window: &mut Window) {
        if matches!(self.overlay,ActiveOverlay::Find{pane,..} if pane!=id) {
            self.blur_find();
        }
        if let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
            tab.focus(id);
        }
        self.scroller.cancel_drag();
        self.retain_local_drag(None);
        if let Some(pane) = self.active_session().and_then(|s| s.panes.get(&id)) {
            pane.reset_wheel();
        }
        self.filter_focused = false;
        self.ime_preedit = None;
        self.focus_handle.focus(window);
        self.attach_find_editor(id);
    }

    // A server focus request or a pane move/close can change the target
    // without a native focus event. Reattach its Find editor without
    // activating the window or disturbing an unchanged selection.
    pub(super) fn follow_pane_change(&mut self, previous: Option<Uuid>) {
        let current = self.focused_pane().map(|p| p.id);
        if current == previous {
            return;
        }
        self.ime_preedit = None;
        self.blur_find();
        if !matches!(self.overlay, ActiveOverlay::None)
            || self.filter_focused || self.panel_open() || self.path_panel.is_some()
            || self.settings_sheet_visible() || self.footer.popup.is_some()
            || self.close_prompt.is_some() || self.paste_prompt.is_some()
        {
            return;
        }
        if let Some(id) = current.filter(|id| self.find_bars.contains_key(id)) {
            self.attach_find_editor(id);
        }
    }

    fn attach_find_editor(&mut self, id: Uuid) {
        // Find takes the keyboard immediately. A move over the exposed
        // terminal can arrive before the first frame of the editor.
        if self.terminal_focus.active() {
            self.update_terminal_focus(None);
        }
        let bar = self.find_bars.entry(id).or_default();
        bar.refreshed = None;
        if !matches!(self.overlay,ActiveOverlay::Find{pane,..} if pane==id) {
            self.palette_query = std::mem::take(&mut bar.inactive);
        }
        self.palette_query.focus(&bar.query, true);
        self.overlay = ActiveOverlay::Find {
            pane: id,
            query: bar.query.clone(),
        };
    }
    fn resume_find(&mut self, id: Uuid, w: &mut Window) {
        if !matches!(self.overlay,ActiveOverlay::Find{pane,..} if pane==id) {
            // Returning from another pane selects the query. A click in the
            // current editor's controls leaves even a partial selection intact.
            self.open_find(id, w);
        }
    }
    pub(super) fn close_find(&mut self, id: Uuid) {
        if matches!(self.chrome_press, Some(ChromeControl::Find(owner, _)) if owner == id) {
            self.chrome_press = None;
        }
        self.find_bars.remove(&id);
        if matches!(self.overlay,ActiveOverlay::Find{pane,..} if pane==id) {
            self.palette_query = Default::default();
            self.overlay = ActiveOverlay::None;
        }
    }
    pub(super) fn find_step(&mut self, id: Uuid, step: i8) {
        let Some(pane) = self.focused_pane().filter(|p| p.id == id) else {
            return;
        };
        let Some(bar) = self.find_bars.get_mut(&id) else {
            return;
        };
        // Only the button is gated before the first navigation. Shift+Enter wraps.
        if !bar.enabled(1) || !bar.matches_pane(&pane) {
            return;
        }
        bar.navigated = true;
        let prior = bar.search.history.selected;
        bar.search.step(step);
        if prior != bar.search.history.selected
            && matches!(self.chrome_press, Some(ChromeControl::Find(owner, Control::Row(_) | Control::Copy(_))) if owner == id)
        {
            self.chrome_press = None;
        }
        if bar.search.history.selected.is_none() {
            pane.reveal(&bar.search);
        }
    }
    // Rejoin can replace a pane before the next render binds its new grid.
    // Validate against the workspace as well as the bar on a late completion.
    pub(super) fn current_find_control(&self, id: Uuid, action: Control) -> bool {
        let Some(session) = self.active_session() else { return false };
        let Some(bar) = self.find_bars.get(&id) else { return false };
        session.active_tab().is_some_and(|tab| tab.presents_pane(id))
            && session.panes.get(&id).is_some_and(|pane| {
                action == Control::Done || bar.matches_pane(pane)
            })
    }

    pub(super) fn refresh_find(&mut self, pane: &Arc<TerminalPane>, cx: &mut Context<Self>) {
        let id = pane.id;
        let Some(bar) = self.find_bars.get_mut(&id) else {
            return;
        };
        let grid = pane.search_grid();
        let screen = grid.0;
        let source = pane.transcript_target();
        if bar.bind_screen(grid, source.clone()) {
            cancel_result_press(&mut self.chrome_press, id);
        }
        if let Some(source) = source.filter(|_| {
            !bar.query.is_empty()
                && bar.loading.is_none()
                && bar.refreshed.is_none_or(|at| {
                    at.elapsed() >= Duration::from_secs(2)
                        && (bar.dirty
                            || bar.search.revision != pane.dirty_rev.load(Ordering::Relaxed))
                })
        }) {
            let target = source.clone();
            let worker =
                crate::remote::runtime().spawn_blocking(move || target.load().map(Arc::new));
            let owner = pane.clone();
            bar.loading = Some(cx.spawn(async move |weak, cx| {
                let transcript = worker.await.unwrap_or_default();
                let _ = weak.update(cx, |this, cx| {
                    // Resizing invalidates grid coordinates, not the request
                    // for this conversation. A changed process invalidates both
                    // the cached lines and its in-flight request.
                    let Some(bar) = this.find_bars.get_mut(&id) else {
                        return;
                    };
                    if bar.source.as_ref() != Some(&source) {
                        return;
                    }
                    bar.loading = None;
                    if owner.transcript_target().as_ref() != Some(&source) {
                        bar.refreshed = None;
                        cx.notify();
                        return;
                    }
                    bar.refreshed = Some(Instant::now());
                    if bar.transcript != transcript {
                        bar.transcript = transcript;
                        bar.pending = None;
                        bar.search.revision = 0;
                    }
                    cx.notify();
                });
            }));
        }
        if bar.query.is_empty()
            || bar.pending.is_some()
            || (!bar.dirty && bar.search.revision == pane.dirty_rev.load(Ordering::Relaxed))
        {
            return;
        }
        let query = bar.query.clone();
        let initial = bar.dirty;
        let transcript = bar.transcript.clone();
        let pane = pane.clone();
        bar.pending = Some(cx.spawn(async move |weak, cx| {
            // Coalesce rapid keystrokes before taking a scrollback snapshot.
            // Keep settled results usable while new PTY output is batched.
            cx.background_executor()
                .timer(Duration::from_millis(if initial { 16 } else { 80 }))
                .await;
            let worker = pane.clone();
            let mut results = cx
                .background_executor()
                .spawn(async move { worker.search_with_transcript(&query, transcript.as_deref()) })
                .await;
            let _ = weak.update(cx, |this, cx| {
                let Some(current) = this.sessions.iter().find_map(|s| s.panes.get(&id)) else {
                    return;
                };
                let Some(bar) = this.find_bars.get_mut(&id) else {
                    return;
                };
                if bar.search.screen != screen {
                    return;
                }
                if results.screen != screen || current.search_screen() != screen
                    || bar.source != current.transcript_target()
                {
                    bar.pending = None;
                    cx.notify();
                    return;
                }
                let reveal = initial || !bar.search.has_results();
                if !reveal {
                    results.preserve_selection(&bar.search);
                }
                bar.resume_history(&mut results);
                if reveal && results.total() > 0 && results.history.selected.is_none() {
                    pane.reveal(&results);
                }
                if let Some(ChromeControl::Find(owner, action)) = this.chrome_press {
                    if owner == id && !action.still_present(&bar.search, &results) {
                        this.chrome_press = None;
                    }
                }
                bar.search = results;
                bar.dirty = false;
                bar.pending = None;
                cx.notify();
            });
        }));
    }
    // Both TerminalFindView and TerminalHistorySearchPanel use the chrome
    // role from TerminalTheme, independently of the terminal's ANSI paper.
    fn find_theme(&self) -> crate::theme::ThemeColors {
        let mut t = self.theme();
        if self.prefs.glass || !self.prefs.tint_with_theme {
            t.chrome = rgb(if t.dark { 0x242426 } else { 0xececee }).into();
        }
        if self.prefs.glass {
            t.border = rgb(if t.dark { 0x424244 } else { 0xdedee1 }).into();
        }
        if !self.prefs.tint_with_theme {
            t.foreground = rgb(if t.dark { 0xf2f2f2 } else { 0x282828 }).into();
            t.secondary = rgb(if t.dark { 0xa3a3a5 } else { 0x777779 }).into();
        }
        t
    }

    pub(super) fn render_find(
        &self,
        id: Uuid,
        pane_width: f32,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.find_theme();
        let bar = &self.find_bars[&id];
        let focused = matches!(self.overlay,ActiveOverlay::Find{pane,..} if pane==id);
        let editor = if focused {
            &self.palette_query
        } else {
            &bar.inactive
        };
        let bounds = bar.bounds.clone();
        let width = find_width(pane_width);
        let wide = width >= 300.;
        let count = bar.count_label(|label| self.tr(label));
        let ink = if count == "No matches" || bar.search.failed {
            rgb(0xb06a59).into()
        } else {
            t.secondary
        };
        let field = div()
            .flex()
            .flex_1()
            .min_w_0()
            .items_center()
            .cursor_text()
            .pb(px(4.))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, e: &MouseDownEvent, w, cx| {
                    if !focused {
                        this.open_find(id, w);
                    }
                    if let ActiveOverlay::Find { query, .. } = &this.overlay {
                        this.palette_query.down(query, e);
                    }
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
            .child(editor.field(
                &bar.query,
                "Find in Scrollback",
                focused && self.window_active,
                false,
                false,
                12.,
                t,
            ));
        let controls = [
            (-1, Control::Previous, "Find Previous"),
            (1, Control::Next, "Find Next"),
            (0, Control::Done, "Done"),
        ]
        .into_iter()
        .map(|(step, action, tip)| {
            let control = ChromeControl::Find(id, action);
            let enabled = bar.enabled(step);
            let label = self.tr(tip);
            let icon = match step {
                -1 => "find-previous",
                1 => "find-next",
                _ => "find-done",
            };
            let ink = hsla(
                0.,
                0.,
                if t.dark { 1. } else { 0. },
                if enabled { 0.55 } else { 0.25 },
            );
            div()
                .id(SharedString::from(format!("find-{id}-{step}")))
                .size(px(22.))
                .relative()
                .flex_shrink_0()
                .rounded(px(4.))
                .flex()
                .items_center()
                .justify_center()
                .child(self.tips.anchor(control, label, String::new()))
                .when(enabled, |d| {
                    d.cursor_pointer()
                        .when(self.chrome_press == Some(control), |d| {
                            d.hover(|s| s.bg(t.hover_fill()))
                        })
                        .primary_action(control, cx, move |this, w, cx| {
                            if step == 0 {
                                this.close_find(id);
                            } else {
                                this.resume_find(id, w);
                                this.find_step(id, step);
                            }
                            cx.notify();
                        })
                })
                .child(crate::chrome::toolbar::glyph(icon, ink, true))
        });
        // Anchor to the terminal surface itself, including during animated splits.
        div()
            .absolute()
            .top(px(8.))
            .left(px(7.))
            .right(px(7.))
            .flex()
            .flex_col()
            .items_end()
            .gap(px(6.))
            .child(
                div()
                    .id(SharedString::from(format!("terminal-find-{id}")))
                    .relative()
                    .occlude()
                    .cursor_default()
                    .w_full()
                    .max_w(px(360.))
                    .h(px(34.))
                    .overflow_hidden()
                    .rounded(px(8.))
                    .border_1()
                    .border_color(t.border)
                    .bg(t.chrome)
                    .flex()
                    .items_center()
                    .pl(px(9.))
                    .pr(px(4.))
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .on_mouse_down(MouseButton::Right, |_, _, cx| cx.stop_propagation())
                    .child(
                        gpui::canvas(
                            |_, _, _| (),
                            move |b, _, _, _| bounds.set(b),
                        )
                        .absolute()
                        .inset_0(),
                    )
                    .child(field)
                    .when(wide, |d| d.child(find_counter(&count, ink, window)))
                    .when(!wide, |d| d.child(div().w(px(10.)).flex_shrink_0()))
                    .children(controls),
            )
            .when(!bar.search.history.hits.is_empty(), |d| {
                d.child(self.find_history(id, px(width), window, cx))
            })
    }
}

pub(super) fn close_icon() -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.5));
            let c = b.center();
            for d in [-1., 1.] {
                path.move_to(gpui::point(c.x - px(4.5), c.y - px(4.5 * d)));
                path.line_to(gpui::point(c.x + px(4.5), c.y + px(4.5 * d)));
            }
            if let Ok(p) = path.build() {
                w.paint_path(p, w.text_style().color);
            }
        },
    )
    .size(px(12.))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn count_uses_the_current_pane_width_and_keeps_the_total() {
        assert_eq!(find_width(10.), 0.);
        assert!(find_width(315.) < 300.);
        assert_eq!(find_width(316.), 300.);
        assert_eq!(find_width(520.), 360.);
        assert_eq!(count_tail("Match 1 of 3", |_| 5.), "Match 1 of 3");
        for label in ["History 123456 of 7654321", "历史记录 123456 / 7654321"] {
            let shown = count_tail(label, |_| 7.);
            assert!(shown.starts_with('…') && shown.ends_with("7654321"));
        }
        assert_eq!(count_tail("111111111111111111", |_| 60.), "111111111111111111");
    }

    #[test]
    fn selected_copy_requires_the_same_context_even_when_the_text_is_unchanged() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let result = |neighbor: &str| {
            let log = Transcript {
                agent: "Codex".into(),
                lines: [Arc::from(neighbor), Arc::from("result")].into(),
            };
            pane.search_with_transcript("result", Some(&log))
        };
        let mut old = result("before");
        let mut new = result("after");
        assert!(Control::Row(0).still_present(&old, &new));
        assert!(!Control::Copy(0).still_present(&old, &new));
        new.history.selected = None;
        assert!(!Control::Copy(0).still_present(&old, &new));
        old.history.selected = None;
        assert!(Control::Copy(0).still_present(&old, &new));
    }

    #[test]
    fn history_count_obeys_status_priority_and_has_no_phantom_live_match() {
        let mut bar = Bar::default();
        bar.set_query("item");
        bar.search.history.total = 5;
        bar.search.history.selected = Some(1);
        assert_eq!(bar.count(), "Searching");
        bar.dirty = false;
        assert_eq!(bar.count(), "History 2 of 5");
        bar.search.failed = true;
        assert_eq!(bar.count(), "Unavailable");
        bar.search.failed = false;
        bar.search.history.selected = None;
        assert_eq!(bar.count(), "5 in history");
        assert_eq!(bar.count_label(|_| "历史 %d 条"), "历史 5 条");
    }

    #[test]
    fn foreground_reports_keep_live_matches_and_the_selected_ordinal() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"draft draft draft");
        let mut bar = Bar::default();
        bar.set_query("draft");
        bar.search = pane.search("draft");
        bar.search.step(1);
        bar.dirty = false;
        bar.navigated = true;
        for source in [Some(Target::fixture(Uuid::new_v4())), None] {
            assert!(bar.bind_screen(pane.search_grid(), source));
            assert_eq!(bar.count(), "Match 2 of 3");
            assert!(bar.enabled(-1) && bar.enabled(1));
            assert_eq!(bar.search.revision, 0);
        }
    }

    #[test]
    fn retarget_discards_previous_conversation_without_clearing_live_spans() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?1049h\x1b[Hlive match");
        let transcript = Arc::new(Transcript {
            agent: "Codex".into(),
            lines: [Arc::from("private match")].into(),
        });
        for query in ["match", "private"] {
            let mut bar = Bar::default();
            bar.set_query(query);
            bar.bind_screen(pane.search_grid(), Some(Target::fixture(Uuid::new_v4())));
            bar.transcript = Some(transcript.clone());
            bar.search = pane.search_with_transcript(query, Some(&transcript));
            bar.dirty = false;
            assert_eq!(bar.search.history.total, 1);
            assert!(!bar.matches_pane(&pane));
            bar.bind_screen(pane.search_grid(), Some(Target::fixture(Uuid::new_v4())));
            assert!(bar.search.history.hits.is_empty() && bar.transcript.is_none());
            assert_eq!(bar.count(), if query == "match" { "Match 1 of 1" } else { "Searching" });
        }
    }

    #[test]
    fn reflow_invalidates_the_grid_but_keeps_the_same_conversation() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let target = Target::fixture(Uuid::new_v4());
        let mut bar = Bar::default();
        bar.set_query("text");
        bar.bind_screen(pane.search_grid(), Some(target.clone()));
        let transcript = Arc::new(Transcript {
            agent: "Codex".into(), lines: [Arc::from("text")].into(),
        });
        bar.transcript = Some(transcript.clone());
        bar.refreshed = Some(Instant::now());
        pane.fixture_peer_size(77, 30);
        assert!(bar.bind_screen(pane.search_grid(), Some(target)));
        assert!(bar.refreshed.is_some() && bar.dirty);
        assert!(Arc::ptr_eq(bar.transcript.as_ref().unwrap(), &transcript));
    }

    #[test]
    fn repeated_grid_changes_keep_disclosure_and_ordinal_without_stale_cells() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?1049h\x1b[Hlive item");
        let log = Transcript {
            agent: "Codex".into(),
            lines: [Arc::from("item A"), Arc::from("item B")].into(),
        };
        let mut bar = Bar::default();
        bar.set_query("item");
        bar.bind_screen(pane.search_grid(), None);
        bar.search = pane.search_with_transcript("item", Some(&log));
        bar.search.history.selected = Some(1);
        bar.history.collapsed = true;
        bar.dirty = false;
        for cols in [92, 78, 65] {
            pane.fixture_peer_size(cols, 24);
            assert!(bar.bind_screen(pane.search_grid(), None));
            assert!(bar.history.collapsed && bar.dirty);
            assert!(!bar.search.has_results() && !bar.enabled(1));
        }
        let mut refreshed = pane.search_with_transcript("item", Some(&log));
        bar.resume_history(&mut refreshed);
        assert_eq!(refreshed.history.selected, Some(1));
        assert!(bar.history.collapsed);
        bar.search = refreshed;
        pane.fixture_peer_size(80, 24);
        bar.bind_screen(pane.search_grid(), None);
        assert_eq!(bar.reflow_row, Some(1));
        pane.fixture_output(b"\x1b[?1049l");
        bar.bind_screen(pane.search_grid(), None);
        assert!(bar.reflow_row.is_none() && !bar.history.collapsed);
    }

    #[test]
    fn reconnect_with_the_same_revision_restarts_find_without_losing_the_editor() {
        let (old, _a) = TerminalPane::fixture_focus();
        let (new, _b) = TerminalPane::fixture_focus();
        old.fixture_output(b"draft draft");
        new.fixture_output(b"draft");
        let mut bar = Bar::default();
        bar.inactive.commit(&mut bar.query, None, "draft", false);
        bar.search = old.search("draft");
        assert_eq!(bar.search.revision, new.search("draft").revision);
        assert!(!bar.bind_screen(old.mirror().search_grid(), None));
        assert_eq!(bar.count(), "Match 1 of 2");
        assert!(bar.bind_screen(new.search_grid(), None));
        assert_eq!(bar.count(), "Searching");
        assert_eq!(bar.query, "draft");
        assert!(bar.inactive.can_undo());
        assert!(!bar.enabled(1) && !bar.search.has_results());
        bar.search = new.search(&bar.query);
        bar.dirty = false;
        assert_eq!(bar.count(), "Match 1 of 1");
        new.fixture_output(b" draft");
        assert!(!bar.bind_screen(new.search_grid(), None));
        assert!(bar.enabled(1));
    }

    #[test]
    fn window_move_keeps_the_query_and_undo_but_not_old_hit_regions() {
        let mut bar = Bar::default();
        bar.inactive.commit(&mut bar.query, None, "查找", false);
        bar.navigated = true;
        bar.history.collapsed = true;
        bar.refreshed = Some(Instant::now());
        let old_bounds = bar.bounds.clone();
        bar.detach_window();
        assert!(!std::rc::Rc::ptr_eq(&old_bounds, &bar.bounds));
        assert!(bar.refreshed.is_none());
        assert!(bar.history.collapsed && bar.navigated);
        assert_eq!(bar.query, "查找");
        assert!(bar.inactive.can_undo());
    }

    #[test]
    fn only_the_new_window_or_the_rollback_can_claim_the_editors() {
        for opened in [true, false] {
            let ids = [Uuid::new_v4(), Uuid::new_v4()];
            let bars = ids.into_iter().map(|id| (id, Bar::default())).collect();
            let rollback = Handoff::new(bars);
            let seed = rollback.clone();
            if opened {
                assert_eq!(seed.take().len(), 2);
                assert!(rollback.take().is_empty());
            } else {
                drop(seed);
                let restored = rollback.take();
                assert!(ids.iter().all(|id| restored.contains_key(id)));
            }
        }
        assert!(Handoff::default().take().is_empty());
    }

    #[test]
    fn refining_history_search_preserves_disclosure_until_cleared() {
        let mut bar = Bar::default();
        bar.set_query("build");
        bar.history.collapsed = true;
        bar.set_query("build 0");
        assert!(bar.history.collapsed);
        bar.set_query("");
        assert!(!bar.history.collapsed);
    }

    #[test]
    fn keyboard_gate_and_loading_preserve_done() {
        let mut bar = Bar::default();
        for value in ["", "one", "two", ""] {
            bar.set_query(value);
            assert!(!bar.enabled(-1) && !bar.enabled(1));
            assert!(bar.enabled(0));
            assert_eq!(bar.count(), if value.is_empty() { "" } else { "Searching" });
        }
    }
    #[test]
    fn only_controls_still_present_can_finish_a_press() {
        let empty = Search::default();
        for action in [
            Control::Copy(0),
            Control::Row(0),
            Control::Browse,
            Control::Collapse,
        ] {
            assert!(!action.still_present(&empty, &empty));
        }
        assert!(Control::Done.still_present(&empty, &empty));
        for action in [Control::Previous, Control::Next] {
            assert!(!action.still_present(&empty, &empty));
            let mut result = Search::default();
            result.history.total = 1;
            assert!(action.still_present(&empty, &result));
            result.failed = true;
            assert!(!action.still_present(&empty, &result));
        }
        let mut alt = Search::default();
        alt.history.alternate = true;
        assert!(!Control::Browse.still_present(&alt, &empty));
        assert!(!Control::Browse.still_present(&alt, &alt));
    }

    #[test]
    fn query_change_cancels_only_result_actions_for_its_own_pane() {
        let pane = Uuid::new_v4();
        for action in [
            Control::Next,
            Control::Previous,
            Control::Done,
            Control::Row(1),
            Control::Copy(2),
            Control::Browse,
            Control::Collapse,
        ] {
            let button = Some(ChromeControl::Find(pane, action));
            let mut held = button;
            cancel_result_press(&mut held, Uuid::new_v4());
            assert_eq!(held, button);
            cancel_result_press(&mut held, pane);
            assert_eq!(
                held,
                if action == Control::Done {
                    button
                } else {
                    None
                }
            );
        }
    }
}
