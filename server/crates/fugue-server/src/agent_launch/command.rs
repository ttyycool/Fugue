//! The command line that starts (or reopens) an agent, from what a client picked: model, effort,
//! fast mode, permission mode, a conversation to resume and a first prompt.
//!
//! One set of rules for every client. They are the union of what the three launchers did:
//! the Terminal and the Feishu launcher (`CodingAgent.buildLaunchCommandLine` and
//! `CodingAgent.resumeCommand`) and Fugue Agents (`DeckModelCatalog.cliLaunchArguments` with
//! `DeckLaunchPermissions`). With only the options a launcher used, the line is the one it typed.

use super::agents::Agent;
use super::shell::{CommandLine, Word};
use anyhow::{anyhow, bail, Result};
use std::path::PathBuf;

pub const DEFAULT_MODEL_SENTINEL: &str = "default";
pub const CUSTOM_MODEL_SENTINEL: &str = "__custom__";
pub const DEFAULT_EFFORT_SENTINEL: &str = "default";
/// The reasoning efforts in their order (`AgentModelValidation.canonicalAntigravityEffortOrder`).
pub const EFFORT_ORDER: [&str; 8] = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Prompt {
    /// Passed as a quoted argument.
    Inline(String),
    /// Read from a private file by the shell (keeps the typed line short: macOS cuts a line typed
    /// into a terminal at 1024 bytes).
    File(PathBuf),
}

#[derive(Debug, Clone, Default)]
pub struct LaunchOptions {
    pub model: Option<String>,
    pub effort: Option<String>,
    pub fast_mode: bool,
    /// Codex/TRAE: the service tier to start on (`-c service_tier="…"`, the model picker's Fast:
    /// `priority`); `default` asks for nothing. Before `fast_mode` when both are given.
    pub speed: Option<String>,
    pub permission_mode: Option<String>,
    pub resume_id: Option<String>,
    /// Launch flags captured from the agent the conversation last ran in (`--model …`,
    /// `--add-dir …`), kept for the reopened one.
    pub resume_args: Vec<String>,
    pub prompt: Option<Prompt>,
    /// Codex/TRAE: `-c check_for_update_on_startup=false`, so no update screen sits in front of
    /// the conversation (Deck's tabs).
    pub skip_update_check: bool,
    /// Codex: its background process has the conversation open (`titles::codex::daemon_holds_thread`),
    /// so the TUI must attach to that process. Codex runs a server of its own instead for any
    /// `-c key=value` it is given, and that one finds the conversation locked: none is passed, and
    /// the conversation goes on with the settings it has there.
    pub joins_daemon: bool,
    /// Antigravity's `--settings` JSON (Deck's orchestrator configuration).
    pub agy_settings: Option<String>,
    /// The name to type for the agent, one of its `executables()` (Cursor's `agent` where only
    /// that is installed, [`Agent::launch_executable_in`]); its usual name when None or another.
    pub executable: Option<&'static str>,
    /// The user's own command for the agent (`claude-work --profile team`), typed as it is
    /// instead of its name.
    pub agent_command: Option<String>,
}

#[derive(Debug, Clone)]
pub struct Built {
    pub line: CommandLine,
    /// Options given but left out because they are not valid for this agent or value
    /// (`model`, `effort`, `fast_mode`); the launchers dropped these silently.
    pub ignored: Vec<&'static str>,
}

/// The longest model name passed on. The whole line is typed into a terminal, which cuts one of
/// more than 1024 bytes on macOS.
const MAX_MODEL_LENGTH: usize = 128;

pub fn is_safe_model_id(value: &str) -> bool {
    value == value.trim()
        && !value.is_empty()
        && value.chars().count() <= MAX_MODEL_LENGTH
        && !value.starts_with('-')
        && value
            .chars()
            .all(|c| c.is_alphanumeric() || "-._/:+@[]".contains(c))
}

pub fn is_safe_effort(value: &str) -> bool {
    value == value.trim()
        && !value.is_empty()
        && value.chars().count() <= 32
        && !value.starts_with('-')
        && value.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_')
}

/// `gemini-4-carbon-high` → (`gemini-4-carbon`, `high`): Antigravity names some efforts in the id.
pub fn split_antigravity_embedded_effort(model_id: &str) -> Option<(String, String)> {
    let trimmed = model_id.trim();
    for effort in EFFORT_ORDER {
        let suffix = format!("-{effort}");
        if trimmed.len() > suffix.len() {
            let cut = trimmed.len() - suffix.len();
            if trimmed.is_char_boundary(cut) && trimmed[cut..].eq_ignore_ascii_case(&suffix) {
                let base = &trimmed[..cut];
                if is_safe_model_id(base) {
                    return Some((base.to_string(), effort.to_string()));
                }
            }
        }
    }
    None
}

