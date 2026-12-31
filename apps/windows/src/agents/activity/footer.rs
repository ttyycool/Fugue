//! Agents' bottom bar. The query belongs to the sidebar, independently of the
//! global command palette and the composer draft of the selected conversation.
use super::*;
use crate::chrome::toolbar::plain_button;

#[derive(Clone, PartialEq, Eq)]
pub(super) struct Host {
    pub(super) id: Option<Uuid>,
    pub(super) name: String,
    pub(super) connected: bool,
    pub(super) connecting: bool,
    pub(super) status: String,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Choice {
    Host(Option<Uuid>),
    Connect,
}

const PANEL: f32 = 220.;

fn placement(sidebar: f32, filtering: bool, window: f32) -> (f32, f32) {
    // The remote button goes away while the session list is filtered.
    let anchor = sidebar - if filtering { 24. } else { 60. };
    let left = (anchor - PANEL / 2.).clamp(8., (window - PANEL - 8.).max(8.));
    (left, (anchor - left).clamp(26., PANEL - 26.))
}

struct Chooser {
    hosts: Vec<Host>,
    scroll: ScrollHandle,
    selected: Option<Choice>,
    pressed: Option<Choice>,
    keyboard: bool,
    last: Point<Pixels>,
    open: bool,
    filtering: bool,
    opacity: f32,
    transition: transition::Expansion,
}
impl Chooser {
    fn new(hosts: Vec<Host>, filtering: bool, last: Point<Pixels>, from: f32) -> Self {
        Self {
            hosts,
            scroll: ScrollHandle::new(),
            selected: None,
            pressed: None,
            keyboard: false,
            last,
            open: true,
            filtering,
            opacity: from,
            transition: transition::Expansion::start(from, 0.15),
        }
    }

    fn close(&mut self) {
        if self.open {
            self.open = false;
            self.transition = transition::Expansion::start(self.opacity, 0.12);
        }
    }

    fn choice(&self, i: usize) -> Choice {
        self.hosts
            .get(i)
            .map_or(Choice::Connect, |h| Choice::Host(h.id))
    }

    fn index(&self) -> Option<usize> {
        match self.selected? {
            Choice::Connect => Some(self.hosts.len()),
            Choice::Host(id) => self.hosts.iter().position(|h| h.id == id),
        }
    }

    fn refresh(&mut self, hosts: &[Host]) {
        if !self.open || self.hosts == hosts {
            return;
        }
        let previous = self.index();
        self.hosts = hosts.to_vec();
        if self.index() != previous {
            // A reordered or removed row must not redirect a held click.
            self.pressed = None;
            if let Some(i) = self.index().filter(|_| self.keyboard) {
                self.scroll.scroll_to_item(i);
            } else {
                self.selected = None;
            }
        }
    }

