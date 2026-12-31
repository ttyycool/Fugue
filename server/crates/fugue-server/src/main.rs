#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

#[cfg(target_os = "macos")]
mod mac_menu;
mod runtime_info;

use fugue_server::legacy_control::serve_legacy_control;
use fugue_server::server_config::CliOverrides;
use fugue_server::state::{ServerState, StopRequest, SERVER_VERSION};
use fugue_server::state_dirs::StateLayout;
use fugue_server::transport::serve_local_ipc;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use tracing::info;

struct Config {
    /// Runtime and persistent directories (`state_dirs.rs`); `--state-dir` puts both in one.
    layout: StateLayout,
    server_socket: PathBuf,
    control_socket: PathBuf,
    shell_integration_dir: Option<PathBuf>,
    /// Command-line and environment settings; the rest comes from `server-config.json`.
    overrides: CliOverrides,
}

#[cfg(windows)]
fn sanitize_pipe_component(raw: &str) -> String {
    raw.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect()
}

fn default_ipc_paths(state_dir: &std::path::Path) -> (PathBuf, PathBuf) {
    #[cfg(unix)]
    {
        (state_dir.join("server.sock"), state_dir.join("control.sock"))
    }
    #[cfg(windows)]
    {
        let user = sanitize_pipe_component(
            &std::env::var("USERNAME").unwrap_or_else(|_| "user".to_string()),
        );
        let default_dir = fugue_server::state_dirs::default_runtime_dir();
        if fugue_server::state_dirs::same_dir(state_dir, &default_dir) {
            (
                PathBuf::from(format!(r"\\.\pipe\fugue-{user}-server")),
                PathBuf::from(format!(r"\\.\pipe\fugue-{user}-control")),
            )
        } else {
            // Hash custom state_dir so isolated instances/tests get non-colliding Named Pipes
            let mut h: u64 = 0xcbf29ce484222325;
            for b in state_dir.to_string_lossy().as_bytes() {
                h ^= *b as u64;
                h = h.wrapping_mul(0x100000001b3);
            }
            let suffix = format!("{h:016x}");
            (
                PathBuf::from(format!(r"\\.\pipe\fugue-{user}-{}-server", &suffix[..8])),
                PathBuf::from(format!(r"\\.\pipe\fugue-{user}-{}-control", &suffix[..8])),
            )
        }
    }
}

