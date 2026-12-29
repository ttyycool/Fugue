//! Command lines typed into a terminal's shell, quoted for that shell.
//!
//! A launch types the agent's command at the shell's first prompt, so it runs with the user's own
//! PATH and the shell stays when the agent exits (as the Terminal and the Feishu launcher did).
//! The words are kept apart from their quoting until the shell is known: POSIX shells (sh, bash,
//! zsh, fish) get the quoting the Swift clients used (`POSIXShell` in FugueFoundation), PowerShell
//! and cmd.exe on Windows get their own.

use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShellKind {
    Posix,
    PowerShell,
    Cmd,
}

impl ShellKind {
    /// The kind of shell a program is (`zsh`, `/bin/bash`, `pwsh.exe`, `cmd`), Posix when unsure.
    pub fn from_program(name: &str) -> ShellKind {
        let base = name
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or(name)
            .to_ascii_lowercase();
        let base = base.strip_suffix(".exe").unwrap_or(&base);
        match base {
            "pwsh" | "powershell" | "pwsh-preview" => ShellKind::PowerShell,
            "cmd" => ShellKind::Cmd,
            _ => ShellKind::Posix,
        }
    }

    pub fn parse(raw: &str) -> Option<ShellKind> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "posix" | "sh" | "bash" | "zsh" | "fish" => Some(ShellKind::Posix),
            "powershell" | "pwsh" => Some(ShellKind::PowerShell),
            "cmd" => Some(ShellKind::Cmd),
            _ => None,
        }
    }

    /// The default shell's kind on this platform (what `fugue_pty` starts).
    pub fn platform_default() -> ShellKind {
        ShellKind::from_program(&fugue_pty::default_shell_program_name())
    }

    pub fn id(self) -> &'static str {
        match self {
            ShellKind::Posix => "posix",
            ShellKind::PowerShell => "powershell",
            ShellKind::Cmd => "cmd",
        }
    }
}

/// One word of a command line, with how the Swift launchers quoted it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Word {
    /// A flag or name that never needs quoting (`--model`, `resume`, `claude`).
    Lit(String),
    /// A value left bare when it is a plain identifier (`gpt-6.1-sol`), quoted otherwise
    /// (`'claude-opus-5-5[1m]'`): `POSIXShell.quoteIfNeeded`.
    IfNeeded(String),
    /// A value always quoted, with `$'…'` for control characters: `POSIXShell.quoteANSI`.
    Quoted(String),
    /// A captured CLI argument (`--flag=value` keeps its flag bare): `POSIXShell.quoteArgument`.
    Arg(String),
    /// The contents of a prompt file as one argument.
    PromptFile(PathBuf),
    /// Shell text typed as it is: the user's own command, whose alias or `~` a quote would
    /// switch off (`fugue_feishu::schedule::agent_command` checks it).
    Raw(String),
}

/// A command line before quoting: environment assignments for the command, then its words.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CommandLine {
    pub env: Vec<(String, String)>,
    pub words: Vec<Word>,
}

impl CommandLine {
    /// The line typed into a shell of `kind` (without the Return).
    pub fn render(&self, kind: ShellKind) -> String {
        match kind {
            ShellKind::Posix => {
                let mut parts: Vec<String> = self
                    .env
                    .iter()
                    .map(|(k, v)| format!("{k}={}", posix::quote_ansi(v)))
                    .collect();
                parts.extend(self.words.iter().map(|w| match w {
                    Word::Lit(s) | Word::Raw(s) => s.clone(),
                    Word::IfNeeded(s) => posix::quote_if_needed(s),
                    Word::Quoted(s) => posix::quote_ansi(s),
                    Word::Arg(s) => posix::quote_argument(s),
                    Word::PromptFile(p) => posix::prompt_file_expression(&p.to_string_lossy()),
                }));
                parts.join(" ")
            }
            ShellKind::PowerShell => {
                let mut out = String::new();
                for (k, v) in &self.env {
                    out.push_str(&format!("$env:{k} = {}; ", powershell::quote(v)));
                }
                let words: Vec<String> = self
                    .words
                    .iter()
                    .map(|w| match w {
                        Word::Lit(s) => powershell::quote_if_needed(s),
                        Word::IfNeeded(s) | Word::Quoted(s) | Word::Arg(s) => powershell::quote_if_needed(s),
                        Word::PromptFile(p) => powershell::prompt_file_expression(&p.to_string_lossy()),
                        Word::Raw(s) => s.clone(),
                    })
                    .collect();
                // A quoted program name is a string to PowerShell unless called with `&`.
                if words.first().is_some_and(|w| w.starts_with(['\'', '"'])) {
                    out.push_str("& ");
                }
                out.push_str(&words.join(" "));
                out
            }
            ShellKind::Cmd => {
                let mut out = String::new();
                for (k, v) in &self.env {
                    out.push_str(&format!("set \"{k}={}\" && ", cmd::sanitize(v)));
                }
                let words: Vec<String> = self
                    .words
                    .iter()
                    .map(|w| match w {
                        Word::Lit(s) | Word::IfNeeded(s) | Word::Quoted(s) | Word::Arg(s) => cmd::quote_if_needed(s),
                        // cmd.exe has no command substitution: the caller inlines prompts for it.
                        Word::PromptFile(p) => cmd::quote_if_needed(&p.to_string_lossy()),
                        Word::Raw(s) => s.clone(),
                    })
                    .collect();
                out.push_str(&words.join(" "));
                out
            }
        }
    }

