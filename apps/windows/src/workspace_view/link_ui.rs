//! Ctrl-click links. Resolve the destination again on release and before approval.
use super::*;
use crate::palette_options::LinkPolicy;
use url::Url;

pub(super) struct Press {
    pane: Uuid,
    point: Point<Pixels>,
    clicks: usize,
    url: Url,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Action {
    Always,
    Open,
    Dismiss,
}

struct Request {
    press: Press,
    handler: String,
    id: Uuid,
}
// Retain only display data during the exit animation. No outgoing button
// can grant permission or dismiss another request.
struct Notice {
    id: Uuid,
    name: String,
    address: String,
}
#[derive(Default)]
pub(super) struct Links {
    press: Option<Press>,
    request: Option<Request>,
    notice: Option<Notice>,
    transition: update_notice::Transition,
    hover: std::rc::Rc<std::cell::RefCell<Hover>>,
}

impl Links {
    fn take_request(&mut self, id: Uuid) -> Option<Request> {
        self.request.take_if(|request| request.id == id)
    }

    fn drag(&mut self, pos: Point<Pixels>) -> Option<Press> {
        self.press.take_if(|press| {
            let d = pos - press.point;
            f32::from(d.x).hypot(f32::from(d.y)) > 4.
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Location {
    pane: Uuid,
    screen: Uuid,
    revision: u64,
    offset: usize,
    overscan: bool,
    cell: (usize, usize),
}

#[derive(Default)]
struct Hover {
    location: Option<Location>,
    address: Option<SharedString>,
}

impl Hover {
    fn resolve(&mut self, pane: &TerminalPane, cell: (usize, usize)) -> Option<SharedString> {
        let history = pane.history();
        let location = Location {
            pane: pane.id,
            screen: pane.search_screen(),
            revision: pane.dirty_rev.load(Ordering::Relaxed),
            offset: history.offset,
            overscan: history.fraction > 0.,
            cell,
        };
        if self.location != Some(location) {
            self.location = Some(location);
            // Cache misses as well as links. A wrapped line can span dozens
            // of rows and need not be read again for a cursor blink.
            self.address = pane.link_at(cell)
                .filter(|raw| valid_uri(raw).is_some())
                .map(SharedString::from);
        }
        self.address.clone()
    }
}

// Only reveal local drive paths, never UNC shares or device namespaces.
// Explorer selects the file without executing it.
pub(super) fn local_link_path(raw: &str) -> Option<std::path::PathBuf> {
    if raw.contains(['\\', '"']) || raw.chars().any(char::is_control) {
        return None;
    }
    let url = Url::parse(raw).ok()?;
    if url.scheme() != "file"
        || url.host_str().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let path = url.to_file_path().ok()?;
    let text = path.to_str()?;
    if text.chars().any(char::is_control) || text.contains('"') {
        return None;
    }
    #[cfg(windows)]
    if !matches!(path.components().next(),Some(std::path::Component::Prefix(p)) if matches!(p.kind(),std::path::Prefix::Disk(_)))
        || text[2..].contains(':')
    {
        return None;
    }
    path.is_absolute().then_some(path)
}

pub(super) fn menu_address(pane: &TerminalPane, cell: (usize, usize)) -> Option<String> {
    let raw = pane.link_at(cell)?;
    (valid_uri(&raw).is_some() || local_link_path(&raw).is_some()).then_some(raw)
}

fn valid_uri(raw: &str) -> Option<Url> {
    let forbidden = |c: char| {
        c.is_control() || matches!(c as u32,0x200b..=0x200f|0x2028..=0x202e|0x2066..=0x2069|0xfeff)
    };
    if raw.len() > 65536
        || raw.contains(['\\', '"'])
        || raw.chars().any(|c| c.is_whitespace() || forbidden(c))
    {
        return None;
    }
    let mut bytes = raw.bytes();
    let mut decoded = Vec::new();
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let mut hex = || char::from(bytes.next()?).to_digit(16);
            decoded.push((hex()? * 16 + hex()?) as u8)
        } else {
            decoded.push(b)
        }
    }
    if String::from_utf8_lossy(&decoded).chars().any(forbidden) {
        return None;
    }
    let url = Url::parse(raw).ok()?;
    if !url.username().is_empty() || url.password().is_some() || url.port() == Some(0) {
        return None;
    }
    match url.scheme() {
        "http" | "https" if url.host().is_some() && raw.split_once(':')?.1.starts_with("//") => {
            Some(url)
        }
        "mailto" if url.host().is_none() && !url.path().is_empty() => Some(url),
        // Never hand local executable paths, remote shares or shell commands to ShellExecute.
        "http" | "https" | "mailto" | "file" | "javascript" | "data" | "vbscript" | "about"
        | "blob" | "ssh" | "telnet" | "rlogin" | "shell" | "ms-msdt" | "ms-appinstaller" => None,
        s if s.len() > 1 && !url.path().starts_with('\\') => Some(url),
        _ => None,
    }
}
#[cfg(windows)]
fn application(scheme: &str) -> Option<String> {
    #[cfg(feature = "visual-tests")]
    if scheme == "fuguefixture" && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
        return Some(r"C:\Fixture\Editor.exe".into());
    }
    use windows_sys::Win32::UI::Shell::{
        AssocQueryStringW, ASSOCF_IS_PROTOCOL, ASSOCSTR_EXECUTABLE,
    };
    let name: Vec<u16> = scheme.encode_utf16().chain([0]).collect();
    let mut path = vec![0u16; 32768];
    let mut len = path.len() as u32;
    // Both strings stay alive through this synchronous Windows API call.
    let result = unsafe {
        AssocQueryStringW(
            ASSOCF_IS_PROTOCOL,
            ASSOCSTR_EXECUTABLE,
            name.as_ptr(),
            std::ptr::null(),
            path.as_mut_ptr(),
            &mut len,
        )
    };
    if result != 0 || len <= 1 {
        return None;
    }
    let path = String::from_utf16(path.get(..(len - 1) as usize)?).ok()?;
    std::path::Path::new(&path).is_absolute().then_some(path)
}
#[cfg(not(windows))]
fn application(_: &str) -> Option<String> {
    None
}

fn control(m: gpui::Modifiers) -> bool {
    m.control && !m.alt && !m.shift && !m.platform
}

pub(super) fn pointer(tracking: bool, modifiers: gpui::Modifiers) -> gpui::CursorStyle {
    if tracking && !modifiers.shift {
        gpui::CursorStyle::Arrow
    } else {
        gpui::CursorStyle::IBeam
    }
}

fn link_cell(
    metrics: TerminalCanvasMetrics,
    rail: Option<&history::Rail>,
    position: Point<Pixels>,
) -> Option<(usize, usize)> {
    if rail.is_some_and(|r| r.get().contains(&position)) {
        return None;
    }
    metrics.hit(position.x.into(), position.y.into())
}

impl FugueWorkspace {
    pub(super) fn terminal_link_hover(
        &self,
        pane: &Arc<TerminalPane>,
        metrics: Arc<Mutex<TerminalCanvasMetrics>>,
        rail: Option<history::Rail>,
        window: &Window,
    ) -> Option<gpui::AnyElement> {
        if !control(window.modifiers()) || !self.terminal_motion_allowed()
            || self.ime_preedit.is_some() || self.settings_window.is_some()
            || self.tips.button_held() || self.links.request.is_some()
        {
            return None;
        }
        let hint = if self.prefs.language.is_chinese() {
            "按住 Ctrl 并点击打开"
        } else {
            "Ctrl-click to open"
        };
        let offer = self.tips.terminal_link(pane.id, hint);
        let cache = self.links.hover.clone();
        let pane = pane.clone();
        Some(gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |_, hit, w, cx| {
                // Prepaint has measured both the current grid and the rail.
                // Find, menus and overlapping panes can occlude this hitbox.
                let grid = *metrics.lock().unwrap();
                let cell_at = move |pos| link_cell(grid, rail.as_ref(), pos);
                let pos = w.mouse_position();
                let cell = (hit.is_hovered(w) && w.is_window_active()
                    && (!cfg!(windows) || w.is_window_hovered()) && !cx.has_active_drag())
                    .then(|| cell_at(pos)).flatten();
                if let Some(address) = cell.and_then(|at| cache.borrow_mut().resolve(&pane, at)) {
                    w.set_cursor_style(gpui::CursorStyle::PointingHand, &hit);
                    let anchor = gpui::Bounds::new(
                        gpui::point(pos.x, pos.y - px(8.)),
                        gpui::size(px(1.), px(16.)),
                    );
                    offer(anchor, address);
                }
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, _| {
                    if phase.capture() {
                        let next = hit.is_hovered(w).then(|| cell_at(e.position)).flatten();
                        if next != cell {
                            w.refresh();
                        }
                    }
                });
            },
        ).absolute().inset_0().into_any_element())
    }

