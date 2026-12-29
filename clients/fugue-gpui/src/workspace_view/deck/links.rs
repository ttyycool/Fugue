//! The link menu is tied to the original address, not to a mutable row index.
use super::{inspector::Copied, markdown::Link, *};
const ROW: f32 = 25.;
const EDGE: f32 = 6.;

#[derive(Copy, Clone, PartialEq, Eq, Debug)]
enum Action {
    CopySelection,
    Preview,
    Browser,
    CopyLink,
    CopyPath,
}
impl Action {
    fn title(self, zh: bool) -> &'static str {
        match (self, zh) {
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
fn items(link: &Link) -> &'static [Action] {
    match link {
        Link::Web(_) => &[Action::Preview, Action::Browser, Action::CopyLink],
        Link::File { .. } => &[Action::Preview, Action::CopyPath],
    }
}
pub(super) fn anchor(x: f32, y: f32, width: f32, height: f32, max_x: f32, max_y: f32) -> (f32, f32) {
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
    at: gpui::Point<Pixels>,
    last: gpui::Point<Pixels>,
    selected: Option<usize>,
}
impl Menu {
    fn actions(&self) -> &'static [Action] {
        match &self.subject {
            Subject::Link(link) => items(link),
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
impl Agents {
    pub(super) fn open_link_menu(
        &mut self,
        link: Link,
        at: gpui::Point<Pixels>,
        cx: &mut Context<Self>,
    ) {
        self.show_context_menu(Subject::Link(link), at, cx);
    }
    pub(super) fn open_selection_menu(
        &mut self,
        text: String,
        at: gpui::Point<Pixels>,
        cx: &mut Context<Self>,
    ) {
        self.show_context_menu(Subject::Selection(text), at, cx);
    }
    fn show_context_menu(
        &mut self,
        subject: Subject,
        at: gpui::Point<Pixels>,
        cx: &mut Context<Self>,
    ) {
        self.link_menu = Some(Menu {
            subject,
            at,
            last: at,
            selected: None,
        });
        self.thread.timeline.release();
        self.inspector.preview.file_text.release();
        cx.notify();
    }
    pub(super) fn follow_link(&mut self, link: Link, external: bool, cx: &mut Context<Self>) {
        match link {
            Link::Web(url) if external => cx.open_url(&url),
            Link::Web(url) => self.open_web(&url, cx),
            Link::File { path, line, .. } => self.preview_link(&path, line, cx),
        }
    }
    fn run_link_action(&mut self, index: usize, cx: &mut Context<Self>) {
        let Some(menu) = self.link_menu.take() else {
            return;
        };
        cx.notify();
        let Some(action) = menu.actions().get(index) else {
            return;
        };
        let link = match menu.subject {
            Subject::Selection(text) => {
                cx.write_to_clipboard(gpui::ClipboardItem::new_string(text));
                return;
            }
            Subject::Link(link) => link,
        };
        match (action, link) {
            (Action::Preview, link) => self.follow_link(link, false, cx),
            (Action::Browser, Link::Web(url)) => cx.open_url(&url),
            (Action::CopyLink, Link::Web(url)) => {
                self.copy_preview(gpui::ClipboardItem::new_string(url), Copied::Link, cx)
            }
            (Action::CopyPath, Link::File { original, .. }) => {
                self.copy_preview(gpui::ClipboardItem::new_string(original), Copied::Path, cx)
            }
            _ => (),
        }
    }
    pub(super) fn menu_key(&mut self, e: &KeyDownEvent, cx: &mut Context<Self>) -> bool {
        let Some(menu) = &mut self.link_menu else {
            return false;
        };
        let k = &e.keystroke;
        match k.key.as_str() {
            "escape" => self.link_menu = None,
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
        cx.stop_propagation();
        cx.notify();
        true
    }
    pub(super) fn link_popup(
        &self,
        right: f32,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let menu = self.link_menu.as_ref()?;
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
        let mut layer = div()
            .id("agents-link-overlay")
            .absolute()
            .inset_0()
            .occlude()
            .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                if let Some(m) = &mut v.link_menu {
                    if m.last != e.position {
                        m.last = e.position;
                        if m.selected.take().is_some() {
                            cx.notify();
                        }
                    }
                }
            }))
            .on_scroll_wheel(cx.listener(|v, _, _, cx| {
                v.link_menu = None;
                cx.notify();
                cx.stop_propagation();
            }));
        for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
            layer = layer.on_mouse_down(
                button,
                cx.listener(|v, _, _, cx| {
                    v.link_menu = None;
                    cx.notify();
                    cx.stop_propagation();
                }),
            );
        }
        let mut panel = div()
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
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation());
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
                    .child(action.title(zh))
                    .on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                        cx.stop_propagation();
                        if let Some(m) = &mut v.link_menu {
                            if m.last != e.position {
                                m.last = e.position;
                                if m.selected != Some(index) {
                                    m.selected = Some(index);
                                    cx.notify();
                                }
                            }
                        }
                    }))
                    .on_click(cx.listener(move |v, _, _, cx| {
                        cx.stop_propagation();
                        v.run_link_action(index, cx);
                    })),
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
        let mut menu = Menu {
            subject: Subject::Link(Link::Web("https://example.org/".into())),
            at: Default::default(),
            last: Default::default(),
            selected: None,
        };
        assert_eq!(
            menu.actions(),
            [Action::Preview, Action::Browser, Action::CopyLink]
        );
        menu.step(true);
        assert_eq!(menu.selected, Some(2));
        menu.step(false);
        assert_eq!(menu.selected, Some(0));
        assert_eq!(
            items(&Link::File {
                path: "a".into(),
                line: None,
                original: "a".into()
            }),
            [Action::Preview, Action::CopyPath]
        );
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
