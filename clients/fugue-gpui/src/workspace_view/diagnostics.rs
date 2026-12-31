//! Standalone, single-instance Diagnostics utility. Its selection, scroll position
//! and sampling lifetime are independent of Settings and the terminal focus.
use super::developer_ui::Installation;
use super::*;
use crate::theme::ThemeColors;
use gpui::{point, WindowHandle};
use std::path::PathBuf;
mod gpu;
mod pairing;
mod presentation;
mod runtime;
mod selection;
mod stop;
mod update;
pub(super) use update::{observe as observe_updates, Update};
use stop::{Impact, Policy};
use presentation::{Indicator, Sheet};
pub(crate) use runtime::ProcessLog;
use runtime::{Service, Snapshot};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Page {
    Server,
    Binary,
    Gpu,
}
impl Page {
    const ALL: [Self; 3] = [Self::Server, Self::Binary, Self::Gpu];
    fn title(self) -> &'static str {
        match self {
            Self::Server => "Fugue Server",
            Self::Binary => "Fugue Binary",
            Self::Gpu => "GPU",
        }
    }
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Action {
    Start,
    Stop,
    Restart,
    Update,
    Clear,
}
impl Action {
    fn restarts(self) -> bool {
        matches!(self, Self::Restart | Self::Update)
    }

    fn label(self) -> &'static str {
        match self {
            Self::Start => "Start Server",
            Self::Stop => "Stop Server",
            Self::Restart => "Restart Server",
            Self::Update => "Update Server",
            Self::Clear => "Clear",
        }
    }
}

// Like FugueServerRuntime, bring up the server on app launch or when
// explicitly asked for a terminal. Status polling only ever connects.
pub(super) fn connect_for_launch() -> anyhow::Result<Arc<FugueClient>> {
    #[cfg(windows)]
    {
        let tools = Installation::inspect(&std::env::current_exe()?, String::new());
        let service = Service::new(tools.server);
        anyhow::ensure!(!service.isolated || crate::remote::dev_server_pipe().is_some(), "Isolated workspace");
        let (client, launched) = service.connect_or_start()?;
        if !launched && !service.isolated {
            server_window::ensure_tray();
        }
        Ok(client)
    }
    #[cfg(not(windows))]
    FugueClient::connect_local().map(|(client, _)| client)
}

/// Start only the companion belonging to this desktop's default local
/// endpoint. A separately managed daemon may use other launch options.
#[cfg(windows)]
pub(super) fn start_after_loss(dir: &str, socket: &str) -> anyhow::Result<()> {
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_SHUTTINGDOWN};
    if unsafe { GetSystemMetrics(SM_SHUTTINGDOWN) } != 0 {
        return Ok(());
    }
    let tools = Installation::inspect(&std::env::current_exe()?, String::new());
    let service = Service::new(tools.server);
    if !service.exe.is_file() || !service.pipe.eq_ignore_ascii_case(socket)
        || dir.is_empty() || std::fs::canonicalize(dir)? != std::fs::canonicalize(&service.dir)? {
        return Ok(());
    }
    service.perform_with_policy(Action::Start, 0, false)
}

#[cfg(not(windows))]
pub(super) fn start_after_loss(_: &str, _: &str) -> anyhow::Result<()> { Ok(()) }