    /// The words as plain arguments (no shell), for display and tests.
    pub fn argv(&self) -> Vec<String> {
        self.words
            .iter()
            .map(|w| match w {
                Word::Lit(s) | Word::IfNeeded(s) | Word::Quoted(s) | Word::Arg(s) | Word::Raw(s) => s.clone(),
                Word::PromptFile(p) => format!("@{}", p.to_string_lossy()),
            })
            .collect()
    }
}

/// POSIX quoting, as `FugueFoundation.POSIXShell` does it.
pub mod posix {
    /// Strict single-quoting, safe for `/bin/sh -c` and every Bourne-compatible shell.
    pub fn quote(text: &str) -> String {
        format!("'{}'", text.replace('\'', "'\\''"))
    }

    /// `$'…'` when `text` holds a control character, plain single quotes otherwise. The line is
    /// typed into a terminal, where a raw control character is a keystroke (a Return that runs
    /// half the line, a Ctrl-C, an escape sequence): every one is written as an escape.
    pub fn quote_ansi(text: &str) -> String {
        if text.chars().any(char::is_control) {
            let mut escaped = String::with_capacity(text.len() + 8);
            for c in text.chars() {
                match c {
                    '\\' => escaped.push_str("\\\\"),
                    '\'' => escaped.push_str("\\'"),
                    '\n' => escaped.push_str("\\n"),
                    '\r' => escaped.push_str("\\r"),
                    '\t' => escaped.push_str("\\t"),
                    c if c.is_control() && (c as u32) < 0x100 => escaped.push_str(&format!("\\x{:02x}", c as u32)),
                    c if c.is_control() => escaped.push_str(&format!("\\u{:04x}", c as u32)),
                    other => escaped.push(other),
                }
            }
            return format!("$'{escaped}'");
        }
        quote(text)
    }

    /// A non-empty ASCII token safe to leave unquoted; with `allow_equals_and_at`, `@`, `,` and a
    /// non-leading `=` too.
    pub fn is_bare_safe(value: &str, allow_equals_and_at: bool) -> bool {
        if value.is_empty() || (allow_equals_and_at && value.starts_with('=')) {
            return false;
        }
        value.chars().all(|c| {
            c.is_ascii_alphanumeric()
                || matches!(c, '.' | '_' | ':' | '/' | '+' | '-')
                || (allow_equals_and_at && matches!(c, '@' | ',' | '='))
        })
    }

    pub fn quote_if_needed(token: &str) -> String {
        if token.is_empty() {
            return "''".to_string();
        }
        if is_bare_safe(token, false) {
            return token.to_string();
        }
        quote_ansi(token)
    }

    /// Bare simple tokens; for `--flag=value` only the value is quoted.
    pub fn quote_argument(value: &str) -> String {
        if is_bare_safe(value, true) {
            return value.to_string();
        }
        if value.starts_with('-') {
            if let Some(eq) = value.find('=') {
                let (flag, rhs) = (&value[..eq], &value[eq + 1..]);
                if is_bare_safe(flag, true) {
                    if is_bare_safe(rhs, true) {
                        return value.to_string();
                    }
                    return format!("{flag}={}", quote(rhs));
                }
            }
        }
        quote(value)
    }

