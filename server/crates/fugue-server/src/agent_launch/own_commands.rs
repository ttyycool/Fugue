//! The commands users registered for their agents (feature `agent_commands.v1`): an alias,
//! function or script of their own (`claude-work --profile team`) that starts Claude Code, Codex
//! or another agent on an account, provider or settings of its own. One list per server, for every
//! client. Nothing is registered by itself, and nothing here runs a command.
//!
//! - `agent.commands.list` → `{commands: [...], config_dir_checked: [agent ids]}`
//! - `agent.commands.add {command, agent, name?, config_dir?, config_dir_read?}` →
//!   `{command: {...}}`
//! - `agent.commands.update {id, command?, agent?, name?, config_dir?, config_dir_read?}` →
//!   `{command: {...}}`: only what is given changes, an empty `name` or `config_dir` clears it
//! - `agent.commands.remove {id}` → `{ok}`
//!
//! A command: `{id, command, name, display_name, agent, agent_name, config_dir,
//! config_dir_read, config_dir_checked}`. `name` and `config_dir` are null when not filled in; `display_name` is the
//! command then. `config_dir_read`: a check filled the folder in, not the user (the client says
//! so with the folder; another folder is the user's). `config_dir_checked`: the folder is compared with the one the command really uses
//! (`own_command_probe`), which can be read for some agents and platforms only. The changes are
//! announced as `settings.changed {area: "agent_commands"}`.
//!
//! The log names a command by its id, never by what the user typed.

use super::agents::Agent;
use crate::state::ServerState;
use anyhow::{anyhow, Result};
use fugue_conversations::agent_command;
use fugue_conversations::own_command::OwnCommandError;
use fugue_conversations::private_file::write_private_file;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

pub const FEATURE: &str = "agent_commands.v1";
const FILE_NAME: &str = "agent-commands.json";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnCommand {
    pub id: String,
    /// Typed as it is, the agent's options after it.
    pub command: String,
    pub agent: Agent,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// As the user wrote it (`~/.claude-work`); [`OwnCommand::config_folder`] is the path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_dir: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub config_dir_read: bool,
}

impl OwnCommand {
    pub fn display_name(&self) -> &str {
        self.name.as_deref().unwrap_or(&self.command)
    }

    pub fn config_folder(&self) -> Option<PathBuf> {
        folder(self.config_dir.as_deref()?)
    }

    pub fn json(&self) -> Value {
        json!({
            "id": self.id,
            "command": self.command,
            "name": self.name,
            "display_name": self.display_name(),
            "agent": self.agent.id(),
            "agent_name": self.agent.display_name(),
            "config_dir": self.config_dir,
            "config_dir_read": self.config_dir_read,
            "config_dir_checked": super::claude_setup::folder_readable(self.agent),
        })
    }
}

pub(super) fn folder(raw: &str) -> Option<PathBuf> {
    crate::fs_rpc::expand_path(raw, super::locate::home_dir().as_deref()).ok()
}

#[derive(Default, Serialize, Deserialize)]
struct Saved {
    commands: Vec<OwnCommand>,
}

pub struct OwnCommands {
    path: PathBuf,
    list: Mutex<Vec<OwnCommand>>,
    revision: AtomicU64,
}

impl OwnCommands {
    pub fn open(state_dir: &Path) -> Self {
        let path = state_dir.join(FILE_NAME);
        let list = match std::fs::read(&path).map(|bytes| serde_json::from_slice::<Saved>(&bytes)) {
            Ok(Ok(saved)) => saved.commands,
            Ok(Err(err)) => {
                // Kept aside, not overwritten by the next change.
                let aside = state_dir.join(format!("{FILE_NAME}.unreadable-{}", chrono::Utc::now().timestamp_millis()));
                tracing::warn!(file = %path.display(), error = %err, aside = %aside.display(), "agent commands file unreadable; starting empty");
                let _ = std::fs::rename(&path, &aside);
                Vec::new()
            }
            Err(_) => Vec::new(),
        };
        Self { path, list: Mutex::new(list), revision: AtomicU64::new(0) }
    }

