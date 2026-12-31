#![allow(dead_code)]

use fugue_core::agents;
mod app_icon;
mod icon_pixels;
mod program;
mod chrome;
mod config;
mod cursor_effect;
mod floating;
mod host_settings;
mod language;
mod model;
mod session_clear;
mod notifications;
mod palette_material;
mod palette_options;
mod palette_search;
mod relay;
mod remote;
mod remote_links;
mod server_settings;
mod shell_directory;
mod shortcuts;
mod terminal;
mod terminal_colors;
mod theme;
mod tray;
mod typography;
mod workspace_view;

use crate::workspace_view::LaunchArgs;
use gpui::Application;

fn parse_launch_args(mut args: impl Iterator<Item = String>) -> LaunchArgs {
    use workspace_view::server_window::Jump;
    let mut out = LaunchArgs::default();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--connect" => out.connect_address = args.next(),
            "--token" => out.connect_token = args.next(),
            "--light" => out.force_light = Some(true),
            "--dark" => out.force_light = Some(false),
            "--open-menu" => out.open_app_menu = true,
            "--open-remote" => out.open_add_remote = true,
            "--open-settings" => out.open_settings = true,
            "--server-settings" | "--show-settings" => out.server_settings = true,
            "--page" => out.server_jump = args.next().as_deref().and_then(Jump::named),
            "--show-window" => out.show_window = true,
            "--pair-mobile" => out.server_jump = Some(Jump::Pair),
            "--setup-relay" => out.server_jump = Some(Jump::Relay),
            _ => {}
        }
    }
    out
}

#[cfg(all(windows, debug_assertions, feature="visual-tests"))]
mod visual_cli;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Frontend {
    Terminal,
    Agents,
}

static FRONTEND: std::sync::OnceLock<Frontend> = std::sync::OnceLock::new();

fn agents_app() -> bool {
    cfg!(feature = "agents-ui")
        && (!cfg!(feature = "terminal-ui") || FRONTEND.get() == Some(&Frontend::Agents))
}

pub fn run(frontend: Frontend) {
    let mut launch_args = parse_launch_args(std::env::args().skip(1));
    let frontend = if launch_args.server_settings { Frontend::Terminal } else { frontend };
    FRONTEND.set(frontend).expect("one frontend per process");
    #[cfg(all(windows, debug_assertions, feature="visual-tests"))]
    if visual_cli::run() {return}
    #[cfg(all(windows, debug_assertions, feature="visual-tests"))]
    if let Some(thread) = std::env::args().skip_while(|a| a != "--fugue-test-history").nth(1).or_else(|| {
        let exe = std::env::current_exe().ok()?;
        if exe.file_name()? != "codex.exe" || !exe.with_file_name("isolated-restore").is_file() {
            return None;
        }
        let id = std::env::args().skip_while(|a| a != "resume").nth(1)?;
        println!("Reopened saved thread {id}");
        std::thread::sleep(std::time::Duration::from_millis(1800));
        Some(id)
    }) {
        let thread = thread.parse::<uuid::Uuid>().unwrap();
        // Let the ConPTY startup title arrive before the TUI reports its own.
        println!("Restoring session...");
        if std::env::args().any(|a| a == "--fugue-test-startup") {
            // Hold the ConPTY-generated title until the test has seen a
            // process poll and captured the initial pane and tab headers.
            std::io::stdin().read_line(&mut String::new()).unwrap();
        } else {
            std::thread::sleep(std::time::Duration::from_millis(850));
        }
        let title: Vec<u16> = thread.to_string().encode_utf16().chain([0]).collect();
        #[link(name="kernel32")]
        extern "system" {
            fn SetConsoleTitleW(title:*const u16)->i32;
            fn GetStdHandle(id:u32)->isize;
            fn GetConsoleMode(handle:isize,mode:*mut u32)->i32;
            fn SetConsoleMode(handle:isize,mode:u32)->i32;
        }
        unsafe {
            let handle=GetStdHandle(-11_i32 as u32);
            let mut mode=0;
            if GetConsoleMode(handle,&mut mode)!=0 {
                SetConsoleMode(handle,mode|4);
            }
            SetConsoleTitleW(title.as_ptr());
        }
        println!("\x1b]0;{thread}\x07Session restored. Waiting for input.");
        let mut command=String::new();
        std::io::stdin().read_line(&mut command).unwrap();
        if command.trim()=="live" {
            println!("Current Meridian report");
            std::io::stdin().read_line(&mut command).unwrap();
        }
        return;
    }
    use tracing_subscriber::prelude::*;
    tracing_subscriber::fmt()
        .with_file(cfg!(feature = "visual-tests"))
        .with_line_number(cfg!(feature = "visual-tests"))
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("warn")),
        )
        .finish()
        .with(workspace_view::ProcessLog)
        .init();

    #[cfg(windows)]
    let _companion_guard = {
        use workspace_view::desktop::{companion, reveal_existing};
        let dev = cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some();
        if agents_app() || dev {
            let id = match (agents_app(), dev) {
                (true, true) => windows::core::w!("Fugue.Agents.Dev"),
                (true, false) => windows::core::w!("Fugue.Agents"),
                _ => windows::core::w!("Fugue.Dev"),
            };
            unsafe { let _ = windows::Win32::UI::Shell::SetCurrentProcessExplicitAppUserModelID(id); }
        }
        if launch_args.server_settings {
            None
        } else {
            if !agents_app() && launch_args.show_window && reveal_existing() {
                return;
            }
            match companion::prepare() {
                Ok(companion::Startup::Start { lock, reveal }) => {
                    launch_args.show_window |= reveal;
                    lock
                }
                Ok(companion::Startup::Forwarded) => return,
                Err(error) => {
                    tracing::error!("Could not activate Fugue: {error:#}");
                    return;
                }
            }
        }
    };
    let _settings_guard = if launch_args.server_settings {
        if workspace_view::server_window::activate_existing(launch_args.server_jump) { return; }
        let Some(lock)=workspace_view::server_window::claim(launch_args.server_jump) else { return; };
        Some(lock)
    } else { None };
    Application::new().run(move |cx| workspace_view::desktop::start(launch_args, cx));
}

