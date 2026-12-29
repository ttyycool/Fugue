//! SidebarFooterView, including independent text and host filters.
use super::*;
use crate::chrome::toolbar::{ink, plain_button};
use std::collections::HashSet;

type Host = Option<Uuid>;
#[derive(Default, Debug, PartialEq)]
pub(super) enum Hosts {
    #[default]
    All,
    Online,
    Selected(HashSet<Host>),
}
impl Hosts {
    pub(super) fn includes(&self, host: Host, online: bool) -> bool {
        match self {
            Self::All => true,
            Self::Online => online,
            Self::Selected(ids) => ids.contains(&host),
        }
    }
    fn toggle(&mut self, host: Host, known: impl Iterator<Item = (Host, bool)>) {
        let mut current = HashSet::new();
        let mut all = HashSet::new();
        for (id, online) in known {
            all.insert(id);
            if self.includes(id, online) {
                current.insert(id);
            }
        }
        if !all.contains(&host) {
            return;
        }
        if !current.remove(&host) {
            current.insert(host);
        }
        *self = if current == all {
            Self::All
        } else {
            Self::Selected(current)
        };
    }
}
#[derive(Clone, Copy, PartialEq, Debug)]
pub(super) enum Popup {
    Filter,
    Session,
}
#[derive(Clone, Copy, PartialEq, Debug)]
pub(super) enum Row {
    All,
    Online,
    Host(Host),
    Add,
}
#[derive(Clone, Copy, PartialEq, Debug)]
enum HostAction {
    Select(Row),
    Toggle(Host),
}

#[derive(Default)]
pub(super) struct State {
    pub hosts: Hosts,
    pub preview: bool,
    pub line: settings_line::Line,
    pub popup: Option<Popup>,
    pub hovered: Option<Row>,
    pressed: Option<HostAction>,
    scroll: gpui::ScrollHandle,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub elapsed: Option<f32>,
}

impl State {
    fn release(&mut self, action: HostAction, inside: bool) -> bool {
        if self.pressed != Some(action) {
            return false;
        }
        self.pressed = None;
        inside && self.popup.is_some()
    }

    pub fn dismiss(&mut self) {
        self.preview = false;
        self.popup = None;
        self.hovered = None;
        self.pressed = None;
        self.line.blur();
    }
}

fn inset(compact: bool) -> f32 {
    if compact {
        5.
    } else {
        9.
    }
}
fn popover_x(
    left: bool,
    width: f32,
    viewport: f32,
    compact: bool,
    query: bool,
    popup: Popup,
) -> f32 {
    let inset = inset(compact);
    let origin = if left { 0. } else { viewport - width };
    let (center, span) = match popup {
        Popup::Filter => (inset + 16., 200.),
        Popup::Session => (width - inset - 15. - if query { 0. } else { 36. }, 214.),
    };
    (origin + center - span * 0.5).clamp(6., (viewport - span - 6.).max(6.))
}