    pub fn all(&self) -> Vec<OwnCommand> {
        self.list.lock().clone()
    }

    /// Counts the changes of the list.
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Relaxed)
    }

    pub fn get(&self, id: &str) -> Option<OwnCommand> {
        self.list.lock().iter().find(|c| c.id == id).cloned()
    }

    /// Checks and saves `command`: a new one, or in place of the one with its id.
    fn put(&self, command: OwnCommand) -> Result<OwnCommand> {
        let mut list = self.list.lock();
        if list.iter().any(|c| c.id != command.id && c.command == command.command) {
            return Err(OwnCommandError::Duplicate.into());
        }
        let mut next = list.clone();
        match next.iter_mut().find(|c| c.id == command.id) {
            Some(old) => *old = command.clone(),
            None => next.push(command.clone()),
        }
        self.save(&next)?;
        *list = next;
        tracing::info!(id = %command.id, agent = command.agent.id(), "saved an agent command");
        Ok(command)
    }

    fn remove(&self, id: &str) -> Result<()> {
        let mut list = self.list.lock();
        let next: Vec<OwnCommand> = list.iter().filter(|c| c.id != id).cloned().collect();
        if next.len() == list.len() {
            return Err(OwnCommandError::NotRegistered.into());
        }
        self.save(&next)?;
        *list = next;
        tracing::info!(%id, "removed an agent command");
        Ok(())
    }

    fn save(&self, list: &[OwnCommand]) -> Result<()> {
        let saved = Saved { commands: list.to_vec() };
        write_private_file(&self.path, &serde_json::to_vec_pretty(&saved)?)?;
        self.revision.fetch_add(1, Ordering::Relaxed);
        Ok(())
    }
}

/// What the user filled in, over `old` when it is an edit.
pub(super) fn from_form(params: &Value, old: Option<OwnCommand>) -> Result<OwnCommand> {
    let text = |key: &str| match params.get(key) {
        None => Ok(None),
        Some(Value::Null) => Ok(Some(String::new())),
        Some(Value::String(s)) => Ok(Some(s.trim().to_string())),
        Some(_) => Err(anyhow!("{key} must be a string")),
    };
    let optional = |given: Option<String>, old: Option<String>| given.map_or(old, |v| (!v.is_empty()).then_some(v));
    let old = old.as_ref();
    let command = text("command")?.or_else(|| old.map(|o| o.command.clone())).unwrap_or_default();
    let command = agent_command::normalized(&command)
        .map_err(OwnCommandError::Invalid)?
        .ok_or(OwnCommandError::Invalid(agent_command::AgentCommandError::NoCommand))?;
    if holds_a_secret(&command) {
        return Err(OwnCommandError::Secret.into());
    }
    let agent = match text("agent")? {
        Some(raw) => Agent::parse(&raw).ok_or_else(|| anyhow!("unknown agent: {raw}"))?,
        None => old.map(|o| o.agent).ok_or_else(|| anyhow!("agent required"))?,
    };
    let config_dir = optional(text("config_dir")?, old.and_then(|o| o.config_dir.clone()));
    if config_dir.as_deref().is_some_and(|dir| !is_full_path(dir)) {
        return Err(OwnCommandError::ConfigDirPath.into());
    }
    // The command itself is no name of its own: a changed command would keep the old one.
    let name = optional(text("name")?, old.and_then(|o| o.name.clone())).filter(|name| *name != command);
    let read = params.get("config_dir_read").and_then(Value::as_bool);
    let config_dir_read = config_dir.is_some()
        && read.unwrap_or_else(|| old.is_some_and(|o| o.config_dir_read && o.config_dir == config_dir));
    let id = old.map_or_else(|| format!("cmd_{}", uuid::Uuid::new_v4().simple()), |o| o.id.clone());
    Ok(OwnCommand { id, command, agent, name, config_dir, config_dir_read })
}

