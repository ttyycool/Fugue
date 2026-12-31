//! Whether a Claude Code, Codex, TRAE or Antigravity conversation may be reopened by itself in a new
//! terminal.
//!
//! A new terminal starts the user's login shell, so it has what the shell's profile sets
//! (`ANTHROPIC_API_KEY` exported in `~/.zshrc`, a company gateway's `ANTHROPIC_BASE_URL`, a global
//! `CLAUDE_CONFIG_DIR`). A conversation started that way reopens the same way. One started by a
//! launcher of its own, or with one of these variables set differently (a wrapper or an inline
//! assignment), would reopen under another account, backend or config folder without the user
//! noticing: that one is left to reopen by hand.
//!
//! The comparison is made with the login shell's environment as `terminal_env` read it. Values
//! stay in memory; only whether they are equal comes out. Unknown (the login shell not read yet,
//! or it failed or timed out) counts as equal, so an ordinary user's conversations reopen.
//!
//! Codex and TRAE keep their account, settings and conversations in one folder (`CODEX_HOME`, else
//! `~/.codex`), so that folder is what counts ([`codex_setup_differs`]); Antigravity in the one its
//! options name ([`antigravity_folder`]), else `~/.gemini`. What cannot be told is said to be so: whoever would start the agent again, or hand it a message, then looks for the
//! conversation in the usual folder ([`usual_folder_has`]), and leaves it alone if it is not there.

use crate::agent_launch::agents::Agent;
use std::path::{Path, PathBuf};

/// `agent.resume_by_hand {block_id}` answers whether that block's Claude Code is left to reopen
/// by hand.
pub const FEATURE: &str = "agent_resume_by_hand.v1";
/// It answers for a Codex and a TRAE, too. (An earlier server says no, whatever their folder.)
pub const CODEX_FEATURE: &str = "agent_resume_by_hand.v2";

/// Variables that choose Claude Code's account, backend or config folder.
pub const SETUP_VARS: [&str; 4] = ["CLAUDE_CONFIG_DIR", "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"];

/// Started by another command than `claude`: a launcher of its own such as `claude-work`. Not
/// `node` running its script, a shell, `env`, nor the native binary under its version number.
pub fn custom_launcher(argv: &[String]) -> bool {
    let program = argv.first().map(String::as_str).unwrap_or("");
    let name = program.rsplit('/').next().unwrap_or(program).trim_start_matches('-');
    !name.is_empty() && name != Agent::Claude.launch_executable() && !is_runtime_or_shell(name) && !is_version_name(name)
}

/// Whether one of [`SETUP_VARS`] in the agent's processes `pids` differs from the login shell's
/// (`baseline`): set there and not in the login shell, set to another value, or unset although
/// the login shell sets it. `read(pid, var)` is the process's value (`Some(None)` unset, `None`
/// unreadable: skipped). No baseline: nothing differs.
pub fn setup_differs(
    pids: &[i32],
    baseline: Option<&[(String, String)]>,
    read: impl Fn(i32, &str) -> Option<Option<String>>,
) -> bool {
    let Some(baseline) = baseline else { return false };
    let normal = |var: &str| baseline.iter().find(|(k, _)| k == var).map(|(_, v)| v.as_str()).filter(|v| !v.trim().is_empty());
    SETUP_VARS.iter().any(|var| {
        pids.iter().any(|pid| match read(*pid, var) {
            Some(value) => value.as_deref().filter(|v| !v.trim().is_empty()) != normal(var),
            None => false,
        })
    })
}

/// [`custom_launcher`] or [`setup_differs`].
pub fn needs_manual_resume(
    argv: &[String],
    pids: &[i32],
    baseline: Option<&[(String, String)]>,
    read: impl Fn(i32, &str) -> Option<Option<String>>,
) -> bool {
    custom_launcher(argv) || setup_differs(pids, baseline, read)
}

/// A live terminal's program in front (`foreground_pid`) and its job's members, not the
/// terminal's own shell (`pid`).
fn agent_pids(pid: i32, foreground_group: i32, foreground_pid: i32) -> Vec<i32> {
    let mut pids = vec![foreground_pid];
    pids.extend(fugue_pty::job_pids(pid, foreground_group));
    // An agent the terminal was opened with is its own process.
    pids.retain(|p| *p > 0 && (*p != pid || *p == foreground_pid));
    pids.dedup();
    pids
}