impl FugueWorkspace {
    pub(super) fn filter_editing(&self) -> bool {
        self.filter_focused
            && self.prefs.tab_style.is_sidebar()
            && self.prefs.sidebar_visible
            && matches!(self.overlay, ActiveOverlay::None)
            && self.footer.popup.is_none()
    }
    pub(super) fn start_filter(&mut self, w: &mut Window) {
        if self.filter_editing() {
            // Repeating Focus Tab Filter must preserve the selection, undo
            // stack and any marked text in the existing field editor.
            self.focus_handle.focus(w);
            return;
        }
        self.blur_find();
        self.footer.dismiss();
        self.filter_focused = true;
        self.ime_preedit = None;
        self.footer.line.start_edit(&self.filter_query);
        self.footer.line.focus(&self.filter_query, false);
        self.focus_handle.focus(w);
        self.sequence = None;
        self.tab_preview.clear();
    }
    pub(super) fn clear_filter(&mut self) {
        self.filter_query.clear();
        self.footer.line.start_edit("");
        self.tab_preview.clear();
    }
    pub(super) fn filter_key(
        &mut self,
        ev: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let k = &ev.keystroke;
        if self.footer.popup.is_some() {
            if k.key == "escape" {
                self.footer.dismiss();
            }
            cx.stop_propagation();
            cx.notify();
            return true;
        }
        if !self.filter_editing() {
            return false;
        }
        let marked = self.footer.line.marked(&self.filter_query).is_some();
        match k.key.as_str() {
            "escape" if marked || !self.filter_query.is_empty() => self.clear_filter(),
            "up" | "down" | "enter" if marked => {}
            "enter" | "escape" => {
                if k.key == "enter" {
                    self.move_filter_selection(0);
                }
                self.filter_focused = false;
                self.footer.dismiss();
                self.focus_navigation_target(w);
                self.focus_handle.focus(w);
            }
            "up" | "down" => self.move_filter_selection(if k.key == "up" { -1 } else { 1 }),
            _ => {
                if self
                    .footer
                    .line
                    .key(&mut self.filter_query, k, false, cx)
                    .is_none()
                {
                    return false;
                }
            }
        }
        cx.stop_propagation();
        cx.notify();
        true
    }
    // SidebarFilterDidEndEditing returns input to the pane. A popup can
    // open from inside the capsule without a mouse-down outside the field.
    fn end_filter_editing(&mut self, w: &mut Window) {
        if self.filter_focused {
            self.footer.line.commit_composition(&mut self.filter_query);
            self.filter_focused = false;
            self.footer.dismiss();
            self.focus_navigation_target(w);
        }
    }

    fn open_footer(&mut self, popup: Popup, w: &mut Window) {
        self.end_filter_editing(w);
        self.footer.dismiss();
        self.footer.popup = Some(popup);
        self.footer.scroll = gpui::ScrollHandle::new();
        self.tab_preview.clear();
        self.sequence = None;
        self.ime_preedit = None;
    }

