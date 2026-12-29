//! The host list owns the vertical positions used by drawing, navigation and
//! tab drag hit testing. Activity deliberately has no host sections.
use super::*;
use footer::Host;
pub(super) const HOST_GAP: f32 = 10.;
const HOST_HEAD: f32 = 24.;
const CONNECTION: f32 = 72.;
type Groups = Vec<(Section, Vec<usize>)>;

pub(super) struct Block {
    pub(super) host: Option<Host>,
    pub(super) groups: Groups,
    pub(super) frame: Frame,
    pub(super) body: f32,
    pub(super) offline: bool,
    top: f32,
}
impl Block {
    fn start(&self) -> f32 {
        self.top + if self.host.is_some() { HOST_HEAD } else { 0. }
    }
    fn end(&self) -> f32 {
        self.start() + self.body * self.frame.height
    }
    fn is_open(&self, side: &Sidebar) -> bool {
        self.host
            .as_ref()
            .is_none_or(|host| !side.closed.contains(&Section::Host(host.id)))
    }
}

pub(super) fn host_title(host: &Host, zh: bool) -> String {
    if host.id.is_none() {
        if zh { "此电脑" } else { "This PC" }.to_string()
    } else {
        host.name.clone()
    }
}
fn has_offline_notice(connected: bool, drafts: bool) -> bool {
    !connected && !drafts
}