    fn valid_press(&self, press: &Press, cell: (usize, usize)) -> bool {
        self.ime_preedit.is_none()
            && self.settings_window.is_none()
            && matches!(self.overlay, ActiveOverlay::None)
            && self.focused_pane().is_some_and(|p| {
                p.id == press.pane
                    && p.link_at(cell)
                        .as_deref()
                        .and_then(valid_uri)
                        .as_ref()
                        == Some(&press.url)
            })
    }

    fn valid_request(&self, request: &Request) -> bool {
        // The pointer-up location may no longer cover the same text after
        // a font, viewport or fractional scroll change during approval.
        let press = &request.press;
        let Some(metrics) = self.pane_metrics.get(&press.pane) else { return false };
        let Some(pane) = self.focused_pane().filter(|p| p.id == press.pane) else { return false };
        let mut grid = *metrics.lock().unwrap();
        grid.fraction = pane.history().fraction;
        grid.hit(press.point.x.into(), press.point.y.into())
            .is_some_and(|cell| self.valid_press(press, cell))
    }

    pub(super) fn press_link(
        &mut self,
        pane: Uuid,
        cell: (usize, usize),
        ev: &MouseDownEvent,
    ) -> bool {
        self.links.press = None;
        if !control(ev.modifiers)
            || self.ime_preedit.is_some()
            || self.settings_window.is_some()
            || !matches!(self.overlay, ActiveOverlay::None)
        {
            return false;
        }
        let Some(url) = self
            .focused_pane()
            .filter(|p| p.id == pane)
            .and_then(|p| p.link_at(cell))
            .as_deref()
            .and_then(valid_uri)
        else {
            return false;
        };
        self.links.press = Some(Press {
            pane,
            point: ev.position,
            url,
            clicks: ev.click_count.max(1) as usize,
        });
        true
    }
    pub(super) fn retain_link_press(&mut self, next: Option<Uuid>) {
        if self.links.press.as_ref().is_some_and(|press| Some(press.pane) != next) {
            self.clear_link_press();
        }
    }
    pub(super) fn clear_link_press(&mut self) {
        self.links.press = None;
    }
    pub(super) fn begin_link_drag(&mut self, pos: Point<Pixels>) {
        let Some(press) = self.links.drag(pos) else { return };
        let Some(metrics) = self.pane_metrics.get(&press.pane) else { return };
        let mut grid = *metrics.lock().unwrap();
        // Replay the original down event against the current layout. The
        // document may have scrolled while the pointer was inside the slop.
        self.begin_selection(
            press.pane,
            |fraction| {
                grid.fraction = fraction;
                grid.cell_at(press.point.x.into(), press.point.y.into())
            },
            press.clicks,
            false,
            press.point,
        );
    }
    pub(super) fn release_link(
        &mut self,
        pane: Uuid,
        cell: (usize, usize),
        ev: &gpui::MouseUpEvent,
        cx: &mut Context<Self>,
    ) {
        self.cancel_interrupted_terminal();
        let Some(mut press) = self.links.press.take() else {
            return;
        };
        let d = ev.position - press.point;
        if !control(ev.modifiers) || pane != press.pane || f32::from(d.x).hypot(f32::from(d.y)) > 4.
        {
            return;
        }
        press.point = ev.position;
        if !self.valid_press(&press, cell) {
            return;
        }
        self.links.request = None;
        let scheme = press.url.scheme();
        if matches!(scheme, "https" | "http") {
            let host = self.focused_pane().and_then(|p| p.host_id());
            // A remote host's own page opens through it.
            if let Some((host, local)) =
                crate::remote_links::server_for(host, self.local_server.as_ref())
            {
                let url = press.url.to_string();
                cx.spawn(async move |_, cx| {
                    let url = crate::remote_links::reachable(url, host, local).await;
                    let _ = cx.update(|cx| cx.open_url(&url));
                })
                .detach();
                return;
            }
        }
        if matches!(scheme, "https" | "http" | "mailto") {
            cx.open_url(press.url.as_str());
            return;
        }
        if self.prefs.behavior.links == LinkPolicy::Never {
            return;
        }
        let Some(handler) = application(scheme) else {
            return;
        };
        if self.prefs.behavior.links == LinkPolicy::Always
            || self.prefs.link_approvals.get(scheme) == Some(&handler)
        {
            cx.open_url(press.url.as_str());
            return;
        }
        let Some(name) = std::path::Path::new(&handler).file_name() else { return };
        let id = Uuid::new_v4();
        self.links.notice = Some(Notice {
            id,
            name: name.to_string_lossy().into_owned(),
            address: press.url.as_str().to_owned(),
        });
        self.links.request = Some(Request { press, handler, id });
        cx.notify();
    }
    pub(super) fn cancel_link(&mut self) -> bool {
        self.links.request.take().is_some()
    }
    pub(super) fn dismiss_link(&mut self) {
        self.links.request = None;
        self.links.press = None;
        self.links.notice = None;
        self.links.transition = Default::default();
    }
    fn link_action(&mut self, id: Uuid, action: Action, w: &mut Window, cx: &mut Context<Self>) {
        let Some(r) = self.links.take_request(id) else { return };
        self.focus_handle.focus(w);
        cx.notify();
        if action == Action::Dismiss {
            return;
        }
        let url = &r.press.url;
        if self.prefs.behavior.links == LinkPolicy::Never
            || !self.valid_request(&r)
            || application(url.scheme()).as_ref() != Some(&r.handler)
        {
            return;
        }
        if action == Action::Always {
            self.prefs
                .link_approvals
                .insert(url.scheme().to_owned(), r.handler);
            self.prefs.save();
        }
        cx.open_url(url.as_str());
    }
    pub(super) fn link_notice(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let live = self.links.request.is_some();
        if self.links.notice.is_none() {
            return None;
        }
        if self.prefs.behavior.links == LinkPolicy::Never
            || self.links.request.as_ref().is_some_and(|r| !self.valid_request(r))
        {
            self.dismiss_link();
            return None;
        }
        let progress = self.links.transition.frame(live, self.prefs.motion, window);
        if !live && progress == 0. {
            self.links.notice = None;
            return None;
        }
        let notice = self.links.notice.as_ref()?;
        let id = notice.id;
        let title = self.tr("Open link in %@?").replace("%@", &notice.name);
        let t = self.theme();
        let button = |label: &'static str, action: Action| {
            let control = ChromeControl::ApplicationLink(id, action);
            div()
                .id(label)
                .text_size(px(12.))
                .line_height(px(15.))
                .rounded_full()
                .px(px(9.))
                .py(px(4.))
                .flex_shrink_0()
                .bg(t.fg_alpha(0.055))
                .child(self.tr(label))
                .when(live, |d| {
                    d.cursor_pointer()
                        .hover(|s| s.bg(if self.chrome_press == Some(control) {
                            t.fg_alpha(0.14)
                        } else {
                            t.hover_fill()
                        }))
                        .primary_action(control, cx, move |v, w, cx| v.link_action(id, action, w, cx))
                })
        };
        let close = ChromeControl::ApplicationLink(id, Action::Dismiss);
        let pill = div()
            .max_w(px(510.))
            .min_w_0()
            .flex()
            .items_center()
            .gap(px(10.))
            .p(px(12.))
            .rounded_full()
            .bg(t.raised_surface)
            .border_1()
            .border_color(t.border)
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., 0.12),
                blur_radius: px(12.),
                spread_radius: px(0.),
                offset: gpui::point(px(0.), px(4.)),
            }])
            .text_color(t.foreground)
            .occlude()
            .child(div().ml(px(3.)).flex_shrink_0().child(symbol("app-link", t.foreground)))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .min_w_0()
                    .max_w(px(260.))
                    .gap(px(2.))
                    .child(
                        div()
                            .text_size(px(12.))
                            .line_height(px(15.))
                            .line_clamp(2)
                            .font_weight(FontWeight::MEDIUM)
                            .child(title),
                    )
                    .child(caption::path(notice.address.clone(), id, t, 1., live)),
            )
            .child(button("Always Open", Action::Always))
            .child(button("Open", Action::Open))
            .child(
                div()
                    .id("dismiss-link")
                    .relative()
                    .size(px(22.))
                    .flex_shrink_0()
                    .rounded_full()
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_color(t.secondary)
                    .text_size(px(16.))
                    .child("×")
                    .when(live, |d| {
                        d.cursor_pointer()
                            .hover(|s| s.bg(t.hover_fill()))
                            .child(self.tips.anchor(
                                close,
                                self.tr("Dismiss Notice"),
                                self.prefs.shortcuts.display(AppCommand::DismissNotice, "Ctrl+Shift+."),
                            ))
                            .primary_action(close, cx, move |v, w, cx| {
                                v.link_action(id, Action::Dismiss, w, cx)
                            })
                    }),
            );
        Some(update_notice::layer(self.prefs.notifications.position, progress)
            .child(pill)
            .into_any_element())
    }
}