fn parse_args() -> anyhow::Result<Config> {
    // Desktop flags belong to the tray. Its service uses the normal profile,
    // exactly as a login launch without command-line configuration overrides.
    let args: Vec<String> = std::env::args().skip(1).collect();
    #[cfg(windows)]
    let args = if should_launch_win_ui() { Vec::new() } else { args };
    let mut state_dir: Option<PathBuf> = None;
    let mut server_socket: Option<PathBuf> = None;
    let mut control_socket: Option<PathBuf> = None;
    let mut http_bind_override: Option<Option<SocketAddr>> = None;
    let mut preview_port_override: Option<fugue_server::server_config::PreviewPort> = std::env::var("FUGUE_PREVIEW_PORT")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(|s| s.parse())
        .transpose()?;
    let mut auth_token_override: Option<String> = std::env::var("FUGUE_AUTH_TOKEN")
        .ok()
        .filter(|s| !s.trim().is_empty());
    let mut shell_integration_dir: Option<PathBuf> = None;
    let mut relay_override: Option<Option<String>> = std::env::var("FUGUE_RELAY_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(Some);
    let mut tunnel_id_override: Option<String> = std::env::var("FUGUE_TUNNEL_ID")
        .ok()
        .filter(|s| !s.trim().is_empty());
    let mut node_name_override: Option<String> = std::env::var("FUGUE_NODE_NAME")
        .ok()
        .filter(|s| !s.trim().is_empty());
    let mut relay_auth_token_override: Option<String> = std::env::var("FUGUE_RELAY_AUTH_TOKEN")
        .ok()
        .filter(|s| !s.trim().is_empty());

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--daemon" => {
                // Explicit headless daemon mode flag (used by Windows single-exe GUI & service launcher)
            }
            "--version" | "-V" => {
                println!("{}", fugue_server::build_identity::current().version_line(SERVER_VERSION));
                std::process::exit(0);
            }
            "--state-dir" => {
                i += 1;
                state_dir = Some(PathBuf::from(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --state-dir value"))?,
                ));
            }
            "--socket" => {
                i += 1;
                server_socket = Some(PathBuf::from(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --socket value"))?,
                ));
            }
            "--control-socket" => {
                i += 1;
                control_socket = Some(PathBuf::from(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --control-socket value"))?,
                ));
            }
            "--http-bind" => {
                i += 1;
                let raw = args
                    .get(i)
                    .ok_or_else(|| anyhow::anyhow!("missing --http-bind value"))?;
                if raw == "none" {
                    http_bind_override = Some(None);
                } else {
                    http_bind_override = Some(Some(raw.parse()?));
                }
            }
            "--preview-port" => {
                i += 1;
                let raw = args
                    .get(i)
                    .ok_or_else(|| anyhow::anyhow!("missing --preview-port value"))?;
                preview_port_override = Some(raw.parse()?);
            }
            "--auth-token" => {
                i += 1;
                auth_token_override = Some(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --auth-token value"))?
                        .clone(),
                );
            }
            "--shell-integration-dir" => {
                i += 1;
                shell_integration_dir = Some(PathBuf::from(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --shell-integration-dir value"))?,
                ));
            }
            "--relay" => {
                i += 1;
                let raw = args
                    .get(i)
                    .ok_or_else(|| anyhow::anyhow!("missing --relay value"))?;
                if raw == "none" || raw.trim().is_empty() {
                    relay_override = Some(None);
                } else {
                    relay_override = Some(Some(raw.clone()));
                }
            }
            "--relay-auth-token" => {
                i += 1;
                relay_auth_token_override = Some(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --relay-auth-token value"))?
                        .clone(),
                );
            }
            "--tunnel-id" => {
                i += 1;
                tunnel_id_override = Some(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --tunnel-id value"))?
                        .clone(),
                );
            }
            "--node-name" => {
                i += 1;
                node_name_override = Some(
                    args.get(i)
                        .ok_or_else(|| anyhow::anyhow!("missing --node-name value"))?
                        .clone(),
                );
            }
            other => {
                return Err(anyhow::anyhow!("unknown argument: {other}"));
            }
        }
        i += 1;
    }

    if let Some(Some(raw)) = &relay_override {
        fugue_web::relay_client::parse_relay_endpoint(raw)?;
    }

    // A launch at login has no client to supply the shell integration directory.
    #[cfg(target_os = "macos")]
    if shell_integration_dir.is_none() {
        shell_integration_dir = std::env::current_exe().ok()
            .filter(|p| p.file_name().is_some_and(|n| n == "Fugue Server"))
            .and_then(|p| p.ancestors().nth(5).map(|c| c.join("Resources/Fugue_Fugue.bundle/ShellIntegration")))
            .filter(|p| p.is_dir());
    }
    #[cfg(all(windows, debug_assertions))]
    if should_launch_win_ui() {
        if let Some((dir, id)) = fugue_server::win_ui::dev_profile() {
            state_dir = Some(dir);
            server_socket = Some(PathBuf::from(format!(r"\\.\pipe\fugue-dev-{id}")));
            http_bind_override = Some(None);
        }
    }
    let layout = StateLayout::resolve_current(state_dir);
    let (default_srv, default_ctrl) = default_ipc_paths(&layout.runtime_dir);
    Ok(Config {
        server_socket: server_socket.unwrap_or(default_srv),
        control_socket: control_socket.unwrap_or(default_ctrl),
        layout,
        shell_integration_dir,
        overrides: CliOverrides {
            http_bind: http_bind_override,
            preview_port: preview_port_override,
            auth_token: auth_token_override.filter(|t| !t.trim().is_empty()),
            relay: relay_override,
            relay_auth_token: relay_auth_token_override,
            tunnel_id: tunnel_id_override,
            node_name: node_name_override,
        },
    })
}

#[cfg(unix)]
fn acquire_instance_lock(state_dir: &std::path::Path) -> anyhow::Result<Option<std::fs::File>> {
    use std::os::unix::io::AsRawFd;
    let lock_path = state_dir.join("server.lock");
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(&lock_path)?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        return Ok(None);
    }
    Ok(Some(file))
}

