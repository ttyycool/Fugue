//! Shared RemoteHostsPage rows. Only Terminal owns a connection to each host.
use super::*;
use HostAction::*;

// Remember the destination the user saw, without copying the host token.
#[derive(Clone, Hash, Eq, PartialEq)]
pub(in crate::workspace_view) struct HostTarget {
    pub(super) id: Uuid,
    name: String,
    address: String,
}

impl HostTarget {
    pub(in crate::workspace_view) fn new(record: &RemoteHostRecord) -> Self {
        Self {
            id: record.id,
            name: record.display_name(),
            address: record.address.clone(),
        }
    }

    pub(super) fn resolve<'a>(
        &self,
        hosts: &'a [RemoteHostRuntime],
        connected: bool,
    ) -> Option<&'a RemoteHostRuntime> {
        hosts.iter().find(|h| {
            self.matches(&h.record) && h.status.is_connected() == connected
        })
    }

    // Never reuse a press for a replacement row, even if its position
    // and UUID stayed the same while the user edited it in another window.
    fn key(&self, action: &str) -> SharedString {
        use std::hash::{DefaultHasher, Hash, Hasher};
        let mut revision = DefaultHasher::new();
        (&self.name, &self.address).hash(&mut revision);
        format!("host-{}-{}-{action}", self.id, revision.finish()).into()
    }

    pub(in crate::workspace_view) fn matches(&self, record: &RemoteHostRecord) -> bool {
        self.id == record.id && self.address == record.address && self.name == record.display_name()
    }
}

pub(super) struct HostMenu {
    target: HostTarget,
    at: Point<Pixels>,
    pub(super) selected: Option<usize>,
    connected: Option<bool>,
    generation: Uuid,
    last_pointer: Point<Pixels>,
}

impl HostMenu {
    pub(super) fn new(target: HostTarget, at: Point<Pixels>, connected: Option<bool>) -> Self {
        Self {
            target,
            at,
            connected,
            selected: None,
            generation: Uuid::new_v4(),
            last_pointer: at,
        }
    }

    // Settings can redraw while a retry is pending. Only a real pointer move
    // takes selection back from the keyboard, including over a separator.
    fn point_at(&mut self, position: Point<Pixels>, row: Option<usize>) -> bool {
        if position == self.last_pointer {
            return false;
        }
        self.last_pointer = position;
        let changed = self.selected != row;
        self.selected = row;
        changed
    }

    fn dragged(&self, position: Point<Pixels>) -> bool {
        let d = position - self.at;
        f32::from(d.x).hypot(f32::from(d.y)) > 4.
    }

    fn navigate(&mut self, key: &str) {
        let count = self.commands().len();
        self.selected = Some(match key {
            "home" => 0,
            "end" => count - 1,
            "up" => self
                .selected
                .filter(|i| *i > 0)
                .map_or(count - 1, |i| i - 1),
            "down" => self.selected.map_or(0, |i| (i + 1) % count),
            _ => return,
        });
    }

    fn valid(&self, hosts: &[RemoteHostRuntime]) -> bool {
        hosts.iter().any(|host| {
            self.target.matches(&host.record)
                && self
                    .connected
                    .is_none_or(|connected| host.status.is_connected() == connected)
        })
    }

    fn commands(&self) -> Vec<(&'static str, HostAction)> {
        let id = self.target.id;
        let mut rows = vec![("Edit Host…", Edit(id))];
        if self.connected == Some(true) {
            rows.push(("New Session", New(self.target.clone())));
            rows.push(("Disconnect", Disconnect(self.target.clone())));
        } else if self.connected == Some(false) {
            rows.push(("Reconnect", Reconnect(self.target.clone())));
        }
        rows.push(("Remove Host", Remove(id)));
        rows
    }
}

pub(super) struct HostRemoval {
    generation: Uuid,
    target: HostTarget,
    destructive: bool,
    closing: bool,
    transition: Option<(Instant, f32)>,
    progress: f32,
}

impl HostRemoval {
    pub(super) fn new(record: &RemoteHostRecord) -> Self {
        Self {
            generation: Uuid::new_v4(),
            target: HostTarget::new(record),
            destructive: false,
            closing: false,
            transition: Some((Instant::now(), 0.)),
            progress: 0.,
        }
    }