fn frame_path() -> PathBuf {
    FuguePreferences::config_path().with_file_name("diagnostics-frame.json")
}
fn restore_frame(cx: &gpui::App) -> Option<gpui::Bounds<Pixels>> {
    let [x, y, width, height]: [f32; 4] =
        serde_json::from_slice(&std::fs::read(frame_path()).ok()?).ok()?;
    if !(680.0..=16384.).contains(&width) || !(420.0..=16384.).contains(&height) {
        return None;
    }
    // A removed monitor must never strand the traffic lights off-screen.
    cx.displays().into_iter().find_map(|screen| {
        let b = screen.bounds();
        if px(x) < b.origin.x
            || px(y) < b.origin.y
            || px(x + 140.) > b.origin.x + b.size.width
            || px(y + 52.) > b.origin.y + b.size.height
        {
            return None;
        }
        Some(gpui::Bounds::new(
            point(px(x), px(y)),
            gpui::size(px(width).min(b.size.width), px(height).min(b.size.height)),
        ))
    })
}
pub(super) struct Diagnostics {
    focus: FocusHandle,
    frame: Option<[f32; 4]>,
    subscription: gpui::Subscription,
    native_title: String,
    lights: TrafficLights,
    icon: crate::app_icon::WindowIcon,
    app_icon: crate::app_icon::Choice,
    theme: ThemeColors,
    language: Language,
    motion: Motion,
    pub(super) page: Page,
    pub(super) sidebar: f32,
    drag: Option<f32>,
    labels: std::cell::RefCell<selection::Selection>,
    tools: Installation,
    service: Service,
    snapshot: Snapshot,
    pub(super) hash: Option<String>,
    history: gpu::History,
    pub(super) sampled: bool,
    pub(super) pending: Option<(Action, u64)>,
    sheet: Option<Sheet>,
    checking: Option<gpui::Task<()>>,
    queued_update: Option<Update>,
    review_on_refusal: bool,
    busy_since: std::time::Instant,
    pub(super) busy: Option<Action>,
    pub(super) copied: bool,
    error: Option<String>,
    worker: Option<gpui::Task<()>>,
    feedback: Option<gpui::Task<()>>,
}
pub(super) fn managing_service(cx: &gpui::App) -> bool {
    handle(cx)
        .and_then(|h| h.read(cx).ok()?.busy)
        .is_some_and(|action| matches!(action, Action::Start | Action::Stop | Action::Restart | Action::Update))
}

pub(super) fn handle(cx: &gpui::App) -> Option<WindowHandle<Diagnostics>> {
    cx.windows()
        .into_iter()
        .find_map(|h| h.downcast::<Diagnostics>())
}
pub(super) fn show(
    owner: gpui::Entity<FugueWorkspace>,
    win: &mut Window,
    cx: &mut Context<FugueWorkspace>,
) {
    show_server(owner, None, win, cx);
}