    pub(super) fn sidebar_footer(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let inset = inset(self.prefs.pane_style == PaneStyle::Compact);
        let query = !self.filter_query.trim().is_empty();
        let active = query || self.footer.hosts != Hosts::All;
        let editing = self.filter_editing();
        let expanded =
            self.footer.popup != Some(Popup::Filter) && (editing || query || self.footer.preview);
        let tips = self.prefs.sidebar_visible
            && self.footer.popup.is_none()
            && self.path_panel.is_none()
            && self.close_prompt.is_none() && self.paste_prompt.is_none()
            && !self.settings_sheet_visible()
            && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. });
        let filter_tip = self.tr("Filter Hosts");
        let filter_size = if expanded { 22. } else { 30. };
        let hover = ink(t.foreground);
        let idle = hover.opacity(0.7);
        let pressed = |button| self.chrome_press == Some(button);
        let filter_glyph = if active { "filter-filled" } else { "filter" };
        let filter = div()
            .id("sidebar-filter-capsule")
            .flex()
            .items_center()
            .h(px(30.))
            .when(expanded, |d| {
                d.flex_1()
                    .min_w_0()
                    .rounded_full()
                    .bg(t.fg_alpha(0.05))
                    .mr(px(-4.))
                    .when(query, |d| {
                        d.child(
                            div()
                                .absolute()
                                .inset_0()
                                .rounded_full()
                                .border_1()
                                .border_color(t.accent_alpha(0.45)),
                        )
                    })
            })
            .relative()
            .when(editing, |d| {
                d.on_mouse_down_out(cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    if e.button == MouseButton::Left && v.filter_focused {
                        v.end_filter_editing(w);
                        cx.notify();
                    }
                }))
            })
            .when(tips, |d| {
                d.child(pane_header::hover_region(
                    self.footer.preview,
                    cx.listener(|v, over: &bool, _, cx| {
                        if v.footer.popup.is_none()
                            && v.prefs.sidebar_visible
                            && (!*over || !v.tips.button_held())
                        {
                            v.footer.preview = *over;
                            cx.notify()
                        }
                    }),
                ))
            })
            .child(
                div()
                    .id(if tips {
                        "filter-hosts"
                    } else {
                        "filter-hosts-silent"
                    })
                    .flex()
                    .flex_shrink_0()
                    .size(px(filter_size))
                    .when(expanded, |d| d.mx(px(4.)))
                    .items_center()
                    .justify_center()
                    .when(tips, |d| {
                        d.child(self.tips.anchor(
                            ChromeControl::FilterHosts,
                            filter_tip,
                            String::new(),
                        ))
                    })
                    .primary_action(ChromeControl::FilterHosts, cx, |v, w, cx| {
                        if v.prefs.sidebar_visible {
                            v.open_footer(Popup::Filter, w);
                        }
                        cx.notify()
                    })
                    .child(plain_button(
                        filter_glyph,
                        filter_size,
                        if active { t.accent_solid } else { idle },
                        if active { t.accent_solid } else { hover },
                        pressed(ChromeControl::FilterHosts),
                    )),
            )
            .when(expanded, |d| {
                d.child(
                    div()
                        .id("filter-edit")
                        .mr(px(4.))
                        .flex_1()
                        .min_w_0()
                        .h(px(18.))
                        .cursor_text()
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|v, e: &MouseDownEvent, w, cx| {
                                if !v.filter_editing() {
                                    v.start_filter(w);
                                }
                                v.footer.line.down(&v.filter_query, e);
                                cx.stop_propagation();
                                cx.notify();
                            }),
                        )
                        .child(self.footer.line.sidebar_filter_field(
                            &self.filter_query,
                            self.tr("Filter"),
                            editing,
                            t,
                        )),
                )
                .when(!query, |d| d.pr(px(5.)))
                .when(query, |d| {
                    let clear = self.tr("Clear filter");
                    d.child(
                        div()
                            .id("filter-clear")
                            .flex()
                            .flex_shrink_0()
                            .w(px(20.))
                            .h(px(20.))
                            .mr(px(3.))
                            .items_center()
                            .justify_center()
                            .when(tips, |d| {
                                d.child(self.tips.anchor(
                                    ChromeControl::ClearFilter,
                                    clear,
                                    String::new(),
                                ))
                            })
                            .primary_action(ChromeControl::ClearFilter, cx, |v, w, cx| {
                                v.clear_filter();
                                if !v.filter_editing() {
                                    v.footer.dismiss();
                                    v.focus_navigation_target(w);
                                    v.focus_handle.focus(w);
                                }
                                cx.notify()
                            })
                            .child(plain_button(
                                "clear-filter",
                                20.,
                                t.tertiary,
                                t.tertiary,
                                pressed(ChromeControl::ClearFilter),
                            )),
                    )
                })
            });
        let key = self
            .prefs
            .shortcuts
            .display(AppCommand::NewSession, "Ctrl+Shift+N");
        let title = self.tr("New Session");
        let add = self.tr("Add Remote Host");
        div()
            .flex()
            .items_center()
            .w_full()
            .h(px(44.))
            .pt(px(4.))
            .pb(px(10.))
            .flex_shrink_0()
            .gap(px(6.))
            // The sidebar renders at full width on either edge. Match
            // SidebarFooterView's leading inset and the popover anchors.
            .pl(px(inset + 1.))
            .pr(px(inset))
            .child(filter)
            .when(!expanded, |d| d.child(div().flex_1()))
            .child(
                div()
                    .id(if tips {
                        "sb-new-session"
                    } else {
                        "sb-new-session-silent"
                    })
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(30.))
                    .flex_shrink_0()
                    .when(tips, |d| {
                        d.child(self.tips.anchor(ChromeControl::NewSession, title, key))
                    })
                    .primary_action(ChromeControl::NewSession, cx, |v, w, cx| {
                        if !v.prefs.sidebar_visible {
                            return;
                        }
                        if v.remote_hosts.is_empty() {
                            v.filter_focused = false;
                            v.create_local_session(false);
                        } else {
                            v.open_footer(Popup::Session, w);
                        }
                        cx.notify()
                    })
                    .child(plain_button(
                        "session-plus",
                        30.,
                        idle,
                        hover,
                        pressed(ChromeControl::NewSession),
                    )),
            )
            .when(!query, |d| {
                d.child(
                    div()
                        .id(if tips {
                            "sb-add-remote-host"
                        } else {
                            "sb-add-remote-host-silent"
                        })
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(30.))
                        .flex_shrink_0()
                        .when(tips, |d| {
                            d.child(self.tips.anchor(ChromeControl::AddHost, add, String::new()))
                        })
                        .primary_action(ChromeControl::AddHost, cx, |v, w, cx| {
                            if v.prefs.sidebar_visible {
                                v.execute_command(AppCommand::AddRemoteHost, w, cx);
                            }
                        })
                        .child(plain_button(
                            "globe-plus",
                            30.,
                            idle,
                            hover,
                            pressed(ChromeControl::AddHost),
                        )),
                )
            })
    }

    fn choose_footer_host_row(
        &mut self,
        action: HostAction,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(popup) = self.footer.popup else {
            return;
        };
        let row = match action {
            HostAction::Select(row) => row,
            HostAction::Toggle(host) if popup == Popup::Filter => Row::Host(host),
            HostAction::Toggle(_) => return,
        };
        if let Row::Host(Some(id)) = row {
            if !self.remote_hosts.iter().any(|h| h.record.id == id) {
                return;
            }
        }
        match popup {
            Popup::Filter => {
                match row {
                    Row::All => self.footer.hosts = Hosts::All,
                    Row::Online => self.footer.hosts = Hosts::Online,
                    Row::Host(host) if matches!(action, HostAction::Toggle(_)) => {
                        self.footer.hosts.toggle(
                            host,
                            std::iter::once((None, true)).chain(
                                self.remote_hosts
                                    .iter()
                                    .map(|h| (Some(h.record.id), h.status.is_connected())),
                            ),
                        );
                    }
                    Row::Host(host) => self.footer.hosts = Hosts::Selected(HashSet::from([host])),
                    Row::Add => return,
                }
                self.tab_drag.clear();
                self.tab_preview.clear();
            }
            Popup::Session => {
                self.footer.dismiss();
                match row {
                    Row::Host(None) => self.create_local_session(false),
                    Row::Host(Some(id)) => self.create_session_on_remote_host(id),
                    Row::Add => self.execute_command(AppCommand::AddRemoteHost, w, cx),
                    _ => return,
                }
            }
        }
        cx.notify()
    }
    fn footer_host_button(
        &self,
        action: HostAction,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        div()
            .id(SharedString::from(format!("footer-{action:?}")))
            .flex()
            .h_full()
            .items_center()
            .when(self.footer.pressed == Some(action), |d| {
                d.hover(|h| h.opacity(0.6))
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, _, _, cx| {
                    v.footer.pressed = Some(action);
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(move |v, _, w, cx| {
                    if v.footer.release(action, true) {
                        cx.stop_propagation();
                        v.choose_footer_host_row(action, w, cx);
                        cx.notify();
                    }
                }),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(move |v, _, _, cx| {
                    if v.footer.pressed == Some(action) {
                        v.footer.release(action, false);
                        cx.notify();
                    }
                }),
            )
    }

    fn footer_host_row(
        &self,
        row: Row,
        title: String,
        online: bool,
        w: &Window,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let hovered = self.footer.hovered == Some(row);
        let filter = self.footer.popup == Some(Popup::Filter);
        let fg = if hovered {
            t.accent_on_solid
        } else {
            t.foreground
        };
        let preset = matches!(row, Row::All | Row::Online);
        let tick = matches!(
            (&self.footer.hosts, row),
            (Hosts::All, Row::All) | (Hosts::Online, Row::Online)
        );
        let icon = if hovered {
            fg
        } else if online {
            t.secondary
        } else {
            t.tertiary
        };
        let glyph = match row {
            Row::All => "all-hosts",
            Row::Online => "online-hosts",
            Row::Host(None) => "computer",
            Row::Host(Some(_)) => "globe",
            Row::Add => "globe-plus",
        };
        let check = filter && !preset;
        let status = !filter && matches!(row, Row::Host(Some(_)));
        // The filter label and its check box are separate plain buttons.
        // Reserve the trailing controls before shaping the middle ellipsis.
        let title = if matches!(row, Row::Host(_)) {
            let available = if filter {
                // 188 pt row, 8 leading, 14 icon, 8 gap, 4 spacer, 24 check, 4 trailing.
                126.
            } else {
                // 202 pt row, 16 padding, 15 icon, two gaps and a 4 pt spacer.
                let mut width = 151.;
                if status {
                    width -= 8.
                        + if online {
                            6.
                        } else {
                            let text = self.tr("Offline");
                            let run = gpui::TextRun {
                                len: text.len(),
                                font: w.text_style().font(),
                                color: fg,
                                background_color: None,
                                underline: None,
                                strikethrough: None,
                            };
                            f32::from(
                                w.text_system()
                                    .shape_line(text.into(), px(10.5), &[run], None)
                                    .width,
                            )
                        };
                }
                width
            };
            caption::middle_label(w, &title, 13., available)
        } else {
            title
        };
        let label = self
            .footer_host_button(HostAction::Select(row), cx)
            .flex_1()
            .min_w_0()
            .gap(px(8.))
            .pl(px(8.))
            .pr(px(if check { 4. } else { 8. }))
            .when(preset, |d| {
                d.child(
                    div()
                        .w(px(14.))
                        .flex_shrink_0()
                        .text_size(px(11.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(if tick { "✓" } else { "" }),
                )
            })
            .child(
                div()
                    .w(px(if filter { 14. } else { 15. }))
                    .flex_shrink_0()
                    .flex()
                    .justify_center()
                    .child(crate::chrome::pane_symbol(glyph, icon)),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .when(!online, |d| d.opacity(if filter { 0.60 } else { 0.65 }))
                    .child(title),
            )
            .when(status && !online, |d| {
                d.child(
                    div()
                        .flex_shrink_0()
                        .text_size(px(10.5))
                        .text_color(if hovered {
                            fg.opacity(0.85)
                        } else {
                            t.tertiary
                        })
                        .child(self.tr("Offline")),
                )
            })
            .when(status && online, |d| {
                d.child(
                    div()
                        .rounded_full()
                        .size(px(6.))
                        .flex_shrink_0()
                        .bg(if hovered { fg } else { rgb(0x34c759).into() }),
                )
            });
        div()
            .relative()
            .h(px(28.))
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .rounded(px(6.))
            .when(hovered, |d| d.bg(t.accent_solid))
            .text_color(fg)
            .text_size(px(13.))
            .child(pane_header::hover_region(
                hovered,
                cx.listener(move |v, over: &bool, _, cx| {
                    if v.footer.popup.is_none() {
                        return;
                    }
                    if *over {
                        v.footer.hovered = Some(row)
                    } else if v.footer.hovered == Some(row) {
                        v.footer.hovered = None
                    }
                    cx.notify()
                }),
            ))
            .child(label)
            .when(check, |d| {
                let Row::Host(id) = row else { return d };
                let checked = self.footer.hosts.includes(id, online);
                let color = if hovered {
                    fg
                } else if checked {
                    t.accent_solid
                } else {
                    t.tertiary
                };
                d.pr(px(4.)).child(
                    self.footer_host_button(HostAction::Toggle(id), cx)
                        .w(px(24.))
                        .flex_shrink_0()
                        .justify_center()
                        .child(
                            div()
                                .size(px(13.))
                                .rounded(px(3.))
                                .border_1()
                                .border_color(color)
                                .flex()
                                .items_center()
                                .justify_center()
                                .when(checked, |b| {
                                    b.bg(color)
                                        .text_color(if hovered {
                                            t.accent_solid
                                        } else {
                                            t.accent_on_solid
                                        })
                                        .text_size(px(11.))
                                        .child("✓")
                                }),
                        ),
                )
            })
    }

    pub(super) fn footer_popover(&self, w: &Window, cx: &Context<Self>) -> Option<gpui::Div> {
        let popup = self.footer.popup?;
        let t = self.theme();
        let filter = popup == Popup::Filter;
        let x = popover_x(
            self.prefs.tab_style == TabStyle::Left,
            self.prefs.sidebar_width,
            w.viewport_size().width.into(),
            self.prefs.pane_style == PaneStyle::Compact,
            !self.filter_query.trim().is_empty(),
            popup,
        );
        let divider = || {
            div()
                .h(px(1.))
                .flex_shrink_0()
                .my(px(4.))
                .mx(px(8.))
                .bg(t.fg_alpha(0.12))
        };
        let max_height = (w.viewport_size().height - px(70.)).max(px(56.));
        let full =
            12. + 9. + 28. * (1 + self.remote_hosts.len()) as f32 + if filter { 56. } else { 51. };
        let mut list = div()
            .id("footer-host-rows")
            .flex()
            .flex_col()
            .overflow_y_scroll()
            .track_scroll(&self.footer.scroll)
            .size_full();
        if filter {
            list = list
                .child(self.footer_host_row(Row::All, self.tr("All Hosts").into(), true, w, cx))
                .child(self.footer_host_row(
                    Row::Online,
                    self.tr("Online Hosts").into(),
                    true,
                    w,
                    cx,
                ))
                .child(divider());
        } else {
            list = list.child(
                div()
                    .h(px(23.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .px(px(10.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(t.tertiary)
                    .child(self.tr("New Session on Host")),
            );
        }
        list = list.child(self.footer_host_row(
            Row::Host(None),
            self.tr("This PC").into(),
            true,
            w,
            cx,
        ));
        for host in &self.remote_hosts {
            list = list.child(self.footer_host_row(
                Row::Host(Some(host.record.id)),
                host.record.display_name(),
                host.status.is_connected(),
                w,
                cx,
            ));
        }
        if !filter {
            list = list.child(divider()).child(self.footer_host_row(
                Row::Add,
                self.tr("Add Remote Host…").into(),
                true,
                w,
                cx,
            ));
        }
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .on_any_mouse_down(cx.listener(|v, _, _, cx| {
                    v.footer.dismiss();
                    cx.stop_propagation();
                    cx.notify()
                }))
                .child(
                    div()
                        .absolute()
                        .bottom(px(46.))
                        .left(px(x))
                        .w(px(if filter { 200. } else { 214. }))
                        .h(px(full).min(max_height))
                        .rounded(px(12.))
                        .bg(t.raised_surface)
                        .border_1()
                        .border_color(t.fg_alpha(0.12))
                        .shadow_lg()
                        .p(px(5.))
                        .on_any_mouse_down(|_, _, cx| cx.stop_propagation())
                        .child(list),
                ),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn host_press_belongs_to_one_button_in_one_popup() {
        let label = HostAction::Select(Row::Host(None));
        let check = HostAction::Toggle(None);
        let mut state = State::default();
        state.popup = Some(Popup::Filter);
        state.pressed = Some(label);
        assert!(!state.release(check, true));
        assert!(!state.release(label, false));
        assert!(!state.release(label, true));
        state.pressed = Some(check);
        assert!(!state.release(HostAction::Toggle(Some(Uuid::new_v4())), true));
        assert!(state.release(check, true));
        assert!(!state.release(check, true));
        state.pressed = Some(label);
        state.dismiss();
        state.popup = Some(Popup::Session);
        assert!(!state.release(label, true));
    }

    #[test]
    fn toggles_expand_presets_and_allow_empty_host_visibility() {
        let local = None;
        let a = Some(Uuid::new_v4());
        let b = Some(Uuid::new_v4());
        let known = [(local, true), (a, true), (b, false)];
        let mut filter = Hosts::Online;
        assert!(!filter.includes(b, false));
        filter.toggle(a, known.into_iter());
        assert_eq!(filter, Hosts::Selected(HashSet::from([local])));
        filter.toggle(local, known.into_iter());
        assert_eq!(filter, Hosts::Selected(HashSet::new()));
        for h in [a, local, b] {
            filter.toggle(h, known.into_iter());
        }
        assert_eq!(filter, Hosts::All);
        filter.toggle(Some(Uuid::new_v4()), known.into_iter());
        assert_eq!(filter, Hosts::All);
    }
    #[test]
    fn footer_menu_follows_the_sidebar_edge_and_filter_width() {
        assert_eq!(
            popover_x(true, 240., 1280., false, false, Popup::Filter),
            6.
        );
        assert_eq!(
            popover_x(false, 240., 1280., false, false, Popup::Filter),
            965.
        );
        assert_eq!(
            popover_x(true, 240., 1280., false, false, Popup::Session),
            73.
        );
        assert_eq!(
            popover_x(true, 240., 1280., false, true, Popup::Session),
            109.
        );
        assert_eq!(
            popover_x(false, 167., 1280., true, true, Popup::Session),
            1060.
        );
    }
}
