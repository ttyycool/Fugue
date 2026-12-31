//! The tray and the visibility shortcut outlive individual workspaces.
use super::*;
use crate::app_icon::{Choice, Visibility, WindowIcon};
use gpui::{App, WindowHandle};
use std::rc::Rc;

#[cfg(windows)]
pub(super) mod activation;
#[cfg(windows)]
pub(crate) mod companion;
#[cfg(windows)]
pub(crate) use activation::reveal_existing;

struct Desktop {
    #[cfg(windows)]
    _reconnect: reconnect_events::Subscriptions,
    tray: Option<Rc<FugueTray>>,
    last: Option<gpui::WindowId>,
    language: Language,
    keep: bool,
    icon: Choice,
    visibility: Visibility,
    background: Option<WindowHandle<Background>>,
}
impl gpui::Global for Desktop {}

// GPUI on Windows posts WM_QUIT when its last HWND is destroyed. This
// non-activating window owns no workspace, server connection or PTY.
struct Background {
    icon: WindowIcon,
    choice: Choice,
    on_taskbar: bool,
}
impl Render for Background {
    fn render(&mut self, win: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.icon.sync(self.choice, win, cx);
        div()
    }
}
// Keep the proxy minimized when Explorer sends Restore. Otherwise its tiny
// client area can flash before the workspace is ready. Only the dedicated
// background HWND has this subclass, and it never enters GPUI synchronously.
#[cfg(windows)]
static RESTORE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
#[cfg(windows)]
unsafe extern "system" fn background_message(
    hwnd: windows_sys::Win32::Foundation::HWND,
    msg: u32,
    w: usize,
    l: isize,
    id: usize,
    _: usize,
) -> isize {
    use windows_sys::Win32::UI::{Shell::*, WindowsAndMessaging::*};
    if msg == WM_NCDESTROY {
        RemoveWindowSubclass(hwnd, Some(background_message), id);
    } else if msg >= 0xc000 && msg == activation::reveal_message() {
        RESTORE.store(true, std::sync::atomic::Ordering::Relaxed);
        return 0;
    } else if msg == WM_SYSCOMMAND
        && matches!((w & 0xfff0) as u32, SC_RESTORE | SC_MAXIMIZE)
        && IsIconic(hwnd) != 0
    {
        RESTORE.store(true, std::sync::atomic::Ordering::Relaxed);
        return 0;
    }
    DefSubclassProc(hwnd, msg, w, l)
}

fn background(cx: &mut App) -> anyhow::Result<WindowHandle<Background>> {
    cx.open_window(
        gpui::WindowOptions {
            show: false,
            focus: false,
            is_resizable: false,
            titlebar: Some(gpui::TitlebarOptions {
                title: Some("Fugue".into()),
                ..Default::default()
            }),
            is_minimizable: true,
            window_bounds: Some(gpui::WindowBounds::Windowed(gpui::Bounds::centered(
                None,
                gpui::size(px(32.), px(32.)),
                cx,
            ))),
            ..Default::default()
        },
        |win, cx| {
            cx.new(|cx| {
                #[cfg(windows)]
                if let Some(hwnd) = crate::app_icon::native::hwnd(win) {
                    unsafe {
                        windows_sys::Win32::UI::Shell::SetWindowSubclass(
                            hwnd as _, Some(background_message), 1, 0,
                        );
                    }
                }
                #[cfg(windows)]
                companion::register(win, activation::Kind::Desktop);
                win.on_window_should_close(cx, |_, cx| {
                    dispatch(TrayAction::Quit, cx);
                    false
                });
                cx.observe_window_appearance(win, |_, _, cx| cx.notify())
                    .detach();
                Background {
                    icon: Default::default(),
                    choice: Choice::Dynamic,
                    on_taskbar: false,
                }
            })
        },
    )
}
// Windows has no Dock. A minimized, non-activating window keeps the
// taskbar entry usable without constructing a terminal in the background.
fn set_background(show: bool, cx: &mut App) {
    let state = cx.global::<Desktop>();
    let Some(handle) = state.background else {
        return;
    };
    let choice = state.icon;
    let taskbar = show && state.visibility != Visibility::Tray;
    let tray = state.tray.clone();
    let visible = state.visibility != Visibility::Taskbar;
    if let Some(tray) = &tray {
        tray.set_visible(visible);
    }
    cx.spawn(async move |cx| {
        #[cfg(windows)]
        if let Ok(Some(hwnd)) = handle.update(cx, |bg, win, cx| {
            bg.choice = choice;
            bg.icon.sync(choice, win, cx);
            if bg.on_taskbar == taskbar {
                return None;
            }
            bg.on_taskbar = taskbar;
            crate::app_icon::native::hwnd(win)
        }) {
            use windows_sys::Win32::UI::WindowsAndMessaging::*;
            unsafe {
                ShowWindow(
                    hwnd as _,
                    if taskbar { SW_SHOWMINNOACTIVE } else { SW_HIDE },
                );
                if taskbar && IsWindowVisible(hwnd as _) == 0 {
                    if let Some(tray) = tray {
                        tray.set_visible(true);
                    }
                }
            }
        }
    })
    .detach();
}
#[cfg(windows)]
fn poll_taskbar(cx: &mut App) {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    let Some(handle) = cx.global::<Desktop>().background else {
        return;
    };
    let restore = RESTORE.swap(false, std::sync::atomic::Ordering::Relaxed);
    if !restore && !handle.read(cx).is_ok_and(|bg| bg.on_taskbar) {
        return;
    }
    if restore
        || handle
            .update(cx, |_, window, _| {
                crate::app_icon::native::hwnd(window).is_some_and(|hwnd| unsafe {
                    IsWindowVisible(hwnd as _) != 0 && IsIconic(hwnd as _) == 0
                })
            })
            .unwrap_or(false)
    {
        dispatch(TrayAction::ShowWindow, cx);
    }
}

