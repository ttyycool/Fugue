//! Single-field palette pages use the same transition and input line as command search.
use super::*;

#[derive(Clone)]
pub(super) struct Content {
    pub(super) title: &'static str,
    pub(super) text: String,
    pub(super) placeholder: String,
    pub(super) empty: String,
    pub(super) rows: Vec<Row>,
    pub(super) selected: usize,
}

#[derive(Clone)]
pub(super) struct Row {
    pub(super) title: String,
    pub(super) detail: String,
    pub(super) checked: bool,
    pub(super) action: Action,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Action {
    Choice(Uuid),
    Folder(Uuid),
    Sounds(Uuid),
    Theme(usize),
    Submit,
    Preference(usize),
    Blink(u16),
}

const LIST_INSET: f32 = 4.;
const OPTION_HEIGHT: f32 = 28.;
const ROW_GAP: f32 = 2.;

fn list_height(view_height: f32) -> f32 {
    (view_height - 175.).clamp(100., 426.)
}

fn blink_rows(query: &str, prefs: &FuguePreferences) -> Vec<Row> {
    let tr = |title: &'static str| prefs.language.text(title);
    if let Some(ms) = blink_interval(query) {
        return vec![Row {
            title: tr("Set %@ to %@")
                .replacen("%@", tr("Cursor Blink Interval"), 1)
                .replacen("%@", &format!("{ms} ms"), 1),
            detail: "↩".into(),
            checked: false,
            action: Action::Blink(ms),
        }];
    }
    let q = query.trim().to_lowercase();
    BLINK_PRESETS
        .iter()
        .filter_map(|&(title, ms)| {
            let label = tr(title);
            (label.to_lowercase().contains(&q) || title.to_lowercase().contains(&q)).then(|| Row {
                title: label.into(),
                detail: format!("{ms} ms"),
                checked: !prefs.custom_blink && prefs.blink_ms == ms,
                action: Action::Blink(ms),
            })
        })
        .collect()
}

impl ValuePage {
    fn hint(self, text: &str) -> Option<&'static str> {
        let value = text.trim();
        match self {
            Self::FontSize if value.is_empty() => Some("Type a terminal font size"),
            Self::FontSize if Self::font_size(value).is_none() => {
                Some("Enter a size from 8 pt to 64 pt")
            }
            Self::Session if value.is_empty() => Some("Type a new session name"),
            Self::Session if session_header::session_label(value).is_none() => {
                Some("Use a single-line session name (max 128 characters)")
            }
            Self::Pane(_) if session_header::session_label(value).is_none() => {
                Some("Use a single-line pane name (max 128 characters)")
            }
            Self::Tab(_) if session_header::session_label(value).is_none() => {
                Some("Use a single-line tab name")
            }
            _ => None,
        }
    }
}

pub(super) fn reset_scroll() -> gpui::ScrollHandle {
    // A long value list scrolls its leading inset away when selecting the
    // first result. Short lists clamp this local offset back to zero.
    let scroll = gpui::ScrollHandle::new();
    scroll.set_offset(gpui::point(px(0.), px(-LIST_INSET)));
    scroll
}

impl FugueWorkspace {
    pub(super) fn open_value(&mut self, page: ValuePage, window: &Window) {
        self.filter_focused = false;
        self.palette_query.start_edit("");
        self.palette_mouse = Some(window.mouse_position());
        self.menu_scroll = reset_scroll();
        let selected = self
            .value_content(page, "", 0)
            .rows
            .iter()
            .position(|r| r.checked)
            .unwrap_or(0);
        // GPUI processes scroll_to_item before the first frame has measured the
        // viewport. Seed a local offset so saved choices below the fold are visible.
        if selected != 0 {
            let bottom = LIST_INSET + selected as f32 * (OPTION_HEIGHT + ROW_GAP) + OPTION_HEIGHT;
            let offset = (bottom - list_height(window.viewport_size().height.into())).max(0.);
            self.menu_scroll.set_offset(gpui::point(px(0.), px(-offset)));
        }
        self.overlay = ActiveOverlay::Value {
            page,
            text: String::new(),
            selected,
        };
    }

    pub(super) fn move_value(&mut self, up: bool, window: &Window) {
        let ActiveOverlay::Value {
            page,
            text,
            selected,
        } = &self.overlay
        else {
            return;
        };
        let content = self.value_content(*page, text, *selected);
        let count = content.rows.len();
        if let ActiveOverlay::Value { selected, .. } = &mut self.overlay {
            *selected = if count == 0 {
                0
            } else if up {
                (content.selected + count - 1) % count
            } else {
                (content.selected + 1) % count
            };
            self.palette_mouse = Some(window.mouse_position());
            self.menu_scroll.scroll_to_item(*selected);
        }
    }

