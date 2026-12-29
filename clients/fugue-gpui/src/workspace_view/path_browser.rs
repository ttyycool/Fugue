//! A transient native panel anchored to the focused terminal's caret.
use super::path_catalog::{self as catalog, Entry};
use super::*;
use crate::theme::ThemeColors;
use gpui::{point, size, Bounds, WindowHandle};
use std::path::PathBuf;
use std::sync::{atomic::AtomicBool, Weak};

const WIDTH: f32 = 360.;
const HEIGHT: f32 = 330.;
const DEBOUNCE: Duration = Duration::from_millis(35);

const ROW: f32 = 24.;
const VIEW: f32 = 264.;
const TRACK: f32 = VIEW - 4.;
const FADE_DELAY: Duration = Duration::from_millis(650);
const FADE_TIME: f32 = 0.2;

#[derive(Clone, Copy, Debug)]
struct Thumb {
    top: f32,
    size: f32,
    limit: f32,
}

impl Thumb {
    fn new(count: usize, offset: f32) -> Option<Self> {
        let total = count as f32 * ROW;
        let limit = total - VIEW;
        if limit <= 0. {
            return None;
        }
        let size = (TRACK * VIEW / total).max(20.);
        let top = 2. + (TRACK - size) * (-offset / limit).clamp(0., 1.);
        Some(Self { top, size, limit })
    }

    fn offset(self, delta: f32) -> f32 {
        -self.limit * ((self.top - 2. + delta) / (TRACK - self.size)).clamp(0., 1.)
    }
}

fn position(x: f32, y: f32, line: f32, work: [f32; 4]) -> (f32, f32) {
    let [left, top, right, bottom] = work;
    let below = y + line + 5.;
    let py = if below + HEIGHT <= bottom {
        below
    } else {
        y - HEIGHT - 5.
    };
    (
        x.clamp(left, (right - WIDTH).max(left)),
        py.clamp(top, (bottom - HEIGHT).max(top)),
    )
}

fn panel_bounds(w: &Window, metrics: TerminalCanvasMetrics, cx: &gpui::App) -> Bounds<Pixels> {
    let mut base = w.bounds().origin;
    let visible = w.display(cx).map(|d| d.bounds()).unwrap_or(w.bounds());
    let mut work = [
        visible.left().into(),
        visible.top().into(),
        visible.right().into(),
        visible.bottom().into(),
    ];
    #[cfg(windows)]
    {
        use raw_window_handle::{HasWindowHandle, RawWindowHandle};
        use windows_sys::Win32::{
            Foundation::POINT,
            Graphics::Gdi::{
                ClientToScreen, GetMonitorInfoW, MonitorFromWindow, MONITORINFO,
                MONITOR_DEFAULTTONEAREST,
            },
        };
        if let Ok(handle) = HasWindowHandle::window_handle(w) {
            if let RawWindowHandle::Win32(raw) = handle.as_raw() {
                let hwnd = raw.hwnd.get() as _;
                let scale = w.scale_factor();
                let mut origin = POINT { x: 0, y: 0 };
                let mut info: MONITORINFO = unsafe { std::mem::zeroed() };
                info.cbSize = std::mem::size_of_val(&info) as u32;
                unsafe {
                    if ClientToScreen(hwnd, &mut origin) != 0 {
                        base = point(px(origin.x as f32 / scale), px(origin.y as f32 / scale));
                    }
                    if GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut info)
                        != 0
                    {
                        let rect = info.rcWork;
                        work = [rect.left, rect.top, rect.right, rect.bottom]
                            .map(|n| n as f32 / scale);
                    }
                }
            }
        }
    }
    let (col, row) = metrics.cursor;
    let x = f32::from(base.x) + metrics.origin_x + metrics.cell_w * col.min(metrics.cols) as f32;
    let y = f32::from(base.y)
        + metrics.origin_y
        + metrics.line_h * (row.min(metrics.rows.saturating_sub(1)) as f32 - metrics.fraction);
    let (left, top) = position(x, y, metrics.line_h, work);
    Bounds::new(point(px(left), px(top)), size(px(WIDTH), px(HEIGHT)))
}