    fn step(&mut self, key: &str) {
        let count = self.hosts.len() + 1;
        let i = match key {
            "home" => 0,
            "end" => count - 1,
            "up" => (self.index().unwrap_or(0) + count - 1) % count,
            _ => (self.index().unwrap_or(count - 1) + 1) % count,
        };
        self.keyboard = true;
        self.selected = Some(self.choice(i));
        self.scroll.scroll_to_item(i);
    }
}
#[derive(Default)]
struct Expansion {
    expanded: bool,
    from: f32,
    value: f32,
    since: Option<Instant>,
}
impl Expansion {
    fn update(&mut self, target: bool, animate: bool, now: Instant) -> bool {
        if target != self.expanded {
            self.from = self.value;
            self.expanded = target;
            self.since = Some(now);
        }
        let end = if target { 1. } else { 0. };
        if let Some(elapsed) = self
            .since
            .map(|start| now.saturating_duration_since(start).as_secs_f32())
            .filter(|&t| animate && t < 0.38)
        {
            let p = Motion::Snappy.progress(elapsed, false).clamp(0., 1.);
            self.value = self.from + (end - self.from) * p;
            true
        } else {
            self.value = end;
            self.since = None;
            false
        }
    }
}
pub(super) struct State {
    field: composer::Draft,
    focused: bool,
    hover: bool,
    blink: settings_line::CaretTimer,
    expansion: Expansion,
    last_query: String,
    chooser: Option<Chooser>,
}
impl Default for State {
    fn default() -> Self {
        Self {
            field: composer::Draft::filter(),
            focused: false,
            hover: false,
            blink: Default::default(),
            expansion: Default::default(),
            last_query: String::new(),
            chooser: None,
        }
    }
}
pub(super) fn matches(query: &str, group: &str, title: &str, directory: &str) -> bool {
    query.is_empty()
        || [group, title, directory]
            .iter()
            .any(|s| s.to_lowercase().contains(query))
}
impl State {
    pub(super) fn sync_choices(&mut self, hosts: &[Host]) {
        if let Some(picker) = &mut self.chooser {
            picker.refresh(hosts);
        }
    }
    fn close_chooser(&mut self) {
        if let Some(picker) = &mut self.chooser {
            picker.close();
        }
    }
    pub(super) fn query(&self) -> String {
        self.field.text.trim().to_lowercase()
    }
    fn active(&self) -> bool {
        !self.field.text.trim().is_empty()
    }
    fn blur(&mut self) {
        self.field.line.blur();
        self.focused = false;
        self.blink.stop();
    }
    fn clear(&mut self) {
        self.field.text.clear();
        self.field.line.start_edit("");
    }
    pub(super) fn tick(
        &mut self,
        motion: Motion,
        w: &mut Window,
        normal: &ScrollHandle,
        activity: &ScrollHandle,
    ) {
        let q = self.query();
        if q != self.last_query {
            self.last_query = q;
            for scroll in [normal, activity] {
                scroll.set_offset(gpui::point(px(0.), px(0.)));
            }
        }
        let animate = motion != Motion::Off && !crate::config::reduce_motion();
        if let Some(picker) = &mut self.chooser {
            let (opacity, running) =
                transition::Expansion::frame(Some(picker.transition), picker.open, animate);
            picker.opacity = opacity;
            if running {
                w.request_animation_frame();
            } else if !picker.open && opacity == 0. {
                self.chooser = None;
            }
        }
        if self.expansion.update(
            self.focused || self.hover || self.active(),
            animate,
            Instant::now(),
        ) {
            w.request_animation_frame();
        }
    }
}
impl Sidebar {
    pub(in crate::workspace_view::deck) fn filtering(&self) -> bool {
        self.footer.active()
    }
    pub(in crate::workspace_view::deck) fn filter_editor(&self) -> Option<&composer::Draft> {
        self.footer.focused.then_some(&self.footer.field)
    }
    pub(in crate::workspace_view::deck) fn filter_editor_mut(
        &mut self,
    ) -> Option<&mut composer::Draft> {
        self.footer.focused.then_some(&mut self.footer.field)
    }
}
fn filter_width(sidebar: f32, active: bool, progress: f32) -> f32 {
    // 10 pt leading, 9 trailing, 30 pt buttons separated by 6. The expanded
    // capsule extends 4 pt into the gap without shifting the filter glyph.
    let max = sidebar - 10. - 9. - if active { 32. } else { 68. };
    30. + (max - 30.).max(0.) * progress
}
impl Agents {
    pub(in crate::workspace_view::deck) fn activate_footer(&mut self, active: bool) {
        if !active {
            self.side.footer.close_chooser();
        }
        if !self.side.footer.focused {
            return;
        }
        if active {
            self.side.footer.field.line.restart_blink();
        } else {
            self.side.footer.blink.stop();
            self.cover_editor();
        }
    }

    fn blur_filter(&mut self) {
        if self.side.footer.focused {
            self.cover_editor();
            self.side.footer.blur();
        }
    }

