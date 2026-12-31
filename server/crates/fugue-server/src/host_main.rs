//! Minimal entry point for the app's detached Fugue Host. It never loads
//! the menu, starts the RPC server, or owns a second set of server settings.

#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(unix)]
fn main() {
    use fugue_pty::holder;
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) != Some(holder::SUBCOMMAND) {
        std::process::exit(2);
    }
    let id = fugue_server::build_identity::current();
    let identity = holder::HolderIdentity { build: id.build.clone(), revision: id.revision.clone() };
    std::process::exit(holder::run::main(&args[1..], identity, fugue_server::app_server::keeper::run_shared));
}

#[cfg(windows)]
fn main() {
    if std::env::args_os().nth(1).as_deref() != Some(std::ffi::OsStr::new("pty-host")) {
        std::process::exit(2);
    }
    std::process::exit(fugue_server::state::windows_holder::run_shared());
}

#[cfg(not(any(windows, unix)))]
fn main() {}
