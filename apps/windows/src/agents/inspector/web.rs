//! Conversation-owned browser previews. Switching to Files or Changes
//! hides the native surface without losing history in the page.
use super::*;
use std::rc::Rc;
use url::Url;

#[cfg(windows)]
mod control;
#[cfg(windows)]
mod native;
mod navigation;
#[cfg(windows)]
mod remote;
#[cfg(windows)]
pub(super) use remote::renders_page;
#[cfg(windows)]
mod pipe;
mod tabs;
#[cfg(windows)]
pub(super) use control::Control;
use navigation::{Failure, Load};
#[cfg(any(windows, test))]
fn accelerator(key: u32, shift: bool) -> Option<&'static str> {
    Some(match key {
        0xbc if !shift => ",",
        0xdb if !shift => "[",
        0xdd if !shift => "]",
        0x31..=0x39 if !shift => {
            ["1", "2", "3", "4", "5", "6", "7", "8", "9"][(key - 0x31) as usize]
        }
        0x4c if !shift => "l",
        0x44 if !shift => "d",
        0x4b => "k",
        0x54 => "t",
        0x4e => "n",
        _ => return None,
    })
}
#[cfg(windows)]
use native::Native;
#[cfg(not(windows))]
#[derive(Default)]
struct Native {
    status: std::cell::RefCell<Status>,
}
#[cfg(not(windows))]
impl Native {
    fn hide(&self) {}
    fn command(&self, _: Action) {}
}

#[derive(Default, Clone)]
struct Status {
    url: String,
    title: String,
    failure: Option<Failure>,
    back: bool,
    forward: bool,
    load: Load,
}
enum Action {
    Go(String),
    Back,
    Next,
    Reload,
    Stop,
}

fn web_url(raw: &str) -> Option<String> {
    let url = Url::parse(raw.trim()).ok()?;
    if !matches!(url.scheme(), "https" | "http") || url.host_str().is_none() {
        return None;
    }
    Some(url.to_string())
}

fn address(raw: &str) -> Option<String> {
    let text = raw.trim();
    if text.is_empty() {
        return None;
    }
    if let Some(url) = web_url(text) {
        return Some(url);
    }
    if !text.contains(char::is_whitespace) {
        if text.contains("://")
            || text.starts_with("file:")
            || text.starts_with("data:")
            || text.starts_with("javascript:")
        {
            return None;
        }
        let host = text.split('/').next().unwrap_or("");
        if host.starts_with("localhost:")
            || host == "localhost"
            || host.starts_with("127.0.0.1:")
            || host.starts_with("[::1]")
        {
            return web_url(&format!("http://{text}"));
        }
        if text.contains('.') {
            return web_url(&format!("https://{text}"));
        }
    }
    let mut url = Url::parse("https://www.google.com/search").ok()?;
    url.query_pairs_mut().append_pair("q", text);
    Some(url.to_string())
}

struct Named {
    id: String,
    ephemeral: bool,
    native: Rc<Native>,
}
#[derive(Default)]
pub(super) struct Page {
    models: Vec<Named>,
    // A remote document has a separate, short-lived controller. It cannot
    // register a file reader on a regular browser or an agent-owned page.
    remote: Option<Rc<Native>>,
    active: Option<String>,
    scroll: ScrollHandle,
}
impl Page {
    fn find(&self, id: &str) -> Option<&Named> {
        self.models.iter().find(|item| item.id == id)
    }
    fn page(&self) -> Option<&Rc<Native>> {
        self.remote
            .as_ref()
            .or_else(|| Some(&self.find(self.active.as_deref()?)?.native))
    }
    pub fn has_page(&self) -> bool {
        self.remote.is_some() || self.active.is_some()
    }
    pub fn has_model(&self) -> bool {
        !self.models.is_empty()
    }
    pub fn hide(&self) {
        if let Some(page) = self.page() {
            page.hide();
        }
    }
    pub fn detach(&mut self) {
        self.hide();
        self.remote = None;
        self.active = None;
    }
    fn select(&mut self, id: &str) {
        if self.active.as_deref() == Some(id) || self.find(id).is_none() {
            return;
        }
        self.detach();
        self.active = Some(id.into());
        if let Some(index) = self.models.iter().position(|item| item.id == id) {
            self.scroll.scroll_to_item(index);
        }
    }
    fn close(&mut self, id: &str) -> bool {
        let Some(index) = self.models.iter().position(|item| item.id == id) else {
            return false;
        };
        if self.active.as_deref() == Some(id) {
            self.detach();
        }
        self.models.remove(index);
        true
    }
    fn attach(&mut self, id: &str, private: bool) -> Rc<Native> {
        let previous = self.models.iter().position(|item| item.id == id);
        if previous.is_none_or(|n| private && !self.models[n].ephemeral) {
            let mut model = Native::default();
            #[cfg(windows)]
            if private {
                model.private_profile = Some(format!("Fugue-{}", Uuid::new_v4().simple()));
            }
            let item = Named {
                id: id.into(),
                ephemeral: private,
                native: Rc::new(model),
            };
            if let Some(n) = previous {
                self.models[n].native.hide();
                self.models[n] = item;
            } else {
                self.models.push(item);
            }
        }
        self.select(id);
        self.page().unwrap().clone()
    }
    fn go(&mut self, url: String) {
        self.open("default", false, url, false);
    }
    fn open(&mut self, id: &str, private: bool, url: String, force: bool) -> Rc<Native> {
        let page = self.attach(id, private);
        #[cfg(windows)]
        if page.dirty.get() {
            page.refresh();
        }
        let navigate = {
            let s = page.status.borrow();
            force || s.url != url || s.failure.is_some() || s.load != Load::Idle
        };
        if navigate {
            page.command(Action::Go(url));
        }
        page
    }
}