fn open(launch: LaunchArgs, cx: &mut App) -> anyhow::Result<WindowHandle<FugueWorkspace>> {
    let snapshot = restore::load(&launch);
    let bounds = snapshot.as_ref().and_then(|s| s.bounds(cx));
    open_view(launch, None, None, snapshot, bounds, true, cx)
}

pub(super) fn show_session(session: SessionModel, cx: &mut App) -> anyhow::Result<()> {
    open_view(LaunchArgs::default(), None, Some(session), None, None, true, cx)?;
    set_background(false, cx);
    Ok(())
}

pub(super) fn open_peer(
    seed: mirrors::Seed,
    bounds: Option<gpui::Bounds<Pixels>>,
    cx: &mut App,
) -> anyhow::Result<WindowHandle<FugueWorkspace>> {
    open_view(LaunchArgs::default(), Some(seed), None, None, bounds, true, cx)
}

pub(super) fn open_presentation(
    seed: mirrors::Seed,
    opening: tearoff::Opening,
    cascade: Option<gpui::Bounds<Pixels>>,
    cx: &mut App,
) -> anyhow::Result<WindowHandle<FugueWorkspace>> {
    if matches!(opening, tearoff::Opening::Standard) {
        return open_peer(seed, cascade, cx);
    }
    let placement = opening.placement();
    let bounds = placement.map(tearoff::Placement::bounds).or(cascade);
    let window = open_view(LaunchArgs::default(), Some(seed), None, None,
        bounds, !cfg!(windows), cx)?;
    #[cfg(windows)]
    tearoff::native::reveal(window, placement, cx);
    Ok(window)
}

fn open_view(
    launch: LaunchArgs,
    seed: Option<mirrors::Seed>,
    adopted: Option<SessionModel>,
    snapshot: Option<restore::Snapshot>,
    bounds: Option<gpui::Bounds<Pixels>>,
    show: bool,
    cx: &mut App,
) -> anyhow::Result<WindowHandle<FugueWorkspace>> {
    let bounds =
        bounds.unwrap_or_else(|| gpui::Bounds::centered(None, gpui::size(px(1280.), px(800.)), cx));
    // Otherwise GPUI validates all restored coordinates against the primary display.
    let display_id = cx
        .displays()
        .into_iter()
        .find(|d| d.bounds().contains(&bounds.center()))
        .map(|d| d.id());
    cx.open_window(
        gpui::WindowOptions {
            window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
            display_id,
            show,
            focus: show,
            titlebar: Some(gpui::TitlebarOptions {
                title: Some("Fugue".into()),
                appears_transparent: true,
                traffic_light_position: Some(gpui::point(px(14.), px(14.))),
            }),
            window_min_size: Some(gpui::size(px(window_size::BASE.0), px(window_size::BASE.1))),
            ..Default::default()
        },
        move |win, cx| cx.new(|cx| FugueWorkspace::new_view(win, launch, seed, adopted, snapshot, cx)),
    )
}

