//! The settings helper shares SettingsWindow with the terminal, but owns no
//! terminal windows, startup shortcuts, session restore state or tray icon.
use super::*;
use std::time::Instant;

// Stable nonzero IDs for the window property. Older tray clients use 1 and 2.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
pub(crate) enum Jump {
    Pair = 1,
    Relay = 2,
    Server = 3,
    Integrations = 4,
    Schedules = 5,
    RemoteHosts = 6,
    WebShell = 7,
    Feishu = 8,
    Agents = 9,
    AgentCommands = 10,
}

impl Jump {
    // ServerSettingsPage.named also accepts the three pre-Integrations pages.
    const PAGES: [(&'static str, Self); 8] = [
        ("server", Self::Server),
        ("integrations", Self::Integrations),
        ("schedules", Self::Schedules),
        ("remoteHosts", Self::RemoteHosts),
        ("webShell", Self::WebShell),
        ("feishu", Self::Feishu),
        ("agents", Self::Agents),
        ("agentCommands", Self::AgentCommands),
    ];

    pub(crate) fn named(name: &str) -> Option<Self> {
        Self::PAGES.into_iter().find(|(key, _)| *key == name).map(|(_, page)| page)
    }

    fn from_property(value: usize) -> Option<Self> {
        [Self::Pair, Self::Relay].into_iter()
            .chain(Self::PAGES.into_iter().map(|(_, page)| page))
            .find(|page| *page as usize == value)
    }

    pub(super) fn route(self) -> (SettingsTab, Option<&'static str>) {
        use SettingsTab::{Integrations, RemoteHosts, Schedules, Server};
        match self {
            Self::Pair => (RemoteHosts, Some("remote-hosts-this-mac")),
            Self::Relay => (RemoteHosts, Some("remote-hosts-relay")),
            Self::Server => (Server, None),
            Self::Integrations => (Integrations, None),
            Self::AgentCommands => (SettingsTab::AgentCommands, None),
            Self::Schedules => (Schedules, None),
            Self::RemoteHosts => (RemoteHosts, None),
            Self::WebShell => (Integrations, Some("web-shell")),
            Self::Feishu => (Integrations, Some("feishu-bridge")),
            Self::Agents => (Integrations, Some("coding-agents")),
        }
    }
}

#[test]
fn settings_entry_points_match_mac_pages_and_tray_requests() {
    use SettingsTab::*;
    for (name, page, section) in [
        ("server", Server, None),
        ("integrations", Integrations, None),
        ("agentCommands", AgentCommands, None),
        ("schedules", Schedules, None),
        ("remoteHosts", RemoteHosts, None),
        ("webShell", Integrations, Some("web-shell")),
        ("feishu", Integrations, Some("feishu-bridge")),
        ("agents", Integrations, Some("coding-agents")),
    ] {
        for arg in ["--server-settings", "--show-settings"] {
            let args = crate::parse_launch_args([arg, "--page", name].into_iter().map(String::from));
            assert!(args.server_settings);
            let request = args.server_jump.unwrap();
            assert_eq!(request.route(), (page, section));
            assert_eq!(Jump::from_property(request as usize), Some(request));
        }
    }
    for (arg, id) in [("--pair-mobile", 1), ("--setup-relay", 2)] {
        let args = crate::parse_launch_args(["--server-settings", arg].into_iter().map(String::from));
        assert_eq!(args.server_jump, Jump::from_property(id));
        assert_eq!(args.server_jump.unwrap().route().0, RemoteHosts);
    }
    for args in [vec!["--server-settings"], vec!["--show-settings", "--page"],
                 vec!["--server-settings", "--page", "unknown"]] {
        let parsed = crate::parse_launch_args(args.into_iter().map(String::from));
        assert!(parsed.server_settings && parsed.server_jump.is_none());
    }
    assert_eq!(Jump::from_property(0), None);
    assert_eq!(Jump::from_property(usize::MAX), None);
}

pub(super) fn options(title: &'static str, cx: &gpui::App) -> gpui::WindowOptions {
    let bounds = gpui::Bounds::centered(
        None,
        gpui::size(px(settings_split::FRAME.0), px(settings_split::FRAME.1)),
        cx,
    );

    gpui::WindowOptions {
        window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
        titlebar: Some(gpui::TitlebarOptions {
            title: Some(title.into()),
            appears_transparent: true,
            traffic_light_position: Some(gpui::point(px(19.), px(19.))),
        }),
        is_minimizable: false,
        window_min_size: Some(gpui::size(
            px(settings_split::MIN_FRAME.0),
            px(settings_split::MIN_FRAME.1),
        )),
        ..Default::default()
    }
}

// Hold a process-scoped lock while the first GPUI frame is being created.
// A second fast click can arrive before the window has its marker.
pub(crate) fn claim(target_page: Option<Jump>) -> Option<std::fs::File> {
    let path = FuguePreferences::config_path().with_file_name("server-settings.lock");
    std::fs::create_dir_all(path.parent()?).ok()?;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .ok()?;
    if file.try_lock().is_ok() {
        return Some(file);
    }
    for _ in 0..40 {
        if activate_existing(target_page) {
            break;
        }
        if file.try_lock().is_ok() {
            return Some(file);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    None
}

// As on macOS, a new local client connection restores a dismissed menu helper.
// Only use a companion bundled next to this GUI. Do not auto-start a daemon here.
#[cfg(windows)]
pub(super) fn ensure_tray() {
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let Ok(exe) = std::env::current_exe() else {
            return;
        };
        let Some(root) = exe.parent() else { return };
        let server =
            developer_ui::Installation::inspect(&exe, crate::remote::local_endpoint()).server;
        if server.starts_with(root) && server.is_file() {
            if let Err(err) = Command::new(server)
                .arg("--minimized")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .creation_flags(0x08000000)
                .spawn()
            {
                tracing::warn!("Could not restore Fugue Server tray: {err}");
            }
        }
    });
}

pub(super) fn launch() {
    if activate_existing(None) {
        return;
    }
    let result = std::env::current_exe().and_then(|exe| {
        std::process::Command::new(exe)
            .arg("--server-settings")
            .spawn()
    });
    if let Err(err) = result {
        tracing::error!("Could not open Fugue Server settings: {err}");
    }
}

#[cfg(windows)]
pub(crate) fn activate_existing(target_page: Option<Jump>) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    let Some(target) = desktop::activation::find(desktop::activation::Kind::Settings) else {
        return false;
    };
    unsafe {
        if let Some(page) = target_page {
            let key = windows_sys::w!("Fugue.ServerSettings.Jump");
            let value = page as usize;
            if SetPropW(target, key, value as _) == 0 {
                return false;
            }
        }
        if IsIconic(target) != 0 {
            ShowWindowAsync(target, SW_RESTORE);
        }
        SetForegroundWindow(target);
        true
    }
}
#[cfg(not(windows))]
pub(crate) fn activate_existing(_target_page: Option<Jump>) -> bool {
    false
}

pub(super) fn caption(owner: &FugueWorkspace, agents: bool) -> String {
    let page = owner.tr(owner.settings_page.label());
    if agents {
        format!("Fugue Agents {} - {page}", owner.tr("Settings"))
    } else {
        let title = owner.tr(if owner.search.server_only { "Fugue Server Settings" } else { "Settings" });
        format!("{title} - {page}")
    }
}

// Like DeckSettingsWindow, keep one local-only settings controller for Agents.
// Do not register the tray helper's marker or replace Terminal's settings owner.
pub(super) fn agents_handle(cx: &gpui::App) -> Option<gpui::WindowHandle<SettingsWindow>> {
    cx.windows().into_iter().filter_map(|w| w.downcast::<SettingsWindow>())
        .find(|h| h.read(cx).is_ok_and(|v| v.agents_parent.is_some()))
}

#[cfg(feature = "agents-ui")]
pub(super) fn show_agents(window: &mut Window, cx: &mut Context<deck::Agents>) {
    show_agents_page(window, None, cx)
}

