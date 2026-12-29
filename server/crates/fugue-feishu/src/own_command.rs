//! What can be wrong with a command the user registered for an agent (`agent.commands.*`,
//! fugue-server's `agent_launch::own_commands`). Shared with the bridge, which tells a group why
//! its message was not delivered.
//!
//! A request's error is `<code>: <text>`, with the code and [`OwnCommandError::details`] in the
//! answer's `error_data`: clients word it by those, the text is for people.

use crate::i18n::l;
use crate::lf;
use crate::schedule::agent_command::AgentCommandError;
use fugue_protocol::AgentCommandDetails;
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OwnCommandError {
    // Refused when it is saved.
    Invalid(AgentCommandError),
    /// It holds a key or password itself.
    Secret,
    Duplicate,
    /// The config folder is no full path.
    ConfigDirPath,

    // Not started, and nothing in its place.
    /// No command is registered under this id (any more).
    NotRegistered,
    /// The shell knows no such command.
    Missing { word: String },
    /// It ended, or took too long, before its agent was there.
    DidNotStart,
    /// It starts another agent than the one it is registered for.
    OtherAgent { registered: String, found: String },
    /// Its agent keeps its account and conversations in another folder than the registered one.
    ConfigDir { registered: String, found: String },
    /// Which folder it uses cannot be told.
    ConfigDirUnreadable,
}

impl OwnCommandError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::Invalid(_) => "agent_command_invalid",
            Self::Secret => "agent_command_secret",
            Self::Duplicate => "agent_command_duplicate",
            Self::ConfigDirPath => "agent_command_config_dir_path",
            Self::NotRegistered => "agent_command_not_registered",
            Self::Missing { .. } => "agent_command_missing",
            Self::DidNotStart => "agent_command_did_not_start",
            Self::OtherAgent { .. } => "agent_command_other_agent",
            Self::ConfigDir { .. } => "agent_command_config_dir",
            Self::ConfigDirUnreadable => "agent_command_config_dir_unreadable",
        }
    }

    pub fn details(&self) -> AgentCommandDetails {
        match self {
            Self::Missing { word } => AgentCommandDetails { word: Some(word.clone()), ..Default::default() },
            Self::OtherAgent { registered, found } | Self::ConfigDir { registered, found } => {
                AgentCommandDetails { registered: Some(registered.clone()), found: Some(found.clone()), ..Default::default() }
            }
            _ => AgentCommandDetails::default(),
        }
    }

    pub fn text(&self) -> String {
        match self {
            Self::Invalid(error) => error.to_string(),
            Self::Secret => l("The command contains a key or password. Put it in a script or in your shell's profile and register the script instead."),
            Self::Duplicate => l("This command is already registered."),
            Self::ConfigDirPath => l("The config folder must be a full path, such as ~/.claude-work."),
            Self::NotRegistered => l("This command is no longer registered."),
            Self::Missing { word } => {
                lf!("Command not found: %@. It may have been renamed or deleted. Change it in Settings, then try again.", word)
            }
            Self::DidNotStart => l("The command ended, or took too long, before its agent had started. Try it in a terminal, then try again."),
            Self::OtherAgent { registered, found } => {
                lf!("The command is registered for %@, but it starts %@. Check it in Settings, then try again.", registered, found)
            }
            Self::ConfigDir { registered, found } => {
                lf!("The config folder is not the registered one: %@ is registered, but the command uses %@. Check the command, or change the folder in Settings, then try again.", registered, found)
            }
            Self::ConfigDirUnreadable => {
                l("Fugue could not tell which config folder the command uses, so it was not started. Check the command in Settings. Without a config folder there, it starts unchecked.")
            }
        }
    }
}

impl fmt::Display for OwnCommandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code(), self.text())
    }
}

impl std::error::Error for OwnCommandError {}