fn show_at_start(p: &FuguePreferences, args: &LaunchArgs, has_tray: bool) -> bool {
    !has_tray
        || p.show_window_on_launch
        || args.show_window
        || args.new_session
        || args.open_settings
        || args.open_add_remote
        || args.open_app_menu
        || args.connect_address.is_some()
        || args.force_light.is_some()
}

pub(crate) fn start(args: LaunchArgs, cx: &mut App) {
    if args.server_settings {
        server_window::start(args, cx);
        return;
    }
    #[cfg(feature = "agents-ui")]
    if crate::agents_app() {
        start_agents(args, cx);
        return;
    }
    #[cfg(feature = "terminal-ui")]
    start_terminal(args, cx);
}

#[cfg(feature = "agents-ui")]
fn start_agents(args: LaunchArgs, cx: &mut App) {
    let prefs = FuguePreferences::load();
    cx.set_global(Desktop {
        #[cfg(windows)]
        _reconnect: reconnect_events::Subscriptions::listen(),
        tray: None,
        background: None,
        icon: prefs.app_icon,
        visibility: prefs.app_icon_visibility,
        last: None,
        language: prefs.language,
        keep: false,
    });
    cx.on_window_closed(|cx| {
        if deck::handle(cx).is_none() { cx.quit(); }
    }).detach();
    deck::start(args, cx).expect("failed to open Fugue Agents");
    #[cfg(windows)]
    poll_agents(cx);
}

#[cfg(feature = "terminal-ui")]
fn start_terminal(args: LaunchArgs, cx: &mut App) {
    let prefs = FuguePreferences::load();
    let dev = cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some();
    terminal_notice::init(dev, cx);
    activity_badge::init(cx);
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    let lifecycle = std::env::var_os("FUGUE_GPUI_LIFECYCLE").is_some() && dev;
    #[cfg(not(all(windows, debug_assertions, feature = "visual-tests")))]
    let lifecycle = false;
    let mut bg = None;
    let testing_badges = cfg!(feature = "visual-tests")
        && std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("badges");
    let icon = if dev && !lifecycle && !testing_badges {
        None
    } else {
        FugueTray::new(prefs.language, dev).and_then(|tray| {
            match background(cx) {
                Ok(window) => bg = Some(window),
                Err(error) => {
                    tracing::warn!("Cannot keep the tray running: {error}");
                    return None;
                }
            }
            Some(Rc::new(tray))
        })
    };
    let show = show_at_start(&prefs, &args, icon.is_some());
    ui_requests::init(dev || local_pty_forced(), !show, cx);
    cx.set_global(Desktop {
        #[cfg(windows)]
        _reconnect: reconnect_events::Subscriptions::listen(),
        tray: icon,
        background: bg,
        icon: prefs.app_icon,
        visibility: prefs.app_icon_visibility,
        last: None,
        language: prefs.language,
        keep: prefs.keep_running_after_last_window_closed,
    });
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    if lifecycle {
        test_lifecycle(cx);
    }
    cx.on_window_closed(|cx| {
        activity_badge::changed(cx);
        if cx
            .windows()
            .iter()
            .any(|w| w.downcast::<Background>().is_none())
        {
            return;
        }
        let state = cx.global::<Desktop>();
        if let Some(tray) = state.tray.as_ref().filter(|_| state.keep) {
            tray.set_badge(0);
            tray.sync(state.language, None);
            set_background(true, cx);
        } else {
            cx.quit();
        }
    })
    .detach();

    restore::begin(cx);
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    if dev && std::env::var_os("FUGUE_GPUI_RESTORE_TEST").is_some() {
        restore::exercise(cx);
    }
    set_background(!show, cx);
    if show {
        open(args, cx).expect("failed to open Fugue GPUI window");
        cx.activate(true);
    } else if let Err(error) = hotkey::sync(&prefs.shortcuts, cx) {
        tracing::warn!("Visibility shortcut unavailable: {error}");
    }
    cx.spawn(async move |cx| loop {
        cx.background_executor()
            .timer(Duration::from_millis(40))
            .await;
        if cx
            .update(|cx| {
                hotkey::poll(cx);
                terminal_notice::poll(cx);
                ui_requests::poll(cx);
                activity_badge::poll(cx);
                #[cfg(windows)]
                poll_taskbar(cx);
                #[cfg(windows)]
                companion::poll(cx);
                if let Some(tray) = tray(cx) {
                    for action in tray.drain() {
                        dispatch(action, cx);
                    }
                }
            })
            .is_err()
        {
            break;
        }
    })
    .detach();
}

