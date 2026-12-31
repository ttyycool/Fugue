//! The link menu is tied to the original address, not to a mutable row index.
use super::{inspector::Copied, markdown::Link, *};
use crate::terminal::remote_file::RemoteFile;
use std::path::PathBuf;

pub(super) fn context_click(e: &MouseDownEvent) -> bool {
    e.button == MouseButton::Right
        || (e.button == MouseButton::Left && e.modifiers.control && !e.modifiers.platform)
}

const ROW: f32 = 25.;
const EDGE: f32 = 6.;

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
enum Action {
    CopySelection,
    Preview,
    Browser,
    CopyLink,
    CopyPath,
    Reveal,
    Download,
}
impl Action {
    fn title(self, zh: bool) -> &'static str {
        match (self, zh) {
            (Self::Download, true) => "下载",
            (Self::Download, false) => "Download",
            (Self::Reveal, true) => "在文件资源管理器中显示",
            (Self::Reveal, false) => "Show in File Explorer",
            (Self::CopySelection, true) => "复制",
            (Self::CopySelection, false) => "Copy",
            (Self::Preview, true) => "在侧边栏打开",
            (Self::Browser, true) => "在浏览器中打开",
            (Self::CopyLink, true) => "复制链接",
            (Self::CopyPath, true) => "复制路径",
            (Self::Preview, false) => "Open in Side Panel",
            (Self::Browser, false) => "Open in Browser",
            (Self::CopyLink, false) => "Copy Link",
            (Self::CopyPath, false) => "Copy Path",
        }
    }
}
#[derive(Clone)]
enum Location {
    Local,
    Remote(RemoteFile),
    Unknown,
}

fn items(link: &Link, location: &Location) -> &'static [Action] {
    use Action::*;
    match (link, location) {
        (Link::Web(_), _) => &[Preview, Browser, CopyLink],
        (_, Location::Local) => &[Preview, CopyPath, Reveal],
        (_, Location::Remote(_)) => &[Preview, Download, CopyPath],
        (_, Location::Unknown) => &[Preview, CopyPath],
    }
}
pub(super) fn anchor(
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    max_x: f32,
    max_y: f32,
) -> (f32, f32) {
    let horizontal = if x + width + EDGE > max_x {
        x - width
    } else {
        x
    };
    let vertical = if y + height + EDGE > max_y {
        y - height
    } else {
        y
    };
    (
        horizontal.min(max_x - width - EDGE).max(EDGE),
        vertical.min(max_y - height - EDGE).max(EDGE),
    )
}
enum Subject {
    Link(Link),
    Selection(String),
}
pub(super) struct Menu {
    subject: Subject,
    location: Location,
    press: MenuPress,
    fade: menu_motion::Fade,
    search: settings_picker::Tracking,
    at: gpui::Point<Pixels>,
    last: gpui::Point<Pixels>,
    selected: Option<usize>,
}
impl Menu {
    fn new(subject: Subject, location: Location, e: &MouseDownEvent) -> Self {
        let mut fade = menu_motion::Fade::default();
        fade.transition(Instant::now());
        Self {
            subject,
            location,
            fade,
            press: MenuPress::Context(e.button, None),
            at: e.position,
            last: e.position,
            selected: None,
            search: Default::default(),
        }
    }
    pub(super) fn finish_press(&mut self, button: MouseButton) {
        self.press.finish(button);
    }
    fn keyboard(&mut self, at: Point<Pixels>) {
        self.press = MenuPress::Idle;
        self.last = at;
    }
    fn type_select(&mut self, text: &str, zh: bool) {
        let labels: Vec<_> = self.actions().iter().map(|a| a.title(zh)).collect();
        if let Some(i) = self
            .search
            .select_prefix(text, self.selected, &labels, Instant::now())
        {
            self.selected = Some(i);
        }
    }
    fn actions(&self) -> &'static [Action] {
        match &self.subject {
            Subject::Link(link) => items(link, &self.location),
            Subject::Selection(_) => &[Action::CopySelection],
        }
    }
    fn step(&mut self, up: bool) {
        let n = self.actions().len();
        self.selected = Some(match self.selected {
            None if up => n - 1,
            None => 0,
            Some(prev) if up => (prev + n - 1) % n,
            Some(prev) => (prev + 1) % n,
        });
    }
}
fn download_folder() -> Option<PathBuf> {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    if std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
        return std::env::var_os("FUGUE_GPUI_DEV_DIR").map(|d| PathBuf::from(d).join("Downloads"));
    }
    dirs::download_dir().or_else(|| dirs::home_dir().map(|h| h.join("Downloads")))
}