#[cfg(windows)]
fn acquire_instance_lock(state_dir: &std::path::Path) -> anyhow::Result<Option<std::fs::File>> {
    use std::os::windows::fs::OpenOptionsExt;
    let lock_path = state_dir.join("server.lock");
    // share_mode(0) grants exclusive access; the Windows kernel automatically releases
    // the handle on process exit or crash, matching Unix flock semantics.
    match std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .share_mode(0)
        .open(&lock_path)
    {
        Ok(file) => Ok(Some(file)),
        Err(err) if err.raw_os_error() == Some(32) || err.kind() == std::io::ErrorKind::PermissionDenied => {
            Ok(None)
        }
        Err(err) => Err(err.into()),
    }
}

#[cfg(not(any(unix, windows)))]
fn acquire_instance_lock(_state_dir: &std::path::Path) -> anyhow::Result<Option<std::fs::File>> {
    Ok(None)
}

#[cfg(windows)]
fn should_launch_win_ui() -> bool {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        return true;
    }
    if args.iter().any(|a| {
        matches!(
            a.as_str(),
            "--daemon"
                | "--version"
                | "-V"
                | "--http-bind"
                | "--preview-port"
                | "--relay"
                | "--state-dir"
                | "--socket"
                | "--control-socket"
                | "--auth-token"
                | "--relay-auth-token"
                | "--tunnel-id"
                | "--node-name"
        )
    }) {
        return false;
    }
    args.iter()
        .any(|a| matches!(a.as_str(), "--ui" | "--minimized" | "--tray" | "--auto-start" | "--show-settings"))
}

fn main() -> anyhow::Result<()> {
    #[cfg(windows)]
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("pty-host")) {
        std::process::exit(fugue_server::state::windows_holder::run_shared());
    }
    #[cfg(windows)]
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("pty-holder")) {
        std::process::exit(fugue_server::state::windows_holder::run());
    }
    // `pty-holder`: the shared terminal host (`fugue_pty::holder`), started by a server. Before
    // anything else: a holder runs no runtime and reads nothing of the server's but its build.
    #[cfg(unix)]
    {
        let args: Vec<String> = std::env::args().skip(1).collect();
        // `app-server-keeper`: a hosted app-server's keeper (`app_server/keeper.rs`).
        if args.first().map(String::as_str) == Some(fugue_server::app_server::keeper::SUBCOMMAND) {
            std::process::exit(fugue_server::app_server::keeper::main(&args[1..]));
        }
        if args.first().map(String::as_str) == Some(fugue_pty::holder::SUBCOMMAND) {
            // Which build this holder runs, read from its bundle now, before an update replaces it.
            let id = fugue_server::build_identity::current();
            let identity = fugue_pty::holder::HolderIdentity { build: id.build.clone(), revision: id.revision.clone() };
            std::process::exit(fugue_pty::holder::run::main(&args[1..], identity, fugue_server::app_server::keeper::run_shared));
        }
    }
    // What the bundle on disk says this build is, before an update can replace it.
    let _ = fugue_server::build_identity::current();
    #[cfg(windows)]
    let startup_image = std::env::current_exe().and_then(std::fs::File::open).ok();
    // `--permissions-probe`: the server's child that reads the permissions afresh (permissions_rpc).
    if let Some(code) =
        fugue_server::permissions_rpc::run_probe_if_asked(&std::env::args().skip(1).collect::<Vec<_>>())
    {
        std::process::exit(code);
    }
    // Called `fugue` (a symlink) or `fugue-server ctl …`: the CLI, not the server.
    {
        let mut argv = std::env::args();
        let argv0 = argv.next().unwrap_or_default();
        let rest: Vec<String> = argv.collect();
        if fugue_server::cli::invoked_as_cli(&argv0, &rest) {
            std::process::exit(fugue_server::cli::run(rest));
        }
    }

    // `fugue-server stop [--keep-terminals]` / `fugue-server restart`: ask the running server.
    #[cfg(unix)]
    {
        let args: Vec<String> = std::env::args().skip(1).collect();
        match args.first().map(String::as_str) {
            Some("stop") => std::process::exit(stop_command(&args[1..], false)),
            Some("restart") => std::process::exit(stop_command(&args[1..], true)),
            _ => {}
        }
    }

    #[cfg(target_os = "macos")]
    if mac_menu::run()? {
        return Ok(());
    }
    #[cfg(windows)]
    if let Some(image) = startup_image {
        fugue_server::build_identity::capture_daemon_image(image);
    }
    #[cfg(windows)]
    if should_launch_win_ui() {
        return fugue_server::win_ui::run_with_server(run_server);
    }
    run_server(None)
}