#[test]
fn link_drag_preserves_the_original_point_and_click_count_after_four_points() {
    let origin = gpui::point(px(20.), px(30.));
    let mut links = Links::default();
    links.press = Some(Press {
        pane: Uuid::new_v4(),
        point: origin,
        clicks: 2,
        url: Url::parse("https://example.test/").unwrap(),
    });
    assert!(links.drag(origin + gpui::point(px(0.), px(4.))).is_none());
    let moved = origin + gpui::point(px(3.), px(3.));
    let press = links.drag(moved).unwrap();
    assert_eq!(press.point, origin);
    assert_eq!(press.clicks, 2);
    assert!(links.drag(moved).is_none());
}

#[test]
fn outgoing_link_actions_cannot_consume_the_new_notice() {
    let mut links = Links::default();
    let current = Uuid::new_v4();
    links.request = Some(Request {
        id: current,
        press: Press {
            pane: Uuid::new_v4(),
            point: Default::default(),
            clicks: 1,
            url: Url::parse("fuguefixture://project/check").unwrap(),
        },
        handler: "Editor.exe".into(),
    });
    assert!(links.take_request(Uuid::new_v4()).is_none());
    assert_eq!(links.take_request(current).unwrap().id, current);
    assert!(links.take_request(current).is_none());
}