#[cfg(test)]
mod tests {
    use crate::config::RemoteHostKind;
    use crate::model::{PaneLayout, SplitAxis};
    use crate::remote::ParsedRemoteAddress;
    use crate::theme::FugueTheme;
    use uuid::Uuid;

    #[test]
    fn bundled_theme_catalog_loads_macos_defaults() {
        let dark = FugueTheme::default_dark();
        let light = FugueTheme::default_light();
        assert_eq!(dark.id, "merino-dark");
        assert!(dark.dark);
        assert_eq!(light.id, "lavender-postcard");
        assert!(!light.dark);
        assert!(FugueTheme::catalog().len() >= 10);
    }

    #[test]
    fn remote_address_parser_matches_macos_rules() {
        let ssh = ParsedRemoteAddress::parse("ssh://devbox.qa@192.0.2.22").unwrap();
        assert_eq!(ssh.kind, RemoteHostKind::Ssh);
        assert_eq!(ssh.ssh_target.as_deref(), Some("devbox.qa@192.0.2.22"));

        let short = ParsedRemoteAddress::parse("devbox.qa@192.0.2.22").unwrap();
        assert_eq!(short.kind, RemoteHostKind::Ssh);
        assert_eq!(short.normalized_address, "ssh://devbox.qa@192.0.2.22");

        let mobile =
            ParsedRemoteAddress::parse("http://192.0.2.22:17777/mobile?token=secret99").unwrap();
        assert_eq!(mobile.kind, RemoteHostKind::Http);
        assert_eq!(mobile.normalized_address, "http://192.0.2.22:17777");
        assert_eq!(
            mobile.ws_url.as_deref(),
            Some("ws://192.0.2.22:17777/v1/ws")
        );
        assert_eq!(mobile.extracted_token.as_deref(), Some("secret99"));
    }

    #[test]
    fn pane_layout_split_remove_and_balance() {
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        let c = Uuid::new_v4();
        let layout = PaneLayout::Leaf(a)
            .split_leaf(a, SplitAxis::Columns, b)
            .split_leaf(b, SplitAxis::Rows, c);
        assert_eq!(layout.pane_ids(), vec![a, b, c]);
        let after = layout.remove_leaf(b).unwrap();
        assert_eq!(after.pane_ids(), vec![a, c]);
        assert_eq!(after.balanced().pane_ids(), vec![a, c]);
    }
}