impl Native {
    fn display_address(&self, url: &str) -> String {
        #[cfg(windows)]
        if let Some(visible) = self.remote.as_ref().and_then(|r| r.display(url)) {
            return visible;
        }
        url.to_owned()
    }

    fn remote_download(
        &self,
        url: &str,
    ) -> Option<(crate::terminal::remote_file::RemoteFile, String)> {
        #[cfg(windows)]
        if let Some(remote) = &self.remote {
            return remote.download(url);
        }
        None
    }
}

impl Inspector {
    pub(in crate::workspace_view::deck) fn web_active(&self) -> bool {
        self.visible && self.tab == Tab::Preview && self.preview.web.has_page()
    }
    pub(super) fn sync_address(&mut self) {
        if !self.web_active() {
            self.preview.web.hide();
            return;
        }
        if self.editing {
            return;
        }
        let page = self.preview.web.page().unwrap();
        let status = page.status.borrow();
        let url = page.display_address(&status.url);
        if url != self.address.text {
            self.address = Draft::filter();
            self.address.text = url;
            self.address.line.focus(&self.address.text, false);
        }
    }
    fn web_command(&self, action: Action) {
        if let Some(page) = self.preview.web.page() {
            page.command(action);
        }
    }
}
fn reload_icon(color: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let point = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut circle = gpui::PathBuilder::stroke(px(1.25));
            circle.move_to(point(13.3, 9.4));
            circle.curve_to(point(8., 13.5), point(12.2, 13.5));
            circle.curve_to(point(2.5, 8.), point(2.5, 13.5));
            circle.curve_to(point(8., 2.5), point(2.5, 2.5));
            circle.curve_to(point(12.3, 4.7), point(10.6, 2.5));
            if let Ok(path) = circle.build() {
                w.paint_path(path, color)
            }
            let mut head = gpui::PathBuilder::fill();
            head.move_to(point(14., 2.1));
            head.line_to(point(14., 6.6));
            head.line_to(point(9.5, 6.6));
            head.line_to(point(14., 2.1));
            if let Ok(path) = head.build() {
                w.paint_path(path, color)
            }
        },
    )
    .size(px(16.))
    .flex_none()
}
impl Agents {
    pub(in crate::workspace_view::deck) fn open_web(&mut self, url: &str, cx: &mut Context<Self>) {
        let Some(url) = web_url(url) else {
            return;
        };
        #[cfg(not(windows))]
        {
            cx.open_url(&url);
        }
        #[cfg(windows)]
        {
            if !self.inspector.visible {
                self.toggle_inspector(cx);
            }
            self.choose_tab(Tab::Preview, cx);
            let i = &mut self.inspector;
            if !i.preview.web.has_page() {
                i.address = Draft::filter();
                i.preview.clear_item(cx);
            }
            i.preview.web.go(url);
            cx.notify();
        }
    }