    fn close(&mut self, remove: bool, hosts: &[RemoteHostRuntime]) -> Option<Uuid> {
        if self.closing {
            return None;
        }
        self.closing = true;
        self.transition = Some((Instant::now(), self.progress));
        (remove && hosts.iter().any(|h| self.target.matches(&h.record))).then_some(self.target.id)
    }
}

impl HostPage {
    pub(in crate::workspace_view::server_ui) fn confirming_removal(&self) -> bool {
        self.removal.is_some()
    }

    pub(in crate::workspace_view::server_ui) fn menu_open(&self) -> bool {
        self.menu.is_some()
    }

    pub(in crate::workspace_view::server_ui) fn cancel_removal(&mut self) {
        self.removal = None;
    }

    pub(in crate::workspace_view::server_ui) fn reconcile(&mut self, hosts: &[RemoteHostRuntime]) {
        if self.menu.as_ref().is_some_and(|m| !m.valid(hosts)) {
            self.menu = None;
        }
        if let Some(dialog) = &mut self.removal {
            if !dialog.closing && !hosts.iter().any(|h| dialog.target.matches(&h.record)) {
                dialog.close(false, hosts);
            }
        }
    }

    pub(super) fn animate_removal(&mut self, window: &Window, motion: Motion) {
        let Some(dialog) = &mut self.removal else {
            return;
        };
        if integrations::disclosure(
            &mut dialog.transition,
            &mut dialog.progress,
            !dialog.closing,
            160,
            Instant::now(),
            motion != Motion::Off && !crate::config::reduce_motion(),
        ) {
            window.request_animation_frame();
        }
        if dialog.closing && dialog.transition.is_none() {
            self.removal = None;
        }
    }
}

impl FugueWorkspace {
    fn finish_host_removal(&mut self, remove: bool, cx: &mut Context<Self>) {
        let Some(dialog) = &mut self.services.hosts.removal else {
            return;
        };
        self.switches.pressed.cancel();
        if let Some(id) = dialog.close(remove, &self.remote_hosts) {
            self.remove_remote_host(id);
        }
        cx.notify();
    }

    pub(super) fn host_removal_key(
        &mut self,
        key: &gpui::Keystroke,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(dialog) = &mut self.services.hosts.removal else {
            return false;
        };
        if dialog.closing {
            return true;
        }
        match key.key.as_str() {
            "escape" => self.finish_host_removal(false, cx),
            "tab" => dialog.destructive = !dialog.destructive,
            "up" | "left" => dialog.destructive = true,
            "down" | "right" => dialog.destructive = false,
            "enter" | "space"
                if !key.modifiers.control && !key.modifiers.platform && !key.modifiers.alt =>
            {
                let remove = dialog.destructive;
                self.finish_host_removal(remove, cx);
            }
            _ => {}
        }
        cx.notify();
        true
    }