/// Deck's `antigravityAcceptsEffortFlag` and the launchers' embedded-effort rule together: no
/// `--effort` for an orchestrator or a model that names its effort.
pub fn antigravity_accepts_effort(model: Option<&str>) -> bool {
    let Some(model) = model.map(str::trim).filter(|m| !m.is_empty()) else {
        return true;
    };
    let lower = model.to_lowercase();
    if lower.contains("orchestrator") {
        return false;
    }
    if ["-low", "-medium", "-high", "-xhigh", "-max"].iter().any(|s| lower.ends_with(s)) {
        return false;
    }
    split_antigravity_embedded_effort(model).is_none()
}

/// An id Fugue passes to a shell unquoted (`CodingAgent.isResumableSessionID`).
pub fn is_resumable_session_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && !value.starts_with('-')
        && value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

fn is_sensitive_flag_name(flag: &str) -> bool {
    let lower = flag.trim_start_matches('-').to_lowercase();
    ["api-key", "apikey", "secret", "password", "passwd", "token", "credential", "cookie", "header", "auth"]
        .iter()
        .any(|s| lower.contains(s))
}

/// Captured launch flags kept for a resume: printable, within the Swift sanitizer's budget (64
/// words, 4096 characters), without credentials. Clients pass what they captured already
/// sanitized (`CodingAgent.sanitizeResumeArguments` in the Terminal's session restore); this
/// only keeps a careless caller from typing secrets or control characters.
pub fn screen_resume_args(raw: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut total = 0usize;
    let mut i = 0;
    while i < raw.len() {
        let token = &raw[i];
        i += 1;
        if token.starts_with('-') && is_sensitive_flag_name(token.split('=').next().unwrap_or(token)) {
            if !token.contains('=') && raw.get(i).is_some_and(|next| !next.starts_with('-')) {
                i += 1;
            }
            continue;
        }
        let printable = token.chars().count() <= 2048 && token.chars().all(|c| c >= ' ' && c != '\u{7f}');
        let added = token.chars().count() + 1;
        if !printable || out.len() + 1 > 64 || total + added > 4096 {
            continue;
        }
        total += added;
        out.push(token.clone());
    }
    out
}

/// `args` without Codex's configuration overrides (`-c key=value`, `--config key=value`,
/// `--config=key=value`, `-ckey=value`).
fn without_config_overrides(args: Vec<String>) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut args = args.into_iter();
    while let Some(arg) = args.next() {
        if arg == "-c" || arg == "--config" {
            args.next();
        } else if !arg.starts_with("-c") && !arg.starts_with("--config=") {
            out.push(arg);
        }
    }
    out
}

/// `own_command`: the user's own command may take models the agent does not name that way.
fn valid_model(raw: Option<&str>, own_command: bool, ignored: &mut Vec<&'static str>) -> Option<String> {
    let trimmed = raw.unwrap_or("").trim();
    if trimmed.is_empty() || trimmed == DEFAULT_MODEL_SENTINEL || trimmed == CUSTOM_MODEL_SENTINEL {
        return None;
    }
    let any = own_command && trimmed.len() <= MAX_MODEL_LENGTH && !trimmed.starts_with('-') && !trimmed.chars().any(char::is_control);
    if !any && !is_safe_model_id(trimmed) {
        ignored.push("model");
        return None;
    }
    Some(trimmed.to_string())
}

fn valid_effort(raw: Option<&str>, ignored: &mut Vec<&'static str>) -> Option<String> {
    let trimmed = raw.unwrap_or("").trim();
    if trimmed.is_empty() || trimmed == DEFAULT_EFFORT_SENTINEL {
        return None;
    }
    if !is_safe_effort(trimmed) {
        ignored.push("effort");
        return None;
    }
    Some(trimmed.to_string())
}

fn lit(s: &str) -> Word {
    Word::Lit(s.to_string())
}