#[cfg(feature = "agents-ui")]
pub(super) fn show_agents_page(window: &mut Window, page: Option<Jump>, cx: &mut Context<deck::Agents>) {
    let parent = window.window_handle();
    window.defer(cx, move |_, cx| {
        if let Some(settings) = agents_handle(cx) {
            if settings.update(cx, |v, w, cx| {
                v.agents_parent = Some(parent);
                if let (Some(page), Some(owner)) = (page, &v.standalone) {
                    owner.update(cx, |v, cx| { jump(v, page); cx.notify(); });
                    cx.notify();
                }
                hotkey::show(w, cx);
                v.focus.focus(w);
            }).is_ok() {
                return;
            }
        }
        let args = LaunchArgs { server_settings: true, server_jump: page, ..Default::default() };
        let result = cx.open_window(options("Fugue Agents Settings", cx), move |w, cx| {
            let owner = cx.new(|cx| {
                let mut v = FugueWorkspace::new_view(w, args, None, None, None, cx);
                v.search.agents = Some(SendShortcut::load());
                if page.is_none() {
                    // General is the initial route, not a visit after Server.
                    v.settings_page = SettingsTab::AgentsGeneral;
                }
                v
            });
            cx.new(|cx| {
                let mut settings = SettingsWindow::new(&owner, w, cx);
                settings.standalone = Some(owner);
                settings.agents_parent = Some(parent);
                settings
            })
        });
        match result {
            Ok(handle) => {
                let _ = handle.update(cx, |settings, _, cx| {
                    if let Some(owner) = &settings.standalone {
                        owner.update(cx, |v, _| v.settings_window = Some(handle));
                    }
                });
                cx.activate(true);
            }
            Err(error) => tracing::error!("Could not open Agents settings: {error}"),
        }
    });
}

