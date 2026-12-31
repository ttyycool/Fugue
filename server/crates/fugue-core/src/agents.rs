//! The coding agents the server can start, and what each one is: its names, the executable it
//! runs as, the permission modes it offers and where it keeps its skills and hooks.
//!
//! Ported from the Swift sources the clients used before (`CodingAgent`/`CodingAgentDescriptor`/
//! `AgentIntegrationSpec` in `apps/macos/Sources/FugueCodingAgents/CodingAgentAdapters.swift`, Deck's
//! `DeckAgentPreset` and `DeckPermissionModes.swift`). Keep the two in step until the clients
//! stop carrying their own copies.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Agent {
    Claude,
    Codex,
    Traex,
    Agy,
    Cursor,
}

impl Agent {
    /// Every agent, in the order clients list them (`CodingAgent.allCases`).
    ///
    /// "Grok Build" is not one of its own: it is the name Cursor's CLI (`cursor-agent`, `agent`)
    /// gives itself, so it parses as Cursor. A program literally named `grok` is not started here.
    pub const ALL: [Agent; 5] = [
        Agent::Claude,
        Agent::Codex,
        Agent::Traex,
        Agent::Agy,
        Agent::Cursor,
    ];

    /// The agents Fugue installs a skill and hooks for (`CodingAgent.allCases`).
    pub const INTEGRATED: [Agent; 5] = [
        Agent::Claude,
        Agent::Codex,
        Agent::Traex,
        Agent::Agy,
        Agent::Cursor,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
            Agent::Traex => "traex",
            Agent::Agy => "agy",
            Agent::Cursor => "cursor",
        }
    }

    /// `CodingAgent.parse`, plus Deck's names (`antigravity`, `trae`) and `grok build`, the name
    /// Cursor's CLI gives itself.
    pub fn parse(raw: &str) -> Option<Agent> {
        let cleaned = raw.trim().to_lowercase();
        Some(match cleaned.as_str() {
            "claude" | "claude-code" | "claudecode" | "claude code" => Agent::Claude,
            "codex" | "openai-codex" => Agent::Codex,
            "traex" | "trae" | "trae-cli" | "trae-agent" | "trae cli" | "trae (traex)" => Agent::Traex,
            "agy" | "antigravity" | "antigravity (agy)" => Agent::Agy,
            "cursor" | "cursor-agent" | "cursor agent" | "cursor (cursor-agent)" | "grok build" | "grok-build" => Agent::Cursor,
            _ => return None,
        })
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Agent::Claude => "Claude Code",
            Agent::Codex => "Codex",
            Agent::Traex => "TRAE",
            Agent::Agy => "Antigravity",
            Agent::Cursor => "Cursor",
        }
    }

    /// `CodingAgentDescriptor.launcherOptionLabel` (the Feishu launcher's picker).
    pub fn option_label(self) -> &'static str {
        match self {
            Agent::Claude => "Claude Code",
            Agent::Codex => "Codex",
            Agent::Traex => "TRAE (traex)",
            Agent::Agy => "Antigravity (agy)",
            Agent::Cursor => "Cursor (cursor-agent)",
        }
    }

    /// The command a launch types (`integration.executables[0]`); see [`Agent::launch_executable_in`]
    /// for Cursor's `agent`.
    pub fn launch_executable(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
            Agent::Traex => "traex",
            Agent::Agy => "agy",
            Agent::Cursor => "cursor-agent",
        }
    }

    /// The command a launch types on a machine where `installed` says which of the agent's names
    /// are there: Cursor's `cursor-agent`, else the `agent` its newer installs link, else
    /// `cursor-agent` still. The other agents always type [`Agent::launch_executable`].
    pub fn launch_executable_in(self, installed: impl Fn(&str) -> bool) -> &'static str {
        match self {
            Agent::Cursor => self
                .executables()
                .iter()
                .copied()
                .find(|name| installed(name))
                .unwrap_or_else(|| self.launch_executable()),
            _ => self.launch_executable(),
        }
    }

    /// Every name the agent's CLI is installed under (`AgentIntegrationSpec.executables`).
    pub fn executables(self) -> &'static [&'static str] {
        match self {
            Agent::Claude => &["claude"],
            Agent::Codex => &["codex"],
            Agent::Traex => &["traex", "trae-cli", "trae-agent"],
            Agent::Agy => &["agy"],
            Agent::Cursor => &["cursor-agent", "agent"],
        }
    }

    /// Reopening a conversation by id (`CodingAgent.resumeCommand`).
    pub fn supports_resume(self) -> bool {
        matches!(
            self,
            Agent::Claude | Agent::Codex | Agent::Traex | Agent::Agy | Agent::Cursor
        )
    }

    /// The arguments that reopen conversation `id`, as `agent_launch::command::build` gives them.
    pub fn resume_words(self, id: &str) -> String {
        match self {
            Agent::Codex | Agent::Traex => format!("resume {id}"),
            Agent::Agy => format!("--conversation {id}"),
            Agent::Claude | Agent::Cursor => format!("--resume {id}"),
        }
    }

    /// A first task on the command line.
    pub fn supports_prompt(self) -> bool {
        true
    }

    /// `fastMode` in the Feishu launcher.
    pub fn supports_fast_mode(self) -> bool {
        matches!(self, Agent::Claude | Agent::Codex | Agent::Traex)
    }

    /// A model can be picked at launch.
    pub fn supports_model(self) -> bool {
        true
    }

    /// The flags that start the agent without asking before each tool call ("YOLO"):
    /// `CodingAgent.permissionBypassArguments`.
    pub fn bypass_args(self) -> Option<&'static [&'static str]> {
        match self {
            Agent::Claude | Agent::Agy => Some(&["--dangerously-skip-permissions"]),
            Agent::Codex => Some(&["--dangerously-bypass-approvals-and-sandbox"]),
            Agent::Traex => Some(&["--permission-mode", "bypass_permissions"]),
            Agent::Cursor => Some(&["--yolo"]),
        }
    }

    /// The permission modes a launch can start the agent in. `default` adds nothing (the
    /// Terminal and the Feishu launcher start agents that way). Claude Code also has the modes
    /// Deck offers (`DeckClaudePermissionMode`): every one keeps Bypass in its Shift+Tab cycle.
    pub fn permission_modes(self) -> Vec<PermissionMode> {
        let mut modes = vec![PermissionMode {
            id: "default",
            label: "Default",
            description: "The agent's own approval settings",
            args: Vec::new(),
        }];
        match self {
            Agent::Claude => {
                modes.push(PermissionMode {
                    id: "bypass",
                    label: "Bypass",
                    description: "跳过所有审批，直接执行命令和修改文件",
                    args: vec!["--dangerously-skip-permissions"],
                });
                for (id, label, description) in [
                    ("auto", "Auto", "安全的操作自动通过，有风险的才问"),
                    ("acceptEdits", "Accept Edits", "自动接受文件修改，命令仍需确认"),
                    ("plan", "Plan", "只调研和规划，不改动文件"),
                    ("manual", "Manual", "每个工具调用都要你确认"),
                ] {
                    modes.push(PermissionMode {
                        id,
                        label,
                        description,
                        args: vec!["--allow-dangerously-skip-permissions", "--permission-mode", id],
                    });
                }
            }
            other => {
                if let Some(args) = other.bypass_args() {
                    modes.push(PermissionMode {
                        id: "bypass",
                        label: "Bypass",
                        description: "Skips every approval",
                        args: args.to_vec(),
                    });
                }
            }
        }
        modes
    }

    /// The permission mode `raw` names. `bypassPermissions` (Deck's id for Claude's Bypass) and
    /// `skip_permissions`/`yolo` mean `bypass`.
    pub fn permission_mode(self, raw: &str) -> Option<PermissionMode> {
        let id = match raw.trim() {
            "" => "default",
            "bypassPermissions" | "bypass_permissions" | "skip_permissions" | "yolo" => "bypass",
            other => other,
        };
        self.permission_modes().into_iter().find(|m| m.id == id)
    }

    /// Whether `args` already hold one of this agent's bypass flags
    /// (`CodingAgent.containsPermissionBypassArgument`).
    pub fn contains_bypass_argument(self, args: &[String]) -> bool {
        let has = |flag: &str, value: Option<&str>| -> bool {
            args.iter().enumerate().any(|(i, token)| match value {
                Some(v) => {
                    token == &format!("{flag}={v}")
                        || (token == flag && args.get(i + 1).map(String::as_str) == Some(v))
                }
                None => token == flag,
            })
        };
        match self {
            Agent::Claude => {
                has("--dangerously-skip-permissions", None)
                    || has("--permission-mode", Some("bypassPermissions"))
            }
            Agent::Agy => has("--dangerously-skip-permissions", None),
            Agent::Codex => has("--dangerously-bypass-approvals-and-sandbox", None) || has("--yolo", None),
            Agent::Traex => {
                has("--permission-mode", Some("bypass_permissions"))
                    || has("--dangerously-bypass-approvals-and-sandbox", None)
                    || has("-y", None)
            }
            Agent::Cursor => has("--yolo", None) || has("--force", None) || has("-f", None),
        }
    }

    /// Where the agent keeps its skills and hooks.
    pub fn integration(self) -> Option<IntegrationSpec> {
        let spec = match self {
            Agent::Claude => IntegrationSpec {
                skill: Scoped::both(".claude/skills/fugue"),
                hook_file: Scoped::new(Some(".claude/settings.json"), Some(".claude/settings.local.json")),
                detection_paths: Scoped::both(&[".claude"]),
                hook_layout: HookLayout::MatcherGroups,
                session_start_event: "SessionStart",
                stop_event: Some("Stop"),
            },
            Agent::Codex => IntegrationSpec {
                skill: Scoped::both(".agents/skills/fugue"),
                // Codex only trusts account-level hooks.
                hook_file: Scoped::new(Some(".codex/hooks.json"), None),
                detection_paths: Scoped::both(&[".codex"]),
                hook_layout: HookLayout::MatcherGroups,
                session_start_event: "SessionStart",
                stop_event: Some("Stop"),
            },
            Agent::Traex => IntegrationSpec {
                skill: Scoped::both(".agents/skills/fugue"),
                hook_file: Scoped::both(Some(".trae/cli/hooks.json")),
                detection_paths: Scoped::both(&[".trae/cli", ".trae"]),
                hook_layout: HookLayout::MatcherGroups,
                session_start_event: "SessionStart",
                stop_event: None,
            },
            Agent::Agy => IntegrationSpec {
                skill: Scoped::new(".gemini/config/skills/fugue", ".agents/skills/fugue"),
                hook_file: Scoped::new(Some(".gemini/config/hooks.json"), Some(".agents/hooks.json")),
                detection_paths: Scoped::new(&[".gemini/antigravity-cli", ".gemini/config"], &[".agents"]),
                hook_layout: HookLayout::NamedGroups,
                session_start_event: "SessionStart",
                stop_event: Some("Stop"),
            },
            Agent::Cursor => IntegrationSpec {
                // Cursor reads `~/.agents/skills` and `.agents/skills` as well as its own folders.
                skill: Scoped::both(".agents/skills/fugue"),
                hook_file: Scoped::both(Some(".cursor/hooks.json")),
                detection_paths: Scoped::both(&[".cursor"]),
                hook_layout: HookLayout::Flat,
                session_start_event: "sessionStart",
                stop_event: Some("stop"),
            },
        };
        Some(spec)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PermissionMode {
    pub id: &'static str,
    pub label: &'static str,
    pub description: &'static str,
    pub args: Vec<&'static str>,
}

/// How an agent's hook file nests its entries (`AgentHookLayout`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HookLayout {
    /// Claude Code, Codex, TRAE: `{"hooks": {"Event": [{"matcher": …, "hooks": [entry]}]}}`.
    MatcherGroups,
    /// Antigravity: `{"<group>": {"enabled": true, "Event": [entry]}}`, one group per owner.
    NamedGroups,
    /// Cursor: `{"version": 1, "hooks": {"event": [entry]}}`.
    Flat,
}

