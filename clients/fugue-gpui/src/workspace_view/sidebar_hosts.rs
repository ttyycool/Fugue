//! Machine sections and disconnected host rows in the sidebar.
use super::*;
use sidebar_activity::Mode;
use sidebar_footer::Hosts;

use sidebar_activity::Section;
use std::collections::{HashMap, HashSet};
use std::time::Instant;

type Host = Option<Uuid>;

#[derive(Default)]
pub(super) struct State {
    pub hover: Option<Host>,
    collapsed: HashSet<Host>,
    folds: HashMap<Host, session_header::Fold>,
}
impl State {
    pub fn retain(&mut self, hosts: &[RemoteHostRuntime]) {
        let present = |key: &Host| key.is_none_or(|id| hosts.iter().any(|h| h.record.id == id));
        self.collapsed.retain(present);
        self.folds.retain(|key, _| present(key));
        if self.hover.is_some_and(|key| !present(&key)) || hosts.is_empty() {
            self.hover = None;
        }
    }
    pub fn closed(&self, id: Host) -> bool {
        self.collapsed.contains(&id)
    }
    pub fn frame(
        &mut self,
        id: Host,
        motion: Motion,
        now: Instant,
        w: &Window,
    ) -> session_header::Frame {
        let closed = self.closed(id);
        let fold = self
            .folds
            .entry(id)
            .or_insert_with(|| session_header::Fold::settled(closed, now));
        fold.update(
            closed,
            if crate::config::reduce_motion() {
                Motion::Off
            } else {
                motion
            },
            now,
            w,
        );
        fold.sample(now)
    }
}

pub(super) struct Header {
    pub id: Host,
    title: String,
}
pub(super) struct Block {
    pub host: Option<Header>,
    pub groups: Vec<Section>,
}
impl Block {
    pub fn closed(&self, v: &FugueWorkspace) -> bool {
        self.host
            .as_ref()
            .is_some_and(|h| v.host_sections.closed(h.id))
    }
}

// A matching session always keeps its machine. Online machines with no
// sessions remain creation targets outside a text or activity search.
fn show_header(matched: bool, searching: bool, online: bool, included: bool) -> bool {
    matched || (!searching && online && included)
}