/// [`needs_manual_resume`] for a live terminal (its program's `argv`), compared with the login
/// shell's environment as already read (never waited for).
pub fn block_needs_manual_resume(argv: &[String], pid: i32, foreground_group: i32, foreground_pid: i32) -> bool {
    let baseline = crate::terminal_env::login_environment_if_read();
    needs_manual_resume(argv, &agent_pids(pid, foreground_group, foreground_pid), baseline.as_deref(), fugue_pty::read_process_env_var)
}

/// Whether the agent in a live terminal was started with an account, backend or config folder a
/// new terminal would not give it; None while that cannot be told. Always no for an agent other
/// than Claude Code, Codex, TRAE and Antigravity: nothing is known of how those choose theirs.
pub fn block_own_setup(agent: Agent, argv: &[String], pid: i32, foreground_group: i32, foreground_pid: i32) -> Option<bool> {
    let pids = agent_pids(pid, foreground_group, foreground_pid);
    let baseline = crate::terminal_env::login_environment_if_read();
    let read = fugue_pty::read_process_env_var;
    match agent {
        Agent::Claude if custom_launcher(argv) => Some(true),
        Agent::Claude => {
            let known = baseline.is_some() && pids.iter().any(|p| read(*p, SETUP_VARS[0]).is_some());
            known.then(|| setup_differs(&pids, baseline.as_deref(), read))
        }
        Agent::Codex | Agent::Traex => codex_setup_differs(agent, &pids, baseline.as_deref(), &locate_home()?, read),
        Agent::Agy if folder_readable(agent) => {
            let usual = agent_folder(agent, |_| None, &locate_home()?);
            Some(!same_folder(&running_folder(agent, pid, foreground_group, foreground_pid)?, &usual))
        }
        _ => Some(false),
    }
}

fn locate_home() -> Option<PathBuf> {
    crate::agent_launch::locate::home_dir()
}

/// The variables that name the folder Codex or TRAE keeps its account, settings and conversations
/// in; none for another agent.
pub fn folder_vars(agent: Agent) -> &'static [&'static str] {
    match agent {
        Agent::Codex => &["CODEX_HOME"],
        Agent::Traex => &["TRAECLI_HOME", "TRAE_HOME"],
        _ => &[],
    }
}

/// Whether the folder an agent's process keeps them in can be read off that process.
pub fn folder_readable(agent: Agent) -> bool {
    cfg!(any(target_os = "macos", target_os = "linux")) && matches!(agent, Agent::Claude | Agent::Codex | Agent::Traex | Agent::Agy)
}

/// That folder (Claude Code's: `CLAUDE_CONFIG_DIR`) with the variables `var` gives, for a user
/// whose home is `home`.
fn agent_folder(agent: Agent, var: impl Fn(&str) -> Option<String>, home: &Path) -> PathBuf {
    let set = |name: &str| var(name).filter(|v| !v.trim().is_empty()).map(PathBuf::from);
    match agent {
        Agent::Claude => set("CLAUDE_CONFIG_DIR").unwrap_or_else(|| home.join(".claude")),
        Agent::Traex => set("TRAECLI_HOME").or_else(|| set("TRAE_HOME").map(|dir| dir.join("cli"))).unwrap_or_else(|| home.join(".trae/cli")),
        // No variable moves it ([`antigravity_folder`]).
        Agent::Agy => antigravity_folder(&[], home),
        _ => set("CODEX_HOME").unwrap_or_else(|| home.join(".codex")),
    }
}

/// Where Antigravity keeps its account and conversations, in its folder.
const ANTIGRAVITY_DATA: &str = "antigravity-cli";

/// The folder of an Antigravity started with `args`: `--gemini_dir`'s, which it takes from the home
/// when it is not a whole path, else `~/.gemini`. With `--app_data_dir` it keeps its account and
/// conversations in the folder of that name in there, not in the usual one: that one, then.
fn antigravity_folder(args: &[String], home: &Path) -> PathBuf {
    let dir = home.join(option_value(args, "gemini_dir").unwrap_or(".gemini"));
    match option_value(args, "app_data_dir").filter(|name| *name != ANTIGRAVITY_DATA) {
        Some(name) => dir.join(name),
        None => dir,
    }
}

/// The value of Antigravity's option `name` in `args`, as it reads them: `--name=value` or
/// `--name value`, with one dash as well, the last one of several.
fn option_value<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
    let mut found = None;
    let mut args = args.iter().skip(1).map(String::as_str).take_while(|arg| *arg != "--");
    while let Some(arg) = args.next() {
        let Some(option) = arg.strip_prefix("--").or_else(|| arg.strip_prefix('-')) else { continue };
        match option.split_once('=') {
            Some((option, value)) if option == name => found = Some(value),
            None if option == name => found = args.next(),
            // A prompt is no option, whatever it begins with.
            None if ["i", "prompt-interactive", "p", "print", "prompt"].contains(&option) => drop(args.next()),
            _ => {}
        }
    }
    found.filter(|value| !value.is_empty())
}