#[test]
fn mouse_tracking_uses_an_arrow_until_shift_selects_text() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let style = |shift| pointer(pane.mouse_tracking(), gpui::Modifiers { shift, ..Default::default() });
    assert_eq!(style(false), gpui::CursorStyle::IBeam);
    pane.fixture_output(b"\x1b[?1006h");
    assert_eq!(style(false), gpui::CursorStyle::IBeam);
    for mode in [1000, 1002, 1003] {
        pane.fixture_output(format!("\x1b[?{mode}h").as_bytes());
        assert_eq!(style(false), gpui::CursorStyle::Arrow);
        assert_eq!(style(true), gpui::CursorStyle::IBeam);
        pane.fixture_output(format!("\x1b[?{mode}l").as_bytes());
        assert_eq!(style(false), gpui::CursorStyle::IBeam);
    }
}

#[test]
fn only_the_twelve_point_scroll_track_masks_links() {
    let grid = TerminalCanvasMetrics {
        cols: 100, rows: 20, cell_w: 8., line_h: 16., ..Default::default()
    };
    let rail = history::Rail::default();
    rail.set(gpui::Bounds::new(gpui::point(px(788.), px(50.)), gpui::size(px(12.), px(260.))));
    let at = |x, y| link_cell(grid, Some(&rail), gpui::point(px(x), px(y)));
    assert_eq!(at(785., 64.), Some((98, 4)));
    assert_eq!(at(790., 48.), Some((98, 3)));
    assert_eq!(at(790., 64.), None);
    assert_eq!(at(790., 314.), Some((98, 19)));
}

