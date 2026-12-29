//! The `fugue` command line, on every platform.
//!
//! A port of the Swift CLI (`Sources/FugueCLI`, `Sources/FugueControlProtocol`) with the same
//! commands, options, help, messages, exit codes and output (`--json` byte for byte), plus the
//! fugue-server edition's `peers`, `hosts`, `pairing` and agent hook commands. It speaks the
//! control socket's line protocol to the Fugue app or this machine's fugue-server (Unix sockets;
//! the server's named pipe on Windows) and the server's framed RPC for its registry and peers.
//!
//! Built as the standalone `fugue` binary and linked into `fugue-server` (`fugue-server ctl …`).

pub mod ask_hook;
pub mod browser;
pub mod catalog;
pub mod client;
pub mod edition;
pub mod failure;
pub mod formatter;
pub mod framed;
pub mod help;
pub mod hook_stdin;
pub mod json;
pub mod open_url;
pub mod parser;
pub mod remote;
pub mod request;
pub mod runner;
pub mod schedule;
pub mod session_start;
pub mod state_dir;
pub mod statusline;

/// Runs the CLI with this process's arguments (without argv0) and environment; returns the exit
/// status.
pub fn run(args: Vec<String>) -> i32 {
    let env: state_dir::Env = std::env::vars().collect();
    runner::run(args, env)
}