fn insertion(row: &Entry, program: &str) -> Option<String> {
    let shell = program.rsplit(['\\', '/']).next()?.to_ascii_lowercase();
    let shell = shell.trim_end_matches(".exe");
    // A POSIX path is not absolute according to Windows. Never resolve it
    // locally. Quote the one argument for the target shell, including '/'.
    if let Some(path) = row.path.to_str().filter(|s| s.starts_with('/')) {
        if path.chars().any(char::is_control) {
            return None;
        }
        let end = if row.directory && !path.ends_with('/') {
            "/"
        } else {
            ""
        };
        let quoted = if matches!(shell, "pwsh" | "powershell") {
            if path.contains(['‘', '’', '‚', '‛']) {
                return None;
            }
            path.replace('\'', "''")
        } else {
            path.replace('\'', "'\\''")
        };
        return Some(format!("'{quoted}{end}'"));
    }
    // An unquoted home prefix expands in PowerShell. A quoted tilde
    // would be literal, so quote the full native path when needed.
    if matches!(shell, "pwsh" | "powershell")
        && row
            .input
            .chars()
            .all(|c| c.is_alphanumeric() || "~_./\\:-".contains(c))
    {
        return Some(row.input.clone());
    }
    let mut text = super::paste_ui::dropped_paths(std::slice::from_ref(&row.path), program)?;
    text.pop(); // Insert Path leaves the caret adjacent to the inserted argument.
                // Append outside quotes so cmd programs do not interpret a final backslash
                // as escaping the closing quote.
    if row.directory
        && !row
            .path
            .as_os_str()
            .to_string_lossy()
            .ends_with(['/', '\\'])
    {
        if shell == "cmd" {
            text.push('\\');
        } else {
            text.insert(text.len() - 1, std::path::MAIN_SEPARATOR);
        }
    }
    Some(text)
}

pub(super) struct Panel {
    owner: gpui::WeakEntity<FugueWorkspace>,
    parent: WindowHandle<FugueWorkspace>,
    target: Weak<TerminalPane>,
    tab: Uuid,
    placement: (TabStyle, bool),
    base: PathBuf,
    home: PathBuf,
    host: Option<catalog::Host>,
    failed: bool,
    focus: FocusHandle,
    line: settings_line::Line,
    query: String,
    pub(super) rows: Vec<Entry>,
    pub(super) selected: usize,
    pub(super) loading: bool,
    cancelled: Arc<AtomicBool>,
    task: Option<gpui::Task<()>>,
    blink: settings_line::CaretTimer,
    scroll: gpui::UniformListScrollHandle,
    pressed_row: Option<usize>,
    grip: Option<(Thumb, Pixels)>,
    scrolled: Option<std::time::Instant>,
    fade: Option<gpui::Task<()>>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) visible_rows: Range<usize>,
    recent: bool,
    theme: ThemeColors,
    language: Language,
    closing: bool,
}

impl Drop for Panel {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }
}

