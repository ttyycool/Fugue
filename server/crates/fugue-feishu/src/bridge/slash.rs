//! The bridge's slash commands: a port of `FeishuSlashCommand` (`Sources/Fugue/FeishuSlashCommand.swift`)
//! and its helpers: `/web`, `/esc`, `/relay`, `/share`, `/grant`, `/ungrant`, `/grants`,
//! `/schedule`, `/auth`, plus `/bind`, `/unbind`, `/primary`, `/new` and the grant arguments
//! (durations and message quotas).
//!
//! Commands match case-insensitively after trimming; arguments keep their case.

/// A parsed slash command (`FeishuSlashCommand`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FeishuSlashCommand {
    /// `/web`, `/term`, `/terminal`.
    Web,
    /// `/esc` or `/esc <new instruction>`.
    Esc { prompt: String },
    /// `/relay <instruction>`.
    Relay { instruction: String },
    /// `/share <query>`.
    Share { query: String },
    /// `/grant <args…>` (whitespace-separated).
    Grant { args: Vec<String> },
    /// `/ungrant` or `/revoke` `<args…>`.
    Ungrant { args: Vec<String> },
    /// `/grants` or `/grant list`.
    Grants,
    /// `/schedule` or `/schedules` and the rest of the line.
    Schedule { args: String },
    /// `/auth <args…>`.
    Auth { args: Vec<String> },
}

/// A group's `/primary` choice for this bot (`PrimaryBotCommand`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrimaryBotCommand {
    /// `/primary` (or `/primary on`): take messages without an @mention even with other bots here.
    MakePrimary,
    /// `/primary off`: wait for an @mention while the group has other bots.
    Yield,
    /// `/primary auto` (`reset`, `default`): follow the global setting again.
    FollowGlobal,
    /// `/primary` with an argument it does not know.
    Usage,
}

const LAUNCHER_WAKE_KEYWORDS: [&str; 6] = ["new", "/new", "新建", "新建会话", "创建会话", "/start"];

impl FeishuSlashCommand {
    /// `FeishuSlashCommand.parse`: `None` for text that is not one of these commands.
    pub fn parse(raw_text: &str) -> Option<Self> {
        let trimmed = raw_text.trim();
        if trimmed.is_empty() || !trimmed.starts_with('/') {
            return None;
        }
        let lower = trimmed.to_lowercase();
        if lower == "/web" || lower == "/term" || lower == "/terminal" {
            return Some(Self::Web);
        }
        if let Some(arg) = command_argument(trimmed, &lower, "/esc") {
            return Some(Self::Esc { prompt: arg });
        }
        if let Some(arg) = command_argument(trimmed, &lower, "/relay") {
            return Some(Self::Relay { instruction: arg });
        }
        if let Some(arg) = command_argument(trimmed, &lower, "/share") {
            return Some(Self::Share { query: arg });
        }
        if let Some(arg) =
            command_argument(trimmed, &lower, "/schedule").or_else(|| command_argument(trimmed, &lower, "/schedules"))
        {
            return Some(Self::Schedule { args: arg });
        }

        let mut parts = trimmed.split_whitespace().map(String::from);
        let head = parts.next()?.to_lowercase();
        let args: Vec<String> = parts.collect();
        match head.as_str() {
            "/grants" => Some(Self::Grants),
            "/grant" => {
                if args.first().map(|a| a.to_lowercase()).as_deref() == Some("list") {
                    Some(Self::Grants)
                } else {
                    Some(Self::Grant { args })
                }
            }
            "/ungrant" | "/revoke" => Some(Self::Ungrant { args }),
            "/auth" => Some(Self::Auth { args }),
            _ => None,
        }
    }

    /// `/grant`, `/ungrant` and `/grants`, which only the owner may run.
    pub fn is_collaborator_command(&self) -> bool {
        matches!(self, Self::Grant { .. } | Self::Ungrant { .. } | Self::Grants)
    }
}

