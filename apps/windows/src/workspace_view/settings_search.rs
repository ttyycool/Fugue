//! The settings every client's search finds (`shared/resources/Tables/settings-search.json`), with
//! this client's pages and wording. Shortcuts come from the native key bindings.
use super::*;
use crate::shortcuts::{Bindings, Recording};
use std::{cell::Cell, rc::Rc, sync::LazyLock};

#[derive(Debug, Clone, Copy)]
struct Entry {
    id: &'static str,
    title: &'static str,
    page: SettingsTab,
    section: Option<&'static str>,
    detail: &'static str,
    keywords: &'static str,
    target: &'static str,
    destination: SettingsTab,
    shortcut: Option<Recording>,
}

impl Entry {
    fn display_title(self, bindings: &Bindings, language: Language) -> String {
        match self.shortcut {
            Some(action) => action.title(bindings, language),
            None => language.text(self.title).to_owned(),
        }
    }
}

const SEND_SHORTCUT: Entry = Entry {
    id: "deck-send-shortcut",
    target: "composer-send-shortcut",
    title: "Send Message",
    page: SettingsTab::AgentsGeneral,
    destination: SettingsTab::AgentsGeneral,
    section: Some("Composer"),
    detail: "Choose Enter or Ctrl+Enter to send a message. With Ctrl+Enter selected, Enter inserts a new line.",
    keywords: "general composer input send message enter return ctrl control command cmd shift newline 通用 输入框 发送 消息 回车 换行 快捷键",
    shortcut: None,
};

#[derive(serde::Deserialize)]
struct Record {
    id: String,
    target: Option<String>,
    page: String,
    subpage: Option<String>,
    section: Option<String>,
    title: String,
    detail: String,
    keywords: String,
    /// `terminal` or `server`: only that window's search lists it.
    only: Option<String>,
}