    pub(super) fn submit_value(&mut self) {
        self.apply_value(None);
    }

    // Re-evaluate the rows from the current text. A key may follow a paste
    // before paint, or a click may arrive after the list was filtered.
    fn apply_value(&mut self, clicked: Option<(usize, Action)>) {
        let ActiveOverlay::Value {
            page,
            text,
            selected,
        } = &mut self.overlay
        else {
            return;
        };
        self.palette_query.commit_composition(text);
        let (page, text, selected) = (*page, text.clone(), *selected);
        let content = self.value_content(page, &text, selected);
        let index = clicked.map_or(content.selected, |(i, _)| i);
        let Some(row) = content.rows.get(index) else {
            return;
        };
        if clicked.is_some_and(|(_, action)| action != row.action) {
            return;
        }
        let value = text.trim().to_owned();
        match (page, row.action) {
            (ValuePage::Preference(setting), Action::Preference(id)) => {
                if !setting.apply(&mut self.prefs, &text, id) {
                    return;
                }
                self.prefs.save();
            }
            (ValuePage::Theme(dark), Action::Theme(index)) => {
                let themes = Self::matching_themes(&self.prefs.custom_themes, dark, &text);
                let Some(theme) = themes.get(index) else {
                    return;
                };
                self.choose_theme(theme);
            }
            (ValuePage::Blink, Action::Blink(ms)) => self.set_blink(ms),
            (ValuePage::FontSize, Action::Submit) => {
                let Some(size) = ValuePage::font_size(&value) else {
                    return;
                };
                self.prefs.font_size = size;
                self.prefs.save();
            }
            (ValuePage::Session, Action::Submit) => {
                self.save_session_label(self.active_session, &value)
            }
            (ValuePage::Tab(_) | ValuePage::Pane(_), Action::Submit) => {
                self.save_title(page, value)
            }
            _ => return,
        }
        self.palette_query.blur();
        self.palette_return = None;
        self.overlay = ActiveOverlay::None;
    }

    // Keep the target chosen when the page opened. The focused pane can
    // change before submission, or while waiting for a remote response.
    fn save_title(&mut self, page: ValuePage, value: String) {
        self.save_session_title(self.active_session, page, value)
    }