fn is_full_path(dir: &str) -> bool {
    let from_home = dir == "~" || dir.starts_with("~/") || (cfg!(windows) && dir.starts_with("~\\"));
    (from_home || Path::new(dir).is_absolute()) && !dir.chars().any(char::is_control) && folder(dir).is_some()
}

/// Whether a key or password is written out in `command` (`ANTHROPIC_API_KEY=sk-… claude`,
/// `--api-key …`): the list is no place for one. A variable's name (`$TEAM_KEY`) is none.
fn holds_a_secret(command: &str) -> bool {
    let names_one = |name: &str| {
        let name = name.trim_start_matches('-').to_lowercase().replace('_', "-");
        ["api-key", "apikey", "access-key", "secret-key", "secret", "password", "passwd", "token", "credential", "credentials"]
            .iter()
            .any(|s| name == *s || name.ends_with(&format!("-{s}")))
    };
    let is_value = |value: &str| {
        let value = value.trim_matches(['"', '\'']);
        !value.is_empty() && !value.starts_with(['$', '-', '~', '/'])
    };
    let words: Vec<&str> = agent_command::words(command).unwrap_or_default().into_iter().filter(|w| !w.is_empty()).collect();
    words.iter().enumerate().any(|(i, word)| match word.split_once('=') {
        Some((name, value)) => names_one(name) && is_value(value),
        None => word.starts_with("--") && names_one(word) && words.get(i + 1).is_some_and(|next| is_value(next)),
    })
}

impl ServerState {
    pub fn own_commands(&self) -> &OwnCommands {
        self.own_commands.get_or_init(|| OwnCommands::open(&self.state_dir))
    }
}

/// Answers `agent.commands.*`; None for any other method.
pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> Option<Result<Value>> {
    let commands = state.own_commands();
    Some(match method {
        "agent.commands.list" => Ok(json!({
            "commands": commands.all().iter().map(OwnCommand::json).collect::<Vec<_>>(),
            "config_dir_checked": Agent::ALL.into_iter().filter(|a| super::claude_setup::folder_readable(*a)).map(Agent::id).collect::<Vec<_>>(),
        })),
        "agent.commands.add" => from_form(params, None).and_then(|c| commands.put(c)).map(|c| json!({ "command": c.json() })),
        "agent.commands.update" => registered(state, params)
            .and_then(|old| from_form(params, Some(old)))
            .and_then(|c| commands.put(c))
            .map(|c| json!({ "command": c.json() })),
        "agent.commands.remove" => registered(state, params).and_then(|c| commands.remove(&c.id)).map(|()| json!({ "ok": true })),
        _ => return None,
    })
}