impl FugueWorkspace {
    pub(super) fn can_insert_path(&self) -> bool {
        self.can_paste_into_pane()
            && self
                .active_session()
                .is_some_and(|s| match s.remote_host_id {
                    None => s
                        .client
                        .as_ref()
                        .is_none_or(|client| client.host_id.is_none()),
                    Some(_) => catalog::Host::for_session(s).is_some(),
                })
    }
    pub(super) fn can_paste_into_pane(&self) -> bool {
        self.close_prompt.is_none()
            && self.paste_prompt.is_none()
            && self.focused_pane().is_some_and(|p| p.accepts_input())
    }
    pub(super) fn dismiss_path_panel(&mut self, cx: &mut Context<Self>) -> bool {
        let Some(handle) = self.path_panel.take() else {
            return false;
        };
        let active = handle.read(cx).is_ok();
        if active {
            cx.defer(move |cx| {
                let _ = handle.update(cx, |panel, w, cx| panel.close(false, w, cx));
            });
        }
        active
    }
    pub(super) fn insert_path(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        if self.dismiss_path_panel(cx) || !self.can_insert_path() {
            return;
        }
        let Some(session) = self.active_session() else {
            return;
        };
        let tab = session.selected_tab;
        let Some(pane) = session.focused_pane() else {
            return;
        };
        let Some(metrics) = self
            .pane_metrics
            .get(&pane.id)
            .and_then(|v| v.lock().ok().map(|v| *v))
        else {
            return;
        };
        let Some(parent) = w.window_handle().downcast::<FugueWorkspace>() else {
            return;
        };
        let home = dirs::home_dir().unwrap_or_else(|| std::env::current_dir().unwrap_or_default());
        let directory = PathBuf::from(pane.cwd.lock().unwrap().clone());
        let host = catalog::Host::for_session(session);
        let base = if host.is_some() || directory.is_absolute() {
            directory
        } else {
            home.clone()
        };
        let bounds = panel_bounds(w, metrics, cx);
        // The native popup is anchored to this layout's cursor position.
        // WorkspaceModel.refreshChromeGeometry dismisses it on a tab-style
        // or visibility change, even when the same pane stays focused.
        let placement = (self.prefs.tab_style, self.prefs.sidebar_visible);
        let target = Arc::downgrade(&pane);
        self.filter_focused = false;
        self.dismiss_activity_panel();
        self.tab_preview.clear();
        self.tips.interrupt(None);
        self.overlay = ActiveOverlay::None;
        self.sequence = None;
        self.ime_preedit = None;
        let owner = cx.weak_entity();
        w.defer(cx, move |w, cx| {
            let Some(entity) = owner.upgrade() else {
                return;
            };
            let current = entity.read(cx);
            if placement != (current.prefs.tab_style, current.prefs.sidebar_visible)
                || !current.focused_pane().is_some_and(|p| target.ptr_eq(&Arc::downgrade(&p)))
            {
                return;
            }
            let options = gpui::WindowOptions {
                window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
                display_id: w.display(cx).map(|d| d.id()),
                kind: gpui::WindowKind::PopUp,
                window_background: gpui::WindowBackgroundAppearance::Transparent,
                titlebar: None,
                focus: true,
                is_resizable: false,
                is_minimizable: false,
                is_movable: false,
                window_min_size: Some(bounds.size),
                ..Default::default()
            };
            let result = cx.open_window(options, |w, cx| {
                cx.new(|cx| {
                    let focus = cx.focus_handle();
                    focus.focus(w);
                    install_close_handler(w, cx);
                    #[cfg(windows)]
                    let _ = crate::terminal::ime::install(w);
                    // Escape, insertion and focus loss close the popup itself.
                    // Only forget this instance, never a new popup opened
                    // while the previous native window was being destroyed.
                    let id = w.window_handle().window_id();
                    let workspace = entity.downgrade();
                    cx.on_release(move |_: &mut Panel, cx| {
                        cx.defer(move |cx| {
                            let _ = workspace.update(cx, |v, cx| {
                                if v.path_panel.is_some_and(|panel| panel.window_id() == id) {
                                    v.path_panel = None;
                                    cx.notify();
                                }
                            });
                        });
                    })
                    .detach();
                    cx.observe_window_activation(w, |v: &mut Panel, w, cx| {
                        if !w.is_window_active() {
                            v.close(false, w, cx);
                        }
                    })
                    .detach();
                    cx.observe_release_in(&entity, w, |v: &mut Panel, _, w, cx| {
                        v.close(false, w, cx)
                    })
                    .detach();
                    cx.observe_in(&entity, w, |v: &mut Panel, owner, w, cx| {
                        let state = owner.read(cx);
                        if !v.valid(state) {
                            v.close(false, w, cx);
                            return;
                        }
                        let (recent, theme, language) = (
                            state.prefs.show_recent_paths,
                            state.theme(),
                            state.prefs.language,
                        );
                        if v.recent != recent {
                            v.recent = recent;
                            v.reload(false, cx);
                        }
                        if v.theme != theme || v.language != language {
                            v.theme = theme;
                            v.language = language;
                            cx.notify();
                        }
                    })
                    .detach();
                    let state = entity.read(cx);
                    let mut panel = Panel {
                        owner,
                        parent,
                        target,
                        tab,
                        placement,
                        base,
                        home,
                        host,
                        failed: false,
                        focus,
                        query: String::new(),
                        line: Default::default(),
                        rows: vec![],
                        selected: 0,
                        loading: true,
                        cancelled: Default::default(),
                        task: None,
                        blink: Default::default(),
                        scroll: Default::default(),
                        pressed_row: None,
                        grip: None,
                        scrolled: None,
                        fade: None,
                        #[cfg(all(windows, feature = "visual-tests"))]
                        visible_rows: 0..0,
                        closing: false,
                        recent: state.prefs.show_recent_paths,
                        theme: state.theme(),
                        language: state.prefs.language,
                    };
                    panel.line.focus("", false);
                    panel.reload(false, cx);
                    panel
                })
            });
            match result {
                Ok(handle) => entity.update(cx, |v, cx| {
                    v.path_panel = Some(handle);
                    cx.notify();
                }),
                Err(err) => tracing::warn!("Failed to open Insert Path: {err}"),
            }
        });
    }
}