    /// The contents of `path` as one argument. `/bin/cat` directly, so an `alias cat=bat` in the
    /// user's shell does not apply.
    pub fn prompt_file_expression(path: &str) -> String {
        format!("\"$(/bin/cat {})\"", quote(path))
    }
}

/// PowerShell quoting: single quotes, with `'` doubled; double quotes with backtick escapes when
/// the text holds a control character, which typed raw would be a keystroke.
pub mod powershell {
    pub fn quote(text: &str) -> String {
        if text.chars().any(char::is_control) {
            let mut escaped = String::with_capacity(text.len() + 8);
            for c in text.chars() {
                match c {
                    '`' | '"' | '$' | '\u{201C}' | '\u{201D}' | '\u{201E}' => {
                        escaped.push('`');
                        escaped.push(c);
                    }
                    '\n' => escaped.push_str("`n"),
                    '\r' => escaped.push_str("`r"),
                    '\t' => escaped.push_str("`t"),
                    c if c.is_control() => escaped.push_str(&format!("$([char]0x{:x})", c as u32)),
                    other => escaped.push(other),
                }
            }
            return format!("\"{escaped}\"");
        }
        // PowerShell also closes a single-quoted string at the typographic quotes.
        let escaped: String = text
            .chars()
            .flat_map(|c| match c {
                '\'' | '\u{2018}' | '\u{2019}' | '\u{201A}' | '\u{201B}' => vec![c, c],
                other => vec![other],
            })
            .collect();
        format!("'{escaped}'")
    }

    pub fn is_bare_safe(value: &str) -> bool {
        !value.is_empty()
            && !value.starts_with('@')
            && value
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | ':' | '/' | '+' | '-' | '\\'))
    }

    pub fn quote_if_needed(token: &str) -> String {
        if is_bare_safe(token) {
            token.to_string()
        } else {
            quote(token)
        }
    }

    /// The prompt file's text. The file is UTF-8 without a BOM, which Windows PowerShell 5.1 reads
    /// in the system's ANSI code page unless told: on a Chinese Windows a prompt arrived as GBK
    /// mojibake ("鏂板缓涓€涓洰褰" for "新建一个目录", 2026-12-21). `-Encoding UTF8` reads it as
    /// UTF-8 in 5.1 and in PowerShell 7 alike.
    pub fn prompt_file_expression(path: &str) -> String {
        format!("(Get-Content -Raw -Encoding UTF8 -LiteralPath {})", quote(path))
    }
}

/// cmd.exe quoting, best effort: double quotes with `"` escaped for the program's own argument
/// parser (`\"`). cmd.exe cannot escape `%` on an interactive line nor carry a newline.
pub mod cmd {
    pub fn sanitize(text: &str) -> String {
        text.chars().map(|c| if c.is_control() { ' ' } else { c }).collect()
    }

