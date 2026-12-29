//! Fugue's wrapper around the `statusLine` command of Claude Code and Antigravity, the only place
//! either tells its account's quota (`agent_quota`).
//!
//! In a Fugue terminal the wrapper gives the status JSON to `fugue __internal statusline`, says
//! nothing itself, and then runs the user's own command in the same shell with the same input, so
//! what the agent shows is what it showed before. Outside Fugue only the user's command runs. That
//! command is kept in the marker at the end, which is how removing the wrapper gives it back.
//!
//! The Terminal's `AgentStatuslineInstaller` (`fugue hooks setup`) writes the same command, so
//! either one reads the other's install as current. Not on Windows: the wrapper is a POSIX line.

use super::agents::Agent;
use super::shell::posix::quote;
use fugue_cli::statusline::{decode_base64_utf8, encode_base64_utf8};
use serde_json::{json, Map, Value};

pub const MARKER: &str = "# fugue-managed-statusline-v2";
/// The first form: it ran the user's command through `fugue`, with `--chain-b64`.
const LEGACY_MARKER: &str = "# fugue-managed-statusline-v1";

/// Where the agent keeps its status line, in the user's home; None when it has none Fugue reads.
pub fn settings_file(agent: Agent) -> Option<&'static str> {
    match agent {
        Agent::Claude => Some(".claude/settings.json"),
        Agent::Agy => Some(".gemini/antigravity-cli/settings.json"),
        _ => None,
    }
}

/// The command for the CLI `cli` (its words), around the user's `original` one.
pub fn command(cli: &[String], agent: Agent, original: Option<&str>) -> String {
    let (program, rest) = cli.split_first().expect("a CLI has a program");
    // A `fugue` is replaced by the terminal's own, which goes with the server it runs on;
    // `fugue-server ctl` only runs where no `fugue` goes with it.
    let resolve = if rest.is_empty() {
        format!("_fugue_cli=${{FUGUE_CLI-}}; [ -n \"$_fugue_cli\" ] || _fugue_cli={}", quote(program))
    } else {
        format!("_fugue_cli={}", quote(program))
    };
    let rest: String = rest.iter().map(|word| format!("{} ", quote(word))).collect();
    let inside = "[ -n \"${FUGUE_PANE-}\" ] && [ -x \"$_fugue_cli\" ]";
    let tell = format!("\"$_fugue_cli\" {rest}__internal statusline --agent {} >/dev/null 2>&1 || :", agent.id());
    match original.map(str::trim).filter(|o| !o.is_empty()) {
        // The `.` keeps the input's last line breaks through the substitution. The user's command
        // comes last, so its output and exit status are the wrapper's.
        Some(original) => format!(
            "{resolve}; if {inside}; then _fugue_sl_in=$(cat; printf .); _fugue_sl_in=${{_fugue_sl_in%.}}; printf '%s' \"$_fugue_sl_in\" | {tell}; printf '%s' \"$_fugue_sl_in\" | eval {quoted}; else eval {quoted}; fi {MARKER}:{encoded}",
            quoted = quote(original),
            encoded = encode_base64_utf8(original),
        ),
        None => format!("{resolve}; if {inside}; then {tell}; fi {MARKER}"),
    }
}

/// The user's own command inside a wrapper (`Some(None)`: there was none); None for a command
/// that is not Fugue's.
pub fn original(command: &str) -> Option<Option<String>> {
    let command = command.trim();
    if command.ends_with(MARKER) {
        return Some(None);
    }
    if let Some((_, encoded)) = command.rsplit_once(&format!(" {MARKER}:")) {
        return decode_base64_utf8(encoded).filter(|o| !o.is_empty()).map(Some);
    }
    command.ends_with(LEGACY_MARKER).then(|| {
        let (_, tail) = command.split_once("--chain-b64 ")?;
        decode_base64_utf8(tail.split([' ', ';']).next()?).filter(|o| !o.is_empty())
    })
}

/// The settings in `data`; an absent or blank file has none.
pub fn document(data: Option<&[u8]>) -> anyhow::Result<Map<String, Value>> {
    let data = data.unwrap_or_default();
    if data.iter().all(u8::is_ascii_whitespace) {
        return Ok(Map::new());
    }
    match serde_json::from_slice(data)? {
        Value::Object(root) => Ok(root),
        _ => anyhow::bail!("Agent settings must contain a JSON object"),
    }
}