impl Panel {
    fn valid(&self, owner: &FugueWorkspace) -> bool {
        owner.can_insert_path()
            && self.placement == (owner.prefs.tab_style, owner.prefs.sidebar_visible)
            && matches!(owner.overlay, ActiveOverlay::None)
            && owner.active_session().is_some_and(|s| {
                s.selected_tab == self.tab
                    && match &self.host {
                        Some(host) => host.matches(s),
                        None => s.remote_host_id.is_none(),
                    }
            })
            && owner
                .focused_pane()
                .is_some_and(|p| self.target.ptr_eq(&Arc::downgrade(&p)))
    }
    fn close(&mut self, restore: bool, w: &mut Window, cx: &mut Context<Self>) {
        if self.closing {
            return;
        }
        self.closing = true;
        self.cancelled.store(true, Ordering::Relaxed);
        self.task = None;
        self.fade = None;
        self.blink.stop();
        if restore {
            let parent = self.parent;
            cx.defer(move |cx| {
                let _ = parent.update(cx, |v, w, cx| {
                    v.focus_handle.focus(w);
                    w.activate_window();
                    cx.notify();
                });
            });
        }
        close_native(w, cx);
    }
    fn reload(&mut self, delay: bool, cx: &mut Context<Self>) {
        self.cancelled.store(true, Ordering::Relaxed);
        self.cancelled = Arc::new(AtomicBool::new(false));
        let token = self.cancelled.clone();
        let (base, home, query) = (self.base.clone(), self.home.clone(), self.query.clone());
        let recent = self.recent && query.is_empty();
        let host = self.host.clone();
        self.failed = false;
        // A mouse-up from the previous query cannot pick a replacement
        // occupying the same row number.
        self.pressed_row = None;
        self.grip = None;
        self.scrolled = None;
        self.fade = None;
        self.loading = true;
        if !delay {
            self.rows.clear();
        }
        self.task = Some(cx.spawn(async move |weak, cx| {
            if delay {
                cx.background_executor().timer(DEBOUNCE).await;
                if token.load(Ordering::Relaxed) {
                    return;
                }
                let _ = weak.update(cx, |v, cx| {
                    v.rows.clear();
                    cx.notify();
                });
            }
            let stop = token.clone();
            let result = cx
                .background_executor()
                .spawn(async move {
                    let cancelled = || stop.load(Ordering::Relaxed);
                    if let Some(host) = host {
                        return host.scan(
                            &base.to_string_lossy(),
                            &query,
                            false,
                            recent,
                            cancelled,
                        );
                    }
                    let history = if recent { catalog::recent() } else { vec![] };
                    Some(catalog::scan(
                        &base, &home, &query, &history, false, cancelled,
                    ))
                })
                .await;
            let _ = weak.update(cx, |v, cx| {
                if token.load(Ordering::Relaxed) || v.closing {
                    return;
                }
                v.failed = result.is_none();
                v.rows = result.unwrap_or_default();
                v.loading = false;
                v.selected = 0;
                v.scroll = Default::default();
                cx.notify();
            });
        }));
        cx.notify();
    }
    pub(super) fn suffix(&self) -> String {
        let end = self.query.len();
        if self.loading
            || self.line.marked(&self.query).is_some()
            || self.line.selected(&self.query) != (end..end)
        {
            return String::new();
        }
        self.rows
            .get(self.selected)
            .map(|e| e.suffix(&self.query))
            .unwrap_or_default()
    }
    fn complete(&mut self, cx: &mut Context<Self>) {
        if self.loading {
            return;
        }
        if let Some(row) = self.rows.get(self.selected) {
            self.line.focus(&self.query, true);
            self.line.commit(&mut self.query, None, &row.input, false);
            self.reload(false, cx);
        }
    }
    fn submit(&mut self, index: usize, w: &mut Window, cx: &mut Context<Self>) {
        if self.loading || self.closing || self.line.marked(&self.query).is_some() {
            return;
        }
        let Some(row) = self.rows.get(index) else {
            return;
        };
        let _ = self.owner.update(cx, |owner, cx| {
            if !self.valid(owner) {
                return;
            }
            let Some(pane) = self.target.upgrade() else {
                return;
            };
            let input = insertion(row, &pane.program_name.lock().unwrap());
            if input.is_some_and(|s| pane.paste(&s, false)) {
                if let Some(host) = &self.host {
                    host.remember(&row.path, true);
                } else {
                    catalog::update_recent(&row.path, true);
                }
                owner.retain_local_drag(None);
                owner.copy_shine.remove(&pane.id);
            } else {
                owner.status_toast = Some((
                    owner.tr("Could not insert this path.").to_string(),
                    std::time::Instant::now(),
                ));
            }
            cx.notify();
        });
        self.close(true, w, cx);
    }
    fn row_offset(&self) -> f32 {
        self.scroll.0.borrow().base_handle.offset().y.into()
    }