static RECORDS: LazyLock<Vec<Record>> = LazyLock::new(|| {
    serde_json::from_str(include_str!("../../../../shared/resources/Tables/settings-search.json"))
        .expect("settings-search.json")
});
static ENTRIES: LazyLock<Vec<Entry>> = LazyLock::new(|| {
    catalog(|r| r.page != "server" && r.only.as_deref() != Some("server"))
});
static SERVER_ENTRIES: LazyLock<Vec<Entry>> = LazyLock::new(|| {
    catalog(|r| {
        matches!(r.page.as_str(), "server" | "integrations" | "schedules" | "remoteHosts")
            && r.only.as_deref() != Some("terminal")
    })
});
fn catalog(listed: impl Fn(&Record) -> bool) -> Vec<Entry> {
    RECORDS
        .iter()
        .filter(|r| listed(r))
        .filter_map(|r| {
            let page = match r.page.as_str() {
                "server" => SettingsTab::Server,
                "interface" => SettingsTab::Interface,
                "themes" => SettingsTab::Themes,
                "terminal" => SettingsTab::Terminal,
                "integrations" => SettingsTab::Integrations,
                "shortcuts" => SettingsTab::Shortcuts,
                "schedules" => SettingsTab::Schedules,
                "remoteHosts" => SettingsTab::RemoteHosts,
                "notifications" => SettingsTab::Notifications,
                "developer" => SettingsTab::Developer,
                _ => return None,
            };
            let destination = match r.subpage.as_deref() {
                Some("agentCommands") => SettingsTab::AgentCommands,
                Some("paneBehavior") => SettingsTab::PaneBehavior,
                Some("advancedFont") => SettingsTab::AdvancedFont,
                _ => page,
            };
            let (title, detail, keywords): (&'static str, &'static str, &'static str) =
                (&r.title, &r.detail, &r.keywords);
            let (title, detail, keywords) = match r.id.as_str() {
                "remote-hosts-relay" => (title,
                    "Register this PC with a relay so other devices can connect. Feishu terminal links use the same relay.",
                    keywords),
                "remote-hosts-this-mac" => ("Connect to This PC",
                    "Show this PC's pairing link and QR code, and copy its token, so another machine can connect.",
                    "pair pairing qr code link token share this pc"),
                "path-browser" => (title,"List the paths you chose most recently first, shared by every window on this PC.","insert path file folder recent ctrl alt i"),
                "developer-experimental" => ("Cached terminal renderer",
                    "Reuse shaped glyphs when redrawing the terminal grid.",
                    "directx gpu terminal renderer glyph cache experimental"),
                "developer-local-api" => (title,detail,
                    "named pipe endpoint socket copy developer 本地 命名管道"),
                "app-icon-visibility" => (title,
                    "Show Fugue’s icon in the taskbar, system tray, or both when all windows are closed.",
                    "app icon visibility taskbar tray status item dock menu bar show hide 任务栏 托盘"),
                _ => (title,detail,keywords),
            };
            Some(Entry {
                id: &r.id, title, page, detail, keywords,
                section: r.section.as_deref().map(|s| if s=="Connect to This Mac" { "Connect to This PC" } else {s}),
                target: r.target.as_deref().unwrap_or(&r.id),destination,shortcut: None,
            })
        })
        .collect()
}

#[cfg(test)]
fn matches_query(query: &str, language: Language) -> Vec<Entry> {
    lookup(query,language,false)
}
#[cfg(test)]
fn lookup(query: &str, language: Language, server_only: bool) -> Vec<Entry> {
    lookup_with_bindings(query, language, server_only, &Bindings::default())
}
#[cfg(test)]
fn lookup_with_bindings(query: &str, language: Language, server_only: bool, bindings: &Bindings) -> Vec<Entry> {
    lookup_catalog(query, language, server_only, false, bindings)
}
fn lookup_catalog(query: &str, language: Language, server_only: bool, agents: bool, bindings: &Bindings) -> Vec<Entry> {
    let lower = query.to_lowercase();
    let words = lower.split_whitespace().collect::<Vec<_>>();
    if words.is_empty() {
        return Vec::new();
    }
    let matches = |fields: &[&str]| {
        let text = fields
            .iter()
            .flat_map(|s| [*s, language.text(s)])
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase();
        words.iter().all(|word| text.contains(word))
    };
    let (mut first, mut others) = (vec![], vec![]);
    let entries = if server_only { &SERVER_ENTRIES } else { &ENTRIES };
    for &item in agents.then_some(&SEND_SHORTCUT).into_iter().chain(entries.iter()) {
        if matches(&[item.title]) {
            first.push(item);
        } else if matches(&[
            item.title,
            item.page.label(),
            item.section.unwrap_or(""),
            item.detail,
            item.keywords,
        ]) {
            others.push(item);
        }
    }
    first.append(&mut others);
    if server_only { return first; }
    // SettingsNavigation appends action titles, in recorder order, after
    // the static settings. Key strings and group labels belong only to
    // the filter inside Shortcuts. Lua titles live with their parsed file.
    for action in bindings.settings_actions("", language) {
        let title = action.title(bindings, language);
        let (id, english) = match action {
            Recording::BuiltIn(a) => (a.id, a.title),
            Recording::Configured(..) => ("configured-shortcut", ""),
        };
        if matches(&[english, &title]) {
            first.push(Entry {
                id, title: english, shortcut: Some(action),
                page: SettingsTab::Shortcuts,
                section: Some("Shortcuts"),
                detail: "Record, remove, or reset the keys bound to %@.",
                keywords: "",
                target: "shortcuts",
                destination: SettingsTab::Shortcuts,
            });
        }
    }
    first
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SearchButton {
    Clear,
    Result(usize, &'static str),
}

#[derive(Default)]
pub(super) struct Search {
    pub(super) server_only: bool,
    // Present only in the Agents settings window, which also hosts the server pages.
    pub(super) agents: Option<SendShortcut>,
    pub(super) query: String,
    pub(super) line: settings_line::Line,
    pub(super) focused: bool,
    catalog_language: Option<Language>,
    catalog_bindings: Bindings,
    results: Vec<Entry>,
    selection: Option<usize>,
    pressed: Option<SearchButton>,
    // The sidebar, results and history controls share one pointer gesture.
    capture: Option<Rc<Cell<bool>>>,
    pub(super) scroll: gpui::ScrollHandle,
    pub(super) target: Rc<Cell<Option<&'static str>>>,
    // A consumed request is still the route's focusTarget on macOS. Keep
    // it apart from the one-shot paint request so ordinary redraws and
    // polling do not fight the user's scroll position.
    last_server_target: Rc<Cell<Option<(SettingsTab, &'static str)>>>,
}

impl Search {
    pub(super) fn active(&self) -> bool {
        !self.query.trim().is_empty()
    }
    fn rebuild(&mut self, language: Language) {
        self.cancel_press();
        self.catalog_language = Some(language);
        self.results = lookup_catalog(&self.query, language, self.server_only, self.agents.is_some(), &self.catalog_bindings);
        self.selection = None;
    }

    // Language can also change through the palette or another window. Refresh
    // the catalog without replaying a text edit or pushing a navigation route.
    #[cfg(test)]
    fn sync_language(&mut self, language: Language, page: SettingsTab) {
        self.sync_catalog(language, page, &Bindings::default());
    }

    pub(super) fn sync_catalog(&mut self, language: Language, page: SettingsTab, bindings: &Bindings) {
        let bindings_changed = !self.server_only && self.catalog_bindings != *bindings;
        if self.catalog_language == Some(language) && !bindings_changed {
            return;
        }
        if bindings_changed {
            self.catalog_bindings.clone_from(bindings);
        }
        let selected = self.selection.and_then(|i| self.results.get(i)).copied();
        self.rebuild(language);
        self.selection = selected.and_then(|old| {
            self.results.iter().position(|row| row.page == old.page && row.id == old.id
                && row.shortcut == old.shortcut)
        });
        if page == SettingsTab::Search {
            self.reset_scroll();
            self.reveal_selection();
        }
    }

    pub(super) fn sidebar(&self) -> Vec<(SettingsTab, bool)> {
        let mut tabs = vec![];
        if self.active() {
            tabs.push((SettingsTab::Search, false));
        }
        let groups: [&[SettingsTab]; 3] = if self.server_only {
            [
                if self.agents.is_some() { &[SettingsTab::AgentsGeneral] } else { &[] },
                &[SettingsTab::Server],
                &[SettingsTab::Integrations, SettingsTab::Schedules, SettingsTab::RemoteHosts],
            ]
        } else { [
            &SettingsTab::ALL[..2],
            &SettingsTab::ALL[2..8],
            &SettingsTab::ALL[8..],
        ] };
        for group in groups {
            let mut gap = !tabs.is_empty();
            for &page in group {
                if !self.active() || self.results.iter().any(|result| result.page == page) {
                    tabs.push((page, gap));
                    gap = false;
                }
            }
        }
        tabs
    }
    pub(super) fn cancel_press(&mut self) {
        self.pressed = None;
        self.capture = None;
    }

    pub(super) fn press_live(&self) -> bool {
        self.capture.as_ref().is_some_and(|live| live.get())
    }

    fn arm(&mut self, button: Option<SearchButton>) -> Rc<Cell<bool>> {
        let live = Rc::new(Cell::new(true));
        self.capture = Some(live.clone());
        self.pressed = button;
        live
    }

    fn finish_press(&mut self, button: SearchButton, inside: bool) -> Option<bool> {
        if self.pressed != Some(button) {
            return None;
        }
        let live = self.press_live();
        self.cancel_press();
        Some(
            live && inside
                && match button {
                    SearchButton::Clear => self.active(),
                    SearchButton::Result(i, id) => {
                        self.results.get(i).is_some_and(|row| row.id == id)
                    }
                },
        )
    }

    pub(super) fn blur(&mut self) {
        self.cancel_press();
        self.focused = false;
        self.line.blur();
    }
    pub(super) fn reveal_selection(&self) {
        self.target.set(self.selection.and_then(|i| self.results.get(i)).map(|r| r.id));
    }

    pub(super) fn restore_server_target(&self, page: SettingsTab, editing: bool) {
        if let Some((previous, id)) = self.last_server_target.take() {
            if previous == page && !editing && self.target.get().is_none() {
                self.target.set(Some(id));
            }
        }
    }

    pub(super) fn cancel_advanced_target(&self) {
        let advanced = |id| matches!(id, "feishu-target-chat-id" | "feishu-card-footer-extension");
        if self.target.get().is_some_and(advanced) {
            self.target.set(None);
        }
        if self.last_server_target.get().is_some_and(|(_, id)| advanced(id)) {
            self.last_server_target.set(None);
        }
    }

    pub(super) fn reset_scroll(&mut self) {
        self.cancel_press();
        self.scroll = Default::default();
        self.target = Default::default();
        self.last_server_target = Default::default();
    }
}

impl FugueWorkspace {
    pub(super) fn begin_settings_navigation(&mut self, w: &Window, cx: &mut gpui::App) {
        self.begin_settings_press(None, w, cx);
    }

    fn begin_settings_press(&mut self, button: Option<SearchButton>, w: &Window, cx: &mut gpui::App) {
        self.settings_category_press = None;
        self.settings_pressed = None;
        let live = self.search.arm(button);
        #[cfg(windows)]
        settings_switch::watch_button_capture(&live, w, cx);
        #[cfg(not(windows))]
        let _ = (w, cx, live);
    }

    pub(super) fn focus_search(&mut self, select: bool) {
        self.invalidate_settings_return();
        self.finish_number();
        self.blur_startup();
        self.settings_editor.cancel();
        self.settings_editor.focused = false;
        self.settings_editor.line.blur();
        self.services.blur();
        self.interface.menu = None;
        let state = &mut self.search;
        state.cancel_press();
        state.focused = true;
        state.line.focus(&state.query, select);
    }
    pub(super) fn insert_search(&mut self, text: &str) {
        self.search
            .line
            .commit(&mut self.search.query, None, text, false);
        self.search_changed();
    }
    pub(super) fn search_changed(&mut self) {
        use SettingsTab::Search;
        if !self.search.server_only && self.search.catalog_bindings != self.prefs.shortcuts {
            self.search.catalog_bindings.clone_from(&self.prefs.shortcuts);
        }
        self.search.rebuild(self.prefs.language);
        if self.search.active() {
            self.open_settings_page(Search);
        } else {
            self.settings_category_press = None;
            // SettingsHistory.endSearch only removes the current results page.
            // Clearing the field on a detail page preserves both history stacks.
            if self.settings_page == Search {
                self.settings_page = self.settings_back.pop().unwrap_or(if self.search.agents.is_some() {
                    SettingsTab::AgentsGeneral
                } else if self.search.server_only { SettingsTab::Server } else { SettingsTab::Interface });
                self.search.reset_scroll();
            }
        }
        self.search.focused = true;
    }
    pub(super) fn clear_search(&mut self) {
        self.search.line.focus(&self.search.query, true);
        self.insert_search("");
    }
    fn release_search_button(
        &mut self,
        button: SearchButton,
        inside: bool,
        cx: &mut Context<Self>,
    ) {
        let Some(activate) = self.search.finish_press(button, inside) else {
            return;
        };
        if activate {
            match button {
                SearchButton::Clear => self.clear_search(),
                SearchButton::Result(i, _) if self.settings_page == SettingsTab::Search => {
                    self.open_result(i)
                }
                _ => {}
            }
        }
        cx.notify();
    }
    fn open_result(&mut self, i: usize) {
        if let Some(entry) = self.search.results.get(i).copied() {
            self.open_settings_page(entry.destination);
            // Some options share a card or only appear when their integration is active.
            let target = match entry.target {
                // These entries open a whole detail page, not a row. Do not
                // leave a pending scroll that can steal focus on reopening.
                "advanced-font" | "pane-behavior" | "shortcuts" => return,
                "session-clear-tab-naming" if self.search.server_only => "coding-agents",
                "feishu-topic-routing" if self.local_server_info.as_ref().is_some_and(|i| !i.feishu_routes) => "feishu-bridge",
                "feishu-target-chat-id" | "feishu-card-footer-extension" => {
                    self.services.open_advanced();
                    entry.target
                }
                id => id,
            };
            self.search.target.set(Some(target));
        }
    }
    pub(super) fn search_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let ctrl = key.modifiers.control;
        let alt = key.modifiers.alt;
        if self.settings_page == SettingsTab::Terminal
            && self.font_ui.startup_focused
            && !ctrl
            && !alt
        {
            return false;
        }
        if self.services.suspends_implicit_search(self.search.focused)
            && !ctrl && !alt && !key.modifiers.platform
            && (key.key_char.is_some() || matches!(key.key.as_str(), "backspace" | "delete"))
        {
            return true;
        }
        let state = &mut self.search;
        if state.focused || state.active() && matches!(key.key.as_str(), "backspace" | "delete") {
            if let Some(changed) = state.line.key(&mut state.query, key, false, cx) {
                if changed {
                    self.search_changed();
                }
                return true;
            }
        }
        match key.key.as_str() {
            "left" | "right" if key.modifiers == gpui::Modifiers::alt() => {
                self.navigate_settings(key.key == "right")
            }
            "[" | "]" if key.modifiers == gpui::Modifiers::control() => {
                self.navigate_settings(key.key == "]")
            }
            "f" if key.modifiers == gpui::Modifiers::control() => self.focus_search(true),
            "escape" if !state.query.is_empty() => self.clear_search(),
            "down" | "up"
                if self.settings_page == SettingsTab::Search && !state.results.is_empty() =>
            {
                let i = if key.key == "down" {
                    state
                        .selection
                        .map_or(0, |i| (i + 1).min(state.results.len() - 1))
                } else {
                    state.selection.unwrap_or(0).saturating_sub(1)
                };
                state.cancel_press();
                state.selection = Some(i);
                state.target.set(Some(state.results[i].id));
            }
            "enter" if self.settings_page == SettingsTab::Search && state.active() => {
                self.open_result(self.search.selection.unwrap_or(0))
            }
            _ if !ctrl && !alt && !key.modifiers.platform => {
                if let Some(ch) = key
                    .key_char
                    .as_ref()
                    .filter(|s| !s.chars().any(char::is_control))
                {
                    self.insert_search(ch);
                } else {
                    return false;
                }
            }
            _ => return false,
        }
        true
    }
}

impl FugueWorkspace {
    // Scroll once after GPUI has laid out the actual text, including any wrapped translations.
    // A fixed pixel offset would drift with text scaling, content and window size.
    pub(super) fn anchor(&self, id: &'static str, row: gpui::Div) -> gpui::Div {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let row = if self.settings_page == SettingsTab::Terminal {
            let sections = self.font_ui.sections.clone();
            row.relative().child(
                gpui::canvas(
                    move |bounds, _, _| {
                        sections.borrow_mut().insert(id, bounds.top());
                    },
                    |_, _, _, _| {},
                )
                .absolute()
                .inset_0(),
            )
        } else {
            row
        };
        let Some(requested) = self.search.target.get() else { return row };
        let page = self.settings_page;
        let destination = if page.server_page() {
            self.services.scroll_target(page, requested)
        } else {
            Some(requested)
        };
        if destination != Some(id) {
            return row;
        }
        let last = self.search.last_server_target.clone();
        let pending = self.search.target.clone();
        let scroll = match self.settings_page {
            SettingsTab::Terminal | SettingsTab::AdvancedFont => self.font_ui.scroll.clone(),
            SettingsTab::Shortcuts => self.settings_editor.scroll.clone(),
            SettingsTab::Server | SettingsTab::Integrations | SettingsTab::AgentCommands | SettingsTab::Schedules | SettingsTab::RemoteHosts => {
                self.services.scroll.clone()
            }
            _ => self.search.scroll.clone(),
        };
        let selecting = self.settings_page == SettingsTab::Search;
        row.relative().child(
            gpui::canvas(
                |_, _, _| (),
                move |rect, _, win, _| {
                    if pending.get() != Some(requested) {
                        return;
                    }
                    pending.set(None);
                    if page.server_page() {
                        last.set(Some((page, id)));
                    }
                    let view = scroll.bounds();
                    let mut pos = scroll.offset();
                    if !selecting || rect.top() < view.top() {
                        pos.y += view.top() - rect.top();
                    } else if rect.bottom() > view.bottom() {
                        pos.y += view.bottom() - rect.bottom();
                    } else {
                        return;
                    }
                    scroll.set_offset(pos);
                    win.request_animation_frame();
                },
            )
            .absolute()
            .inset_0(),
        )
    }

    pub(super) fn search_field(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let s = &self.search;
        div()
            .id("settings-search")
            .mx(px(-2.))
            .h(px(28.))
            .flex_shrink_0()
            .mb(px(12.))
            .rounded_full()
            .bg(hsla(
                0.,
                0.,
                if t.dark { 1. } else { 0. },
                if self.prefs.tint_with_theme {
                    if t.dark { 0.08 } else { 0.06 }
                } else {
                    0.065
                },
            ))
            .flex()
            .items_center()
            .px(px(10.))
            .text_size(px(13.))
            .text_color(t.secondary)
            .gap(px(5.))
            .cursor_text()
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, e: &MouseDownEvent, _, cx| {
                    if !this.search.focused {
                        this.focus_search(false);
                    }
                    this.search.line.down(&this.search.query, e);
                    cx.notify();
                }),
            )
            .child(
                div()
                    .relative()
                    .top(px(1.))
                    .left(px(-1.))
                    .child(symbol("⌕", t.secondary)),
            )
            .child(s.line.settings_search_field(
                &s.query,
                self.tr("Search Settings"),
                s.focused,
                t,
            ))
            .when(s.active(), |d| {
                d.child(
                    div()
                        .id("clear-search")
                        .size(px(14.))
                        .flex_shrink_0()
                        .rounded_full()
                        .cursor_pointer()
                        .bg(t.secondary)
                        .flex()
                        .items_center()
                        .justify_center()
                        .text_size(px(12.))
                        .text_color(t.window_surface)
                        .child("×")
                        .when(s.press_live() && s.pressed == Some(SearchButton::Clear), |d| {
                            d.hover(|h| h.opacity(0.6))
                        })
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|this, _, w, cx| {
                                this.begin_settings_press(Some(SearchButton::Clear), w, cx);
                                cx.stop_propagation();
                                cx.notify();
                            }),
                        )
                        .on_mouse_up(
                            MouseButton::Left,
                            cx.listener(|this, _, _, cx| {
                                this.release_search_button(SearchButton::Clear, true, cx);
                            }),
                        )
                        .on_mouse_up_out(
                            MouseButton::Left,
                            cx.listener(|this, _, _, cx| {
                                this.release_search_button(SearchButton::Clear, false, cx);
                            }),
                        ),
                )
            })
    }

    pub(super) fn search_results(&self, cx: &Context<Self>) -> gpui::AnyElement {
        let t = self.theme();
        let state = &self.search;
        let count = state.results.len();
        let summary = if count == 1 {
            self.tr("1 result").to_owned()
        } else {
            self.tr("%d results").replace("%d", &count.to_string())
        };
        let primary = |alpha| hsla(0., 0., if t.dark { 1. } else { 0. }, alpha);
        div()
            .pt(px(12.))
            .pb(px(4.)) // The shared scroll container already supplies 20 pt.
            .flex_shrink_0()
            .flex()
            .flex_col()
            .gap(px(10.))
            .text_size(px(13.))
            .child(
                div()
                    .px(px(10.))
                    .flex()
                    .h(px(16.))
                    .items_baseline()
                    .justify_between()
                    .child(
                        div()
                            .line_height(px(16.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(self.tr("All Settings")),
                    )
                    .child(
                        div()
                            .line_height(px(14.))
                            .text_size(px(11.))
                            .text_color(t.secondary)
                            .child(summary),
                    ),
            )
            .when(count == 0, |d| {
                d.child(
                    div().px(px(10.)).py(px(20.)).text_color(t.secondary).child(
                        self.tr("No settings found for “%@”")
                            .replace("%@", &state.query),
                    ),
                )
            })
            .when(count > 0, |d| {
                d.child(
                    div()
                        .rounded(px(12.))
                        .bg(t.settings_group_fill())
                        .flex_shrink_0()
                        .overflow_hidden()
                        .flex()
                        .flex_col()
                        .children(state.results.iter().enumerate().map(|(i, e)| {
                            let mut crumb = self.tr(e.page.label()).to_owned();
                            if let Some(section) = e.section {
                                crumb.push_str(" › ");
                                crumb.push_str(self.tr(section));
                            }
                            let title = e.display_title(&state.catalog_bindings, self.prefs.language);
                            let button = SearchButton::Result(i, e.id);
                            let pressed = state.press_live() && state.pressed == Some(button);
                            let row = div()
                                .flex()
                                .flex_shrink_0()
                                .gap(px(24.))
                                .items_center()
                                .px(px(10.))
                                .py(px(7.))
                                // Dynamic actions share a scroll target. Only the selected
                                // result can consume it, even with duplicate titles.
                                .when(state.selection == Some(i), |d| self.anchor(e.id, d))
                                .id(SharedString::from(format!("settings-result-{i}-{}", e.id)))
                                .cursor_pointer()
                                // GPUI clips children to rectangular bounds. Round the
                                // outer edges of the hover and selection fills as well.
                                .when(i == 0, |d| d.rounded_tl(px(12.)).rounded_tr(px(12.)))
                                .when(i + 1 == count, |d| {
                                    d.rounded_bl(px(12.)).rounded_br(px(12.))
                                })
                                .when(state.selection == Some(i), |d| {
                                    d.bg(t.accent_solid.opacity(0.16))
                                })
                                .hover(move |style| {
                                    let style = style.bg(t.hover_fill());
                                    if pressed { style.opacity(0.6) } else { style }
                                })
                                .when(!state.press_live(), |d| {
                                    d.tooltip({
                                        let tip = self.tr("Open the containing settings group");
                                        move |_, cx| update_notice::detail(tip, t, cx)
                                    })
                                })
                                .on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(move |this, _, w, cx| {
                                        this.begin_settings_press(Some(button), w, cx);
                                        cx.notify();
                                    }),
                                )
                                .on_mouse_up(
                                    MouseButton::Left,
                                    cx.listener(move |this, _, _, cx| {
                                        this.release_search_button(button, true, cx);
                                    }),
                                )
                                .on_mouse_up_out(
                                    MouseButton::Left,
                                    cx.listener(move |this, _, _, cx| {
                                        this.release_search_button(button, false, cx);
                                    }),
                                )
                                .child(
                                    div()
                                        .flex()
                                        .flex_1()
                                        .min_w_0()
                                        .flex_col()
                                        .gap(px(2.))
                                        .child(
                                            div()
                                                .text_size(px(11.))
                                                .line_height(px(14.))
                                                .text_color(t.secondary)
                                                .child(crumb),
                                        )
                                        .child(div().line_height(px(16.)).child(title.clone()))
                                        .child(
                                            div()
                                                .text_size(px(12.))
                                                .line_height(px(15.))
                                                .text_color(t.secondary)
                                                .child(self.tr(e.detail).replace("%@", &title)),
                                        ),
                                )
                                .child(
                                    div()
                                        .text_color(t.fg_alpha(0.38))
                                        .child(crate::chrome::chevron("right", 10.)),
                                );
                            // The inset rule is outside both buttons' hit areas.
                            div()
                                .flex()
                                .flex_col()
                                .flex_shrink_0()
                                .when(i > 0, |d| {
                                    d.child(div().h(px(1.)).mx(px(10.)).bg(primary(0.07)))
                                })
                                .child(row)
                        })),
                )
            })
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn search_uses_recordable_titles_and_retains_explicit_legacy_bindings() {
        let en = Language::English;
        let rows = matches_query("close other tabs", en);
        assert!(!rows.iter().any(|e| e.shortcut.is_some()));
        let b: Bindings = serde_json::from_str(r#"{"closeOtherTabs":["ctrl-f7"]}"#).unwrap();
        let rows = lookup_with_bindings("other close tabs", en, false, &b);
        assert_eq!(rows.last().unwrap().id, "closeOtherTabs");
        assert!(!lookup_with_bindings("ctrl+f7", en, false, &b).iter().any(|e|e.shortcut.is_some()));
        assert!(!lookup_with_bindings("other close tabs", en, true, &b).iter().any(|e|e.shortcut.is_some()));
    }

    #[test]
    fn live_keymap_reload_rebuilds_action_titles_and_cancels_held_results() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/examples/keymap-presentation.lua");
        let load = || Bindings::default().with_file(crate::shortcuts::file::Layer::load(&path).unwrap());
        let b = load();
        let mut search = Search {query:"work open tab".into(), ..Default::default()};
        let en = Language::English;
        search.sync_catalog(en,SettingsTab::Search,&b);
        assert_eq!(search.results.len(), 1);
        let row = search.results[0];
        assert_eq!(row.display_title(&b,en),"Open Work Tab");
        assert_eq!(row.destination,SettingsTab::Shortcuts);
        search.selection = Some(0);
        search.arm(Some(SearchButton::Result(0,row.id)));
        search.sync_catalog(en,SettingsTab::Search,&load());
        assert!(search.pressed.is_none() && search.selection.is_none());
        assert_eq!(search.results.len(),1);
        search.sync_catalog(en,SettingsTab::Search,&Bindings::default());
        assert!(search.results.is_empty());
        assert_eq!(search.query,"work open tab");
        assert!(lookup_with_bindings("work open tab",en,true,&b).is_empty());
    }

    #[test]
    fn locale_change_refreshes_both_catalogs_without_editing_the_query() {
        for (query, server_only, page) in [
            ("字体", false, SettingsTab::Terminal),
            ("端口", true, SettingsTab::Server),
        ] {
            let mut search = Search {
                query: query.into(), server_only, focused: true, ..Default::default()
            };
            search.sync_language(Language::SimplifiedChinese, SettingsTab::Search);
            assert!(search.sidebar().iter().any(|(tab, _)| *tab == page));
            search.selection = Some(0);
            let row = SearchButton::Result(0, search.results[0].id);
            search.arm(Some(row));
            search.sync_language(Language::SimplifiedChinese, SettingsTab::Search);
            assert_eq!(search.pressed, Some(row));
            search.sync_language(Language::English, SettingsTab::Search);
            assert_eq!(search.sidebar(), vec![(SettingsTab::Search, false)]);
            assert!(search.focused && search.query == query);
            assert_eq!(search.finish_press(row, true), None);
            assert_eq!(search.selection, None);
            assert_eq!(search.target.get(), None);
        }
    }

    #[test]
    fn reconnect_restores_the_last_section_once_without_overwriting_new_requests() {
        let mut search = Search::default();
        let page = SettingsTab::RemoteHosts;
        let relay = Some((page, "remote-hosts-relay"));
        search.last_server_target.set(relay);
        search.restore_server_target(page, false);
        assert_eq!(search.target.take(), Some("remote-hosts-relay"));
        search.restore_server_target(page, false);
        assert_eq!(search.target.get(), None);

        search.last_server_target.set(relay);
        search.target.set(Some("remote-hosts-this-mac"));
        search.restore_server_target(page, false);
        assert_eq!(search.target.take(), Some("remote-hosts-this-mac"));
        search.last_server_target.set(relay);
        search.restore_server_target(page, true);
        assert_eq!(search.target.get(), None);
        search.last_server_target.set(relay);
        search.restore_server_target(SettingsTab::Schedules, false);
        assert_eq!(search.target.get(), None);

        let old_frame = search.last_server_target.clone();
        search.reset_scroll();
        old_frame.set(relay);
        search.restore_server_target(page, false);
        assert_eq!(search.target.get(), None);
    }

    #[test]
    fn collapsing_advanced_cancels_only_its_nested_row_targets() {
        let search = Search::default();
        for id in ["feishu-target-chat-id", "feishu-card-footer-extension"] {
            search.target.set(Some(id));
            search.last_server_target.set(Some((SettingsTab::Integrations, id)));
            search.cancel_advanced_target();
            assert_eq!(search.target.get(), None);
            assert_eq!(search.last_server_target.get(), None);
        }
        search.target.set(Some("web-shell"));
        search.cancel_advanced_target();
        assert_eq!(search.target.get(), Some("web-shell"));
    }

    #[test]
    fn returning_to_results_reveals_the_keyboard_selection_without_reusing_a_detail_target() {
        let mut search = Search { query: "font".into(), ..Default::default() };
        search.rebuild(Language::English);
        let index = search.results.iter().position(|r| r.id == "font-size").unwrap();
        search.selection = Some(index);
        search.target.set(Some("typography"));
        search.reset_scroll();
        search.reveal_selection();
        assert_eq!(search.target.get(), Some("font-size"));
        assert_eq!(search.query, "font");
        search.rebuild(Language::English);
        search.reveal_selection();
        assert_eq!(search.target.get(), None);
    }

    #[test]
    fn locale_change_preserves_result_identity_and_destination_scroll() {
        let mut search = Search { query: "font".into(), ..Default::default() };
        search.rebuild(Language::English);
        let index = search.results.iter().position(|r| r.id == "font-size").unwrap();
        search.selection = Some(index);
        search.sync_language(Language::SimplifiedChinese, SettingsTab::Search);
        assert_eq!(search.results[search.selection.unwrap()].id, "font-size");
        assert_eq!(search.target.get(), Some("font-size"));
        search.target.set(Some("typography"));
        search.sync_language(Language::English, SettingsTab::Terminal);
        assert_eq!(search.target.get(), Some("typography"));
    }

    #[test]
    fn agent_commands_are_searchable_without_an_extra_sidebar_item() {
        for (query, language) in [("Agent Commands", Language::English), ("Agent 命令", Language::SimplifiedChinese)] {
            for standalone in [false,true] {
                let items=lookup(query,language,standalone);
                let entry=items.iter().find(|e|e.id=="agent-commands").unwrap();
                assert_eq!(entry.destination,SettingsTab::AgentCommands);
                assert_eq!(entry.page,SettingsTab::Integrations);
            }
        }
    }
    #[test]
    fn topic_routing_belongs_to_terminal_integrations_only() {
        for (query, language) in [("Topic Routing", Language::English), ("话题去向", Language::SimplifiedChinese)] {
            let items = matches_query(query, language);
            let entry = items.iter().find(|item| item.id == "feishu-topic-routing").unwrap();
            assert!(entry.destination == SettingsTab::Integrations);
            assert_eq!(entry.target, "feishu-topic-routing");
            assert!(lookup(query, language, true).iter().all(|e| e.id != entry.id));
        }
    }

    #[test]
    fn agents_general_is_local_and_searchable_in_both_languages() {
        let mut search = Search { server_only: true, agents: Some(SendShortcut::Enter), ..Default::default() };
        assert_eq!(search.sidebar().len(), 5);
        assert_eq!(search.sidebar()[0], (SettingsTab::AgentsGeneral, false));
        for query in ["composer enter", "回车 发送", "ctrl newline"] {
            search.query = query.into();
            search.rebuild(Language::English);
            assert_eq!(search.results[0].target, "composer-send-shortcut");
            assert_eq!(search.sidebar()[1], (SettingsTab::AgentsGeneral, true));
            for server in [true, false] {
                assert!(!lookup(query, Language::English, server).iter().any(|r| r.id == "deck-send-shortcut"));
            }
        }
    }

    #[test]
    fn server_window_uses_the_helper_catalog_and_four_routes() {
        let s = Search { server_only:true, ..Default::default() };
        assert_eq!(s.sidebar(), vec![(SettingsTab::Server,false),(SettingsTab::Integrations,true),
            (SettingsTab::Schedules,false),(SettingsTab::RemoteHosts,false)]);
        for (page,_) in s.sidebar() {
            assert!(SERVER_ENTRIES.iter().any(|entry|entry.destination==page));
        }
        for (language,query) in [(Language::English,"web port"), (Language::SimplifiedChinese,"端口")] {
            let hits=lookup(query,language,true);
            assert!(hits.iter().any(|item|item.target=="server-port"));
        }
        for entry in SERVER_ENTRIES.iter().filter(|entry| entry.page==SettingsTab::Server) {
            assert_ne!(Language::SimplifiedChinese.text(entry.detail),entry.detail,"{}",entry.id);
        }
        assert!(lookup("shortcuts", Language::English,true).iter().all(|e|e.page!=SettingsTab::Shortcuts));
        assert!(!matches_query("web port", Language::English).iter().any(|item|item.page==SettingsTab::Server));
    }

    fn ids(query: &str) -> Vec<&'static str> {
        matches_query(query, Language::English)
            .iter()
            .map(|e| e.id)
            .collect()
    }
    #[test]
    fn result_press_follows_the_original_entry_and_cancels_on_blur() {
        let mut state = Search {
            query: "font".into(),
            results: matches_query("font", Language::English),
            ..Default::default()
        };
        let row = SearchButton::Result(0, state.results[0].id);
        let cancelled = state.arm(Some(row));
        cancelled.set(false);
        assert_eq!(state.finish_press(row, true), Some(false));
        state.arm(Some(SearchButton::Clear)).set(false);
        assert_eq!(state.finish_press(SearchButton::Clear, true), Some(false));
        state.arm(Some(row));
        assert_eq!(state.finish_press(SearchButton::Clear, true), None);
        assert_eq!(state.finish_press(row, false), Some(false));
        assert_eq!(state.finish_press(row, true), None);
        state.arm(Some(row));
        state.results.swap(0, 1);
        assert_eq!(state.finish_press(row, true), Some(false));
        state.arm(Some(SearchButton::Clear));
        state.blur();
        assert_eq!(state.finish_press(SearchButton::Clear, true), None);
        state.arm(Some(SearchButton::Clear));
        state.reset_scroll();
        assert_eq!(state.finish_press(SearchButton::Clear, true), None);
        state.arm(Some(SearchButton::Clear));
        assert_eq!(state.finish_press(SearchButton::Clear, true), Some(true));
    }

    #[test]
    fn navigation_keeps_the_sidebar_editor_and_ignores_blank_queries() {
        let mut search = Search {
            focused: true,
            query: " \u{3000}".into(),
            ..Default::default()
        };
        let categories = Search::default().sidebar();
        assert!(!search.active());
        assert_eq!(search.sidebar(), categories);
        search.line.focus(&search.query, true);
        search.line.mark(&search.query, None, "字体", Some(1..1));
        search.target.set(Some("terminal-font"));
        search.reset_scroll();
        assert!(search.target.get().is_none());
        assert!(search.focused);
        assert_eq!(search.line.platform_selection(&search.query).range, 1..1);
        search.blur();
        assert!(!search.focused);
        assert_eq!(search.line.selected(&search.query), 0..search.query.len());
    }

    #[test]
    fn catalog_and_rank_follow_settings_navigation() {
        assert_eq!(ENTRIES.len(), 103);
        assert_eq!(ids("mesh")[0], "remote-hosts-mesh");
        assert_eq!(matches_query("自动发现", Language::SimplifiedChinese)[0].target, "remote-hosts-mesh");
        assert_eq!(
            ENTRIES.len(),
            ENTRIES
                .iter()
                .map(|e| e.id)
                .collect::<std::collections::HashSet<_>>()
                .len()
        );
        assert_eq!(ids("  FoNt\tSpacing ")[0], "typography");
        assert_eq!(
            &ids("font")[..3],
            &["terminal-font", "font-size", "font-style"]
        );
        assert_eq!(ids("taskbar"), ["app-icon-visibility"]);
        assert_eq!(ids("twilight")[0], "app-icon");
        assert_eq!(
            matches_query("系统托盘", Language::SimplifiedChinese)[0].target,
            "app-icon"
        );
        assert_eq!(ids("iterm"), ["import-theme"]);
        assert_eq!(ids("OSC 777"), ["terminal-notifications"]);
        assert_eq!(ids("remote server")[0], "remote-hosts");
        assert!(ids("automatic software update").is_empty());
        assert!(ids("  ").is_empty());
        assert_eq!(
            matches_query("font smoothing", Language::English)[0].destination,
            SettingsTab::AdvancedFont
        );
        assert_eq!(
            matches_query("horizontal padding", Language::English)[0].destination,
            SettingsTab::PaneBehavior
        );
        assert!(
            matches_query("new tab", Language::English)
                .iter()
                .any(|e| e.page == SettingsTab::Shortcuts && e.title == "New Tab")
        );
    }
    #[test]
    fn terminal_settings_land_on_their_own_sections() {
        for (query, target) in [
            ("key sequence hints", "keyboard"),
            ("option key", "keyboard"),
            ("prefer generated titles", "titles"),
            ("show recently used paths", "path-browser"),
            ("startup command", "shell"),
            ("restore sessions on launch", "restore"),
            ("smooth terminal resizing", "resizing"),
            ("links that open apps", "links"),
        ] {
            let entries = matches_query(query, Language::English);
            assert_eq!(entries[0].destination, SettingsTab::Terminal);
            assert_eq!(entries[0].target, target);
        }
    }

    #[test]
    fn developer_routes_use_windows_capabilities() {
        for (term, id) in [
            ("directx", "developer-experimental"),
            ("缓存终端", "developer-experimental"),
            ("named pipe", "developer-local-api"),
            ("installation status", "developer-installation"),
            ("developer mode", "developer-mode"),
        ] {
            let hits = matches_query(term, Language::SimplifiedChinese);
            assert_eq!(hits[0].id, id);
            assert_eq!(hits[0].destination, SettingsTab::Developer);
            assert_eq!(hits[0].target, id);
        }
    }

    #[test]
    fn localized_terms_and_sidebar_groups() {
        for (id, q) in [
            ("feishu-show-tool-calls", "工具调用"),
            ("feishu-show-thinking", "思考过程"),
            ("feishu-show-tool-calls", "tool calls"),
        ] {
            assert!(
                matches_query(q, Language::SimplifiedChinese)
                    .iter()
                    .any(|e| e.id == id && e.target == "feishu-bridge")
            );
        }
        let search = Search {
            query: "font".into(),
            results: matches_query("font", Language::English),
            ..Default::default()
        };
        assert_eq!(
            search.sidebar(),
            [
                (SettingsTab::Search, false),
                (SettingsTab::Terminal, true),
                (SettingsTab::Shortcuts, false)
            ]
        );
    }
    #[test]
    fn update_search_routes_both_actions_to_the_interface_card() {
        for (query, language, expected) in [
            ("automatic updates", Language::English, "automatic-updates"),
            ("Check for Updates", Language::English, "check-for-updates"),
            ("自动更新", Language::SimplifiedChinese, "automatic-updates"),
            ("检查更新", Language::SimplifiedChinese, "check-for-updates"),
        ] {
            let first = matches_query(query, language)[0];
            assert_eq!((first.id, first.target), (expected, "updates"));
            assert_eq!(first.destination, SettingsTab::Interface);
        }
    }

    #[test]
    fn unicode_deletion_and_replace_selection() {
        let mut s = Search::default();
        s.line.commit(&mut s.query, None, "字体🕒", false);
        s.line.move_key(&s.query, "left", false, false);
        s.line.delete(&mut s.query, true, false, false);
        assert_eq!(s.query, "字🕒");
        s.line.delete(&mut s.query, false, false, false);
        assert_eq!(s.query, "字");
        s.line.focus(&s.query, true);
        s.line.commit(&mut s.query, None, "font\nspacing", false);
        assert_eq!(s.query, "font spacing");
    }
}