pub(super) fn blocks(v: &FugueWorkspace, mode: Mode, groups: Vec<Section>) -> Vec<Block> {
    if v.remote_hosts.is_empty() || mode == Mode::Priority {
        return if groups.is_empty() {
            vec![]
        } else {
            vec![Block { host: None, groups }]
        };
    }
    let searching = mode.active() || !v.filter_query.trim().is_empty();
    let mut by_host: HashMap<Host, Vec<Section>> = HashMap::new();
    let mut order = vec![None];
    order.extend(v.remote_hosts.iter().map(|host| Some(host.record.id)));
    for group in groups {
        let key = v.sessions[group.session].remote_host_id;
        // A live session can arrive before its host registry notification.
        if !order.contains(&key) {
            order.push(key);
        }
        by_host.entry(key).or_default().push(group);
    }
    order
        .into_iter()
        .filter_map(|id| {
            let groups = by_host.remove(&id).unwrap_or_default();
            let host = v.remote_hosts.iter().find(|h| Some(h.record.id) == id);
            let online = id.is_none() || host.is_some_and(|h| h.status.is_connected());
            if !show_header(
                !groups.is_empty(),
                searching,
                online,
                v.footer.hosts.includes(id, online),
            ) {
                return None;
            }
            let title = match (id, host) {
                (None, _) => v.tr("This PC").to_owned(),
                (_, Some(host)) => host.record.display_name().to_owned(),
                _ => v.sessions[groups[0].session]
                    .remote_host_name
                    .clone()
                    .unwrap_or_else(|| v.tr("Remote Host").into()),
            };
            Some(Block {
                host: Some(Header { id, title }),
                groups,
            })
        })
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum HeaderCommand {
    Create,
    Edit,
    Reconnect,
    Disconnect,
    Remove,
}

impl FugueWorkspace {
    pub(super) fn header_command(&mut self, id: Host, command: HeaderCommand) {
        use HeaderCommand::*;
        if !self.prefs.sidebar_visible || !self.prefs.tab_style.is_sidebar() {
            return;
        }
        self.filter_focused = false;
        if command == Create {
            self.host_sections.collapsed.remove(&id);
            if let Some(id) = id {
                self.create_session_on_remote_host(id);
            } else {
                self.create_local_session(false);
            }
            return;
        }
        let Some(id) = id else { return };
        let Some(host) = self.remote_hosts.iter().find(|h| h.record.id == id) else {
            return;
        };
        match command {
            Edit => self.begin_host_edit(id),
            Reconnect => self.spawn_remote_connect(host.record.clone(), false),
            Disconnect => self.disconnect_remote_host(id),
            Remove => self.remove_remote_host(id),
            Create => unreachable!(),
        }
    }

    pub(super) fn host_header(
        &self,
        host: &Header,
        has_sessions: bool,
        progress: f32,
        w: &Window,
        cx: &Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let id = host.id;
        let compact = self.prefs.pane_style == PaneStyle::Compact;
        let inset = if compact { 10. } else { 12. };
        let closed = self.host_sections.closed(id);
        let over = self.host_sections.hover == Some(id);
        let live = self.window_active && self.accepts_session_header()
            && !self.session_headers.moving();
        let hover = live && over;
        let create = ChromeControl::HostCreate(id);
        let title = host.title.clone();
        let help = format!("{} {}", self.tr("New Session on"), title);
        let mut font = w.text_style().font();
        font.weight = FontWeight::SEMIBOLD;
        let name = caption::middle_with_font(
            w,
            &title,
            11.,
            self.prefs.sidebar_width - inset - 8. - 13. - 20. - 10. - 4. - 22.,
            font,
        );
        let icon = if id.is_none() { "computer" } else { "globe" };
        let icon_color = if id.is_none() {
            t.secondary
        } else {
            t.accent_solid.opacity(0.9)
        };
        let ink = crate::chrome::toolbar::ink(t.foreground);
        let header = div()
            .id(SharedString::from(format!("sidebar-machine-{id:?}")))
            .relative()
            .w(px(self.prefs.sidebar_width))
            .h(px(24.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(5.))
            .pl(px(inset))
            .pr(px(8.))
            .when(live, |d| {
                d.child(pane_header::hover_region(
                    over,
                    cx.listener(move |v, inside: &bool, _, cx| {
                        if *inside {
                            v.host_sections.hover = Some(id);
                        } else if v.host_sections.hover == Some(id) {
                            v.host_sections.hover = None;
                        }
                        cx.notify();
                    }),
                ))
            })
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    cx.stop_propagation();
                    v.open_host_header_menu(id, &title, e.position, w, cx);
                }),
            )
            .primary_action(ChromeControl::HostFold(id), cx, move |v, w, cx| {
                if !has_sessions || !v.accepts_session_header() {
                    return;
                }
                if !v.host_sections.collapsed.remove(&id) {
                    v.host_sections.collapsed.insert(id);
                }
                v.filter_focused = false;
                v.focus_handle.focus(w);
                cx.notify();
            })
            .child(
                div()
                    .w(px(13.))
                    .flex_shrink_0()
                    .flex()
                    .justify_center()
                    .child(crate::chrome::pane_symbol(icon, icon_color)),
            )
            .child(
                div()
                    .min_w_0()
                    .truncate()
                    .text_size(px(11.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(t.fg_alpha(0.72))
                    .child(name),
            )
            .child(
                div()
                    .w(px(10.))
                    .flex_shrink_0()
                    .flex()
                    .justify_center()
                    .when(has_sessions && (hover || closed || progress < 1.), |d| {
                        d.child(session_header::disclosure(progress, t.tertiary, 0.82))
                    }),
            )
            .child(div().flex_1().min_w(px(4.)))
            .child(
                div()
                    .w(px(22.))
                    .h(px(22.))
                    .flex_shrink_0()
                    .when(hover, |d| {
                        d.child(
                            div()
                                .id(SharedString::from(format!("sidebar-host-create-{id:?}")))
                                .size_full()
                                .flex()
                                .items_center()
                                .justify_center()
                                .tooltip(move |_, cx| update_notice::detail(help.clone(), t, cx))
                                .primary_action(create, cx, move |v, _, cx| {
                                    if v.accepts_session_header() {
                                        v.header_command(id, HeaderCommand::Create);
                                        cx.notify();
                                    }
                                })
                                .child(crate::chrome::pane_symbol(
                                    "session-plus",
                                    if self.chrome_press == Some(create) {
                                        ink.opacity(0.5)
                                    } else {
                                        ink
                                    },
                                )),
                        )
                    }),
            );
        div().relative().flex_shrink_0().child(header)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Command {
    Reconnect,
    Edit,
    Remove,
}

#[derive(Debug, PartialEq)]
enum Tail {
    Hidden,
    Rows,
    Message(&'static str),
}

// The priority list and the empty text/activity result replace the whole list.
// A successful text match leaves the offline rows below the session groups.
fn tail(mode: Mode, query: &str, groups: bool, rows: bool, hosts: &Hosts) -> Tail {
    if mode == Mode::Priority || (!groups && (mode.active() || !query.trim().is_empty())) {
        Tail::Hidden
    } else if rows {
        Tail::Rows
    } else if groups || *hosts == Hosts::All {
        Tail::Hidden
    } else if matches!(hosts, Hosts::Selected(keys) if keys.is_empty()) {
        Tail::Message("No hosts are selected")
    } else {
        Tail::Message("The selected hosts are offline")
    }
}

impl FugueWorkspace {
    pub(super) fn offline_command(&mut self, id: Uuid, command: Command) {
        // A retry or registry update can finish while the context menu is open.
        let Some(host) = self
            .remote_hosts
            .iter()
            .find(|h| h.record.id == id && h.status.is_disconnected())
        else {
            return;
        };
        match command {
            Command::Reconnect => self.spawn_remote_connect(host.record.clone(), false),
            Command::Edit => self.begin_host_edit(id),
            Command::Remove => self.remove_remote_host(id),
        }
    }

    pub(super) fn sidebar_hosts(
        &self,
        mode: Mode,
        groups: bool,
        alpha: f32,
        w: &Window,
        cx: &Context<Self>,
    ) -> Option<gpui::Div> {
        let t = self.theme();
        let hosts = &self.footer.hosts;
        let mut rows = self
            .remote_hosts
            .iter()
            .filter(|host| {
                host.status.is_disconnected() && hosts.includes(Some(host.record.id), false)
            })
            .peekable();
        let body = div().w_full().flex_shrink_0().opacity(alpha);
        match tail(
            mode,
            &self.filter_query,
            groups,
            rows.peek().is_some(),
            hosts,
        ) {
            Tail::Hidden => None,
            Tail::Message(message) => Some(
                body.pt(px(24.))
                    .px(px(14.))
                    .text_center()
                    .text_size(px(12.))
                    .text_color(t.tertiary)
                    .child(self.tr(message)),
            ),
            Tail::Rows => Some(
                body.flex()
                    .flex_col()
                    .gap(px(4.))
                    .mt(px(6.))
                    .children(rows.map(|host| self.offline_row(host, w, cx))),
            ),
        }
    }

    fn offline_row(
        &self,
        host: &RemoteHostRuntime,
        w: &Window,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let id = host.record.id;
        let side = if self.prefs.pane_style == PaneStyle::Compact {
            8.
        } else {
            10.
        };
        let color = if matches!(host.status, RemoteHostStatus::Reconnecting(_)) {
            rgb(if self.prefs.dark_mode {
                0xff9f0a
            } else {
                0xff9500
            })
            .into()
        } else {
            t.tertiary
        };
        // Horizontal padding, status dot, two gaps, minimum spacer and button.
        let width = self.prefs.sidebar_width - 2. * side - 20. - 6. - 12. - 4. - 22.;
        let name = caption::middle_label(w, &host.record.display_name(), 11.5, width);
        let help = self.tr("Reconnect");
        let ink = crate::chrome::toolbar::ink(t.foreground);
        div()
            .id(SharedString::from(format!("disc-host-{id}")))
            .group("offline-row")
            .mx(px(side))
            .px(px(10.))
            .py(px(6.))
            .rounded(px(8.))
            .bg(t.fg_alpha(0.035))
            .hover(move |s| s.bg(t.fg_alpha(0.06)))
            .flex()
            .items_center()
            .gap(px(6.))
            .flex_shrink_0()
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    cx.stop_propagation();
                    v.open_offline_menu(id, e.position, w, cx);
                }),
            )
            .child(div().size(px(6.)).flex_shrink_0().rounded_full().bg(color))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .mr(px(4.))
                    .flex()
                    .flex_col()
                    .gap(px(1.))
                    .child(
                        div()
                            .text_size(px(11.5))
                            .line_height(px(14.))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(t.fg_alpha(0.75))
                            .truncate()
                            .child(name),
                    )
                    .child(
                        div()
                            .text_size(px(10.))
                            .line_height(px(12.))
                            .text_color(color)
                            .truncate()
                            .child(self.host_status_text(&host.status)),
                    ),
            )
            .child(
                div()
                    .id(SharedString::from(format!("reconn-{id}")))
                    .size(px(22.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .tooltip(move |_, cx| update_notice::detail(help, t, cx))
                    .primary_action(ChromeControl::Reconnect(id), cx, move |v, _, cx| {
                        if v.accepts_session_header() {
                            v.offline_command(id, Command::Reconnect);
                            cx.notify();
                        }
                    })
                    .child(
                        div()
                            .opacity(0.7)
                            .group_hover("offline-row", |s| s.opacity(1.))
                            .child(crate::chrome::pane_symbol(
                                "reconnect",
                                if self.chrome_press == Some(ChromeControl::Reconnect(id)) {
                                    ink.opacity(0.5)
                                } else {
                                    ink
                                },
                            )),
                    ),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn empty_machine_requires_an_unfiltered_online_target() {
        for searching in [true, false] {
            for online in [true, false] {
                for included in [true, false] {
                    assert!(show_header(true, searching, online, included));
                    assert_eq!(
                        show_header(false, searching, online, included),
                        !searching && online && included
                    );
                }
            }
        }
    }
    #[test]
    fn filtered_sessions_and_empty_results_use_distinct_branches() {
        for mode in [Mode::All, Mode::Session] {
            assert_eq!(tail(mode, "agent", true, true, &Hosts::All), Tail::Rows);
            assert_eq!(
                tail(mode, "missing", false, true, &Hosts::All),
                Tail::Hidden
            );
        }
        assert_eq!(
            tail(Mode::Session, "", false, true, &Hosts::All),
            Tail::Hidden
        );
        assert_eq!(
            tail(Mode::Priority, "", true, true, &Hosts::All),
            Tail::Hidden
        );
    }
    #[test]
    fn empty_selection_differs_from_offline_and_visible_hosts() {
        let show = |groups, rows, hosts| tail(Mode::All, " ", groups, rows, &hosts);
        assert_eq!(show(false, false, Hosts::All), Tail::Hidden);
        assert_eq!(
            show(false, false, Hosts::Selected(Default::default())),
            Tail::Message("No hosts are selected")
        );
        assert_eq!(
            show(false, false, Hosts::Selected([Some(Uuid::new_v4())].into())),
            Tail::Message("The selected hosts are offline")
        );
        assert_eq!(show(false, true, Hosts::All), Tail::Rows);
        assert_eq!(show(true, false, Hosts::Online), Tail::Hidden);
    }
}