    fn set_row_offset(&self, y: f32) {
        self.scroll
            .0
            .borrow()
            .base_handle
            .set_offset(point(px(0.), px(y)));
    }

    fn show_thumb(&mut self, cx: &mut Context<Self>) {
        if self.loading || Thumb::new(self.rows.len(), 0.).is_none() {
            return;
        }
        self.scrolled = Some(std::time::Instant::now());
        self.fade = Some(cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(FADE_DELAY).await;
            let _ = weak.update(cx, |_, cx| cx.notify());
        }));
        cx.notify();
    }

    fn drag_thumb(&mut self, y: Pixels) {
        if let Some((thumb, origin)) = self.grip {
            self.set_row_offset(thumb.offset((y - origin).into()));
        }
    }

    fn scrollbar(&self, w: &mut Window, cx: &Context<Self>) -> Option<gpui::AnyElement> {
        let age = self
            .scrolled?
            .elapsed()
            .saturating_sub(FADE_DELAY)
            .as_secs_f32();
        let held = self.grip.is_some();
        if !held && age >= FADE_TIME {
            return None;
        }
        if !held && age > 0. {
            w.request_animation_frame();
        }
        let alpha = if held {
            0.68
        } else {
            0.48 * (1. - age / FADE_TIME)
        };
        let thumb = Thumb::new(self.rows.len(), self.row_offset())?;
        let color = if self.theme.dark {
            gpui::white()
        } else {
            gpui::black()
        };
        Some(
            div()
                .absolute()
                .top(px(41. + thumb.top))
                .right(px(6.))
                .w(px(11.))
                .h(px(thumb.size))
                .occlude()
                .px(px(if held { 1. } else { 2.5 }))
                .child(div().size_full().rounded_full().bg(color.opacity(alpha)))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                        cx.stop_propagation();
                        v.pressed_row = None;
                        v.grip = Some((thumb, e.position.y));
                        cx.notify();
                    }),
                )
                .into_any_element(),
        )
    }

    fn key(&mut self, event: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let key = &event.keystroke;
        let stroke = crate::shortcuts::stroke(key);
        let command = self.owner.upgrade().and_then(|owner| {
            let workspace = owner.read(cx);
            match workspace.prefs.shortcuts.lookup(&stroke)?.command {
                AppCommand::InsertPath => Some(AppCommand::InsertPath),
                AppCommand::GoToDirectory
                    if self.valid(workspace) && workspace.can_open_directory() =>
                {
                    Some(AppCommand::GoToDirectory)
                }
                _ => None,
            }
        });
        if let Some(command) = command {
            if !event.is_held {
                if command == AppCommand::InsertPath {
                    self.close(true, w, cx);
                } else {
                    // This popup owns keyboard focus. Route to the workspace
                    // after the event, only if this is still its current popup.
                    let parent = self.parent;
                    let id = w.window_handle().window_id();
                    cx.defer(move |cx| {
                        let _ = parent.update(cx, |owner, w, cx| {
                            if owner.path_panel.is_some_and(|p| p.window_id() == id)
                                && owner.can_open_directory()
                            {
                                owner.execute_command(command, w, cx);
                                owner.focus_handle.focus(w);
                                w.activate_window();
                            }
                        });
                    });
                }
            }
            cx.stop_propagation();
            return;
        }
        match stroke.as_str() {
            "escape" => self.close(true, w, cx),
            "enter" => self.submit(self.selected, w, cx),
            "up" | "down" => {
                if !self.loading && !self.rows.is_empty() {
                    self.selected = if stroke == "up" {
                        self.selected.saturating_sub(1)
                    } else {
                        (self.selected + 1).min(self.rows.len() - 1)
                    };
                    let top = self.selected as f32 * ROW;
                    let old = self.row_offset();
                    let offset = old.clamp(-top, VIEW - top - ROW);
                    if offset != old {
                        self.set_row_offset(offset);
                        self.show_thumb(cx);
                    }
                }
            }
            "tab" => self.complete(cx),
            "right" if !self.suffix().is_empty() => self.complete(cx),
            "ctrl-backspace"
                if !self.loading && self.rows.get(self.selected).is_some_and(|r| r.recent) =>
            {
                let path = &self.rows[self.selected].path;
                if let Some(host) = &self.host {
                    host.remember(path, false);
                } else {
                    catalog::update_recent(path, false);
                }
                self.reload(false, cx);
            }
            _ => match self.line.key(&mut self.query, key, false, cx) {
                Some(true) => self.reload(true, cx),
                Some(false) => (),
                None => return,
            },
        }
        cx.stop_propagation();
        cx.notify();
    }
}