#[test]
fn link_hover_expires_on_output_and_scroll_and_includes_the_fractional_row() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let mut cache = Hover::default();
    let mut url = |row| cache.resolve(&pane, (1, row)).map(|s| s.to_string());
    assert_eq!(url(0), None);
    pane.fixture_output(b"https://example.test/first");
    assert_eq!(url(0).as_deref(), Some("https://example.test/first"));
    pane.fixture_output(b"\r\x1b[K\x1b]8;;https://example.test/second\x1b\\link\x1b]8;;\x1b\\");
    assert_eq!(url(0).as_deref(), Some("https://example.test/second"));
    pane.fixture_output(b"\r\nnext\x1b[24;1H\r\nhttps://example.test/last");
    assert_eq!(url(0), None);
    assert_eq!(url(24), None);
    pane.wheel(0.25, true, Default::default(), Default::default());
    assert_eq!(url(0).as_deref(), Some("https://example.test/second"));
    assert_eq!(url(24).as_deref(), Some("https://example.test/last"));
    pane.scroll_to(1);
    assert_eq!(url(24), None);
    pane.scroll_to(0);
    assert_eq!(url(24), None);
}

#[test]
fn url_validation_blocks_unsafe_or_ambiguous_targets() {
    for bad in [
        "file:///C:/run.exe",
        "file://server/share",
        "javascript:alert(1)",
        "ssh://host",
        "cmd:\\foo",
        "C:/run.exe",
        "http://a:0",
        "https://x/%0Dfoo",
        "https://x/%zz",
        "https://x/\u{202e}foo",
        "https://user:pass@example.net",
    ] {
        assert!(valid_uri(bad).is_none(), "{bad}")
    }
    for good in [
        "https://example.net/a%20b",
        "mailto:a@example.net",
        "vscode://file/path",
        "fugue://example.org/test",
    ] {
        assert!(valid_uri(good).is_some(), "{good}")
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(super) fn verify_link_press(&mut self, cx: &mut Context<Self>) -> bool {
        let pane = self.focused_pane().unwrap();
        let rows = pane
            .snapshot_lines(&self.selected_theme(), self.prefs.terminal_colors)
            .0;
        let Some(cell) = rows.iter().enumerate().rev().find_map(|(y, line)| {
            let text = line.cells.iter().map(|c| c.ch).collect::<String>();
            let start = text.find("fuguefixture://project/check")?;
            Some((text[..start].chars().count() + 3, y))
        }) else {
            return false;
        };
        if pane.link_at(cell).as_deref() != Some("fuguefixture://project/check") {
            return false;
        }
        let Some(metrics) = self.pane_metrics.get(&pane.id) else { return false };
        let m = *metrics.lock().unwrap();
        let Some(row) = cell.1.checked_sub(m.first_row) else { return false };
        let position = gpui::point(
            px(m.origin_x + (cell.0 as f32 + 0.5) * m.cell_w),
            px(m.origin_y + (row as f32 + 0.5 - m.fraction) * m.line_h),
        );
        if m.hit(position.x.into(), position.y.into()) != Some(cell) {
            return false;
        }
        let modifiers = gpui::Modifiers {
            control: true,
            ..Default::default()
        };
        let down = MouseDownEvent {
            position,
            modifiers,
            ..Default::default()
        };
        let up = MouseUpEvent {
            position,
            modifiers,
            ..Default::default()
        };
        assert!(!self.press_link(pane.id, cell, &MouseDownEvent::default()));
        self.prefs.behavior.links = LinkPolicy::Never;
        assert!(self.press_link(pane.id, cell, &down));
        self.release_link(pane.id, cell, &up, cx);
        assert!(self.links.request.is_none());
        self.prefs.behavior.links = LinkPolicy::Ask;
        assert!(self.press_link(pane.id, cell, &down));
        self.release_link(
            pane.id,
            cell,
            &MouseUpEvent {
                position: position + gpui::point(px(8.), px(0.)),
                ..up.clone()
            },
            cx,
        );
        assert!(self.links.request.is_none());
        assert!(self.press_link(pane.id, cell, &down));
        self.release_link(pane.id, cell, &MouseUpEvent { position, ..Default::default() }, cx);
        assert!(self.links.request.is_none());
        assert!(self.press_link(pane.id, cell, &down));
        self.release_link(pane.id, cell, &up, cx);
        assert!(self.links.request.as_ref().is_some_and(|r| self.valid_request(r)));
        true
    }
}

#[cfg(all(windows, test))]
#[test]
fn explorer_reveal_only_accepts_local_file_links() {
    assert_eq!(
        local_link_path("file:///C:/Fugue/test%20file.txt").unwrap(),
        std::path::PathBuf::from(r"C:\Fugue\test file.txt")
    );
    for uri in [
        "file://server/share/script",
        "file:////server/share",
        "file:///C:/path%00",
        "file:///C:/path%22",
        "file:///C:/path:stream",
        "https://example.org",
    ] {
        assert!(local_link_path(uri).is_none(), "{uri}");
    }
}
