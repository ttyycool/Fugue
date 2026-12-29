//! Which coding agent a terminal runs: one function for the server, replacing the substring checks
//! of `dual_track::detect_agent_name`, `codex_lookup::codex_agent`, Deck's
//! `DeckTranscriptFallback.detectedKnownAgent` and Fugue's `ProgramIcon` node renaming.

use fugue_protocol::AgentId;

/// What the server knows about a block's foreground process.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct ProcessFacts {
    /// The kernel's name for the foreground process (`claude`, `node`, `2.1.339`, `zsh`).
    pub program_name: String,
    /// The foreground process's argv, when read (only on a foreground-group change). Empty when
    /// unknown: fugue-pty does not read it yet (rollout step 4).
    pub argv: Vec<String>,
    /// The terminal title (OSC 0/2).
    pub title: String,
    pub foreground_group: i32,
    /// Whether the foreground program has entered a terminal UI: it has read the terminal's
    /// input raw (`fugue_pty::foreground_reads_raw_input`) since it came to the foreground. An
    /// agent's session does; a command of its program that only prints (`codex update`,
    /// `claude --version`, `claude mcp list`) does not. None when the server cannot tell
    /// (Windows, a block without a pty), which holds no agent back.
    pub entered_tui: Option<bool>,
}

const SHELLS: &[&str] = &[
    "sh",
    "bash",
    "zsh",
    "fish",
    "dash",
    "ksh",
    "csh",
    "tcsh",
    "nu",
    "nushell",
    "xonsh",
    "pwsh",
    "powershell",
    "login",
    "cmd",
];

const WRAPPER_RUNTIMES: &[&str] = &[
    "node", "nodejs", "bun", "deno", "python", "python3", "electron", "ruby", "env",
];

/// A path's file name, lowercased, without a login shell's leading `-` or a Windows `.exe`.
pub fn normalized_program(raw: &str) -> String {
    let first = raw.split_whitespace().next().unwrap_or("");
    let base = first
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .trim_start_matches('-');
    let lower = base.to_lowercase();
    lower
        .strip_suffix(".exe")
        .map(str::to_string)
        .unwrap_or(lower)
}

pub fn is_shell(program: &str) -> bool {
    SHELLS.contains(&normalized_program(program).as_str())
}

/// Claude Code's native build runs as its version (`~/.local/share/claude/versions/2.1.339`).
fn is_version_name(name: &str) -> bool {
    let parts: Vec<&str> = name.split('.').collect();
    parts.len() >= 2
        && parts
            .iter()
            .all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
}

/// The agent whose own command name `name` is (normalized), with no looser matching.
pub fn agent_by_program(name: &str) -> Option<AgentId> {
    Some(match normalized_program(name).as_str() {
        "claude" => AgentId::Claude,
        "codex" => AgentId::Codex,
        "traex" | "trae" | "trae-cli" | "trae-agent" => AgentId::Traex,
        "agy" | "antigravity" => AgentId::Agy,
        // Cursor's CLI, also as the `agent` link of its newer installs.
        "cursor-agent" | "agent" => AgentId::Cursor,
        // A program literally named `grok`: not "Grok Build", which is Cursor's CLI.
        "grok" => AgentId::Grok,
        _ => return None,
    })
}

/// The agent named by free text: a program name with a wrapper's path, a status record's `app`,
/// a title (`Claude Code`, `TRAE CLI · repo`, `Grok Build`, which is what Cursor's CLI calls itself).
pub fn agent_by_text(text: &str) -> Option<AgentId> {
    let low = text.trim().to_lowercase();
    if low.is_empty() {
        return None;
    }
    if low.contains("claude") {
        return Some(AgentId::Claude);
    }
    if low.contains("codex") {
        return Some(AgentId::Codex);
    }
    if low.contains("traex")
        || low.contains("trae-cli")
        || low.contains("trae-agent")
        || low == "trae"
        || low.starts_with("trae ")
        || low.contains("/trae")
    {
        return Some(AgentId::Traex);
    }
    if low == "agy"
        || low.starts_with("agy ")
        || low.ends_with("/agy")
        || low.contains("antigravity")
    {
        return Some(AgentId::Agy);
    }
    if low.contains("cursor-agent")
        || low == "cursor"
        || low.starts_with("cursor ")
        || low.contains("grok build")
        || low.contains("grok-build")
    {
        return Some(AgentId::Cursor);
    }
    if low == "grok" || low.starts_with("grok ") || low.starts_with("grok-") || low.contains("/grok") {
        return Some(AgentId::Grok);
    }
    None
}