impl EntityInputHandler for Panel {
    fn text_for_range(
        &mut self,
        r: Range<usize>,
        adjust: &mut Option<Range<usize>>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<String> {
        Some(self.line.substring(&self.query, r, adjust))
    }
    fn selected_text_range(
        &mut self,
        _: bool,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        Some(self.line.platform_selection(&self.query))
    }
    fn marked_text_range(
        &self,
        _window: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Range<usize>> {
        #[cfg(windows)]
        if crate::terminal::ime::ended(_window) {
            return None;
        }
        self.line.marked(&self.query)
    }
    fn unmark_text(&mut self, _window: &mut Window, cx: &mut Context<Self>) {
        #[cfg(windows)]
        crate::terminal::ime::disarm(_window);
        self.line.blur();
        cx.notify();
    }
    fn replace_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        text: &str,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        crate::terminal::ime::disarm(_window);
        if text.is_empty() && range.is_none() {
            self.line.blur();
            cx.notify();
            return;
        }
        self.line.commit(&mut self.query, range, text, false);
        self.reload(true, cx);
    }
    fn replace_and_mark_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        text: &str,
        sel: Option<Range<usize>>,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        if text.is_empty() {
            crate::terminal::ime::disarm(_window);
        } else {
            crate::terminal::ime::watch_end(_window, cx);
        }
        self.line.mark(&self.query, range, text, sel);
        cx.notify();
    }
    fn bounds_for_range(
        &mut self,
        r: Range<usize>,
        bounds: Bounds<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
        self.line.platform_bounds(&self.query, r).or(Some(bounds))
    }
    fn character_index_for_point(
        &mut self,
        p: Point<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<usize> {
        self.line.platform_hit(&self.query, p)
    }
}

pub(super) fn icon(folder: bool, color: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let p = |x, y| b.origin + point(px(x), px(y));
            let mut shape = gpui::PathBuilder::stroke(px(1.15));
            if folder {
                shape.move_to(p(1., 5.8));
                shape.line_to(p(1., 3.8));
                shape.curve_to(p(2.4, 2.6), p(1., 2.6));
                shape.line_to(p(6., 2.6));
                shape.line_to(p(7.7, 4.3));
                shape.line_to(p(13.7, 4.3));
                shape.curve_to(p(15., 5.6), p(15., 4.3));
                shape.line_to(p(15., 12.2));
                shape.curve_to(p(13.5, 13.5), p(15., 13.5));
                shape.line_to(p(2.4, 13.5));
                shape.curve_to(p(1., 12.), p(1., 13.5));
                shape.line_to(p(1., 6.2));
                shape.line_to(p(15., 6.2));
            } else {
                shape.move_to(p(3., 2.2));
                shape.curve_to(p(4., 1.2), p(3., 1.2));
                shape.line_to(p(9., 1.2));
                shape.line_to(p(13., 5.2));
                shape.line_to(p(13., 13.7));
                shape.curve_to(p(12., 14.7), p(13., 14.7));
                shape.line_to(p(4., 14.7));
                shape.curve_to(p(3., 13.7), p(3., 14.7));
                shape.line_to(p(3., 2.2));
                shape.move_to(p(9., 1.2));
                shape.line_to(p(9., 5.2));
                shape.line_to(p(13., 5.2));
            }
            if let Ok(path) = shape.build() {
                w.paint_path(path, color);
            }
        },
    )
    .size(px(16.))
    .flex_none()
}