pub(super) fn show_server(
    owner: gpui::Entity<FugueWorkspace>,
    update: Option<Update>,
    win: &mut Window,
    cx: &mut Context<FugueWorkspace>,
) {
    win.defer(cx, move |_, cx| {
        if let Some(h) = handle(cx) {
            if h.update(cx, |v, w, cx| {
                v.subscription = cx.observe(&owner, |v, owner, cx| v.sync(&owner, cx));
                v.sync(&owner, cx);
                if v.pending.is_none() && v.busy.is_none() && v.checking.is_none() {
                    v.select(Page::Server, w, cx);
                    v.queued_update = update.clone();
                }
                hotkey::show(w, cx);
            })
            .is_ok()
            {
                return;
            }
        }
        let bounds = restore_frame(cx)
            .unwrap_or_else(|| gpui::Bounds::centered(None, gpui::size(px(960.), px(600.)), cx));
        let result = cx.open_window(
            gpui::WindowOptions {
                window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
                titlebar: Some(gpui::TitlebarOptions {
                    title: Some("Fugue Server".into()),
                    appears_transparent: true,
                    traffic_light_position: Some(point(px(19.), px(19.))),
                }),
                window_min_size: Some(gpui::size(px(680.), px(420.))),
                ..Default::default()
            },
            |w, cx| cx.new(|cx| {
                let mut page = Diagnostics::new(&owner, w, cx);
                page.queued_update = update;
                page
            }),
        );
        if let Err(e) = result {
            tracing::error!("Opening Diagnostics: {e}");
        }
    });
}
impl Diagnostics {
    fn new(owner: &gpui::Entity<FugueWorkspace>, w: &mut Window, cx: &mut Context<Self>) -> Self {
        let focus = cx.focus_handle();
        focus.focus(w);
        install_close_handler(w, cx);
        cx.observe_window_activation(w, |v, w, cx| {
            if !w.is_window_active() {
                v.lights.reset();
                v.drag = None;
                v.labels.get_mut().release(None);
            }
            cx.notify();
        })
        .detach();
        cx.observe_window_bounds(w, |v, w, _| {
            if let gpui::WindowBounds::Windowed(b) = w.window_bounds() {
                v.frame = Some([
                    b.origin.x.into(),
                    b.origin.y.into(),
                    b.size.width.into(),
                    b.size.height.into(),
                ]);
            }
        })
        .detach();
        cx.on_release(|v, _| {
            if let Some(frame) = v.frame {
                let file = frame_path();
                if let Some(parent) = file.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                if let Ok(bytes) = serde_json::to_vec(&frame) {
                    let _ = std::fs::write(file, bytes);
                }
            }
        })
        .detach();
        let subscription = cx.observe(owner, |v, owner, cx| v.sync(&owner, cx));
        let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("Fugue.exe"));
        let tools = Installation::inspect(&exe, String::new());
        let workspace = owner.read(cx);
        let mut v = Self {
            focus,
            subscription,
            native_title: String::new(),
            frame: None,
            lights: Default::default(),
            icon: Default::default(),
            app_icon: workspace.prefs.app_icon,
            theme: workspace.theme(),
            language: workspace.prefs.language,
            motion: workspace.prefs.motion,
            page: Page::Server,
            sidebar: 148.,
            labels: Default::default(),
            drag: None,
            service: Service::new(tools.server.clone()),
            tools,
            snapshot: Default::default(),
            hash: None,
            history: Default::default(),
            sampled: false,
            pending: None,
            sheet: None,
            checking: None,
            queued_update: None,
            review_on_refusal: false,
            busy_since: std::time::Instant::now(),
            busy: None,
            copied: false,
            error: None,
            worker: None,
            feedback: None,
        };
        v.select(Page::Server, w, cx);
        v
    }
    fn sync(&mut self, owner: &gpui::Entity<FugueWorkspace>, cx: &mut Context<Self>) {
        let owner = owner.read(cx);
        let state = (
            owner.theme(),
            owner.prefs.language,
            owner.prefs.app_icon,
            owner.prefs.motion,
        );
        if (self.theme, self.language, self.app_icon, self.motion) != state {
            (self.theme, self.language, self.app_icon, self.motion) = state;
            cx.notify();
        }
    }
    fn tr(&self, key: &'static str) -> &'static str {
        self.language.text(key)
    }
    pub(super) fn select(&mut self, page: Page, _w: &mut Window, cx: &mut Context<Self>) {
        self.page = page;
        self.queued_update = None;
        self.review_on_refusal = false;
        *self.labels.get_mut() = Default::default();
        self.checking = None;
        self.pending = None;
        self.sheet = None;
        self.error = None;
        self.worker = None;
        self.history = Default::default();
        self.sampled = false;
        match page {
            Page::Server => self.refresh(cx),
            Page::Binary if self.hash.is_none() => {
                self.worker = Some(cx.spawn(async move |weak, cx| {
                    let result = cx
                        .background_executor()
                        .spawn(async move {
                            std::env::current_exe()
                                .ok()
                                .and_then(|path| runtime::digest(&path).ok())
                        })
                        .await;
                    let _ = weak.update(cx, |v, cx| {
                        v.hash = Some(result.unwrap_or_else(|| v.tr("Unavailable").to_owned()));
                        cx.notify();
                    });
                }));
            }
            Page::Binary => {}
            Page::Gpu => {
                self.worker = Some(cx.spawn(async move |weak, cx| {
                    let mut probe = gpu::Probe::default();
                    let mut first = true;
                    loop {
                        let (next, sample) = cx
                            .background_executor()
                            .spawn(async move {
                                let value = probe.sample();
                                (probe, value)
                            })
                            .await;
                        probe = next;
                        if !first
                            && weak
                                .update(cx, |v, cx| {
                                    v.sampled = true;
                                    if let Some(sample) = sample {
                                        v.history.add(sample);
                                    } else {
                                        v.history = Default::default();
                                    }
                                    cx.notify();
                                })
                                .is_err()
                        {
                            break;
                        }
                        first = false;
                        cx.background_executor().timer(Duration::from_secs(1)).await;
                    }
                }));
            }
        }
        cx.notify();
    }
    fn refresh(&mut self, cx: &mut Context<Self>) {
        if self.page != Page::Server || self.busy.is_some() {
            return;
        }
        let service = self.service.clone();
        self.worker = Some(cx.spawn(async move |weak, cx| {
            let mut client = None;
            // Read the log when the page opens or the user requests a
            // refresh. A monitor tick must not replace text during a drag.
            let mut reload_log = true;
            loop {
                let source = service.clone();
                let (next, snap) = cx
                    .background_executor()
                    .spawn(async move {
                        let snap = if reload_log {
                            source.refresh(&mut client)
                        } else {
                            source.status(&mut client)
                        };
                        (client, snap)
                    })
                    .await;
                client = next;
                if weak
                    .update(cx, |v, cx| {
                        if v.snapshot.pid() != snap.pid()
                            || v.snapshot.info["started_at_ms"] != snap.info["started_at_ms"]
                            || v.snapshot.update != snap.update
                        {
                            v.checking = None;
                            if matches!(v.pending, Some((Action::Restart | Action::Stop | Action::Update, _))) {
                                // A different process must get its own warning.
                                v.cancel(cx);
                            }
                        }
                        v.snapshot.apply(snap, reload_log);
                        if let Some(intent) = v.queued_update.take() {
                            if v.snapshot.update.as_ref() == Some(&intent) {
                                v.request(Action::Update, cx);
                            }
                        }
                        cx.notify();
                    })
                    .is_err()
                {
                    break;
                }
                reload_log = false;
                cx.background_executor().timer(Duration::from_secs(4)).await;
            }
        }));
    }
    pub(super) fn request(&mut self, a: Action, cx: &mut Context<Self>) {
        if self.busy.is_some() || self.checking.is_some() || self.pending.is_some() || self.page != Page::Server {
            return;
        }
        self.queued_update = None;
        let pid = self.snapshot.pid();
        self.error = None;
        match a {
            Action::Clear => {
                if !self.snapshot.logs.is_empty() {
                    self.run_action(a, pid, Policy::Confirmed, cx);
                }
            }
            Action::Start => self.run_action(a, pid, Policy::Confirmed, cx),
            Action::Update if self.snapshot.update.is_none() => return,
            Action::Restart | Action::Update if self.snapshot.survives_restart() => {
                self.run_action(a, pid, Policy::Preserve, cx)
            }
            Action::Stop | Action::Restart | Action::Update => {
                if pid == 0 {
                    return;
                }
                // Unlike an approved action, this read belongs to the page.
                // Closing the window, navigating away or Escape cancels it.
                let service = self.service.clone();
                self.checking = Some(cx.spawn(async move |weak, cx| {
                    let review = cx.background_executor()
                        .spawn(async move { service.impact(pid) }).await;
                    let _ = weak.update(cx, |v, cx| {
                        v.checking = None;
                        if v.page != Page::Server || v.snapshot.pid() != pid {
                            cx.notify();
                            return;
                        }
                        match review {
                            Ok(impact) => v.review(a, pid, impact, cx),
                            Err(error) => v.error = Some(format!("{error:#}")),
                        }
                        cx.notify();
                    });
                }));
            }
        }
        cx.notify();
    }

    fn review(&mut self, action: Action, pid: u64, impact: Impact, cx: &mut Context<Self>) {
        if let Some(policy) = impact.automatic(action) {
            self.run_action(action, pid, policy, cx);
        } else {
            self.ask(action, pid, impact);
        }
    }

    fn ask(&mut self, action: Action, pid: u64, impact: Impact) {
        self.drag = None;
        self.lights.reset();
        self.labels.get_mut().release(None);
        self.pending = Some((action, pid));
        self.sheet = Some(Sheet::open(action, impact));
    }

    fn cancel(&mut self, cx: &mut Context<Self>) {
        self.pending = None;
        if let Some(sheet) = self.sheet.as_mut() {
            sheet.dismiss();
        }
        cx.notify();
    }
    pub(super) fn confirm(&mut self, cx: &mut Context<Self>) {
        let Some((a, pid)) = self.pending.take() else {
            return;
        };
        self.cancel(cx);
        self.run_action(a, pid, Policy::Confirmed, cx);
    }
    fn run_action(&mut self, a: Action, pid: u64, policy: Policy, cx: &mut Context<Self>) {
        self.busy = Some(a);
        self.review_on_refusal = a.restarts() && policy == Policy::Preserve;
        let target = if a == Action::Update { self.snapshot.update.clone() } else { None };
        self.busy_since = std::time::Instant::now();
        self.worker = None;
        self.error = None;
        let service = self.service.clone();
        let restart = if a.restarts() && policy == Policy::Confirmed && !service.isolated {
            restore::restart::Restart::capture(pid, &self.snapshot.info, cx)
        } else {
            None
        };
        // A confirmed restart must finish even if the utility closes halfway through.
        cx.spawn(async move |weak, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { service.execute(a, pid, policy, target.as_ref(), restart.as_ref()) })
                .await;
            let _ = weak.update(cx, |v, cx| {
                v.busy = None;
                let review = std::mem::take(&mut v.review_on_refusal);
                match result {
                    Ok(Some(impact)) if review && v.page == Page::Server && v.snapshot.pid() == pid => {
                        v.ask(a, pid, impact);
                    }
                    Ok(None) if a == Action::Clear => v.snapshot.logs.clear(),
                    Err(error) if v.page == Page::Server => v.error = Some(format!("{error:#}")),
                    _ => {}
                }
                v.refresh(cx);
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }
    fn export(&mut self, copy: bool, cx: &mut Context<Self>) {
        let Some(hash) = &self.hash else { return };
        let text = runtime::report(&self.tools, hash, self.language);
        if copy {
            cx.write_to_clipboard(ClipboardItem::new_string(text));
            self.copied = true;
            self.feedback = Some(cx.spawn(async move |weak, cx| {
                cx.background_executor().timer(Duration::from_secs(2)).await;
                let _ = weak.update(cx, |v, cx| {
                    v.copied = false;
                    cx.notify();
                });
            }));
            cx.notify();
        } else {
            let dir = dirs::document_dir()
                .or_else(dirs::home_dir)
                .unwrap_or_default();
            let save = cx.prompt_for_new_path(&dir, Some("Fugue-Diagnostics.txt"));
            cx.spawn(async move |weak, cx| {
                let result = match save.await {
                    Ok(Ok(Some(path))) => cx
                        .background_executor()
                        .spawn(async move { std::fs::write(path, text).map_err(|e| e.to_string()) })
                        .await,
                    Ok(Err(e)) => Err(e.to_string()),
                    _ => return,
                };
                let _ = weak.update(cx, |v, cx| {
                    v.error = result.err();
                    cx.notify();
                });
            })
            .detach();
        }
    }
}

mod pages;

fn sidebar_icon(page: Page, ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.3));
            let mut draw = |points: &[(f32, f32)]| {
                for (i, &(x, y)) in points.iter().enumerate() {
                    let p = b.origin + point(px(x), px(y));
                    if i == 0 {
                        path.move_to(p)
                    } else {
                        path.line_to(p)
                    }
                }
            };
            match page {
                Page::Server => {
                    for y in [3., 10.] {
                        draw(&[(2., y), (16., y), (16., y + 5.), (2., y + 5.), (2., y)]);
                        draw(&[(4., y + 2.5), (6., y + 2.5)]);
                    }
                }
                Page::Binary => {
                    draw(&[(1., 3.), (17., 3.), (17., 15.), (1., 15.), (1., 3.)]);
                    draw(&[(4., 6.), (7., 9.), (4., 12.)]);
                    draw(&[(9., 12.), (14., 12.)]);
                }
                Page::Gpu => {
                    let arc: Vec<_> = (0..=24)
                        .map(|i| {
                            let a = -3.5 + i as f32 * 0.16;
                            (9. + 7. * a.cos(), 11. + 7. * a.sin())
                        })
                        .collect();
                    draw(&arc);
                    draw(&[(8., 12.), (13., 6.)]);
                    for x in [4., 9., 14.] {
                        let y = if x == 9. { 5. } else { 7. };
                        draw(&[(x, y), (x, y + 1.5)]);
                    }
                }
            }
            if let Ok(p) = path.build() {
                w.paint_path(p, ink);
            }
        },
    )
    .size(px(18.))
    .flex_shrink_0()
}
impl Render for Diagnostics {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = self.theme;
        self.icon.sync(self.app_icon, w, cx);
        let selection = self.page;
        let motion = if crate::config::reduce_motion() {
            Motion::Off
        } else {
            self.motion
        };
        let popup = self.sheet.as_mut().and_then(|sheet| sheet.frame(motion, w));
        if popup.is_none() {
            self.sheet = None;
        }
        if motion != Motion::Off
            && selection == Page::Server
            && matches!(
                self.busy,
                Some(Action::Start | Action::Restart | Action::Stop | Action::Update)
            )
        {
            w.request_animation_frame();
        }
        let title = format!(
            "{} — {}",
            self.tr(selection.title()),
            self.tr("Diagnostics")
        );
        if title != self.native_title {
            w.set_window_title(&title);
            self.native_title = title;
        }
        let mut sidebar = div()
            .flex()
            .flex_col()
            .w(px(self.sidebar - 8.))
            .flex_shrink_0()
            .ml(px(8.))
            .my(px(8.))
            .px(px(9.))
            .gap(px(2.))
            .rounded(px(16.))
            .bg(t.surface.blend(t.window_surface.opacity(0.32)))
            .border_1()
            .border_color(if t.dark {
                t.border
            } else {
                hsla(0., 0., 1., 0.82)
            })
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., 0.14),
                offset: point(px(0.), px(3.)),
                blur_radius: px(28.),
                spread_radius: px(0.),
            }])
            .child(div().h(px(50.)));
        for page in Page::ALL {
            let current = page == selection;
            let active = current && w.is_window_active();
            let ink = if active {
                t.accent_on_solid
            } else {
                t.foreground
            };
            sidebar = sidebar.child(
                div()
                    .id(page.title())
                    .h(px(31.))
                    .px(px(7.))
                    .gap(px(6.))
                    .rounded(px(7.))
                    .flex()
                    .items_center()
                    .when(current, |d| {
                        d.bg(if active {
                            t.accent_solid
                        } else {
                            t.hover_fill()
                        })
                    })
                    .when(!current, |d| d.hover(|s| s.bg(t.hover_fill())))
                    .child(sidebar_icon(
                        page,
                        if active { ink } else { t.accent_solid },
                    ))
                    .text_color(ink)
                    .child(
                        div()
                            .text_ellipsis()
                            .overflow_hidden()
                            .whitespace_nowrap()
                            .child(self.tr(page.title())),
                    )
                    .on_click(cx.listener(move |v, _, w, cx| {
                        if v.page != page {
                            v.select(page, w, cx)
                        }
                    })),
            );
        }
        let contents = match selection {
            Page::Server => self.server(cx),
            Page::Binary => self.binary(cx),
            Page::Gpu => self.gpu(),
        };
        self.labels.get_mut().finish_frame();
        let title = div()
            .flex()
            .flex_col()
            .justify_center()
            .h(px(52.))
            .pl(px(20.))
            .flex_shrink_0()
            .map(crate::chrome::draggable)
            .child(
                div()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(15.))
                    .line_height(px(19.))
                    .child(self.tr(selection.title())),
            )
            .child(
                div()
                    .text_size(px(11.))
                    .line_height(px(14.))
                    .text_color(t.secondary)
                    .child(self.tr("Diagnostics")),
            );
        let detail = div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w_0()
            .h_full()
            .child(title)
            .child(
                div()
                    .id(("diagnostic-body", selection as usize))
                    .flex_1()
                    .min_h_0()
                    .overflow_y_scroll()
                    .child(
                        div()
                            .px(px(20.))
                            .pt(px(12.))
                            .pb(px(26.))
                            .when_some(self.error.clone(), |d, message| {
                                d.child(div().pb(px(8.)).text_color(rgb(0xdf4943)).child(message))
                            })
                            .child(contents),
                    ),
            );
        div()
            .size_full()
            .relative()
            .flex()
            .track_focus(&self.focus)
            .child(self.text_capture(cx))
            .text_size(px(13.))
            .line_height(px(17.))
            .bg(t.window_surface)
            .text_color(t.foreground)
            .on_key_down(cx.listener(|v, e: &KeyDownEvent, w, cx| {
                let key = &e.keystroke;
                if let Some(sheet) = v.sheet.as_mut() {
                    match sheet.key(key, e.is_held) {
                        Some(true) => v.confirm(cx),
                        Some(false) => v.cancel(cx),
                        None => cx.notify(),
                    }
                    cx.stop_propagation();
                    return;
                }
                // Hovering green keeps the text selection. Route navigation
                // and Escape to the visible window menu before the page.
                if v.lights.key(e, w, cx) {
                    return;
                }
                if (v.checking.is_some() || v.queued_update.is_some()) && key.key == "escape" {
                    v.checking = None;
                    v.queued_update = None;
                    cx.stop_propagation();
                    cx.notify();
                    return;
                }
                if v.labels.get_mut().key(key, cx) {
                    cx.stop_propagation();
                    return;
                }
                if key.key == "escape" || (key.modifiers.control && key.key == "w") {
                    close_native(w, cx);
                    return;
                }
                match key.key.as_str() {
                    "down" | "up" => {
                        let index = v.page as usize;
                        let target = if key.key == "up" {
                            index.saturating_sub(1)
                        } else {
                            (index + 1).min(2)
                        };
                        if target != index {
                            v.select(Page::ALL[target], w, cx);
                        }
                    }
                    "r" if key.modifiers.control => v.refresh(cx),
                    _ => {}
                }
            }))
            .on_modifiers_changed(cx.listener(|v, e: &gpui::ModifiersChangedEvent, w, cx| {
                v.lights.tiles.modifiers(e.modifiers.alt, w, cx);
                if v.lights.hovered() {
                    cx.notify()
                }
            }))
            .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                if v.sheet.is_some() {
                    return;
                }
                if e.pressed_button != Some(MouseButton::Left) {
                    v.drag = None;
                }
                if let Some(offset) = v.drag {
                    v.sidebar = (f32::from(e.position.x) - offset).clamp(148., 220.);
                    cx.notify();
                }
            }))
            .on_mouse_up(MouseButton::Left, cx.listener(|v, _, _, _| v.drag = None))
            .child(
                div()
                    .absolute()
                    .left_0()
                    .top_0()
                    .bottom_0()
                    .w(px(self.sidebar))
                    .bg(if t.dark { rgb(0x222629) } else { rgb(0xffffff) }),
            )
            .child(sidebar)
            .child(detail)
            // Cover the outer margin and card padding too. The divider
            // and traffic lights above this layer retain their own hits.
            .child(div().absolute().left_0().top_0().w(px(self.sidebar))
                .h(px(58.)).map(crate::chrome::draggable))
            .child(
                div()
                    .absolute()
                    .left(px(self.sidebar - 3.))
                    .h_full()
                    .w(px(6.))
                    .id("diagnostics-split")
                    .occlude()
                    .cursor(gpui::CursorStyle::ResizeColumn)
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, e: &MouseDownEvent, _, _| {
                            v.drag = Some(f32::from(e.position.x) - v.sidebar)
                        }),
                    ),
            )
            .children(self.lights.mount(
                w,
                (19., 19.),
                if self.sheet.is_some() {
                    crate::chrome::WindowControls::StandardSheetParent
                } else {
                    crate::chrome::WindowControls::Standard
                },
                self.motion,
                &t,
                |_, w, cx| close_native(w, cx),
            ))
            .children(self.lights.tiles.popup(
                w,
                (19., 19.),
                (680., 420.),
                self.language,
                self.motion,
                t,
            ))
            .when_some(popup, |d, (a, progress)| {
                d.child(self.confirmation(a, progress, cx))
            })
    }
}