/// `current`, `outdated`, `missing`, or `disabled`: the user turned the status line off, or it is
/// of a kind Fugue does not know, and is left alone.
pub fn state(root: &Map<String, Value>, cli: &[String], agent: Agent) -> &'static str {
    let Some(status_line) = root.get("statusLine") else { return "missing" };
    if is_disabled(status_line) {
        return "disabled";
    }
    let current = status_line.get("command").and_then(Value::as_str).unwrap_or("");
    match original(current) {
        None => "missing",
        Some(original) if status_line.get("type").is_some() && current.trim() == command(cli, agent, original.as_deref()) => "current",
        Some(_) => "outdated",
    }
}

fn is_disabled(status_line: &Value) -> bool {
    let kind = status_line.get("type").and_then(Value::as_str).unwrap_or("");
    !status_line.is_object() || status_line.get("enabled") == Some(&json!(false)) || !["", "command"].contains(&kind)
}

/// Whether the agent's status line tells Fugue its quota, whichever `fugue` wrote it.
pub fn is_connected(root: &Map<String, Value>) -> bool {
    root.get("statusLine").is_some_and(|status_line| {
        !is_disabled(status_line) && status_line.get("command").and_then(Value::as_str).and_then(original).is_some()
    })
}

/// Puts the wrapper around the user's command. Not for a `disabled` status line.
pub fn install(root: &mut Map<String, Value>, cli: &[String], agent: Agent) {
    let Some(status_line) = root.get_mut("statusLine").and_then(Value::as_object_mut) else {
        let command = command(cli, agent, None);
        let fresh = match agent {
            // Claude Code runs it when the conversation moves; a minute keeps an idle one's fresh.
            Agent::Claude => json!({ "type": "command", "command": command, "refreshInterval": 60 }),
            // Antigravity shows its own status line as well.
            _ => json!({ "type": "command", "command": command, "enabled": true, "stack_with_default": true }),
        };
        root.insert("statusLine".into(), fresh);
        return;
    };
    let existing = status_line.get("command").and_then(Value::as_str).unwrap_or("").to_string();
    let users = original(&existing).unwrap_or(Some(existing));
    status_line.insert("type".into(), json!("command"));
    status_line.insert("command".into(), json!(command(cli, agent, users.as_deref())));
}