/// `parseAuthCommandArgs`: the arguments of an `/auth` command.
pub fn parse_auth_command_args(raw_text: &str) -> Option<Vec<String>> {
    match FeishuSlashCommand::parse(raw_text)? {
        FeishuSlashCommand::Auth { args } => Some(args),
        _ => None,
    }
}

/// `isCollaboratorCommand`.
pub fn is_collaborator_command(raw_text: &str) -> bool {
    FeishuSlashCommand::parse(raw_text).is_some_and(|c| c.is_collaborator_command())
}

/// `isWebTerminalCommand`.
pub fn is_web_terminal_command(raw_text: &str) -> bool {
    FeishuSlashCommand::parse(raw_text) == Some(FeishuSlashCommand::Web)
}

/// `parseEscFollowUp`: the follow-up prompt of `/esc` (empty for a bare `/esc`).
pub fn parse_esc_follow_up(raw_text: &str) -> Option<String> {
    match FeishuSlashCommand::parse(raw_text)? {
        FeishuSlashCommand::Esc { prompt } => Some(prompt),
        _ => None,
    }
}

/// `parseShareQuery`.
pub fn parse_share_query(raw_text: &str) -> Option<String> {
    match FeishuSlashCommand::parse(raw_text)? {
        FeishuSlashCommand::Share { query } => Some(query),
        _ => None,
    }
}

/// `parseRelayInstruction`.
pub fn parse_relay_instruction(raw_text: &str) -> Option<String> {
    match FeishuSlashCommand::parse(raw_text)? {
        FeishuSlashCommand::Relay { instruction } => Some(instruction),
        _ => None,
    }
}

/// `parseScheduleArgs`.
pub fn parse_schedule_args(raw_text: &str) -> Option<String> {
    match FeishuSlashCommand::parse(raw_text)? {
        FeishuSlashCommand::Schedule { args } => Some(args),
        _ => None,
    }
}

/// `extractLauncherPrompt`: the prompt after a `/new` (or wake keyword), else the whole text.
pub fn extract_launcher_prompt(raw_text: &str) -> String {
    let trimmed = raw_text.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    parse_new_session_prompt(trimmed).unwrap_or_else(|| trimmed.to_string())
}

/// `parseBindQuery`: `/bind` or `/bind <tab name>` in a flat group: the (possibly empty) name.
pub fn parse_bind_query(raw_text: &str) -> Option<String> {
    let trimmed = raw_text.trim();
    command_argument(trimmed, &trimmed.to_lowercase(), "/bind")
}

/// `isUnbindCommand`: exactly `/unbind`.
pub fn is_unbind_command(raw_text: &str) -> bool {
    raw_text.trim().to_lowercase() == "/unbind"
}

/// `parsePrimaryBotCommand`.
pub fn parse_primary_bot_command(raw_text: &str) -> Option<PrimaryBotCommand> {
    let trimmed = raw_text.trim();
    let argument = command_argument(trimmed, &trimmed.to_lowercase(), "/primary")?;
    Some(match argument.to_lowercase().as_str() {
        "" | "on" => PrimaryBotCommand::MakePrimary,
        "off" => PrimaryBotCommand::Yield,
        "auto" | "reset" | "default" => PrimaryBotCommand::FollowGlobal,
        _ => PrimaryBotCommand::Usage,
    })
}

/// `parseNewSessionPrompt`: an explicit request for a new session (a wake keyword such as
/// `/new`, or `/new <prompt>`) and the prompt after it (empty when there is none).
pub fn parse_new_session_prompt(raw_text: &str) -> Option<String> {
    let trimmed = raw_text.trim();
    let lower = trimmed.to_lowercase();
    if LAUNCHER_WAKE_KEYWORDS.contains(&lower.as_str()) {
        return Some(String::new());
    }
    command_argument(trimmed, &lower, "/new")
}