/// The folder the agent's process `pid` keeps its account and conversations in; None for an
/// agent of which nothing is known of how it chooses it, and when the process cannot be read.
pub fn process_folder(agent: Agent, pid: i32) -> Option<PathBuf> {
    let read = |name: &str| fugue_pty::read_process_env_var(pid, name);
    let home = read("HOME").filter(|_| folder_readable(agent))?;
    let home = home.filter(|h| !h.is_empty()).map(PathBuf::from).or_else(locate_home)?;
    if agent == Agent::Agy {
        return Some(antigravity_folder(&fugue_pty::read_process_args(pid)?, &home));
    }
    Some(agent_folder(agent, |name| read(name).flatten(), &home))
}

/// [`process_folder`] of the agent in a live terminal: of its own program's process, else (a
/// program of another name) of the one in front.
pub fn running_folder(agent: Agent, pid: i32, foreground_group: i32, foreground_pid: i32) -> Option<PathBuf> {
    let pids = agent_pids(pid, foreground_group, foreground_pid);
    let is_agent = |pid: &i32| {
        let executable = fugue_pty::executable_path(*pid).unwrap_or_default();
        super::own_command_probe::agent_of_program(&executable, &fugue_pty::read_process_argv(*pid)) == Some(agent)
    };
    process_folder(agent, pids.iter().copied().find(is_agent).unwrap_or(foreground_pid))
}

/// The folder an agent started in a new terminal would use; None while the login shell's
/// variables are not read.
pub fn usual_folder(agent: Agent) -> Option<PathBuf> {
    let baseline = crate::terminal_env::login_environment_if_read()?;
    Some(agent_folder(agent, |name| var_in(&baseline, name), &locate_home()?))
}

pub fn same_folder(a: &Path, b: &Path) -> bool {
    a == b || matches!((a.canonicalize(), b.canonicalize()), (Ok(a), Ok(b)) if a == b)
}

/// Whether one of the processes `pids` has Codex (or TRAE, `agent`) use another folder than a new
/// terminal would (`baseline`, the login shell's environment). None: no process can be read, or
/// one names a folder and it is not known whether the user's profile does.
pub fn codex_setup_differs(
    agent: Agent,
    pids: &[i32],
    baseline: Option<&[(String, String)]>,
    home: &Path,
    read: impl Fn(i32, &str) -> Option<Option<String>>,
) -> Option<bool> {
    let usual = agent_folder(agent, |name| var_in(baseline?, name), home);
    let mut known = None;
    let mut unsure = false;
    for pid in pids {
        let Some(own_home) = read(*pid, "HOME") else { continue };
        let own_home = own_home.filter(|h| !h.is_empty()).map_or_else(|| home.to_path_buf(), PathBuf::from);
        if same_folder(&agent_folder(agent, |name| read(*pid, name).flatten(), &own_home), &usual) {
            known = Some(false);
        } else if baseline.is_some() {
            return Some(true);
        } else {
            unsure = true;
        }
    }
    known.filter(|_| !unsure)
}

fn var_in(env: &[(String, String)], name: &str) -> Option<String> {
    env.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone())
}

/// Whether conversation `session_id` is in the folder a Claude Code, Codex, TRAE or Antigravity in
/// a new terminal would use.
pub fn usual_folder_has(agent: Agent, session_id: &str) -> bool {
    let baseline = crate::terminal_env::login_environment_if_read().unwrap_or_default();
    let Some(home) = locate_home().filter(|_| !session_id.is_empty() && !session_id.contains(['/', '\\'])) else { return false };
    match agent {
        Agent::Codex | Agent::Traex => {
            let folder = agent_folder(agent, |name| var_in(&baseline, name), &home);
            fugue_conversations::codex_lookup::find_rollout(&folder.join("sessions"), session_id).is_some()
        }
        Agent::Claude => {
            let folder = agent_folder(agent, |name| var_in(&baseline, name), &home);
            let projects = std::fs::read_dir(folder.join("projects")).into_iter().flatten().flatten();
            projects.into_iter().any(|project| project.path().join(format!("{session_id}.jsonl")).is_file())
        }
        Agent::Agy => {
            let data = agent_folder(agent, |_| None, &home).join(ANTIGRAVITY_DATA);
            data.join("conversations").join(format!("{session_id}.db")).is_file() || data.join("brain").join(session_id).is_dir()
        }
        _ => false,
    }
}