/// Model, effort and fast-mode words for `agent`.
fn option_words(
    agent: Agent,
    opts: &LaunchOptions,
    ignored: &mut Vec<&'static str>,
) -> Vec<Word> {
    let model = valid_model(opts.model.as_deref(), opts.agent_command.is_some(), ignored);
    let effort = valid_effort(opts.effort.as_deref(), ignored);
    let mut words = Vec::new();
    let mut used_effort = false;
    let mut used_fast = false;
    match agent {
        // `-m` is all the background process takes; the rest are `-c` overrides (`joins_daemon`).
        Agent::Codex if opts.joins_daemon => {
            if let Some(m) = &model {
                words.extend([lit("-m"), Word::IfNeeded(m.clone())]);
            }
            if opts.speed.as_deref().is_some_and(|s| !s.trim().is_empty()) {
                ignored.push("speed");
            }
        }
        Agent::Codex | Agent::Traex => {
            if let Some(m) = &model {
                words.extend([lit("-m"), Word::IfNeeded(m.clone())]);
            }
            if let Some(e) = &effort {
                words.extend([lit("-c"), Word::Quoted(format!("model_reasoning_effort=\"{e}\""))]);
                used_effort = true;
            }
            match opts.speed.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                Some(speed) if super::models::is_safe_speed(speed) => {
                    if speed != "default" {
                        words.extend([lit("-c"), Word::Quoted(format!("service_tier=\"{speed}\""))]);
                    }
                    used_fast = opts.fast_mode;
                }
                Some(_) => ignored.push("speed"),
                None if opts.fast_mode => {
                    words.extend([lit("-c"), Word::Quoted("service_tier=\"priority\"".into())]);
                    used_fast = true;
                }
                None => {}
            }
        }
        Agent::Claude => {
            if let Some(m) = &model {
                words.extend([lit("--model"), Word::IfNeeded(m.clone())]);
            }
            if let Some(e) = &effort {
                words.extend([lit("--effort"), Word::IfNeeded(e.clone())]);
                used_effort = true;
            }
            if opts.fast_mode {
                words.extend([lit("--settings"), Word::Quoted("{\"fastMode\":true}".into())]);
                used_fast = true;
            }
        }
        Agent::Agy => {
            if let Some(m) = &model {
                words.extend([lit("--model"), Word::IfNeeded(m.clone())]);
            }
            if let Some(e) = &effort {
                if antigravity_accepts_effort(model.as_deref()) {
                    words.extend([lit("--effort"), Word::IfNeeded(e.clone())]);
                    used_effort = true;
                }
            }
            if let Some(settings) = opts.agy_settings.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                words.extend([lit("--settings"), Word::Quoted(settings.to_string())]);
            }
        }
        Agent::Cursor => {
            // Cursor names effort and speed in the model id (`gpt-5.3-codex-high`).
            if let Some(m) = &model {
                words.extend([lit("--model"), Word::IfNeeded(m.clone())]);
            }
        }
    }
    if effort.is_some() && !used_effort {
        ignored.push("effort");
    }
    if opts.fast_mode && !used_fast {
        ignored.push("fast_mode");
    }
    if opts.speed.as_deref().is_some_and(|s| !s.trim().is_empty()) && !matches!(agent, Agent::Codex | Agent::Traex) {
        ignored.push("speed");
    }
    words
}

/// The first prompt as `agent`'s command line carries it, from the trimmed text, so that it is
/// always the agent's prompt and never something else on its command line:
/// - Cursor's CLI and Claude Code (commander) run one of their commands for a lone word that
///   names one, also after `--` (`cursor-agent -- status` shows its status, `claude -- update`
///   updates it); Codex and TRAE (clap 4.5) do not after `--`, but a lone word gets the same
///   trailing space there, so `codex -- exec` can never run `exec` whatever the CLI's version.
///   The trailing space names no command.
/// - Antigravity's `-i` (Go's `flag`) takes the next argument as its value whatever it is.
pub fn prompt_argument(agent: Agent, trimmed: &str) -> String {
    let bare_word = !trimmed.is_empty()
        && trimmed.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.');
    match agent {
        Agent::Cursor | Agent::Claude | Agent::Codex | Agent::Traex if bare_word => format!("{trimmed} "),
        _ => trimmed.to_string(),
    }
}

fn prompt_words(agent: Agent, prompt: &Option<Prompt>) -> Vec<Word> {
    let word = match prompt {
        None => return Vec::new(),
        Some(Prompt::File(path)) => Word::PromptFile(path.clone()),
        Some(Prompt::Inline(text)) => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                return Vec::new();
            }
            Word::Quoted(prompt_argument(agent, trimmed))
        }
    };
    match agent {
        Agent::Agy => vec![lit("-i"), word],
        // `--`: a prompt that starts with `-` is not read as one of its options (nor taken as
        // the value of a variadic option before it: Claude's `--add-dir <directories...>`,
        // Codex's `-i <FILE>...`), and a lone word is not a subcommand (`codex exec`).
        Agent::Cursor | Agent::Claude | Agent::Codex | Agent::Traex => vec![lit("--"), word],
    }
}