/// `parseDurationSeconds`: `30m`, `1.5h`, `2days`, `10分钟`, `3天`… as seconds (at most a year).
pub fn parse_duration_seconds(token: &str) -> Option<f64> {
    let lower = token.trim().to_lowercase();
    if lower.is_empty() {
        return None;
    }
    const UNITS: [(&str, f64); 12] = [
        ("mins", 60.0),
        ("min", 60.0),
        ("分钟", 60.0),
        ("m", 60.0),
        ("hrs", 3600.0),
        ("hr", 3600.0),
        ("小时", 3600.0),
        ("h", 3600.0),
        ("days", 86400.0),
        ("day", 86400.0),
        ("天", 86400.0),
        ("d", 86400.0),
    ];
    for (suffix, mult) in UNITS {
        if let Some(number) = lower.strip_suffix(suffix) {
            if let Some(value) = parse_swift_double(number) {
                if value > 0.0 {
                    return Some((value * mult).min(365.0 * 86400.0));
                }
            }
        }
    }
    None
}

/// `parseMessageQuota`: `5` or `5次`, from 1 to 9999.
pub fn parse_message_quota(token: &str) -> Option<i64> {
    let mut clean = token.trim();
    if let Some(stripped) = clean.strip_suffix('次') {
        clean = stripped;
    }
    clean.parse::<i64>().ok().filter(|n| (1..=9999).contains(n))
}

/// `Double(String)`: a decimal number (sign, digits, fraction, exponent), `inf`/`infinity` or
/// `nan`, without surrounding spaces. Swift's hexadecimal floats (`0x1p3`) are not read.
fn parse_swift_double(text: &str) -> Option<f64> {
    if text.is_empty() || text.starts_with(char::is_whitespace) || text.ends_with(char::is_whitespace) {
        return None;
    }
    text.parse::<f64>().ok()
}

