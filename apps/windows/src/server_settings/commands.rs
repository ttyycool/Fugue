//! The registration list is owned by fugue-server. Only a user-initiated
//! check may start the command, and only on the server that owns the list.
use super::*;

pub const FEATURE: &str = "agent_commands.v1";
pub const AGENTS: [(&str, &str, &str); 5] = [
    ("claude", "Claude Code", "~/.claude-work"),
    ("codex", "Codex", "~/.codex-work"),
    ("traex", "TRAE", "~/.trae-work"),
    ("agy", "Antigravity", "~/.gemini-work"),
    ("cursor", "Cursor", "~/.cursor-work"),
];

pub fn name(id: &str) -> &str {
    AGENTS.iter().find(|a| a.0 == id).map_or(id, |a| a.1)
}

#[derive(Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Item {
    pub id: String,
    pub command: String,
    pub display_name: String,
    pub agent: String,
    pub name: Option<String>,
    pub config_dir: Option<String>,
    #[serde(default)]
    pub config_dir_read: bool,
}

#[derive(Default, Deserialize)]
pub struct Registry {
    pub commands: Vec<Item>,
    #[serde(default)]
    pub config_dir_checked: Vec<String>,
}

impl Registry {
    pub fn get(&self, id: &str) -> Option<&Item> {
        self.commands.iter().find(|item| item.id == id)
    }
}

#[derive(Clone, Default, Deserialize)]
pub struct Check {
    pub code: Option<String>,
    pub agent: Option<String>,
    pub config_dir: Option<String>,
    pub version: Option<String>,
    pub models: Option<u32>,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Finding {
    Works,
    Unknown,
    Missing,
    Failed,
    OtherAgent,
    OtherFolder,
    Unreadable,
}

impl Finding {
    pub fn label(self) -> &'static str {
        match self {
            Self::Works | Self::Unknown => "Works",
            Self::Missing => "Not found",
            Self::Failed => "Did not start",
            Self::OtherAgent => "Other agent",
            Self::OtherFolder => "Other folder",
            Self::Unreadable => "Folder unread",
        }
    }
}

// Expand the current user's home only for the local settings editor.
// No probes or filesystem reads are needed for a path comparison.
fn folder_key(raw: &str) -> String {
    let path = raw.trim().replace('\\', "/");
    let expanded = if path == "~" || path.starts_with("~/") {
        std::env::var("USERPROFILE")
            .map(|h| format!("{}{}", h.replace('\\', "/"), &path[1..]))
            .unwrap_or(path)
    } else {
        path
    };
    let mut parts = Vec::new();
    for part in expanded.split('/') {
        match part {
            "." | "" => {}
            ".." if parts
                .last()
                .is_some_and(|p: &&str| !p.ends_with(':') && *p != "..") =>
            {
                parts.pop();
            }
            _ => parts.push(part),
        }
    }
    let prefix = if expanded.starts_with("//") {
        "//"
    } else if expanded.starts_with('/') {
        "/"
    } else {
        ""
    };
    format!("{prefix}{}", parts.join("/")).to_lowercase()
}

impl Check {
    pub fn finding(&self, agent: &str, folder: &str) -> Finding {
        match self.code.as_deref() {
            Some("agent_command_missing") => return Finding::Missing,
            Some("agent_command_did_not_start") => return Finding::Failed,
            _ => {}
        }
        if !agent.is_empty() && self.agent.as_deref().is_some_and(|found| found != agent) {
            return Finding::OtherAgent;
        }
        if !folder.trim().is_empty() {
            if let Some(read) = &self.config_dir {
                if folder_key(read) != folder_key(folder) {
                    return Finding::OtherFolder;
                }
            } else if self.code.as_deref() == Some("agent_command_config_dir_unreadable") {
                return Finding::Unreadable;
            }
        }
        if self.agent.is_none() {
            Finding::Unknown
        } else {
            Finding::Works
        }
    }
}

#[derive(Default, Clone)]
pub struct Draft {
    pub original: Option<Item>,
    pub command: String,
    pub name: String,
    pub agent: String,
    pub folder: String,
    pub folder_read: bool,
    pub check: Option<Check>,
    pub problem: Option<String>,
}

impl Draft {
    pub fn edit(item: &Item) -> Self {
        Self {
            original: Some(item.clone()),
            command: item.command.clone(),
            name: item.name.clone().unwrap_or_default(),
            agent: item.agent.clone(),
            folder: item.config_dir.clone().unwrap_or_default(),
            folder_read: item.config_dir_read,
            ..Default::default()
        }
    }