/// The command line that starts `agent` as `opts` asks.
pub fn build(agent: Agent, opts: &LaunchOptions) -> Result<Built> {
    let mut ignored = Vec::new();
    let has_prompt = match &opts.prompt {
        Some(Prompt::Inline(t)) => !t.trim().is_empty(),
        Some(Prompt::File(_)) => true,
        None => false,
    };
    if has_prompt && !agent.supports_prompt() {
        bail!("{} takes its first prompt as typed input, not on its command line", agent.display_name());
    }
    let mode = match opts.permission_mode.as_deref() {
        None => None,
        Some(raw) => {
            let mode = agent.permission_mode(raw).ok_or_else(|| {
                anyhow!("{} has no permission mode {raw:?}", agent.display_name())
            })?;
            Some(mode)
        }
    };
    let exe = match &opts.agent_command {
        Some(command) => Word::Raw(command.clone()),
        None => lit(opts
            .executable
            .filter(|name| agent.executables().contains(name))
            .unwrap_or_else(|| agent.launch_executable())),
    };
    // Codex takes the bypass once only: not again when the user's command has it.
    let own_words: Vec<String> = opts
        .agent_command
        .as_deref()
        .and_then(|command| fugue_conversations::agent_command::words(command).ok())
        .unwrap_or_default()
        .into_iter()
        .map(String::from)
        .collect();
    let mode = mode.filter(|mode| mode.id != "bypass" || !agent.contains_bypass_argument(&own_words));
    let mut words: Vec<Word> = Vec::new();

    if let Some(session_id) = opts.resume_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if !agent.supports_resume() {
            bail!("{} cannot reopen a conversation by id", agent.display_name());
        }
        if !is_resumable_session_id(session_id) {
            bail!("not a conversation id Fugue resumes: {session_id:?}");
        }
        let joins_daemon = opts.joins_daemon && agent == Agent::Codex;
        let options = option_words(agent, opts, &mut ignored);
        let mut preserved = screen_resume_args(&opts.resume_args);
        if joins_daemon {
            preserved = without_config_overrides(preserved);
        }
        if let Some(mode) = &mode {
            let wanted: Vec<String> = mode.args.iter().map(|s| s.to_string()).collect();
            let present = match mode.id {
                "default" => true,
                "bypass" => agent.contains_bypass_argument(&preserved),
                _ => preserved.iter().any(|a| a == "--permission-mode" || a.starts_with("--permission-mode=")),
            };
            if !present {
                preserved.extend(wanted);
            }
        }
        let args: Vec<Word> = options
            .into_iter()
            .chain(preserved.into_iter().map(Word::Arg))
            .collect();
        let update = |words: &mut Vec<Word>| {
            if opts.skip_update_check && !joins_daemon {
                words.extend([lit("-c"), lit("check_for_update_on_startup=false")]);
            }
        };
        words.push(exe);
        match agent {
            Agent::Claude | Agent::Cursor => {
                words.extend(args);
                words.extend([lit("--resume"), lit(session_id)]);
            }
            Agent::Codex | Agent::Traex => {
                update(&mut words);
                words.push(lit("resume"));
                words.extend(args);
                words.push(lit(session_id));
            }
            Agent::Agy => {
                words.extend(args);
                words.extend([lit("--conversation"), lit(session_id)]);
            }
        }
        words.extend(prompt_words(agent, &opts.prompt));
        return Ok(Built { line: CommandLine { env: Vec::new(), words }, ignored });
    }

    if !opts.resume_args.is_empty() {
        ignored.push("resume_args");
    }
    let options = option_words(agent, opts, &mut ignored);
    words.push(exe);
    if opts.skip_update_check {
        if matches!(agent, Agent::Codex | Agent::Traex) {
            words.extend([lit("-c"), lit("check_for_update_on_startup=false")]);
        } else {
            ignored.push("skip_update_check");
        }
    }
    words.extend(options);
    if let Some(mode) = &mode {
        words.extend(mode.args.iter().map(|a| lit(a)));
    }
    words.extend(prompt_words(agent, &opts.prompt));
    Ok(Built { line: CommandLine { env: Vec::new(), words }, ignored })
}

#[cfg(test)]
mod tests {
    use super::super::shell::ShellKind;
    use super::*;

    fn posix(agent: Agent, opts: LaunchOptions) -> String {
        build(agent, &opts).unwrap().line.render(ShellKind::Posix)
    }

    fn with(model: &str, effort: &str) -> LaunchOptions {
        LaunchOptions {
            model: Some(model.into()),
            effort: Some(effort.into()),
            ..Default::default()
        }
    }

    fn inline(prompt: &str) -> Option<Prompt> {
        Some(Prompt::Inline(prompt.into()))
    }

