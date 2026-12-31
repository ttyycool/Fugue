//! Agent launching and agent integrations on the server's machine (contract C3, feature
//! `agent_launch.v1`): which coding agents are installed here and what they offer, the command
//! line that starts or resumes one, starting it in a new session, tab or split, and installing
//! the Fugue skill and hooks into the agents' own configuration. One set of rules, in Rust, for
//! the Terminal, Fugue Agents and the Feishu launcher, on macOS, Linux and Windows.

pub mod claude_setup;
pub use fugue_core::agents;
pub mod codex_provider;
pub mod command;
pub mod folder_trust;
pub mod integrations;
pub mod locate;
pub mod models;
pub mod own_command_probe;
pub mod own_commands;
pub mod prompt_store;
pub mod queue;
pub mod rpc;
pub mod shell;
pub mod status_line;

/// Advertised in `server.version`'s `features`.
pub const FEATURE: &str = "agent_launch.v1";

/// `agent.launch`'s `prompt` reaches Cursor's CLI as its first prompt after `--`, and a one-word
/// prompt is never taken for one of its commands (`command::prompt_argument`): Fugue Agents starts
/// a new Cursor conversation with its first prompt on the command line instead of typing it.
pub const CURSOR_PROMPT_FEATURE: &str = "agent_launch.cursor_prompt.v1";

/// `agent.launch`'s `prompt` reaches Claude Code the same way: after `--`, a one-word prompt never
/// taken for one of its commands (`claude update`, `claude doctor`). Fugue Agents starts a new
/// Claude Code conversation with its first prompt on the command line instead of typing it.
pub const CLAUDE_PROMPT_FEATURE: &str = "agent_launch.claude_prompt.v1";

/// The same for Codex and TRAE (after `--`, a lone word with a trailing space: `codex exec`)
/// and Antigravity (`-i`): every agent Fugue Agents starts takes its first prompt on its command
/// line, and none of these is typed blind into an agent still starting
/// (`command::prompt_argument`).
pub const CODEX_PROMPT_FEATURE: &str = "agent_launch.codex_prompt.v1";
pub const TRAEX_PROMPT_FEATURE: &str = "agent_launch.traex_prompt.v1";
pub const AGY_PROMPT_FEATURE: &str = "agent_launch.agy_prompt.v1";

/// `agent.launch`'s `trust_folder` (`folder_trust`): an agent that asks whether its folder is
/// trusted is told so, without asking the user.
pub const TRUST_FOLDER_FEATURE: &str = "agent_launch.trust_folder.v1";