/// `parseCommandArgument`: `Some("")` for the bare command, the trimmed rest for the command and
/// a space, tab or newline, `None` otherwise. `lower` is `trimmed` in lower case.
fn command_argument(trimmed: &str, lower: &str, command: &str) -> Option<String> {
    if lower == command {
        return Some(String::new());
    }
    let separated = [' ', '\t', '\n'].iter().any(|sep| {
        lower
            .strip_prefix(command)
            .is_some_and(|rest| rest.starts_with(*sep))
    });
    if separated {
        let rest: String = trimmed.chars().skip(command.chars().count()).collect();
        return Some(rest.trim().to_string());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    // FeishuBridgeSlashAndShareTests.testSlashEscCommandParsing
    #[test]
    fn esc_takes_an_optional_follow_up_prompt() {
        assert_eq!(FeishuSlashCommand::parse("/esc"), Some(FeishuSlashCommand::Esc { prompt: String::new() }));
        assert_eq!(FeishuSlashCommand::parse("  /ESC  "), Some(FeishuSlashCommand::Esc { prompt: String::new() }));
        assert_eq!(FeishuSlashCommand::parse("/esc 改成方案 B"), Some(FeishuSlashCommand::Esc { prompt: "改成方案 B".into() }));
        assert_eq!(
            FeishuSlashCommand::parse("/esc\t只看 SessionRestore.swift"),
            Some(FeishuSlashCommand::Esc { prompt: "只看 SessionRestore.swift".into() })
        );
        assert_eq!(
            FeishuSlashCommand::parse("/esc\n第一点\n第二点"),
            Some(FeishuSlashCommand::Esc { prompt: "第一点\n第二点".into() })
        );
        assert_eq!(parse_esc_follow_up("/esc").as_deref(), Some(""));
        assert_eq!(parse_esc_follow_up("/esc 继续排查").as_deref(), Some("继续排查"));
        assert!(!FeishuSlashCommand::Esc { prompt: String::new() }.is_collaborator_command());
        for non_esc in ["/escape", "/escfoo", "/esc-now", "esc", "please /esc", ""] {
            assert_eq!(parse_esc_follow_up(non_esc), None, "{non_esc} is not /esc");
        }
    }

    // FeishuBridgeHardeningTests.testUnifiedCoordinatorMetadataSlashCommandsEndpointsDeployAndStreamBuffer (parser part)
    #[test]
    fn the_parser_reads_web_relay_share_and_grant_commands() {
        assert_eq!(FeishuSlashCommand::parse("/web"), Some(FeishuSlashCommand::Web));
        assert_eq!(FeishuSlashCommand::parse("/terminal"), Some(FeishuSlashCommand::Web));
        assert_eq!(FeishuSlashCommand::parse(" /TERM "), Some(FeishuSlashCommand::Web));
        assert_eq!(FeishuSlashCommand::parse("/web now"), None);
        assert_eq!(
            FeishuSlashCommand::parse("/relay check tests"),
            Some(FeishuSlashCommand::Relay { instruction: "check tests".into() })
        );
        assert_eq!(FeishuSlashCommand::parse("/share topic"), Some(FeishuSlashCommand::Share { query: "topic".into() }));
        assert_eq!(FeishuSlashCommand::parse("/grant list"), Some(FeishuSlashCommand::Grants));
        assert_eq!(FeishuSlashCommand::parse("/grant LIST extra"), Some(FeishuSlashCommand::Grants));
        assert_eq!(FeishuSlashCommand::parse("/grants"), Some(FeishuSlashCommand::Grants));
        assert_eq!(
            FeishuSlashCommand::parse("/grant @_user_1 5 1h"),
            Some(FeishuSlashCommand::Grant { args: vec!["@_user_1".into(), "5".into(), "1h".into()] })
        );
        assert_eq!(
            FeishuSlashCommand::parse("/revoke @_user_1"),
            Some(FeishuSlashCommand::Ungrant { args: vec!["@_user_1".into()] })
        );
        assert_eq!(FeishuSlashCommand::parse("/ungrant"), Some(FeishuSlashCommand::Ungrant { args: vec![] }));
        assert_eq!(
            FeishuSlashCommand::parse("/Auth Login  now"),
            Some(FeishuSlashCommand::Auth { args: vec!["Login".into(), "now".into()] })
        );
        assert_eq!(
            FeishuSlashCommand::parse("/schedule add --cron \"0 9 * * *\" Hi"),
            Some(FeishuSlashCommand::Schedule { args: "add --cron \"0 9 * * *\" Hi".into() })
        );
        assert_eq!(parse_schedule_args("/schedules").as_deref(), Some(""));
        assert_eq!(parse_schedule_args("/schedulex"), None);
        assert_eq!(FeishuSlashCommand::parse("hello"), None);
        assert_eq!(FeishuSlashCommand::parse("/unknown"), None);
        assert_eq!(FeishuSlashCommand::parse("   "), None);
        assert!(is_collaborator_command("/grant all"));
        assert!(is_collaborator_command("/grants"));
        assert!(is_collaborator_command("/revoke ou_x"));
        assert!(!is_collaborator_command("/web"));
        assert!(is_web_terminal_command(" /Web "));
        assert!(!is_web_terminal_command("/website"));
        assert_eq!(parse_share_query("/share").as_deref(), Some(""));
        assert_eq!(parse_relay_instruction("/relay  Keep Case ").as_deref(), Some("Keep Case"));
        assert_eq!(parse_auth_command_args("/auth"), Some(vec![]));
        assert_eq!(parse_auth_command_args("/grant"), None);
    }

    // FeishuBridgeFlatGroupTests.testBindCommandParsing
    #[test]
    fn bind_unbind_and_new_session_prompts_parse() {
        assert_eq!(parse_bind_query("/bind").as_deref(), Some(""));
        assert_eq!(parse_bind_query(" /BIND  api server ").as_deref(), Some("api server"));
        assert_eq!(parse_bind_query("/binder"), None);
        assert!(is_unbind_command(" /unbind "));
        assert!(!is_unbind_command("/unbind now"));
        assert_eq!(extract_launcher_prompt("/new fix the build"), "fix the build");
        assert_eq!(extract_launcher_prompt("  just do it "), "just do it");
        assert_eq!(extract_launcher_prompt("新建会话"), "");
        assert_eq!(extract_launcher_prompt(""), "");
        assert_eq!(parse_new_session_prompt("/START").as_deref(), Some(""));
        assert_eq!(parse_new_session_prompt("new"), Some(String::new()));
        assert_eq!(parse_new_session_prompt("/newer"), None);
        assert_eq!(parse_new_session_prompt("/new\tKeep Me").as_deref(), Some("Keep Me"));
    }

    // FeishuBridgeFlatGroupTests.testPrimaryCommandParsing
    #[test]
    fn primary_command_parses() {
        assert_eq!(parse_primary_bot_command("/primary"), Some(PrimaryBotCommand::MakePrimary));
        assert_eq!(parse_primary_bot_command(" /PRIMARY on "), Some(PrimaryBotCommand::MakePrimary));
        assert_eq!(parse_primary_bot_command("/primary off"), Some(PrimaryBotCommand::Yield));
        assert_eq!(parse_primary_bot_command("/primary auto"), Some(PrimaryBotCommand::FollowGlobal));
        assert_eq!(parse_primary_bot_command("/primary Default"), Some(PrimaryBotCommand::FollowGlobal));
        assert_eq!(parse_primary_bot_command("/primary maybe"), Some(PrimaryBotCommand::Usage));
        assert_eq!(parse_primary_bot_command("/primaryschool"), None);
        assert_eq!(parse_primary_bot_command("make /primary"), None);
    }

    #[test]
    fn durations_and_quotas_parse_as_the_grant_command_reads_them() {
        assert_eq!(parse_duration_seconds("30m"), Some(1800.0));
        assert_eq!(parse_duration_seconds("5min"), Some(300.0));
        assert_eq!(parse_duration_seconds("5MINS"), Some(300.0));
        assert_eq!(parse_duration_seconds("10分钟"), Some(600.0));
        assert_eq!(parse_duration_seconds("1h"), Some(3600.0));
        assert_eq!(parse_duration_seconds("1.5hr"), Some(5400.0));
        assert_eq!(parse_duration_seconds("2hrs"), Some(7200.0));
        assert_eq!(parse_duration_seconds("3小时"), Some(10800.0));
        assert_eq!(parse_duration_seconds("2d"), Some(172_800.0));
        assert_eq!(parse_duration_seconds("1day"), Some(86400.0));
        assert_eq!(parse_duration_seconds("7days"), Some(604_800.0));
        assert_eq!(parse_duration_seconds("3天"), Some(259_200.0));
        assert_eq!(parse_duration_seconds("400d"), Some(365.0 * 86400.0), "at most a year");
        assert_eq!(parse_duration_seconds("0h"), None);
        assert_eq!(parse_duration_seconds("-1h"), None);
        assert_eq!(parse_duration_seconds("h"), None);
        assert_eq!(parse_duration_seconds("5"), None, "a bare number is a quota");
        assert_eq!(parse_duration_seconds("1hm"), None);
        assert_eq!(parse_duration_seconds("all"), None);
        assert_eq!(parse_duration_seconds(""), None);

        assert_eq!(parse_message_quota("5"), Some(5));
        assert_eq!(parse_message_quota(" 12次 "), Some(12));
        assert_eq!(parse_message_quota("9999"), Some(9999));
        assert_eq!(parse_message_quota("10000"), None);
        assert_eq!(parse_message_quota("0"), None);
        assert_eq!(parse_message_quota("1h"), None);
        assert_eq!(parse_message_quota("5 次"), None);
    }
}
