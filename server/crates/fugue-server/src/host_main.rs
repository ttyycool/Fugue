//! Minimal entry point for the Mac app's detached Fugue Host. It never loads
//! the menu, starts the RPC server, or owns a second set of server settings.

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

#[cfg(not(unix))]
fn main() {}