    fn edit_address(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        self.drawer.blur();
        self.composer.blur();
        self.inspector.sync_address();
        self.inspector.editing = true;
        let d = &mut self.inspector.address;
        d.line.focus(&d.text, true);
        d.line.restart_blink();
        self.focus.focus(w);
        w.refresh();
        cx.notify();
    }
    #[cfg(windows)]
    pub(in crate::workspace_view::deck) fn poll_web(
        &mut self,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.poll_commands(w, cx);
        let Some(page) = self.inspector.preview.web.page() else {
            return;
        };
        if !page.dirty.replace(false) {
            return;
        }
        if let Some(url) = page.external.take() {
            if self.inspector.web_active() {
                self.open_web(&url, cx);
            }
            return;
        }
        page.refresh();
        let shortcut = page.shortcut.take();
        let entered_page = page.focused.take();
        if self.inspector.web_active() && self.search.is_none() && self.pending.picker.is_none() {
            if entered_page && self.inspector.editing {
                self.inspector.blur();
                self.inspector.sync_address();
            }
            if let Some((key, shift)) = shortcut {
                if let Some(handle) = crate::app_icon::native::hwnd(w) {
                    unsafe {
                        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetFocus(handle as _);
                    }
                }
                match key {
                    "l" => self.edit_address(w, cx),
                    "d" => self.toggle_inspector(cx),
                    _ => {
                        self.control_command(key, shift, false, w, cx);
                    }
                }
            }
            cx.notify();
        }
    }
    pub(super) fn web_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !self.inspector.web_active() {
            return false;
        }
        let k = &e.keystroke;
        if k.modifiers.control && k.key == "l" {
            self.edit_address(w, cx);
        } else if k.modifiers.control && k.key == "r" {
            if !e.is_held {
                self.inspector.web_command(Action::Reload);
            }
        } else if self.inspector.editing && matches!(k.key.as_str(), "enter" | "escape") {
            #[cfg(windows)]
            crate::terminal::ime::finish_if_ended(self, w, cx);
            if self.inspector.address.line.composition_id().is_some() {
                return true;
            }
            if k.key == "enter" && !e.is_held {
                if let Some(url) = address(&self.inspector.address.text) {
                    if self.inspector.preview.web.remote.is_some() {
                        self.open_web(&url, cx);
                    } else {
                        self.inspector.web_command(Action::Go(url));
                    }
                }
            }
            self.inspector.blur();
            self.inspector.sync_address();
        } else {
            return false;
        }
        cx.stop_propagation();
        cx.notify();
        true
    }

    pub(super) fn web_content(
        &self,
        width: f32,
        p: Palette,
        c: Colors,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let i = &self.inspector;
        let page = i.preview.web.page().unwrap().clone();
        let s = page.status.borrow().clone();
        let zh = self.language.is_chinese();
        let visible_url = page.display_address(&s.url);
        let download = page.remote_download(&s.url);
        let host = Url::parse(&visible_url)
            .ok()
            .and_then(|url| url.host_str().map(str::to_string))
            .unwrap_or_default();
        let title = if s.title.is_empty() {
            host.clone()
        } else {
            s.title.clone()
        };
        let subtitle = if download.is_some() {
            i.preview.path.rsplit_once('/').map_or("", |(dir, _)| dir)
        } else {
            &host
        };
        let theme = self.theme;
        let button = |id: &'static str, enabled: bool, hint: &'static str| {
            toolbar_button(id, p, enabled).size(px(25.)).deck_help(hint)
        };
        let loading = s.load != Load::Idle;
        let header = div()
            .id(gpui::ElementId::Name(
                format!(
                    "web-toolbar-{}-{zh}-{loading}-{host}-{title}-{subtitle}",
                    theme.dark
                )
                .into(),
            ))
            .h(px(38.))
            .px(px(10.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(6.))
            .child(
                div()
                    .w(px(16.))
                    .flex_none()
                    .child(crate::chrome::pane_symbol("globe", p.muted)),
            )
            .child(preview::toolbar::heading(
                w, width, 5, &title, subtitle, p, c,
            ))
            .child(
                div()
                    .flex()
                    .flex_shrink_0()
                    .items_center()
                    .gap(px(2.))
                    .child(
                        button("web-back", s.back, if zh { "后退" } else { "Back" })
                            .child(crate::chrome::chevron("left", 11.))
                            .when(s.back, |b| {
                                b.on_click(cx.listener(|v, _, _, cx| {
                                    v.inspector.web_command(Action::Back);
                                    cx.notify();
                                }))
                            }),
                    )
                    .child(
                        button(
                            "web-forward",
                            s.forward,
                            if zh { "前进" } else { "Forward" },
                        )
                        .child(crate::chrome::chevron("right", 11.))
                        .when(s.forward, |b| {
                            b.on_click(cx.listener(|v, _, _, cx| {
                                v.inspector.web_command(Action::Next);
                                cx.notify();
                            }))
                        }),
                    )
                    .child(
                        button(
                            "web-reload",
                            true,
                            match (zh, loading) {
                                (true, true) => "停止加载",
                                (true, false) => "重新加载",
                                (false, true) => "Stop loading",
                                _ => "Reload",
                            },
                        )
                        .when(loading, |b| {
                            b.child(
                                div()
                                    .size(px(14.))
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .rounded_full()
                                    .border_1()
                                    .border_color(p.muted)
                                    .child("×"),
                            )
                        })
                        .when(!loading, |b| b.child(reload_icon(p.muted)))
                        .on_click(cx.listener(move |v, _, _, cx| {
                            v.inspector.web_command(if loading {
                                Action::Stop
                            } else {
                                Action::Reload
                            });
                            cx.notify();
                        })),
                    )
                    .when_some(download.clone(), |row, (remote, path)| {
                        row.child(
                            button(
                                "web-download",
                                true,
                                if zh {
                                    "下载到本机"
                                } else {
                                    "Download to this computer"
                                },
                            )
                            .children(tab_menu::icon("download", p.muted))
                            .on_click(cx.listener(
                                move |v, _, _, cx| {
                                    v.download_link(remote.clone(), path.clone(), cx);
                                    cx.stop_propagation();
                                },
                            )),
                        )
                    })
                    .when(download.is_none(), |row| {
                        row.child(
                            button(
                                "web-external",
                                true,
                                if zh {
                                    "在浏览器中打开"
                                } else {
                                    "Open in browser"
                                },
                            )
                            .child(crate::chrome::pane_symbol("browser-compass", p.muted))
                            .on_click(cx.listener(|v, _, _, cx| {
                                if let Some(page) = v.inspector.preview.web.page() {
                                    if let Some(url) = web_url(&page.status.borrow().url) {
                                        cx.open_url(&url);
                                    }
                                }
                            })),
                        )
                    })
                    .child(
                        button(
                            "web-close",
                            true,
                            if zh { "关闭预览" } else { "Close preview" },
                        )
                        .child(crate::chrome::toolbar::sized_glyph(
                            "close-pane",
                            p.muted,
                            false,
                            16.,
                        ))
                        .on_click(cx.listener(|v, _, _, cx| {
                            v.close_preview(cx);
                        })),
                    ),
            );
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = c.weak;
        theme.accent_solid = c.blue;
        let field = &i.address;
        let focus = self.focus.clone();
        let target = cx.entity();
        let bar = div().px(px(10.)).pb(px(7.)).flex_shrink_0().child(
            div()
                .id("agents-address")
                .h(px(26.))
                .rounded(px(7.))
                .px(px(8.))
                .gap(px(6.))
                .border_1()
                .border_color(if i.editing {
                    c.blue.opacity(0.6)
                } else {
                    c.border
                })
                .flex()
                .items_center()
                .bg(c.card)
                .cursor_text()
                .child(crate::chrome::pane_symbol(
                    if visible_url.starts_with("https://") && s.failure.is_none() {
                        "browser-lock"
                    } else {
                        "globe"
                    },
                    c.weak,
                ))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .h_full()
                        .relative()
                        .overflow_hidden()
                        .child(field.line.field(
                            &field.text,
                            if zh {
                                "输入网址或搜索"
                            } else {
                                "Search or enter an address"
                            },
                            i.editing,
                            false,
                            false,
                            11.5,
                            theme,
                        ))
                        .when(i.editing, |b| {
                            b.child(
                                gpui::canvas(
                                    |_, _, _| (),
                                    move |bounds, _, w, cx| {
                                        w.handle_input(
                                            &focus,
                                            ElementInputHandler::new(bounds, target),
                                            cx,
                                        );
                                    },
                                )
                                .absolute()
                                .inset_0(),
                            )
                        }),
                )
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, e: &MouseDownEvent, w, cx| {
                        if !v.inspector.editing {
                            v.edit_address(w, cx);
                        } else {
                            let d = &mut v.inspector.address;
                            d.line.down(&d.text, e);
                            cx.notify();
                        }
                    }),
                ),
        );
        let pane = div().size_full().flex().flex_col().child(header);
        #[cfg(windows)]
        let pane = pane.children(self.browser_notices(width, p, c, w, cx));
        let mut pane = pane.children(self.browser_tabs(p, c, cx)).child(bar);
        if let Some(error) = s.failure {
            pane = pane.child(
                div()
                    .text_size(px(11.))
                    .text_color(c.red)
                    .px(px(12.))
                    .pb(px(6.))
                    .line_height(px(14.))
                    .w_full()
                    .flex_shrink_0()
                    .line_clamp(2)
                    .child(error.describe(zh)),
            );
        }
        if self.gallery.showing() || self.thread.child.open() {
            page.hide();
        }
        let view = div().relative().flex_1().min_h_0().overflow_hidden();
        #[cfg(windows)]
        let view = view.when(
            i.visible
                && self.search.is_none()
                && !self.palette_transition.closing()
                && self.pending.picker.is_none()
                && !self.gallery.showing()
                && !self.thread.child.open(),
            |v| {
                v.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |bounds, _, w, _| {
                            let Some(hwnd) = crate::app_icon::native::hwnd(w) else {
                                return;
                            };
                            let physical =
                                |x: gpui::Pixels| (f32::from(x) * w.scale_factor()).round() as i32;
                            page.show(
                                hwnd,
                                [
                                    physical(bounds.left()),
                                    physical(bounds.top()),
                                    physical(bounds.right().min(w.viewport_size().width)),
                                    physical(bounds.bottom()),
                                ],
                            );
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
            },
        );
        pane.child(
            div().w_full().h(px(2.)).flex_shrink_0().child(
                div()
                    .h_full()
                    .w(gpui::relative(s.load.progress()))
                    .bg(c.blue),
            ),
        )
        .child(div().w_full().h(px(1.)).flex_shrink_0().bg(c.border))
        .child(view)
        .into_any_element()
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn inspect_site(&mut self, url: &str, cx: &mut Context<Self>) {
        self.open_web(url, cx)
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn approval_host(&self) -> Option<String> {
        self.inspector
            .control
            .prompt()
            .map(|(_, host)| host.to_owned())
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn web_feedback(&self) -> (f32, Option<String>) {
        let s = self.inspector.preview.web.page().unwrap().status.borrow();
        (
            s.load.progress(),
            s.failure
                .as_ref()
                .map(|e| e.describe(self.language.is_chinese())),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn capture_browser(
        &self,
        parent: isize,
        path: std::path::PathBuf,
    ) {
        self.inspector
            .preview
            .web
            .page()
            .unwrap()
            .capture(parent, path)
            .unwrap();
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn web_state(
        &self,
    ) -> Option<(String, String, bool, bool, bool, (bool, i32, i32))> {
        let page = self.inspector.preview.web.page()?;
        let s = page.status.borrow();
        Some((
            page.display_address(&s.url),
            s.title.clone(),
            s.back,
            s.forward,
            s.load != Load::Idle,
            page.geometry(),
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_closed_preview_keeps_one_page_per_owner_without_reopening_its_tab() {
        let a = Some((
            Key {
                host: None,
                pane: Uuid::new_v4(),
            },
            None,
        ));
        let b = Some((
            Key {
                host: None,
                pane: Uuid::new_v4(),
            },
            None,
        ));
        let mut saved = Previews::default();
        let mut active = Preview::default();
        let url = "http://localhost/review";
        saved.switch(a.clone(), &mut active, Tab::Changes, Tab::Changes);
        active.web.go(url.into());
        let first = Rc::downgrade(active.web.page().unwrap());
        active.web.detach();
        assert!(!active.present());
        assert!(active.web.page().is_none());
        saved.switch(b.clone(), &mut active, Tab::Files, Tab::Files);
        assert!(!active.web.has_model());
        active.web.go(url.into());
        let second = Rc::downgrade(active.web.page().unwrap());
        assert!(!first.ptr_eq(&second));
        assert_eq!(
            saved.switch(a, &mut active, Tab::Preview, Tab::Files),
            Tab::Files
        );
        assert!(!active.present());
        active.web.go(url.into());
        assert!(Rc::ptr_eq(
            active.web.page().unwrap(),
            &first.upgrade().unwrap()
        ));
        drop(saved);
        assert!(second.upgrade().is_none());
        drop(active);
        assert!(first.upgrade().is_none());
    }
    #[test]
    #[cfg(windows)]
    fn reopening_a_loaded_url_keeps_the_document_and_clears_old_shortcuts() {
        let mut page = Page::default();
        let url = "http://localhost/review";
        page.go(url.into());
        let model = page.page().unwrap().clone();
        {
            let mut s = model.status.borrow_mut();
            s.load = Load::Idle;
            s.title = "Edited".into();
            s.back = true;
        }
        model.focused.set(true);
        model.shortcut.set(Some(("k", false)));
        page.detach();
        assert!(!model.focused.get() && model.shortcut.get().is_none());
        page.go(url.into());
        assert_eq!(model.status.borrow().title, "Edited");
        assert_eq!(model.status.borrow().load, Load::Idle);
        assert!(model.status.borrow().back);
        page.detach();
        page.go("http://localhost/different".into());
        assert_eq!(model.status.borrow().load, Load::Queued);
        assert!(model.status.borrow().title.is_empty());
    }
    #[test]
    fn private_upgrade_replaces_only_the_requested_page_and_retains_order() {
        let mut pages = Page::default();
        let regular = pages.attach("draft", false);
        let other = pages.attach("review", false);
        let private = pages.attach("draft", true);
        assert!(!Rc::ptr_eq(&regular, &private));
        assert!(Rc::ptr_eq(&other, &pages.find("review").unwrap().native));
        assert!(Rc::ptr_eq(&private, &pages.attach("draft", false)));
        assert!(pages.find("draft").unwrap().ephemeral);
        assert_eq!(
            pages
                .models
                .iter()
                .map(|p| p.id.as_str())
                .collect::<Vec<_>>(),
            ["draft", "review"]
        );
        assert!(!pages.close("missing"));
        assert!(pages.close("review") && pages.has_page());
        assert!(pages.close("draft") && !pages.has_page() && !pages.has_model());
    }
    #[test]
    fn named_pages_return_to_default_without_destroying_their_histories() {
        let mut pages = Page::default();
        pages.go("https://example.org/".into());
        let first = pages.page().unwrap().clone();
        let second = pages.attach("notes", false);
        pages.select("absent");
        assert!(Rc::ptr_eq(&second, pages.page().unwrap()));
        pages.detach();
        assert!(pages.has_model() && !pages.has_page());
        pages.select("default");
        assert!(Rc::ptr_eq(&first, pages.page().unwrap()));
        pages.select("notes");
        assert!(Rc::ptr_eq(&second, pages.page().unwrap()));
    }
    #[test]
    fn native_page_forwards_deck_commands_but_keeps_page_editing() {
        for (vk, key) in [
            (0xdb, "["),
            (0xdd, "]"),
            (0x31, "1"),
            (0x35, "5"),
            (0x39, "9"),
        ] {
            assert_eq!(accelerator(vk, false), Some(key));
            assert_eq!(accelerator(vk, true), None);
        }
        assert_eq!(accelerator(0xbc, false), Some(","));
        assert_eq!(accelerator(0xbc, true), None);
        assert_eq!(accelerator(0x30, false), None);
        assert_eq!(accelerator(0x4b, false), Some("k"));
        assert_eq!(accelerator(0x4e, true), Some("n"));
        assert_eq!(accelerator(0x54, false), Some("t"));
        assert_eq!(accelerator(0x44, true), None);
        assert_eq!(accelerator(0x43, false), None);
    }
    #[test]
    fn web_addresses_and_search_follow_the_address_bar() {
        assert_eq!(
            address(" example.org/a ").as_deref(),
            Some("https://example.org/a")
        );
        assert_eq!(
            address("http://127.0.0.1:8000").as_deref(),
            Some("http://127.0.0.1:8000/")
        );
        assert_eq!(
            address("localhost:444/p").as_deref(),
            Some("http://localhost:444/p")
        );
        assert_eq!(
            address("中文 & two").unwrap(),
            "https://www.google.com/search?q=%E4%B8%AD%E6%96%87+%26+two"
        );
        assert!(address("").is_none());
    }
    #[test]
    fn only_http_and_https_go_to_the_native_view() {
        for target in [
            "file:///C:/work",
            "javascript:alert(1)",
            "data:text/html,x",
            "about:blank",
            "ftp://example.com",
            "./test",
        ] {
            assert!(web_url(target).is_none());
        }
    }
}
