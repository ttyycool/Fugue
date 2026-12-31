//! Match TerminalLaunchCommand's quoting without treating native drive and
//! UNC path separators as escape sequences. Never pass the result to a shell.
pub fn parse(input: &str) -> Result<Option<Vec<String>>, &'static str> {
    if input.contains('\0') || input.chars().count() > 8192 {
        return Err("The startup command contains invalid text.");
    }
    let mut words = Vec::new();
    let mut word = String::new();
    let mut started = false;
    let mut quote = None;
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' && quote != Some('\'') {
            // Quoted backslashes before an embedded double quote follow
            // Windows argv rules. Preserve ordinary backslashes, including UNC.
            let mut count = 1;
            while chars.next_if_eq(&'\\').is_some() {
                count += 1;
            }
            if chars.peek() == Some(&'"') {
                word.extend(std::iter::repeat_n('\\', count / 2));
                if count % 2 != 0 {
                    word.push(chars.next().unwrap());
                }
            } else if quote.is_none()
                && count == 1
                && chars
                    .peek()
                    .is_some_and(|c| c.is_whitespace() || *c == '\'')
            {
                word.push(chars.next().unwrap());
            } else {
                word.extend(std::iter::repeat_n('\\', count));
            }
            started = true;
        } else if let Some(q) = quote {
            if c == q {
                quote = None;
            } else {
                word.push(c);
            }
        } else if matches!(c, '\'' | '"') {
            quote = Some(c);
            started = true;
        } else if c.is_whitespace() {
            if started {
                words.push(std::mem::take(&mut word));
                started = false;
            }
        } else {
            started = true;
            word.push(c);
        }
    }
    if quote.is_some() {
        return Err("Close the quote in the startup command.");
    }
    if started {
        words.push(word);
    }
    if words.first().is_some_and(String::is_empty) {
        return Err("Enter an executable before its arguments.");
    }
    Ok((!words.is_empty()).then_some(words))
}

/// Resolve once per new terminal, including new sessions requested from the
/// tray and named pipe. A remote host must never receive local executable paths.
pub fn configured(local: bool) -> anyhow::Result<Option<Vec<String>>> {
    if !local || cfg!(test) {
        return Ok(None);
    }
    #[derive(serde::Deserialize)]
    struct Launch {
        #[serde(default)]
        startup_command: String,
    }
    let path = crate::config::FuguePreferences::config_path();
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let prefs: Launch = serde_json::from_slice(&bytes)?;
    parse(&prefs.startup_command).map_err(anyhow::Error::msg)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn quoted_paths_empty_args_and_native_backslashes() {
        assert_eq!(parse(r#""C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo 'two words' "" a\ b d:\repo \\server\dir"#).unwrap().unwrap(),
            [r"C:\Program Files\PowerShell\7\pwsh.exe","-NoLogo","two words","","a b",r"d:\repo",r"\\server\dir"]);
        assert_eq!(
            parse(r#"cmd /k "echo \"hello\"" 'C:\'"#).unwrap().unwrap(),
            ["cmd", "/k", "echo \"hello\"", r"C:\"]
        );
        assert_eq!(
            parse("pwsh -c 'echo $HOME; dir *.rs'").unwrap().unwrap(),
            ["pwsh", "-c", "echo $HOME; dir *.rs"]
        );
        assert_eq!(parse("  \t  "), Ok(None));
    }
    #[test]
    fn invalid_text_is_rejected_before_launch() {
        for command in [
            "'' --option",
            "cmd \"oops",
            "cmd 'open",
            "cmd\0abc",
            &"a".repeat(8193),
        ] {
            assert!(parse(command).is_err());
        }
        assert!(parse(&"界".repeat(8192)).is_ok());
        assert_eq!(configured(false).unwrap(), None);
    }
}