    pub(in crate::workspace_view::deck) fn dismiss_footer(&mut self) {
        self.blur_filter();
        self.side.footer.hover = false;
        self.side.footer.close_chooser();
    }
    fn focus_filter(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        self.pending.end_edit();
        self.clear_rename();
        self.composer.blur();
        self.drawer.blur();
        self.inspector.blur();
        self.focus.focus(w);
        let f = &mut self.side.footer;
        if !f.focused {
            f.field.line.focus(&f.field.text, false);
        }
        f.focused = true;
        cx.notify();
    }
    pub(super) fn host_choices(&self, cx: &App) -> Vec<Host> {
        let zh = self.language.is_chinese();
        let mut hosts = vec![Host {
            id: None,
            name: if zh {
                "本机 Windows"
            } else {
                "Local Windows"
            }
            .into(),
            connected: false,
            connecting: false,
            status: String::new(),
        }];
        let Some(view) = self
            .workspace_window(cx)
            .and_then(|window| window.read(cx).ok())
        else {
            return hosts;
        };
        hosts[0].connected = view.local_server.as_ref().is_some_and(|c| c.is_connected());
        for remote in &view.remote_hosts {
            let id = Some(remote.record.id);
            if hosts.iter().any(|h| h.id == id) {
                continue;
            }
            hosts.push(Host {
                id,
                name: remote.record.display_name(),
                connecting: matches!(
                    remote.status,
                    RemoteHostStatus::Connecting | RemoteHostStatus::Reconnecting(_)
                ),
                status: if remote.status.is_connected() {
                    String::new()
                } else {
                    view.host_status_text(&remote.status)
                },
                connected: remote
                    .client
                    .as_ref()
                    .is_some_and(|c| c.host_id == id && c.is_connected()),
            });
        }
        for session in &view.sessions {
            let id = session.remote_host_id;
            let connected =
                (id.is_none() && session.client.is_none() && session.server_session_id.is_none())
                    || session
                        .client
                        .as_ref()
                        .is_some_and(|c| c.host_id == id && c.is_connected());
            if let Some(host) = hosts.iter_mut().find(|h| h.id == id) {
                host.connected |= connected;
            } else if let Some(remote) = id {
                hosts.push(Host {
                    id,
                    name: session
                        .remote_host_name
                        .clone()
                        .unwrap_or_else(|| remote.to_string()),
                    connected,
                    connecting: false,
                    status: String::new(),
                });
            }
        }
        hosts
    }
    pub(super) fn reset_host_filter(&mut self) {
        self.dismiss_footer();
        self.side.footer.clear();
    }
    pub(super) fn create_on(&mut self, host: Host, cx: &mut Context<Self>) {
        self.dismiss_footer();
        self.side.footer.clear();
        self.create_pending_for(true, None, Some((host.id, host.name)), cx);
    }
    fn new_session_button(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        let mut hosts = self.host_choices(cx);
        self.dismiss_footer();
        self.focus.focus(w);
        if hosts.len() == 1 {
            self.create_on(hosts.remove(0), cx);
        } else {
            let f = &mut self.side.footer;
            let from = f.chooser.as_ref().map_or(0., |picker| picker.opacity);
            f.chooser = Some(Chooser::new(hosts, f.active(), w.mouse_position(), from));
        }
        cx.notify();
    }
    fn choose_host(&mut self, choice: Choice, cx: &mut Context<Self>) {
        let Some(picker) = self.side.footer.chooser.as_mut().filter(|m| m.open) else {
            return;
        };
        picker.close();
        match choice {
            Choice::Host(id) => {
                if let Some(host) = self.host_choices(cx).into_iter().find(|h| h.id == id) {
                    self.create_on(host, cx);
                }
            }
            Choice::Connect => self.add_remote_host(cx),
        }
        cx.notify();
    }
    pub(in crate::workspace_view::deck) fn footer_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let k = &e.keystroke;
        let key = k.key.as_str();
        if let Some(picker) = self.side.footer.chooser.as_mut().filter(|m| m.open) {
            match key {
                "escape" => self.dismiss_footer(),
                "up" | "down" | "home" | "end" => picker.step(key),
                "enter" | "space" if !e.is_held => {
                    if let Some(choice) = picker.selected {
                        self.choose_host(choice, cx)
                    }
                }
                _ => {}
            }
        } else if self.side.footer.focused {
            #[cfg(windows)]
            crate::terminal::ime::finish_if_ended(self, w, cx);
            let f = &mut self.side.footer;
            if f.field.line.composition_id().is_some() {
                return true;
            }
            match key {
                "escape" => {
                    f.clear();
                    f.blur();
                }
                "enter" | "tab" => f.blur(),
                "up" | "down" => self.navigate(key == "up", cx),
                _ if k.modifiers.control
                    && (matches!(key, "k" | "t" | "n" | "b" | "." | "period" | "," | "comma")
                        || (!k.modifiers.alt
                            && !k.modifiers.platform
                            && commands::ThreadJump::parse(key, k.modifiers.shift).is_some())) =>
                {
                    self.dismiss_footer();
                    return false;
                }
                _ => {
                    let d = &mut f.field;
                    if d.line.key(&mut d.text, k, false, cx).is_none() {
                        return true;
                    }
                }
            }
        } else {
            return false;
        }
        cx.stop_propagation();
        cx.notify();
        true
    }