pub(super) fn start(args: LaunchArgs, cx: &mut gpui::App) {
    cx.on_window_closed(|cx| {
        if cx.windows().is_empty() {
            cx.quit();
        }
    })
    .detach();
    let result = cx.open_window(options("Fugue Server Settings", cx), move |window, cx| {
        let owner = cx.new(|cx| FugueWorkspace::new_view(window, args, None, None, None, cx));
        #[cfg(windows)]
        if let Some(hwnd) = crate::app_icon::native::hwnd(window) {
            unsafe {
                windows_sys::Win32::UI::WindowsAndMessaging::SetPropW(
                    hwnd as _,
                    desktop::activation::Kind::Settings.marker(),
                    hwnd as _,
                );
            }
        }
        cx.new(|cx| {
            let mut settings = SettingsWindow::new(&owner, window, cx);
            settings.standalone = Some(owner);
            settings
        })
    });
    match result {
        Ok(handle) => {
            let _ = handle.update(cx, |settings, _, cx| {
                if let Some(owner) = &settings.standalone {
                    owner.update(cx, |view, _| view.settings_window = Some(handle));
                }
            });
            cx.activate(true);
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some()
                && std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("server-settings")
            {
                exercise(handle, cx);
            }
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some()
                && std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agent-commands") {
                exercise_commands(handle, cx);
            }
        }
        Err(e) => {
            tracing::error!("Cannot open server settings: {e}");
            cx.quit();
        }
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
fn exercise_commands(handle: gpui::WindowHandle<SettingsWindow>, cx: &mut gpui::App) {
    cx.spawn(async move |cx| {
        let (owner,hwnd)=handle.update(cx,|s,w,_|(s.standalone.clone().unwrap(),visual_tests::own_handle(w))).unwrap();
        cx.background_executor().timer(Duration::from_millis(420)).await;
        for stage in ["unsupported","empty","new","menu","checked","saved","details","duplicate","cancelled","mismatch","updated","remove","removed"] {
            owner.update(cx, |v,cx|v.command_frame(stage,cx)).unwrap();
            cx.background_executor().timer(Duration::from_millis(370)).await;
            cx.background_executor().spawn(async move {visual_tests::capture(hwnd,&format!("commands-{stage}"))}).await;
        }
        handle.update(cx,|_,w,cx|{
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"),"ok").unwrap();
            close_native(w,cx);
        }).unwrap();
    }).detach();
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
fn exercise(handle: gpui::WindowHandle<SettingsWindow>, cx: &mut gpui::App) {
    cx.spawn(async move |cx| {
        let hwnd = handle
            .update(cx, |window, w, cx| {
                let owner = window.standalone.as_ref().unwrap().read(cx);
                assert!(owner.sessions.is_empty() && owner.local_server.is_none());
                assert_eq!(owner.settings_page, SettingsTab::Schedules);
                assert!(owner.settings_back.is_empty() && owner.settings_forward.is_empty());
                assert_eq!(owner.search.sidebar().len(), 4);
                visual_tests::own_handle(w)
            })
            .unwrap();
        for (name, page) in [
            ("server-settings", SettingsTab::Server),
            ("server-settings-partial", SettingsTab::Server),
            ("server-settings-status-pending", SettingsTab::Server),
            ("server-settings-status-timeout", SettingsTab::Server),
            ("server-settings-invalid", SettingsTab::Server),
            ("server-settings-rejected", SettingsTab::Server),
            ("server-settings-locked", SettingsTab::Server),
            ("server-settings-failed", SettingsTab::Server),
            ("server-settings-integrations", SettingsTab::Integrations),
            ("server-settings-schedules", SettingsTab::Schedules),
            ("server-settings-hosts", SettingsTab::RemoteHosts),
            ("server-settings-dark-zh", SettingsTab::Server),
            ("server-settings-search", SettingsTab::Search),
        ] {
            handle
                .update(cx, |window, _, cx| {
                    window.standalone.as_ref().unwrap().update(cx, |owner, cx| {
                        if name == "server-settings" {
                            owner.prefs.language = Language::English;
                        }
                        if name == "server-settings-dark-zh" {
                            owner.prefs.dark_mode = true;
                            owner.prefs.language = Language::SimplifiedChinese;
                        }
                        if page == SettingsTab::Search {
                            owner.focus_search(true);
                            owner.insert_search("端口");
                        } else {
                            owner.open_settings_page(page);
                        }
                        if matches!(name, "server-settings-partial" | "server-settings-status-pending" | "server-settings-status-timeout" | "server-settings-invalid" | "server-settings-locked" | "server-settings-failed" | "server-settings-rejected") {
                            owner.services.fixture_network_controls(name);
                        }
                        assert_eq!(owner.settings_page, page);
                        assert!(owner.sessions.is_empty() && owner.local_server.is_none());
                        cx.notify();
                    });
                })
                .unwrap();
            cx.background_executor()
                .timer(Duration::from_millis(450))
                .await;
            cx.background_executor()
                .spawn(async move { visual_tests::capture(hwnd, name) })
                .await;
            if name == "server-settings" {
                exercise_labels(handle, hwnd, cx).await;
                exercise_network_input(handle, hwnd, cx).await;
            } else if matches!(name, "server-settings-invalid" | "server-settings-failed" | "server-settings-rejected" | "server-settings-status-timeout") {
                let id = match name {
                    "server-settings-status-timeout" => "status-error",
                    "server-settings-invalid" => "invalid",
                    "server-settings-failed" => "error",
                    _ => "save-error",
                };
                exercise_warning(handle, hwnd, id, cx).await;
            }
        }
        // Simulate another process writing the isolated client preferences
        // while this exact helper HWND has a Chinese query and navigation stack.
        let history = handle.update(cx, |window, _, cx| {
            let owner = window.standalone.as_ref().unwrap().read(cx);
            (owner.settings_back.clone(), owner.settings_forward.clone())
        }).unwrap();
        for language in [Language::English, Language::SimplifiedChinese] {
            let mut external = FuguePreferences::load();
            external.language = language;
            external.save();
            for _ in 0..30 {
                cx.background_executor().timer(Duration::from_millis(100)).await;
                if handle.update(cx, |window, _, cx| {
                    window.standalone.as_ref().unwrap().read(cx).prefs.language == language
                }).unwrap() {
                    break;
                }
            }
            cx.background_executor().timer(Duration::from_millis(200)).await;
            handle.update(cx, |window, w, cx| {
                let owner = window.standalone.as_ref().unwrap().read(cx);
                assert_eq!(visual_tests::own_handle(w), hwnd);
                assert_eq!(owner.prefs.language, language);
                assert_eq!(owner.search.query, "端口");
                assert!(owner.search.focused && owner.sessions.is_empty());
                assert_eq!(owner.settings_page, SettingsTab::Search);
                assert_eq!(owner.settings_back, history.0);
                assert_eq!(owner.settings_forward, history.1);
                assert_eq!(owner.search.sidebar().iter().any(|(tab, _)| *tab == SettingsTab::Server),
                    language == Language::SimplifiedChinese);
            }).unwrap();
        }
        eprintln!("Server settings kept its window, query and history across external language changes");
        handle
            .update(cx, |window, w, cx| {
                window.standalone.as_ref().unwrap().update(cx, |owner, cx| {
                    assert!(owner.search_key(&gpui::Keystroke::parse("enter").unwrap(), cx));
                    assert_eq!(owner.settings_page, SettingsTab::Server);
                    assert_eq!(owner.search.target.get(), Some("server-port"));
                    owner.navigate_settings(false);
                    assert_eq!(owner.settings_page, SettingsTab::Search);
                    let native = crate::app_icon::native::hwnd(w).unwrap();
                    assert!(activate_existing(None));
                    assert_eq!(take_jump(native), None);
                    assert!(owner.search.active());
                    for (_, page) in Jump::PAGES {
                        assert!(activate_existing(Some(page)));
                        let request = take_jump(native).unwrap();
                        assert_eq!(request, page);
                        jump(owner, request);
                        assert_eq!((owner.settings_page, owner.search.target.get()), page.route());
                        assert!(!owner.search.active() && !owner.search.focused);
                    }
                    assert_eq!(owner.settings_back.last(), Some(&SettingsTab::RemoteHosts));
                    assert!(activate_existing(Some(Jump::Pair)));
                    assert_eq!(take_jump(native), Some(Jump::Pair));
                    assert_eq!(take_jump(native), None);
                    jump(owner, Jump::Pair);
                    assert_eq!(owner.settings_page, SettingsTab::RemoteHosts);
                    assert_eq!(owner.search.target.get(), Some("remote-hosts-this-mac"));
                    assert!(!owner.search.active());
                    assert_eq!(owner.search.sidebar().len(), 4);
                    assert!(owner.sessions.is_empty() && owner.local_server.is_none());
                    cx.notify();
                });
            })
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(500))
            .await;
        cx.background_executor()
            .spawn(async move { visual_tests::capture(hwnd, "server-settings-pairing") })
            .await;
        let target = handle.update(cx, |_, w, _| visual_tests::LightTarget::new(w)).unwrap();
        let link = handle.update(cx, |window, _, cx| {
            window.standalone.as_ref().unwrap().read(cx).fixture_pairing_rect(1, false)
        }).unwrap();
        target.select_label(
            f32::from(link.left()) + 2.,
            f32::from(link.right()) - 5.,
            f32::from(link.center().y),
        );
        cx.background_executor().timer(Duration::from_millis(200)).await;
        host_keys(handle, cx, &["ctrl-a", "ctrl-c"]);
        cx.background_executor().timer(Duration::from_millis(150)).await;
        cx.background_executor()
            .spawn(async move { visual_tests::capture(hwnd, "server-settings-selection-pairing") })
            .await;
        handle.update(cx, |window, _, cx| {
            window.standalone.as_ref().unwrap().update(cx, |v, _| {
                let selected = v.services.take_host_selection();
                assert!(selected.ends_with("?token=••••••••"));
                assert!(!selected.contains("fixture-token-only"));
                assert!(!v.search.focused && !v.services.has_input());
            });
        }).unwrap();
        host_keys(handle, cx, &["escape"]);
        handle
            .update(cx, |window, w, cx| {
                let owner = window.standalone.as_ref().unwrap().read(cx);
                assert_eq!(owner.search.target.get(), None);
                assert!(owner.services.scroll.offset().y < px(-120.));
                let native = crate::app_icon::native::hwnd(w).unwrap();
                assert!(activate_existing(Some(Jump::Relay)));
                let request = take_jump(native).unwrap();
                assert_eq!(request, Jump::Relay);
                window.standalone.as_ref().unwrap().update(cx, |owner, cx| {
                    jump(owner, request);
                    assert_eq!(owner.search.target.get(), Some("remote-hosts-relay"));
                    cx.notify();
                });
            })
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(500))
            .await;
        cx.background_executor()
            .spawn(async move { visual_tests::capture(hwnd, "server-settings-relay") })
            .await;
        handle
            .update(cx, |window, _, cx| {
                let owner = window.standalone.as_ref().unwrap().read(cx);
                assert_eq!(owner.search.target.get(), None);
                assert_eq!(owner.settings_page, SettingsTab::RemoteHosts);
                assert_eq!(owner.search.sidebar().len(), 4);
            })
            .unwrap();
        exercise_connection(handle, hwnd, cx).await;
        exercise_integration_links(handle, hwnd, cx).await;
        let owner = handle.update(cx, |s, _, _| s.standalone.clone().unwrap()).unwrap();
        owner.update(cx, |v, cx| {
            v.fixture_service_page("settings-schedules-runs-empty", cx);
            cx.notify();
        }).unwrap();
        cx.background_executor().timer(Duration::from_millis(400)).await;
        visual_tests::history_close_tracking(&owner.downgrade(), cx).await;
        handle.update(cx, |_, w, cx| {
                std::fs::write(
                    FuguePreferences::config_path().with_file_name("server-settings.ok"),
                    "ok",
                )
                .unwrap();
                close_native(w, cx);
            })
            .unwrap();
    })
    .detach();
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
async fn exercise_integration_links(
    handle: gpui::WindowHandle<SettingsWindow>,
    hwnd: isize,
    cx: &mut gpui::AsyncApp,
) {
    let owner = handle.update(cx, |s, _, _| s.standalone.clone().unwrap()).unwrap();
    let history = owner.update(cx, |v, cx| {
        v.fixture_service_page("settings-integrations-feishu-top", cx);
        v.focus_search(true);
        v.insert_search("   ");
        assert!(!v.search.active());
        cx.notify();
        v.settings_back.clone()
    }).unwrap();
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    wait(350).await;
    // Let the normal activation observer consume the window property. A
    // consumed request alone does not prove the corresponding row moved.
    for (link, name, min, max) in [
        (Jump::Agents, "server-settings-jump-agents", 0., 18.),
        (Jump::WebShell, "server-settings-jump-web", 110., 165.),
        (Jump::Feishu, "server-settings-jump-feishu", 220., 305.),
        (Jump::Feishu, "server-settings-jump-repeat", 220., 305.),
    ] {
        owner.update(cx, |v, cx| {
            v.services.scroll.set_offset(gpui::point(px(0.), px(-75.)));
            cx.notify();
        }).unwrap();
        wait(130).await;
        assert!(activate_existing(Some(link)));
        for _ in 0..30 {
            wait(50).await;
            if owner.update(cx, |v, _| {
                let offset = -f32::from(v.services.scroll.offset().y);
                (min..=max).contains(&offset) && v.search.target.get().is_none()
            }).unwrap() { break; }
        }
        owner.update(cx, |v, _| {
            let offset = -f32::from(v.services.scroll.offset().y);
            assert!((min..=max).contains(&offset), "{name} scrolled to {offset}");
            assert_eq!(v.settings_page, SettingsTab::Integrations);
            assert!(v.search.query.is_empty() && !v.search.focused);
            assert_eq!(v.search.target.get(), None);
            assert_eq!(v.settings_back, history);
            assert!(v.settings_forward.is_empty());
            assert!(v.sessions.is_empty() && v.local_server.is_none());
            eprintln!("{name} landed at {offset}pt");
        }).unwrap();
        wait(100).await;
        executor.spawn(async move { visual_tests::capture(hwnd, name) }).await;
    }
    owner.update(cx, |v, cx| {
        v.fixture_service_page("settings-integrations-feishu-draft", cx);
        v.services.deactivate();
        cx.notify();
    }).unwrap();
    wait(350).await;
    assert!(activate_existing(Some(Jump::Schedules)));
    wait(350).await;
    // The request must be consumed without leaving or resuming it later.
    assert_eq!(take_jump(hwnd), None);
    owner.update(cx, |v, _| {
        assert_eq!(v.settings_page, SettingsTab::Integrations);
        assert!(!v.services.can_navigate_externally(v.prefs.language));
        assert_eq!(v.settings_back, history);
    }).unwrap();
    executor.spawn(async move { visual_tests::capture(hwnd, "server-settings-jump-draft") }).await;
    owner.update(cx, |v, cx| {
        let [advanced, _, _] = v.fixture_bot_heights();
        assert!(advanced.is_some_and(|h| h > 150.), "Advanced height {advanced:?}");
        eprintln!("Advanced body measured {advanced:?}pt");
        v.fixture_service_page("settings-integrations-feishu-change-editor", cx);
        cx.notify();
    }).unwrap();
    wait(450).await;
    owner.update(cx, |v, _| {
        let [_, Some(outer), Some(inner)] = v.fixture_bot_heights() else {
            panic!("missing bot form layout");
        };
        assert!(inner > 140. && outer > inner + 65., "form heights {outer}/{inner}");
        eprintln!("Bot editor measured {outer}pt including {inner}pt manual form");
    }).unwrap();
    executor.spawn(async move { visual_tests::capture(hwnd, "server-settings-bot-editor") }).await;
    eprintln!("External settings requests preserved Feishu drafts and navigation history");

    owner.update(cx, |v, cx| {
        v.fixture_service_page("settings-integrations-feishu-top", cx);
        v.search.target.set(None);
        v.services.fixture_server_bot();
        cx.notify();
    }).unwrap();
    wait(400).await;
    let target = handle.update(cx, |_, w, _| visual_tests::LightTarget::new(w)).unwrap();
    macro_rules! bot_shot {
        ($name:literal) => {{
            wait(250).await;
            executor.spawn(async move { visual_tests::capture(hwnd, $name) }).await;
        }};
    }
    let [launcher, _, _] = owner.update(cx, |v, _| v.services.check_server_bot("codex", true, true)).unwrap();
    assert!((60.0..500.0).contains(&launcher));
    bot_shot!("server-settings-bot-controls");
    target.click(649., launcher);
    wait(200).await;
    owner.update(cx, |v, _| assert!(v.task_menu_visible(), "launcher did not open at {launcher}")).unwrap();
    host_keys(handle, cx, &["down", "escape"]);
    // Escape clears the menu immediately, but GPUI replaces its full-window
    // mouse hit region on the next frame. Do not post a click into the old one.
    wait(210).await;
    owner.update(cx, |v, _| {
        assert!(!v.task_menu_visible());
        v.services.check_server_bot("codex", true, true);
    }).unwrap();
    target.click(649., launcher);
    wait(180).await;
    owner.update(cx, |v, _| assert!(v.task_menu_visible(), "launcher did not reopen")).unwrap();
    host_keys(handle, cx, &["home", "down", "down"]);
    bot_shot!("server-settings-bot-launcher");
    host_keys(handle, cx, &["enter"]);
    wait(220).await;
    let [_, toggle, _] = owner.update(cx, |v, _| v.services.check_server_bot("claude", true, true)).unwrap();
    target.click(691., toggle);
    wait(360).await;
    let [_, _, owner_y] = owner.update(cx, |v, _| v.services.check_server_bot("claude", false, true)).unwrap();
    target.select_label(501., 600., owner_y);
    wait(180).await;
    host_keys(handle, cx, &["ctrl-a", "ctrl-c"]);
    bot_shot!("server-settings-bot-owner");
    owner.update(cx, |v, _| v.services.check_owner_copy()).unwrap();
    host_keys(handle, cx, &["escape"]);
    target.click(678., owner_y);
    wait(240).await;
    owner.update(cx, |v, cx| {
        v.services.check_server_bot("claude", false, false);
        v.prefs.language = Language::SimplifiedChinese;
        v.services.scroll.scroll_to_bottom();
        cx.notify();
    }).unwrap();
    bot_shot!("server-settings-bot-unpaired-zh");
    eprintln!("Standalone Feishu launcher, keyboard cancellation, inbound switch, owner copy and forget passed");
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
fn host_keys(handle: gpui::WindowHandle<SettingsWindow>, cx: &mut gpui::AsyncApp, keys: &[&str]) {
    for key in keys {
        gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
        }).unwrap();
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
async fn exercise_connection(handle: gpui::WindowHandle<SettingsWindow>, hwnd: isize, cx: &mut gpui::AsyncApp) {
    macro_rules! change {
        ($action:expr) => {
            handle.update(cx, |window, _, cx| {
                window.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    let f: fn(&mut FugueWorkspace, &mut Context<FugueWorkspace>) = $action;
                    f(v, cx);
                    cx.notify();
                });
            }).unwrap()
        };
    }
    macro_rules! shot {
        ($name:literal) => {{
            cx.background_executor().timer(Duration::from_millis(250)).await;
            cx.background_executor().spawn(async move { visual_tests::capture(hwnd, $name) }).await;
        }};
    }
    let target = handle.update(cx, |_, w, _| visual_tests::LightTarget::new(w)).unwrap();
    change!(|v, _| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.focus_search(true);
        v.insert_search("feishu");
    });
    change!(|v, cx| {
        for _ in 0..14 {
            assert!(v.search_key(&gpui::Keystroke::parse("down").unwrap(), cx));
        }
    });
    shot!("server-settings-search-deep");
    change!(|v, cx| {
        assert!(v.search.scroll.offset().y < px(-50.));
        assert!(v.search_key(&gpui::Keystroke::parse("enter").unwrap(), cx));
        assert_ne!(v.settings_page, SettingsTab::Search);
    });
    cx.background_executor().timer(Duration::from_millis(220)).await;
    change!(|v, _| {
        v.navigate_settings(false);
        assert_eq!(v.settings_page, SettingsTab::Search);
        assert!(v.search.target.get().is_some());
    });
    shot!("server-settings-search-back");
    change!(|v, _| {
        assert_eq!(v.search.query, "feishu");
        assert!(v.search.focused && v.search.target.get().is_none());
        assert!(v.search.scroll.offset().y < px(-50.));
        v.clear_search();
        v.search.blur();
        v.open_settings_page(SettingsTab::Schedules);
        v.search.target.set(Some("feishu-scheduled-tasks"));
    });
    cx.background_executor().timer(Duration::from_millis(250)).await;
    change!(|v, _| assert_eq!(v.search.target.get(), None));
    target.click(353., 146.);
    cx.background_executor().timer(Duration::from_millis(300)).await;
    change!(|v, cx| {
        assert_eq!(v.settings_page, SettingsTab::Integrations);
        assert_eq!(v.search.target.get(), None);
        v.fixture_relay_link(true, cx);
    });
    shot!("server-settings-web-relay");
    change!(|v, cx| {
        assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
        assert!(v.services.scroll.offset().y < px(-120.));
        assert_eq!(v.search.target.get(), None);
        v.navigate_settings(false);
        assert_eq!(v.settings_page, SettingsTab::Integrations);
        v.fixture_relay_link(false, cx);
    });
    shot!("server-settings-feishu-relay");
    change!(|v, _| {
        assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
        assert!(v.services.scroll.offset().y < px(-120.));
        v.services.disconnected();
    });
    shot!("server-settings-disconnected");
    // A read-only error is selectable even on Remote Hosts with no
    // successful config read. The scratch profile intercepts clipboard writes.
    let (x, end, y) = handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().read(cx).services.label_drag("reason")
    }).unwrap();
    target.select_label(x, end, y);
    cx.background_executor().timer(Duration::from_millis(160)).await;
    for chord in ["ctrl-a", "ctrl-c"] {
        gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse(chord).unwrap(), cx);
        }).unwrap();
    }
    cx.background_executor().timer(Duration::from_millis(160)).await;
    change!(|v, _| v.services.check_label("reason"));
    // Dragging away from Try Again must not start a retry. A new
    // ordinary click on the same button must still work immediately.
    target.select_label(477., 555., 356.);
    cx.background_executor().timer(Duration::from_millis(150)).await;
    change!(|v, _| {
        assert!(v.services.unavailable() && !v.services.connecting());
        assert!(v.switches.pressed.held("server-retry-connection").is_none());
    });
    target.click(477., 356.);
    shot!("server-settings-connecting");
    change!(|v, _| {
        assert!(v.services.connecting(), "Retry did not start connecting");
        v.services.check_label("clear");
        v.services.disconnected();
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
    });
    shot!("server-settings-unavailable-zh");
    target.click(477., 356.);
    cx.background_executor().timer(Duration::from_millis(180)).await;
    change!(|v, _| {
        assert!(v.services.connecting());
        v.services.connection_failed(&std::io::Error::from(std::io::ErrorKind::PermissionDenied).into());
    });
    shot!("server-settings-denied-zh");
    target.click(477., 356.);
    cx.background_executor().timer(Duration::from_millis(180)).await;
    change!(|v, _| {
        assert!(v.services.connecting());
        v.services.reconnected(v.settings_page);
    });
    shot!("server-settings-relay-resumed");
    change!(|v, _| {
        assert!(!v.services.unavailable());
        assert_eq!(v.search.target.get(), None);
        assert!(v.services.scroll.offset().y < px(-120.));
        // Return to Add Host manually. A subsequent redraw must not replay
        // the link from before the disconnect over that scroll.
        v.services.scroll.set_offset(gpui::point(px(0.), px(0.)));
    });
    shot!("server-settings-recovered");
    change!(|v, _| {
        assert!(!v.services.unavailable());
        assert_eq!(v.services.scroll.offset().y, px(0.));
        assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
        assert_eq!(v.settings_back.last(), Some(&SettingsTab::Integrations));
        assert!(v.sessions.is_empty() && v.local_server.is_none());
    });
    eprintln!("Server link targets, disconnection, retry and recovery passed");

    let mut window_cx = handle.update(cx, |_, w, cx| w.to_async(cx)).unwrap();
    visual_tests::settings_caption(target, false, &mut window_cx).await;
    // A real Add Host click. Keep the address empty throughout this test.
    target.click(635., 100.);
    shot!("server-settings-host-open");
    visual_tests::settings_caption(target, true, &mut window_cx).await;
    handle.update(cx, |sheet, w, cx| {
        assert!(sheet.standalone.as_ref().unwrap().read(cx).settings_sheet_visible());
        sheet.replace_and_mark_text_in_range(None, "拼音", Some(1..1), w, cx);
        assert_eq!(sheet.marked_text_range(w, cx), Some(0..2));
        sheet.standalone.as_ref().unwrap().update(cx, |v, cx| {
            assert!(v.services.has_input());
            for key in ["enter", "tab", "escape", "ctrl-f"] {
                assert!(v.server_key(&gpui::Keystroke::parse(key).unwrap(), cx));
            }
            assert!(!v.search.focused);
            assert!(v.server_key(&gpui::Keystroke::parse("tab").unwrap(), cx));
        });
        assert_eq!(sheet.marked_text_range(w, cx), None);
        sheet.replace_text_in_range(None, "演示主机", w, cx);
    }).unwrap();
    change!(|v, _| {
        v.check_host_name("演示主机");
        for page in [Jump::Relay, Jump::Schedules, Jump::WebShell] {
            jump(v, page);
            assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
            assert_eq!(v.search.target.get(), None);
            v.check_host_name("演示主机");
        }
        v.services.disconnected();
        assert!(!v.services.has_input());
    });
    handle.update(cx, |sheet, w, cx| {
        // Late composition from the now hidden host name must not create
        // a sidebar query or navigate away from the suspended editor.
        sheet.replace_and_mark_text_in_range(None, "待", Some(1..1), w, cx);
        sheet.replace_text_in_range(None, "迟到的提交", w, cx);
        assert_eq!(sheet.marked_text_range(w, cx), None);
    }).unwrap();
    change!(|v, _| {
        assert!(v.search.query.is_empty());
        assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
        v.check_host_name("演示主机");
    });
    shot!("server-settings-host-interrupted");
    change!(|v, _| {
        v.services.reconnected(v.settings_page);
        assert!(v.services.unavailable() && !v.services.has_input());
    });
    shot!("server-settings-host-resumed");
    handle.update(cx, |sheet, w, cx| {
        sheet.standalone.as_ref().unwrap().update(cx, |v, cx| {
            assert!(v.services.has_input());
            v.check_host_name("演示主机");
            assert!(v.server_key(&gpui::Keystroke::parse("escape").unwrap(), cx));
            assert!(v.services.blocks_text_input());
            assert!(v.server_key(&gpui::Keystroke::parse("escape").unwrap(), cx));
        });
        sheet.replace_text_in_range(None, "迟到的输入", w, cx);
    }).unwrap();
    if !crate::config::reduce_motion() {
        cx.background_executor().timer(Duration::from_millis(70)).await;
        cx.background_executor().spawn(async move {
            visual_tests::capture(hwnd, "server-settings-host-closing")
        }).await;
    }
    shot!("server-settings-host-closed");
    change!(|v, _| {
        assert!(!v.services.blocks_text_input() && !v.services.has_input());
        assert!(v.search.query.is_empty() && !v.search.focused);
        assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
        assert!(v.sessions.is_empty() && v.remote_hosts.is_empty());
    });
    eprintln!("Add Host composition, draft recovery, dismissal and late text isolation passed");

    // Use a private pipe and state directory. The example host is never contacted.
    use crate::remote::RegistrySnapshot;
    use serde_json::json;
    change!(|v, _| {
        assert!(v.search.server_only && v.local_server.is_none());
        assert!(std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some());
        v.local_server_info = Some(ServerInfoSummary::default());
    });
    shot!("server-settings-host-unsupported");
    target.click(635., 100.);
    cx.background_executor().timer(Duration::from_millis(200)).await;
    let (_scratch, client) = cx.background_executor().spawn(async {
        visual_tests::tray_server()
    }).await;
    let info = client.fetch_info().unwrap();
    assert!(info.remote_registry);
    let list = || RegistrySnapshot::decode(client.call_rpc("remote_hosts.list", json!({})).unwrap()).unwrap();
    assert!(list().hosts.is_empty());
    handle.update(cx, |sheet, _, cx| {
        sheet.standalone.as_ref().unwrap().update(cx, |v, cx| {
            assert!(!v.services.blocks_text_input() && !v.services.has_input());
            v.local_server = Some(client.clone());
            v.local_server_info = Some(info);
            v.reload_server_hosts();
            cx.notify();
        });
    }).unwrap();
    async fn wait_list(handle: gpui::WindowHandle<SettingsWindow>, cx: &mut gpui::AsyncApp, count: usize, allowed: bool) {
        for _ in 0..60 {
            cx.background_executor().timer(Duration::from_millis(50)).await;
            if handle.update(cx, |sheet, _, cx| {
                sheet.standalone.as_ref().unwrap().update(cx, |v, cx| {
                    v.poll_async_events(cx);
                    assert!(v.sessions.is_empty(), "registry update created a terminal in settings");
                    cx.notify();
                    v.remote_hosts.len() == count && !v.services.blocks_text_input()
                        && !v.services.has_input() && v.remote_hosts.iter().all(|host| {
                            host.client.is_none() && v.registry.borrow().allows_peer_control(host.record.id) == allowed
                        })
                })
            }).unwrap() { return; }
        }
        panic!("Timed out waiting for {count} shared hosts");
    }
    // Save a synthetic offline endpoint through the actual helper form.
    cx.background_executor().timer(Duration::from_millis(180)).await;
    target.click(635., 100.);
    cx.background_executor().timer(Duration::from_millis(240)).await;
    change!(|v, _| {
        assert!(!v.fixture_peer_control());
        v.fixture_submit_host("https://studio.example", "scratch-only", "Studio");
    });
    shot!("server-settings-host-add-web");
    host_keys(handle, cx, &["enter"]);
    wait_list(handle, cx, 1, false).await;
    let saved = list();
    assert!(saved.peer_control.is_empty());
    let record = saved.hosts.first().unwrap();
    assert_eq!(record.label, "Studio");
    assert!(record.token.as_deref() == Some("scratch-only"));
    target.click(669., 216.);
    shot!("server-settings-host-edit");
    target.click(551., 378.);
    shot!("server-settings-host-permission");
    change!(|v, _| assert!(v.fixture_peer_control()));
    host_keys(handle, cx, &["escape"]);
    wait_list(handle, cx, 1, false).await;
    assert!(list().peer_control.is_empty());
    target.click(669., 216.);
    cx.background_executor().timer(Duration::from_millis(250)).await;
    change!(|v, _| assert!(!v.fixture_peer_control()));
    host_keys(handle, cx, &["tab", "tab", "ctrl-a", "backspace"]);
    shot!("server-settings-host-token-kept");
    target.click(551., 378.);
    cx.background_executor().timer(Duration::from_millis(250)).await;
    change!(|v, _| assert!(v.fixture_peer_control()));
    host_keys(handle, cx, &["enter"]);
    wait_list(handle, cx, 1, true).await;
    let allowed = list();
    assert!(allowed.peer_control.contains(&record.id));
    assert!(allowed.hosts[0].token == record.token);
    shot!("server-settings-host-badge");
    target.click(669., 216.);
    cx.background_executor().timer(Duration::from_millis(250)).await;
    change!(|v, _| assert!(v.fixture_peer_control()));
    target.click(551., 378.);
    cx.background_executor().timer(Duration::from_millis(250)).await;
    host_keys(handle, cx, &["enter"]);
    wait_list(handle, cx, 1, false).await;
    assert!(list().peer_control.is_empty());
    // Reopen a permitted host, then have a second writer revoke permission
    // before Save. The old form must not silently re-enable it.
    client.call_rpc("remote_hosts.update", json!({"id":record.id,"allow_peer_control":true})).unwrap();
    handle.update(cx, |sheet, _, cx| {
        sheet.standalone.as_ref().unwrap().update(cx, |v, cx| {
            v.accept_registry(list(), false);
            cx.notify();
        });
    }).unwrap();
    target.click(669., 216.);
    cx.background_executor().timer(Duration::from_millis(260)).await;
    change!(|v, _| assert!(v.fixture_peer_control()));
    client.call_rpc("remote_hosts.update", json!({"id":record.id,"allow_peer_control":false})).unwrap();
    handle.update(cx, |sheet, _, cx| {
        sheet.standalone.as_ref().unwrap().update(cx, |v, _| v.accept_registry(list(), false));
    }).unwrap();
    host_keys(handle, cx, &["enter"]);
    shot!("server-settings-host-conflict");
    change!(|v, _| assert!(v.fixture_form_error()));
    assert!(list().peer_control.is_empty());
    host_keys(handle, cx, &["escape"]);
    wait_list(handle, cx, 1, false).await;
    eprintln!("Standalone offline add, cancel, saved token, permission badge, revoke and conflicting edit passed");
    shot!("server-settings-host-row");
    target.select_label(245., 414., 225.);
    shot!("server-settings-selection-address");
    host_keys(handle, cx, &["ctrl-c"]);
    change!(|v, _| {
        assert_eq!(v.services.take_host_selection(), "https://studio.example");
        assert!(v.services.blocks_text_input() && !v.services.has_input() && !v.search.focused);
    });
    host_keys(handle, cx, &["home", "shift-right", "ctrl-c"]);
    change!(|v, _| assert_eq!(v.services.take_host_selection(), "h"));
    // Resize the real split view while a long address is selected. No fixture
    // changes are submitted to the registry.
    const LONG_ADDRESS: &str = "https://studio.example/t/long-remote-address-with-a-middle-component-that-does-not-fit-in-the-list/terminal-42";
    change!(|v, _| {
        v.remote_hosts[0].record.address = format!("{LONG_ADDRESS}?token=fixture-only#private");
    });
    shot!("server-settings-address-long");
    change!(|v, _| assert!(!v.services.blocks_text_input()));
    target.select_label(245., 651., 225.);
    shot!("server-settings-selection-long");
    host_keys(handle, cx, &["ctrl-c"]);
    change!(|v, _| assert_eq!(v.services.take_host_selection(), LONG_ADDRESS));
    target.select_label(215., 300., 350.);
    shot!("server-settings-address-narrow");
    change!(|v, _| {
        assert!((v.settings_split.sidebar() - 300.).abs() <= 1.);
        assert!(!v.services.blocks_text_input());
    });
    target.select_label(330., 650., 225.);
    shot!("server-settings-selection-narrow");
    host_keys(handle, cx, &["ctrl-c", "escape"]);
    change!(|v, _| {
        assert_eq!(v.services.take_host_selection(), LONG_ADDRESS);
        assert!(!v.services.blocks_text_input() && !v.search.focused);
        v.remote_hosts[0].record.address = "https://studio.example".into();
    });
    target.select_label(300., 215., 350.);
    cx.background_executor().timer(Duration::from_millis(250)).await;
    target.select_label(261., 352., 509.);
    shot!("server-settings-selection-relay");
    host_keys(handle, cx, &["ctrl-a", "ctrl-c"]);
    change!(|v, _| {
        assert_eq!(v.services.take_host_selection(), v.tr("Not connected to a relay"));
        assert!(v.services.blocks_text_input() && !v.search.focused);
    });
    eprintln!("Masked pairing, relay status, drag selection, full address across ellipsis and stale selection passed");
    target.right_click(330., 216.);
    shot!("server-settings-host-actions");
    change!(|v, cx| {
        assert!(v.services.blocks_text_input());
        for key in ["up", "enter"] {
            assert!(v.server_key(&gpui::Keystroke::parse(key).unwrap(), cx));
        }
        assert!(!v.services.can_navigate_externally(v.prefs.language));
    });
    shot!("server-settings-host-confirm-zh");
    change!(|v, cx| {
        jump(v, Jump::Relay);
        assert_eq!(v.search.target.get(), None);
        assert!(v.server_key(&gpui::Keystroke::parse("enter").unwrap(), cx));
    });
    shot!("server-settings-host-cancelled");
    change!(|v, _| {
        assert_eq!(v.remote_hosts.len(), 1);
        assert!(!v.services.blocks_text_input());
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
    });
    cx.background_executor().timer(Duration::from_millis(250)).await;
    target.click(699., 216.);
    shot!("server-settings-host-confirm");
    assert_eq!(list().hosts.len(), 1);
    client.call_rpc("remote_hosts.update", json!({"id":record.id,"name":"Renamed"})).unwrap();
    handle.update(cx, |sheet, _, cx| {
        sheet.standalone.as_ref().unwrap().update(cx, |v, _| v.accept_registry(list(), false));
    }).unwrap();
    change!(|v, cx| {
        assert!(v.services.blocks_text_input());
        assert_eq!(v.remote_hosts[0].record.label, "Renamed");
        for key in ["tab", "enter"] {
            assert!(v.server_key(&gpui::Keystroke::parse(key).unwrap(), cx));
        }
        assert_eq!(v.remote_hosts.len(), 1);
    });
    cx.background_executor().timer(Duration::from_millis(250)).await;
    assert_eq!(list().hosts.len(), 1);
    target.click(699., 216.);
    cx.background_executor().timer(Duration::from_millis(250)).await;
    change!(|v, cx| {
        assert!(v.services.blocks_text_input());
        assert!(v.registry.borrow().shared(v.remote_hosts[0].record.id) && v.sessions.is_empty());
        for key in ["tab", "enter"] {
            assert!(v.server_key(&gpui::Keystroke::parse(key).unwrap(), cx));
        }
    });
    wait_list(handle, cx, 0, false).await;
    assert!(list().hosts.is_empty());
    shot!("server-settings-host-removed");
    change!(|v, _| assert!(!v.services.blocks_text_input() && !v.search.focused));
    // Simulate an out-of-order reply from a previous pipe after reconnect.
    change!(|v, cx| {
        let stale = RegistrySnapshot { revision: u64::MAX, peer_control: Default::default(), hosts: vec![RemoteHostRecord {
            id: Uuid::new_v4(), label: "Stale".into(), address: "https://stale.example".into(),
            token: None, kind: RemoteHostKind::Https,
        }] };
        v.remote_hosts.push(RemoteHostRuntime {
            record: stale.hosts[0].clone(), status: RemoteHostStatus::Disconnected(String::new()), client: None,
        });
        v.reload_server_hosts();
        v.async_tx.send(AsyncEvent::RegistryResult(std::sync::Weak::new(), Ok(stale))).unwrap();
        v.poll_async_events(cx);
        assert!(v.sessions.is_empty() && v.remote_hosts.is_empty());
        v.local_server = None;
        v.local_server_info = None;
    });
    eprintln!("Isolated server registry, unsupported version, menu, cancellation, rename, removal and stale replies passed");
}

