//! The header and terminal body have separate menus sharing navigation and presentation.
use super::*;
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Item {
    Command(AppCommand),
    Focus(Uuid),
    Return(Uuid),
    Topic(TopicAction),
    CopyLink,
    RevealLink,
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum TopicAction {
    Bind,
    Sync,
    Unbind,
}

impl TopicAction {
    fn offered(state: &serde_json::Value) -> Vec<Self> {
        let mut actions = vec![];
        if state["enabled"] == true {
            let bound = state["bound"] == true;
            if state["agent"] == true {
                actions.push(if bound { Self::Sync } else { Self::Bind });
            }
            if bound {
                actions.push(Self::Unbind);
            }
        }
        actions
    }

    fn info(self) -> (&'static str, &'static str, &'static str) {
        match self {
            Self::Bind => ("Bind & Stream to Feishu", "paperplane", "feishu.pane.bind"),
            Self::Sync => ("Sync Card to Feishu", "paperplane", "feishu.pane.sync"),
            Self::Unbind => ("Unbind from Feishu", "link-plus", "feishu.pane.unbind"),
        }
    }
}

struct Row {
    title: String,
    icon: &'static str,
    section: bool,
    enabled: bool,
    item: Item,
}
struct TerminalTarget {
    address: Option<String>,
}
pub(super) struct Menu {
    pub(super) press: MenuPress,
    terminal: Option<TerminalTarget>,
    source: pane_header::Target,
    position: Point<Pixels>,
    last_pointer: Point<Pixels>,
    selected: Option<usize>,
    rows: Vec<Row>,
    scroll: gpui::ScrollHandle,
    opened: Instant,
}
impl Menu {
    pub(super) fn motion_id(&self) -> menu_motion::Identity {
        menu_motion::Identity {
            opened: self.opened,
            anchor: self.position,
            kind: if self.terminal.is_some() {
                menu_motion::Kind::Terminal
            } else {
                menu_motion::Kind::Pane
            },
            child: None,
            detail: None,
        }
    }

    fn current(&self, view: &FugueWorkspace) -> bool {
        self.source.current(view) && (self.terminal.is_none()
            || view.focused_pane().is_some_and(|p| p.id == self.source.pane))
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn selected_title(&self) -> Option<&str> {
        self.rows.get(self.selected?).map(|r| r.title.as_str())
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn header_labels(&self) -> Vec<String> {
        assert!(self.terminal.is_none());
        self.rows.iter().map(|r| r.title.clone()).collect()
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn terminal_rows(&self) -> Vec<(&str, bool)> {
        assert!(self.terminal.is_some());
        self.rows
            .iter()
            .map(|r| (r.title.as_str(), r.enabled))
            .collect()
    }
    pub(super) fn type_select(&mut self, search: &mut settings_picker::Tracking, text: &str, w: &Window) {
        self.take_keyboard(w.mouse_position());
        let labels: Vec<_> = self.rows.iter()
            .map(|row| if row.enabled { row.title.as_str() } else { "" })
            .collect();
        if let Some(i) = search.select_prefix(text, self.selected, &labels, Instant::now()) {
            self.selected = Some(i);
            self.reveal(w);
        }
    }

    fn take_keyboard(&mut self, position: Point<Pixels>) {
        self.press = MenuPress::Idle;
        self.last_pointer = position;
    }

    fn reveal(&self, window: &Window) {
        if let Some(i) = self.selected {
            let sections = self.rows[..=i].iter().filter(|r| r.section).count();
            let top = 5. + i as f32 * 25. + sections as f32 * 9.;
            tab_menu::reveal_row(&self.scroll, top, window.viewport_size().height);
        }
    }

    fn step(&mut self, back: bool) {
        let n = self.rows.len();
        let start = self.selected.unwrap_or(if back { 0 } else { n - 1 });
        self.selected = (1..=n)
            .map(|i| {
                if back {
                    (start + n - i) % n
                } else {
                    (start + i) % n
                }
            })
            .find(|&i| self.rows[i].enabled);
    }
}
impl FugueWorkspace {
    pub(super) fn dismiss_stale_pane_menu(&mut self) {
        if matches!(&self.overlay, ActiveOverlay::PaneMenu(m) if !m.current(self)) {
            self.dismiss_app_menu(true);
        }
    }

    pub(super) fn pane_context_down(
        &mut self,
        pane: Uuid,
        event: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let position = event.position;
        if !self.accepts_pane_header() {
            return;
        }
        let Some(source) = pane_header::Target::capture(self, pane) else { return };
        let Some(tab) = self.active_session().and_then(|s| s.active_tab()) else { return };
        let zoomed = tab.zoomed_pane == Some(pane);
        let floating = tab.layer_index(pane).is_some();
        let can_float = floating || tab.layout.pane_ids().len() > 1;
        let can_zoom = zoomed || tab.pane_ids().len() > 1;
        let can_close = tab.pane_ids().len() > 1;
        use AppCommand::*;
        let cmd = |title, icon, section, enabled, action| Row {
            title: self.tr(title).to_string(),
            icon,
            section,
            enabled,
            item: Item::Command(action),
        };
        let mut rows = vec![
            cmd("Rename Pane…", "edit", false, true, RenamePane),
            cmd("Relay to Agent…", "branch", false, true, AgentRelay),
        ];
        if let Some(p) = self.relay_partner(pane) {
            for (title, icon, item) in [
                ("Return Findings to %@", "return-findings", Item::Return(p.id)),
                ("Focus Relay Partner (%@)", "scope", Item::Focus(p.id)),
            ] {
                rows.push(Row {
                    title: self.tr(title).replace("%@", &p.display_title()),
                    icon,
                    section: false,
                    enabled: true,
                    item,
                });
            }
        }
        rows.extend([
            cmd("Reset Terminal", "reset-terminal", false, true, ResetTerminal),
            cmd("Split Right", "◫", true, self.header_action_allowed(pane, SplitColumns, window), SplitColumns),
            cmd("Split Down", "⬓", false, self.header_action_allowed(pane, SplitRows, window), SplitRows),
            cmd(
                if floating { "Dock Pane" } else { "Float Pane" },
                "float",
                true,
                can_float,
                ToggleFloating,
            ),
            cmd(
                if zoomed { "Restore Pane" } else { "Zoom Pane" },
                if zoomed { "restore-pane" } else { "zoom" },
                false,
                can_zoom,
                ZoomPane,
            ),
            cmd("Close Pane", "×", true, can_close, ClosePane),
        ]);
        self.filter_focused = false;
        self.focus_handle.focus(window);
        self.remember_menu_find();
        let opened = Instant::now();
        self.overlay = ActiveOverlay::PaneMenu(Menu {
            opened,
            press: MenuPress::workspace_context(event.button, window, cx),
            terminal: None,
            scroll: Default::default(),
            source,
            position,
            last_pointer: position,
            rows,
            selected: None,
        });
        cx.notify();
        self.load_topic_actions(pane, opened, cx);
    }

    fn topic_target(&self, pane: Uuid) -> Option<(Arc<FugueClient>, String)> {
        let session = self.active_session()?;
        Some((session.client.clone()?, session.panes.get(&pane)?.block_id.clone()?))
    }

    fn load_topic_actions(&self, pane: Uuid, opened: Instant, cx: &mut Context<Self>) {
        let Some((client, block)) = self.topic_target(pane) else { return };
        cx.spawn(async move |view, cx| {
            let actions = cx.background_executor().spawn(async move {
                let supported = crate::remote::runtime().block_on(client.settings_features()).ok()?;
                if !supported.iter().any(|f| f == "feishu_pane.v1") {
                    return None;
                }
                let state = client.call_rpc("feishu.pane.info", serde_json::json!({"block_id":block})).ok()?;
                Some(TopicAction::offered(&state))
            }).await;
            let Some(actions) = actions.filter(|a| !a.is_empty()) else { return };
            let _ = view.update(cx, |v, cx| {
                // Don't move a command under a pointer or an active keyboard selection.
                let ActiveOverlay::PaneMenu(menu) = &v.overlay else { return };
                if menu.opened != opened || menu.terminal.is_some() || !menu.current(v)
                    || menu.selected.is_some() || menu.position != menu.last_pointer
                    || menu.press == MenuPress::Primary {
                    return;
                }
                let ActiveOverlay::PaneMenu(menu) = &mut v.overlay else { return };
                let Some(index) = menu.rows.iter().position(|r| r.item == Item::Command(AppCommand::ResetTerminal))
                    else { return };
                menu.rows.splice(index..index, actions.into_iter().map(|action| {
                    let (title, icon, _) = action.info();
                    Row {
                        title: v.prefs.language.text(title).to_owned(),
                        icon, section: false, enabled: true, item: Item::Topic(action),
                    }
                }));
                cx.notify();
            });
        }).detach();
    }

    fn run_topic_action(&self, pane: Uuid, action: TopicAction, cx: &mut Context<Self>) {
        let Some((client, block)) = self.topic_target(pane) else { return };
        let (_, _, method) = action.info();
        cx.spawn(async move |view, cx| {
            let result = cx.background_executor().spawn(async move {
                client.call_rpc(method, serde_json::json!({"block_id":block}))
            }).await;
            let _ = view.update(cx, |v, cx| {
                let message = match result {
                    Ok(_) if action == TopicAction::Unbind => return,
                    Ok(_) => v.tr("Synced active pane to Feishu streaming card.").to_owned(),
                    Err(error) => error.to_string(),
                };
                v.status_toast = Some((message, Instant::now()));
                cx.notify();
            });
        }).detach();
    }

    fn menu_address(&self, pane: &TerminalPane, position: Point<Pixels>) -> Option<String> {
        let cell = self
            .pane_metrics
            .get(&pane.id)?
            .lock()
            .ok()?
            .hit(position.x.into(), position.y.into())?;
        link_ui::menu_address(pane, cell)
    }
    pub(super) fn open_terminal_menu(
        &mut self,
        pane: &Arc<TerminalPane>,
        position: Point<Pixels>,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        use AppCommand::*;
        let Some(source) = pane_header::Target::capture(self, pane.id) else { return };
        let Some(tab) = self
            .active_session()
            .and_then(|s| s.active_tab())
            .filter(|t| t.focused_pane == pane.id)
        else {
            return;
        };
        let address = self.menu_address(pane, position);
        let actions = self.pane_actions(window);
        let row = |title, item, section, enabled| Row {
            title: self.tr(title).to_string(),
            icon: "",
            item,
            section,
            enabled,
        };
        let command =
            |title, cmd, section| row(title, Item::Command(cmd), section, actions.allowed(cmd));
        let mut rows = vec![row(
            "Copy",
            Item::Command(CopySelection),
            false,
            pane.selected_text().is_some(),
        )];
        if address.is_some() {
            rows.push(row("Copy Link", Item::CopyLink, false, true));
        }
        rows.push(row(
            "Paste",
            Item::Command(PasteClipboard),
            false,
            pane.accepts_input() && self.clipboard_text(cx).is_some(),
        ));
        if address
            .as_deref()
            .and_then(link_ui::local_link_path)
            .is_some()
        {
            rows.push(row(
                "Show in File Explorer",
                Item::RevealLink,
                false,
                pane.block_id.is_none() && self.ime_preedit.is_none(),
            ));
        }
        rows.extend([
            command("Split Right", SplitColumns, true),
            command("Split Left", SplitLeft, false),
            command("Split Down", SplitRows, false),
            command("Split Up", SplitUp, false),
            command(
                if tab.layer_index(pane.id).is_some() {
                    "Dock Pane"
                } else {
                    "Float Pane"
                },
                ToggleFloating,
                false,
            ),
            command(
                if tab.zoomed_pane == Some(pane.id) {
                    "Restore Pane"
                } else {
                    "Zoom Pane"
                },
                ZoomPane,
                false,
            ),
            // The terminal body can close its final pane, just like Ctrl+W.
            // The separate header control must keep the last pane alive.
            row("Close Pane", Item::Command(ClosePane), true, true),
            command("Reset Terminal", ResetTerminal, false),
        ]);
        self.remember_menu_find();
        self.overlay = ActiveOverlay::PaneMenu(Menu {
            opened: Instant::now(),
            press: MenuPress::workspace_context(MouseButton::Right, window, cx),
            terminal: Some(TerminalTarget { address }),
            scroll: Default::default(),
            source,
            position,
            last_pointer: position,
            rows,
            selected: None,
        });
    }
    pub(super) fn pane_menu_key(
        &mut self,
        key: &gpui::Keystroke,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::PaneMenu(menu) = &mut self.overlay else {
            return;
        };
        menu.take_keyboard(window.mouse_position());
        match key.key.as_str() {
            "up" | "down" | "home" | "end" => {
                if matches!(key.key.as_str(), "home" | "end") {
                    menu.selected = None;
                }
                menu.step(matches!(key.key.as_str(), "up" | "end"));
                menu.reveal(window);
            }
            "enter" | "space" => {
                if let Some(index) = menu.selected {
                    self.apply_menu_item(index, window, cx);
                }
            }
            "escape" => self.dismiss_app_menu(true),
            _ => {}
        }
        cx.notify();
    }
    fn release_pane_menu_item(
        &mut self,
        index: usize,
        e: &MouseUpEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::PaneMenu(menu) = &mut self.overlay else { return };
        if menu.press.release(e.button, e.position, menu.position) {
            // The final move can be coalesced. Use the hit row from up,
            // then revalidate its enabled state, pane and link target.
            self.apply_menu_item(index, w, cx);
            cx.stop_propagation();
        }
    }

    fn apply_menu_item(&mut self, index: usize, window: &mut Window, cx: &mut Context<Self>) {
        let ActiveOverlay::PaneMenu(menu) = &self.overlay else {
            return;
        };
        let Some(row) = menu.rows.get(index).filter(|r| r.enabled) else {
            return;
        };
        let valid = menu.current(self);
        let source = menu.source.clone();
        let pane = source.pane;
        let item = row.item;
        let header = menu.terminal.is_none();
        let pos = menu.position;
        let address = menu.terminal.as_ref().and_then(|t| t.address.clone());
        self.dismiss_app_menu(true);
        cx.notify();
        if !valid || !self.accepts_pane_header() { return; }
        if let Item::Topic(action) = item {
            self.run_topic_action(pane, action, cx);
            return;
        }
        if matches!(item, Item::CopyLink | Item::RevealLink) {
            let Some(current) = self.focused_pane() else { return };
            let Some(raw) = address.filter(|a| self.menu_address(&current, pos).as_ref() == Some(a))
            else { return };
            if item == Item::CopyLink {
                self.copy_text(raw, cx);
            } else if self.ime_preedit.is_none() && current.block_id.is_none() {
                if let Some(path) = link_ui::local_link_path(&raw) {
                    cx.reveal_path(&path);
                }
            }
            return;
        }
        if header {
            match item {
                Item::Command(AppCommand::ClosePane) => {
                    self.request_header_close(source, window, cx);
                    return;
                }
                Item::Command(AppCommand::ResetTerminal) => {
                    self.reset_terminal_pane(pane);
                    return;
                }
                Item::Command(cmd) if !self.header_action_allowed(pane, cmd, window) => return,
                Item::Return(id) => {
                    self.return_findings(pane, id, window, cx);
                    return;
                }
                Item::Focus(id) if !self.relay_partner(pane).is_some_and(|p| p.id == id) => return,
                _ => {}
            }
            // Switching to an editor or another pane saves the old Find
            // selection and undo stack. Dismissal and close leave it in place.
            self.blur_find();
        }
        if let Item::Focus(id) = item {
            let previous = self.focused_pane().map(|p| p.id);
            if let Some(session) = self.active_session_mut() {
                if let Some(tab) = session.tabs.iter().find(|t| t.pane_ids().contains(&id)) {
                    session.focus_in_tab(tab.id, id);
                }
            }
            self.follow_pane_change(previous);
            self.focus_navigation_target(window);
            return;
        }
        if header {
            let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) else {
                return;
            };
            tab.focus(pane);
        }
        match item {
            Item::Command(cmd) => self.execute_command(cmd, window, cx),
            Item::Return(_) | Item::Focus(_) | Item::Topic(_) | Item::CopyLink | Item::RevealLink => unreachable!(),
        }
    }
    pub(super) fn render_pane_menu(
        &self,
        menu: &Menu,
        frame: menu_motion::Frame,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.theme();
        let live = frame.live;
        let terminal = menu.terminal.is_some();
        let width = if terminal {
            228.
        } else if menu.rows.len() > 8 {
            285.
        } else {
            208.
        };
        let height = menu.rows.len() as f32 * 25.
            + 10.
            + 9. * menu.rows.iter().filter(|r| r.section).count() as f32;
        let viewport = window.viewport_size();
        let left = f32::from(menu.position.x)
            .min(f32::from(viewport.width) - width - 6.)
            .max(6.);
        let top = f32::from(menu.position.y)
            .min(f32::from(viewport.height) - height - 6.)
            .max(6.);
        div()
            .id("pane-menu-layer")
            .absolute()
            .inset_0()
            .when(live, |d| {
                d.occlude()
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if let ActiveOverlay::PaneMenu(menu) = &mut v.overlay {
                        if menu.last_pointer != e.position {
                            menu.last_pointer = e.position;
                            v.menu_keys = Default::default();
                            if menu.selected.take().is_some() {
                                cx.notify();
                            }
                        }
                    }
                }))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, _, _, cx| {
                        this.dismiss_app_menu(true);
                        cx.notify();
                        cx.stop_propagation();
                    }),
                )
                .on_mouse_down(
                    MouseButton::Right,
                    cx.listener(|this, _, _, cx| {
                        this.dismiss_app_menu(true);
                        cx.notify();
                        cx.stop_propagation();
                    }),
                )
            })
            .child(
                div()
                    .absolute()
                    .id("pane-context-items")
                    .opacity(frame.alpha[0])
                    .max_h((viewport.height - px(12.)).max(px(25.)))
                    .map(|d| frame.panel(d, &menu.scroll))
                    .left(px(left))
                    .top(px(top))
                    .w(px(width))
                    .rounded(px(11.))
                    .bg(t.palette_surface())
                    .shadow(t.palette_shadow())
                    .border_1()
                    .border_color(t.border_alpha(0.55))
                    .p(px(4.))
                    .text_size(px(13.))
                    .when(live, |d| d.on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation()))
                    .children(menu.rows.iter().enumerate().map(|(i, row)| {
                        let active = menu.selected == Some(i);
                        let ink = if active {
                            t.accent_on_solid
                        } else {
                            t.accent_solid
                        };
                        div()
                            .when(row.section, |d| {
                                d.child(div().h(px(1.)).mx(px(7.)).my(px(4.)).bg(t.fg_alpha(0.11)))
                            })
                            .child(
                                div()
                                    .id(("header-command", i))
                                    .h(px(25.))
                                    .flex_shrink_0()
                                    .flex()
                                    .items_center()
                                    .gap(px(6.))
                                    .px(px(7.))
                                    .rounded(px(6.))
                                    .when(!row.enabled, |d| d.opacity(0.38))
                                    .when(active, |d| {
                                        d.bg(t.accent_solid).text_color(t.accent_on_solid)
                                    })
                                    .when(!terminal, |d| {
                                        d.child(
                                            div().w(px(18.)).flex().justify_center()
                                                .children(tab_menu::icon(row.icon, ink)),
                                        )
                                    })
                                    .child(
                                        div()
                                            .flex_1()
                                            .min_w_0()
                                            .line_clamp(1)
                                            .text_ellipsis()
                                            .child(row.title.clone()),
                                    )
                                    .when(terminal, |d| match row.item {
                                        Item::Command(
                                            cmd @ (AppCommand::CopySelection
                                            | AppCommand::PasteClipboard),
                                        ) => {
                                            let key = self.prefs.shortcuts.display(cmd, "");
                                            d.child(
                                                div()
                                                    .text_size(px(12.))
                                                    .when(!active, |s| s.text_color(t.secondary))
                                                    .child(key),
                                            )
                                        }
                                        _ => d,
                                    })
                                    .when(live, |d| {
                                        d.on_mouse_move(cx.listener(
                                            move |this, e: &MouseMoveEvent, _, cx| {
                                                if let ActiveOverlay::PaneMenu(m) = &mut this.overlay {
                                                    if e.position == m.last_pointer {
                                                        return;
                                                    }
                                                    m.last_pointer = e.position;
                                                    this.menu_keys = Default::default();
                                                    let selected = m
                                                        .rows
                                                        .get(i)
                                                        .is_some_and(|r| r.enabled)
                                                        .then_some(i);
                                                    if m.selected != selected {
                                                        m.selected = selected;
                                                        cx.notify();
                                                    }
                                                }
                                            },
                                        ))
                                        .on_mouse_down(MouseButton::Left, cx.listener(|v, _, _w, cx| {
                                            if let ActiveOverlay::PaneMenu(m) = &mut v.overlay {
                                                m.press = MenuPress::Primary;
                                                #[cfg(windows)]
                                                v.watch_control_press(_w, cx);
                                            }
                                            cx.stop_propagation();
                                        }))
                                        .on_mouse_up(MouseButton::Left, cx.listener(move |v, e, w, cx| {
                                            v.release_pane_menu_item(i, e, w, cx);
                                        }))
                                        .on_mouse_up(MouseButton::Right, cx.listener(move |v, e, w, cx| {
                                            v.release_pane_menu_item(i, e, w, cx);
                                        }))
                                    }),
                            )
                    })),
            )
            .into_any_element()
    }
}