    pub fn is_bare_safe(value: &str) -> bool {
        !value.is_empty()
            && value
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | ':' | '/' | '+' | '-' | '\\' | '='))
    }

    pub fn quote_if_needed(token: &str) -> String {
        if is_bare_safe(token) {
            return token.to_string();
        }
        format!("\"{}\"", sanitize(token).replace('"', "\\\""))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A line typed into a terminal never carries a raw control character: each would be a
    /// keystroke (Return, Ctrl-C, an escape sequence).
    #[test]
    fn typed_lines_escape_every_control_character() {
        let text = "a\u{3}b\u{1b}[31mc\rd\ne\tf'g$h`i\"";
        for (kind, line) in [
            ("posix", posix::quote_ansi(text)),
            ("powershell", powershell::quote(text)),
            ("cmd", cmd::quote_if_needed(text)),
        ] {
            assert!(!line.chars().any(char::is_control), "{kind}: {line:?}");
        }
        assert_eq!(posix::quote_ansi("a\u{3}b"), r"$'a\x03b'");
        assert_eq!(posix::quote_ansi("plain"), "'plain'");
        assert_eq!(powershell::quote("a\r\nb\u{3}$x`"), r#""a`r`nb$([char]0x3)`$x``""#);
        assert_eq!(powershell::quote("it's"), "'it''s'");
    }

    #[test]
    fn posix_quoting_matches_the_swift_helpers() {
        assert_eq!(posix::quote("it's"), "'it'\\''s'");
        assert_eq!(posix::quote_ansi("a\nb's"), "$'a\\nb\\'s'");
        assert_eq!(posix::quote_if_needed("gpt-6.1-sol"), "gpt-6.1-sol");
        assert_eq!(posix::quote_if_needed("vendor/gpt-6-luna"), "vendor/gpt-6-luna");
        assert_eq!(posix::quote_if_needed("claude-opus-5-5[1m]"), "'claude-opus-5-5[1m]'");
        assert_eq!(posix::quote_if_needed(""), "''");
        assert_eq!(posix::quote_argument("--add-dir=/tmp/x"), "--add-dir=/tmp/x");
        assert_eq!(posix::quote_argument("--add-dir=/tmp/my dir"), "--add-dir='/tmp/my dir'");
        assert_eq!(posix::quote_argument("model=\"x\""), "'model=\"x\"'");
        assert_eq!(posix::prompt_file_expression("/p/a b.txt"), "\"$(/bin/cat '/p/a b.txt')\"");
    }

    /// A prompt file is read as UTF-8 whatever the code page (Windows PowerShell 5.1 reads a file
    /// without a BOM as ANSI otherwise: GBK on a Chinese Windows).
    #[test]
    fn powershell_reads_the_prompt_file_as_utf8() {
        assert_eq!(powershell::prompt_file_expression("C:\\p\\x.txt"), "(Get-Content -Raw -Encoding UTF8 -LiteralPath 'C:\\p\\x.txt')");
    }

    #[test]
    fn powershell_reads_utf8_prompts_at_literal_paths() {
        let path = r"C:\测试 [1]\O'Neil\输入.txt";
        assert_eq!(
            powershell::prompt_file_expression(path),
            r"(Get-Content -Raw -Encoding UTF8 -LiteralPath 'C:\测试 [1]\O''Neil\输入.txt')"
        );
    }

    #[test]
    fn powershell_quotes_with_doubled_single_quotes_and_calls_quoted_programs() {
        assert_eq!(powershell::quote("it's"), "'it''s'");
        assert_eq!(powershell::quote_if_needed("C:\\Tools\\claude.exe"), "C:\\Tools\\claude.exe");
        assert_eq!(powershell::quote_if_needed("@x"), "'@x'");
        let line = CommandLine {
            env: vec![("AGENT_CONFIG".into(), "{\"a\":1}".into())],
            words: vec![
                Word::Lit("claude".into()),
                Word::Lit("--prompt".into()),
                Word::PromptFile(PathBuf::from("C:\\p\\x.txt")),
            ],
        };
        assert_eq!(
            line.render(ShellKind::PowerShell),
            "$env:AGENT_CONFIG = '{\"a\":1}'; claude --prompt (Get-Content -Raw -Encoding UTF8 -LiteralPath 'C:\\p\\x.txt')"
        );
        let quoted_program = CommandLine { env: vec![], words: vec![Word::Lit("my agent".into())] };
        assert_eq!(quoted_program.render(ShellKind::PowerShell), "& 'my agent'");
    }

    #[test]
    fn cmd_quotes_with_double_quotes_and_drops_newlines() {
        assert_eq!(cmd::quote_if_needed("gpt-5"), "gpt-5");
        assert_eq!(cmd::quote_if_needed("say \"hi\"\nnow"), "\"say \\\"hi\\\" now\"");
        let line = CommandLine {
            env: vec![("K".into(), "v w".into())],
            words: vec![Word::Lit("codex".into()), Word::Quoted("fix it".into())],
        };
        assert_eq!(line.render(ShellKind::Cmd), "set \"K=v w\" && codex \"fix it\"");
    }

    #[test]
    fn shell_kinds_come_from_program_names_on_any_platform() {
        assert_eq!(ShellKind::from_program("/bin/zsh"), ShellKind::Posix);
        assert_eq!(ShellKind::from_program("-bash"), ShellKind::Posix);
        assert_eq!(ShellKind::from_program("C:\\Program Files\\PowerShell\\7\\pwsh.exe"), ShellKind::PowerShell);
        assert_eq!(ShellKind::from_program("powershell"), ShellKind::PowerShell);
        assert_eq!(ShellKind::from_program("C:\\Windows\\System32\\cmd.exe"), ShellKind::Cmd);
        assert_eq!(ShellKind::from_program("fish"), ShellKind::Posix);
    }
}
