//! A task's own command for its agent (`fugue feishu schedule add --agent-command`): what is
//! typed instead of the agent's usual name (`claude`), such as `claude-work` or
//! `claude-work --profile team`. The launch adds its options and the prompt after it.
//!
//! It is typed as it is into the user's own shell, unquoted, so that their aliases, functions and
//! PATH apply. What cannot be one command that takes further arguments is refused here.

use crate::i18n::l;
use std::fmt;

/// A line typed into a terminal is cut at 1024 bytes on macOS, and the options follow.
pub const MAX_AGENT_COMMAND_BYTES: usize = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgentCommandError {
    ControlCharacters,
    TooLong,
    /// `a; b`, `a | b`, `a &`, `a > f`, `$(a)`, `a # b`: the agent's options would go elsewhere.
    NotOneCommand,
    UnclosedQuote,
    /// `$'…'`, which ends elsewhere than a plain quote.
    DollarQuote,
    /// It starts with an option, or only sets variables.
    NoCommand,
}

impl fmt::Display for AgentCommandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&match self {
            Self::ControlCharacters => l("The agent command must be a single line without control characters."),
            Self::TooLong => crate::lf!("The agent command must be at most %d bytes.", MAX_AGENT_COMMAND_BYTES as i64),
            Self::NotOneCommand => {
                l("The agent command must be one command with its own arguments, because the agent's options are added after it. Put anything more (;, |, &, redirections, $(…), #) in an alias or a script.")
            }
            Self::UnclosedQuote => l("The agent command has an unclosed quote or a trailing backslash."),
            Self::DollarQuote => {
                l("The agent command cannot use $'…' quotes. Use plain quotes, or put it in an alias or a script.")
            }
            Self::NoCommand => l("The agent command must start with the name of a command."),
        })
    }
}

impl std::error::Error for AgentCommandError {}

/// `raw` trimmed; None when nothing is left (no command of its own).
pub fn normalized(raw: &str) -> Result<Option<String>, AgentCommandError> {
    let command = raw.trim();
    if command.is_empty() {
        return Ok(None);
    }
    command_word(command).map(|_| Some(command.to_string()))
}

/// The word of `command` that names what it runs, as it is typed (`claude-work`, `~/bin/tool`,
/// `"/Applications/My Tools/tool"`): the first after the variables it sets.
pub fn command_word(command: &str) -> Result<&str, AgentCommandError> {
    match words(command)?.into_iter().find(|w| is_command_word(w)) {
        Some(word) if !word.starts_with('-') => Ok(word),
        _ => Err(AgentCommandError::NoCommand),
    }
}

/// The words of `command` as they are typed, their quotes kept.
pub fn words(command: &str) -> Result<Vec<&str>, AgentCommandError> {
    if command.chars().any(char::is_control) {
        return Err(AgentCommandError::ControlCharacters);
    }
    if command.len() > MAX_AGENT_COMMAND_BYTES {
        return Err(AgentCommandError::TooLong);
    }
    let mut quote: Option<char> = None;
    let mut chars = command.char_indices();
    let mut previous = ' ';
    let mut words = Vec::new();
    let mut word_start = 0;
    while let Some((at, c)) = chars.next() {
        match (quote, c) {
            (Some('\''), '\'') | (Some('"'), '"') => quote = None,
            (Some('\''), _) => {}
            (_, '\\') => {
                if chars.next().is_none() {
                    return Err(AgentCommandError::UnclosedQuote);
                }
            }
            (_, '`') => return Err(AgentCommandError::NotOneCommand),
            (Some(_), '(') if previous == '$' => return Err(AgentCommandError::NotOneCommand),
            (Some(_), _) => {}
            (None, '\'') if previous == '$' => return Err(AgentCommandError::DollarQuote),
            (None, '\'' | '"') => quote = Some(c),
            (None, ';' | '&' | '|' | '<' | '>' | '(' | ')') => return Err(AgentCommandError::NotOneCommand),
            (None, '#') if previous == ' ' => return Err(AgentCommandError::NotOneCommand),
            (None, ' ') => {
                words.push(&command[word_start..at]);
                word_start = at + 1;
            }
            (None, _) => {}
        }
        previous = c;
    }
    if quote.is_some() {
        return Err(AgentCommandError::UnclosedQuote);
    }
    words.push(&command[word_start..]);
    Ok(words)
}