    #[test]
    fn a_conversation_codex_has_open_in_the_background_is_joined() {
        let resumed = |joins_daemon: bool| LaunchOptions {
            resume_id: Some("t1".into()),
            resume_args: ["-c", "check_for_update_on_startup=false", "--config", "a=1", "--config=b=2", "-cx=3", "-m", "gpt-5.4", "--yolo", "--add-dir", "/w"]
                .map(String::from)
                .to_vec(),
            permission_mode: Some("bypass".into()),
            skip_update_check: true,
            effort: Some("high".into()),
            speed: Some("priority".into()),
            joins_daemon,
            ..Default::default()
        };
        // Any `-c` would give this Codex a server of its own, which finds the conversation locked.
        let built = build(Agent::Codex, &resumed(true)).unwrap();
        assert_eq!(built.line.render(ShellKind::Posix), "codex resume -m gpt-5.4 --yolo --add-dir /w t1");
        assert_eq!(built.ignored, ["speed", "effort"]);
        // Nothing has it open: the options stay.
        assert_eq!(
            posix(Agent::Codex, resumed(false)),
            "codex -c check_for_update_on_startup=false resume -c 'model_reasoning_effort=\"high\"' -c 'service_tier=\"priority\"' -c check_for_update_on_startup=false --config a=1 --config=b=2 -cx=3 -m gpt-5.4 --yolo --add-dir /w t1"
        );
        // A new conversation, and TRAE, which has no such process, are not touched by it.
        let fresh = LaunchOptions { resume_id: None, resume_args: Vec::new(), speed: None, joins_daemon: false, ..resumed(true) };
        assert!(posix(Agent::Codex, fresh).contains("-c check_for_update_on_startup=false"));
        assert!(posix(Agent::Traex, LaunchOptions { permission_mode: None, ..resumed(true) }).contains("-c check_for_update_on_startup=false resume"));
    }

    #[test]
    fn a_bypass_the_users_own_command_has_is_not_given_again() {
        let line = |command: &str, resume_id: Option<&str>| {
            posix(Agent::Codex, LaunchOptions { permission_mode: Some("bypass".into()), agent_command: Some(command.into()), resume_id: resume_id.map(String::from), ..Default::default() })
        };
        let flag = "--dangerously-bypass-approvals-and-sandbox";
        assert_eq!(line("codex-lab", None), format!("codex-lab {flag}"));
        assert_eq!(line(&format!("codex-lab {flag}"), None), format!("codex-lab {flag}"));
        assert_eq!(line("codex-lab --yolo", Some("t-1")), "codex-lab --yolo resume t-1");
    }

    /// The user's own command takes the place of the agent's name and nothing else: typed as it
    /// is, so that an alias expands, with the same options after it.
    #[test]
    fn the_users_own_command_replaces_only_the_name() {
        let options = |agent_command: Option<&str>| LaunchOptions {
            prompt: inline("go"),
            permission_mode: Some("bypass".into()),
            agent_command: agent_command.map(String::from),
            ..with("team-model", "high")
        };
        for agent in [Agent::Claude, Agent::Codex, Agent::Traex, Agent::Agy, Agent::Cursor] {
            let usual = posix(agent, options(None));
            let own = posix(agent, options(Some("my-agent --profile team")));
            assert_eq!(own, usual.replacen(agent.launch_executable(), "my-agent --profile team", 1), "{agent:?}");
            assert_ne!(own, usual);
        }
        assert_eq!(
            posix(Agent::Claude, options(Some("~/bin/my-agent"))),
            "~/bin/my-agent --model team-model --effort high --dangerously-skip-permissions -- 'go '"
        );
        // A name a shell would expand or split stays the shell's to read.
        let line = build(Agent::Claude, &LaunchOptions { agent_command: Some("\"C:\\My Tools\\a.exe\" -x".into()), ..Default::default() }).unwrap().line;
        assert_eq!(line.render(ShellKind::PowerShell), "& \"C:\\My Tools\\a.exe\" -x");
        assert_eq!(line.render(ShellKind::Cmd), "\"C:\\My Tools\\a.exe\" -x");
    }

    /// It may take models the agent does not name that way: they go as they are, quoted.
    #[test]
    fn the_users_own_command_gets_any_model() {
        let line = |model: &str, own: bool| {
            let built = build(Agent::Claude, &LaunchOptions { agent_command: own.then(|| "my-agent".to_string()), ..with(model, "") }).unwrap();
            (built.line.render(ShellKind::Posix), built.ignored)
        };
        assert_eq!(line("team model=v2 (beta)", true), ("my-agent --model 'team model=v2 (beta)'".into(), vec![]));
        assert_eq!(line("team model=v2 (beta)", false), ("claude".into(), vec!["model"]));
        assert_eq!(line("--other-flag", true), ("my-agent".into(), vec!["model"]), "never read as an option");
        assert_eq!(line("default", true), ("my-agent".into(), vec![]));
        let longest = "m n".repeat(42) + "m!";
        assert_eq!(longest.len(), 128);
        assert_eq!(line(&longest, true), (format!("my-agent --model '{longest}'"), vec![]));
        assert_eq!(line(&(longest + "!"), true), ("my-agent".into(), vec!["model"]), "too long for the line it is typed in");
    }