/// The agent a block runs, from its foreground process and the apps its status records report.
///
/// 1. A shell in front runs no agent, whatever status an agent that quit left behind.
/// 2. The program's own name (`claude`, `codex`, `cursor-agent` or `agent`, …).
/// 3. argv: Cursor's CLI runs as `node` with argv[0] `cursor-agent` or `agent`; a link's name.
/// 4. A record's app (Claude Code renames its process after its version, `2.1.339`).
/// 5. For wrappers, version names and unknown names: the title (Claude Code's `✳`/`✻`).
/// 6. A non-shell program that reports status under an unknown app: `Other(app)`.
///
/// A coding agent named by 2 to 5 counts only once its program has entered its terminal UI
/// ([`ProcessFacts::entered_tui`]): `codex update` or `claude --version` runs the agent's
/// program and no session, and a status an earlier session left in the block says nothing
/// about the program in front now.
pub fn detect_agent(process: &ProcessFacts, record_apps: &[String]) -> Option<AgentId> {
    match named_agent(process, record_apps) {
        Some(AgentId::Other(app)) => Some(AgentId::Other(app)),
        Some(_) if process.entered_tui == Some(false) => None,
        named => named,
    }
}

/// [`detect_agent`] before the terminal UI is asked for.
fn named_agent(process: &ProcessFacts, record_apps: &[String]) -> Option<AgentId> {
    let program = normalized_program(&process.program_name);
    if !program.is_empty() && is_shell(&program) {
        return None;
    }
    if let Some(agent) = agent_by_program(&program) {
        return Some(agent);
    }
    let argv0 = process
        .argv
        .first()
        .map(|a| normalized_program(a))
        .unwrap_or_default();
    if WRAPPER_RUNTIMES.contains(&program.as_str()) && (argv0 == "agent" || argv0 == "cursor-agent")
    {
        return Some(AgentId::Cursor);
    }
    if let Some(agent) = agent_by_program(&argv0) {
        return Some(agent);
    }
    // A wrapper running an agent's script (`node …/cursor-agent/index.js`, `…/claude/versions/…`).
    for arg in process.argv.iter().take(3) {
        if let Some(agent) = agent_by_text(arg) {
            return Some(agent);
        }
    }
    if let Some(agent) = record_apps.iter().find_map(|app| agent_by_text(app)) {
        return Some(agent);
    }
    let loose_name = program.is_empty()
        || WRAPPER_RUNTIMES.contains(&program.as_str())
        || is_version_name(&program);
    if loose_name {
        if let Some(agent) = agent_by_text(&process.title) {
            return Some(agent);
        }
        let title = process.title.trim_start();
        if title.starts_with('✳') || title.starts_with('✻') {
            return Some(AgentId::Claude);
        }
    } else if let Some(agent) = agent_by_text(&program) {
        // Wrappers named after the agent (`claude-wrapper`).
        return Some(agent);
    }
    record_apps.first().map(|app| AgentId::Other(app.clone()))
}

/// Gemini's CLI: its own command, or a runtime running its script (`node …/bin/gemini`,
/// `…/@google/gemini-cli/…`). It reports no status, so the activity machine sees no agent.
fn runs_gemini(process: &ProcessFacts) -> bool {
    let program = normalized_program(&process.program_name);
    if program == "gemini" {
        return true;
    }
    let argv0 = process
        .argv
        .first()
        .map(|a| normalized_program(a))
        .unwrap_or_default();
    if argv0 == "gemini" {
        return true;
    }
    WRAPPER_RUNTIMES.contains(&program.as_str())
        && process.argv.iter().skip(1).take(2).any(|arg| {
            let lower = arg.to_lowercase().replace('\\', "/");
            normalized_program(&lower) == "gemini" || lower.contains("/gemini-cli/")
        })
}

/// The block's agent as a canonical id (contract C1 `agent`: `claude`, `codex`, `traex`, `agy`,
/// `cursor`, `grok`, `gemini`), from the agent the activity machine detected
/// ([`detect_agent`]: program name, argv, hook statuses, title) and Gemini's CLI. None for a
/// shell, any other program, a program that only reports status under its own app name, and an
/// agent's program that has not entered its terminal UI ([`ProcessFacts::entered_tui`]).
pub fn canonical_agent(detected: Option<&AgentId>, process: &ProcessFacts) -> Option<&'static str> {
    if is_shell(&process.program_name) && !process.program_name.trim().is_empty() {
        return None;
    }
    if process.entered_tui == Some(false) {
        return None;
    }
    match detected {
        Some(AgentId::Claude) => Some("claude"),
        Some(AgentId::Codex) => Some("codex"),
        Some(AgentId::Traex) => Some("traex"),
        Some(AgentId::Agy) => Some("agy"),
        Some(AgentId::Cursor) => Some("cursor"),
        Some(AgentId::Grok) => Some("grok"),
        Some(AgentId::Other(app)) if app.to_lowercase().contains("gemini") => Some("gemini"),
        _ => runs_gemini(process).then_some("gemini"),
    }
}