impl Render for Panel {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = self.theme;
        let next_caret = if !self.closing && workspace_active(w) {
            self.line.caret_phase().1
        } else {
            None
        };
        self.blink.schedule(next_caret, cx);
        let target = cx.entity();
        let focus = self.focus.clone();
        let field = div()
            .id("insert-path-field")
            .absolute()
            .top(px(11.))
            .left(px(11.))
            .right(px(11.))
            .h(px(22.))
            .flex()
            .items_center()
            .cursor_text()
            .child(self.line.field_with_suffix(
                &self.query,
                &caption::middle_label(
                    w,
                    &match &self.host {
                        Some(host) => host.seed(&self.base.to_string_lossy(), true),
                        None => {
                            catalog::directory_text(catalog::abbreviated(&self.base, &self.home))
                        }
                    },
                    13.,
                    332.,
                ),
                true,
                false,
                false,
                13.,
                t,
                self.suffix(),
            ))
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |b, _, w, cx| {
                        w.handle_input(&focus, ElementInputHandler::new(b, target), cx)
                    },
                )
                .absolute()
                .inset_0(),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, _, cx| {
                    v.line.down(&v.query, e);
                    cx.notify();
                }),
            );
        let tip = self
            .language
            .text("Recently used path. Press Ctrl+Backspace to remove from recents.");
        let rows = gpui::uniform_list(
            "insert-path-rows",
            self.rows.len(),
            cx.processor(move |panel, range: Range<usize>, w, cx| {
                #[cfg(all(windows, feature = "visual-tests"))]
                {
                    panel.visible_rows = range.clone();
                }
                range
                    .filter_map(|i| {
                        let row = panel.rows.get(i)?;
                        let active = panel.selected == i;
                        Some(
                            div()
                                .id(("path-row", i))
                                .w_full()
                                .h(px(ROW))
                                .flex()
                                .items_center()
                                .gap(px(7.))
                                .pl(px(7.))
                                .pr(px(8.))
                                .text_size(px(12.))
                                .line_height(px(17.))
                                .cursor_pointer()
                                .when(active, |d| {
                                    d.bg(t.accent_solid).text_color(t.accent_on_solid)
                                })
                                .when(row.recent, |d| {
                                    d.tooltip(move |_, cx| update_notice::detail(tip, t, cx))
                                })
                                .child(icon(
                                    row.directory,
                                    if active {
                                        t.accent_on_solid
                                    } else {
                                        t.secondary
                                    },
                                ))
                                .child(
                                    div()
                                        .truncate()
                                        .child(caption::middle_label(w, &row.name, 12., 310.)),
                                )
                                .on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(move |v, _, _, cx| {
                                        if !v.loading && v.line.marked(&v.query).is_none() {
                                            v.pressed_row = Some(i);
                                            v.selected = i;
                                            cx.notify();
                                        }
                                    }),
                                )
                                .on_mouse_up(
                                    MouseButton::Left,
                                    cx.listener(move |v, _, w, cx| {
                                        if v.pressed_row.take() == Some(i) {
                                            v.submit(i, w, cx);
                                        }
                                    }),
                                ),
                        )
                    })
                    .collect::<Vec<_>>()
            }),
        )
        .absolute()
        .top(px(41.))
        .left(px(5.))
        .right(px(5.))
        .h(px(VIEW))
        .track_scroll(self.scroll.clone())
        .on_scroll_wheel(cx.listener(|v, _, _, cx| v.show_thumb(cx)));
        div()
            .relative()
            .size_full()
            .track_focus(&self.focus)
            .bg(t.window_surface)
            .rounded(px(10.))
            .border_1()
            .border_color(t.border)
            .text_color(t.foreground)
            .child(field)
            .child(rows)
            .children(self.scrollbar(w, cx))
            .when(self.rows.is_empty(), |d| {
                d.child(
                    div()
                        .absolute()
                        .left(px(11.))
                        .top(px(65.))
                        .text_size(px(12.))
                        .text_color(t.secondary)
                        .child(self.language.text(if self.loading {
                            "Loading paths…"
                        } else if self.failed {
                            "Cannot read this folder on the remote host."
                        } else {
                            "No matching paths"
                        })),
                )
            })
            .child(
                div()
                    .absolute()
                    .left(px(11.))
                    .bottom(px(4.))
                    .text_size(px(10.5))
                    .text_color(t.tertiary)
                    .line_height(px(15.))
                    .child(
                        self.language
                            .text("↑↓ navigate · Tab complete · Enter insert · Ctrl+⌫ remove"),
                    ),
            )
            .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                if v.grip.is_some() && e.pressed_button == Some(MouseButton::Left) {
                    v.drag_thumb(e.position.y);
                    cx.notify();
                } else if e.pressed_button == Some(MouseButton::Left) && v.line.drag(&v.query, e) {
                    cx.notify();
                }
            }))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|v, e: &MouseUpEvent, _, cx| {
                    v.pressed_row = None;
                    v.line.release();
                    if v.grip.is_some() {
                        v.drag_thumb(e.position.y);
                        v.grip = None;
                        v.show_thumb(cx);
                    }
                }),
            )
            .on_key_down(cx.listener(|v, e, w, cx| v.key(e, w, cx)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn path_thumb_tracks_clamped_offsets_without_losing_the_grip() {
        assert!(Thumb::new(11, 0.).is_none());
        for count in [12, 20, 500] {
            let first = Thumb::new(count, 0.).unwrap();
            let last = Thumb::new(count, -first.limit).unwrap();
            assert_eq!(first.top, 2.);
            assert!((last.top + last.size - VIEW + 2.).abs() < 0.001);
            assert!(first.size >= 20.);
            assert_eq!(last.offset(500.), -first.limit);
            assert_eq!(first.offset(-500.), 0.);
            let mid = Thumb::new(count, -first.limit / 2.).unwrap();
            assert!((mid.offset(0.) + first.limit / 2.).abs() < 0.01);
        }
    }

    #[test]
    fn caret_position_clamps_to_work_area_and_flips_at_bottom() {
        let work = [-1920., 0., 0., 1040.];
        assert_eq!(position(-1750., 55., 15., work), (-1750., 75.));
        assert_eq!(position(-40., 980., 18., work), (-360., 645.));
        assert_eq!(
            position(-2000., 5., 14., [-1920., 0., 0., 250.]),
            (-1920., 0.)
        );
    }
    #[test]
    fn remote_unix_directory_is_one_argument_even_on_windows() {
        let row = Entry {
            path: "/srv/one's two/$HOME".into(),
            input: "/srv/one's two/$HOME/".into(),
            directory: true,
            name: "$HOME".into(),
            recent: false,
        };
        assert_eq!(
            insertion(&row, "/bin/zsh").unwrap(),
            "'/srv/one'\\''s two/$HOME/'"
        );
        assert_eq!(insertion(&row, "pwsh").unwrap(), "'/srv/one''s two/$HOME/'");
        assert_eq!(row.suffix("$H"), "OME/");
    }

    #[test]
    fn path_is_one_shell_argument_without_submit_or_added_space() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("a b's.txt");
        let row = Entry {
            path: file.clone(),
            input: file.to_string_lossy().into_owned(),
            directory: false,
            name: "".into(),
            recent: false,
        };
        assert_eq!(
            insertion(&row, "pwsh").unwrap(),
            format!("'{}'", file.display().to_string().replace('\'', "''"))
        );
        assert_eq!(
            insertion(&row, "cmd.exe").unwrap(),
            format!("\"{}\"", file.display())
        );
        let folder = Entry {
            directory: true,
            ..row.clone()
        };
        let quoted = file.display().to_string().replace('\'', "''");
        assert_eq!(
            insertion(&folder, "pwsh").unwrap(),
            format!("'{quoted}{}'", std::path::MAIN_SEPARATOR)
        );
        assert_eq!(
            insertion(&folder, "cmd").unwrap(),
            format!("\"{}\"\\", file.display())
        );
        let bad = Entry {
            path: dir.path().join("bad%name"),
            ..row
        };
        assert_eq!(insertion(&bad, "cmd"), None);
    }
}