/// Whether a word before which only variables were set is the command: not one more
/// `NAME=value`, nor the nothing between two spaces.
fn is_command_word(word: &str) -> bool {
    let sets_a_variable = word.split_once('=').is_some_and(|(name, _)| {
        !name.is_empty() && !name.starts_with(|c: char| c.is_ascii_digit()) && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
    });
    !word.is_empty() && !sets_a_variable
}

#[cfg(test)]
mod tests {
    use super::AgentCommandError::*;
    use super::*;

    #[test]
    fn one_command_with_its_own_arguments_is_taken_as_it_is() {
        for command in [
            "claude-work",
            "claude-work --profile team",
            "~/bin/claude-work",
            "$HOME/bin/claude-work --settings '{\"a\":1}'",
            "CLAUDE_CONFIG_DIR=~/.claude-work claude",
            "env -u HTTP_PROXY claude-work",
            "\"/Applications/My Tools/claude-work\" --note 'a; b | c & d'",
            r"/opt/my\ tools/claude-work",
            r"C:\Tools\claude-work.exe",
            "claude-work --tag a#b",
            // A variable's value with spaces, quotes and options in it is still the variable's.
            "NODE_OPTIONS=\"--max-old-space-size=4096 --no-warnings\" claude-work",
            "CLAUDE_CONFIG_DIR='/tmp/a b - c' claude-work --profile team",
            r"NOTE=a\ -b OTHER=1 claude-work",
            "claude-work --note \"costs $5\" --other 'it is $'",
        ] {
            assert_eq!(normalized(command), Ok(Some(command.to_string())), "{command}");
        }
        assert_eq!(normalized("  claude-work \n"), Ok(Some("claude-work".into())));
        assert_eq!(normalized(""), Ok(None));
        assert_eq!(normalized("  \n "), Ok(None));
    }

    #[test]
    fn the_word_that_names_the_command_is_found() {
        for (command, word) in [
            ("claude-work", "claude-work"),
            ("claude-work --profile team", "claude-work"),
            ("CLAUDE_CONFIG_DIR='/tmp/a b - c' claude-work --profile team", "claude-work"),
            ("env -u HTTP_PROXY claude-work", "env"),
            ("\"/Applications/My Tools/claude-work\" -x", "\"/Applications/My Tools/claude-work\""),
            (r"~/my\ tools/claude-work -x", r"~/my\ tools/claude-work"),
        ] {
            assert_eq!(command_word(command), Ok(word), "{command}");
        }
        assert_eq!(command_word("A=1"), Err(NoCommand));
        assert_eq!(words("A='b c'  claude-work -x"), Ok(vec!["A='b c'", "", "claude-work", "-x"]));
    }

    #[test]
    fn what_cannot_take_the_agents_options_is_refused() {
        for (command, error) in [
            ("claude-work\nrm x", ControlCharacters),
            ("claude-work\u{3}", ControlCharacters),
            ("claude\twork", ControlCharacters),
            ("cd /tmp && claude-work", NotOneCommand),
            ("claude-work; true", NotOneCommand),
            ("claude-work | tee log", NotOneCommand),
            ("claude-work &", NotOneCommand),
            ("claude-work > log", NotOneCommand),
            ("$(which claude-work)", NotOneCommand),
            ("\"$(which claude-work)\"", NotOneCommand),
            ("`which claude-work`", NotOneCommand),
            ("claude-work # mine", NotOneCommand),
            ("claude-work 'a", UnclosedQuote),
            ("claude-work \"a", UnclosedQuote),
            (r"claude-work \", UnclosedQuote),
            ("--model x", NoCommand),
            ("A=1", NoCommand),
            ("A=\"a b\"", NoCommand),
            (r"A=a\ b", NoCommand),
            ("A='a b' B=2", NoCommand),
            ("A=\"a b\" --model x", NoCommand),
            // `$'…'` ends elsewhere than a plain quote: what follows would run on its own.
            (r"claude-work $'\''; echo second #'", DollarQuote),
            (r"claude-work $'\''$(id)#'", DollarQuote),
            (r"claude-work --note $'it\'s'", DollarQuote),
        ] {
            assert_eq!(normalized(command), Err(error), "{command:?}");
        }
        assert_eq!(normalized(&"a".repeat(MAX_AGENT_COMMAND_BYTES + 1)), Err(TooLong));
        assert!(normalized(&"a".repeat(MAX_AGENT_COMMAND_BYTES)).is_ok());
    }
}
