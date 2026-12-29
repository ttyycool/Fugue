//! Draft tab layout and host-scoped folder menu. Only server-provided
//! paths are offered on a remote host, even when it runs Windows.
use super::*;
mod sheet;
pub(super) use sheet::check_directory;
type Anchor = std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>;
#[derive(Default)]
pub(super) struct Folders {
    anchors: [Anchor; 3],
    menu: Option<Menu>,
    recent: std::collections::HashMap<Uuid, (Instant, Vec<String>)>,
    query: Option<String>,
    completions: Vec<String>,
    highlighted: Option<usize>,
    scroll: ScrollHandle,
    problem: Option<sheet::Problem>,
    retry: bool,
    creating: Option<Uuid>,
    generation: u64,
    opened: Option<Instant>,
}
impl Agents {
    // The host and recent-path menus are popovers. Only editing a path
    // or resolving a path error presents a sheet over the parent window.
    pub(in crate::workspace_view::deck) fn folder_sheet_visible(&self) -> bool {
        (self.pending.edit.is_some() || self.pending.folders.problem.is_some())
            && self.pending_tab().is_some()
    }

    #[cfg(windows)]
    pub(in crate::workspace_view::deck) fn folder_drop_blocked(&self) -> bool {
        self.folder_sheet_visible() || self.pending.folders.menu.is_some()
    }
}