fn run_server(ready: Option<std::sync::mpsc::Sender<()>>) -> anyhow::Result<()> {
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
    let result = runtime.block_on(async_main(ready));
    // async_main has already closed terminals, stopped services and removed
    // the pid file. A pending blocking task can otherwise keep the Windows
    // daemon alive indefinitely when Tokio drops its worker pool.
    #[cfg(windows)]
    runtime.shutdown_timeout(std::time::Duration::from_secs(2));
    let restart = result?;
    #[cfg(windows)]
    if restart {
        // Wait for async_main's profile locks, IPC handles and runtime to
        // be gone before starting another generation of this executable.
        use std::os::windows::process::CommandExt;
        let mut next = std::process::Command::new(std::env::current_exe()?);
        if should_launch_win_ui() {
            next.args(["--minimized", "--auto-start"]);
        } else {
            next.args(std::env::args_os().skip(1));
        }
        next.creation_flags(0x08000000).stdin(std::process::Stdio::null()).spawn()?;
    }
    #[cfg(not(windows))]
    let _ = restart;
    Ok(())
}

async fn async_main(ready: Option<std::sync::mpsc::Sender<()>>) -> anyhow::Result<bool> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let cfg = parse_args()?;
    let layout = &cfg.layout;
    std::fs::create_dir_all(&layout.runtime_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&layout.runtime_dir, std::fs::Permissions::from_mode(0o700));
    }

    #[cfg(any(unix, windows))]
    let _instance_lock = match acquire_instance_lock(&layout.runtime_dir)? {
        Some(f) => f,
        None => {
            info!(state_dir = %layout.runtime_dir.display(), "another fugue-server instance already holds server.lock; exiting");
            return Ok(false);
        }
    };

    // Only one server may use a persistent directory (one token, one relay tunnel, one Feishu
    // bot), even when their sockets are in different runtime directories.
    std::fs::create_dir_all(&layout.persistent_dir)?;
    #[cfg(any(unix, windows))]
    let _persistent_lock = if layout.is_split() {
        match acquire_instance_lock(&layout.persistent_dir)? {
            Some(f) => Some(f),
            None => {
                tracing::error!(
                    persistent_dir = %layout.persistent_dir.display(),
                    "another fugue-server (started with --state-dir) already uses this persistent directory; exiting"
                );
                return Ok(false);
            }
        }
    } else {
        None
    };

    // Files older versions kept in the runtime directory, which a reboot clears.
    match layout.prepare() {
        Ok(moved) if !moved.is_empty() => info!(
            from = %layout.legacy_dir.as_deref().unwrap_or(&layout.runtime_dir).display(),
            to = %layout.persistent_dir.display(),
            files = %moved.join(", "),
            "moved the server's settings to its persistent directory"
        ),
        Ok(_) => {}
        Err(err) => tracing::warn!(error = %err, "could not prepare the server's directories"),
    }
    info!(
        runtime_dir = %layout.runtime_dir.display(),
        persistent_dir = %layout.persistent_dir.display(),
        "fugue-server directories"
    );

    // ssh tunnels an earlier run of this server left (it was killed): end them (`remote_ssh`).
    #[cfg(unix)]
    fugue_server::remote_ssh::reap_orphans(&fugue_server::remote_ssh::ssh_dir(&layout.runtime_dir));

    let pid_file = layout.runtime_dir.join("server.pid");
    let _ = std::fs::write(&pid_file, format!("{}\n", std::process::id()));

    let state = ServerState::with_layout(layout, cfg.shell_integration_dir.clone());
    // New terminals start in PTY holders, so they outlive this process (on macOS and Windows unless
    // `FUGUE_PTY_HOLDERS=0`; elsewhere only with `FUGUE_PTY_HOLDERS=1`).
    match fugue_server::state::HolderConfig::from_environment() {
        Some(holders) => {
            info!(exe = %holders.exe.display(), "terminals start in PTY holders");
            state.enable_pty_holders(holders);
        }
        None => info!("terminals start directly in the server"),
    }
    // Hosted app-servers run under keepers that outlive this process (`app_server/keeper.rs`;
    // FUGUE_APP_SERVER_KEEPER, FUGUE_APP_SERVER_ORPHAN_SECS).
    #[cfg(any(unix, windows))]
    {
        let keeper = fugue_server::app_server::keeper::KeeperConfig::from_environment();
        info!(on = keeper.is_some(), "hosted app-servers outlive the server");
        state.app_server().set_keeper(keeper);
    }
    // The terminals a previous server left running in holders (its handoff, else its checkpoint
    // and the holders' metadata), before anything can look for them: the Feishu bridge, clients.
    state.restore_terminals();
    // `server-config.json` with this run's overrides: token, relay, HTTP listener.
    state.init_server_config(cfg.overrides.clone())?;
    // The app-server endpoints those terminals' Codex/TRAE CLIs reconnect to.
    #[cfg(target_os = "macos")]
    if ready.is_some() && state.last_start().is_some_and(|s| s["source"] == "handoff") {
        fugue_server::app_server::upgrade::retire_idle_legacy_keepers(&layout.runtime_dir).await;
    }
    let rebound = state.rebind_app_server_endpoints();
    if rebound > 0 {
        info!(endpoints = rebound, "listening on the previous server's app-server endpoints again");
    }
    state.start_http_listener().await?;
    if let Err(error) = state.start_mesh() {
        tracing::warn!(%error, "discovery unavailable, continuing with direct connections");
    }
    state.set_endpoints(
        Some(cfg.server_socket.to_string_lossy().into_owned()),
        Some(cfg.control_socket.to_string_lossy().into_owned()),
        state.http_base_url(),
    );
    if let Some(relay_url) = state.feishu().relay_public_url() {
        info!(
            relay_url = %relay_url,
            connect_url = %format!("{relay_url}/mobile?token=<server token>"),
            "fugue-server outbound relay tunnel enabled"
        );
    }

    // `settings.changed` for the changes no settings RPC made (`settings_events`).
    let _settings_watcher = fugue_server::settings_events::spawn_watcher(&state, std::time::Duration::from_secs(1));
    // `agent.quota_changed` for local statusline & Codex rollout updates (stat-cached, zero network).
    let _quota_watcher = fugue_server::agent_quota::spawn_watcher(&state, std::time::Duration::from_secs(5));

    let info_file = Arc::new(runtime_info::RuntimeInfo::new(&layout.runtime_dir));
    if let Ok(bytes) = serde_json::to_vec_pretty(&state.info_json()) {
        let _ = info_file.write(&bytes);
    }
    let info_state = Arc::clone(&state);
    let background_info = Arc::clone(&info_file);
    let info_task = tokio::spawn(async move {
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(3));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let checkpoint = std::sync::Arc::new(std::sync::Mutex::new(Vec::<u8>::new()));
        loop {
            tick.tick().await;
            if let Ok(bytes) = serde_json::to_vec_pretty(&info_state.info_json()) {
                // On a busy machine the write can take seconds: it runs on the blocking pool,
                // so no runtime worker (and no terminal's traffic behind it) waits for the disk.
                let file = Arc::clone(&background_info);
                let _ = tokio::task::spawn_blocking(move || file.write(&bytes)).await;
            }
            // The layout a server started after a crash rebuilds the terminals' tabs from.
            if info_state.can_keep_terminals() {
                let (state, last) = (Arc::clone(&info_state), Arc::clone(&checkpoint));
                let _ = tokio::task::spawn_blocking(move || {
                    if let Ok(mut last) = last.lock() {
                        state.write_checkpoint(&mut last);
                    }
                })
                .await;
            }
        }
    });

    let ipc_state = Arc::clone(&state);
    let ipc_path = cfg.server_socket.clone();
    let ipc_task = tokio::spawn(async move {
        if let Err(err) = serve_local_ipc(ipc_state, &ipc_path).await {
            tracing::error!(error = %err, "local IPC listener exited");
        }
    });

    let ctrl_state = Arc::clone(&state);
    let ctrl_path = cfg.control_socket.clone();
    let ctrl_task = tokio::spawn(async move {
        if let Err(err) = serve_legacy_control(ctrl_state, &ctrl_path).await {
            tracing::error!(error = %err, "legacy control listener exited");
        }
    });

    if let Some(ready) = ready {
        let _ = ready.send(());
    }
    let shutdown_notify = state.shutdown_handle();
    // SIGTERM (logout, `kill`) and SIGINT stop for real: every terminal ends, no holder is left.
    // SIGUSR1 hands the terminals off and exits (an updater then starts the new binary); SIGUSR2
    // hands them off and starts this binary again (`relaunch`).
    #[cfg(unix)]
    let request = {
        use tokio::signal::unix::{signal, SignalKind};
        let mut sigterm = signal(SignalKind::terminate())?;
        let mut usr1 = signal(SignalKind::user_defined1())?;
        let mut usr2 = signal(SignalKind::user_defined2())?;
        let handoff = |relaunch| StopRequest { restart: true, keep_terminals: true, relaunch };
        tokio::select! {
            _ = tokio::signal::ctrl_c() => StopRequest::STOP,
            _ = sigterm.recv() => StopRequest::STOP,
            _ = usr1.recv() => handoff(false),
            _ = usr2.recv() => handoff(true),
            _ = shutdown_notify.notified() => state.take_stop_request(),
        }
    };
    #[cfg(windows)]
    {
        let ctrl_break = tokio::signal::windows::ctrl_break().ok();
        let ctrl_close = tokio::signal::windows::ctrl_close().ok();
        tokio::select! {
            _ = async {
                if let Ok(mut s) = tokio::signal::windows::ctrl_c() {
                    let _ = s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {},
            _ = async {
                if let Some(mut s) = ctrl_break {
                    let _ = s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {},
            _ = async {
                if let Some(mut s) = ctrl_close {
                    let _ = s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {},
            _ = shutdown_notify.notified() => {},
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {},
            _ = shutdown_notify.notified() => {},
        }
    }
    #[cfg(not(unix))]
    let request = state.take_stop_request();
    // Only holders can keep a terminal running without this process.
    let request = StopRequest { keep_terminals: request.keep_terminals && state.can_keep_terminals(), ..request };
    info!(restart = request.restart, keep_terminals = request.keep_terminals, relaunch = request.relaunch, "fugue-server shutting down");
    // Clients hear it first, while the programs in the terminals still run.
    if state.announce_stopping_as(request) {
        tokio::time::sleep(fugue_server::state::STOPPING_GRACE).await;
    }
    state.feishu().shutdown();
    info_task.abort();
    ipc_task.abort();
    ctrl_task.abort();
    if request.keep_terminals {
        // Snapshots and layout for the next server; the holders and their programs run on.
        if let Err(err) = state.hand_off() {
            tracing::error!(error = %err, "could not write the handoff; the next server rebuilds from the holders");
        }
        state.shutdown_keep_terminals();
    } else {
        state.shutdown_all();
        state.remove_checkpoint();
    }
    #[cfg(unix)]
    {
        let _ = std::fs::remove_file(&cfg.server_socket);
        let _ = std::fs::remove_file(&cfg.control_socket);
    }
    info_file.close();
    let _ = std::fs::remove_file(&pid_file);
    #[cfg(unix)]
    if request.relaunch {
        relaunch();
    }
    Ok(request.relaunch)
}

/// Starts this server's binary again in place (same pid, parent and responsibility): the file on
/// disk now, so an update put there runs. Every descriptor of this run is close-on-exec, the
/// runtime directory's lock with them. A server with a menu bar item then goes on in a new
/// process (`mac_menu`). Returns only when the exec failed.
#[cfg(unix)]
fn relaunch() {
    use std::os::unix::process::CommandExt;
    let exe = std::env::current_exe().ok().map(|p| std::fs::canonicalize(&p).unwrap_or(p));
    let Some(exe) = exe else {
        tracing::error!("cannot relaunch: no executable path");
        return;
    };
    info!(exe = %exe.display(), "relaunching in place");
    let mut again = std::process::Command::new(&exe);
    again.args(std::env::args_os().skip(1));
    #[cfg(target_os = "macos")]
    again.env(mac_menu::RELAUNCHED, "1");
    let err = again.exec();
    tracing::error!(error = %err, "relaunch failed");
}

/// `fugue-server stop [--keep-terminals] [--state-dir DIR | --socket PATH] [--timeout SECS]`:
/// stops the running server (`server.shutdown`: every terminal ends) or, with
/// `--keep-terminals`, hands its terminals to the next server and exits (`server.restart
/// {keep_terminals: true}`; what an updater uses before starting the new binary), and waits for
/// it to exit. `fugue-server restart` hands them off and has the server start its binary again,
/// and waits for it to answer. Exit code 0 when done, 1 otherwise.
#[cfg(unix)]
fn stop_command(args: &[String], restart: bool) -> i32 {
    use serde_json::json;
    use std::time::{Duration, Instant};
    let mut keep = restart;
    let mut timeout = Duration::from_secs(15);
    let mut socket: Option<String> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--keep-terminals" => keep = true,
            "--timeout" => timeout = Duration::from_secs_f64(it.next().and_then(|v| v.parse().ok()).unwrap_or(15.0)),
            "--socket" => socket = it.next().cloned(),
            "--state-dir" => state_dir = it.next().map(PathBuf::from),
            other => {
                eprintln!("fugue-server {}: unknown argument {other}", if restart { "restart" } else { "stop" });
                return 2;
            }
        }
    }
    let path = socket
        .or_else(|| state_dir.map(|d| StateLayout::resolve_current(Some(d)).runtime_dir.join("server.sock").to_string_lossy().into_owned()))
        .or_else(|| fugue_cli::framed::server_socket_path(&std::env::vars().collect()))
        .unwrap_or_else(|| StateLayout::resolve_current(None).runtime_dir.join("server.sock").to_string_lossy().into_owned());
    // The server is gone once it has let go of its runtime directory's lock (the next server can
    // start then); a pid alone could be a zombie its parent has not reaped yet.
    let lock = std::path::Path::new(&path).parent().map(|d| d.join("server.lock"));
    let released = |pid: i32| -> bool {
        if let Some(Ok(file)) = lock.as_ref().map(std::fs::File::open) {
            use std::os::fd::AsRawFd;
            if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
                unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_UN) };
                return true;
            }
            return false;
        }
        pid <= 0 || (unsafe { libc::kill(pid, 0) } != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH))
    };
    let Some(mut sock) = fugue_cli::framed::FramedSocket::open(&path, Duration::from_secs(3)) else {
        eprintln!("no fugue-server answers at {path}");
        return 1;
    };
    let info = sock.rpc("server.info", json!({})).unwrap_or_default();
    let pid = info["server_pid"].as_i64().unwrap_or(0) as i32;
    let started = info["started_at_ms"].as_i64().unwrap_or(0);
    let (method, params) = match (restart, keep) {
        (true, _) => ("server.restart", json!({ "keep_terminals": true, "relaunch": true })),
        (false, true) => ("server.restart", json!({ "keep_terminals": true })),
        (false, false) => ("server.shutdown", json!({})),
    };
    match sock.rpc(method, params) {
        Ok(_) => {}
        Err(fugue_cli::framed::RpcError::Refused(failure)) => {
            eprintln!("fugue-server refused {method}: {}", failure.message);
            return 1;
        }
        // The server may close the connection as it goes.
        Err(fugue_cli::framed::RpcError::Unavailable) => {}
    }
    drop(sock);
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
        if restart {
            let again = fugue_cli::framed::FramedSocket::open(&path, Duration::from_millis(500))
                .and_then(|mut s| s.rpc("server.info", json!({})).ok());
            if again.is_some_and(|i| i["started_at_ms"].as_i64().unwrap_or(0) > started) {
                println!("fugue-server restarted; its terminals kept running");
                return 0;
            }
        } else if released(pid) {
            println!("fugue-server stopped{}", if keep { "; its terminals keep running for the next server" } else { "" });
            return 0;
        }
    }
    eprintln!("fugue-server did not {} within {}s", if restart { "come back" } else { "exit" }, timeout.as_secs());
    1
}