    pub(super) fn save_session_title(&mut self, session: Uuid, page: ValuePage, value: String) {
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == session) else {
            return;
        };
        let sent = (!value.is_empty()).then(|| value.clone());
        let (method, key, id, previous) = match page {
            ValuePage::Tab(id) => {
                let Some(t) = s.tabs.iter_mut().find(|t| t.id == id) else {
                    return;
                };
                t.clear = None;
                (
                    "window.rename",
                    "window_id",
                    t.server_window_id.clone(),
                    std::mem::replace(&mut t.label, sent.clone()),
                )
            }
            ValuePage::Pane(id) => {
                let Some(p) = s.panes.get(&id) else { return };
                let old = std::mem::replace(&mut *p.label.lock().unwrap(), sent.clone());
                p.dirty_rev.fetch_add(1, Ordering::Relaxed);
                ("block.rename", "block_id", p.block_id.clone(), old)
            }
            _ => return,
        };
        if previous == sent {
            return;
        }
        let (Some(client), Some(id)) = (s.client.clone(), id) else {
            return;
        };
        let tx = self.async_tx.clone();
        client.queue_session_edit(
            method,
            serde_json::json!({(key):id,"label":value}),
            move |error| {
                let edit = session_header::Rejected::Title {
                    page,
                    previous,
                    sent,
                };
                let _ = tx.send(AsyncEvent::SessionEditFailed(edit, error));
            },
        );
    }

    pub(super) fn reject_title(
        &mut self,
        page: ValuePage,
        previous: Option<String>,
        sent: Option<String>,
    ) {
        match page {
            ValuePage::Tab(id) => {
                if let Some(t) = self
                    .sessions
                    .iter_mut()
                    .flat_map(|s| &mut s.tabs)
                    .find(|t| t.id == id && t.label == sent)
                {
                    t.label = previous;
                }
            }
            ValuePage::Pane(id) => {
                if let Some(p) = self.sessions.iter().find_map(|s| s.panes.get(&id)) {
                    let mut label = p.label.lock().unwrap();
                    if *label == sent {
                        *label = previous;
                        p.dirty_rev.fetch_add(1, Ordering::Relaxed);
                    }
                }
            }
            _ => {}
        }
    }

    pub(super) fn value_content(&self, page: ValuePage, text: &str, selected: usize) -> Content {
        let options = |placeholder: String, empty: String, rows: Vec<Row>| Content {
            title: page.title(),
            placeholder,
            empty,
            text: text.into(),
            selected: if selected < rows.len() { selected } else { 0 },
            rows,
        };
        let title = |p: &TerminalPane| {
            [p.display_title(), p.title_directory()]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" ")
        };
        let placeholder = match page {
            ValuePage::Theme(dark) => {
                let current = self.prefs.selected_theme(dark);
                let rows = Self::matching_themes(&self.prefs.custom_themes, dark, text)
                    .into_iter()
                    .enumerate()
                    .map(|(index, theme)| Row {
                        checked: theme.id == current.id,
                        title: theme.name.clone(),
                        detail: String::new(),
                        action: Action::Theme(index),
                    })
                    .collect();
                return options(
                    self.tr("Select Theme…").into(),
                    self.tr("No matching options").into(),
                    rows,
                );
            }
            ValuePage::Preference(setting) => {
                let hint = setting.hint();
                let placeholder = if hint.starts_with("Select ") {
                    self.tr("Select <chip>…")
                        .replace("<chip>", self.tr(page.title()))
                } else {
                    self.tr(hint).into()
                };
                let rows = setting
                    .items(&self.prefs, text)
                    .into_iter()
                    .map(|item| Row {
                        title: item.label,
                        checked: item.checked,
                        detail: if setting.numeric() {
                            "↩".into()
                        } else {
                            String::new()
                        },
                        action: Action::Preference(item.index),
                    })
                    .collect();
                return options(placeholder, self.tr(setting.empty(text)).into(), rows);
            }
            ValuePage::Blink => {
                let empty = if text.trim().is_empty() {
                    "No matching options"
                } else {
                    "Choose a preset or enter a whole number from 0 to 2000 ms"
                };
                return options(
                    self.tr("Preset or 0–2000 ms…").into(),
                    self.tr(empty).into(),
                    blink_rows(text, &self.prefs),
                );
            }
            ValuePage::FontSize => self.tr("8 pt–64 pt").into(),
            ValuePage::Session => self
                .active_session()
                .map(|s| s.name.clone())
                .unwrap_or_default(),
            ValuePage::Pane(id) => self
                .active_session()
                .and_then(|s| s.panes.get(&id))
                .map(|p| title(p))
                .unwrap_or_default(),
            ValuePage::Tab(id) => self
                .active_session()
                .and_then(|s| {
                    let t = s.tabs.iter().find(|t| t.id == id)?;
                    t.label
                        .clone()
                        .or_else(|| s.panes.get(&t.focused_pane).map(|p| title(p)))
                })
                .unwrap_or_default(),
        };
        let value = text.trim();
        let zh = self.prefs.language.is_chinese();
        if let Some(hint) = page.hint(value) {
            return options(placeholder, self.tr(hint).into(), Vec::new());
        }
        let message = if value.is_empty() {
            self.tr("Restore Default Title").into()
        } else {
            match page {
                ValuePage::FontSize => {
                    let size = ValuePage::font_size(value).unwrap();
                    self.tr("Set %@ to %@")
                        .replacen("%@", self.tr(page.title()), 1)
                        .replacen("%@", &format!("{size} pt"), 1)
                }
                ValuePage::Session if zh => format!("将会话重命名为“{value}”"),
                ValuePage::Session => format!("Rename Session to “{value}”"),
                _ if zh => format!("重命名为“{value}”"),
                _ => format!("Rename to “{value}”"),
            }
        };
        options(
            placeholder,
            String::new(),
            vec![Row {
                title: message,
                detail: "↩".into(),
                checked: false,
                action: Action::Submit,
            }],
        )
    }

    pub(super) fn subpage_field(
        &self,
        chip: &'static str,
        text: &str,
        hint: &str,
        scale: f32,
        live: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        div()
            .h(px(30. * scale))
            .rounded(px(9. * scale))
            .px(px(10. * scale))
            .bg(t.palette_input())
            .flex()
            .items_center()
            .gap(px(10. * scale))
            .flex_shrink_0()
            .when(chip.is_empty(), |d| {
                d.child(crate::chrome::toolbar::sized_glyph(
                    "palette-search", t.secondary, true, 18. * scale,
                ))
            })
            .when(!chip.is_empty(), |d| {
                d.child(
                    div()
                        .flex_shrink_0()
                        .h(px(20. * scale))
                        .flex()
                        .items_center()
                        // The chip's advance also sets the field origin.
                        .text_size(px((if self.prefs.language.is_chinese() { 11. } else { 11.5 }) * scale))
                        .font_weight(FontWeight::SEMIBOLD)
                        .px(px(6. * scale))
                        .rounded(px(5. * scale))
                        .text_color(t.fg_alpha(0.85))
                        .bg(hsla(0., 0., if t.dark { 1. } else { 0. }, 0.08))
                        .child(chip),
                )
            })
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .overflow_hidden()
                    .h(px(18. * scale))
                    .flex()
                    .items_center()
                    .when(live, |d| {
                        d.cursor_text().on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|v, e: &MouseDownEvent, _, cx| {
                                if let Some(text) = v.overlay.input_query(&v.palette_editor) {
                                    v.palette_query.down(text, e);
                                    cx.stop_propagation();
                                    cx.notify();
                                }
                            }),
                        )
                    })
                    .child(self.palette_query.palette_field(
                        text,
                        hint,
                        live && self.window_active,
                        self.prefs.language.is_chinese(),
                        t,
                        scale,
                    )),
            )
    }

    pub(super) fn render_value(
        &self,
        content: &Content,
        alpha: f32,
        live: bool,
        height: f32,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.palette_colors();
        let scale = 0.98 + 0.02 * alpha;
        let field = self.subpage_field(
            self.tr(content.title),
            &content.text,
            &content.placeholder,
            scale,
            live,
            cx,
        );
        let mut result = div()
            .id("value-options")
            .flex()
            .flex_col()
            .gap(px(ROW_GAP * scale))
            // SwiftUI scrolls the vertical insets with the rows. In a long list the
            // first row can align to the viewport, four points above its resting position.
            .py(px(LIST_INSET * scale))
            .max_h(px(list_height(height) * scale))
            .map(|d| self.palette_transition.list(d, live, scale))
            .text_size(px(palette_results::label_size(self.prefs.language.is_chinese()) * scale));
        if content.rows.is_empty() {
            result = result.child(
                div()
                    .min_h(px(56. * scale))
                    .w_full()
                    .px(px(20. * scale))
                    .py(px(20. * scale))
                    .line_height(px(16. * scale))
                    .text_center()
                    .whitespace_normal()
                    .text_color(t.secondary)
                    .child(content.empty.clone()),
            );
        }
        if matches!(
            content.rows.first().map(|r| r.action),
            Some(Action::Folder(_))
        ) {
            result = result.child(
                div()
                    .h(px(18. * scale))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .pl(px(12. * scale))
                    .text_size(px(11. * scale))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(t.tertiary)
                    .child(self.tr("Go to")),
            );
        }
        for (i, row) in content.rows.iter().enumerate() {
            let selected = i == content.selected;
            let ink = if selected {
                t.accent_on_solid
            } else {
                t.foreground
            };
            let detail = if selected {
                ink.opacity(0.85)
            } else {
                t.tertiary
            };
            let row = row.clone();
            let action = row.action;
            result = result.child(self.palette_item(content.rows.len(), i, OPTION_HEIGHT * scale, cx, move |v, cx| {
                div()
                    .id(("value-row", i))
                    .w_full()
                    .flex()
                    .flex_shrink_0()
                    .items_center()
                    .h(px(OPTION_HEIGHT * scale))
                    .px(px(10. * scale))
                    .rounded(px(8. * scale))
                    .gap(px(8. * scale))
                    .text_color(ink)
                    .when(selected, |d| d.bg(t.accent_solid))
                    .when(live, |d| {
                        v.palette_button(d, i, cx, move |v, _, cx| {
                            match action {
                                Action::Choice(id) | Action::Folder(id) | Action::Sounds(id) => {
                                    v.click_choice(i, id, cx)
                                }
                                _ => v.apply_value(Some((i, action))),
                            }
                        })
                    })
                    .when(matches!(action, Action::Folder(_)), |d| {
                        d.child(folder_icon(scale))
                    })
                    .child(div().flex_1().min_w_0().truncate().child(row.title))
                    .when(!row.detail.is_empty(), |d| {
                        d.child(
                            div()
                                .flex_shrink_0()
                                .text_size(px(12. * scale))
                                .text_color(detail)
                                .child(row.detail),
                        )
                    })
                    .when(row.checked, |d| {
                        d.child(palette_results::checked(ink, selected, scale))
                    })
                    .when(matches!(action, Action::Sounds(_)), |d| {
                        d.child(palette_results::more(if selected { ink } else { t.secondary }, scale))
                    })
                    .into_any_element()
            }));
        }
        let panel = self.palette_panel(scale)
            .px(px(6. * scale))
            .pt(px(6. * scale))
            .gap(px(4. * scale))
            .when(live, |d| {
                Self::track_query_drag(Self::transient_panel(d, cx), cx)
            })
            .child(field)
            .child(result);
        div()
            .absolute()
            .inset_0()
            .flex()
            .justify_center()
            .items_start()
            .pt(px(92. * scale))
            .when(live, |d| Self::track_query_drag(d, cx))
            .child(panel)
            .opacity(alpha)
            .into_any_element()
    }
}