pub(super) fn jump(view: &mut FugueWorkspace, destination: Jump) {
    // A second tray click while editing must never discard form data.
    if view.services.can_navigate_externally(view.prefs.language) {
        // External navigation ends a settings search, as ServerSettingsNavigation.show does.
        if !view.search.query.is_empty() {
            view.clear_search();
        }
        view.search.blur();
        let (page, target) = destination.route();
        view.open_settings_page(page);
        view.search.target.set(target);
    }
}

#[cfg(windows)]
fn take_jump(hwnd: isize) -> Option<Jump> {
    let value = unsafe {
        windows_sys::Win32::UI::WindowsAndMessaging::RemovePropW(
            hwnd as _,
            windows_sys::w!("Fugue.ServerSettings.Jump"),
        )
    };
    Jump::from_property(value as usize)
}

// Subscribe to local settings and registry events. A dropped pipe after a
// daemon restart needs a fresh subscription, not a new terminal session.
// Server Settings runs in a different process from the workspace. Read only
// the language, never replace an in-progress server form or write prefs back.
type Stamp = (std::time::SystemTime, u64);
fn changed_language(path: &std::path::Path, previous: Option<Stamp>) -> Option<(Stamp, Language)> {
    #[derive(serde::Deserialize)]
    struct Locale {
        language: Language,
    }
    let metadata = path.metadata().ok()?;
    let stamp = (metadata.modified().ok()?, metadata.len());
    if previous == Some(stamp) {
        return None;
    }
    // An in-progress write is retried on the next tick, including when the
    // writer and reader see the same modification time.
    let locale: Locale = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    Some((stamp, locale.language))
}

