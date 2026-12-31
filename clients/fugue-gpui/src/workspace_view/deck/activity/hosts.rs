//! The host list owns the vertical positions used by drawing, navigation and
//! tab drag hit testing. Activity deliberately has no host sections.
use super::*;
use footer::Host;
pub(super) const HOST_GAP: f32 = 10.;
const HOST_HEAD: f32 = 24.;
const NOTICE_LINE: f32 = 15.;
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
    pub(super) fn start(&self) -> f32 {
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

fn notice(host: &Host, zh: bool) -> &str {
    if !host.status.trim().is_empty() {
        &host.status
    } else if zh {
        "尚未连接到服务端"
    } else {
        "Not connected to the server"
    }
}

fn host_label_width(width: f32, remote: bool) -> f32 {
    // Insets, icon, disclosure and spacer, plus a stable slot for each action.
    width - 12. - 9. - 13. - 5. - 5. - 10. - 5. - 4. - 27. - if remote { 27. } else { 0. }
}

impl Sidebar {
    pub(super) fn measure_notices(&mut self, width: f32, w: &Window, zh: bool) {
        self.wrapped_notices.clear();
        for host in self.hosts.iter().filter(|h| !h.connected) {
            let text = notice(host, zh);
            let run = gpui::TextRun {
                len: text.len(),
                font: w.text_style().font(),
                color: gpui::black(),
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            if text.contains('\n')
                || w.text_system()
                    .shape_line(text.to_owned().into(), px(11.), &[run], None)
                    .width
                    > px(width - 44.)
            {
                self.wrapped_notices.insert(host.id);
            }
        }
    }
    fn notice_height(&self, host: &Host) -> f32 {
        let lines = if self.wrapped_notices.contains(&host.id) {
            2.
        } else {
            1.
        };
        12. + 6. + lines * NOTICE_LINE + NOTICE_LINE + 8.
    }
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
        self.side.footer.sync_choices(&hosts);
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
        if side.active || side.hosts.is_empty() {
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
            let show_header = host.id.is_some() || side.hosts.len() > 1;
            let frame = if show_header {
                side.layout_frame(Section::Host(host.id), animated)
            } else {
                Frame::end(false)
            };
            let body = if offline {
                side.notice_height(host)
            } else if own.is_empty() && side.filtering() {
                NORMAL
            } else {
                own.iter()
                    .map(|(id, indices)| side.group_height(*id, indices.len(), animated))
                    .sum::<f32>()
                    + GAP * own.len().saturating_sub(1) as f32
            };
            let block = Block {
                host: show_header.then(|| host.clone()),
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
                let h =
                    HEAD + self.rows_height(&indices) * self.side.layout_frame(id, animated).height;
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
                if matches!(
                    host.status,
                    RemoteHostStatus::Connecting | RemoteHostStatus::Reconnecting(_)
                ) {
                    return;
                }
                owner.spawn_remote_connect(host.record.clone(), false);
            } else {
                #[cfg(windows)]
                if crate::agents_app() {
                    let _ = desktop::companion::open(false, desktop::companion::Destination::Show);
                    return;
                }
                if let Some(w) = w {
                    hotkey::show(w, cx);
                    owner.reveal_recovery(cx);
                }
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
        width: f32,
        w: &Window,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let id = host.id;
        let closed = self.side.closed.contains(&Section::Host(id));
        let zh = self.language.is_chinese();
        let mut font = w.text_style().font();
        font.weight = FontWeight::SEMIBOLD;
        let name = caption::middle_with_font(
            w,
            &host_title(host, zh),
            11.,
            host_label_width(width, id.is_some()),
            font,
        );
        let connected = host.connected;
        let ink = if connected {
            p.muted
        } else if host.connecting {
            rgb(0xe69d31).into()
        } else {
            rgb(0xe34941).into()
        };
        let label = div()
            .id(("agent-host-label", index))
            .flex_1()
            .min_w_0()
            .h_full()
            .flex()
            .items_center()
            .gap(px(5.))
            .child(
                div()
                    .w(px(13.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(crate::chrome::pane_symbol(
                        if id.is_some() { "globe" } else { "computer" },
                        ink,
                    )),
            )
            .child(div().min_w_0().truncate().child(name))
            .child(
                div()
                    .w(px(10.))
                    .flex_shrink_0()
                    .flex()
                    .justify_center()
                    .items_center()
                    .opacity(if closed && has_rows { 1. } else { 0. })
                    .when(has_rows, |s| {
                        s.group_hover("agent-host-header", |s| s.opacity(1.))
                    })
                    .child(session_header::disclosure(frame.height, p.tertiary(), 0.75)),
            )
            .child(div().min_w(px(4.)).flex_1())
            .on_click(cx.listener(move |v, _, _, cx| {
                if !connected {
                    v.reconnect_sidebar_host(id, cx);
                } else if has_rows {
                    v.fold(Section::Host(id), cx);
                }
            }));
        div()
            .id(("agent-host", index))
            .group("agent-host-header")
            .w_full()
            .pl(px(3.))
            .h(px(HOST_HEAD))
            .flex()
            .items_center()
            .gap(px(5.))
            .text_size(px(11.))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(p.ink.opacity(0.72))
            .child(label)
            .child(div().size(px(22.)).flex_shrink_0().when(connected, |s| {
                s.child(
                    div()
                        .id(("agent-host-new", index))
                        .deck_help(if zh {
                            format!("在 {} 新建 Session", host.name)
                        } else {
                            format!("New Session on {}", host.name)
                        })
                        .size_full()
                        .flex()
                        .items_center()
                        .justify_center()
                        .opacity(0.)
                        .group_hover("agent-host-header", |s| s.opacity(1.))
                        .child(crate::chrome::pane_symbol("session-plus", p.ink))
                        .on_click(cx.listener(move |v, _, _, cx| {
                            cx.stop_propagation();
                            v.create_on_host(id, cx);
                        })),
                )
            }))
            .when(id.is_some(), |s| {
                s.child(
                    div()
                        .id(("agent-host-menu", index))
                        .size(px(22.))
                        .flex_shrink_0()
                        .flex()
                        .items_center()
                        .justify_center()
                        .opacity(if connected { 0. } else { 1. })
                        .group_hover("agent-host-header", |s| s.opacity(1.))
                        .gap(px(2.))
                        .children(
                            (0..3).map(|_| div().size(px(2.5)).rounded_full().bg(p.tertiary())),
                        )
                        .on_click(cx.listener(move |v, _, w, cx| {
                            cx.stop_propagation();
                            v.open_host_actions(id, None, w, cx);
                        })),
                )
            })
            .capture_any_mouse_down(cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                if header_context_click(e) {
                    cx.stop_propagation();
                    v.open_host_actions(id, Some(e), w, cx);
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
        let title = notice(host, zh).to_owned();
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
            .h(px(self.side.notice_height(host)))
            .flex()
            .flex_col()
            .items_start()
            .gap(px(6.))
            .text_size(px(11.))
            .line_height(px(NOTICE_LINE))
            .text_color(p.tertiary())
            .child(div().line_clamp(2).overflow_hidden().w_full().child(title))
            .child(
                div()
                    .id(("agents-reconnect", i))
                    .rounded(px(6.))
                    .bg(p.hover)
                    .border_1()
                    .border_color(p.ink.opacity(0.12))
                    .px(px(8.))
                    .py(px(3.))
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
    pub(in crate::workspace_view) fn step_sidebar_clock(
        &mut self,
        millis: Option<u64>,
        cx: &mut Context<Self>,
    ) -> f32 {
        self.side.test_time = millis.map(|n| self.side.now() + std::time::Duration::from_millis(n));
        self.side.sample_folds(self.side.now());
        cx.notify();
        self.side.frame(Section::Host(None)).height
    }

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
    fn status_wraps_to_two_lines_without_changing_the_action_slots() {
        let mut side = Sidebar::default();
        let host = Host {
            id: Some(Uuid::new_v4()),
            name: "Lab".into(),
            status: String::new(),
            connecting: true,
            connected: false,
        };
        assert_eq!(notice(&host, true), "尚未连接到服务端");
        assert_eq!(side.notice_height(&host), 56.);
        side.wrapped_notices.insert(host.id);
        assert_eq!(side.notice_height(&host), 71.);
        assert_eq!(
            host_label_width(220., false) - host_label_width(220., true),
            27.
        );
    }

    #[test]
    fn reversing_a_host_keeps_the_displayed_position_and_nested_session_clock() {
        let mut side = Sidebar::default();
        let host = Section::Host(None);
        let session = Section::Session(None, Uuid::new_v4());
        let start = Instant::now();
        side.fold_at(host, true, start);
        side.fold_at(session, true, start);
        side.sample_folds(start + std::time::Duration::from_millis(63));
        let displayed = side.frame(host);
        assert!(displayed.height > 0. && displayed.height < 1.);
        let nested = side.frame(session);
        assert_eq!(
            side.group_height(session, 4, true),
            HEAD + 4. * NORMAL * nested.height
        );
        assert_eq!(side.frame(host), displayed);
        side.fold_at(host, true, start + std::time::Duration::from_millis(80));
        assert_eq!(side.frame(host), displayed);
        assert_eq!(side.frame(session), nested);
        side.sample_folds(start + std::time::Duration::from_millis(130));
        assert!(side.frame(host).height > displayed.height);
        assert!(side.frame(session).height < nested.height);
        side.sample_folds(start + std::time::Duration::from_millis(500));
        assert!(side.motion.is_empty());
        assert!(!side.closed.contains(&host));
        assert_eq!(side.frame(session), Frame::end(true));
        side.fold(host, false);
        assert_eq!(side.frame(host), Frame::end(true));
        assert!(!side.motion.contains_key(&host));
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