// The directory picker uses a 16 pt folder with a raised tab and a
// separate, rounded front. Scale the entire glyph with the palette.
fn folder_icon(scale: f32) -> impl IntoElement {
    let pt = move |v: f32| px(v * scale);
    let vertical = |top, bottom| {
        gpui::linear_gradient(
            180.,
            gpui::linear_color_stop(rgb(top), 0.),
            gpui::linear_color_stop(rgb(bottom), 1.),
        )
    };
    div()
        .relative()
        .size(pt(16.))
        .flex_shrink_0()
        .child(
            div().absolute().top(pt(2.)).left(pt(1.))
                .w(pt(6.5)).h(pt(4.)).rounded(pt(1.6))
                .bg(vertical(0x75c7ed, 0x279ed4)),
        )
        .child(
            div().absolute().top(pt(3.)).left(pt(1.))
                .w(pt(14.)).h(pt(11.)).rounded(pt(2.))
                .bg(vertical(0x56b5e3, 0x238cc2))
                .shadow(vec![gpui::BoxShadow {
                    color: hsla(0., 0., 0., 0.24),
                    offset: gpui::point(pt(0.), pt(0.7)),
                    blur_radius: pt(1.3),
                    spread_radius: pt(0.),
                }]),
        )
        .child(
            div().absolute().top(pt(5.)).left(pt(1.))
                .w(pt(14.)).h(pt(9.)).rounded(pt(1.8))
                .bg(vertical(0x7dd2f8, 0x42afe3))
                .border_b_1().border_color(hsla(0.56, 0.7, 0.32, 0.36)),
        )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn blink_presets_localize_and_keep_checkmark_independent_of_selection() {
        let mut prefs = FuguePreferences::default();
        prefs.blink_ms = 500;
        prefs.custom_blink = false;
        prefs.language = Language::SimplifiedChinese;
        let rows = blink_rows("", &prefs);
        assert_eq!(
            rows.iter().map(|r| r.title.as_str()).collect::<Vec<_>>(),
            ["关闭", "快", "正常", "慢"]
        );
        assert_eq!(rows.iter().position(|r| r.checked), Some(2));
        for query in ["Normal", "正常"] {
            assert!(blink_rows(query, &prefs)[0].checked);
        }
        assert!(blink_rows("500.2 ms", &prefs).is_empty());
        let rows = blink_rows("500.0ms", &prefs);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].detail, "↩");
        assert!(!rows[0].checked);
        assert!(rows[0].action == Action::Blink(500));
    }

    #[test]
    fn suggestions_and_submission_share_limits() {
        let id = Uuid::nil();
        assert_eq!(
            ValuePage::Session.hint(" "),
            Some("Type a new session name")
        );
        for page in [ValuePage::Pane(id), ValuePage::Tab(id), ValuePage::Session] {
            assert!(page.hint(&"🦀".repeat(128)).is_none());
            assert!(page.hint(&"中".repeat(129)).is_some());
            assert!(page.hint("a\u{2028}b").is_some());
            assert!(page.hint("a\u{7}b").is_some());
        }
        for page in [ValuePage::Pane(id), ValuePage::Tab(id)] {
            assert!(page.hint("").is_none());
        }
        assert!(ValuePage::FontSize.hint("12.5pt").is_none());
        assert!(ValuePage::FontSize.hint("12.5px").is_some());
    }
}