    // Expected strings are what `CodingAgent.buildLaunchCommandLine` typed for the same input.

    #[test]
    fn claude_new_lines() {
        assert_eq!(posix(Agent::Claude, LaunchOptions::default()), "claude");
        assert_eq!(
            posix(Agent::Claude, LaunchOptions { fast_mode: true, prompt: inline(" fix it's bug \n"), ..with("claude-opus-5-5[1m]", "high") }),
            "claude --model 'claude-opus-5-5[1m]' --effort high --settings '{\"fastMode\":true}' -- 'fix it'\\''s bug'"
        );
        assert_eq!(
            posix(Agent::Claude, LaunchOptions { permission_mode: Some("plan".into()), ..Default::default() }),
            "claude --allow-dangerously-skip-permissions --permission-mode plan"
        );
        assert_eq!(
            posix(Agent::Claude, LaunchOptions { permission_mode: Some("bypassPermissions".into()), ..with("default", "default") }),
            "claude --dangerously-skip-permissions"
        );
        assert_eq!(
            posix(Agent::Claude, LaunchOptions { prompt: inline("line1\nline2"), ..Default::default() }),
            "claude -- $'line1\\nline2'"
        );
    }

    #[test]
    fn codex_and_traex_new_lines() {
        assert_eq!(
            posix(Agent::Codex, LaunchOptions { fast_mode: true, ..with("gpt-6.1-sol", "xhigh") }),
            "codex -m gpt-6.1-sol -c 'model_reasoning_effort=\"xhigh\"' -c 'service_tier=\"priority\"'"
        );
        // The picker's speed: the model's tier as named, nothing for the standard one.
        assert_eq!(
            posix(Agent::Codex, LaunchOptions { speed: Some("priority".into()), ..with("gpt-6.1-sol", "high") }),
            "codex -m gpt-6.1-sol -c 'model_reasoning_effort=\"high\"' -c 'service_tier=\"priority\"'"
        );
        assert_eq!(posix(Agent::Codex, LaunchOptions { speed: Some("default".into()), fast_mode: true, ..Default::default() }), "codex");
        let odd = build(Agent::Codex, &LaunchOptions { speed: Some("x\"; rm".into()), ..Default::default() }).unwrap();
        assert_eq!((odd.line.render(ShellKind::Posix), odd.ignored), ("codex".to_string(), vec!["speed"]));
        assert_eq!(build(Agent::Claude, &LaunchOptions { speed: Some("priority".into()), ..Default::default() }).unwrap().ignored, ["speed"]);
        assert_eq!(
            posix(Agent::Traex, LaunchOptions { prompt: Some(Prompt::File("/s/p 1.txt".into())), ..with("GPT-6.1-Sol", "low") }),
            "traex -m GPT-6.1-Sol -c 'model_reasoning_effort=\"low\"' -- \"$(/bin/cat '/s/p 1.txt')\""
        );
        // Deck: no update screen, then its bypass flags.
        assert_eq!(
            posix(Agent::Codex, LaunchOptions { skip_update_check: true, permission_mode: Some("bypass".into()), ..with("gpt-5.4", "") }),
            "codex -c check_for_update_on_startup=false -m gpt-5.4 --dangerously-bypass-approvals-and-sandbox"
        );
        assert_eq!(
            posix(Agent::Traex, LaunchOptions { permission_mode: Some("bypass".into()), ..Default::default() }),
            "traex --permission-mode bypass_permissions"
        );
    }

    #[test]
    fn antigravity_new_lines() {
        assert_eq!(
            posix(Agent::Agy, LaunchOptions { prompt: inline("go"), ..with("gemini-4-carbon", "high") }),
            "agy --model gemini-4-carbon --effort high -i 'go'"
        );
        // A model naming its effort, or an orchestrator, gets no --effort.
        assert_eq!(posix(Agent::Agy, with("gemini-4-carbon-high", "low")), "agy --model gemini-4-carbon-high");
        assert_eq!(posix(Agent::Agy, with("gemini-pro-orchestrator", "low")), "agy --model gemini-pro-orchestrator");
        assert_eq!(
            posix(Agent::Agy, LaunchOptions { agy_settings: Some("{\"a\":1}".into()), permission_mode: Some("bypass".into()), ..with("gemini-pro-orchestrator", "") }),
            "agy --model gemini-pro-orchestrator --settings '{\"a\":1}' --dangerously-skip-permissions"
        );
    }