/// Gives the user's command back, or takes away the status line Fugue added. Whether there was a
/// wrapper.
pub fn remove(root: &mut Map<String, Value>) -> bool {
    let command = root.get("statusLine").and_then(|s| s.get("command")).and_then(Value::as_str);
    match command.and_then(original) {
        None => return false,
        Some(Some(users)) => root["statusLine"]["command"] = json!(users),
        Some(None) => {
            root.remove("statusLine");
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn app() -> Vec<String> {
        vec!["/Applications/Fugue App's.app/Contents/Resources/bin/fugue".into()]
    }

    /// Byte for byte `AgentStatuslineInstaller`'s (`testStatuslineCommandIsTheServers`).
    #[test]
    fn the_command_is_the_terminals() {
        assert_eq!(
            command(&app(), Agent::Claude, Some(" echo 'hi' ")),
            r#"_fugue_cli=${FUGUE_CLI-}; [ -n "$_fugue_cli" ] || _fugue_cli='/Applications/Fugue App'\''s.app/Contents/Resources/bin/fugue'; if [ -n "${FUGUE_PANE-}" ] && [ -x "$_fugue_cli" ]; then _fugue_sl_in=$(cat; printf .); _fugue_sl_in=${_fugue_sl_in%.}; printf '%s' "$_fugue_sl_in" | "$_fugue_cli" __internal statusline --agent claude >/dev/null 2>&1 || :; printf '%s' "$_fugue_sl_in" | eval 'echo '\''hi'\'''; else eval 'echo '\''hi'\'''; fi # fugue-managed-statusline-v2:ZWNobyAnaGkn"#
        );
        assert_eq!(
            command(&app(), Agent::Agy, None),
            r#"_fugue_cli=${FUGUE_CLI-}; [ -n "$_fugue_cli" ] || _fugue_cli='/Applications/Fugue App'\''s.app/Contents/Resources/bin/fugue'; if [ -n "${FUGUE_PANE-}" ] && [ -x "$_fugue_cli" ]; then "$_fugue_cli" __internal statusline --agent agy >/dev/null 2>&1 || :; fi # fugue-managed-statusline-v2"#
        );
    }

    #[test]
    fn the_users_command_is_found_in_every_wrapper() {
        let users = r#"~/bar.sh --label 'it'\''s #1' && printf "%s" "$USER""#;
        assert_eq!(original(&command(&app(), Agent::Claude, Some(users))), Some(Some(users.into())));
        assert_eq!(original(&command(&app(), Agent::Claude, None)), Some(None));
        let first = |chain: &str| format!("if [ -x '/old/fugue' ]; then exec '/old/fugue' __internal statusline --agent claude{chain}; fi # fugue-managed-statusline-v1");
        assert_eq!(original(&first(&format!(" --chain-b64 {}", encode_base64_utf8(users)))), Some(Some(users.into())));
        assert_eq!(original(&first("")), Some(None));
        for not_ours in ["", "echo", "echo # fugue-managed-statusline-v2:", "echo # fugue-managed-statusline-v2:@@", "echo '# fugue-managed-statusline-v2' x"] {
            assert_eq!(original(not_ours), None, "{not_ours:?}");
        }
    }

    /// What the agent shows is the user's own command's doing: the same output, errors and exit
    /// status as without the wrapper, in Fugue and outside, in whichever shell the agent runs it.
    #[cfg(unix)]
    #[test]
    fn a_wrapped_command_does_what_it_did_in_the_same_shell() {
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("fugue-status-line-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let script = |name: &str, body: String| {
            let path = dir.join(name);
            std::fs::write(&path, body).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
            path.to_string_lossy().into_owned()
        };
        let told = dir.join("told");
        let fugue = script("fugue", format!("#!/bin/sh\n{{ echo \"$@\"; cat; }} > '{}'\necho noise; echo noise >&2; exit 9\n", told.display()));
        let bar = script("bar.sh", "#!/bin/sh\nprintf '\\033[32m%s\\033[0m\\nline two\\n' \"$(cat)\"; echo oops >&2; exit 3\n".into());
        let input = "{\"model\":{\"display_name\":\"M\"}}\n\n";
        let run = |shell: &str, line: &str, in_fugue: bool| {
            let mut shell = std::process::Command::new(shell);
            shell.args(["-c", line]).env_clear().env("PATH", "/usr/bin:/bin");
            if in_fugue {
                shell.env("FUGUE_PANE", "p");
            }
            let pipe = std::process::Stdio::piped;
            let mut child = shell.stdin(pipe()).stdout(pipe()).stderr(pipe()).spawn().unwrap();
            let _ = child.stdin.take().unwrap().write_all(input.as_bytes());
            let out = child.wait_with_output().unwrap();
            (out.status.code(), String::from_utf8(out.stdout).unwrap(), String::from_utf8(out.stderr).unwrap())
        };
        for shell in ["/bin/sh", "/bin/bash", "/bin/dash", "/bin/zsh"].iter().filter(|s| std::path::Path::new(s).exists()) {
            let mut commands = vec![bar.as_str(), "printf 'bar:%s' \"$(wc -c | tr -d ' ')\" # mine", "read -r line; echo \"[$line]\"; exit 4"];
            if shell.ends_with("bash") || shell.ends_with("zsh") {
                commands.push("while read -r l; do echo \"<$l>\"; done < <(cat; echo end)");
            }
            for users in commands {
                let plain = run(shell, users, false);
                assert!(!plain.1.is_empty(), "{shell} {users}: {plain:?}");
                let wrapped = command(&[fugue.clone()], Agent::Claude, Some(users));
                let _ = std::fs::remove_file(&told);
                assert_eq!(run(shell, &wrapped, false), plain, "{shell} {users}");
                assert!(!told.exists(), "told outside Fugue");
                assert_eq!(run(shell, &wrapped, true), plain, "{shell} {users}");
                assert_eq!(std::fs::read_to_string(&told).unwrap(), format!("__internal statusline --agent claude\n{input}"));
            }
            // Without a command of the user's nothing is shown.
            assert_eq!(run(shell, &command(&[fugue.clone()], Agent::Claude, None), true), (Some(0), String::new(), String::new()));
            // A server's own CLI, and a Fugue that is gone.
            run(shell, &command(&[fugue.clone(), "ctl".into()], Agent::Agy, None), true);
            assert!(std::fs::read_to_string(&told).unwrap().starts_with("ctl __internal statusline --agent agy\n"));
            assert_eq!(run(shell, &command(&["/gone/fugue".into()], Agent::Claude, Some("echo still")), true).1, "still\n");
        }
        let _ = std::fs::remove_dir_all(dir);
    }
}