impl Agents {
    fn link_location(&self) -> Location {
        let Some(row) = self.current() else {
            return Location::Unknown;
        };
        if self.pending.contains(row.key) {
            return if row.key.host.is_none() {
                Location::Local
            } else {
                Location::Unknown
            };
        }
        let Some(pane) = row.pane.upgrade() else {
            return Location::Unknown;
        };
        if row.key.host.is_some() {
            return pane
                .remote_files()
                .map_or(Location::Unknown, Location::Remote);
        }
        if pane.preview_is_local().unwrap_or(false) {
            Location::Local
        } else {
            Location::Unknown
        }
    }

    pub(super) fn open_link_menu(
        &mut self,
        link: Link,
        e: &MouseDownEvent,
        cx: &mut Context<Self>,
    ) {
        let location = if matches!(link, Link::File { .. }) {
            self.link_location()
        } else {
            Location::Unknown
        };
        self.show_context_menu(Subject::Link(link), location, e, cx);
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_remote_file(
        &mut self,
        path: &str,
        cx: &mut Context<Self>,
    ) {
        let e = MouseDownEvent {
            position: gpui::point(px(340.), px(240.)),
            button: MouseButton::Right,
            ..Default::default()
        };
        self.open_link_menu(
            Link::File {
                path: path.into(),
                line: None,
                original: path.into(),
            },
            &e,
            cx,
        );
        assert_eq!(
            self.link_menu.as_ref().unwrap().actions(),
            [Action::Preview, Action::Download, Action::CopyPath]
        );
    }

    pub(super) fn open_selection_menu(
        &mut self,
        text: String,
        e: &MouseDownEvent,
        cx: &mut Context<Self>,
    ) {
        self.show_context_menu(Subject::Selection(text), Location::Unknown, e, cx);
    }

    fn show_context_menu(
        &mut self,
        subject: Subject,
        location: Location,
        e: &MouseDownEvent,
        cx: &mut Context<Self>,
    ) {
        self.closing_link_menu = None;
        self.link_menu = Some(Menu::new(subject, location, e));
        self.thread.timeline.release();
        self.thread.child.timeline.release();
        self.inspector.preview.file_text.release();
        cx.notify();
    }

    fn close_link_menu(&mut self) {
        if let Some(mut m) = self.link_menu.take() {
            m.fade.transition(Instant::now());
            self.closing_link_menu = Some(m);
        }
    }

    pub(super) fn tick_link_menu(&mut self, w: &mut Window) {
        let live = self.link_menu.is_some();
        let Some(m) = self.link_menu.as_mut().or(self.closing_link_menu.as_mut()) else {
            return;
        };
        let animated = self.motion != Motion::Off && !crate::config::reduce_motion();
        if m.fade.tick(Instant::now(), live, animated) {
            w.request_animation_frame();
        } else if !live {
            self.closing_link_menu = None;
        }
    }

    pub(super) fn download_link(
        &mut self,
        remote: RemoteFile,
        path: String,
        cx: &mut Context<Self>,
    ) {
        let zh = self.language.is_chinese();
        let name = path.rsplit(['/', '\\']).next().unwrap_or_default();
        let label = if zh {
            format!("正在下载 {name}…")
        } else {
            format!("Downloading {name}…")
        };
        self.download_notice(label.clone(), true, cx);
        use crate::terminal::remote_file::DownloadError;
        let (sender, mut progress) = tokio::sync::mpsc::unbounded_channel();
        let work = crate::remote::runtime().spawn_blocking(move || {
            let folder = download_folder().ok_or(DownloadError::Save)?;
            let mut last = Instant::now();
            remote.download(&path, &folder, |done, size| {
                if size > 0 && last.elapsed() >= Duration::from_millis(500) {
                    last = Instant::now();
                    let _ = sender.send(done.saturating_mul(100) / size);
                }
            })
        });
        cx.spawn(async move |weak, cx| {
            while let Some(percent) = progress.recv().await {
                let _ = weak.update(cx, |v, cx| {
                    v.download_notice(format!("{label} {percent}%"), true, cx)
                });
            }
            let saved = work.await;
            let _ = weak.update(cx, |v, cx| {
                let saved = saved.unwrap_or(Err(DownloadError::Read));
                if let Ok(file) = saved {
                    let name = file.file_name().unwrap_or_default().to_string_lossy();
                    let message = if zh {
                        format!("已下载到「下载」：{name}")
                    } else {
                        format!("Saved {name} to Downloads")
                    };
                    v.download_notice(message, false, cx);
                } else if let Err(error) = saved {
                    let message = match (error, zh) {
                        (DownloadError::Disconnected, true) => "未连接到远端主机，无法下载",
                        (DownloadError::Disconnected, false) => {
                            "Cannot download while disconnected from the remote host."
                        }
                        (DownloadError::OldServer, true) => {
                            "下载失败：远端的 Fugue Server 版本较旧，需要更新"
                        }
                        (DownloadError::OldServer, false) => {
                            "Update Fugue Server on the remote host to download this file."
                        }
                        (DownloadError::Read, true) => "下载失败：无法读取远端文件",
                        (DownloadError::Read, false) => {
                            "Download failed. Cannot read the remote file."
                        }
                        (DownloadError::Save, true) => "下载失败：无法将文件保存到「下载」文件夹",
                        (DownloadError::Save, false) => {
                            "Download failed. Cannot save the file to Downloads."
                        }
                    };
                    v.download_failed(message, cx);
                }
            });
        })
        .detach();
    }

    /// A web link of the conversation on screen, in the browser or the side panel. A remote host's own
    /// page opens through it (`remote_links`).
    fn open_web_link(&mut self, url: String, external: bool, cx: &mut Context<Self>) {
        let show = move |v: &mut Self, url: &str, cx: &mut Context<Self>| {
            if external {
                cx.open_url(url)
            } else {
                v.open_web(url, cx)
            }
        };
        let key = self.current().map(|row| row.key);
        let server = self.owner.upgrade().and_then(|owner| {
            let host = key.and_then(|key| key.host);
            crate::remote_links::server_for(host, owner.read(cx).local_server.as_ref())
        });
        let Some((host, local)) = server else {
            return show(self, &url, cx);
        };
        cx.spawn(async move |weak, cx| {
            let url = crate::remote_links::reachable(url, host, local).await;
            let _ = weak.update(cx, |v, cx| {
                // The side panel is the conversation's on screen: not another one's by now.
                if external || v.current().map(|row| row.key) == key {
                    show(v, &url, cx);
                }
            });
        })
        .detach();
    }

    pub(super) fn follow_link(&mut self, link: Link, external: bool, cx: &mut Context<Self>) {
        match link {
            Link::Web(url) => self.open_web_link(url, external, cx),
            Link::File { path, line, .. } => self.preview_link(&path, line, cx),
        }
    }
    fn run_link_action(&mut self, index: usize, cx: &mut Context<Self>) {
        let Some(menu) = &mut self.link_menu else {
            return;
        };
        let Some(&action) = menu.actions().get(index) else {
            return;
        };
        let subject = match &mut menu.subject {
            Subject::Selection(text) => Subject::Selection(std::mem::take(text)),
            Subject::Link(link) => Subject::Link(link.clone()),
        };
        let location = menu.location.clone();
        self.close_link_menu();
        cx.notify();
        let link = match subject {
            Subject::Selection(text) => {
                cx.write_to_clipboard(gpui::ClipboardItem::new_string(text));
                return;
            }
            Subject::Link(link) => link,
        };
        match (action, link) {
            (Action::Preview, link) => self.follow_link(link, false, cx),
            (Action::Browser, link @ Link::Web(_)) => self.follow_link(link, true, cx),
            (Action::CopyLink, Link::Web(url)) => {
                self.copy_preview(gpui::ClipboardItem::new_string(url), Copied::Link, cx)
            }
            (Action::CopyPath, Link::File { original, .. }) => {
                self.copy_preview(gpui::ClipboardItem::new_string(original), Copied::Path, cx)
            }
            (Action::Reveal, Link::File { path, .. })
                if matches!(self.link_location(), Location::Local) =>
            {
                self.reveal_link(path, cx);
            }
            (Action::Download, Link::File { path, .. }) => {
                if let Location::Remote(remote) = location {
                    self.download_link(remote, path, cx);
                }
            }
            _ => (),
        }
    }

    fn release_link(&mut self, index: usize, e: &MouseUpEvent, cx: &mut Context<Self>) {
        let Some(m) = &mut self.link_menu else { return };
        if m.press.release(e.button, e.position, m.at) {
            self.run_link_action(index, cx);
            cx.stop_propagation();
        }
    }

    pub(super) fn link_menu_text(
        &mut self,
        text: &str,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(m) = &mut self.link_menu else {
            return false;
        };
        m.keyboard(w.mouse_position());
        m.type_select(text, self.language.is_chinese());
        cx.notify();
        true
    }

    pub(super) fn menu_key(
        &mut self,
        e: &KeyDownEvent,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(menu) = &mut self.link_menu else {
            return false;
        };
        let k = &e.keystroke;
        cx.stop_propagation();
        let text = k.key_char.as_deref().unwrap_or(&k.key);
        if !k.modifiers.control
            && !k.modifiers.platform
            && !k.modifiers.alt
            && k.key != "space"
            && text.chars().count() == 1
            && !text.chars().any(char::is_control)
        {
            return self.link_menu_text(text, w, cx);
        }
        menu.keyboard(w.mouse_position());
        menu.search = Default::default();
        match k.key.as_str() {
            "escape" => self.close_link_menu(),
            "c" if k.modifiers.control && matches!(menu.subject, Subject::Selection(_)) => {
                self.run_link_action(0, cx)
            }
            "up" | "down" => menu.step(k.key == "up"),
            "home" => menu.selected = Some(0),
            "end" => menu.selected = Some(menu.actions().len() - 1),
            "enter" | "space" if !e.is_held => {
                if let Some(index) = menu.selected {
                    self.run_link_action(index, cx);
                }
            }
            _ => (),
        }
        cx.notify();
        true
    }
    pub(super) fn link_popup(
        &self,
        right: f32,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let live = self.link_menu.is_some();
        let menu = self
            .link_menu
            .as_ref()
            .or(self.closing_link_menu.as_ref())?;
        let actions = menu.actions();
        let t = self.theme;
        let zh = self.language.is_chinese();
        let width = if zh { 172. } else { 202. };
        let viewport = w.viewport_size();
        // Windowed WebView2 draws above GPUI, so a conversation menu must
        // stay on the conversation side of an open native surface.
        let max_x = f32::from(viewport.width)
            - if self.inspector.web_active() {
                right
            } else {
                0.
            };
        let (left, top) = anchor(
            f32::from(menu.at.x),
            f32::from(menu.at.y),
            width,
            ROW * actions.len() as f32 + 10.,
            max_x,
            viewport.height.into(),
        );
        let mut layer = div().id("agents-link-overlay").absolute().inset_0();
        if live {
            layer = layer
                .occlude()
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if let Some(m) = &mut v.link_menu {
                        if m.last != e.position {
                            m.last = e.position;
                            m.search = Default::default();
                            if m.selected.take().is_some() {
                                cx.notify();
                            }
                        }
                    }
                }))
                .on_scroll_wheel(cx.listener(|v, _, _, cx| {
                    v.close_link_menu();
                    cx.notify();
                    cx.stop_propagation();
                }));
            for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
                layer = layer.on_mouse_down(
                    button,
                    cx.listener(|v, _, _, cx| {
                        v.close_link_menu();
                        cx.notify();
                        cx.stop_propagation();
                    }),
                );
            }
        }
        let mut panel = div()
            .opacity(menu.fade.alpha)
            .id("agents-link-actions")
            .absolute()
            .top(px(top))
            .left(px(left))
            .w(px(width))
            .rounded(px(11.))
            .bg(t.palette_surface())
            .shadow(t.palette_shadow())
            .border_1()
            .border_color(t.border_alpha(0.55))
            .p(px(4.))
            .text_size(px(13.))
            .when(live, |s| {
                s.on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            });
        for (index, action) in actions.iter().copied().enumerate() {
            let active = menu.selected == Some(index);
            let ink = if active {
                t.accent_on_solid
            } else {
                t.foreground
            };
            let icon = match action {
                Action::Preview => {
                    crate::chrome::toolbar::sized_glyph("tabs-right", ink, false, 16.)
                        .into_any_element()
                }
                Action::Browser => {
                    crate::chrome::pane_symbol("browser-compass", ink).into_any_element()
                }
                Action::Reveal => tab_menu::icon("folder", ink).unwrap(),
                Action::Download => tab_menu::icon("download", ink).unwrap(),
                _ => about::copy_symbol(false, ink).into_any_element(),
            };
            panel = panel.child(
                div()
                    .id(("agents-link-action", index))
                    .h(px(ROW))
                    .rounded(px(6.))
                    .px(px(7.))
                    .flex()
                    .items_center()
                    .gap(px(7.))
                    .text_color(ink)
                    .when(active, |b| b.bg(t.accent_solid))
                    .child(
                        div()
                            .w(px(18.))
                            .flex()
                            .justify_center()
                            .items_center()
                            .child(icon),
                    )
                    .child(div().flex_1().child(action.title(zh)))
                    .when(action == Action::CopySelection, |s| {
                        s.child(
                            div()
                                .text_size(px(12.))
                                .when(!active, |d| d.text_color(t.secondary))
                                .child("Ctrl+C"),
                        )
                    })
                    .when(live, |s| {
                        s.on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                            cx.stop_propagation();
                            if let Some(m) = &mut v.link_menu {
                                if m.last != e.position {
                                    m.last = e.position;
                                    m.search = Default::default();
                                    if m.selected != Some(index) {
                                        m.selected = Some(index);
                                        cx.notify();
                                    }
                                }
                            }
                        }))
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|v, _, _, cx| {
                                if let Some(m) = &mut v.link_menu {
                                    m.press = MenuPress::Primary;
                                    m.search = Default::default();
                                }
                                cx.stop_propagation();
                            }),
                        )
                        .on_mouse_up(
                            MouseButton::Left,
                            cx.listener(move |v, e, _, cx| v.release_link(index, e, cx)),
                        )
                        .on_mouse_up(
                            MouseButton::Right,
                            cx.listener(move |v, e, _, cx| v.release_link(index, e, cx)),
                        )
                    }),
            );
        }
        Some(layer.child(panel).into_any_element())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn address_and_path_menus_keep_mac_order_and_wrap() {
        let event = MouseDownEvent {
            button: MouseButton::Right,
            ..Default::default()
        };
        let mut menu = Menu::new(
            Subject::Link(Link::Web("https://example.org/".into())),
            Location::Unknown,
            &event,
        );
        assert_eq!(
            menu.actions(),
            [Action::Preview, Action::Browser, Action::CopyLink]
        );
        menu.step(true);
        assert_eq!(menu.selected, Some(2));
        menu.step(false);
        assert_eq!(menu.selected, Some(0));
        assert_eq!(
            items(
                &Link::File {
                    path: "a".into(),
                    line: None,
                    original: "a".into()
                },
                &Location::Unknown
            ),
            [Action::Preview, Action::CopyPath]
        );
    }
    #[test]
    fn local_file_menu_search_and_keyboard_cancel_the_opening_drag() {
        let mut e = MouseDownEvent {
            button: MouseButton::Left,
            ..Default::default()
        };
        assert!(!context_click(&e));
        e.modifiers.control = true;
        assert!(context_click(&e));
        let file = Link::File {
            path: "a".into(),
            line: Some(3),
            original: "a:3".into(),
        };
        let mut menu = Menu::new(Subject::Link(file), Location::Local, &e);
        assert_eq!(
            menu.actions(),
            [Action::Preview, Action::CopyPath, Action::Reveal]
        );
        menu.keyboard(e.position);
        menu.type_select("在文件", true);
        assert_eq!(menu.selected, Some(2));
        assert!(menu.press == MenuPress::Idle);
        e.modifiers.platform = true;
        assert!(!context_click(&e));
    }
    #[test]
    fn link_menu_flips_at_the_window_and_browser_edges() {
        assert_eq!(anchor(330., 104., 202., 85., 900., 700.), (330., 104.));
        assert_eq!(
            anchor(899., 675., 202., 85., 900., 700.),
            (900. - EDGE - 202., 590.)
        );
        assert_eq!(anchor(1., 0., 172., 60., 960., 620.), (6., 6.));
    }
}