#[derive(Debug, Clone, Copy)]
pub struct Scoped<T: Copy> {
    pub user: T,
    pub project: T,
}

impl<T: Copy> Scoped<T> {
    pub fn new(user: T, project: T) -> Self {
        Self { user, project }
    }
    pub fn both(value: T) -> Self {
        Self { user: value, project: value }
    }
    pub fn get(&self, project: bool) -> T {
        if project {
            self.project
        } else {
            self.user
        }
    }
}

/// Where an agent keeps its skills and hooks, relative to the home folder or the project, with
/// `/` separators (joined component by component, so they hold on Windows too).
#[derive(Debug, Clone, Copy)]
pub struct IntegrationSpec {
    pub skill: Scoped<&'static str>,
    /// None: the agent has no command hooks in that scope.
    pub hook_file: Scoped<Option<&'static str>>,
    /// Folders whose presence means the agent is installed.
    pub detection_paths: Scoped<&'static [&'static str]>,
    pub hook_layout: HookLayout,
    pub session_start_event: &'static str,
    /// The turn-end event `fugue hooks setup` uses; None when Fugue installs none.
    pub stop_event: Option<&'static str>,
}

impl IntegrationSpec {
    /// agy and Cursor parse every hook's stdout as JSON, so Fugue's hooks must print an object.
    pub fn hook_output_is_json(&self) -> bool {
        self.hook_layout != HookLayout::MatcherGroups
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_agent_round_trips_through_its_id_and_client_names() {
        for agent in Agent::ALL {
            assert_eq!(Agent::parse(agent.id()), Some(agent));
            assert_eq!(Agent::parse(&agent.display_name().to_uppercase()), Some(agent), "{agent:?}");
        }
        assert_eq!(Agent::parse(" Antigravity "), Some(Agent::Agy));
        assert_eq!(Agent::parse("TRAE (traex)"), Some(Agent::Traex));
        assert_eq!(Agent::parse("cursor-agent"), Some(Agent::Cursor));
        assert_eq!(Agent::parse("gemini"), None);
        // No longer supported.
        assert_eq!(Agent::parse("opencode"), None);
        assert_eq!(Agent::parse("pi"), None);
        // Cursor's CLI calls itself Grok Build; a program named `grok` is not an agent Fugue starts.
        assert_eq!(Agent::parse("Grok Build"), Some(Agent::Cursor));
        assert_eq!(Agent::parse("grok-build"), Some(Agent::Cursor));
        assert_eq!(Agent::parse("grok"), None);
    }

    #[test]
    fn cursor_types_agent_only_where_cursor_agent_is_missing() {
        assert_eq!(Agent::Cursor.launch_executable_in(|_| true), "cursor-agent");
        assert_eq!(Agent::Cursor.launch_executable_in(|n| n == "agent"), "agent");
        assert_eq!(Agent::Cursor.launch_executable_in(|_| false), "cursor-agent");
        assert_eq!(Agent::Traex.launch_executable_in(|n| n == "trae-cli"), "traex", "only Cursor falls back");
        assert!(Agent::ALL.iter().all(|a| !a.executables().contains(&"grok")), "nothing starts `grok`");
    }

    #[test]
    fn claude_offers_decks_modes_and_the_others_their_bypass_flags() {
        let ids: Vec<_> = Agent::Claude.permission_modes().iter().map(|m| m.id).collect();
        assert_eq!(ids, ["default", "bypass", "auto", "acceptEdits", "plan", "manual"]);
        assert_eq!(
            Agent::Claude.permission_mode("plan").unwrap().args,
            ["--allow-dangerously-skip-permissions", "--permission-mode", "plan"]
        );
        assert_eq!(
            Agent::Claude.permission_mode("bypassPermissions").unwrap().args,
            ["--dangerously-skip-permissions"]
        );
        assert_eq!(
            Agent::Traex.permission_mode("bypass").unwrap().args,
            ["--permission-mode", "bypass_permissions"]
        );
        assert!(Agent::Codex.permission_mode("plan").is_none());
        assert!(Agent::Codex.permission_mode("").unwrap().args.is_empty());
    }

    #[test]
    fn bypass_flags_already_present_are_recognised() {
        let s = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert!(Agent::Claude.contains_bypass_argument(&s(&["--permission-mode", "bypassPermissions"])));
        assert!(Agent::Claude.contains_bypass_argument(&s(&["--permission-mode=bypassPermissions"])));
        assert!(!Agent::Claude.contains_bypass_argument(&s(&["--permission-mode", "plan"])));
        assert!(Agent::Codex.contains_bypass_argument(&s(&["--yolo"])));
        assert!(Agent::Traex.contains_bypass_argument(&s(&["-y"])));
        assert!(Agent::Cursor.contains_bypass_argument(&s(&["-f"])));
    }

    #[test]
    fn codex_has_no_project_hooks() {
        assert!(Agent::Codex.integration().unwrap().hook_file.get(true).is_none());
        assert_eq!(Agent::Agy.integration().unwrap().skill.get(false), ".gemini/config/skills/fugue");
        assert!(Agent::Cursor.integration().unwrap().hook_output_is_json());
    }
}