    pub fn command_changed(&mut self) {
        self.check = None;
        if self.folder_read {
            self.folder.clear();
            self.folder_read = false;
        }
    }

    pub fn accept_check(&mut self, found: Check) {
        if self.folder.trim().is_empty() {
            if let Some(folder) = &found.config_dir {
                self.folder.clone_from(folder);
                self.folder_read = true;
            }
        }
        self.check = Some(found);
    }

    pub fn duplicate(&self, list: &Registry) -> bool {
        list.commands.iter().any(|i| {
            Some(&i.id) != self.original.as_ref().map(|x| &x.id) && i.command == self.command.trim()
        })
    }

    pub fn can_save(&self, list: &Registry) -> bool {
        !self.command.trim().is_empty()
            && AGENTS.iter().any(|a| a.0 == self.agent)
            && !self.duplicate(list)
            && self
                .original
                .as_ref()
                .is_none_or(|old| list.get(&old.id) == Some(old))
    }

    pub fn params(&self, check: bool) -> Value {
        let mut data = json!({"command":self.command.trim(),"agent":self.agent,"config_dir":self.folder.trim()});
        if !check {
            data["name"] = json!(self.name.trim());
            data["config_dir_read"] = json!(self.folder_read);
            if let Some(item) = &self.original {
                data["id"] = json!(item.id);
            }
        }
        data
    }
}

pub fn problem(message: &str, lang: Language) -> String {
    let key = match message.split(':').next().unwrap_or("").trim() {
        "agent_command_invalid" => {
            "Enter one command with its own arguments. Put anything longer in an alias or a script."
        }
        "agent_command_secret" => {
            "The command contains a key or password. Put it in a script and register that."
        }
        "agent_command_duplicate" => "This command is already registered.",
        "agent_command_config_dir_path" => {
            "Enter the config folder's full path, such as ~/.claude-work."
        }
        "agent_command_not_registered" => "The command is no longer registered.",
        "agent_command_did_not_start" => "The command ended before its agent had started.",
        _ => return message.to_string(),
    };
    lang.text(key).to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn check_is_unsaved_and_only_auto_filled_folders_follow_the_command() {
        let mut draft = Draft {
            command: " claude-work ".into(),
            ..Default::default()
        };
        assert_eq!(
            draft.params(true),
            json!({"command":"claude-work","agent":"","config_dir":""})
        );
        let found = Check {
            config_dir: Some("~/.demo".into()),
            ..Default::default()
        };
        draft.accept_check(found.clone());
        assert!(draft.folder_read);
        draft.command_changed();
        assert!(draft.check.is_none() && draft.folder.is_empty());
        draft.folder = "~/manual".into();
        draft.accept_check(found);
        draft.command_changed();
        assert_eq!(draft.folder, "~/manual");
        assert!(!draft.folder_read);
    }
    #[test]
    fn duplicate_stale_and_clear_are_separate() {
        let mut list:Registry=serde_json::from_value(json!({"commands":[{"id":"a","agent":"codex","command":"cx","display_name":"Work","name":"Work"}]})).unwrap();
        let mut draft = Draft::edit(&list.commands[0]);
        draft.name.clear();
        assert!(draft.can_save(&list));
        assert_eq!(
            draft.params(false),
            json!({"id":"a","agent":"codex","name":"","command":"cx","config_dir":"","config_dir_read":false})
        );
        assert!(!draft.params(true).as_object().unwrap().contains_key("id"));
        list.commands[0].command = "other".into();
        assert!(!draft.can_save(&list));
        draft.original = None;
        draft.command = " other  ".into();
        assert!(draft.duplicate(&list) && !draft.can_save(&list));
    }
    #[test]
    fn findings_compare_windows_paths_and_prioritize_start_failures() {
        let mut c = Check {
            agent: Some("codex".into()),
            config_dir: Some("D:/Work/demo".into()),
            ..Default::default()
        };
        assert_eq!(c.finding("codex", r"d:\Work\.\Demo\"), Finding::Works);
        assert_eq!(c.finding("codex", "d:/work"), Finding::OtherFolder);
        assert_eq!(c.finding("agy", "d:/work"), Finding::OtherAgent);
        c.code = Some("agent_command_missing".into());
        assert_eq!(c.finding("agy", "d:/work"), Finding::Missing);
        c.config_dir = None;
        c.code = Some("agent_command_config_dir_unreadable".into());
        assert_eq!(c.finding("codex", "~/demo"), Finding::Unreadable);
        assert_eq!(c.finding("codex", ""), Finding::Works);
    }
}
