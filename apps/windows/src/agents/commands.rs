//! Agents' command palette searches the same conversations as its sidebar.
use super::*;
use crate::chrome::toolbar::{glyph, sized_glyph};
use composer::Draft;
const ROW: f32 = 50.;
const VIEW: f32 = 340.;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Action {
    Select(Key),
    NewTab,
    NewSession,
    Conversation,
    Remote,
    Inspector,
    Sidebar,
    Theme,
    Terminal,
}

/// DeckStore.selectAdjacentThread and selectThreadByIndex operate on the
/// same live list as the command palette, independent of sidebar presentation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ThreadJump {
    Previous,
    Next,
    Index(usize),
}
impl ThreadJump {
    pub(super) fn parse(key: &str, shift: bool) -> Option<Self> {
        if shift {
            return None;
        }
        match key.as_bytes() {
            b"[" => Some(Self::Previous),
            b"]" => Some(Self::Next),
            [digit @ b'1'..=b'9'] => Some(Self::Index(usize::from(*digit - b'1'))),
            _ => None,
        }
    }
    fn target(self, current: Option<usize>, count: usize) -> Option<usize> {
        if count == 0 {
            return None;
        }
        match (self, current) {
            (Self::Index(i), _) => (i < count).then_some(i),
            (_, None) => Some(0),
            (Self::Previous, Some(0)) => Some(count - 1),
            (Self::Previous, Some(i)) => Some(i - 1),
            (Self::Next, Some(i)) => Some((i + 1) % count),
        }
    }
}

fn thread_subtitle(host: Option<&str>, session: &str, agent: Option<&str>) -> String {
    let host = host.unwrap_or("Local");
    let agent = agent.filter(|s| !s.trim().is_empty()).unwrap_or("Shell");
    format!("{host} / {session} · {agent}")
}

#[derive(Clone)]
struct Entry {
    action: Action,
    title: String,
    detail: String,
    shortcut: &'static str,
    icon: Option<usize>,
    stat: Option<(usize, usize)>,
}
impl Entry {
    // Keep the host and agent visible on either side of long session names.
    fn detail_width(&self) -> f32 {
        // Border, list padding, row padding, icon and its trailing gap.
        let mut width = 560. - 2. - 16. - 20. - 30.;
        if !self.shortcut.is_empty() {
            width -= 22. + self.shortcut.chars().map(|c| if c.is_ascii() { 5.6 } else { 10. }).sum::<f32>();
        }
        if let Some((a, d)) = self.stat {
            let count_width = |n: usize| {
                if n == 0 { 0. } else { (n.ilog10() + 2) as f32 * 5.9 }
            };
            width -= 13. + count_width(a) + count_width(d);
        }
        width
    }

    fn matches(&self, terms: &[&str]) -> bool {
        if terms.is_empty() {
            return true;
        }
        let text = format!("{} {} {}", self.title, self.detail, self.shortcut).to_lowercase();
        terms.iter().all(|word| text.contains(word))
    }
}