    pub(in crate::workspace_view::deck) fn sidebar_footer(
        &mut self,
        p: Palette,
        width: f32,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        // The local host is always available. Avoid building the full host
        // menu (including connection status) just to label this button.
        let choose_host = self
            .workspace_window(cx)
            .and_then(|window| window.read(cx).ok())
            .is_some_and(|view| {
                !view.remote_hosts.is_empty()
                    || view
                        .sessions
                        .iter()
                        .any(|session| session.remote_host_id.is_some())
            });
        let f = &mut self.side.footer;
        let active = f.active();
        let progress = f.expansion.value;
        let editing = f.focused && w.is_window_active();
        let next = if editing {
            f.field.line.caret_phase().1
        } else {
            None
        };
        f.blink.schedule(next, cx);
        let d = &f.field;
        let ink = if active { p.accent() } else { p.muted };
        let filter = div()
            .id("agents-filter")
            .relative()
            .overflow_hidden()
            .flex()
            .items_center()
            .w(px(filter_width(width, active, progress)))
            .h(px(30.))
            .rounded_full()
            .bg(p.ink.opacity(0.05 * progress))
            .when(active, |s| {
                // The stroke overlays the capsule. Its appearance must
                // not move the glyph, text, caret or IME candidate anchor.
                s.child(
                    div()
                        .absolute()
                        .inset_0()
                        .rounded_full()
                        .border_1()
                        .border_color(p.accent().opacity(0.45)),
                )
            })
            .on_hover(cx.listener(|v, over: &bool, _, cx| {
                v.side.footer.hover = *over && v.sidebar;
                cx.notify();
            }))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, _, w, cx| {
                    v.focus_filter(w, cx);
                    cx.stop_propagation();
                }),
            )
            .on_mouse_down_out(cx.listener(|v, _, _, cx| {
                if v.side.footer.focused {
                    v.blur_filter();
                    cx.notify();
                }
            }))
            .child(
                div()
                    .id("agents-filter-glyph")
                    .deck_help(if zh { "筛选" } else { "Filter" })
                    .size(px(30.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(plain_button(
                        if active { "filter-filled" } else { "filter" },
                        30.,
                        ink,
                        if active { ink } else { p.ink },
                        false,
                    )),
            )
            .when(progress > 0.03, |s| {
                let focus = self.focus.clone();
                let target = cx.entity();
                s.child(
                    div()
                        .id("agents-filter-input")
                        .relative()
                        .flex_1()
                        .min_w_0()
                        .h(px(18.))
                        .opacity(progress)
                        .cursor_text()
                        .overflow_hidden()
                        .child(d.line.field(
                            &d.text,
                            if zh { "筛选" } else { "Filter" },
                            // The line paints an inactive selection and
                            // keeps the same horizontal viewport on blur.
                            f.focused,
                            false,
                            false,
                            12.,
                            p.editor_theme(self.theme),
                        ))
                        .when(f.focused, |s| {
                            s.child(
                                gpui::canvas(
                                    |_, _, _| (),
                                    move |b, _, w, cx| {
                                        w.handle_input(
                                            &focus,
                                            ElementInputHandler::new(b, target),
                                            cx,
                                        )
                                    },
                                )
                                .absolute()
                                .inset_0(),
                            )
                        })
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|v, e: &MouseDownEvent, w, cx| {
                                v.focus_filter(w, cx);
                                let d = &mut v.side.footer.field;
                                d.line.down(&d.text, e);
                                cx.stop_propagation();
                            }),
                        ),
                )
                .when(active, |s| {
                    s.child(
                        div()
                            .id("agents-filter-clear")
                            .deck_help(if zh { "清除筛选" } else { "Clear filter" })
                            .size(px(20.))
                            .ml(px(4.))
                            .mr(px(3.))
                            .flex_shrink_0()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .hover(move |s| s.bg(p.hover))
                            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                            .child(plain_button(
                                "clear-filter",
                                20.,
                                p.tertiary(),
                                p.muted,
                                false,
                            ))
                            .on_click(cx.listener(|v, _, _, cx| {
                                if v.side.footer.focused {
                                    v.cover_editor();
                                }
                                v.side.footer.clear();
                                cx.notify();
                                cx.stop_propagation();
                            })),
                    )
                })
                .when(!active, |s| s.pr(px(9.)))
            });
        let button = |id: &'static str, icon| {
            div()
                .id(id)
                .size(px(30.))
                .flex()
                .items_center()
                .justify_center()
                .child(plain_button(icon, 30., p.muted, p.ink, false))
        };
        div()
            .absolute()
            .left(px(10.))
            .right(px(9.))
            .bottom(px(10.))
            .h(px(30.))
            .flex()
            .items_center()
            .child(filter)
            .child(div().flex_1())
            .child(
                button("agents-footer-session", "session-plus")
                    .deck_help(match (choose_host, zh) {
                        (true, true) => "新建 Session（选择主机） (Ctrl+Shift+N)",
                        (false, true) => "新建 Session (Ctrl+Shift+N)",
                        (true, false) => "New Session (Choose Host) (Ctrl+Shift+N)",
                        (false, false) => "New Session (Ctrl+Shift+N)",
                    })
                    .on_click(cx.listener(|v, _, w, cx| v.new_session_button(w, cx))),
            )
            .when(!active, |s| {
                s.child(
                    button("agents-footer-remote", "globe-plus")
                        .deck_help(if zh {
                            "连接远端 Fugue Server (Ctrl+Shift+K)"
                        } else {
                            "Connect to Fugue Server (Ctrl+Shift+K)"
                        })
                        .ml(px(6.))
                        .on_click(cx.listener(|v, _, _, cx| {
                            v.dismiss_footer();
                            v.add_remote_host(cx);
                        })),
                )
            })
            .into_any_element()
    }

    pub(in crate::workspace_view::deck) fn footer_popup(
        &self,
        p: Palette,
        width: f32,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let picker = self.side.footer.chooser.as_ref()?;
        let zh = self.language.is_chinese();
        let mut overlay = div()
            .id("agents-session-hosts-overlay")
            .absolute()
            .inset_0()
            .occlude();
        for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
            overlay = overlay.on_mouse_down(
                button,
                cx.listener(|v, _, _, cx| {
                    v.dismiss_footer();
                    cx.stop_propagation();
                    cx.notify();
                }),
            );
        }
        let mut rows = div()
            .id("agents-session-hosts-scroll")
            .max_h(w.viewport_size().height - px(110.))
            .overflow_y_scroll()
            .track_scroll(&picker.scroll);
        for i in 0..=picker.hosts.len() {
            let host = picker.hosts.get(i);
            let offline = host.is_some_and(|h| !h.connected);
            let ink = if offline { p.tertiary() } else { p.ink };
            let title = host.map(|h| h.name.clone()).unwrap_or_else(|| {
                if zh {
                    "连接远端主机…"
                } else {
                    "Connect to Remote Host…"
                }
                .into()
            });
            let choice = picker.choice(i);
            let tint = if offline { ink } else { p.muted };
            let icon = match choice {
                Choice::Host(id) => crate::chrome::pane_symbol(
                    if id.is_none() { "computer" } else { "globe" },
                    tint,
                )
                .into_any_element(),
                Choice::Connect => {
                    crate::chrome::toolbar::sized_glyph("deck-network", tint, false, 13.)
                        .into_any_element()
                }
            };
            let row = div()
                .id(("agents-session-host", i))
                .h(px(28.))
                .rounded(px(7.))
                .flex()
                .items_center()
                .gap(px(8.))
                .px(px(10.))
                .text_size(px(12.5))
                .font_weight(FontWeight::MEDIUM)
                .text_color(ink)
                .when(picker.selected == Some(choice), |s| s.bg(p.hover))
                .child(
                    div()
                        .w(px(15.))
                        .flex_shrink_0()
                        .flex()
                        .items_center()
                        .justify_center()
                        .child(icon),
                )
                .child(div().min_w_0().flex_1().truncate().child(title))
                .when(offline, |s| {
                    s.child(
                        div()
                            .text_size(px(10.))
                            .child(if zh { "离线" } else { "Offline" }),
                    )
                })
                .on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                    if let Some(m) = v.side.footer.chooser.as_mut().filter(|m| m.open) {
                        if m.last != e.position {
                            m.last = e.position;
                            m.keyboard = false;
                            if m.selected != Some(choice) {
                                m.selected = Some(choice);
                                cx.notify();
                            }
                        }
                    }
                }))
                .on_hover(cx.listener(move |v, over: &bool, _, cx| {
                    if let Some(m) = v.side.footer.chooser.as_mut().filter(|m| m.open) {
                        if !*over && !m.keyboard && m.selected == Some(choice) {
                            m.selected = None;
                            cx.notify();
                        }
                    }
                }))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |v, _, _, _| {
                        if let Some(m) = v.side.footer.chooser.as_mut().filter(|m| m.open) {
                            m.pressed = Some(choice);
                        }
                    }),
                )
                .on_click(cx.listener(move |v, _, _, cx| {
                    let pressed = v
                        .side
                        .footer
                        .chooser
                        .as_mut()
                        .and_then(|m| m.pressed.take());
                    if pressed == Some(choice) {
                        v.choose_host(choice, cx);
                    }
                    cx.stop_propagation();
                }));
            rows = rows.child(
                div()
                    .flex_shrink_0()
                    .pt(px(2.))
                    .when(host.is_none(), |s| {
                        s.child(
                            div()
                                .mx(px(6.))
                                .mt(px(4.))
                                .mb(px(6.))
                                .h(px(1.))
                                .bg(p.ink.opacity(0.13)),
                        )
                    })
                    .child(row),
            );
        }
        let (left, tip) = placement(width, picker.filtering, w.viewport_size().width.into());
        let panel = div()
            .id("agents-session-hosts")
            .absolute()
            .left(px(left))
            .bottom(px(50. - 4. * (1. - picker.opacity)))
            .w(px(PANEL))
            .rounded(px(12.))
            .p(px(5.))
            .border_1()
            .border_color(p.card_border())
            .bg(p.raised())
            .shadow_lg()
            .opacity(picker.opacity)
            .child(popover_tip(tip, true, p.raised(), p.card_border()))
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(
                div()
                    .px(px(10.))
                    .py(px(4.))
                    .text_size(px(11.))
                    .line_height(px(13.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(p.tertiary())
                    .child(if zh {
                        "选择主机新建 Session"
                    } else {
                        "New Session on Host"
                    }),
            )
            .child(rows);
        // The fading copy must release keyboard and pointer ownership as
        // soon as the user closes it, including during a quick reopen.
        Some(if picker.open {
            overlay.child(panel).into_any_element()
        } else {
            transition::layer(panel, false)
        })
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn chooser_sample(&self) -> (bool, Option<usize>, f32) {
        let m = self.side.footer.chooser.as_ref().expect("visible chooser");
        (m.open, m.index(), m.opacity)
    }

    pub(in crate::workspace_view) fn step_chooser(
        &mut self,
        phase: f32,
        close: bool,
        cx: &mut Context<Self>,
    ) {
        if close {
            self.dismiss_footer();
        }
        let m = self.side.footer.chooser.as_mut().expect("visible chooser");
        m.transition.pin(Some(phase));
        cx.notify();
    }

    pub(in crate::workspace_view) fn filter_sample(
        &self,
        w: &Window,
    ) -> (std::ops::Range<usize>, f32, f32, bool, bool) {
        let f = &self.side.footer;
        let d = &f.field;
        let rect = d.line.label_rect(1, false);
        assert!(f.focused);
        assert_eq!(
            f.blink.armed(),
            w.is_window_active() && d.line.caret_phase().1.is_some()
        );
        (
            d.line.platform_selection(&d.text).range,
            rect.left().into(),
            rect.right().into(),
            w.is_window_active(),
            d.line.composition_id().is_some(),
        )
    }

    pub(in crate::workspace_view) fn footer_probe(
        &self,
    ) -> (
        f32,
        bool,
        String,
        usize,
        Option<usize>,
        Option<Option<Uuid>>,
        String,
    ) {
        let f = &self.side.footer;
        (
            f.expansion.value,
            f.focused,
            f.field.text.clone(),
            self.side
                .groups(&self.rows)
                .iter()
                .map(|(_, rows)| rows.len())
                .sum(),
            f.chooser.as_ref().filter(|m| m.open).map(|m| m.hosts.len()),
            self.selection
                .filter(|k| self.pending.contains(*k))
                .map(|k| k.host),
            self.current()
                .map(|r| r.directory.clone())
                .unwrap_or_default(),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn chooser_arrow_follows_new_session_with_and_without_filter() {
        for (width, filtered, expected) in
            [(264., false, 204.), (264., true, 240.), (220., false, 160.)]
        {
            let (x, arrow) = placement(width, filtered, 1380.);
            assert_eq!(x + arrow, expected);
            assert_eq!(arrow, PANEL / 2.);
        }
        let (left, tip) = placement(320., true, 360.);
        assert_eq!(left + PANEL, 352.);
        assert_eq!(left + tip, 296.);
    }

    #[test]
    fn keyboard_tracks_identity_but_a_moved_pressed_target_cannot_be_chosen() {
        let host = |id| Host {
            id,
            name: String::new(),
            status: String::new(),
            connected: true,
            connecting: false,
        };
        let a = host(Some(Uuid::new_v4()));
        let b = host(Some(Uuid::new_v4()));
        let local = host(None);
        let mut m = Chooser::new(
            vec![local.clone(), a.clone(), b.clone()],
            false,
            Default::default(),
            0.,
        );
        m.step("up");
        assert_eq!(m.selected, Some(Choice::Connect));
        m.step("down");
        assert_eq!(m.selected, Some(Choice::Host(None)));
        m.step("down");
        m.pressed = m.selected;
        m.refresh(&[local.clone(), b.clone(), a.clone()]);
        assert_eq!(m.index(), Some(2));
        assert_eq!(m.selected, Some(Choice::Host(a.id)));
        assert!(m.pressed.is_none());
        m.refresh(&[local, b]);
        assert!(m.selected.is_none());
        m.step("end");
        m.refresh(&[a]);
        assert_eq!(m.index(), Some(1));
        assert_eq!(m.selected, Some(Choice::Connect));
    }

    #[test]
    fn dismissing_freezes_rows_and_releases_input_even_during_opening() {
        let mut m = Chooser::new(vec![], false, Default::default(), 0.45);
        m.close();
        assert!(!m.open);
        assert_eq!(
            transition::Expansion::frame(Some(m.transition), false, false),
            (0., false)
        );
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        {
            m.transition.pin(Some(0.));
            assert_eq!(
                transition::Expansion::frame(Some(m.transition), false, true).0,
                0.45
            );
            m.transition.pin(Some(1.));
            assert_eq!(
                transition::Expansion::frame(Some(m.transition), false, true).0,
                0.
            );
        }
    }

    #[test]
    fn filtering_matches_whole_sessions_and_individual_titles() {
        let mut state = State::default();
        state.field.text = "  MerIDian  ".into();
        let q = state.query();
        assert_eq!(q, "meridian");
        assert!(matches(&q, "Meridian · Studio", "Shell", r"D:\Dev"));
        assert!(matches(&q, "Daily · Meridian", "Shell", r"D:\Dev"));
        assert!(matches(&q, "Daily", "Shell", r"D:\Meridian\Repo"));
        assert!(matches(&q, "Daily", "Review Meridian", "/tmp"));
        assert!(!matches(&q, "Daily", "Review", "/tmp"));
        assert!(matches("报告", "Studio", "报告 2", "/tmp"));
        state.field.text = "  \t".into();
        assert!(!state.active());
        assert!(matches(&state.query(), "", "", ""));
    }
    #[test]
    fn fields_keep_agents_ink_and_selection_with_a_custom_terminal_theme() {
        for dark in [false, true] {
            let p = palette(dark);
            let mut theme = crate::theme::FugueTheme::resolve(dark, "", "").colors;
            theme.foreground = rgb(0x00ff00).into();
            theme.accent_solid = rgb(0xff0000).into();
            let field = p.editor_theme(theme);
            assert_eq!(field.foreground, p.ink);
            assert_eq!(field.accent_solid, p.accent());
            assert_eq!(field.dark, dark);
        }
    }

    #[test]
    fn clearing_resets_selection_without_blurring() {
        let mut state = State::default();
        state.focused = true;
        state.field.text = "Review".into();
        state.field.line.start_edit(&state.field.text);
        state.clear();
        assert!(state.focused && !state.active());
        assert_eq!(
            state.field.line.platform_selection(&state.field.text).range,
            0..0
        );
    }

    #[test]
    fn capsule_keeps_the_same_origin_and_claims_the_remote_button_only_when_filtering() {
        assert_eq!(filter_width(264., false, 0.), 30.);
        assert_eq!(filter_width(264., false, 1.), 177.);
        assert_eq!(filter_width(264., true, 1.), 213.);
        assert_eq!(filter_width(220., false, 1.), 133.);
    }
    #[test]
    fn reversing_the_spring_uses_the_displayed_width_and_reduced_motion_snaps() {
        let mut s = Expansion::default();
        let now = Instant::now();
        assert!(s.update(true, true, now));
        let halfway = now + Duration::from_millis(58);
        assert!(s.update(true, true, halfway));
        let v = s.value;
        assert!(v > 0. && v < 1.);
        assert!(s.update(false, true, halfway));
        assert_eq!(s.value, v);
        assert!(!s.update(false, false, halfway));
        assert_eq!(s.value, 0.);
        assert!(!s.update(true, false, halfway));
        assert_eq!(s.value, 1.);
    }
}