impl Sidebar {
    fn layout_frame(&self, id: Section, animated: bool) -> Frame {
        if animated {
            self.frame(id)
        } else {
            Frame::end(self.closed.contains(&id))
        }
    }
    fn group_height(&self, id: Section, n: usize, animated: bool) -> f32 {
        HEAD + n as f32 * self.height() * self.layout_frame(id, animated).height
    }
}
impl Agents {
    pub(in crate::workspace_view::deck) fn sync_sidebar_hosts(
        &mut self,
        rows: &[Row],
        cx: &mut Context<Self>,
    ) {
        let mut hosts = self.host_choices(cx);
        // A secondary terminal window can own a session which the current
        // workspace has not imported, or a draft can outlive its connection.
        for row in rows {
            let Some(id) = row.key.host else { continue };
            if hosts.iter().any(|h| h.id == Some(id)) {
                continue;
            }
            let tab = self.pending.tab(row.key);
            let name = tab
                .and_then(|t| t.host_name.clone())
                .or_else(|| row.group.rsplit_once(" · ").map(|(_, h)| h.to_string()))
                .unwrap_or_else(|| id.to_string());
            hosts.push(Host {
                id: Some(id),
                name,
                connected: tab.is_none() && row.pane.strong_count() > 0,
                connecting: false,
                status: String::new(),
            });
        }
        if hosts != self.side.hosts {
            let retain = |key: &Section| match key {
                Section::Host(id) => {
                    hosts.len() > 1 && hosts.iter().any(|host| host.id == *id && host.connected)
                }
                _ => true,
            };
            self.side.closed.retain(retain);
            self.side.motion.retain(|key, _| retain(key));
            self.side.hosts = hosts;
            cx.notify();
        }
    }
    pub(super) fn expand_host(&mut self, id: Option<Uuid>, cx: &mut Context<Self>) {
        if self.side.closed.contains(&Section::Host(id)) {
            self.fold(Section::Host(id), cx);
        }
    }
    pub(super) fn blocks(&self, animated: bool) -> Vec<Block> {
        let side = &self.side;
        let mut groups = side.groups(&self.rows);
        let mut y = self.pinned_height();
        if side.active || side.hosts.len() <= 1 {
            return vec![Block {
                host: None,
                groups,
                frame: Frame::end(false),
                body: 0.,
                offline: false,
                top: y,
            }];
        }
        let mut blocks = vec![];
        for host in &side.hosts {
            let (mut own, others): (Groups, Groups) = groups
                .into_iter()
                .partition(|(id, _)| matches!(id,Section::Session(h,_) if *h==host.id));
            groups = others;
            let drafts = own.iter().any(|(_, indices)| {
                indices
                    .iter()
                    .any(|&i| self.pending.contains(self.rows[i].key))
            });
            let offline = has_offline_notice(host.connected, drafts);
            if offline {
                own.clear();
            }
            let frame = side.layout_frame(Section::Host(host.id), animated);
            let body = if offline {
                CONNECTION
            } else if own.is_empty() && side.filtering() {
                NORMAL
            } else {
                own.iter()
                    .map(|(id, indices)| side.group_height(*id, indices.len(), animated))
                    .sum::<f32>()
                    + GAP * own.len().saturating_sub(1) as f32
            };
            let block = Block {
                host: Some(host.clone()),
                groups: own,
                frame,
                body,
                offline,
                top: y,
            };
            y = block.end() + HOST_GAP;
            blocks.push(block);
        }
        blocks
    }
    pub(super) fn visible_groups(&self, animated: bool) -> Vec<(Section, Vec<usize>, f32)> {
        let mut out = vec![];
        for block in self.blocks(animated) {
            if !block.is_open(&self.side) {
                continue;
            }
            let mut y = block.start() + block.frame.shift;
            for (id, indices) in block.groups {
                let h = self.side.group_height(id, indices.len(), animated);
                out.push((id, indices, y));
                y += h + GAP;
            }
        }
        out
    }
    pub(super) fn outside_host(&self, id: Option<Uuid>, y: Pixels) -> bool {
        if self.side.hosts.len() < 2 {
            return false;
        }
        let scroll = self.side.scroll();
        let y = f32::from(y - scroll.bounds().top() - scroll.offset().y);
        let blocks = self.blocks(true);
        let Some(i) = blocks
            .iter()
            .position(|b| b.host.as_ref().is_some_and(|h| h.id == id))
        else {
            return true;
        };
        y < blocks[i].start() || blocks.get(i + 1).is_some_and(|next| y >= next.top)
    }
    pub(super) fn create_on_host(&mut self, id: Option<Uuid>, cx: &mut Context<Self>) {
        if let Some(host) = self.side.hosts.iter().find(|h| h.id == id).cloned() {
            self.create_on(host, cx);
        }
    }
    pub(super) fn reconnect_sidebar_host(&mut self, id: Option<Uuid>, cx: &mut Context<Self>) {
        let Some(window) = self.workspace_window(cx) else {
            return;
        };
        let _ = window.update(cx, |owner, w, cx| {
            if let Some(id) = id {
                let Some(host) = owner.remote_hosts.iter().find(|h| h.record.id == id) else {
                    return;
                };
                if matches!(host.status, RemoteHostStatus::Connecting) {
                    return;
                }
                owner.spawn_remote_connect(host.record.clone(), false);
            } else {
                hotkey::show(w, cx);
                owner.reveal_recovery(cx);
            }
            cx.notify();
        });
        self.sync(cx);
    }
    pub(super) fn host_heading(
        &self,
        index: usize,
        host: &Host,
        has_rows: bool,
        frame: Frame,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let id = host.id;
        let closed = self.side.closed.contains(&Section::Host(id));
        let name = host_title(host, self.language.is_chinese());
        let connected = host.connected;
        let ink = if connected {
            p.muted
        } else if host.connecting {
            rgb(0xe69d31).into()
        } else {
            rgb(0xe34941).into()
        };
        div()
            .id(("agent-host", index))
            .group("agent-host-header")
            .w_full()
            .pl(px(3.))
            .pr(px(0.))
            .h(px(HOST_HEAD))
            .flex()
            .items_center()
            .gap(px(5.))
            .text_size(px(11.))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(p.ink.opacity(0.72))
            .child(
                div()
                    .w(px(13.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(crate::chrome::pane_symbol(
                        if id.is_some() { "globe" } else { "computer" },
                        ink,
                    )),
            )
            .child(div().min_w_0().truncate().child(name))
            .when(has_rows, |s| {
                s.child(
                    div()
                        .opacity(if closed { 1. } else { 0. })
                        .group_hover("agent-host-header", |s| s.opacity(1.))
                        .child(session_header::disclosure(frame.height, p.tertiary(), 0.75)),
                )
            })
            .child(div().flex_1())
            .when(connected, |s| {
                s.child(
                    div()
                        .id(("agent-host-new", index))
                        .size(px(22.))
                        .rounded(px(5.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .opacity(0.)
                        .group_hover("agent-host-header", |s| s.opacity(1.))
                        .hover(move |s| s.bg(p.hover))
                        .child(crate::chrome::pane_symbol("session-plus", p.ink))
                        .on_click(cx.listener(move |v, _, _, cx| {
                            cx.stop_propagation();
                            v.create_on_host(id, cx);
                        })),
                )
            })
            .when(id.is_some(), |s| {
                s.child(
                    div()
                        .id(("agent-host-menu", index))
                        .size(px(22.))
                        .rounded(px(5.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .opacity(if connected { 0. } else { 1. })
                        .group_hover("agent-host-header", |s| s.opacity(1.))
                        .hover(move |s| s.bg(p.hover))
                        .text_color(p.tertiary())
                        .text_size(px(14.))
                        .child("⋯")
                        .on_click(cx.listener(move |v, _, w, cx| {
                            cx.stop_propagation();
                            v.open_host_actions(id, false, w.mouse_position(), w, cx);
                        })),
                )
            })
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    cx.stop_propagation();
                    v.open_host_actions(id, true, e.position, w, cx);
                }),
            )
            .on_click(cx.listener(move |v, _, _, cx| {
                if !connected {
                    v.reconnect_sidebar_host(id, cx);
                } else if has_rows {
                    v.fold(Section::Host(id), cx);
                }
            }))
            .into_any_element()
    }
    pub(super) fn offline_host(
        &self,
        i: usize,
        host: &Host,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let id = host.id;
        let title = if host.status.trim().is_empty() {
            if zh {
                "尚未连接到服务端"
            } else {
                "Not connected to the server"
            }
            .to_string()
        } else {
            host.status.clone()
        };
        let label = match (zh, host.connecting) {
            (true, true) => "正在连接…",
            (true, false) => "重新连接",
            (false, true) => "Connecting…",
            (false, false) => "Reconnect",
        };
        div()
            .w_full()
            .px(px(13.))
            .py(px(6.))
            .h(px(CONNECTION))
            .flex()
            .flex_col()
            .items_start()
            .gap(px(6.))
            .text_size(px(11.))
            .line_height(px(15.))
            .text_color(p.tertiary())
            .child(div().max_h(px(30.)).overflow_hidden().w_full().child(title))
            .child(
                div()
                    .id(("agents-reconnect", i))
                    .rounded(px(6.))
                    .bg(p.hover)
                    .border_1()
                    .border_color(p.ink.opacity(0.12))
                    .px(px(9.))
                    .py(px(4.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.ink)
                    .hover(move |s| s.bg(p.selected))
                    .child(label)
                    .on_click(cx.listener(move |v, _, _, cx| v.reconnect_sidebar_host(id, cx))),
            )
            .into_any_element()
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn host_probe(
        &self,
    ) -> Vec<(Option<Uuid>, f32, bool, bool, usize)> {
        let scroll = self.side.scroll();
        let origin = f32::from(scroll.bounds().top() + scroll.offset().y);
        self.blocks(false)
            .iter()
            .filter_map(|b| {
                let h = b.host.as_ref()?;
                Some((
                    h.id,
                    origin + b.top + HOST_HEAD / 2.,
                    b.offline,
                    b.is_open(&self.side),
                    b.groups.len(),
                ))
            })
            .collect()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn offline_notice_never_covers_a_draft() {
        assert!(has_offline_notice(false, false));
        assert!(!has_offline_notice(false, true));
        assert!(!has_offline_notice(true, false));
        assert!(!has_offline_notice(true, true));
    }
    #[test]
    fn nested_folds_leave_headings_in_the_layout() {
        let mut side = Sidebar::default();
        let id = Section::Session(None, Uuid::new_v4());
        let mut b = Block {
            host: Some(Host {
                id: None,
                name: String::new(),
                connected: true,
                connecting: false,
                status: String::new(),
            }),
            groups: vec![],
            frame: Frame::end(false),
            body: side.group_height(id, 3, false),
            offline: false,
            top: 45.,
        };
        assert_eq!(b.end(), 45. + HOST_HEAD + HEAD + 3. * NORMAL);
        side.closed.insert(id);
        b.body = side.group_height(id, 3, false);
        assert_eq!(b.end(), 45. + HOST_HEAD + HEAD);
        assert!(b.is_open(&side));
        side.closed.insert(Section::Host(None));
        b.frame = side.layout_frame(Section::Host(None), false);
        assert_eq!(b.end(), 45. + HOST_HEAD);
        assert!(!b.is_open(&side));
    }
}