    #[test]
    fn cursor_new_lines() {
        assert_eq!(
            posix(Agent::Cursor, LaunchOptions { prompt: inline("hi"), ..with("gpt-5.3-codex-high", "high") }),
            "cursor-agent --model gpt-5.3-codex-high -- 'hi '"
        );
        // Cursor's CLI (which calls itself Grok Build) where only its `agent` link is installed.
        assert_eq!(
            posix(Agent::Cursor, LaunchOptions { executable: Some("agent"), permission_mode: Some("bypass".into()), ..with("grok-4.7-low-fast", "") }),
            "agent --model grok-4.7-low-fast --yolo"
        );
        assert_eq!(
            posix(Agent::Cursor, LaunchOptions { executable: Some("grok"), ..Default::default() }),
            "cursor-agent",
            "a name that is not Cursor's is not typed"
        );
        assert_eq!(posix(Agent::Claude, LaunchOptions { executable: Some("agent"), ..Default::default() }), "claude");
    }

    #[test]
    fn cursor_takes_its_first_prompt_after_double_dash() {
        let cursor = |prompt: &str| {
            posix(Agent::Cursor, LaunchOptions { prompt: inline(prompt), permission_mode: Some("bypass".into()), ..Default::default() })
        };
        assert_eq!(cursor("test msg"), "cursor-agent --yolo -- 'test msg'");
        assert_eq!(cursor("--help me"), "cursor-agent --yolo -- '--help me'", "not one of its options");
        assert_eq!(cursor(" status "), "cursor-agent --yolo -- 'status '", "not its status command");
        assert_eq!(cursor("it's \"q\"\n@src/a.rs 你好"), "cursor-agent --yolo -- $'it\\'s \"q\"\\n@src/a.rs 你好'");
        assert_eq!(
            posix(Agent::Cursor, LaunchOptions { prompt: Some(Prompt::File("/p.txt".into())), ..Default::default() }),
            "cursor-agent -- \"$(/bin/cat '/p.txt')\""
        );
        assert_eq!(prompt_argument(Agent::Cursor, "update"), "update ");
        assert_eq!(prompt_argument(Agent::Codex, "update"), "update ");
        assert_eq!(prompt_argument(Agent::Cursor, "fix it"), "fix it");
    }

    #[test]
    fn claude_takes_its_first_prompt_after_double_dash() {
        let claude = |prompt: &str| {
            posix(Agent::Claude, LaunchOptions { prompt: inline(prompt), permission_mode: Some("bypassPermissions".into()), ..Default::default() })
        };
        assert_eq!(claude("test msg"), "claude --dangerously-skip-permissions -- 'test msg'");
        assert_eq!(claude("-p hi"), "claude --dangerously-skip-permissions -- '-p hi'", "not one of its options");
        assert_eq!(claude(" update "), "claude --dangerously-skip-permissions -- 'update '", "not its update command");
        assert_eq!(claude("-p"), "claude --dangerously-skip-permissions -- '-p '");
        assert_eq!(
            claude("@/Users/me/ink/\n看看这个目录"),
            "claude --dangerously-skip-permissions -- $'@/Users/me/ink/\\n看看这个目录'"
        );
        assert_eq!(
            posix(Agent::Claude, LaunchOptions { prompt: Some(Prompt::File("/p.txt".into())), ..Default::default() }),
            "claude -- \"$(/bin/cat '/p.txt')\""
        );
        assert_eq!(prompt_argument(Agent::Claude, "doctor"), "doctor ");
        assert_eq!(prompt_argument(Agent::Claude, "你好"), "你好");
        // Reopening a conversation passes no prompt: nothing after `--`.
        assert_eq!(
            posix(Agent::Claude, LaunchOptions { resume_id: Some("0199a-b_c.d".into()), ..Default::default() }),
            "claude --resume 0199a-b_c.d"
        );
    }

    /// Every other agent Deck starts takes its first prompt on its command line too
    /// (`agent_launch.<agent>_prompt.v1`), in a form that is only ever its prompt.
    #[test]
    fn codex_traex_and_agy_take_their_first_prompt_safely() {
        let line = |agent, prompt: &str| posix(agent, LaunchOptions { prompt: inline(prompt), ..Default::default() });
        // Codex / TRAE: after `--` (a variadic `-i <FILE>...` before it cannot take it, nor can a
        // prompt starting with `-` be an option), a lone word with a space (`codex exec`).
        assert_eq!(line(Agent::Codex, "fix it"), "codex -- 'fix it'");
        assert_eq!(line(Agent::Codex, "exec"), "codex -- 'exec '");
        assert_eq!(line(Agent::Codex, "-p hi"), "codex -- '-p hi'");
        assert_eq!(line(Agent::Traex, "login"), "traex -- 'login '");
        assert_eq!(
            posix(Agent::Codex, LaunchOptions { skip_update_check: true, permission_mode: Some("bypass".into()), prompt: inline("看看这个目录"), ..with("gpt-5.4", "high") }),
            "codex -c check_for_update_on_startup=false -m gpt-5.4 -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox -- '看看这个目录'"
        );
        // Antigravity: `-i` takes the next argument whatever it is.
        assert_eq!(line(Agent::Agy, "-p update"), "agy -i '-p update'");
        assert_eq!(prompt_argument(Agent::Agy, "update"), "update");
    }