    pub(in crate::workspace_view::server_ui) fn host_removal_sheet(
        &self,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let dialog = self.services.hosts.removal.as_ref()?;
        let t = self.theme();
        let progress = dialog.progress;
        let button = |remove: bool| {
            let label = if remove { "Remove" } else { "Cancel" };
            let generation = dialog.generation;
            let key = SharedString::from(format!("remove-host-{generation}-{label}"));
            let button = if dialog.closing {
                div().id(key)
            } else {
                self.switches.pressed.shaped_card(
                    key,
                    0.65,
                    settings_switch::ButtonShape::Rounded(7.),
                    cx.listener(move |this, _, _, cx| {
                        if this
                            .services
                            .hosts
                            .removal
                            .as_ref()
                            .is_some_and(|d| d.generation == generation && !d.closing)
                        {
                            this.finish_host_removal(remove, cx);
                        }
                    }),
                )
            };
            button
                .w_full()
                .h(px(29.))
                .flex()
                .justify_center()
                .items_center()
                .rounded(px(7.))
                .bg(t.fg_alpha(0.085))
                .when(remove, |d| d.text_color(rgb(0xff453a)))
                .when(dialog.destructive == remove, |d| {
                    d.border_2().border_color(self.settings_tint(&t))
                })
                .when(!dialog.closing, |d| d.hover(|d| d.bg(t.fg_alpha(0.14))))
                .child(self.tr(label))
        };
        let title = self.tr("Remove %@?").replace("%@", &dialog.target.name);
        let message = self.tr("Fugue and Fugue Agents stop showing its sessions. The sessions keep running on that host.");
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .flex()
                .items_center()
                .justify_center()
                .bg(gpui::black().opacity(0.24 * progress))
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                .on_mouse_down(MouseButton::Right, |_, _, cx| cx.stop_propagation())
                .child(
                    div()
                        .relative()
                        .bottom(px(12. * (1. - progress)))
                        .opacity(progress)
                        .w(px(306.))
                        .p(px(20.))
                        .rounded(px(14.))
                        .shadow_lg()
                        .border_1()
                        .border_color(t.fg_alpha(0.13))
                        .bg(t.window_surface)
                        .text_color(t.foreground)
                        .flex()
                        .flex_col()
                        .gap(px(8.))
                        .text_center()
                        .text_size(px(13.))
                        .line_height(px(17.))
                        .child(
                            div()
                                .font_weight(FontWeight::SEMIBOLD)
                                .truncate()
                                .child(title),
                        )
                        .child(
                            div()
                                .text_size(px(11.))
                                .line_height(px(15.))
                                .mb(px(6.))
                                .child(message),
                        )
                        .child(button(true))
                        .child(button(false)),
                )
                .into_any_element(),
        )
    }
}