/// Whether `program` (an `argv[0]`'s name) is an interpreter, shell or launcher rather than the
/// agent (`node …/cli.js`, `sh …/claude`, `env …`).
pub fn is_runtime_or_shell(name: &str) -> bool {
    matches!(name, "node" | "nodejs" | "bun" | "deno" | "env" | "python" | "python3" | "npx" | "npm" | "pnpm" | "yarn")
        || fugue_pty::is_known_shell(name)
        || fugue_pty::is_forking_launcher(name)
}

/// The native Claude Code binary runs under its version (`~/.local/share/claude/versions/2.1.339`).
pub(super) fn is_version_name(name: &str) -> bool {
    let parts: Vec<&str> = name.split('.').collect();
    parts.len() >= 2 && parts.iter().all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(list: &[&str]) -> Vec<String> {
        list.iter().map(|w| w.to_string()).collect()
    }

    /// An ordinary user's variables come from the shell profile, which a new terminal loads too:
    /// equal to the login shell's, the conversation reopens by itself. A wrapper's own values, a
    /// variable the profile does not set, or one it sets but the process lacks, do not.
    #[test]
    fn only_a_setup_a_new_terminal_would_not_give_is_left_to_reopen_by_hand() {
        let profile = vec![
            ("ANTHROPIC_API_KEY".to_string(), "from-profile".to_string()),
            ("PATH".to_string(), "/usr/bin".to_string()),
        ];
        let env = |vars: &'static [(&'static str, &'static str)]| {
            move |_pid: i32, var: &str| Some(vars.iter().find(|(k, _)| *k == var).map(|(_, v)| v.to_string()))
        };
        let pids = [42];
        // `export ANTHROPIC_API_KEY=…` in the profile, plain `claude`: reopens.
        assert!(!needs_manual_resume(&words(&["claude"]), &pids, Some(&profile), env(&[("ANTHROPIC_API_KEY", "from-profile")])));
        // A wrapper with its own key, gateway or config folder: by hand.
        assert!(needs_manual_resume(&words(&["claude"]), &pids, Some(&profile), env(&[("ANTHROPIC_API_KEY", "other")])));
        assert!(needs_manual_resume(
            &words(&["claude"]),
            &pids,
            Some(&profile),
            env(&[("ANTHROPIC_API_KEY", "from-profile"), ("ANTHROPIC_BASE_URL", "https://gateway.example"), ("CLAUDE_CONFIG_DIR", "/work")])
        ));
        // The profile sets one the process went without: a new terminal would add it.
        assert!(needs_manual_resume(&words(&["claude"]), &pids, Some(&profile), env(&[])));
        // A launcher of its own, whatever its environment.
        assert!(needs_manual_resume(&words(&["claude-work"]), &pids, Some(&profile), env(&[("ANTHROPIC_API_KEY", "from-profile")])));
        // The login shell not read (yet, failed, timed out): as an ordinary user.
        assert!(!needs_manual_resume(&words(&["claude"]), &pids, None, env(&[("ANTHROPIC_API_KEY", "other")])));
        // A process whose environment cannot be read says nothing.
        assert!(!needs_manual_resume(&words(&["claude"]), &pids, Some(&profile), |_pid, _var| None));
        // Blank is unset.
        assert!(!setup_differs(&pids, Some(&[("CLAUDE_CONFIG_DIR".to_string(), " ".to_string())]), env(&[])));
    }

    /// Codex: the folder, by whatever names it. Not known is not no.
    #[test]
    fn a_codex_in_another_folder_than_a_new_terminals_differs() {
        let home = Path::new("/home/me");
        let profile = |folder: &str| vec![("CODEX_HOME".to_string(), folder.to_string())];
        // One process: its CODEX_HOME and HOME, None when they cannot be read.
        type Env = Option<(Option<&'static str>, &'static str)>;
        let differs = |processes: &[Env], baseline: Option<&[(String, String)]>| {
            let pids: Vec<i32> = (0..processes.len() as i32).collect();
            codex_setup_differs(Agent::Codex, &pids, baseline, home, |pid, var| {
                processes[pid as usize].map(|(folder, home)| if var == "HOME" { Some(home.to_string()) } else { folder.map(String::from) })
            })
        };
        let usual: Env = Some((None, "/home/me"));
        let named: Env = Some((Some("/home/me/.codex"), "/home/me"));
        let own: Env = Some((Some("/work/codex"), "/home/me"));
        let other_home: Env = Some((None, "/work"));
        assert_eq!(differs(&[usual], Some(&[])), Some(false));
        assert_eq!(differs(&[named], Some(&[])), Some(false), "the usual folder by its name");
        assert_eq!(differs(&[own], Some(&[])), Some(true));
        assert_eq!(differs(&[usual, own], Some(&[])), Some(true), "a wrapper that waits for it");
        assert_eq!(differs(&[other_home], Some(&[])), Some(true));
        // The profile names it for every terminal.
        assert_eq!(differs(&[own], Some(&profile("/work/codex"))), Some(false));
        assert_eq!(differs(&[usual], Some(&profile("/work/codex"))), Some(true));
        // The login shell is not read: the profile may name it, or not.
        assert_eq!(differs(&[usual], None), Some(false));
        assert_eq!(differs(&[own], None), None);
        assert_eq!(differs(&[usual, own], None), None);
        assert_eq!(differs(&[None], Some(&[])), None, "a process that cannot be read");
        assert_eq!(differs(&[None, own], Some(&[])), Some(true));
        assert_eq!(differs(&[], Some(&[])), None);

        // TRAE's folder: its own variable, else `cli` in TRAE's, else the usual one.
        let trae = |vars: &'static [(&'static str, &'static str)]| {
            codex_setup_differs(Agent::Traex, &[1], Some(&[]), home, |_, var| Some(vars.iter().find(|(k, _)| *k == var).map(|(_, v)| v.to_string())))
        };
        assert_eq!(trae(&[("CODEX_HOME", "/work/codex")]), Some(false));
        assert_eq!(trae(&[("TRAE_HOME", "/home/me/.trae")]), Some(false));
        assert_eq!(trae(&[("TRAE_HOME", "/work")]), Some(true));
        assert_eq!(trae(&[("TRAECLI_HOME", "/work"), ("TRAE_HOME", "/home/me/.trae")]), Some(true));
    }

    /// As Antigravity 1.6.3 reads its options.
    #[test]
    fn an_antigravitys_folder_is_the_one_its_options_name() {
        for (line, folder) in [
            ("agy", "/home/me/.gemini"),
            ("agy --model gemini -i hello", "/home/me/.gemini"),
            ("agy --gemini_dir=/work/gemini acp", "/work/gemini"),
            ("agy --gemini_dir /work/gemini --sandbox", "/work/gemini"),
            ("agy -gemini_dir=/other -gemini_dir /work/gemini", "/work/gemini"),
            ("agy --effort high --mode auto --model m --log-file /dev/null --agent a --gemini_dir=/work/gemini", "/work/gemini"),
            // From the home; and with a `~` that no shell expanded.
            ("agy --gemini_dir=.gemini-work", "/home/me/.gemini-work"),
            ("agy --gemini_dir=~/.gemini-work", "/home/me/~/.gemini-work"),
            // The account and conversations in another folder of it.
            ("agy --app_data_dir=work", "/home/me/.gemini/work"),
            ("agy --gemini_dir=/work/gemini --app_data_dir antigravity-cli", "/work/gemini"),
            ("agy --gemini_dir=/work/gemini --app_data_dir lab", "/work/gemini/lab"),
            // No option of its own.
            ("agy --gemini_dir=", "/home/me/.gemini"),
            ("agy --gemini_dir_x=/work --gemini_dir", "/home/me/.gemini"),
            ("agy -i --gemini_dir=/work", "/home/me/.gemini"),
            ("agy --prompt --gemini_dir=/work", "/home/me/.gemini"),
            ("agy -- --gemini_dir=/work", "/home/me/.gemini"),
        ] {
            assert_eq!(antigravity_folder(&words(&line.split(' ').collect::<Vec<_>>()), Path::new("/home/me")), Path::new(folder), "{line}");
        }
    }

    #[test]
    fn usual_ways_to_start_claude_are_no_launcher_of_its_own() {
        for argv in [
            &["claude", "--dangerously-skip-permissions"][..],
            &["/Users/u/.local/bin/claude"],
            &["/Users/u/.local/share/claude/versions/2.1.339", "--model", "opus"],
            &["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"],
            &[],
        ] {
            assert!(!custom_launcher(&words(argv)), "{argv:?}");
        }
        assert!(custom_launcher(&words(&["claude-work"])));
        assert!(custom_launcher(&words(&["/Users/u/bin/claude-proxy"])));
    }
}