    #[test]
    fn unsafe_models_and_efforts_are_left_out_and_reported() {
        let built = build(Agent::Claude, &with("--evil", "high; rm")).unwrap();
        assert_eq!(built.line.render(ShellKind::Posix), "claude");
        assert_eq!(built.ignored, ["model", "effort"]);
        let cursor = build(Agent::Cursor, &with("auto", "high")).unwrap();
        assert_eq!(cursor.ignored, ["effort"]);
        assert!(build(Agent::Codex, &LaunchOptions { permission_mode: Some("plan".into()), ..Default::default() }).is_err());
    }

    // Expected strings are what `CodingAgent.resumeCommand` typed for the same input.

    #[test]
    fn resume_lines() {
        let resume = |agent, args: &[&str], skip: bool, prompt: Option<Prompt>| {
            posix(
                agent,
                LaunchOptions {
                    resume_id: Some("0199a-b_c.d".into()),
                    resume_args: args.iter().map(|s| s.to_string()).collect(),
                    permission_mode: skip.then(|| "bypass".to_string()),
                    prompt,
                    ..Default::default()
                },
            )
        };
        assert_eq!(resume(Agent::Claude, &[], false, None), "claude --resume 0199a-b_c.d");
        assert_eq!(
            resume(Agent::Claude, &["--model", "opus", "--add-dir=/a b"], true, None),
            "claude --model opus --add-dir='/a b' --dangerously-skip-permissions --resume 0199a-b_c.d"
        );
        assert_eq!(
            resume(Agent::Claude, &["--dangerously-skip-permissions"], true, None),
            "claude --dangerously-skip-permissions --resume 0199a-b_c.d"
        );
        assert_eq!(
            resume(Agent::Codex, &["-c", "model_reasoning_effort=\"high\""], true, inline("next")),
            "codex resume -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox 0199a-b_c.d -- 'next '"
        );
        assert_eq!(resume(Agent::Traex, &[], true, None), "traex resume --permission-mode bypass_permissions 0199a-b_c.d");
        assert_eq!(
            resume(Agent::Agy, &[], false, Some(Prompt::File("/p.txt".into()))),
            "agy --conversation 0199a-b_c.d -i \"$(/bin/cat '/p.txt')\""
        );
        assert_eq!(resume(Agent::Cursor, &[], true, None), "cursor-agent --yolo --resume 0199a-b_c.d");
        assert!(build(Agent::Claude, &LaunchOptions { resume_id: Some("--x".into()), ..Default::default() }).is_err());
        assert!(build(Agent::Claude, &LaunchOptions { resume_id: Some("a b".into()), ..Default::default() }).is_err());
    }

    #[test]
    fn resume_keeps_model_options_and_drops_secrets() {
        assert_eq!(
            posix(Agent::Codex, LaunchOptions {
                resume_id: Some("t1".into()),
                skip_update_check: true,
                resume_args: vec!["--api-key".into(), "sk-1".into(), "--token=x".into(), "--add-dir".into(), "/w".into()],
                ..with("gpt-5.4", "high")
            }),
            "codex -c check_for_update_on_startup=false resume -m gpt-5.4 -c 'model_reasoning_effort=\"high\"' --add-dir /w t1"
        );
        assert_eq!(
            posix(Agent::Claude, LaunchOptions {
                resume_id: Some("s".into()),
                permission_mode: Some("plan".into()),
                resume_args: vec!["--permission-mode".into(), "acceptEdits".into()],
                ..Default::default()
            }),
            "claude --permission-mode acceptEdits --resume s"
        );
    }

    #[test]
    fn embedded_efforts_split_only_on_known_suffixes() {
        assert_eq!(
            split_antigravity_embedded_effort("gemini-4-carbon-HIGH"),
            Some(("gemini-4-carbon".into(), "high".into()))
        );
        assert_eq!(split_antigravity_embedded_effort("gpt-oss-120b-medium").unwrap().0, "gpt-oss-120b");
        assert_eq!(split_antigravity_embedded_effort("gemini-4-carbon"), None);
        assert_eq!(split_antigravity_embedded_effort("-high"), None);
        assert!(is_safe_model_id("claude-opus-5-5[1m]"));
        assert!(!is_safe_model_id(" x"));
        assert!(!is_safe_effort("a b"));
    }
}