impl Folders {
    pub(super) fn close(&mut self) {
        self.menu = None;
        self.query = None;
        self.completions.clear();
        self.highlighted = None;
        self.scroll = ScrollHandle::default();
        self.problem = None;
        self.opened = None;
        self.retry = false;
        self.creating = None;
        self.generation = self.generation.wrapping_add(1);
    }
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum Source {
    Head,
    Path,
    Host,
}
struct Menu {
    source: Source,
    rows: Vec<Choice>,
    index: usize,
    scroll: ScrollHandle,
}
#[derive(Clone)]
enum Choice {
    Folder(String),
    Browse,
    Host(Option<Uuid>, String),
}

pub(super) fn home(host: Option<Uuid>) -> Option<String> {
    if host.is_some() {
        return None;
    }
    std::env::var("USERPROFILE")
        .ok()
        .filter(|s| !s.trim().is_empty())
}
fn win(s: &str) -> bool {
    s.starts_with(r"\\") || s.as_bytes().get(1) == Some(&b':')
}
fn normalized(s: &str) -> String {
    if win(s) {
        s.replace('\\', "/").trim_end_matches('/').to_lowercase()
    } else if s == "/" {
        "/".into()
    } else {
        s.trim_end_matches('/').into()
    }
}
fn leaf(s: &str) -> &str {
    let tail = if win(s) {
        let tail = s.trim_end_matches(['/', '\\']);
        if tail.len() == 2 {
            return s;
        }
        tail.rsplit(['/', '\\']).next()
    } else {
        s.trim_end_matches('/').rsplit('/').next()
    };
    tail.filter(|t| !t.is_empty())
        .unwrap_or(if s.is_empty() { "~" } else { s })
}
fn folders<'a>(
    host: Option<Uuid>,
    current: &'a str,
    include: bool,
    paths: impl Iterator<Item = (Option<Uuid>, &'a str)>,
) -> Vec<String> {
    let mut seen = HashSet::new();
    if !include {
        seen.insert(normalized(current));
    }
    std::iter::once((host, current))
        .chain(paths)
        .filter(|(id, path)| {
            *id == host
                && !path.trim().is_empty()
                && !path.chars().any(char::is_control)
                && seen.insert(normalized(path))
        })
        .take(if host.is_some() { 12 } else { 10 })
        .map(|(_, p)| p.to_owned())
        .collect()
}
fn gap(view: f32, card: f32, remote: bool) -> f32 {
    // The header occupies 44px. The headline is 34px, its gap 18px,
    // the context strip 26px, and the composer has 10px bottom padding.
    10. + ((view - 44. - card - 52. - 26. - 10. - if remote { 24. } else { 0. }) / 2.).max(0.)
}
impl Tab {
    pub(in crate::workspace_view::deck) fn short_path(&self, path: &str) -> String {
        if path.is_empty() {
            return "~".into();
        }
        if let Some(client) = self.client.upgrade() {
            let shown = client.homes.display(path);
            if shown != path {
                return shown;
            }
        }
        if let Some(root) = home(self.row.key.host) {
            return path_catalog::abbreviated(
                std::path::Path::new(path),
                std::path::Path::new(&root),
            );
        }
        path.to_owned()
    }
    fn hosts(&self, cx: &App, zh: bool) -> Vec<Choice> {
        let mut hosts = Vec::new();
        let Ok(view) = self.row.window.read(cx) else {
            return hosts;
        };
        if view.local_server.as_ref().is_some_and(|c| c.is_connected())
            || self.row.key.host.is_none()
        {
            hosts.push(Choice::Host(
                None,
                if zh {
                    "本机 Windows"
                } else {
                    "Local Windows"
                }
                .into(),
            ));
        }
        let mut seen = HashSet::new();
        for h in &view.remote_hosts {
            let id = h.record.id;
            if h.client
                .as_ref()
                .is_some_and(|c| c.host_id == Some(id) && c.is_connected())
                && seen.insert(id)
            {
                hosts.push(Choice::Host(Some(id), h.record.label.clone()));
            }
        }
        for s in &view.sessions {
            if let Some(id) = s.remote_host_id.filter(|id| {
                s.client
                    .as_ref()
                    .is_some_and(|c| c.is_connected() && c.host_id == Some(*id))
                    && seen.insert(*id)
            }) {
                hosts.push(Choice::Host(
                    Some(id),
                    s.remote_host_name.clone().unwrap_or_else(|| id.to_string()),
                ));
            }
        }
        hosts
    }
}
impl Agents {
    pub(in crate::workspace_view::deck) fn draft_bottom(&self, view: f32, card: f32) -> f32 {
        if self.pending_tab().is_some_and(Tab::busy) {
            10.
        } else {
            gap(view, card, self.selection.is_some_and(|k| k.host.is_some()))
        }
    }
    fn folder_button(
        &self,
        source: Source,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let anchor = self.pending.folders.anchors[source as usize].clone();
        div()
            .id(("draft-folder", source as usize))
            .relative()
            .flex()
            .items_center()
            .gap(px(6.))
            .min_w_0()
            .rounded(px(5.))
            .cursor_pointer()
            .hover(move |s| s.bg(p.hover))
            .child(
                gpui::canvas(|_, _, _| (), move |b, _, _, _| anchor.set(Some(b)))
                    .absolute()
                    .inset_0(),
            )
            .on_click(cx.listener(move |v, _, w, cx| {
                v.focus.focus(w);
                v.open_folders(source, cx)
            }))
    }
    pub(in crate::workspace_view::deck) fn draft_headline(
        &self,
        t: &Tab,
        width: f32,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let remote = t.row.key.host.is_some();
        let size = if zh { 26. } else { (width / 26.).min(26.) };
        let folder = self
            .folder_button(Source::Head, p, cx)
            .max_w(px(
                (width - if zh { 246. } else { size * 14.8 + 40. }).max(96.)
            ))
            .font_weight(FontWeight::MEDIUM)
            .child(
                div()
                    .min_w_0()
                    .truncate()
                    .child(leaf(&t.row.directory).to_string()),
            )
            .child(
                div()
                    .flex_shrink_0()
                    .text_color(p.tertiary())
                    .child(crate::chrome::chevron("down", 14.)),
            );
        div()
            .flex()
            .flex_col()
            .items_center()
            .gap(px(8.))
            .mb(px(18.))
            .w(px(width))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .gap(px(8.))
                    .text_size(px(size))
                    .line_height(px(34.))
                    .h(px(34.))
                    .text_color(p.ink)
                    .font_weight(FontWeight::NORMAL)
                    .child(if zh {
                        "要在"
                    } else {
                        "What would you like to do in"
                    })
                    .child(folder)
                    .child(if zh { "里做些什么？" } else { "?" }),
            )
            .when(remote, |s| {
                s.child(
                    div()
                        .flex()
                        .items_center()
                        .h(px(16.))
                        .gap(px(6.))
                        .text_color(p.tertiary())
                        .text_size(px(12.))
                        .child(crate::chrome::pane_symbol("globe", p.tertiary()))
                        .child(t.host_name.clone().unwrap_or_default()),
                )
            })
            .into_any_element()
    }
    pub(in crate::workspace_view::deck) fn draft_footer(
        &self,
        t: &Tab,
        width: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let mut footer = inspector::context::strip(width, p);
        let multi = t.hosts(cx, zh).len() > 1;
        if multi || self.show_host_label(cx) {
            let remote = t.row.key.host.is_some();
            let label = t.host_name.clone().unwrap_or_else(|| {
                if zh {
                    "本机 Windows"
                } else {
                    "Local Windows"
                }
                .into()
            });
            let host = inspector::context::host_label(
                remote,
                label,
                width * 0.28,
                if multi { p.muted } else { p.tertiary() },
            );
            footer = if multi {
                footer.child(
                    self.folder_button(Source::Host, p, cx)
                        .child(host)
                        .child(crate::chrome::chevron("down", 9.)),
                )
            } else {
                footer.child(host)
            };
        }
        let limit = width * 0.59;
        let path = inspector::context::path_label(w, &t.short_path(&t.row.directory), limit - 42.);
        let theme = self.theme;
        footer
            .child(
                self.folder_button(Source::Path, p, cx)
                    .max_w(px(limit))
                    .text_color(p.muted)
                    .child(path_browser::icon(true, p.muted))
                    .child(
                        div()
                            .min_w_0()
                            .truncate()
                            .font_family("Consolas")
                            .child(path),
                    )
                    .child(crate::chrome::chevron("down", 9.))
                    .when(
                        self.pending.edit.is_none()
                            && self.pending.folders.menu.is_none()
                            && self.pending.folders.problem.is_none(),
                        |button| {
                            button.tooltip(move |_, cx| {
                                update_notice::detail(
                                    if zh {
                                        "选择新对话的工作目录"
                                    } else {
                                        "Choose the working folder for the new conversation"
                                    },
                                    theme,
                                    cx,
                                )
                            })
                        },
                    ),
            )
            .child(div().flex_1())
            .child(self.draft_status(t, p, cx))
            .into_any_element()
    }
    fn folder_rows(&self, source: Source, cx: &App) -> Vec<Choice> {
        let Some(t) = self.pending_tab() else {
            return vec![];
        };
        if source == Source::Host {
            return t.hosts(cx, self.language.is_chinese());
        }
        let host = t.row.key.host;
        let local = home(host);
        let recent = host.and_then(|id| self.pending.folders.recent.get(&id));
        // Sidebar rows shorten home directories for display. Launch with
        // the host's actual cwd, retaining the full path for comparison.
        let open: Vec<_> = self
            .rows
            .iter()
            .filter(|r| r.key.host == host)
            .filter_map(|r| {
                if let Some(pane) = r.pane.upgrade() {
                    pane.cwd.lock().ok().map(|cwd| cwd.clone())
                } else {
                    Some(r.directory.clone())
                }
            })
            .collect();
        let paths = open
            .iter()
            .map(|s| (host, s.as_str()))
            .chain(
                recent
                    .into_iter()
                    .flat_map(|(_, dirs)| dirs.iter().map(|s| (host, s.as_str()))),
            )
            .chain(local.as_deref().map(|s| (None, s)));
        folders(host, &t.row.directory, source == Source::Path, paths)
            .into_iter()
            .map(Choice::Folder)
            .chain([Choice::Browse])
            .collect()
    }
    fn open_folders(&mut self, source: Source, cx: &mut Context<Self>) {
        let Some(t) = self.pending_tab().filter(|t| !t.busy()) else {
            return;
        };
        let key = t.row.key;
        let client = t.target();
        let rows = self.folder_rows(source, cx);
        if rows.is_empty() {
            return;
        }
        self.pending.cancel_check();
        self.composer.blur();
        self.pending.folders.menu = Some(Menu {
            source,
            rows,
            index: 0,
            scroll: ScrollHandle::default(),
        });
        cx.notify();
        if source != Source::Host {
            self.fetch_recent(key, client, false, cx);
        }
    }
    fn fetch_recent(
        &mut self,
        key: Key,
        client: Option<Arc<FugueClient>>,
        use_default: bool,
        cx: &mut Context<Self>,
    ) {
        let (Some(id), Some(client)) = (key.host, client) else {
            return;
        };
        if self
            .pending
            .folders
            .recent
            .get(&id)
            .is_some_and(|(at, _)| at.elapsed() < Duration::from_secs(15))
        {
            return;
        }
        if !client.supports_host_folders() {
            return;
        }
        let connection = Arc::downgrade(&client);
        let epoch = self.pending.folders.generation;
        let worker = crate::remote::runtime().spawn(async move {
            client
                .call_rpc_async("fs.recent_dirs", json!({"limit":20}))
                .await
                .ok()
        });
        cx.spawn(async move |weak, cx| {
            let Some(data) = worker.await.ok().flatten() else {
                return;
            };
            let Some(dirs) = data["dirs"].as_array() else {
                return;
            };
            let rows: Vec<String> = dirs
                .iter()
                .filter_map(|d| d["path"].as_str().map(str::to_owned))
                .collect();
            let _ = weak.update(cx, |v, cx| {
                if !v
                    .pending
                    .tab(key)
                    .is_some_and(|t| t.client.ptr_eq(&connection) && t.target().is_some())
                {
                    return;
                }
                if use_default
                    && epoch == v.pending.folders.generation
                    && v.selection == Some(key)
                    && v.pending.edit.is_none()
                    && v.pending.folders.problem.is_none()
                {
                    if let Some(path) = rows.first() {
                        if let Some(t) = v
                            .pending
                            .tab_mut(key)
                            .filter(|t| !t.busy() && t.row.directory == "~")
                        {
                            t.row.directory = path.clone();
                            v.sync(cx);
                        }
                    }
                }
                v.pending.folders.recent.insert(id, (Instant::now(), rows));
                cx.notify();
                if let Some(source) = v
                    .pending
                    .folders
                    .menu
                    .as_ref()
                    .map(|m| m.source)
                    .filter(|s| *s != Source::Host && v.selection == Some(key))
                {
                    let choices = v.folder_rows(source, cx);
                    if let Some(m) = v.pending.folders.menu.as_mut() {
                        m.index = m.index.min(choices.len().saturating_sub(1));
                        m.rows = choices;
                    }
                    cx.notify();
                }
            });
        })
        .detach();
    }