fn icon(action: &HostAction, ink: Hsla) -> impl IntoElement + use<> {
    let path = match action {
        Edit(_) => "M3 12L2 16L6 15L16 5L13 2Z M11 4L14 7",
        Remove(_) => "M2 5H16M7 5V2H11V5M4 5L5 16H13L14 5M7.5 8V13M10.5 8V13",
        New(_) => "M6 4V2H16V12H14M11 10V6H2V15H8M13 10V16M10 13H16",
        Reconnect(_) => "M15 7A6 6 0 1 0 14 13M15 2V7H10",
        _ => "M2 2L16 16M9 5L11 2L10 6H15L12 10M6 8L3 11H8L7 16L10 13",
    };
    let color = gpui::Rgba::from(ink);
    let rgb = |n: f32| (n * 255.).round() as u8;
    let svg = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="36" height="36" viewBox="0 0 18 18"><path d="{path}" stroke="#{:02x}{:02x}{:02x}" fill="none" stroke-width="1.5" stroke-linejoin="round" stroke-linecap="round"/></svg>"##,
        rgb(color.r),
        rgb(color.g),
        rgb(color.b)
    );
    super::svg(svg.into_bytes(), 15.)
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn host_status_text(&self, status: &RemoteHostStatus) -> String {
        match status {
            RemoteHostStatus::Connected(info) => format!(
                "{} · v{} · {} {}",
                self.tr("Connected"),
                info.version,
                info.session_count,
                self.tr("sessions")
            ),
            RemoteHostStatus::Reconnecting(n) => {
                format!("{} ({n})…", self.tr("Reconnecting"))
            }
            RemoteHostStatus::Connecting => self.tr("Connecting…").into(),
            RemoteHostStatus::Disconnected(reason)
                if reason.is_empty() || reason == "Disconnected" =>
            {
                self.tr("Disconnected").into()
            }
            RemoteHostStatus::Disconnected(reason) => self.prefs.language.text(reason).to_owned(),
        }
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_host_menu(&self) -> Option<Option<usize>> {
        self.services.hosts.menu.as_ref().map(|m| m.selected)
    }

    pub(super) fn host_menu_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let Some(menu) = self.services.hosts.menu.as_mut() else {
            return false;
        };
        match key.key.as_str() {
            "enter" | "space" => {
                if let Some(i) = menu.selected {
                    let generation = menu.generation;
                    self.run_host_command(generation, i, cx);
                }
            }
            "escape" => {
                self.switches.pressed.cancel();
                self.services.hosts.menu = None;
            }
            key => menu.navigate(key),
        }
        cx.notify();
        true
    }

    fn run_host_command(&mut self, generation: Uuid, index: usize, cx: &mut Context<Self>) {
        let Some(menu) = self
            .services
            .hosts
            .menu
            .take_if(|m| m.generation == generation)
        else {
            return;
        };
        self.switches.pressed.cancel();
        if menu.valid(&self.remote_hosts) {
            if let Some((_, action)) = menu.commands().get(index) {
                self.service_action(Action::Host(action.clone()), cx);
            }
        }
        cx.notify()
    }

    pub(in crate::workspace_view) fn host_context(
        &self,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let menu = self.services.hosts.menu.as_ref()?;
        let generation = menu.generation;
        let rows = menu.commands();
        let t = self.theme();
        let count = rows.len();
        let limits = self
            .settings_split
            .popover_limit(196., count as f32 * 26. + 26.);
        let popup = div()
            .absolute()
            .left(menu.at.x.min(limits.x))
            .top(menu.at.y.min(limits.y))
            .w(px(196.))
            .rounded(px(11.))
            .shadow_lg()
            .border_1()
            .border_color(t.fg_alpha(0.15))
            .occlude()
            .bg(t.raised_surface)
            .p(px(5.))
            .text_size(px(13.))
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .children(rows.into_iter().enumerate().map(|(i, (key, act))| {
                let selected = menu.selected == Some(i);
                let destructive = matches!(act, Remove(_));
                let color = if selected {
                    t.accent_on_solid
                } else if destructive {
                    rgb(0xe44842).into()
                } else {
                    t.foreground
                };
                div()
                    .when(i == 1 || i == count - 1, |d| {
                        d.child(div().h(px(1.)).mx(px(6.)).my(px(3.)).bg(t.fg_alpha(0.14)))
                    })
                    .child(
                        self.switches
                            .pressed
                            .card(
                                menu.target.key(&format!("menu-{key}")),
                                0.7,
                                cx.listener(move |this, _, _, cx| {
                                    this.run_host_command(generation, i, cx)
                                }),
                            )
                            .flex()
                            .items_center()
                            .px(px(8.))
                            .gap(px(8.))
                            .h(px(26.))
                            .rounded(px(6.))
                            .text_color(color)
                            .when(selected, |d| d.bg(t.accent_solid))
                            .child(icon(&act, color))
                            .child(self.tr(key))
                            .on_mouse_move(cx.listener(move |this, e: &MouseMoveEvent, _, cx| {
                                if let Some(m) = &mut this.services.hosts.menu {
                                    if m.generation == generation && m.point_at(e.position, Some(i))
                                    {
                                        cx.notify();
                                    }
                                }
                                cx.stop_propagation();
                            }))
                            .on_mouse_up(
                                MouseButton::Right,
                                cx.listener(move |this, e: &MouseUpEvent, _, cx| {
                                    if this.services.hosts.menu.as_ref().is_some_and(|m| {
                                        m.generation == generation
                                            && m.selected == Some(i)
                                            && m.dragged(e.position)
                                    }) {
                                        this.run_host_command(generation, i, cx);
                                        cx.stop_propagation();
                                    }
                                }),
                            ),
                    )
            }));
        let close = cx.listener(|this, _, _, cx| {
            this.services.hosts.menu = None;
            cx.stop_propagation();
            cx.notify()
        });
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .on_mouse_move(cx.listener(move |this, e: &MouseMoveEvent, _, cx| {
                    if let Some(menu) = &mut this.services.hosts.menu {
                        if menu.generation == generation && menu.point_at(e.position, None) {
                            cx.notify();
                        }
                    }
                }))
                .on_mouse_up(
                    MouseButton::Right,
                    cx.listener(move |this, e: &MouseUpEvent, _, cx| {
                        // A short click leaves the menu open. Dragging off all
                        // commands and releasing cancels the gesture.
                        if this
                            .services
                            .hosts
                            .menu
                            .as_ref()
                            .is_some_and(|m| m.generation == generation && m.dragged(e.position))
                        {
                            this.services.hosts.menu = None;
                            this.switches.pressed.cancel();
                            cx.notify();
                        }
                        cx.stop_propagation();
                    }),
                )
                .on_mouse_down(MouseButton::Left, close)
                .on_mouse_down(
                    MouseButton::Right,
                    cx.listener(|this, _, _, cx| {
                        this.services.hosts.menu = None;
                        cx.stop_propagation();
                        cx.notify()
                    }),
                )
                .child(popup)
                .into_any_element(),
        )
    }

    fn host_icon(
        &self,
        target: &HostTarget,
        label: &'static str,
        action: HostAction,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let help = self.tr(label);
        let ink = if matches!(action, Remove(_)) {
            rgb(0xe44842).into()
        } else {
            t.secondary
        };
        let glyph = icon(&action, ink);
        let button = div()
            .size(px(21.))
            .rounded(px(5.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .justify_center()
            .child(glyph);
        // A stationary pointer may still own the old hover timer after a
        // click. Unmount the interactive element while a sheet covers it.
        if self.services.has_sheet() || self.services.hosts.menu_open() {
            return button.into_any_element();
        }
        let target = target.clone();
        let key = target.key(label);
        let held = self.switches.pressed.held(&key);
        self.switches
            .pressed
            .card(
                key,
                0.55,
                cx.listener(move |this, _, _, cx| {
                    if !this.services.has_sheet()
                        && !this.services.hosts.menu_open()
                        && this
                            .remote_hosts
                            .iter()
                            .any(|host| target.matches(&host.record))
                    {
                        this.service_action(Action::Host(action.clone()), cx);
                    }
                }),
            )
            .size(px(21.))
            .flex_shrink_0()
            .rounded(px(5.))
            .hover(move |d| d.bg(t.hover_fill()))
            .when(held.is_none(), |d| {
                d.tooltip(move |_, cx| update_notice::detail(help, t, cx))
            })
            .child(button)
            .into_any_element()
    }

    pub(super) fn configured(&self, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        if !self.supports_host_list() {
            let message = self.tr(if self.local_server_info.is_none() {
                "Reading Fugue Server's settings…"
            } else {
                "This Fugue Server does not keep a remote host list. Update it to share hosts between Fugue and Fugue Agents."
            });
            return self.panel().py(px(10.)).child(
                self.detail(message)
                    .text_size(px(10.5))
                    .line_height(px(13.))
                    .text_color(self.server_footnote_ink()),
            );
        }
        if self.remote_hosts.is_empty() {
            let empty=self.tr("No remote hosts added yet. Click \"Add Remote Host…\" to connect to a Linux, macOS, or Windows Fugue Server over SSH, Relay, or HTTP.");
            return self.panel().min_h(px(58.)).py(px(16.)).child(
                self.detail(empty)
                    .text_size(px(10.5))
                    .line_height(px(13.))
                    .text_color(self.server_footnote_ink()),
            );
        }
        self.panel()
            .children(self.remote_hosts.iter().enumerate().map(|(i, host)| {
                let target = HostTarget::new(&host.record);
                let id = target.id;
                let terminal = !self.search.server_only;
                let connected = host.status.is_connected();
                let dot = match host.status {
                    RemoteHostStatus::Connected(_) => rgb(0x34c759).into(),
                    RemoteHostStatus::Connecting | RemoteHostStatus::Reconnecting(_) => {
                        rgb(0xff9500).into()
                    }
                    RemoteHostStatus::Disconnected(_) => t.secondary,
                };
                let badge = if host.record.address.contains("/t/") {
                    self.tr("Relay")
                } else {
                    host.record.kind.badge()
                };
                let address = labels::public_address(&host.record.address);
                let heading = div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .line_height(px(16.))
                    .child(
                        div()
                            .min_w_0()
                            .truncate()
                            .font_weight(FontWeight::MEDIUM)
                            .child(host.record.display_name()),
                    )
                    .child(
                        div()
                            .flex_shrink_0()
                            .rounded_full()
                            .text_size(px(10.))
                            .line_height(px(14.))
                            .px(px(6.))
                            .bg(t.fg_alpha(0.09))
                            .text_color(t.secondary)
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(badge),
                    )
                    .when(
                        !terminal && self.registry.borrow().allows_peer_control(id),
                        |heading| {
                            let orange: Hsla = rgb(if t.dark { 0xff9f0a } else { 0xbd6000 }).into();
                            heading.child(
                                div()
                                    .flex_shrink_0()
                                    .rounded_full()
                                    .px(px(6.))
                                    .line_height(px(16.))
                                    .text_size(px(10.5))
                                    .font_weight(FontWeight::MEDIUM)
                                    .bg(orange.opacity(0.14))
                                    .text_color(orange)
                                    .child(self.tr("Can control this PC")),
                            )
                        },
                    );
                let details = div()
                    .flex_1()
                    .flex()
                    .flex_col()
                    .min_w_0()
                    .gap(px(2.))
                    .child(heading)
                    .child(self.host_label(HostLabel::Address(id), address.into(), t.secondary, cx))
                    .when(terminal, |d| {
                        d.child(
                            self.detail(self.host_status_text(&host.status))
                                .text_size(px(10.5))
                                .text_color(if connected { t.secondary } else { dot })
                                .truncate(),
                        )
                    });
                div()
                    .id(SharedString::from(format!("saved-host-{id}")))
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .py(px(11.))
                    .when(i != 0, |v| v.border_t_1().border_color(t.fg_alpha(0.15)))
                    .when(terminal, |d| {
                        d.child(div().size(px(8.)).flex_shrink_0().rounded_full().bg(dot))
                    })
                    .child(details)
                    .when(terminal && connected, |d| {
                        d.child(self.host_button(
                            target.key("new"),
                            "New Session",
                            New(target.clone()),
                            false,
                            cx,
                        ))
                    })
                    .when(terminal, |d| {
                        d.child(self.host_button(
                            target.key(if connected { "disconnect" } else { "reconnect" }),
                            if connected { "Disconnect" } else { "Reconnect" },
                            if connected {
                                Disconnect(target.clone())
                            } else {
                                Reconnect(target.clone())
                            },
                            false,
                            cx,
                        ))
                    })
                    .child(self.host_icon(&target, "Edit Host…", Edit(id), cx))
                    .child(self.host_icon(&target, "Remove Host", Remove(id), cx))
                    .on_mouse_down(
                        MouseButton::Right,
                        cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                            this.search.blur();
                            this.services.blur();
                            this.switches.pressed.cancel();
                            this.services.hosts.menu = Some(HostMenu::new(
                                target.clone(),
                                e.position,
                                terminal.then_some(connected),
                            ));
                            cx.stop_propagation();
                            cx.notify();
                        }),
                    )
            }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> RemoteHostRuntime {
        RemoteHostRuntime {
            record: RemoteHostRecord {
                id: Uuid::new_v4(),
                label: "Studio".into(),
                address: "https://studio.example".into(),
                token: None,
                kind: RemoteHostKind::Https,
            },
            status: RemoteHostStatus::Disconnected(String::new()),
            client: None,
        }
    }

    #[test]
    fn row_presses_follow_the_endpoint_and_action_across_reordering() {
        let mut host = fixture();
        let key =
            |host: &RemoteHostRuntime, action: &str| HostTarget::new(&host.record).key(action);
        let remove = key(&host, "remove");
        assert_ne!(remove, key(&fixture(), "remove"));
        assert_ne!(key(&host, "disconnect"), key(&host, "reconnect"));
        host.record.token = Some("rotated".into());
        assert_eq!(remove, key(&host, "remove"));
        host.record.address = "https://another.example".into();
        assert_ne!(remove, key(&host, "remove"));
    }

    #[test]
    fn configured_row_commands_require_the_original_host_and_connection_state() {
        let mut hosts = [fixture(), fixture()];
        let target = HostTarget::new(&hosts[0].record);
        assert!(target.resolve(&hosts, true).is_none());
        hosts[0].status = RemoteHostStatus::Connected(Default::default());
        hosts.swap(0, 1);
        assert_eq!(target.resolve(&hosts, true).unwrap().record.id, target.id);
        assert!(target.resolve(&hosts, false).is_none());
        hosts[1].status = RemoteHostStatus::Reconnecting(1);
        assert!(target.resolve(&hosts, true).is_none());
        assert!(target.resolve(&hosts, false).is_some());
        hosts[1].record.address = "https://different.example".into();
        assert!(target.resolve(&hosts, false).is_none());
    }

    #[test]
    fn commands_belong_to_the_host_app() {
        let host = fixture();
        let mut menu = HostMenu::new(HostTarget::new(&host.record), Point::default(), None);
        let labels = |m: &HostMenu| m.commands().into_iter().map(|e| e.0).collect::<Vec<_>>();
        assert_eq!(labels(&menu), ["Edit Host…", "Remove Host"]);
        menu.connected = Some(false);
        assert_eq!(labels(&menu), ["Edit Host…", "Reconnect", "Remove Host"]);
        menu.connected = Some(true);
        assert_eq!(
            labels(&menu),
            ["Edit Host…", "New Session", "Disconnect", "Remove Host"]
        );
        assert!(!menu.valid(&[host]));
    }

    #[test]
    fn navigate_by_command_across_menu_sizes_and_dividers() {
        let host = fixture();
        for (connected, last) in [(None, 1), (Some(false), 2), (Some(true), 3)] {
            let mut menu =
                HostMenu::new(HostTarget::new(&host.record), Point::default(), connected);
            for (key, index) in [
                ("end", last),
                ("down", 0),
                ("up", last),
                ("home", 0),
                ("down", 1),
            ] {
                menu.navigate(key);
                assert_eq!(menu.selected, Some(index));
            }
        }
    }

    #[test]
    fn stationary_pointer_does_not_steal_keyboard_selection() {
        let host = fixture();
        let pt = |x, y| gpui::point(px(x), px(y));
        let mut menu = HostMenu::new(HostTarget::new(&host.record), pt(10., 20.), Some(false));
        assert!(!menu.dragged(pt(10., 24.)));
        assert!(menu.dragged(pt(13., 23.)));
        assert!(menu.point_at(pt(22., 37.), Some(0)));
        menu.navigate("end");
        assert!(!menu.point_at(pt(22., 37.), Some(0)));
        assert_eq!(menu.selected, Some(2));
        assert!(menu.point_at(pt(22., 53.), None));
        assert_eq!(menu.selected, None);
    }

    #[test]
    fn closed_menu_cannot_trigger_reopened_menu_or_replace_a_reconnect() {
        let mut host = fixture();
        let open = || HostMenu::new(HostTarget::new(&host.record), Point::default(), Some(false));
        let old = open();
        let mut current = Some(open());
        assert!(current
            .take_if(|menu| menu.generation == old.generation)
            .is_none());
        assert!(current.is_some());
        host.status = RemoteHostStatus::Connected(Default::default());
        assert!(!old.valid(&[host]));
    }

    #[test]
    fn confirmation_defaults_to_cancel_and_cannot_submit_twice() {
        let hosts = [fixture()];
        let mut dialog = HostRemoval::new(&hosts[0].record);
        assert!(!dialog.destructive);
        assert!(dialog.close(false, &hosts).is_none());
        assert!(dialog.close(true, &hosts).is_none());
        let mut dialog = HostRemoval::new(&hosts[0].record);
        assert_eq!(dialog.close(true, &hosts), Some(hosts[0].record.id));
        assert!(dialog.close(true, &hosts).is_none());
    }

    #[test]
    fn stale_host_never_receives_a_command() {
        let mut hosts = [fixture()];
        let record = &hosts[0].record;
        let mut page = HostPage::default();
        page.menu = Some(HostMenu::new(
            HostTarget::new(record),
            Point::default(),
            None,
        ));
        page.removal = Some(HostRemoval::new(record));
        let mut pending = HostRemoval::new(record);
        hosts[0].record.address = "https://other.example".into();
        assert!(pending.close(true, &hosts).is_none());
        page.reconcile(&hosts);
        assert!(page.menu.is_none());
        assert!(page.removal.unwrap().closing);
        assert!(HostRemoval::new(&hosts[0].record)
            .close(true, &[])
            .is_none());
    }
}
