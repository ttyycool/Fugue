//! Attaching a Codex/TRAE command to the hosted app-server: `codex [args]` becomes
//! `codex --remote <endpoint> --remote-auth-token-env FUGUE_APP_SERVER_TOKEN [-C <cwd>] [args]`.
//! Only the interactive terminal UI is attached (no subcommand, or `resume` / `fork`); `exec`,
//! `login`, `mcp`, `app-server`, `--help` and the rest run as typed, and so does a command that
//! already names a `--remote`.

use crate::agent_launch::shell::{CommandLine, Word};

/// Subcommands that start the terminal UI.
const TUI_SUBCOMMANDS: &[&str] = &["resume", "fork"];

/// Options of the CLI that take a value (so their value is not read as a subcommand).
const VALUE_OPTIONS: &[&str] = &[
    "-c", "--config", "-m", "--model", "-p", "--profile", "-s", "--sandbox", "-a", "--ask-for-approval",
    "-C", "--cd", "-i", "--image", "--enable", "--disable", "--add-dir", "--local-provider",
    "--remote-auth-token-env", "--oss-provider",
];

/// Arguments that make the CLI print and exit.
const INFO_FLAGS: &[&str] = &["-h", "--help", "-V", "--version"];

/// Whether `args` (after the program) start the terminal UI and are not attached yet.
pub fn wants_attach(args: &[String]) -> bool {
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--remote" || a.starts_with("--remote=") || INFO_FLAGS.contains(&a) {
            return false;
        }
        if a == "--" {
            return true;
        }
        if a.starts_with('-') {
            if VALUE_OPTIONS.contains(&a) {
                i += 1;
            }
            i += 1;
            continue;
        }
        // The first positional: a subcommand or the prompt.
        return TUI_SUBCOMMANDS.contains(&a) || !is_known_subcommand(a);
    }
    true
}

fn is_known_subcommand(word: &str) -> bool {
    matches!(
        word,
        "exec" | "e" | "review" | "login" | "logout" | "mcp" | "mcp-server" | "plugin" | "app-server"
            | "remote-control" | "app" | "completion" | "update" | "doctor" | "sandbox" | "debug"
            | "queue" | "archive" | "delete" | "migrate-rollouts" | "migrate-nfs-db" | "unarchive"
            | "exec-server" | "features" | "help" | "apply" | "a" | "cloud" | "agents" | "resume" | "fork"
    )
}

fn has_cd(args: &[String]) -> bool {
    args.iter().any(|a| a == "-C" || a == "--cd" || a.starts_with("--cd="))
}

/// The words inserted after the program.
pub fn attach_args(url: &str, cwd: Option<&str>, args: &[String]) -> Vec<String> {
    let mut out = vec![
        "--remote".to_string(),
        url.to_string(),
        "--remote-auth-token-env".to_string(),
        super::TOKEN_ENV.to_string(),
    ];
    if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
        if !has_cd(args) {
            out.push("-C".into());
            out.push(cwd.to_string());
        }
    }
    out
}

/// `argv` attached to `url`, or None when it is not a terminal UI invocation to attach.
pub fn attach_argv(argv: &[String], url: &str, cwd: Option<&str>) -> Option<Vec<String>> {
    let (program, args) = argv.split_first()?;
    if !wants_attach(args) {
        return None;
    }
    let mut out = vec![program.clone()];
    out.extend(attach_args(url, cwd, args));
    out.extend(args.iter().cloned());
    Some(out)
}

/// The same for a command line `agent.launch` types into a shell. True when it changed.
pub fn attach_line(line: &mut CommandLine, url: &str, cwd: Option<&str>) -> bool {
    if line.words.is_empty() {
        return false;
    }
    let args: Vec<String> = line.argv().into_iter().skip(1).collect();
    if !wants_attach(&args) {
        return false;
    }
    let inserted: Vec<Word> = attach_args(url, cwd, &args)
        .into_iter()
        .enumerate()
        .map(|(i, w)| if i % 2 == 0 { Word::Lit(w) } else { Word::IfNeeded(w) })
        .collect();
    line.words.splice(1..1, inserted);
    true
}