#[test]
fn topic_actions_follow_agent_and_binding_independently() {
    use serde_json::json;
    use TopicAction::*;
    for (enabled, agent, bound, expected) in [
        (false, true, true, vec![]), (true, false, false, vec![]),
        (true, true, false, vec![Bind]), (true, true, true, vec![Sync, Unbind]),
        (true, false, true, vec![Unbind]),
    ] {
        assert_eq!(TopicAction::offered(&json!({"enabled":enabled,"agent":agent,"bound":bound})), expected);
    }
}

#[cfg(test)]
fn sample_menu() -> Menu {
    Menu {
        press: MenuPress::Idle,
        terminal: None,
        opened: Instant::now(),
        source: Default::default(),
        scroll: Default::default(),
        position: Point::default(),
        last_pointer: Point::default(),
        selected: None,
        rows: [true, false, true, false]
            .into_iter()
            .map(|enabled| Row {
                enabled,
                title: String::new(),
                section: false,
                icon: "",
                item: Item::Command(AppCommand::RenamePane),
            })
            .collect(),
    }
}

#[test]
fn pane_menu_keyboard_cancels_both_context_buttons_and_row_presses() {
    let mut menu = sample_menu();
    let end = gpui::point(px(42.), px(60.));
    for (press, button) in [
        (MenuPress::Context(MouseButton::Left, None), MouseButton::Left),
        (MenuPress::Context(MouseButton::Right, None), MouseButton::Right),
        (MenuPress::Primary, MouseButton::Left),
    ] {
        menu.press = press;
        menu.take_keyboard(end);
        assert_eq!(menu.last_pointer, end);
        assert!(!menu.press.release(button, end, menu.position));
    }
}

#[test]
fn pane_menu_unclaimed_release_cannot_activate_a_later_command() {
    let mut menu = sample_menu();
    let end = gpui::point(px(42.), px(60.));
    for button in [MouseButton::Left, MouseButton::Right] {
        menu.press = MenuPress::Context(button, None);
        menu.press.finish(button);
        assert!(!menu.press.release(button, end, menu.position));
        menu.press = MenuPress::Context(button, None);
        assert!(!menu.press.release(button, menu.position, menu.position));
        assert!(!menu.press.release(button, end, menu.position));
    }
}

#[test]
fn menu_keyboard_wraps_only_enabled_rows() {
    let mut menu = sample_menu();
    for (back, index) in [(true, 2), (true, 0), (false, 2), (false, 0)] {
        menu.step(back);
        assert_eq!(menu.selected, Some(index));
    }
}