    pub(super) fn close_folders(&mut self, cx: &mut Context<Self>) {
        self.pending.end_edit();
        self.composer.focused = true;
        cx.notify();
    }
    fn change_host(&mut self, host: Option<Uuid>, label: String, cx: &mut Context<Self>) {
        let Some(old) = self.selection.filter(|key| key.host != host) else {
            return;
        };
        let recent = host.and_then(|id| self.pending.folders.recent.get(&id)?.1.first().cloned());
        let group = self.next_session_name(host, cx);
        let Some(t) = self
            .pending
            .tab_mut(old)
            .filter(|t| matches!(t.status, Status::Ready | Status::Failed))
        else {
            return;
        };
        let Ok(view) = t.row.window.read(cx) else {
            return;
        };
        let session = view.sessions.iter().find(|s| {
            s.remote_host_id == host
                && s.client
                    .as_ref()
                    .is_some_and(|c| c.is_connected() && c.host_id == host)
        });
        let Some(client) = session
            .and_then(|s| s.client.as_ref())
            .or_else(|| {
                view.remote_hosts
                    .iter()
                    .find(|h| Some(h.record.id) == host)?
                    .client
                    .as_ref()
                    .filter(|c| c.is_connected() && c.host_id == host)
            })
            .or_else(|| {
                view.local_server
                    .as_ref()
                    .filter(|c| c.host_id == host && c.is_connected())
            })
        else {
            return;
        };
        // New identity isolates the draft from late catalog and folder replies.
        let key = Key {
            host,
            pane: Uuid::new_v4(),
        };
        t.row.key = key;
        t.row.tab = key.pane;
        t.row.session = Uuid::new_v4();
        t.row.group = group;
        t.row.directory = session
            .map(|s| s.cwd.clone())
            .filter(|s| !s.is_empty())
            .or_else(|| home(host))
            .or(recent)
            .unwrap_or_else(|| "~".to_string());
        t.client = Arc::downgrade(client);
        t.host_name = host.map(|_| label);
        t.session = None;
        t.catalog = Catalog::Loading;
        t.status = Status::Ready;
        t.options = Default::default();
        self.composer.move_pending(old, key);
        self.selection = Some(key);
        self.sync(cx);
        self.show_selection(cx);
        self.composer.focused = true;
        self.load_presets(key, cx);
        self.fetch_recent(key, self.pending_tab().and_then(Tab::target), true, cx);
    }
    fn choose_folder(&mut self, choice: Choice, cx: &mut Context<Self>) {
        self.close_folders(cx);
        match choice {
            Choice::Browse => self.edit_directory(cx),
            Choice::Host(id, name) => self.change_host(id, name, cx),
            Choice::Folder(path) => {
                if let Some(t) = self
                    .selection
                    .and_then(|key| self.pending.tab_mut(key))
                    .filter(|t| !t.busy())
                {
                    t.row.directory = path;
                    self.sync(cx);
                }
            }
        }
    }
    pub(super) fn folder_key(&mut self, e: &KeyDownEvent, cx: &mut Context<Self>) -> bool {
        let Some(menu) = self.pending.folders.menu.as_mut() else {
            if self.pending.folders.problem.is_some() {
                return self.problem_key(e, cx);
            }
            return false;
        };
        let len = menu.rows.len();
        match e.keystroke.key.as_str() {
            "up" | "down" => {
                let delta = if e.keystroke.key == "up" { len - 1 } else { 1 };
                menu.index = (menu.index + delta) % len;
                menu.scroll.scroll_to_item(menu.index);
            }
            "escape" => self.close_folders(cx),
            "enter" if !e.is_held => {
                let choice = menu.rows[menu.index].clone();
                self.choose_folder(choice, cx);
            }
            _ => {}
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
    pub(in crate::workspace_view::deck) fn folder_overlay(
        &mut self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        if self.folder_sheet_visible() {
            return self.folder_sheet(p, w, cx);
        }
        let state = &self.pending.folders;
        let menu = state.menu.as_ref()?;
        let (source, rows, index, scroll) = (
            menu.source,
            menu.rows.clone(),
            menu.index,
            menu.scroll.clone(),
        );
        let t = self.pending_tab()?;
        let a = state.anchors[source as usize].get()?;
        let zh = self.language.is_chinese();
        let remote = t.row.key.host.is_some();
        let heading = source != Source::Host && rows.len() > 1;
        let width = if source == Source::Host { 228. } else { 340. };
        let h = 12. + 28. * rows.len().min(9) as f32 + if heading { 24. } else { 0. };
        let x = f32::from(a.left()).clamp(
            8.,
            (f32::from(w.viewport_size().width) - width - 8.).max(8.),
        );
        let bottom = f32::from(a.bottom()) + 5.;
        let limit = f32::from(w.viewport_size().height) - h - 8.;
        let y = if bottom <= limit {
            bottom
        } else {
            (f32::from(a.top()) - h - 5.).clamp(8., limit.max(8.))
        };
        let mut list = div()
            .id("draft-folders")
            .overflow_y_scroll()
            .track_scroll(&scroll)
            .max_h(px(252.))
            .flex()
            .flex_col();
        for (i, choice) in rows.into_iter().enumerate() {
            let (label, checked) = match &choice {
                Choice::Folder(s) => (
                    t.short_path(s),
                    normalized(s) == normalized(&t.row.directory),
                ),
                Choice::Browse => (
                    match (remote, zh) {
                        (true, true) => "输入路径…",
                        (true, false) => "Enter Path…",
                        (false, true) => "选择文件夹…",
                        (false, false) => "Choose Folder…",
                    }
                    .to_string(),
                    false,
                ),
                Choice::Host(id, label) => (label.clone(), *id == t.row.key.host),
            };
            list = list.child(
                div()
                    .id(("draft-folder-choice", i))
                    .h(px(28.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .px(px(6.))
                    .rounded(px(5.))
                    .gap(px(6.))
                    .when(heading && matches!(&choice, Choice::Browse), |s| {
                        s.border_t_1().border_color(p.ink.opacity(0.08))
                    })
                    .when(index == i, |s| s.bg(p.selected))
                    .hover(move |s| s.bg(p.hover))
                    .child(
                        div()
                            .w(px(14.))
                            .text_color(p.accent())
                            .when(checked, |s| s.child("✓"))
                            .when(!checked && matches!(choice, Choice::Folder(_)), |s| {
                                s.child(path_browser::icon(true, p.muted))
                            })
                            .when(!checked, |s| match &choice {
                                Choice::Host(host, _) => {
                                    s.child(inspector::context::host_icon(host.is_some(), p.muted))
                                }
                                _ => s,
                            }),
                    )
                    .child(div().min_w_0().truncate().child(label))
                    .on_click(cx.listener(move |v, _, _, cx| v.choose_folder(choice.clone(), cx))),
            );
        }
        let mut panel = div()
            .id("draft-folder-panel")
            .absolute()
            .left(px(x))
            .top(px(y))
            .w(px(width))
            .p(px(5.))
            .bg(p.card())
            .rounded(px(10.))
            .border_1()
            .border_color(p.ink.opacity(0.12))
            .shadow_lg()
            .text_color(p.ink)
            .text_size(px(12.5))
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation());
        if heading {
            panel = panel.child(
                div()
                    .px(px(9.))
                    .h(px(24.))
                    .text_size(px(11.))
                    .text_color(p.muted)
                    .child(if zh {
                        "最近的文件夹"
                    } else {
                        "Recent Folders"
                    }),
            );
        }
        Some(
            div()
                .id("draft-folder-dismiss")
                .absolute()
                .inset_0()
                .occlude()
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, _, _, cx| {
                        v.close_folders(cx);
                        cx.stop_propagation();
                    }),
                )
                .on_mouse_down(
                    MouseButton::Right,
                    cx.listener(|v, _, _, cx| {
                        v.close_folders(cx);
                        cx.stop_propagation();
                    }),
                )
                .child(panel.child(list))
                .into_any_element(),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn sample_host_button(&self) -> Option<(f32, f32)> {
        let point = self.pending.folders.anchors[Source::Host as usize]
            .get()?
            .center();
        Some((point.x.into(), point.y.into()))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn sample_folders(
        &self,
        path: bool,
    ) -> Option<(f32, f32, String, usize)> {
        let a = self.pending.folders.anchors[path as usize].get()?.center();
        Some((
            a.x.into(),
            a.y.into(),
            self.pending_tab()?.row.directory.clone(),
            self.pending
                .folders
                .menu
                .as_ref()
                .map_or(0, |m| m.rows.len()),
        ))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn directory_labels_preserve_roots_and_remote_spelling() {
        assert_eq!(leaf(r"C:\"), r"C:\");
        assert_eq!(leaf(r"D:\Work\目录\"), "目录");
        assert_eq!(leaf("/"), "/");
        assert_eq!(leaf("/src/a\\b/"), "a\\b");
        assert_eq!(leaf(""), "~");
    }
    #[test]
    fn folders_never_mix_hosts_or_duplicate_windows_paths() {
        let a = Some(Uuid::new_v4());
        let b = Some(Uuid::new_v4());
        let rows = [
            (a, "/src"),
            (b, "/private"),
            (None, "C:/local"),
            (a, "/Src"),
            (a, "D:/repo/"),
            (a, r"d:\Repo"),
        ];
        assert_eq!(
            folders(a, "/src", false, rows.into_iter()),
            ["/Src", "D:/repo/"]
        );
        assert_eq!(
            folders(None, "c:/LOCAL", true, rows.into_iter()),
            ["c:/LOCAL"]
        );
        assert_eq!(home(a), None);
    }
    #[test]
    fn added_lines_and_remote_label_keep_the_column_centered() {
        assert_eq!(gap(860., 112., false), 318.);
        assert_eq!(gap(860., 132., true), 296.);
        assert_eq!(gap(620., 560., true), 10.);
    }
}