#[cfg(windows)]
fn poll_agents(cx: &mut App) {
    cx.spawn(async move |cx| loop {
        cx.background_executor().timer(Duration::from_millis(80)).await;
        if cx.update(companion::poll).is_err() { break; }
    }).detach();
}

pub(super) fn tray(cx: &App) -> Option<Rc<FugueTray>> {
    cx.try_global::<Desktop>().and_then(|d| d.tray.clone())
}

pub(super) fn remember_last_window_policy(keep: bool, cx: &mut App) {
    cx.global_mut::<Desktop>().keep = keep;
}
pub(super) fn sync_window(view: &FugueWorkspace, win: &Window, cx: &mut App) {
    activity_badge::track(win, view.window_id, cx);
    let Some(state) = cx.try_global::<Desktop>() else {
        return;
    };
    if state.tray.is_none() {
        return;
    }
    let state = cx.global_mut::<Desktop>();
    if win.is_window_active() || state.last.is_none() {
        state.last = Some(view.window_id);
    }
    state.language = view.prefs.language;
    state.icon = view.prefs.app_icon;
    state.visibility = view.prefs.app_icon_visibility;
    if let Some(tray) = &state.tray {
        tray.set_artwork(state.icon.resolve(crate::config::system_dark(win)));
        tray.set_visible(state.visibility != Visibility::Taskbar);
        tray.sync(
            state.language,
            Some(view.local_server.as_ref().is_some_and(|c| c.is_connected())),
        );
    }
}

pub(super) fn workspace(cx: &App) -> Option<WindowHandle<FugueWorkspace>> {
    let last = cx.try_global::<Desktop>().and_then(|desktop| desktop.last);
    let active = cx.active_window().map(|win| win.window_id());
    cx.windows()
        .into_iter()
        .filter_map(|win| win.downcast::<FugueWorkspace>())
        .max_by_key(|win| {
            (
                Some(win.window_id()) == active,
                Some(win.window_id()) == last,
            )
        })
}

pub(super) fn dispatch(action: TrayAction, cx: &mut App) {
    use TrayAction::*;
    if quit_alert::bring_forward(cx) {
        return;
    }
    if action == ServerSettings {
        server_window::launch();
        return;
    }
    let existing = workspace(cx);
    if action == Quit && existing.is_none() {
        cx.quit();
        return;
    }
    let handle = match existing {
        Some(window) => window,
        None => match open(
            LaunchArgs {
                new_session: matches!(action, NewWindow | NewSession),
                ..Default::default()
            },
            cx,
        ) {
            Ok(window) => {
                set_background(false, cx);
                window
            }
            Err(error) => {
                tracing::error!("Could not open Fugue: {error}");
                return;
            }
        },
    };
    let _ = handle.update(cx, |this, window, cx| {
        if action == Quit {
            this.request_close(CloseScope::Quit, window, cx);
            return;
        }
        // App::activate alone is a no-op on Windows.
        hotkey::show(window, cx);
        match action {
            ShowWindow => {}
            NewWindow if existing.is_some() => {
                this.execute_command(AppCommand::NewWindow, window, cx)
            }
            NewSession if existing.is_some() => this.create_new_session(),
            NewWindow | NewSession => {}
            AddRemoteHost => {
                this.palette_return = None;
                this.open_host_page(host_palette::Kind::Add);
            }
            OpenSettings => this.overlay = ActiveOverlay::Settings(None),
            OpenDiagnostics => this.execute_command(AppCommand::OpenDiagnostics, window, cx),
            Quit | ServerSettings => unreachable!(),
        }
        cx.notify();
    });
}