/// The live text field is removed immediately on dismissal. Preserve the
/// displayed results and scroll position only for the remaining fade.
#[derive(Default)]
pub(super) struct Transition {
    leaving: Option<(Search, Vec<Entry>)>,
    clock: Option<transition::Clock>,
    from: f32,
    alpha: f32,
}
impl Transition {
    pub(super) fn closing(&self) -> bool {
        self.leaving.is_some()
    }
    fn begin(&mut self, leaving: Option<(Search, Vec<Entry>)>) {
        self.leaving = leaving;
        self.from = self.alpha;
        self.clock = Some(transition::Clock::start());
    }
    fn advance(&mut self, enabled: bool) -> bool {
        let Some(clock) = self.clock else {
            return false;
        };
        let showing = !self.closing();
        let target = if showing { 1. } else { 0. };
        self.alpha = if enabled {
            transition::fade(self.from, showing, clock.elapsed())
        } else {
            target
        };
        if self.alpha == target {
            self.leaving = None;
            self.clock = None;
            return false;
        }
        true
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Editor {
    Composer,
    Drawer,
    Inspector { address: bool },
}

struct ReturnFocus {
    key: Key,
    pane: Weak<TerminalPane>,
    editor: Editor,
}

impl ReturnFocus {
    fn capture(v: &Agents) -> Option<Self> {
        let row = v.current()?;
        let editor = if v.drawer.editing {
            Editor::Drawer
        } else if v.inspector.editing {
            Editor::Inspector { address: v.inspector.web_active() }
        } else if v.composer.focused {
            Editor::Composer
        } else {
            return None;
        };
        Some(Self { key: row.key, pane: row.pane.clone(), editor })
    }

    fn restore(self, v: &mut Agents) {
        if !v.current().is_some_and(|row| row.key == self.key && row.pane.ptr_eq(&self.pane)) {
            return;
        }
        match self.editor {
            Editor::Composer => {
                if let Some(draft) = v.composer.draft() {
                    draft.line.restart_blink();
                    v.composer.focused = true;
                }
            }
            Editor::Drawer if v.drawer.shown || v.terminal => {
                v.drawer.command.line.restart_blink();
                v.drawer.editing = true;
            }
            Editor::Inspector { address } => v.inspector.restore_editor(address),
            _ => {}
        }
    }
}

pub(super) struct Search {
    pub field: Draft,
    query: String,
    index: usize,
    scroll: ScrollHandle,
    blink: settings_line::CaretTimer,
    previous: Option<ReturnFocus>,
}
impl Search {
    fn new(previous: Option<ReturnFocus>) -> Self {
        let mut field = Draft::filter();
        field.line.focus("", false);
        Self {
            field,
            previous,
            query: String::new(),
            index: 0,
            scroll: ScrollHandle::new(),
            blink: Default::default(),
        }
    }
    fn sync(&mut self, count: usize) {
        if self.field.text != self.query || self.index >= count {
            self.query.clone_from(&self.field.text);
            self.index = 0;
            self.scroll.set_offset(gpui::point(px(0.), px(0.)));
        }
    }
    fn step(&mut self, count: usize, up: bool) {
        self.sync(count);
        if count == 0 {
            return;
        }
        self.index = if up {
            (self.index + count - 1) % count
        } else {
            (self.index + 1) % count
        };
        let center = 8. + ROW * self.index as f32 + (ROW - 3.) / 2.;
        let end = (13. + ROW * count as f32 - VIEW).max(0.);
        self.scroll.set_offset(gpui::point(
            px(0.),
            -px((center - VIEW / 2.).clamp(0., end)),
        ));
    }
}

impl Palette {
    pub(super) fn card(self) -> Hsla {
        rgb(if self.canvas.l < 0.5 {
            0x141518
        } else {
            0xf7f8fa
        })
        .into()
    }
    pub(super) fn raised(self) -> Hsla {
        rgb(if self.canvas.l < 0.5 {
            0x1c1d22
        } else {
            0xffffff
        })
        .into()
    }
    pub(super) fn tertiary(self) -> Hsla {
        rgb(if self.canvas.l < 0.5 {
            0x6b7280
        } else {
            0x8b92a0
        })
        .into()
    }
    pub(super) fn accent(self) -> Hsla {
        rgb(if self.canvas.l < 0.5 {
            0x60a5fa
        } else {
            0x2563eb
        })
        .into()
    }
    pub(super) fn cap(self, text: &'static str) -> gpui::Div {
        div()
            .px(px(5.))
            .h(px(18.))
            .rounded(px(4.))
            .flex()
            .items_center()
            .bg(self.pill())
            .border_1()
            .border_color(self.card_border())
            .font_family("Consolas")
            .text_size(px(10.))
            .font_weight(FontWeight::MEDIUM)
            .text_color(self.tertiary())
            .child(text)
    }
}
impl Agents {
    fn live_threads(&self) -> impl Iterator<Item = &Row> {
        // Rows are already in session, tab, then split order within a host.
        self.side.connected_hosts().flat_map(move |host| {
            self.rows
                .iter()
                .filter(move |row| row.key.host == host && !self.pending.contains(row.key))
        })
    }
    fn jump_thread(&mut self, jump: ThreadJump, cx: &mut Context<Self>) {
        let keys = self.live_threads().map(|r| r.key).collect::<Vec<_>>();
        let current = keys.iter().position(|&k| Some(k) == self.selection);
        if let Some(i) = jump.target(current, keys.len()) {
            self.select(Some(keys[i]), cx);
            self.show_selection(cx);
        }
    }
    fn entries(&self) -> Vec<Entry> {
        use Action::*;
        let zh = self.language.is_chinese();
        let tr = |a: &'static str, b: &'static str| if zh { a } else { b };
        let mut list: Vec<_> = self
            .live_threads()
            .map(|row| Entry {
                action: Select(row.key),
                title: row.title.clone(),
                detail: {
                    let host = row.key.host.and_then(|id| self.side.host_name(id));
                    let agent = row.pane.upgrade().and_then(|pane| {
                        pane.deck_agent_name()
                            .map(str::to_owned)
                            .or_else(|| pane.program_name.lock().ok().map(|s| s.clone()))
                    });
                    thread_subtitle(host, &row.session_name, agent.as_deref())
                },
                shortcut: if Some(row.key) == self.selection {
                    tr("当前", "Current")
                } else {
                    ""
                },
                icon: Some(row.icon),
                stat: self.inspector.thread_totals(row),
            })
            .collect();
        let mut add = |action, title: &str, detail: &str, shortcut| {
            list.push(Entry {
                action,
                title: title.into(),
                detail: detail.into(),
                shortcut,
                icon: None,
                stat: None,
            })
        };
        add(
            NewTab,
            tr("新建 Tab（选择 Agent）", "New Tab (Choose Agent)"),
            tr(
                "在当前 Session 下新建一个标签页并选择 Coding Agent",
                "Choose a coding agent for a new tab in this session",
            ),
            "Ctrl+T",
        );
        add(
            NewSession,
            tr("新建 Session", "New Session"),
            tr(
                "创建全新工作区 Session 并自动打开首个 Agent 选择标签",
                "Create a workspace and choose its first agent",
            ),
            "Ctrl+Shift+N",
        );
        add(
            Conversation,
            tr("新建 Agent 对话", "New Agent Conversation"),
            tr("快速开始新的 Agent 标签页", "Start a new agent tab"),
            "Ctrl+N",
        );
        add(
            Remote,
            tr("连接远端 Fugue Server", "Connect to Remote Fugue Server"),
            tr(
                "通过 HTTP / WebSocket 或 Relay 配对链接接入远端主机",
                "Connect over HTTP, WebSocket or a Relay pairing link",
            ),
            "Ctrl+Shift+K",
        );
        add(
            Inspector,
            if self.inspector.visible {
                tr("隐藏右侧 Diff 与文件面板", "Hide Changes and Files")
            } else {
                tr("显示右侧 Diff 与文件面板", "Show Changes and Files")
            },
            tr(
                "切换 Git Changes 与工作区文件树",
                "Toggle Git changes and workspace files",
            ),
            "Ctrl+D",
        );
        add(
            Sidebar,
            if self.sidebar {
                tr("收起左侧边栏", "Hide Sidebar")
            } else {
                tr("展开左侧边栏", "Show Sidebar")
            },
            tr(
                "专注单对话阅读与编辑视图",
                "Focus on the current conversation",
            ),
            "Ctrl+B",
        );
        add(
            Theme,
            if self.theme.dark {
                tr("切换为浅色外观 (Light)", "Switch to Light Appearance")
            } else {
                tr("切换为深色外观 (Dark)", "Switch to Dark Appearance")
            },
            tr(
                "同步调整窗口 Chrome、代码块高亮与 Diff 配色",
                "Update window colors, code highlighting and diffs",
            ),
            "Ctrl+Shift+T",
        );
        if self.current().is_some_and(|r| r.pane.upgrade().is_some()) {
            // Preview and reveal remain available via the drawer and sidebar.
            add(
                Terminal,
                if self.drawer.shown || self.terminal {
                    tr("收起底部终端抽屉", "Hide Terminal Drawer")
                } else {
                    tr("打开底部终端抽屉", "Show Terminal Drawer")
                },
                tr(
                    "查看与交互当前 Fugue Terminal 标签的输出",
                    "Interact with the current Fugue terminal",
                ),
                "Ctrl+J",
            );
        }
        if let Some(search) = &self.search {
            let q = search.field.text.to_lowercase();
            let terms: Vec<_> = q.split_whitespace().collect();
            list.retain(|entry| entry.matches(&terms));
        }
        list
    }
    fn open_search(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        if self.search.is_some() {
            return;
        }
        if let Some(m) = self.pending.picker.take() {
            self.composer.focused = m.restore_focus;
        }
        let restore = ReturnFocus::capture(self);
        self.pending.end_edit();
        self.composer.blur();
        self.inspector.blur();
        self.drawer.blur();
        self.link_menu = None;
        self.inspector.cover_web();
        self.focus.focus(w);
        self.search = Some(Search::new(restore));
        self.palette_transition.begin(None);
        cx.notify();
    }
    fn dismiss_search(&mut self, cx: &mut Context<Self>) {
        if self.search.is_none() {
            return;
        }
        let entries = self.entries();
        if let Some(mut search) = self.search.take() {
            search.blink.stop();
            search.field.line.blur();
            if let Some(previous) = search.previous.take() {
                previous.restore(self);
            }
            self.palette_transition.begin(Some((search, entries)));
            cx.notify();
        }
    }
    pub(super) fn advance_commands(&mut self, w: &mut Window) {
        if self.palette_transition.clock.is_some()
            && self
                .palette_transition
                .advance(self.motion != Motion::Off && !crate::config::reduce_motion())
        {
            w.request_animation_frame();
        }
    }
    pub(super) fn add_remote_host(&mut self, cx: &mut Context<Self>) {
        self.execute_entry(Action::Remote, cx);
    }
    fn execute_entry(&mut self, action: Action, cx: &mut Context<Self>) {
        use Action::*;
        self.dismiss_search(cx);
        match action {
            Select(key) => {
                if self.rows.iter().any(|r| r.key == key) {
                    self.select(Some(key), cx);
                    self.show_selection(cx);
                }
            }
            NewSession | NewTab | Conversation => {
                self.create_pending(action == NewSession, None, cx)
            }
            Sidebar => self.toggle(cx),
            Inspector => self.toggle_inspector(cx),
            Terminal => {
                self.set_terminal(false, !self.terminal && !self.drawer.shown, cx);
                self.read_current(cx);
            }
            Theme | Remote => {
                let Some(window) = self.workspace_window(cx) else {
                    return;
                };
                let _ = window.update(cx, |v, w, cx| {
                    if action == Theme {
                        v.toggle_appearance();
                    } else {
                        #[cfg(windows)]
                        if crate::agents_app() {
                            let _ = desktop::companion::open(false, desktop::companion::Destination::AddHost);
                            return;
                        }
                        if let Some(w) = w {
                            hotkey::show(w, cx);
                            v.execute_command(AppCommand::AddRemoteHost, w, cx);
                        }
                    }
                    cx.notify();
                });
                self.sync(cx);
            }
        }
    }
    pub(super) fn control_command(
        &mut self,
        key: &str,
        shift: bool,
        held: bool,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !shift && matches!(key, "," | "comma") {
            if !held {
                server_window::show_agents(w, cx);
            }
            return true;
        }
        if let Some(jump) = ThreadJump::parse(key, shift) {
            if !held {
                self.jump_thread(jump, cx);
            }
            return true;
        }
        let action = match (key, shift) {
            ("k", false) => None,
            ("k", true) => Some(Action::Remote),
            ("t", false) => Some(Action::NewTab),
            ("t", true) => Some(Action::Theme),
            ("n", true) => Some(Action::NewSession),
            ("n", false) => Some(Action::Conversation),
            ("w", false) if self.pending_tab().is_some() => {
                if !held {
                    self.close_current_pending(cx);
                }
                return true;
            }
            _ => return false,
        };
        if !held {
            if let Some(action) = action {
                self.execute_entry(action, cx)
            } else {
                self.open_search(w, cx)
            }
        }
        true
    }
    pub(super) fn command_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let k = &e.keystroke;
        let ctrl = k.modifiers.control && !k.modifiers.alt && !k.modifiers.platform;
        let key = k.key.as_str();
        if self.search.is_some() {
            #[cfg(windows)]
            crate::terminal::ime::finish_if_ended(self, w, cx);
            let entries = self.entries();
            let search = self.search.as_mut().unwrap();
            search.sync(entries.len());
            if search.field.line.composition_id().is_some() {
                if matches!(key, "enter" | "up" | "down" | "escape") {
                    cx.stop_propagation();
                }
                return true;
            }
            match key {
                "escape" => self.dismiss_search(cx),
                "m" if ctrl && k.modifiers.shift && !e.is_held => {
                    self.dismiss_search(cx);
                    self.model_key(e, w, cx);
                }
                "k" if ctrl && !e.is_held => {
                    self.dismiss_search(cx);
                    if k.modifiers.shift {
                        self.add_remote_host(cx);
                    }
                }
                "up" | "down" => search.step(entries.len(), key == "up"),
                "enter" => {
                    if let Some(entry) = entries.get(search.index).filter(|_| !e.is_held) {
                        self.execute_entry(entry.action, cx)
                    }
                }
                _ => {
                    let d = &mut search.field;
                    if d.line.key(&mut d.text, k, false, cx).is_none() && !ctrl {
                        return true;
                    }
                }
            }
        } else if !ctrl || !self.control_command(key, k.modifiers.shift, e.is_held, w, cx) {
            return false;
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
    pub(super) fn top_button(
        &self,
        new: bool,
        width: f32,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        div()
            .id(if new { "agents-new" } else { "agents-commands" })
            .deck_help(match (new, self.language.is_chinese()) {
                (true, true) => "新建 Tab (Ctrl+T)",
                (false, true) => "命令面板 (Ctrl+K)",
                (true, false) => "New Tab (Ctrl+T)",
                (false, false) => "Command Palette (Ctrl+K)",
            })
            .absolute()
            .top(px(12.))
            .left(px(width - if new { 39. } else { 69.25 }))
            .w(px(30.))
            .h(px(26.))
            .rounded(px(6.))
            .occlude()
            .flex()
            .items_center()
            .justify_center()
            .hover(move |s| s.bg(p.hover))
            .child(glyph(if new { "+" } else { "⌘" }, p.muted, false))
            .on_click(cx.listener(move |v, _, w, cx| {
                if new {
                    v.create_pending(false, None, cx)
                } else {
                    v.open_search(w, cx)
                }
            }))
            .into_any_element()
    }

    pub(super) fn command_overlay(
        &mut self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let active = self.search.is_some();
        let alpha = self.palette_transition.alpha;
        let (s, entries) = if active {
            let entries = self.entries();
            (self.search.as_mut()?, entries)
        } else {
            let (previous, entries) = self.palette_transition.leaving.as_mut()?;
            (previous, entries.clone())
        };
        let count = entries.len();
        let dark = self.theme.dark;
        let zh = self.language.is_chinese();
        s.sync(count);
        let d = &s.field;
        let next = if active && w.is_window_active() {
            d.line.caret_phase().1
        } else {
            None
        };
        s.blink.schedule(next, cx);
        let focus = self.focus.clone();
        let target = cx.entity();
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = p.tertiary();
        theme.accent_solid = p.accent();
        let hint = if zh {
            "搜索对话、项目或运行命令…"
        } else {
            "Search conversations, projects or commands…"
        };
        let field = div()
            .relative()
            .flex_1()
            .min_w_0()
            .h(px(22.))
            .cursor_text()
            .child(
                d.line
                    .field(&d.text, hint, active, false, false, 14., theme),
            )
            .when(active, |field| {
                field.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |b, _, w, cx| {
                            w.handle_input(&focus, ElementInputHandler::new(b, target), cx)
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    v.focus.focus(w);
                    if let Some(s) = &mut v.search {
                        s.field.line.down(&s.field.text, e);
                        cx.notify();
                    }
                }),
            );
        let border = p.ink.opacity(0.08);
        let head = div()
            .flex()
            .items_center()
            .w_full()
            .h(px(46.))
            .px(px(16.))
            .gap(px(10.))
            .border_b_1()
            .border_color(border)
            .child(sized_glyph("switcher-search", p.muted, false, 16.))
            .child(field)
            .when(!d.text.is_empty(), |b| {
                b.child(
                    div()
                        .id("clear-search")
                        .child(sized_glyph("clear-filter", p.tertiary(), false, 15.))
                        .on_click(cx.listener(|v, _, _, cx| {
                            if let Some(s) = &mut v.search {
                                s.field = Draft::filter();
                                s.field.line.focus("", false);
                                cx.notify();
                            }
                        })),
                )
            })
            .child(p.cap("Esc"));
        let results = if count == 0 {
            div()
                .h(px(118.))
                .w_full()
                .flex()
                .flex_col()
                .justify_center()
                .items_center()
                .gap(px(6.))
                .text_size(px(12.5))
                .text_color(p.muted)
                .font_weight(FontWeight::MEDIUM)
                .child(sized_glyph("deck-no-results", p.tertiary(), false, 22.))
                .child(if zh {
                    "没有匹配的对话或命令"
                } else {
                    "No matching conversations or commands"
                })
                .into_any_element()
        } else {
            let mut list = div()
                .id("deck-command-list")
                .w_full()
                .h(px((count as f32 * ROW + 13.).min(VIEW)))
                .p(px(8.))
                .overflow_y_scroll()
                .track_scroll(&s.scroll);
            for (i, entry) in entries.into_iter().enumerate() {
                let action = entry.action;
                let on = i == s.index;
                let ink = if on { p.ink } else { p.muted };
                let icon = if let Some(id) = entry.icon {
                    inline_icon(id, dark).into_any_element()
                } else {
                    use Action::*;
                    match action {
                        Terminal => crate::chrome::pane_symbol(">_", ink).into_any_element(),
                        _ => sized_glyph(
                            match action {
                                NewTab => "deck-tab",
                                NewSession => "switcher-new",
                                Conversation => "deck-compose",
                                Remote => "deck-network",
                                Theme if dark => "deck-sun",
                                Theme => "deck-moon",
                                Sidebar => "◧",
                                _ => "◨",
                            },
                            ink,
                            false,
                            16.,
                        )
                        .into_any_element(),
                    }
                };
                let detail = caption::middle_label(w, &entry.detail, 11., entry.detail_width());
                // The live thread list can reorder between mouse down and release.
                // Keep the pressed state on its action, never on a recycled index.
                let row = div()
                    .id(gpui::SharedString::from(format!("deck-command-{action:?}")))
                    .w_full()
                    .h(px(ROW - 3.))
                    .px(px(10.))
                    .rounded(px(8.))
                    .when(i > 0, |b| b.mt(px(3.)))
                    .when(on, |b| b.bg(p.selected))
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .child(div().w(px(20.)).flex().justify_center().child(icon))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap(px(1.))
                            .child(
                                div()
                                    .truncate()
                                    .text_size(px(13.))
                                    .line_height(px(16.))
                                    .font_weight(FontWeight::MEDIUM)
                                    .child(entry.title),
                            )
                            .child(
                                div()
                                    .truncate()
                                    .text_size(px(11.))
                                    .line_height(px(14.))
                                    .text_color(p.tertiary())
                                    .child(detail),
                            ),
                    )
                    .when_some(entry.stat, |b, stat| b.child(inspector::palette_counts(stat, dark)))
                    .when(!entry.shortcut.is_empty(), |b| {
                        b.child(p.cap(entry.shortcut))
                    })
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if v.search.is_some() && v.entries().get(i).is_some_and(|e| e.action == action) {
                            v.execute_entry(action, cx);
                        }
                    }));
                list = list.child(row);
            }
            list.into_any_element()
        };
        let footer = div()
            .flex()
            .w_full()
            .items_center()
            .gap(px(4.))
            .px(px(14.))
            .h(px(34.))
            .text_size(px(11.))
            .text_color(p.tertiary())
            .rounded_b(px(13.))
            .bg(p.card())
            .border_t_1()
            .border_color(border)
            .child(p.cap("↑↓"))
            .child(if zh { "选择" } else { "Select" })
            .child(div().ml(px(10.)).child(p.cap("↵")))
            .child(if zh { "执行" } else { "Run" })
            .child(div().flex_1())
            .child(if zh {
                format!("{count} 项")
            } else if count == 1 {
                "1 item".into()
            } else {
                format!("{count} items")
            });
        let panel = div()
            .w(px(560.))
            .rounded(px(14.))
            .bg(p.raised())
            .border_1()
            .border_color(p.strong_border())
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., if dark { 0.55 } else { 0.16 }),
                offset: gpui::point(px(0.), px(12.)),
                blur_radius: px(28.),
                spread_radius: px(0.),
            }])
            .overflow_hidden()
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(head)
            .child(results)
            .when(count > 0, |panel| {
                panel.child(Self::rail(&s.scroll, RailAxis::Vertical, p, cx))
            })
            .child(footer);
        Some(transition::layer(
            div()
                .id("agents-command-scrim")
                .opacity(alpha)
                .absolute()
                .inset_0()
                .occlude()
                .flex()
                .justify_center()
                .items_start()
                .pt(px(88.))
                .bg(hsla(0., 0., 0., if dark { 0.52 } else { 0.24 }))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, _, _, cx| {
                        v.dismiss_search(cx);
                        cx.stop_propagation();
                    }),
                )
                .child(panel),
            active,
        ))
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_transition(
        &mut self,
        time: Option<f32>,
        cx: &mut Context<Self>,
    ) {
        if let Some(clock) = self.slide.as_mut() {
            clock.sample = time;
        }
        if let Some(clock) = self.palette_transition.clock.as_mut() {
            clock.sample = time;
        }
        cx.notify();
    }
    pub(in crate::workspace_view) fn motion_state(&self) -> (f32, f32, bool, bool) {
        (
            self.fraction(),
            self.palette_transition.alpha,
            self.palette_transition.closing(),
            self.slide.is_some() || self.palette_transition.clock.is_some(),
        )
    }
    pub(in crate::workspace_view) fn fixture_switch_ime_editor(
        &mut self, w: &mut Window, cx: &mut Context<Self>,
    ) {
        // A pointer action can move focus even while the keyboard belongs
        // to the IME. Deliver both late results before the next paint.
        assert!(crate::terminal::ime::owner(w).is_some());
        self.open_search(w, cx);
        self.replace_text_in_range(None, "late prompt", w, cx);
        assert!(self.search.as_ref().unwrap().field.text.is_empty());
        assert!(crate::terminal::ime::owner(w).is_none());
        self.replace_and_mark_text_in_range(None, "cha", None, w, cx);
        assert_eq!(self.marked_text_range(w, cx), Some(0..3));
        self.dismiss_search(cx);
        assert!(self.composer.focused);
        self.replace_text_in_range(None, "late search", w, cx);
        assert!(self.composer.draft().unwrap().text.is_empty());
        assert!(crate::terminal::ime::owner(w).is_none());
        self.replace_and_mark_text_in_range(None, "jian", Some(4..4), w, cx);
        assert_eq!(self.marked_text_range(w, cx), Some(0..4));
    }

    pub(in crate::workspace_view) fn command_state(&self) -> Option<(usize, usize)> {
        self.search
            .as_ref()
            .map(|s| (self.entries().len(), s.index))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn disabled_motion_completes_the_palette_and_releases_its_old_field() {
        let mut state = Transition::default();
        state.begin(None);
        assert!(!state.advance(false));
        assert_eq!(state.alpha, 1.);
        state.begin(Some((Search::new(None), vec![])));
        assert!(state.closing());
        assert!(!state.advance(false));
        assert!(!state.closing());
        assert!(state.clock.is_none());
        assert_eq!(state.alpha, 0.);
    }
    #[test]
    fn deck_thread_numbers_are_one_based_and_do_not_wrap() {
        for i in 1..=9 {
            let key = i.to_string();
            let jump = ThreadJump::parse(&key, false).unwrap();
            assert_eq!(jump.target(None, 9), Some(i - 1));
            assert_eq!(jump.target(Some(0), i - 1), None);
            assert_eq!(ThreadJump::parse(&key, true), None);
        }
        for key in ["0", "10", "", "{", "}", "！"] {
            assert_eq!(ThreadJump::parse(key, false), None);
        }
    }
    #[test]
    fn adjacent_thread_wraps_and_starts_at_first_from_a_draft() {
        for (key, first, last) in [("[", 3, 2), ("]", 1, 0)] {
            let jump = ThreadJump::parse(key, false).unwrap();
            assert_eq!(jump.target(Some(0), 4), Some(first));
            assert_eq!(jump.target(Some(3), 4), Some(last));
            assert_eq!(jump.target(Some(0), 1), Some(0));
            assert_eq!(jump.target(None, 0), None);
            assert_eq!(jump.target(None, 4), Some(0));
            assert_eq!(ThreadJump::parse(key, true), None);
        }
    }
    #[test]
    fn thread_search_matches_host_session_and_agent_without_parsing_display_labels() {
        let entry = Entry {
            action: Action::NewTab,
            title: "Review".into(),
            detail: thread_subtitle(Some("lab · east"), "Tools · CI", Some("Claude Code")),
            shortcut: "Current",
            icon: None,
            stat: None,
        };
        assert_eq!(entry.detail, "lab · east / Tools · CI · Claude Code");
        assert!(entry.matches(&["review", "east", "tools", "claude", "current"]));
        assert!(!entry.matches(&["local"]));
        assert_eq!(thread_subtitle(None, "Work", None), "Local / Work · Shell");
        assert_eq!(
            thread_subtitle(None, "Work", Some("Codex")),
            "Local / Work · Codex"
        );
    }
    #[test]
    fn title_project_and_shortcut_share_one_filter() {
        let entry = Entry {
            action: Action::NewTab,
            title: "新建 Agent".into(),
            detail: "Meridian · 状态".into(),
            shortcut: "Ctrl+T",
            icon: None,
            stat: None,
        };
        assert!(entry.matches(&["状态", "agent", "merid", "ctrl+t"]));
        assert!(!entry.matches(&["状态", "terminal"]));
    }
    #[test]
    fn detail_reserves_width_for_the_current_badge_and_both_diff_counts() {
        let mut item = Entry {
            action: Action::Select(Key { host: None, pane: Uuid::new_v4() }),
            title: "Launch review".into(),
            detail: thread_subtitle(None, "Meridian", Some("Codex")),
            shortcut: "",
            icon: None,
            stat: None,
        };
        let plain = item.detail_width();
        item.shortcut = "Current";
        let current = item.detail_width();
        assert!(current < plain);
        item.stat = Some((31, 0));
        let additions = item.detail_width();
        assert!(additions < current);
        item.stat = Some((31, 908));
        assert!(item.detail_width() < additions);
        assert!(item.matches(&["meridian", "codex", "current"]));
        assert!(!item.matches(&["908"]));
    }

    #[test]
    fn selection_wraps_and_a_changed_query_resets_scroll() {
        let mut s = Search::new(None);
        s.step(12, true);
        assert_eq!(s.index, 11);
        assert!(s.scroll.offset().y < px(0.));
        s.step(12, false);
        assert_eq!(s.index, 0);
        s.step(12, true);
        s.field.text = "新建".into();
        s.sync(3);
        assert_eq!(s.index, 0);
        assert_eq!(s.scroll.offset().y, px(0.));
        s.step(0, true);
        assert_eq!(s.index, 0);
    }
}