fn observe_language(cx: &mut Context<FugueWorkspace>) {
    let path = FuguePreferences::config_path();
    cx.spawn(async move |weak, cx| {
        let mut previous = None;
        while weak.upgrade().is_some() {
            let file = path.clone();
            if let Some((stamp, language)) = cx.background_executor()
                .spawn(async move { changed_language(&file, previous) }).await
            {
                previous = Some(stamp);
                if weak.update(cx, |view, cx| {
                    if view.prefs.language != language {
                        view.prefs.language = language;
                        cx.notify();
                    }
                }).is_err() {
                    break;
                }
            }
            cx.background_executor().timer(Duration::from_millis(500)).await;
        }
    }).detach();
}

#[test]
fn helper_retries_incomplete_language_writes_and_skips_unchanged_settings() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("gpui-prefs.json");
    assert_eq!(changed_language(&path, None), None);
    std::fs::write(&path, r#"{"language":"English"}"#).unwrap();
    let (stamp, language) = changed_language(&path, None).unwrap();
    assert_eq!(language, Language::English);
    assert_eq!(changed_language(&path, Some(stamp)), None);
    std::fs::write(&path, r#"{"language":"Sim"#).unwrap();
    assert_eq!(changed_language(&path, Some(stamp)), None);
    std::fs::write(&path, r#"{"language":"SimplifiedChinese","unused":1}"#).unwrap();
    assert_eq!(changed_language(&path, Some(stamp)).unwrap().1, Language::SimplifiedChinese);
}

// The standalone helper has no terminal sessions. Its registry and routing
// controls depend only on capabilities from server.version. Reading server.info
// belongs to the Server page and must not delay or disable unrelated pages.
fn settings_capabilities(features: &[String]) -> ServerInfoSummary {
    ServerInfoSummary {
        remote_registry: features.iter().any(|f| f == "remote_hosts.v1"),
        feishu_routes: features.iter().any(|f| f == "feishu_routes.v1"),
        ..Default::default()
    }
}

#[test]
fn standalone_settings_gate_host_and_routing_controls_independently() {
    for (features, hosts, routes) in [
        (vec![], false, false),
        (vec!["remote_hosts.v1".to_owned()], true, false),
        (vec!["feishu_routes.v1".to_owned()], false, true),
        (vec!["remote_hosts.v1".to_owned(), "feishu_routes.v1".to_owned()], true, true),
    ] {
        let info = settings_capabilities(&features);
        assert_eq!((info.remote_registry, info.feishu_routes), (hosts, routes));
    }
}

impl FugueWorkspace {
    fn reload_server_hosts(&mut self) {
        debug_assert!(self.search.server_only);
        // A restart may reset the revision and remove hosts while offline.
        // Rebuild from the authoritative list, including an empty one.
        self.remote_hosts.clear();
        self.registry = Default::default();
        self.request_registry("remote_hosts.list", serde_json::json!({}));
    }
}

pub(super) fn observe(
    view: &mut FugueWorkspace,
    _window: &Window,
    isolated: bool,
    cx: &mut Context<FugueWorkspace>,
) {
    // A dev server UUID always resolves to a private named pipe. Without an
    // explicit peer the scratch window must remain entirely offline.
    let isolated = isolated && crate::remote::dev_server_pipe().is_none();
    observe_language(cx);
    #[cfg(windows)]
    let hwnd = crate::app_icon::native::hwnd(_window);
    if !isolated {
        view.services.begin_connection();
    }
    let tx = view.async_tx.clone();
    cx.spawn(async move |weak, cx| {
        let mut retry = Instant::now();
        let mut pending = None;
        const POLL: Duration = Duration::from_millis(100);
        loop {
            let Ok(connect) = weak.update(cx, |view, cx| {
                #[cfg(windows)]
                if let Some(page) = hwnd.and_then(take_jump) {
                    jump(view, page);
                    cx.notify();
                }
                // A scratch profile still receives window activations, but
                // must never connect to the user's daemon or poll its events.
                if isolated { return false; }
                if view.poll_async_events(cx) {
                    cx.notify();
                }
                if view
                    .local_server
                    .as_ref()
                    .is_some_and(|c| !c.is_connected())
                {
                    view.local_server = None;
                    view.local_server_info = None;
                    view.services.disconnected();
                    cx.notify();
                }
                // Manual retries bypass the three-second background backoff.
                // Silent attempts leave the failure message in place.
                view.local_server.is_none() && (view.services.connecting() || Instant::now() >= retry)
            }) else {
                break;
            };
            if connect || pending.is_some() {
                // Keep processing page requests while a slow connection or
                // handshake is outstanding. Never start a second connection.
                let attempt = pending.get_or_insert_with(|| cx.background_executor().spawn(async {
                    let (client, events) = FugueClient::connect_local()?;
                    // Match ServerSettingsStore.start. This also primes the
                    // feature cache used by Integrations and Scheduled Tasks.
                    let info = match crate::remote::runtime().block_on(client.settings_features()) {
                        Ok(features) => settings_capabilities(features),
                        Err(error) => {
                            client.disconnect();
                            return Err(error);
                        }
                    };
                    if !client.is_connected() {
                        return Err(std::io::Error::from(std::io::ErrorKind::BrokenPipe).into());
                    }
                    Ok::<_, anyhow::Error>((client, events, info))
                }));
                let result = tokio::select! {
                    result = attempt => result,
                    _ = cx.background_executor().timer(POLL) => continue,
                };
                pending = None;
                if weak.update(cx, |view, cx| {
                    match result {
                        Ok((client, events, info)) => {
                            forward_events(None, events, tx.clone(), Arc::downgrade(&client));
                            view.local_server = Some(client);
                            view.local_server_info = Some(info);
                            view.reload_server_hosts();
                            view.services.reconnected(view.settings_page);
                        }
                        Err(error) if view.services.connecting() => view.services.connection_failed(&error),
                        Err(_) => return, // Leave the selected error intact during background retries.
                    }
                    cx.notify();
                }).is_err() {
                    break;
                }
                retry = Instant::now() + Duration::from_secs(3);
            }
            cx.background_executor().timer(POLL).await;
        }
    })
    .detach();
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
async fn exercise_network_input(handle: gpui::WindowHandle<SettingsWindow>, hwnd: isize, cx: &mut gpui::AsyncApp) {
    handle.update(cx, |sheet, w, cx| {
        let owner = sheet.standalone.as_ref().unwrap().clone();
        owner.update(cx, |v, cx| {
            v.search.blur();
            assert!(v.server_key(&gpui::Keystroke::parse("tab").unwrap(), cx));
        });
        sheet.replace_text_in_range(None, "65536", w, cx);
        owner.update(cx, |v, cx| {
            assert!(v.server_key(&gpui::Keystroke::parse("enter").unwrap(), cx));
            v.services.fixture_port_save(true);
            assert!(v.server_key(&gpui::Keystroke::parse("tab").unwrap(), cx));
        });
        sheet.replace_and_mark_text_in_range(None, "主机", Some(2..2), w, cx);
        owner.update(cx, |v, _| v.services.fixture_port_save(false));
        assert_eq!(sheet.marked_text_range(w, cx), Some(0..2));
        sheet.replace_text_in_range(None, "办公主机", w, cx);
        assert_eq!(sheet.marked_text_range(w, cx), None);
        assert_eq!(sheet.text_for_range(0..4, &mut None, w, cx).as_deref(), Some("办公主机"));
        owner.update(cx, |v, cx| {
            assert!(v.services.has_input() && !v.search.focused && v.search.query.is_empty());
            cx.notify();
        });
    }).unwrap();
    cx.background_executor().timer(Duration::from_millis(260)).await;
    cx.background_executor().spawn(async move { visual_tests::capture(hwnd, "server-settings-editing") }).await;
    handle.update(cx, |sheet, w, cx| {
        let owner = sheet.standalone.as_ref().unwrap().clone();
        owner.update(cx, |v, cx| v.fixture_revert_pending_name(cx));
        assert_eq!(sheet.selected_text_range(false, w, cx).unwrap().range, 0..4);
        assert_eq!(sheet.text_for_range(0..4, &mut None, w, cx).as_deref(), Some("办公主机"));
        owner.update(cx, |v, _| v.services.blur());
    }).unwrap();
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
async fn exercise_labels(handle: gpui::WindowHandle<SettingsWindow>, hwnd: isize, cx: &mut gpui::AsyncApp) {
    let target = handle.update(cx, |window, w, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, cx| {
            v.services.fixture_long_path();
            cx.notify();
        });
        visual_tests::LightTarget::new(w)
    }).unwrap();
    macro_rules! wait {
        () => { cx.background_executor().timer(Duration::from_millis(210)).await };
    }
    wait!();
    for (id, x, end, y) in [
        ("status", 550., 688., 105.),
        ("log", 540., 709., 169.),
        ("config", 350., 709., 201.),
        ("listener", 595., 709., 391.),
        ("mask", 501., 579., 542.),
    ] {
        target.select_label(x, end, y);
        wait!();
        for chord in ["ctrl-a", "ctrl-c"] {
            if id == "log" && chord == "ctrl-a" {
                // A drag alone should copy the entire path, with no Ctrl+A.
                continue;
            }
            gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse(chord).unwrap(), cx);
            }).unwrap();
        }
        wait!();
        handle.update(cx, |window, _, cx| {
            window.standalone.as_ref().unwrap().update(cx, |v, _| {
                assert!(!v.search.focused);
                v.services.check_label(id);
            });
        }).unwrap();
        if matches!(id, "config" | "mask" | "status") {
            let name = format!("server-settings-selection-{id}");
            cx.background_executor().spawn(async move { visual_tests::capture(hwnd, &name) }).await;
        }
    }
    gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
        w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx);
    }).unwrap();
    wait!();
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, cx| {
            v.services.check_label("clear");
            v.focus_search(true);
            cx.notify();
        });
    }).unwrap();
    // The test profile redirects both copy paths, so this never writes the user's clipboard.
    for (name, x, reveal, copied, delay) in [
        ("server-settings-token-visible", Some(604.), true, false, 250),
        ("server-settings-token-copied", Some(666.), true, true, 250),
        ("server-settings-token-restored", None, true, false, 2100),
        ("server-settings-token-hidden", Some(604.), false, false, 250),
    ] {
        if let Some(x) = x {
            target.click(x, 542.);
        }
        cx.background_executor().timer(Duration::from_millis(delay)).await;
        handle.update(cx, |window, _, cx| {
            window.standalone.as_ref().unwrap().update(cx, |v, _| {
                v.services.check_token_controls(reveal, copied);
            });
        }).unwrap();
        cx.background_executor().spawn(async move { visual_tests::capture(hwnd, name) }).await;
    }
    // Replace the target between down and up, without leaving the page or
    // moving the buttons. The new value must stay masked and uncopied.
    for (x, copy) in [(604., false), (666., true)] {
        target.left_down(x, 542.);
        wait!();
        handle.update(cx, |window, _, cx| {
            window.standalone.as_ref().unwrap().update(cx, |v, cx| {
                assert!(v.switches.pressed.has_active_press());
                v.services.rotate_held_token(copy);
                cx.notify();
            });
        }).unwrap();
        wait!();
        handle.update(cx, |window, _, cx| {
            let v = window.standalone.as_ref().unwrap().read(cx);
            assert!(!v.switches.pressed.has_active_press());
        }).unwrap();
        target.left_up(x, 542.);
        wait!();
        handle.update(cx, |window, _, cx| {
            window.standalone.as_ref().unwrap().update(cx, |v, _| v.services.check_cancelled_token());
        }).unwrap();
        let name = if copy { "server-settings-token-cancel-copy" } else { "server-settings-token-cancel-show" };
        cx.background_executor().spawn(async move { visual_tests::capture(hwnd, name) }).await;
    }
    // A long unbroken value must remain selectable on interior rows.
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, cx| {
            v.services.fixture_long_token();
            cx.notify();
        });
    }).unwrap();
    wait!();
    target.click(604., 542.);
    wait!();
    let bounds = handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().read(cx).services.wrapped_token()
    }).unwrap();
    let x = f32::from(bounds.left());
    target.select_label(x + 8., x + 64., f32::from(bounds.top()) + 27.);
    wait!();
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().read(cx).services.check_token_range();
    }).unwrap();
    for chord in ["ctrl-a", "ctrl-c"] {
        gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse(chord).unwrap(), cx);
        }).unwrap();
    }
    wait!();
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, _| v.services.check_label("token"));
    }).unwrap();
    target.click(604., f32::from(bounds.center().y));
    wait!();
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, _| {
            v.services.check_token_controls(false, false);
            v.services.check_label("clear");
        });
    }).unwrap();
    println!("Server status, text drag, full path, address, masked and wrapped selection, Escape, reveal and copy feedback passed");
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
async fn exercise_warning(handle: gpui::WindowHandle<SettingsWindow>, hwnd: isize, id: &str, cx: &mut gpui::AsyncApp) {
    let narrow = id == "error";
    let target = handle.update(cx, |_, w, _| visual_tests::LightTarget::new(w)).unwrap();
    let wait = || Duration::from_millis(280);
    if narrow {
        target.select_label(215., 300., 260.);
        cx.background_executor().timer(wait()).await;
        handle.update(cx, |window, _, cx| {
            let v = window.standalone.as_ref().unwrap().read(cx);
            assert_eq!(v.settings_split.sidebar(), 300.);
        }).unwrap();
    }
    let (x, end, y) = handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().read(cx).services.label_drag(id)
    }).unwrap();
    target.select_label(x, end, y);
    cx.background_executor().timer(wait()).await;
    for chord in ["ctrl-a", "ctrl-c"] {
        gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse(chord).unwrap(), cx);
        }).unwrap();
    }
    cx.background_executor().timer(wait()).await;
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, _| v.services.check_label(id));
    }).unwrap();
    let name = format!("server-settings-selection-{id}");
    cx.background_executor().spawn(async move { visual_tests::capture(hwnd, &name) }).await;
    if narrow {
        target.select_label(300., 215., 260.);
        cx.background_executor().timer(wait()).await;
    }
    handle.update(cx, |window, _, cx| {
        window.standalone.as_ref().unwrap().update(cx, |v, cx| {
            assert_eq!(v.settings_split.sidebar(), 215.);
            v.services.scroll.set_offset(gpui::point(px(0.), px(0.)));
            v.focus_search(true);
            cx.notify();
        });
    }).unwrap();
}