#[test]
fn startup_visibility_and_legacy_defaults() {
    let mut p: FuguePreferences = serde_json::from_str("{}").unwrap();
    let args = LaunchArgs::default();
    assert!(show_at_start(&p, &args, true));
    assert!(!p.keep_running_after_last_window_closed);
    p.show_window_on_launch = false;
    assert!(!show_at_start(&p, &args, true));
    assert!(show_at_start(&p, &args, false));
    assert!(show_at_start(&p, &LaunchArgs { show_window: true, ..Default::default() }, true));
    assert!(show_at_start(
        &p,
        &LaunchArgs {
            new_session: true,
            ..Default::default()
        },
        true
    ));
    assert!(show_at_start(
        &p,
        &LaunchArgs {
            open_settings: true,
            ..Default::default()
        },
        true
    ));
    assert!(show_at_start(
        &p,
        &LaunchArgs {
            connect_address: Some("localhost".into()),
            ..Default::default()
        },
        true
    ));
    p.keep_running_after_last_window_closed = true;
    let loaded: FuguePreferences =
        serde_json::from_value(serde_json::to_value(&p).unwrap()).unwrap();
    assert!(loaded.keep_running_after_last_window_closed);
    assert!(!show_at_start(&loaded, &args, true));
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
fn test_lifecycle(cx: &mut App) {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        IsIconic, IsWindowVisible, PostMessageW, WM_CLOSE,
    };
    fn hwnd(win: &Window) -> isize {
        let RawWindowHandle::Win32(handle) = HasWindowHandle::window_handle(win).unwrap().as_raw()
        else {
            unreachable!()
        };
        handle.hwnd.get()
    }
    let mode = std::env::var("FUGUE_GPUI_LIFECYCLE").unwrap();
    let mark = FuguePreferences::config_path().with_file_name(format!("lifecycle-{mode}.txt"));
    cx.spawn(async move |cx| {
        macro_rules! wait_for {
            ($name:literal,$check:expr) => {{
                let started = std::time::Instant::now();
                loop {
                    cx.background_executor()
                        .timer(Duration::from_millis(70))
                        .await;
                    if cx.update($check).unwrap() {
                        break;
                    }
                    assert!(
                        started.elapsed() < Duration::from_secs(12),
                        "timeout: {}",
                        $name
                    );
                }
                eprintln!("lifecycle: {}", $name);
            }};
        }
        if mode == "reveal" {
            wait_for!("tray without workspace", |cx| workspace(cx).is_none() && tray(cx).is_some());
            let (server, client) = visual_tests::tray_server();
            let other = client.create_session(Some("Unrelated"), None, 100, 30).unwrap();
            let requested = client.create_session(Some("Requested"), None, 100, 30).unwrap();
            let block = &requested.windows[0].blocks[0].block_id;
            cx.update(|cx| ui_requests::attach(&client, cx)).unwrap();
            client.call_rpc("ui.focus", serde_json::json!({"block_id":block})).unwrap();
            cx.background_executor().timer(Duration::from_millis(300)).await;
            assert!(cx.update(|cx| workspace(cx).is_none()).unwrap());
            client.call_rpc("ui.reveal", serde_json::json!({"block_id":block})).unwrap();
            wait_for!("only requested session visible from tray", |cx| workspace(cx).is_some_and(|w| {
                w.update(cx, |v, win, _| {
                    assert_eq!(v.sessions.len(), 1);
                    assert_eq!(v.sessions[0].server_session_id.as_ref(), Some(&requested.session_id));
                    (unsafe { IsWindowVisible(hwnd(win) as _) != 0 && IsIconic(hwnd(win) as _) == 0 })
                        && v.focused_pane().is_some_and(|p| p.block_id.as_ref() == Some(block)
                            && v.terminal_focus.owns(&p))
                }).unwrap()
            }));
            assert_eq!(client.fetch_info().unwrap().session_count, 2);
            client.destroy_session(&requested.session_id);
            client.destroy_session(&other.session_id);
            client.disconnect();
            drop(server);
            std::fs::write(&mark, "quiet focus ignored, reveal attached only the requested session").unwrap();
            cx.update(|cx| cx.quit()).unwrap();
            return;
        }
        if mode == "quit" {
            wait_for!("workspace for tray quit", |cx| workspace(cx).is_some());
            let pane = cx
                .update(|cx| {
                    let p = workspace(cx)
                        .unwrap()
                        .update(cx, |v, w, cx| {
                            let p = v.focused_pane().unwrap();
                            assert!(p.block_id.is_none());
                            hotkey::set_visibility(w, cx, Some(false));
                            p
                        })
                        .unwrap();
                    p
                })
                .unwrap();
            wait_for!("hidden before tray Quit", |cx| workspace(cx)
                .unwrap()
                .update(cx, |_, w, _| unsafe { IsWindowVisible(hwnd(w) as _) == 0 })
                .unwrap());
            // Local PTYs use their OSC status book, not the server's
            // activity snapshot. Report after hiding, just before Quit.
            pane.fixture_output(b"\x1b]7501;state=working\x07");
            assert!(pane.local_status.as_ref().is_some_and(|status| status.active()));
            cx.update(|cx| dispatch(TrayAction::Quit, cx)).unwrap();
            wait_for!("native confirmation is visible", |cx| quit_alert::handle(
                cx
            )
            .is_some_and(|a| a
                .update(cx, |v, w, _| v.test_lines().len() == 1
                    && w.is_window_active())
                .unwrap_or(false)));
            cx.update(|cx| {
                let alert = quit_alert::handle(cx).unwrap();
                let target = alert
                    .update(cx, |_, w, _| visual_tests::LightTarget::new(w))
                    .unwrap();
                assert!(!pane.exit.finished());
                std::fs::write(&mark, "clicking Quit Fugue in the app-modal alert").unwrap();
                target.click(235., 165.);
            })
            .unwrap();
            return;
        }
        if mode == "forced" {
            wait_for!("explicit settings opened despite hidden preference", |cx| {
                cx.windows()
                    .iter()
                    .any(|w| w.downcast::<SettingsWindow>().is_some())
            });
            cx.update(|cx| {
                let win = workspace(cx).unwrap();
                win.update(cx, |view, window, cx| {
                    assert!(!view.prefs.show_window_on_launch);
                    assert!(view.prefs.keep_running_after_last_window_closed);
                    view.execute_command(AppCommand::ToggleKeepRunning, window, cx);
                    view.execute_command(AppCommand::ToggleShowWindowOnLaunch, window, cx);
                    assert!(!FuguePreferences::load().keep_running_after_last_window_closed);
                    assert!(FuguePreferences::load().show_window_on_launch);
                })
                .unwrap();
            })
            .unwrap();
            cx.background_executor()
                .timer(Duration::from_millis(300))
                .await;
            cx.update(|cx| {
                std::fs::write(&mark, "closing last workspace with settings").unwrap();
                workspace(cx)
                    .unwrap()
                    .update(cx, |_, win, _| unsafe {
                        assert_ne!(PostMessageW(hwnd(win) as _, WM_CLOSE, 0, 0), 0);
                    })
                    .unwrap();
            })
            .unwrap();
            return;
        }
        assert_eq!(mode, "hidden");
        cx.background_executor()
            .timer(Duration::from_millis(450))
            .await;
        cx.update(|cx| {
            assert!(workspace(cx).is_none());
            assert_eq!(cx.windows().len(), 1);
            cx.windows()[0]
                .update(cx, |_, win, _| unsafe {
                    assert_eq!(IsWindowVisible(hwnd(win) as _), 0)
                })
                .unwrap();
            eprintln!("lifecycle: hidden on launch, no PTY");
            tray(cx).unwrap().click_fixture();
        })
        .unwrap();
        wait_for!("native tray click", |cx| workspace(cx).is_some());
        let first = cx.update(|cx| workspace(cx).unwrap()).unwrap();
        first
            .update(cx, |view, win, cx| {
                assert_eq!(view.sessions.len(), 1);
                assert!(view.local_server.is_none());
                view.execute_command(AppCommand::ToggleKeepRunning, win, cx);
                assert!(FuguePreferences::load().keep_running_after_last_window_closed);
                win.minimize_window();
            })
            .unwrap();
        wait_for!("minimized", |cx| first
            .update(cx, |_, win, _| unsafe { IsIconic(hwnd(win) as _) != 0 })
            .unwrap());
        cx.update(|cx| tray(cx).unwrap().click_fixture()).unwrap();
        wait_for!("restored by tray", |cx| first
            .update(cx, |_, win, _| unsafe {
                IsIconic(hwnd(win) as _) == 0 && IsWindowVisible(hwnd(win) as _) != 0
            })
            .unwrap());
        first
            .update(cx, |_, win, cx| {
                hotkey::set_visibility(win, cx, Some(false))
            })
            .unwrap();
        wait_for!("hidden without closing", |cx| first
            .update(cx, |_, win, _| unsafe {
                IsWindowVisible(hwnd(win) as _) == 0
            })
            .unwrap());
        first
            .update(cx, |v, win, cx| {
                v.execute_command(AppCommand::ToggleVisibility, win, cx)
            })
            .unwrap();
        wait_for!("visibility command restored workspace", |cx| first
            .update(cx, |v, win, _| unsafe {
                IsWindowVisible(hwnd(win) as _) != 0 && v.sessions.len() == 1
            })
            .unwrap());
        // The helper's "Open Fugue" request uses the hidden proxy even if
        // the user chose tray-only. Reuse the same window and session.
        let session = first.update(cx, |v, win, cx| {
            hotkey::set_visibility(win, cx, Some(false));
            v.active_session
        }).unwrap();
        wait_for!("hidden before server menu activation", |cx| first
            .update(cx, |_, win, _| unsafe { IsWindowVisible(hwnd(win) as _) == 0 })
            .unwrap());
        assert!(reveal_existing());
        wait_for!("server menu restores the original window", |cx| first
            .update(cx, |v, win, _| {
                assert_eq!(v.active_session, session);
                assert_eq!(v.sessions.len(), 1);
                unsafe { IsWindowVisible(hwnd(win) as _) != 0 && IsIconic(hwnd(win) as _) == 0 }
            }).unwrap());
        assert_eq!(cx.update(|cx| cx.windows().iter().filter(|w| w.downcast::<FugueWorkspace>().is_some()).count()).unwrap(), 1);
        cx.update(|cx| dispatch(TrayAction::NewWindow, cx)).unwrap();
        wait_for!("second window", |cx| cx
            .windows()
            .iter()
            .filter(|w| w.downcast::<FugueWorkspace>().is_some())
            .count()
            == 2);
        let second = cx.update(|cx| cx.windows().into_iter()
            .filter_map(|w| w.downcast::<FugueWorkspace>())
            .find(|w| w.window_id() != first.window_id()).unwrap()).unwrap();
        let first_hwnd = first.update(cx, |_, w, _| hwnd(w)).unwrap();
        let second_hwnd = second.update(cx, |_, w, _| hwnd(w)).unwrap();
        let in_front = || unsafe {
            windows_sys::Win32::UI::WindowsAndMessaging::GetForegroundWindow() == first_hwnd as _
        };
        let toggle_first = |cx: &mut gpui::AsyncApp| {
            first.update(cx, |_, w, cx| hotkey::toggle(w, cx)).unwrap();
        };
        first.update(cx, |_, w, cx| hotkey::show(w, cx)).unwrap();
        wait_for!("both windows visible before toggle", |_| in_front()
            && terminal_window_visible(second_hwnd));
        toggle_first(cx);
        wait_for!("visibility hid both workspaces", |_| unsafe {
            IsWindowVisible(first_hwnd as _) == 0 && IsWindowVisible(second_hwnd as _) == 0
        });
        toggle_first(cx);
        wait_for!("visibility restored both with original focus", |_| in_front()
            && terminal_window_visible(first_hwnd) && terminal_window_visible(second_hwnd));
        second.update(cx, |_, w, _| w.minimize_window()).unwrap();
        wait_for!("second window minimized independently", |_| in_front()
            && unsafe { IsIconic(second_hwnd as _) != 0 });
        toggle_first(cx);
        wait_for!("visibility hid only the front workspace", |_| unsafe {
            IsWindowVisible(first_hwnd as _) == 0 && IsIconic(second_hwnd as _) != 0
        });
        toggle_first(cx);
        wait_for!("visibility kept minimized workspace parked", |_| in_front()
            && terminal_window_visible(first_hwnd) && unsafe { IsIconic(second_hwnd as _) != 0 });
        second.update(cx, |_, w, cx| hotkey::show(w, cx)).unwrap();
        wait_for!("restored second workspace", |_| terminal_window_visible(second_hwnd));
        first
            .update(cx, |v, _, cx| {
                v.prefs.app_icon_visibility = Visibility::Taskbar;
                v.choose_icon(Choice::Twilight, cx);
            })
            .unwrap();
        wait_for!("both workspaces updated icon and tray hidden", |cx| !tray(
            cx
        )
        .unwrap()
        .is_visible()
            && cx
                .windows()
                .into_iter()
                .filter_map(|w| w.downcast::<FugueWorkspace>())
                .all(|w| w
                    .update(cx, |v, win, _| v.prefs.app_icon == Choice::Twilight
                        && v.prefs.app_icon_visibility == Visibility::Taskbar
                        && v.prefs.keep_running_after_last_window_closed
                        && crate::app_icon::native::matches(win, Choice::Twilight))
                    .unwrap()));
        first
            .update(cx, |v, w, _| {
                let (x, y) = crate::chrome::light_origin(
                    v.prefs.tab_style == TabStyle::Above,
                    v.prefs.pane_style == PaneStyle::Compact,
                );
                super::visual_tests::LightTarget::new(w).click(x + 7., y + 7.);
            })
            .unwrap();
        wait_for!("closed first window only", |cx| first.entity(cx).is_err()
            && workspace(cx).is_some());
        cx.update(|cx| {
            workspace(cx)
                .unwrap()
                .update(cx, |_, win, _| unsafe {
                    assert_ne!(PostMessageW(hwnd(win) as _, WM_CLOSE, 0, 0), 0);
                })
                .unwrap()
        })
        .unwrap();
        wait_for!("taskbar only, no workspace or PTY", |cx| workspace(cx)
            .is_none()
            && cx.windows().len() == 1
            && !tray(cx).unwrap().is_visible()
            && cx
                .global::<Desktop>()
                .background
                .unwrap()
                .update(cx, |_, win, _| unsafe {
                    IsWindowVisible(hwnd(win) as _) != 0
                        && IsIconic(hwnd(win) as _) != 0
                        && crate::app_icon::native::matches(win, Choice::Twilight)
                })
                .unwrap());
        let proxy = cx
            .update(|cx| {
                cx.global::<Desktop>()
                    .background
                    .unwrap()
                    .update(cx, |_, win, _| hwnd(win))
                    .unwrap()
            })
            .unwrap();
        unsafe {
            use windows_sys::Win32::UI::WindowsAndMessaging::{
                SendMessageW, SC_RESTORE, WM_SYSCOMMAND,
            };
            SendMessageW(proxy as _, WM_SYSCOMMAND, SC_RESTORE as _, 0);
            assert_ne!(
                IsIconic(proxy as _),
                0,
                "taskbar proxy must not flash on restore"
            );
            assert!(RESTORE.load(std::sync::atomic::Ordering::Relaxed));
        }
        wait_for!("restored from taskbar", |cx| workspace(cx).is_some());
        cx.update(|cx| {
            workspace(cx)
                .unwrap()
                .update(cx, |v, _, cx| {
                    assert_eq!(v.sessions.len(), 1);
                    assert_eq!(v.prefs.app_icon, Choice::Twilight);
                    v.prefs.app_icon_visibility = Visibility::Both;
                    v.choose_icon(Choice::Dynamic, cx);
                })
                .unwrap()
        })
        .unwrap();
        wait_for!("tray restored", |cx| tray(cx).unwrap().is_visible());
        cx.update(|cx| {
            workspace(cx)
                .unwrap()
                .update(cx, |_, win, _| unsafe {
                    assert_ne!(PostMessageW(hwnd(win) as _, WM_CLOSE, 0, 0), 0);
                })
                .unwrap()
        })
        .unwrap();
        wait_for!("taskbar and tray remain", |cx| workspace(cx).is_none()
            && tray(cx).unwrap().is_visible()
            && cx
                .global::<Desktop>()
                .background
                .unwrap()
                .update(cx, |_, win, _| unsafe {
                    IsIconic(hwnd(win) as _) != 0 && IsWindowVisible(hwnd(win) as _) != 0
                })
                .unwrap());
        cx.update(|cx| tray(cx).unwrap().click_fixture()).unwrap();
        wait_for!("workspace reopened", |cx| workspace(cx).is_some());
        cx.update(|cx| {
            let next = workspace(cx).unwrap();
            assert_ne!(first.window_id(), next.window_id());
            next.update(cx, |v, _, _| {
                assert!(v.prefs.keep_running_after_last_window_closed);
                assert_eq!(v.sessions.len(), 1);
            })
            .unwrap();
            dispatch(TrayAction::NewSession, cx);
            next.update(cx, |v, _, _| assert_eq!(v.sessions.len(), 2))
                .unwrap();
            std::fs::write(&mark, "reopened, explicit quit").unwrap();
            dispatch(TrayAction::Quit, cx);
        })
        .unwrap();
    })
    .detach();
}