/// Whether a record's app is the detected agent's own (it "reports natively").
pub fn app_is_agent(app: &str, agent: &AgentId) -> bool {
    match agent {
        AgentId::Other(own) => own == app,
        known => agent_by_text(app).as_ref() == Some(known),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(program: &str, title: &str) -> ProcessFacts {
        ProcessFacts {
            program_name: program.into(),
            title: title.into(),
            ..Default::default()
        }
    }

    #[test]
    fn program_names() {
        for (name, agent) in [
            ("claude", AgentId::Claude),
            ("/usr/local/bin/codex", AgentId::Codex),
            ("traex", AgentId::Traex),
            ("trae-cli", AgentId::Traex),
            ("agy", AgentId::Agy),
            ("cursor-agent", AgentId::Cursor),
            ("agent", AgentId::Cursor),
            ("grok", AgentId::Grok),
            ("codex.exe", AgentId::Codex),
            ("claude-wrapper", AgentId::Claude),
        ] {
            assert_eq!(detect_agent(&p(name, ""), &[]), Some(agent), "{name}");
        }
    }

    #[test]
    fn shells_run_no_agent_even_with_a_stale_record_or_title() {
        assert_eq!(
            detect_agent(&p("zsh", "✳ Claude Code"), &["claude-code".into()]),
            None
        );
        assert_eq!(detect_agent(&p("-bash", ""), &["codex".into()]), None);
        assert_eq!(detect_agent(&p("pwsh.exe", ""), &[]), None);
    }

    #[test]
    fn claude_named_after_its_version_is_found_by_record_or_title() {
        assert_eq!(
            detect_agent(&p("2.1.339", ""), &["claude-code".into()]),
            Some(AgentId::Claude)
        );
        assert_eq!(
            detect_agent(&p("2.1.339", "✳ Fix the tests"), &[]),
            Some(AgentId::Claude)
        );
        assert_eq!(detect_agent(&p("2.1.339", ""), &[]), None);
    }

    #[test]
    fn cursor_under_node_is_found_by_argv() {
        let mut facts = p("node", "");
        facts.argv = vec![
            "agent".into(),
            "/Users/x/.local/share/cursor-agent/versions/1/index.js".into(),
        ];
        assert_eq!(detect_agent(&facts, &[]), Some(AgentId::Cursor));
        facts.argv = vec!["cursor-agent".into()];
        assert_eq!(detect_agent(&facts, &[]), Some(AgentId::Cursor));
        assert_eq!(
            detect_agent(&p("node", ""), &[]),
            None,
            "node alone is not an agent"
        );
        // Cursor's CLI calls itself Grok Build.
        assert_eq!(
            detect_agent(&p("node", "Grok Build"), &[]),
            Some(AgentId::Cursor)
        );
    }

    #[test]
    fn a_grok_build_titled_cursor_is_cursor_by_its_process() {
        for program in ["cursor-agent", "agent"] {
            let facts = p(program, "Grok Build · Fugue");
            assert_eq!(detect_agent(&facts, &[]), Some(AgentId::Cursor), "{program}");
            assert_eq!(canonical_agent(Some(&AgentId::Cursor), &facts), Some("cursor"));
        }
        assert_eq!(agent_by_text("Grok Build · Fugue"), Some(AgentId::Cursor));
        // Only a program literally named `grok` is Grok.
        assert_eq!(detect_agent(&p("grok", "Grok Build · Fugue"), &[]), Some(AgentId::Grok));
        assert_eq!(detect_agent(&p("node", "grokking"), &[]), None);
    }

    #[test]
    fn other_programs_that_report_are_other_and_silent_ones_none() {
        assert_eq!(
            detect_agent(&p("make", ""), &["build".into()]),
            Some(AgentId::Other("build".into()))
        );
        assert_eq!(detect_agent(&p("vim", ""), &[]), None);
    }

    #[test]
    fn canonical_agents_where_process_names_mislead() {
        let facts = |program: &str, argv: &[&str], title: &str| ProcessFacts {
            program_name: program.into(),
            argv: argv.iter().map(|a| a.to_string()).collect(),
            title: title.into(),
            ..Default::default()
        };
        let canon = |f: &ProcessFacts, apps: &[&str]| {
            let apps: Vec<String> = apps.iter().map(|a| a.to_string()).collect();
            canonical_agent(detect_agent(f, &apps).as_ref(), f)
        };
        // Claude Code runs as its version; launched by its link, argv[0] says `claude`.
        assert_eq!(
            canon(&facts("2.1.340", &["claude"], ""), &[]),
            Some("claude")
        );
        assert_eq!(
            canon(&facts("2.1.340", &[], ""), &["claude-code"]),
            Some("claude")
        );
        assert_eq!(
            canon(
                &facts(
                    "2.1.340",
                    &["/Users/u/.local/share/claude/versions/2.1.340"],
                    ""
                ),
                &[]
            ),
            Some("claude")
        );
        // Cursor's agent runs as `node`, with or without a status.
        assert_eq!(
            canon(&facts("node", &["agent", "index.js"], ""), &[]),
            Some("cursor")
        );
        assert_eq!(
            canon(&facts("node", &[], ""), &["cursor-agent"]),
            Some("cursor")
        );
        assert_eq!(canon(&facts("codex", &["codex"], ""), &[]), Some("codex"));
        assert_eq!(canon(&facts("traex", &[], ""), &[]), Some("traex"));
        assert_eq!(canon(&facts("agy", &[], ""), &[]), Some("agy"));
        assert_eq!(
            canon(
                &facts("node", &["node", "/opt/homebrew/bin/gemini"], ""),
                &[]
            ),
            Some("gemini")
        );
        assert_eq!(canon(&facts("gemini", &[], ""), &[]), Some("gemini"));
        // A shell is never an agent, whatever it last showed; other programs are none.
        assert_eq!(
            canon(&facts("zsh", &[], "✳ Claude Code"), &["claude-code"]),
            None
        );
        assert_eq!(canon(&facts("make", &[], ""), &["build"]), None);
        assert_eq!(canon(&facts("node", &["node", "server.js"], ""), &[]), None);
        assert_eq!(canon(&facts("vim", &[], ""), &[]), None);
    }

    #[test]
    fn an_agents_program_is_no_agent_until_it_enters_its_terminal_ui() {
        let facts = |program: &str, argv: &[&str], title: &str, entered_tui: Option<bool>| ProcessFacts {
            program_name: program.into(),
            argv: argv.iter().map(|a| a.to_string()).collect(),
            title: title.into(),
            entered_tui,
            ..Default::default()
        };
        let canon = |f: &ProcessFacts, apps: &[&str]| {
            let apps: Vec<String> = apps.iter().map(|a| a.to_string()).collect();
            canonical_agent(detect_agent(f, &apps).as_ref(), f)
        };
        // Every agent, as its process shows it: (program, argv, title, the records' apps, id).
        let agents: [(&str, &[&str], &str, &[&str], &str); 10] = [
            ("claude", &["claude", "update"], "", &[], "claude"),
            ("2.1.340", &["claude"], "", &[], "claude"),
            ("2.1.340", &[], "", &["claude-code"], "claude"),
            ("2.1.340", &[], "✳ Fix the tests", &[], "claude"),
            ("codex", &["codex", "update"], "", &[], "codex"),
            ("node", &["node", "/opt/homebrew/bin/codex", "login"], "", &[], "codex"),
            ("traex", &["traex", "update"], "", &[], "traex"),
            ("agy", &["agy"], "", &[], "agy"),
            ("node", &["agent", "/Users/u/.local/share/cursor-agent/versions/1/index.js", "update"], "", &[], "cursor"),
            ("node", &["node", "/opt/homebrew/bin/gemini", "--version"], "", &[], "gemini"),
        ];
        for (program, argv, title, apps, id) in agents {
            let waiting = facts(program, argv, title, Some(false));
            assert_eq!(detect_agent(&waiting, &apps.iter().map(|a| a.to_string()).collect::<Vec<_>>()), None, "{program} {argv:?}");
            assert_eq!(canon(&waiting, apps), None, "{program} {argv:?}");
            assert_eq!(canon(&facts(program, argv, title, Some(true)), apps), Some(id), "{program} {argv:?}");
            // A server that cannot tell holds nothing back.
            assert_eq!(canon(&facts(program, argv, title, None), apps), Some(id), "{program} {argv:?}");
        }
        // `grok` is detected and has no canonical id of its own.
        assert_eq!(detect_agent(&facts("grok", &[], "", Some(false)), &[]), None);
        assert_eq!(detect_agent(&facts("grok", &[], "", Some(true)), &[]), Some(AgentId::Grok));

        // A status an earlier session left in the block does not make the next command a session.
        assert_eq!(canon(&facts("codex", &["codex", "update"], "", Some(false)), &["codex"]), None);
        assert_eq!(canon(&facts("sleep", &["sleep", "9"], "", Some(false)), &["claude-code"]), None);
        // Another program that reports status is still what it reports.
        assert_eq!(
            detect_agent(&facts("make", &[], "", Some(false)), &["build".into()]),
            Some(AgentId::Other("build".into()))
        );
    }

    #[test]
    fn apps_match_the_agent() {
        assert!(app_is_agent("claude-code", &AgentId::Claude));
        assert!(!app_is_agent("codex", &AgentId::Claude));
        assert!(app_is_agent("build", &AgentId::Other("build".into())));
    }
}