/// The command `params.id` names.
pub(super) fn registered(state: &ServerState, params: &Value) -> Result<OwnCommand> {
    let id = params.get("id").and_then(Value::as_str).ok_or_else(|| anyhow!("id required"))?;
    state.own_commands().get(id).ok_or_else(|| OwnCommandError::NotRegistered.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn form(params: Value) -> Result<OwnCommand> {
        from_form(&params, None)
    }

    fn code(result: Result<OwnCommand>) -> String {
        result.unwrap_err().to_string().split(':').next().unwrap().to_string()
    }

    #[test]
    fn a_form_is_saved_as_it_was_filled_in() {
        let full = form(json!({ "command": " claude-work --profile team ", "agent": "claude", "name": "Team", "config_dir": "~/.claude-work" })).unwrap();
        assert_eq!((full.command.as_str(), full.display_name(), full.agent), ("claude-work --profile team", "Team", Agent::Claude));
        assert_eq!(full.config_folder(), folder("~/.claude-work/"));
        let least = form(json!({ "command": "codex-lab", "agent": "codex", "name": "", "config_dir": null })).unwrap();
        assert_eq!((least.display_name(), &least.name, &least.config_dir), ("codex-lab", &None, &None));

        // An edit changes what it names; an empty field clears it.
        let renamed = from_form(&json!({ "command": "claude-team" }), Some(full.clone())).unwrap();
        assert_eq!((renamed.id == full.id, renamed.name.as_deref(), renamed.config_dir.as_deref()), (true, Some("Team"), Some("~/.claude-work")));
        let cleared = from_form(&json!({ "name": "", "config_dir": "" }), Some(full.clone())).unwrap();
        assert_eq!((cleared.name, cleared.config_dir, cleared.command), (None, None, full.command));
        // A folder read by a check stays one until another is given.
        let read = from_form(&json!({ "config_dir": "~/.claude-work", "config_dir_read": true }), Some(least.clone())).unwrap();
        assert!(read.config_dir_read && !full.config_dir_read);
        assert!(from_form(&json!({ "name": "Lab" }), Some(read.clone())).unwrap().config_dir_read);
        assert!(!from_form(&json!({ "config_dir": "~/.other" }), Some(read.clone())).unwrap().config_dir_read);
        assert!(!from_form(&json!({ "config_dir": "" }), Some(read)).unwrap().config_dir_read);
        // The command shown as its name is no name of its own.
        assert_eq!(form(json!({ "command": "codex-lab", "agent": "codex", "name": "codex-lab" })).unwrap().name, None);
    }

    #[test]
    fn what_cannot_be_registered_is_refused_with_its_code() {
        for (params, expected) in [
            (json!({ "command": "", "agent": "claude" }), "agent_command_invalid"),
            (json!({ "command": "claude-work; true", "agent": "claude" }), "agent_command_invalid"),
            (json!({ "command": "ANTHROPIC_API_KEY=sk-abc claude", "agent": "claude" }), "agent_command_secret"),
            (json!({ "command": "claude-work --auth-token 'abc'", "agent": "claude" }), "agent_command_secret"),
            (json!({ "command": "claude-work", "agent": "claude", "config_dir": ".claude-work" }), "agent_command_config_dir_path"),
        ] {
            assert_eq!(code(form(params.clone())), expected, "{params}");
        }
        assert!(form(json!({ "command": "claude-work" })).unwrap_err().to_string().contains("agent required"));
        for command in [
            "ANTHROPIC_API_KEY=$TEAM_KEY claude",
            "ANTHROPIC_API_KEY=\"$TEAM_KEY\" claude",
            "MAX_THINKING_TOKENS=1000 claude",
            "claude-work --token-file ~/.team",
            "claude-work --token",
            "CLAUDE_CONFIG_DIR=~/.claude-work claude",
        ] {
            assert!(form(json!({ "command": command, "agent": "claude" })).is_ok(), "{command}");
        }
    }

    #[test]
    fn the_list_is_kept_for_the_next_server_and_an_unreadable_file_is_put_aside() {
        let dir = std::env::temp_dir().join(format!("fugue-commands-{}", uuid::Uuid::new_v4().simple()));
        let commands = OwnCommands::open(&dir);
        let one = commands.put(form(json!({ "command": "claude-work", "agent": "claude" })).unwrap()).unwrap();
        let two = commands.put(form(json!({ "command": "codex-lab", "agent": "codex" })).unwrap()).unwrap();
        let again = commands.put(form(json!({ "command": "codex-lab", "agent": "claude" })).unwrap());
        assert_eq!(code(again), "agent_command_duplicate");
        commands.put(from_form(&json!({ "name": "Lab" }), Some(two.clone())).unwrap()).unwrap();
        commands.remove(&one.id).unwrap();
        assert!(commands.remove(&one.id).is_err());
        let next = OwnCommands::open(&dir);
        assert_eq!(next.all(), vec![OwnCommand { name: Some("Lab".into()), ..two }]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(dir.join(FILE_NAME)).unwrap().permissions().mode() & 0o777, 0o600);
        }
        std::fs::write(dir.join(FILE_NAME), "{").unwrap();
        assert!(OwnCommands::open(&dir).all().is_empty());
        assert!(std::fs::read_dir(&dir).unwrap().flatten().any(|e| e.file_name().to_string_lossy().contains("unreadable")));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