#[cfg(feature = "visual-tests")]
impl Diagnostics {
    pub(super) fn fixture_status(
        &mut self,
        info: serde_json::Value,
        error: Option<&str>,
        busy: Option<Action>,
        cx: &mut Context<Self>,
    ) {
        assert!(self.fixture_installation() && (self.worker.is_none() || self.snapshot.pid() == 0));
        self.worker = None;
        self.snapshot.info = info;
        self.snapshot.update = None;
        self.snapshot.error = error.map(str::to_owned);
        self.busy = busy;
        self.busy_since = std::time::Instant::now();
        cx.notify();
    }

    pub(super) fn fixture_offer(&mut self, available: bool, cx: &mut Context<Self>) {
        assert!(self.service.isolated && self.fixture_installation() && self.snapshot.pid() != 0);
        self.snapshot.update = available.then(|| Update::fixture(self.snapshot.pid()));
        cx.notify();
    }

    // The sheets use synthetic activity. Nothing in this fixture should
    // stop the scratch server before the explicit empty-server case.
    pub(super) fn fixture_warning(&mut self, action: Action, cx: &mut Context<Self>) {
        assert!(self.fixture_installation() && self.snapshot.pid() != 0);
        let mut info = self.snapshot.info.clone();
        info["block_count"] = serde_json::json!(8);
        if action.restarts() {
            info["pty_holders"] = serde_json::Value::Null;
        }
        let reply = serde_json::json!({"count": 8, "terminals": [
            {"name":"Release notes","reason":"blocked"},
            {"name":"Build","reason":"working"},
            {"name":"Review","reason":"unseen"},
            {"name":"Long task title covering the entire width of the confirmation","reason":"blocked"},
            {"name":"Packaging","reason":"working"},
            {"name":"Smoke tests","reason":"working"},
            {"name":"Background job","reason":"unseen"},
            {"name":"Archive","reason":"working"}
        ]});
        let impact = Impact::read(&info, Some(&reply));
        assert!(impact.automatic(action).is_none());
        assert_eq!(impact.lines(self.language).len(), 7);
        self.review(action, self.snapshot.pid(), impact, cx);
        assert_eq!(self.pending, Some((action, self.snapshot.pid())));
        cx.notify();
    }
    #[cfg(all(windows, debug_assertions))]
    pub(super) fn fixture_text_point(&self, key: &str) -> (f32, f32) {
        self.labels.borrow().fixture_point(key)
    }
    #[cfg(windows)]
    pub(super) fn fixture_tile_menu(&self) -> (bool, bool) {
        (self.lights.tiles.showing(), self.lights.tiles.highlighted())
    }
    pub(super) fn fixture_selection(&self) -> Option<String> {
        self.labels.borrow().copy()
    }
    pub(super) fn fixture_log(&mut self, value: String, cx: &mut Context<Self>) -> String {
        assert!(self.fixture_installation() && self.worker.is_none());
        cx.notify();
        std::mem::replace(&mut self.snapshot.logs, value)
    }
    pub(super) fn fixture_log_cleared(&self) -> bool {
        self.snapshot.logs.is_empty() && self.error.is_none() && self.busy.is_none()
    }
    pub(super) fn fixture_pid(&self) -> u64 {
        self.snapshot.pid()
    }
    pub(super) fn fixture_samples(&self) -> usize {
        self.history.0.len()
    }
    pub(super) fn fixture_installation(&self) -> bool {
        assert!(self
            .service
            .dir
            .starts_with(FuguePreferences::config_path().parent().unwrap()));
        self.service.exe.is_file()
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
pub(super) fn with_test_server(
    check: impl FnOnce(&Arc<FugueClient>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let service = Service::isolated(
        std::env::var_os("FUGUE_TEST_SERVER")
            .ok_or_else(|| anyhow::anyhow!("Missing FUGUE_TEST_SERVER"))?
            .into(),
        dir.path().to_owned(),
    );
    service.perform(Action::Start, 0)?;
    let mut client = None;
    let pid = service.refresh(&mut client).pid();
    let client = client.ok_or_else(|| anyhow::anyhow!("Cannot connect to isolated server"))?;
    let result = check(&client);
    service.perform(Action::Stop, pid)?;
    result
}
