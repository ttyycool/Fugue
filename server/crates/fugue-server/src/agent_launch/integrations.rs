//! Agent integrations on the server's machine: the Fugue skill, the hooks that tell Fugue
//! about an agent's session (SessionStart) and its finished turns (Stop), and the wrapper around
//! its status line that tells its quota (`status_line`).
//!
//! Ported from the Terminal's `AgentIntegrationInstaller`, `AgentTurnHookInstaller` and
//! `AgentHookFileStore`. Given the Terminal's `fugue` command (`cli`), the files written are the
//! ones the Terminal wrote, so either one reads the other's install as current. Without it the
//! hooks run this server's own CLI (`fugue-server ctl __internal …`, see `fugue-cli`'s `edition.rs`), which
//! works on a machine without the Fugue app, Windows included.
//!
//! Only entries ending in Fugue's markers are added or removed; every other hook and setting is
//! kept. Edits are planned first, one for each file, and checked against the file again before
//! writing. One that fails leaves its file as it was and the other files' edits in place.
//!
//! A skill the user linked to one Fugue installs (`~/.claude/skills/fugue` to
//! `~/.agents/skills/fugue`) is that one: written once, and kept while another agent uses it. A
//! skill linked elsewhere is the user's own (`linked`). No link is replaced or removed.

use super::agents::{Agent, HookLayout};
use super::status_line;
use crate::state_dirs::Platform;
use anyhow::{anyhow, bail, Result};
use serde::Serialize;
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::path::{Component, Path, PathBuf};

pub const HOOK_MARKER: &str = "# fugue-managed-session-start-v1";
pub const SKILL_MARKER: &str = "<!-- Installed by fugue skill setup. -->";
pub const AGY_HOOK_GROUP: &str = "fugue-session-start";
pub const TURN_HOOK_MARKER: &str = "# fugue-managed-turn-hook-v1";
pub const AGY_TURN_GROUP: &str = "fugue-turn-hooks";
/// The status line's `Item` and `Step` kind.
pub const STATUS_LINE: &str = "status_line";

/// The skill the Terminal packages (`shared/resources/AgentIntegration/SKILL.md`): one template, so
/// the server's install and the Terminal's are the same bytes.
pub const SKILL_TEMPLATE: &str = include_str!("../../../../../shared/resources/AgentIntegration/SKILL.md");

/// Which `fugue` command the skill and hooks run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Cli {
    /// The Fugue app's `fugue` (`Fugue.app/Contents/Resources/bin/fugue`): the Terminal's forms.
    App(PathBuf),
    /// This server's binary as a CLI (`fugue` beside it, or `fugue-server ctl`).
    Server(Vec<String>),
}

impl Cli {
    /// This server's own CLI: a `fugue` (or `fugue.exe`) beside the binary, else `<binary> ctl`.
    pub fn server_default() -> Cli {
        let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("fugue-server"));
        let sibling = exe.with_file_name(if cfg!(windows) { "fugue.exe" } else { "fugue" });
        if sibling.is_file() {
            return Cli::Server(vec![sibling.to_string_lossy().into_owned()]);
        }
        Cli::Server(vec![exe.to_string_lossy().into_owned(), "ctl".to_string()])
    }

    fn words(&self) -> Vec<String> {
        match self {
            Cli::App(path) => vec![path.to_string_lossy().into_owned()],
            Cli::Server(words) => words.clone(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Context {
    pub root: PathBuf,
    pub project: bool,
    pub cli: Cli,
    pub platform: Platform,
    /// `PATH`, for agents whose CLI is installed but whose folders are not there yet.
    pub path_env: Option<String>,
}

impl Context {
    pub fn scope(&self) -> &'static str {
        if self.project {
            "project"
        } else {
            "user"
        }
    }

    fn join(&self, rel: &str) -> PathBuf {
        rel.split('/').fold(self.root.clone(), |p, c| p.join(c))
    }

    pub fn skill(&self, agent: Agent) -> PathBuf {
        self.join(agent.integration().expect("integrated agent").skill.get(self.project))
    }

    pub fn hook(&self, agent: Agent) -> Option<PathBuf> {
        agent.integration()?.hook_file.get(self.project).map(|rel| self.join(rel))
    }

    /// The settings with the agent's status line, where Fugue wraps it.
    fn status_line(&self, agent: Agent) -> Option<PathBuf> {
        let rel = status_line::settings_file(agent).filter(|_| !self.project && self.platform != Platform::Windows)?;
        Some(self.join(rel))
    }

    /// `AgentExecutableLocator.isAgentInstalled`: one of its folders, or its CLI on PATH.
    pub fn detected(&self, agent: Agent) -> bool {
        let Some(spec) = agent.integration() else { return false };
        if spec.detection_paths.get(self.project).iter().any(|rel| self.join(rel).exists()) {
            return true;
        }
        let sep = if self.platform == Platform::Windows { ';' } else { ':' };
        let env = super::locate::LocateEnv {
            platform: self.platform,
            home: None,
            path: None,
            pathext: std::env::var("PATHEXT").ok(),
            appdata: None,
            local_appdata: None,
        };
        let dirs: Vec<PathBuf> = self
            .path_env
            .as_deref()
            .unwrap_or("")
            .split(sep)
            .filter(|d| !d.is_empty())
            .map(PathBuf::from)
            .collect();
        agent
            .executables()
            .iter()
            .any(|name| super::locate::resolve_in(name, &dirs, &env).is_some())
    }

    /// The command words as a shell line on this platform.
    fn cli_line(&self) -> String {
        render_words(&self.cli.words(), self.platform)
    }
}

/// POSIX single quotes everywhere but Windows, where the path gets `/` separators (so bash, cmd
/// and PowerShell all run it) and double quotes only when it holds a space.
fn render_words(words: &[String], platform: Platform) -> String {
    words
        .iter()
        .map(|w| {
            if platform == Platform::Windows {
                let w = w.replace('\\', "/");
                if w.contains(' ') {
                    format!("\"{w}\"")
                } else {
                    w
                }
            } else {
                super::shell::posix::quote(w)
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn posix_quote(text: &str) -> String {
    super::shell::posix::quote(text)
}

// MARK: - Report (the Terminal's `AgentIntegrationReport`, field for field)

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Item {
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub state: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Status {
    pub id: Agent,
    pub detected: bool,
    pub items: Vec<Item>,
    pub session_naming: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct Step {
    pub harnesses: Vec<Agent>,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub change: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// Why an `unreadable` or `failed` one was left, for a client that words it itself: `link`,
    /// `format`, `access` or `changed`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<&'static str>,
}

#[derive(Debug, Clone, Serialize, Default)]
pub struct Report {
    pub scope: String,
    pub harnesses: Vec<Status>,
    pub steps: Vec<Step>,
    pub dry_run: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub action: Option<String>,
}

impl Report {
    pub fn has_conflicts(&self) -> bool {
        self.steps.iter().any(|s| ["foreign", "unreadable", "failed"].contains(&s.change.as_str()))
    }
}

// MARK: - Scoped file access

/// Why a file was left alone, for the reasons that are not the file system's or the parser's.
#[derive(Debug)]
enum LeftAlone {
    Link(PathBuf),
    Changed,
}

impl std::fmt::Display for LeftAlone {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LeftAlone::Link(link) => write!(f, "Leave symbolic-link configuration unchanged: {}", link.display()),
            LeftAlone::Changed => f.write_str("Agent configuration changed while installing; refresh and try again"),
        }
    }
}

impl std::error::Error for LeftAlone {}

/// `Step::problem` for `error`.
fn problem(error: &anyhow::Error) -> &'static str {
    match error.downcast_ref() {
        Some(LeftAlone::Link(_)) => "link",
        Some(LeftAlone::Changed) => "changed",
        None if error.is::<std::io::Error>() => "access",
        None => "format",
    }
}

/// `path` with its links followed, also when what they lead to is not there (yet). After `links`
/// of them the rest is taken as it is.
fn real_path(path: &Path, links: u8) -> PathBuf {
    if let Ok(real) = std::fs::canonicalize(path) {
        return real;
    }
    let Some(parent) = path.parent() else { return path.to_path_buf() };
    match std::fs::read_link(path) {
        Ok(to) if links > 0 => real_path(&parent.join(to), links - 1),
        _ => path.file_name().map_or_else(|| path.to_path_buf(), |name| real_path(parent, links).join(name)),
    }
}

/// `AgentHookFileStore.validateScopedPath`: inside `root`, through no symbolic link.
fn validate_scoped(path: &Path, root: &Path, outside: &str) -> Result<()> {
    let rel = path.strip_prefix(root).map_err(|_| anyhow!("{outside}"))?;
    if rel.as_os_str().is_empty() || rel.components().any(|c| !matches!(c, Component::Normal(_))) {
        bail!("{outside}");
    }
    first_link(path, root).map_or(Ok(()), |link| Err(LeftAlone::Link(link).into()))
}

/// The first symbolic link on the way from `root` to `path`, `path` included.
fn first_link(path: &Path, root: &Path) -> Option<PathBuf> {
    let mut current = root.to_path_buf();
    path.strip_prefix(root).ok()?.components().find_map(|part| {
        current.push(part);
        std::fs::symlink_metadata(&current).is_ok_and(|m| m.file_type().is_symlink()).then(|| current.clone())
    })
}

fn read_scoped(path: &Path, root: &Path, outside: &str) -> Result<Option<Vec<u8>>> {
    validate_scoped(path, root, outside)?;
    match std::fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn is_whitespace_only(data: &[u8]) -> bool {
    data.iter().all(|b| matches!(b, b' ' | b'\n' | b'\r' | b'\t'))
}

/// Writes `bytes` through a temporary file beside `path`, keeping the file's mode.
fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let dir = path.parent().ok_or_else(|| anyhow!("no folder for {}", path.display()))?;
    create_private_dir(dir)?;
    #[cfg(unix)]
    let mode = {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(path).map(|m| m.permissions().mode() & 0o7777).unwrap_or(0o600)
    };
    let tmp = dir.join(format!(
        ".{}.fugue-{}",
        path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::write(&tmp, bytes)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(mode))?;
    }
    if let Err(e) = std::fs::rename(&tmp, path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

/// Creates `dir` (and its parents); new folders are private to the user on Unix.
fn create_private_dir(dir: &Path) -> Result<()> {
    if dir.is_dir() {
        return Ok(());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    }
    #[cfg(not(unix))]
    std::fs::create_dir_all(dir)?;
    Ok(())
}

/// JSON as Foundation's `JSONSerialization` writes it with `.prettyPrinted, .sortedKeys`:
/// two-space indent, `"key" : value`, `\/` unless `escape_slashes` is off, a final newline.
pub fn encode_json(value: &Value, escape_slashes: bool) -> Vec<u8> {
    fn string(s: &str, escape_slashes: bool) -> String {
        let quoted = serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into());
        if escape_slashes {
            quoted.replace('/', "\\/")
        } else {
            quoted
        }
    }
    fn write(v: &Value, indent: usize, esc: bool, out: &mut String) {
        let pad = "  ".repeat(indent + 1);
        let close = "  ".repeat(indent);
        match v {
            Value::Object(map) if map.is_empty() => out.push_str("{\n\n}"),
            Value::Object(map) => {
                let sorted: BTreeMap<&String, &Value> = map.iter().collect();
                out.push_str("{\n");
                let mut first = true;
                for (k, v) in sorted {
                    if !first {
                        out.push_str(",\n");
                    }
                    first = false;
                    out.push_str(&pad);
                    out.push_str(&string(k, esc));
                    out.push_str(" : ");
                    write(v, indent + 1, esc, out);
                }
                out.push('\n');
                out.push_str(&close);
                out.push('}');
            }
            Value::Array(items) if items.is_empty() => out.push_str("[\n\n]"),
            Value::Array(items) => {
                out.push_str("[\n");
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push_str(",\n");
                    }
                    out.push_str(&pad);
                    write(item, indent + 1, esc, out);
                }
                out.push('\n');
                out.push_str(&close);
                out.push(']');
            }
            Value::String(s) => out.push_str(&string(s, esc)),
            other => out.push_str(&other.to_string()),
        }
    }
    let mut out = String::new();
    write(value, 0, escape_slashes, &mut out);
    out.push('\n');
    out.into_bytes()
}

fn as_object(v: &Value) -> Option<&Map<String, Value>> {
    v.as_object()
}

fn objects(v: Option<&Value>) -> Option<Vec<Map<String, Value>>> {
    let arr = v?.as_array()?;
    arr.iter().map(|x| x.as_object().cloned()).collect()
}

// MARK: - Session start: the skill and SessionStart hooks

pub struct Installer {
    pub context: Context,
}

#[derive(Debug, Clone)]
struct Edit {
    path: PathBuf,
    before: Option<Vec<u8>>,
    after: Option<Vec<u8>>,
}

fn owned_hook(entry: &Map<String, Value>, marker: &str) -> bool {
    entry.get("command").and_then(Value::as_str).is_some_and(|c| c.ends_with(marker))
        && entry.get("type").and_then(Value::as_str) == Some("command")
}

impl Installer {
    pub fn new(context: Context) -> Self {
        Self { context }
    }

    pub fn stub(&self, session_naming: bool) -> Vec<u8> {
        SKILL_TEMPLATE
            .replace("{{FUGUE_CLI}}", &self.context.cli_line())
            .replace("{{SESSION_NAMING}}", if session_naming { "true" } else { "false" })
            .into_bytes()
    }

    pub fn hook_command(&self, agent: Agent, session_naming: bool) -> String {
        let naming = if session_naming { "true" } else { "false" };
        let json_output = agent.integration().is_some_and(|s| s.hook_output_is_json());
        match &self.context.cli {
            Cli::App(_) => {
                let cli = self.context.cli_line();
                // No `cat >/dev/null` in front: the hook's input goes to the CLI, which reads it
                // (the Terminal's command since its session-cleared cards; the two installers
                // must write the same bytes, or each reads the other's hook as outdated).
                let command = if json_output {
                    format!(
                        "{cli} __internal session-start --agent {} --feature-session-naming={naming} 2>/dev/null || printf '{{}}\\n'",
                        agent.id()
                    )
                } else {
                    format!(
                        "{cli} __internal session-start --agent {} --feature-session-naming={naming} 2>/dev/null || true",
                        agent.id()
                    )
                };
                format!("/bin/sh -c {} {HOOK_MARKER}", posix_quote(&command))
            }
            // The server's CLI reads stdin, prints `{}` when it must and always exits 0 itself.
            Cli::Server(_) => format!(
                "{} __internal session-start --agent {} --feature-session-naming={naming} {HOOK_MARKER}",
                self.context.cli_line(),
                agent.id()
            ),
        }
    }

    fn read(&self, path: &Path) -> Result<Option<Vec<u8>>> {
        read_scoped(path, &self.context.root, "Integration path is outside its selected scope")
    }

    fn owned_skill(data: &[u8]) -> bool {
        String::from_utf8_lossy(data).contains(SKILL_MARKER)
    }

    fn naming_in(data: Option<&[u8]>) -> Option<bool> {
        let data = data?;
        Self::owned_skill(data).then(|| String::from_utf8_lossy(data).contains("--feature-session-naming=true"))
    }

    /// The agent's skill file, or the one of another agent that the user's links lead to; None
    /// when they lead anywhere else.
    fn skill_file(&self, agent: Agent) -> Option<PathBuf> {
        let file = |agent| self.context.skill(agent).join("SKILL.md");
        let linked = |file: &Path| first_link(file, &self.context.root).is_some();
        let own = file(agent);
        if !linked(&own) {
            return Some(own);
        }
        let real = real_path(&own, 16);
        Agent::INTEGRATED.into_iter().map(file).find(|file| !linked(file) && real_path(file, 16) == real)
    }

    fn read_skill(&self, agent: Agent) -> Result<Option<Vec<u8>>> {
        self.skill_file(agent).map_or(Ok(None), |file| self.read(&file))
    }

    /// Whether `file` is a skill some agents have through a link, and one that is not in `selected`
    /// uses it.
    fn is_linked_and_used_beside(&self, file: &Path, selected: &[Agent]) -> bool {
        let users: Vec<Agent> = Agent::INTEGRATED.into_iter().filter(|a| self.skill_file(*a).as_deref() == Some(file)).collect();
        users.iter().any(|a| !file.starts_with(self.context.skill(*a)))
            && users.iter().any(|a| !selected.contains(a) && self.context.detected(*a))
    }

    fn hook_document(data: Option<&[u8]>) -> Result<(Map<String, Value>, Map<String, Value>, Vec<Map<String, Value>>)> {
        let Some(data) = data else { return Ok((Map::new(), Map::new(), Vec::new())) };
        let root: Value = serde_json::from_slice(data)?;
        let root = as_object(&root).cloned().ok_or_else(|| anyhow!("Agent settings must contain a JSON object"))?;
        let hooks = match root.get("hooks") {
            Some(v) => v.as_object().cloned().ok_or_else(|| anyhow!("Agent hooks must contain a JSON object"))?,
            None => Map::new(),
        };
        let events = match hooks.get("SessionStart") {
            Some(v) => {
                let groups = objects(Some(v)).ok_or_else(|| anyhow!("SessionStart hooks must contain hook groups"))?;
                if !groups.iter().all(|g| objects(g.get("hooks")).is_some()) {
                    bail!("SessionStart hooks must contain hook groups");
                }
                groups
            }
            None => Vec::new(),
        };
        Ok((root, hooks, events))
    }

    fn agy_document(data: Option<&[u8]>) -> Result<Map<String, Value>> {
        let Some(data) = data else { return Ok(Map::new()) };
        let root: Value = serde_json::from_slice(data)?;
        let root = as_object(&root).cloned().ok_or_else(|| anyhow!("Agent settings must contain a JSON object"))?;
        if let Some(group) = root.get(AGY_HOOK_GROUP) {
            let group = group.as_object().ok_or_else(|| anyhow!("Agent hooks must contain a JSON object"))?;
            if let Some(events) = group.get("SessionStart") {
                if objects(Some(events)).is_none() {
                    bail!("SessionStart hooks must contain hook entries");
                }
            }
        }
        Ok(root)
    }

    fn cursor_document(data: Option<&[u8]>, event: &str) -> Result<Map<String, Value>> {
        let Some(data) = data else { return Ok(Map::new()) };
        if is_whitespace_only(data) {
            return Ok(Map::new());
        }
        let root: Value = serde_json::from_slice(data)?;
        let root = as_object(&root).cloned().ok_or_else(|| anyhow!("Agent settings must contain a JSON object"))?;
        if let Some(hooks) = root.get("hooks") {
            let hooks = hooks.as_object().ok_or_else(|| anyhow!("Agent hooks must contain a JSON object"))?;
            if let Some(events) = hooks.get(event) {
                if objects(Some(events)).is_none() {
                    bail!("{event} hooks must contain hook entries");
                }
            }
        }
        Ok(root)
    }

    fn cursor_owned(root: &Map<String, Value>, event: &str) -> Vec<Map<String, Value>> {
        objects(root.get("hooks").and_then(|h| h.get(event)))
            .unwrap_or_default()
            .into_iter()
            .filter(|e| owned_hook(e, HOOK_MARKER))
            .collect()
    }

    fn agy_owned(root: &Map<String, Value>) -> Vec<Map<String, Value>> {
        let mut keys: Vec<&String> = root.keys().collect();
        keys.sort();
        keys.into_iter()
            .flat_map(|k| {
                objects(root.get(k).and_then(|g| g.as_object()).and_then(|g| g.get("SessionStart")))
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|e| owned_hook(e, HOOK_MARKER))
            })
            .collect()
    }

    fn matcher_owned(events: &[Map<String, Value>]) -> Vec<Map<String, Value>> {
        events
            .iter()
            .flat_map(|g| objects(g.get("hooks")).unwrap_or_default())
            .filter(|e| owned_hook(e, HOOK_MARKER))
            .collect()
    }

    fn hook_naming(&self, data: Option<&[u8]>, agent: Agent) -> Option<bool> {
        let spec = agent.integration()?;
        let command = match spec.hook_layout {
            HookLayout::NamedGroups => Self::agy_owned(&Self::agy_document(data).ok()?).first()?.get("command")?.as_str()?.to_string(),
            HookLayout::Flat => {
                let root = Self::cursor_document(data, spec.session_start_event).ok()?;
                Self::cursor_owned(&root, spec.session_start_event).first()?.get("command")?.as_str()?.to_string()
            }
            HookLayout::MatcherGroups => {
                let (_, _, events) = Self::hook_document(data).ok()?;
                Self::matcher_owned(&events).first()?.get("command")?.as_str()?.to_string()
            }
        };
        Some(command.contains("--feature-session-naming=true"))
    }

    fn configured_naming(&self, agent: Agent) -> Option<bool> {
        if let Some(choice) = Self::naming_in(self.read_skill(agent).ok().flatten().as_deref()) {
            return Some(choice);
        }
        let hook = self.context.hook(agent)?;
        self.hook_naming(self.read(&hook).ok().flatten().as_deref(), agent)
    }

    fn is_current(&self, entry: &Map<String, Value>, agent: Agent, naming: bool) -> bool {
        entry.get("command").and_then(Value::as_str) == Some(self.hook_command(agent, naming).as_str())
            && entry.get("timeout").and_then(Value::as_i64) == Some(5)
    }

    fn hook_state(&self, data: Option<&[u8]>, agent: Agent, naming: bool) -> Result<String> {
        let spec = agent.integration().expect("integrated agent");
        let state = match spec.hook_layout {
            HookLayout::NamedGroups => {
                let root = Self::agy_document(data)?;
                let owned = Self::agy_owned(&root);
                if owned.is_empty() {
                    return Ok("missing".into());
                }
                let group = root.get(AGY_HOOK_GROUP).and_then(Value::as_object);
                let group_events: Vec<_> = objects(group.and_then(|g| g.get("SessionStart")))
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|e| owned_hook(e, HOOK_MARKER))
                    .collect();
                let enabled = group.and_then(|g| g.get("enabled")).and_then(Value::as_bool).unwrap_or(true);
                owned.len() == 1 && group_events.len() == 1 && enabled && self.is_current(&group_events[0], agent, naming)
            }
            HookLayout::Flat => {
                let owned = Self::cursor_owned(&Self::cursor_document(data, spec.session_start_event)?, spec.session_start_event);
                if owned.is_empty() {
                    return Ok("missing".into());
                }
                owned.len() == 1 && self.is_current(&owned[0], agent, naming)
            }
            HookLayout::MatcherGroups => {
                let (_, _, events) = Self::hook_document(data)?;
                let owned = Self::matcher_owned(&events);
                if owned.is_empty() {
                    return Ok("missing".into());
                }
                owned.len() == 1 && self.is_current(&owned[0], agent, naming)
            }
        };
        Ok(if state { "current" } else { "outdated" }.into())
    }

    pub fn status(&self) -> Report {
        let mut report = Report { scope: self.context.scope().into(), ..Default::default() };
        for agent in Agent::INTEGRATED {
            let skill = self.context.skill(agent);
            let choice = self.configured_naming(agent).unwrap_or(false);
            let mut items = Vec::new();
            let skill_state = match self.read_skill(agent) {
                _ if self.skill_file(agent).is_none() => "linked",
                Ok(Some(bytes)) if Self::owned_skill(&bytes) => {
                    if bytes == self.stub(choice) { "current" } else { "outdated" }
                }
                Ok(Some(_)) => "foreign",
                Ok(None) => "missing",
                Err(_) => "unreadable",
            };
            items.push(Item { kind: "skill".into(), path: Some(display(&skill)), state: skill_state.into() });
            match self.context.hook(agent) {
                Some(hook) => {
                    let state = self
                        .read(&hook)
                        .and_then(|data| self.hook_state(data.as_deref(), agent, choice))
                        .unwrap_or_else(|_| "unreadable".into());
                    items.push(Item { kind: "hook".into(), path: Some(display(&hook)), state });
                }
                None => items.push(Item { kind: "hook".into(), path: None, state: "unsupported".into() }),
            }
            if let Some(file) = self.context.status_line(agent) {
                let state = self
                    .read(&file)
                    .and_then(|data| Ok(status_line::state(&status_line::document(data.as_deref())?, &self.context.cli.words(), agent)))
                    .unwrap_or("unreadable");
                items.push(Item { kind: STATUS_LINE.into(), path: Some(display(&file)), state: state.into() });
            }
            report.harnesses.push(Status { id: agent, detected: self.context.detected(agent), items, session_naming: choice });
        }
        report
    }

    /// Installs (`install`) or removes Fugue's skill and SessionStart hooks
    /// (`AgentIntegrationInstaller.change`), and leaves the status lines as they are.
    pub fn change(
        &self,
        install: bool,
        agents: Option<Vec<Agent>>,
        dry_run: bool,
        force: bool,
        session_naming: Option<bool>,
    ) -> Result<Report> {
        self.change_parts(install, agents, dry_run, force, session_naming, false)
    }

    /// The same with the wrapper around the status lines (`status_line`).
    pub fn change_all(
        &self,
        install: bool,
        agents: Option<Vec<Agent>>,
        dry_run: bool,
        force: bool,
        session_naming: Option<bool>,
    ) -> Result<Report> {
        self.change_parts(install, agents, dry_run, force, session_naming, true)
    }

    fn change_parts(
        &self,
        install: bool,
        agents: Option<Vec<Agent>>,
        dry_run: bool,
        force: bool,
        session_naming: Option<bool>,
        status_lines: bool,
    ) -> Result<Report> {
        let explicit = agents.is_some();
        let mut selected: Vec<Agent> = agents.unwrap_or_else(|| {
            if install {
                Agent::INTEGRATED.into_iter().filter(|a| self.context.detected(*a)).collect()
            } else {
                Agent::INTEGRATED.to_vec()
            }
        });
        selected.retain(|a| a.integration().is_some());
        if !explicit && install {
            for candidate in [Agent::Codex, Agent::Agy, Agent::Claude] {
                if selected.iter().any(|s| self.skill_file(*s) == self.skill_file(candidate)) {
                    continue;
                }
                if Self::naming_in(self.read_skill(candidate).ok().flatten().as_deref()).is_some() {
                    selected.push(candidate);
                }
            }
        }
        let scope_default = Agent::INTEGRATED.iter().any(|a| self.configured_naming(*a) == Some(true));
        let mut report = Report {
            scope: self.context.scope().into(),
            dry_run,
            action: Some(if install { "install" } else { "remove" }.into()),
            ..Default::default()
        };
        let mut edits: Vec<Edit> = Vec::new();

        let mut groups: BTreeMap<String, Vec<Agent>> = BTreeMap::new();
        for agent in &selected {
            match self.skill_file(*agent) {
                Some(file) => groups.entry(display(file.parent().unwrap_or(&file))).or_default().push(*agent),
                None => report.steps.push(Step {
                    harnesses: vec![*agent],
                    kind: "skill".into(),
                    path: Some(display(&self.context.skill(*agent))),
                    change: "skipped".into(),
                    reason: Some("Your own link leads to this skill, and Fugue leaves it as it is".into()),
                    problem: None,
                }),
            }
        }
        for (path, mut owners) in groups {
            owners.sort_by_key(|a| a.id());
            let file = PathBuf::from(&path).join("SKILL.md");
            let step = |change: &str, reason: Option<String>| Step {
                harnesses: owners.clone(),
                kind: "skill".into(),
                path: Some(path.clone()),
                change: change.into(),
                reason,
                problem: None,
            };
            if !install && self.is_linked_and_used_beside(&file, &selected) {
                report.steps.push(step("skipped", Some("Another agent uses the same skill through a link".into())));
                continue;
            }
            match self.read(&file) {
                Ok(before) => {
                    let choice = session_naming
                        .or_else(|| Self::naming_in(before.as_deref()))
                        .or_else(|| owners.iter().find_map(|a| self.configured_naming(*a)))
                        .unwrap_or(scope_default);
                    let after = install.then(|| self.stub(choice));
                    if let Some(b) = &before {
                        if !Self::owned_skill(b) && !(install && force) {
                            report.steps.push(step(
                                "foreign",
                                Some("A skill named fugue already exists and was not installed by Fugue".into()),
                            ));
                            continue;
                        }
                    }
                    let change = if before == after {
                        if install { "unchanged" } else { "absent" }
                    } else if install {
                        if before.is_none() { "created" } else { "updated" }
                    } else {
                        "removed"
                    };
                    report.steps.push(step(change, None));
                    if before != after {
                        edits.push(Edit { path: file, before, after });
                    }
                }
                Err(e) => report.steps.push(Step { problem: Some(problem(&e)), ..step("unreadable", Some(e.to_string())) }),
            }
        }

        for agent in &selected {
            let Some(file) = self.context.hook(*agent) else {
                report.steps.push(Step {
                    harnesses: vec![*agent],
                    kind: "hook".into(),
                    path: None,
                    change: "skipped".into(),
                    reason: Some(
                        if *agent == Agent::Codex {
                            "Project Codex hooks require account-level setup"
                        } else {
                            "This agent has no command hooks"
                        }
                        .into(),
                    ),
                    problem: None,
                });
                continue;
            };
            match self.plan_hook(*agent, &file, install, session_naming, scope_default) {
                Ok((change, edit)) => {
                    report.steps.push(Step {
                        harnesses: vec![*agent],
                        kind: "hook".into(),
                        path: Some(display(&file)),
                        change,
                        reason: None,
                        problem: None,
                    });
                    if let Some(edit) = edit {
                        edits.push(edit);
                    }
                }
                Err(e) => report.steps.push(Step {
                    harnesses: vec![*agent],
                    kind: "hook".into(),
                    path: Some(display(&file)),
                    change: "unreadable".into(),
                    reason: Some(e.to_string()),
                    problem: Some(problem(&e)),
                }),
            }
        }

        for agent in selected.iter().filter(|_| status_lines) {
            let Some(file) = self.context.status_line(*agent) else { continue };
            let path = Some(display(&file));
            let (change, reason, problem) = match self.plan_status_line(*agent, &file, install, &mut edits) {
                Ok("skipped") => ("skipped", Some("The status line is turned off in the agent's settings".to_string()), None),
                Ok(change) => (change, None, None),
                // Said already for the hooks in the same file.
                Err(_) if report.steps.iter().any(|s| s.change == "unreadable" && s.path == path) => continue,
                Err(e) => ("unreadable", Some(e.to_string()), Some(problem(&e))),
            };
            report.steps.push(Step { harnesses: vec![*agent], kind: STATUS_LINE.into(), path, change: change.into(), reason, problem });
        }

        for edit in edits.iter().filter(|_| !dry_run) {
            let Err(e) = self.apply(edit) else { continue };
            // A skill's step names its folder.
            let paths = [Some(display(&edit.path)), edit.path.parent().map(display)];
            for step in report.steps.iter_mut().filter(|s| paths.contains(&s.path)) {
                if ["created", "updated", "removed"].contains(&step.change.as_str()) {
                    (step.change, step.reason, step.problem) = ("failed".into(), Some(e.to_string()), Some(problem(&e)));
                }
            }
        }
        Ok(report)
    }

    /// Adds the status line's change to `edits`: to the edit of the same file when its hooks
    /// change too, since each file is written once.
    fn plan_status_line(&self, agent: Agent, file: &Path, install: bool, edits: &mut Vec<Edit>) -> Result<&'static str> {
        let pending = edits.iter().position(|e| e.path == file);
        let before = match pending {
            Some(i) => edits[i].after.clone(),
            None => self.read(file)?,
        };
        let mut root = status_line::document(before.as_deref())?;
        let cli = self.context.cli.words();
        let change = match (install, status_line::state(&root, &cli, agent)) {
            (true, "disabled") => return Ok("skipped"),
            (true, "current") => return Ok("unchanged"),
            (true, "missing") => "created",
            (true, _) => "updated",
            (false, _) => "removed",
        };
        if install {
            status_line::install(&mut root, &cli, agent);
        } else if !status_line::remove(&mut root) {
            return Ok("absent");
        }
        let after = Some(encode_json(&Value::Object(root), false));
        match pending {
            Some(i) => edits[i].after = after,
            None => edits.push(Edit { path: file.to_path_buf(), before, after }),
        }
        Ok(change)
    }

    fn plan_hook(
        &self,
        agent: Agent,
        file: &Path,
        install: bool,
        session_naming: Option<bool>,
        scope_default: bool,
    ) -> Result<(String, Option<Edit>)> {
        let spec = agent.integration().expect("integrated agent");
        let before = self.read(file)?;
        let choice = session_naming
            .or_else(|| self.configured_naming(agent))
            .or_else(|| self.hook_naming(before.as_deref(), agent))
            .unwrap_or(scope_default);
        let old_state = self.hook_state(before.as_deref(), agent, choice)?;
        let entry = || json!({ "type": "command", "command": self.hook_command(agent, choice), "timeout": 5 });
        let document: Map<String, Value> = match spec.hook_layout {
            HookLayout::NamedGroups => {
                let mut root = Self::agy_document(before.as_deref())?;
                let keys: Vec<String> = root.keys().cloned().collect();
                for key in keys {
                    let Some(mut group) = root.get(&key).and_then(Value::as_object).cloned() else { continue };
                    let Some(events) = objects(group.get("SessionStart")) else { continue };
                    let remaining: Vec<_> = events.iter().filter(|e| !owned_hook(e, HOOK_MARKER)).cloned().collect();
                    if remaining.len() == events.len() {
                        continue;
                    }
                    if remaining.is_empty() {
                        group.remove("SessionStart");
                    } else {
                        group.insert("SessionStart".into(), Value::Array(remaining.into_iter().map(Value::Object).collect()));
                    }
                    if key == AGY_HOOK_GROUP && !group.contains_key("SessionStart") {
                        root.remove(&key);
                    } else if group.is_empty() || (group.len() == 1 && group.contains_key("enabled")) {
                        root.remove(&key);
                    } else {
                        root.insert(key, Value::Object(group));
                    }
                }
                if install {
                    let mut group = root.get(AGY_HOOK_GROUP).and_then(Value::as_object).cloned().unwrap_or_default();
                    group.insert("enabled".into(), json!(true));
                    let mut events = group.get("SessionStart").and_then(Value::as_array).cloned().unwrap_or_default();
                    events.push(entry());
                    group.insert("SessionStart".into(), Value::Array(events));
                    root.insert(AGY_HOOK_GROUP.into(), Value::Object(group));
                }
                root
            }
            HookLayout::Flat => {
                let event = spec.session_start_event;
                let mut root = Self::cursor_document(before.as_deref(), event)?;
                let mut hooks = root.get("hooks").and_then(Value::as_object).cloned().unwrap_or_default();
                let mut events: Vec<Value> = objects(hooks.get(event))
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|e| !owned_hook(e, HOOK_MARKER))
                    .map(Value::Object)
                    .collect();
                if install {
                    events.push(entry());
                }
                if events.is_empty() {
                    hooks.remove(event);
                } else {
                    hooks.insert(event.into(), Value::Array(events));
                }
                if hooks.is_empty() && before.is_none() {
                    root.remove("hooks");
                } else {
                    root.insert("hooks".into(), Value::Object(hooks));
                }
                // A file Fugue creates gets Cursor's schema version; an existing one keeps its shape.
                if before.is_none() && root.contains_key("hooks") {
                    root.insert("version".into(), json!(1));
                }
                root
            }
            HookLayout::MatcherGroups => {
                let (mut root, mut hooks, events) = Self::hook_document(before.as_deref())?;
                let mut kept: Vec<Value> = Vec::new();
                for group in events {
                    let original = objects(group.get("hooks")).unwrap_or_default();
                    let remaining: Vec<_> = original.iter().filter(|e| !owned_hook(e, HOOK_MARKER)).cloned().collect();
                    if remaining.len() == original.len() {
                        kept.push(Value::Object(group));
                    } else if !remaining.is_empty() {
                        let mut copy = group.clone();
                        copy.insert("hooks".into(), Value::Array(remaining.into_iter().map(Value::Object).collect()));
                        kept.push(Value::Object(copy));
                    }
                }
                if install {
                    kept.push(json!({ "hooks": [entry()] }));
                }
                if kept.is_empty() {
                    hooks.remove("SessionStart");
                } else {
                    hooks.insert("SessionStart".into(), Value::Array(kept));
                }
                if hooks.is_empty() {
                    root.remove("hooks");
                } else {
                    root.insert("hooks".into(), Value::Object(hooks));
                }
                root
            }
        };
        let changed = if install { old_state != "current" } else { old_state != "missing" };
        let change = if changed {
            if install {
                if old_state == "missing" { "created" } else { "updated" }
            } else {
                "removed"
            }
        } else if install {
            "unchanged"
        } else {
            "absent"
        };
        let edit = changed.then(|| Edit {
            path: file.to_path_buf(),
            before,
            after: Some(encode_json(&Value::Object(document), true)),
        });
        Ok((change.into(), edit))
    }

    /// Writes one file, whole or not at all.
    fn apply(&self, edit: &Edit) -> Result<()> {
        if self.read(&edit.path)? != edit.before {
            return Err(LeftAlone::Changed.into());
        }
        if let Some(after) = &edit.after {
            return write_atomic(&edit.path, after);
        }
        std::fs::remove_file(&edit.path)?;
        if let Some(dir) = edit.path.parent() {
            if dir.file_name().is_some_and(|n| n == "fugue") && std::fs::read_dir(dir).is_ok_and(|mut rd| rd.next().is_none()) {
                let _ = std::fs::remove_dir(dir);
            }
        }
        Ok(())
    }
}

fn display(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

// MARK: - Turn hooks (`fugue hooks setup`)

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TurnHookState {
    pub agent: Agent,
    pub path: String,
    pub state: String,
}

pub struct TurnHookInstaller {
    pub context: Context,
}

impl TurnHookInstaller {
    pub fn supported() -> Vec<Agent> {
        Agent::INTEGRATED
            .into_iter()
            .filter(|a| a.integration().is_some_and(|s| s.stop_event.is_some()))
            .collect()
    }

    pub fn command(&self, agent: Agent) -> String {
        let layout = agent.integration().map(|s| s.hook_layout).unwrap_or(HookLayout::MatcherGroups);
        match &self.context.cli {
            Cli::App(_) => {
                let args = format!("{{\"agent\":\"{}\",\"event\":\"Stop\"}}", agent.id());
                let mut script = format!(
                    "cat >/dev/null 2>&1; [ -n \"${{FUGUE_PANE-}}\" ] && {} block call agent_hook --args {} >/dev/null 2>&1; ",
                    self.context.cli_line(),
                    posix_quote(&args)
                );
                // agy reads a decision from every Stop handler; `stop` lets the turn end. Cursor reads
                // an object too, and a `followup_message` in it would start another turn.
                script.push_str(match layout {
                    HookLayout::NamedGroups => "printf '{\"decision\":\"stop\"}\\n'",
                    HookLayout::Flat => "printf '{}\\n'",
                    HookLayout::MatcherGroups => "true",
                });
                format!("/bin/sh -c {} {TURN_HOOK_MARKER}", posix_quote(&script))
            }
            Cli::Server(_) => format!(
                "{} __internal agent-hook --agent {} --event Stop {TURN_HOOK_MARKER}",
                self.context.cli_line(),
                agent.id()
            ),
        }
    }

    fn read_json(&self, path: &Path) -> Result<Option<Map<String, Value>>> {
        let Some(data) = read_scoped(path, &self.context.root, "Hook path is outside its selected scope")? else {
            return Ok(None);
        };
        if is_whitespace_only(&data) {
            return Ok(Some(Map::new()));
        }
        let value: Value = serde_json::from_slice(&data)?;
        value
            .as_object()
            .cloned()
            .map(Some)
            .ok_or_else(|| anyhow!("Agent hook file must contain a JSON object: {}", path.display()))
    }

    fn is_owned(entry: &Map<String, Value>) -> bool {
        entry.get("command").and_then(Value::as_str).is_some_and(|c| c.ends_with(TURN_HOOK_MARKER))
    }

    fn owned_entries(root: &Map<String, Value>, agent: Agent) -> Vec<Map<String, Value>> {
        let spec = agent.integration().expect("integrated agent");
        let event = spec.stop_event.unwrap_or("Stop");
        let list = match spec.hook_layout {
            HookLayout::NamedGroups => objects(root.get(AGY_TURN_GROUP).and_then(|g| g.get(event))).unwrap_or_default(),
            HookLayout::Flat => objects(root.get("hooks").and_then(|h| h.get(event))).unwrap_or_default(),
            HookLayout::MatcherGroups => objects(root.get("hooks").and_then(|h| h.get(event)))
                .unwrap_or_default()
                .iter()
                .flat_map(|g| objects(g.get("hooks")).unwrap_or_default())
                .collect(),
        };
        list.into_iter().filter(Self::is_owned).collect()
    }

    pub fn status(&self) -> Vec<TurnHookState> {
        Self::supported()
            .into_iter()
            .filter_map(|agent| {
                let url = self.context.hook(agent)?;
                let state = if !url.exists() {
                    "absent".to_string()
                } else {
                    match self.read_json(&url) {
                        Ok(Some(root)) => {
                            let owned = Self::owned_entries(&root, agent);
                            if owned.is_empty() {
                                "absent".into()
                            } else if owned.len() == 1
                                && owned[0].get("command").and_then(Value::as_str) == Some(self.command(agent).as_str())
                            {
                                "current".into()
                            } else {
                                "outdated".into()
                            }
                        }
                        Ok(None) => "absent".into(),
                        Err(_) => "unreadable".into(),
                    }
                };
                Some(TurnHookState { agent, path: display(&url), state })
            })
            .collect()
    }

    fn remove_owned(root: &mut Map<String, Value>, agent: Agent) {
        let spec = agent.integration().expect("integrated agent");
        let event = spec.stop_event.unwrap_or("Stop");
        match spec.hook_layout {
            HookLayout::NamedGroups => {
                root.remove(AGY_TURN_GROUP);
            }
            HookLayout::Flat => {
                let Some(mut hooks) = root.get("hooks").and_then(Value::as_object).cloned() else { return };
                let Some(entries) = objects(hooks.get(event)) else { return };
                let remaining: Vec<Value> = entries.into_iter().filter(|e| !Self::is_owned(e)).map(Value::Object).collect();
                if remaining.is_empty() {
                    hooks.remove(event);
                } else {
                    hooks.insert(event.into(), Value::Array(remaining));
                }
                root.insert("hooks".into(), Value::Object(hooks));
            }
            HookLayout::MatcherGroups => {
                let Some(mut hooks) = root.get("hooks").and_then(Value::as_object).cloned() else { return };
                let Some(groups) = hooks.get(event).and_then(Value::as_array).cloned() else { return };
                let mut kept: Vec<Value> = Vec::new();
                for group in groups {
                    match objects(group.get("hooks")) {
                        None => kept.push(group),
                        Some(entries) => {
                            let remaining: Vec<Value> =
                                entries.into_iter().filter(|e| !Self::is_owned(e)).map(Value::Object).collect();
                            if !remaining.is_empty() {
                                let mut copy = group.as_object().cloned().unwrap_or_default();
                                copy.insert("hooks".into(), Value::Array(remaining));
                                kept.push(Value::Object(copy));
                            }
                        }
                    }
                }
                if kept.is_empty() {
                    hooks.remove(event);
                } else {
                    hooks.insert(event.into(), Value::Array(kept));
                }
                root.insert("hooks".into(), Value::Object(hooks));
            }
        }
    }

    fn add_owned(&self, root: &mut Map<String, Value>, agent: Agent) {
        let spec = agent.integration().expect("integrated agent");
        let entry = json!({ "type": "command", "command": self.command(agent), "timeout": 5 });
        let event = spec.stop_event.unwrap_or("Stop");
        let mut hooks = root.get("hooks").and_then(Value::as_object).cloned().unwrap_or_default();
        match spec.hook_layout {
            HookLayout::NamedGroups => {
                root.insert(AGY_TURN_GROUP.into(), json!({ "enabled": true, event: [entry] }));
                return;
            }
            HookLayout::Flat => {
                let mut list = hooks.get(event).and_then(Value::as_array).cloned().unwrap_or_default();
                list.push(entry);
                hooks.insert(event.into(), Value::Array(list));
            }
            HookLayout::MatcherGroups => {
                let mut list = hooks.get(event).and_then(Value::as_array).cloned().unwrap_or_default();
                list.push(json!({ "matcher": "*", "hooks": [entry] }));
                hooks.insert(event.into(), Value::Array(list));
            }
        }
        root.insert("hooks".into(), Value::Object(hooks));
    }

    /// Adds or removes Fugue's Stop hook for each supported agent whose hook file exists or whose
    /// agent is detected; one line per agent (`AgentTurnHookInstaller.change`).
    pub fn change(&self, install: bool, agents: Option<Vec<Agent>>) -> Result<Vec<String>> {
        let supported = Self::supported();
        let mut lines = Vec::new();
        for agent in agents.unwrap_or_else(|| supported.clone()) {
            if !supported.contains(&agent) {
                continue;
            }
            let Some(url) = self.context.hook(agent) else { continue };
            let exists = url.exists();
            if !(exists || (install && self.context.detected(agent))) {
                lines.push(format!("{}: skipped (not installed)", agent.display_name()));
                continue;
            }
            validate_scoped(&url, &self.context.root, "Hook path is outside its selected scope")?;
            let mut root = self.read_json(&url)?.unwrap_or_default();
            Self::remove_owned(&mut root, agent);
            if install {
                self.add_owned(&mut root, agent);
                if agent.integration().is_some_and(|s| s.hook_layout == HookLayout::Flat) && !exists {
                    root.insert("version".into(), json!(1));
                }
            }
            if exists {
                let backup = PathBuf::from(format!("{}.fugue-backup", url.display()));
                let _ = std::fs::remove_file(&backup);
                std::fs::copy(&url, &backup)?;
            }
            write_atomic(&url, &encode_json(&Value::Object(root), false))?;
            lines.push(format!(
                "{}: {} ({})",
                agent.display_name(),
                if install { "Stop hook installed" } else { "Stop hook removed" },
                url.display()
            ));
        }
        Ok(lines)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_home(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir()
            .join(format!("fugue-integrations-{tag}-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        // The same path the installer reads (macOS: /var → /private/var).
        std::fs::canonicalize(&dir).unwrap()
    }

    fn context(root: &Path, cli: Cli) -> Context {
        Context {
            root: root.to_path_buf(),
            project: false,
            cli,
            platform: Platform::current(),
            path_env: Some(String::new()),
        }
    }

    fn app_cli() -> Cli {
        Cli::App(PathBuf::from("/Applications/Fugue.app/Contents/Resources/bin/fugue"))
    }

    fn state<'a>(report: &'a Report, agent: Agent, kind: &str) -> &'a str {
        let h = report.harnesses.iter().find(|h| h.id == agent).unwrap();
        &h.items.iter().find(|i| i.kind == kind).unwrap().state
    }

    #[test]
    fn hook_commands_are_the_terminals_for_its_cli() {
        let home = temp_home("cmd");
        // The app's own CLI is only on macOS.
        let on_mac = || Context { platform: Platform::MacOS, ..context(&home, app_cli()) };
        let installer = Installer::new(on_mac());
        assert_eq!(
            installer.hook_command(Agent::Claude, false),
            "/bin/sh -c ''\\''/Applications/Fugue.app/Contents/Resources/bin/fugue'\\'' __internal session-start --agent claude --feature-session-naming=false 2>/dev/null || true' # fugue-managed-session-start-v1"
        );
        assert_eq!(
            installer.hook_command(Agent::Cursor, true),
            "/bin/sh -c ''\\''/Applications/Fugue.app/Contents/Resources/bin/fugue'\\'' __internal session-start --agent cursor --feature-session-naming=true 2>/dev/null || printf '\\''{}\\n'\\''' # fugue-managed-session-start-v1"
        );
        let turn = TurnHookInstaller { context: on_mac() };
        assert_eq!(
            turn.command(Agent::Agy),
            "/bin/sh -c 'cat >/dev/null 2>&1; [ -n \"${FUGUE_PANE-}\" ] && '\\''/Applications/Fugue.app/Contents/Resources/bin/fugue'\\'' block call agent_hook --args '\\''{\"agent\":\"agy\",\"event\":\"Stop\"}'\\'' >/dev/null 2>&1; printf '\\''{\"decision\":\"stop\"}\\n'\\''' # fugue-managed-turn-hook-v1"
        );
        let stub = String::from_utf8(installer.stub(true)).unwrap();
        assert!(stub.contains("else '/Applications/Fugue.app/Contents/Resources/bin/fugue' __internal skill --feature-session-naming=true; fi"));
        assert!(stub.contains(SKILL_MARKER));
        let _ = std::fs::remove_dir_all(home);
    }

    #[test]
    fn server_cli_hooks_call_the_binary_directly_on_every_platform() {
        let home = temp_home("srv");
        let mut ctx = context(&home, Cli::Server(vec!["/opt/fugue/fugue-server".into(), "ctl".into()]));
        ctx.platform = Platform::Linux;
        assert_eq!(
            Installer::new(ctx.clone()).hook_command(Agent::Codex, false),
            "'/opt/fugue/fugue-server' 'ctl' __internal session-start --agent codex --feature-session-naming=false # fugue-managed-session-start-v1"
        );
        ctx.cli = Cli::Server(vec!["C:\\Users\\me\\AppData\\Local\\Fugue\\fugue-server.exe".into(), "ctl".into()]);
        ctx.platform = Platform::Windows;
        assert_eq!(
            TurnHookInstaller { context: ctx.clone() }.command(Agent::Cursor),
            "C:/Users/me/AppData/Local/Fugue/fugue-server.exe ctl __internal agent-hook --agent cursor --event Stop # fugue-managed-turn-hook-v1"
        );
        ctx.cli = Cli::Server(vec!["C:\\Program Files\\Fugue\\fugue.exe".into()]);
        assert!(Installer::new(ctx).hook_command(Agent::Claude, false).starts_with("\"C:/Program Files/Fugue/fugue.exe\" __internal"));
        let _ = std::fs::remove_dir_all(home);
    }

    #[test]
    fn install_status_and_remove_in_a_temp_home_keep_foreign_hooks() {
        let home = temp_home("install");
        // Claude and Cursor are installed (their folders exist); Claude has a hook of its own.
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        std::fs::create_dir_all(home.join(".cursor")).unwrap();
        std::fs::write(
            home.join(".claude/settings.json"),
            r#"{"model":"opus","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo mine"}]}]}}"#,
        )
        .unwrap();
        let installer = Installer::new(context(&home, app_cli()));
        let before = installer.status();
        assert_eq!(state(&before, Agent::Claude, "skill"), "missing");
        assert_eq!(state(&before, Agent::Claude, "hook"), "missing");
        assert!(before.harnesses.iter().find(|h| h.id == Agent::Claude).unwrap().detected);
        assert!(!before.harnesses.iter().find(|h| h.id == Agent::Codex).unwrap().detected);

        let dry = installer.change(true, None, true, false, None).unwrap();
        assert!(dry.dry_run);
        assert!(!home.join(".claude/skills/fugue/SKILL.md").exists());

        let report = installer.change(true, None, false, false, Some(true)).unwrap();
        assert!(!report.has_conflicts(), "{:?}", report.steps);
        let changes: Vec<(String, String)> = report
            .steps
            .iter()
            .map(|s| (s.harnesses.iter().map(|a| a.id()).collect::<Vec<_>>().join(","), s.change.clone()))
            .collect();
        assert!(changes.contains(&("claude".into(), "created".into())), "{changes:?}");
        assert!(changes.contains(&("cursor".into(), "created".into())), "{changes:?}");

        let after = installer.status();
        for agent in [Agent::Claude, Agent::Cursor] {
            assert_eq!(state(&after, agent, "skill"), "current", "{agent:?}");
            assert_eq!(state(&after, agent, "hook"), "current", "{agent:?}");
            assert!(after.harnesses.iter().find(|h| h.id == agent).unwrap().session_naming);
        }
        let settings: Value = serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap()).unwrap();
        assert_eq!(settings["model"], "opus");
        let groups = settings["hooks"]["SessionStart"].as_array().unwrap();
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0]["hooks"][0]["command"], "echo mine");
        let cursor: Value = serde_json::from_slice(&std::fs::read(home.join(".cursor/hooks.json")).unwrap()).unwrap();
        assert_eq!(cursor["version"], 1);
        assert_eq!(cursor["hooks"]["sessionStart"][0]["timeout"], 5);
        let text = String::from_utf8(std::fs::read(home.join(".claude/settings.json")).unwrap()).unwrap();
        assert!(text.contains("\"model\" : \"opus\""), "{text}");

        // Turning tab naming off rewrites both; installing again changes nothing.
        installer.change(true, None, false, false, Some(false)).unwrap();
        let again = installer.change(true, None, false, false, None).unwrap();
        assert!(again.steps.iter().all(|s| s.change == "unchanged"), "{:?}", again.steps);
        assert!(!installer.status().harnesses.iter().any(|h| h.session_naming));

        let removed = installer.change(false, None, false, false, None).unwrap();
        assert!(removed.steps.iter().any(|s| s.change == "removed"));
        assert!(!home.join(".claude/skills/fugue").exists());
        let settings: Value = serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap()).unwrap();
        assert_eq!(settings["hooks"]["SessionStart"].as_array().unwrap().len(), 1);
        let gone = installer.status();
        assert_eq!(state(&gone, Agent::Claude, "skill"), "missing");
        assert_eq!(state(&gone, Agent::Cursor, "hook"), "missing");
        let _ = std::fs::remove_dir_all(home);
    }

    #[cfg(unix)]
    fn settings(home: &Path, file: &str) -> Value {
        serde_json::from_slice(&std::fs::read(home.join(file)).unwrap()).unwrap()
    }

    /// The switch connects the status lines, "update" does for who had it on before, and off gives
    /// back what was there.
    #[cfg(unix)]
    #[test]
    fn status_lines_are_part_of_the_integration() {
        const CLAUDE: &str = ".claude/settings.json";
        const AGY: &str = ".gemini/antigravity-cli/settings.json";
        for users in [None, Some(json!({"type": "command", "command": "~/bar.sh | head -1", "padding": 0}))] {
            let home = temp_home("statusline");
            std::fs::create_dir_all(home.join(".claude")).unwrap();
            std::fs::create_dir_all(home.join(".gemini/antigravity-cli")).unwrap();
            let mut before = json!({"model": "opus", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "theirs"}]}]}});
            if let Some(users) = &users {
                before["statusLine"] = users.clone();
            }
            std::fs::write(home.join(CLAUDE), before.to_string()).unwrap();
            let installer = Installer::new(context(&home, app_cli()));

            // On before Fugue connected status lines: they are missing, which offers the update.
            installer.change(true, None, false, false, None).unwrap();
            assert_eq!(settings(&home, CLAUDE).get("statusLine"), users.as_ref());
            let old = installer.status();
            assert_eq!((state(&old, Agent::Claude, "hook"), state(&old, Agent::Claude, STATUS_LINE), state(&old, Agent::Agy, STATUS_LINE)), ("current", "missing", "missing"));
            assert!(old.harnesses.iter().all(|h| [Agent::Claude, Agent::Agy].contains(&h.id) || h.items.len() == 2));

            // At once with the hooks, in one file, as on a new machine.
            installer.change(false, None, false, false, None).unwrap();
            let report = installer.change_all(true, None, false, false, None).unwrap();
            assert!(!report.has_conflicts() && report.steps.iter().filter(|s| s.kind == STATUS_LINE && s.change == "created").count() == 2, "{:?}", report.steps);
            let on = installer.status();
            for agent in [Agent::Claude, Agent::Agy] {
                assert_eq!((state(&on, agent, "hook"), state(&on, agent, STATUS_LINE)), ("current", "current"), "{agent:?}");
            }
            let claude = settings(&home, CLAUDE);
            assert_eq!((&claude["model"], &claude["hooks"]["Stop"]), (&before["model"], &before["hooks"]["Stop"]));
            let command = claude["statusLine"]["command"].as_str().unwrap();
            assert_eq!(status_line::original(command), Some(users.as_ref().map(|u| u["command"].as_str().unwrap().to_string())));
            assert_eq!(claude["statusLine"].get("padding"), users.as_ref().map(|u| &u["padding"]));
            assert_eq!(settings(&home, AGY)["statusLine"]["stack_with_default"], true);
            let again = installer.change_all(true, None, false, false, None).unwrap();
            assert!(again.steps.iter().all(|s| s.change == "unchanged"), "{:?}", again.steps);

            // Another Fugue: out of date, and updated without wrapping twice.
            let moved = Installer::new(context(&home, Cli::Server(vec!["/opt/fugue-server".into(), "ctl".into()])));
            assert_eq!(state(&moved.status(), Agent::Claude, STATUS_LINE), "outdated");
            moved.change_all(true, None, false, false, None).unwrap();
            assert_eq!(state(&moved.status(), Agent::Claude, STATUS_LINE), "current");

            moved.change_all(false, None, false, false, None).unwrap();
            assert_eq!(settings(&home, CLAUDE), before);
            assert_eq!(settings(&home, AGY), json!({}));
            let _ = std::fs::remove_dir_all(home);
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_status_line_that_is_off_or_not_fugues_to_read_is_left_alone() {
        let home = temp_home("statusline-off");
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        let installer = Installer::new(context(&home, app_cli()));
        for theirs in [json!({"type": "command", "enabled": false, "command": "mine"}), json!({"type": "prompt", "command": "mine"}), json!("mine")] {
            std::fs::write(home.join(".claude/settings.json"), json!({"statusLine": theirs}).to_string()).unwrap();
            let report = installer.change_all(true, None, false, false, None).unwrap();
            let step = report.steps.iter().find(|s| s.kind == STATUS_LINE).unwrap();
            assert!(!report.has_conflicts() && step.change == "skipped" && step.reason.is_some());
            assert_eq!(settings(&home, ".claude/settings.json")["statusLine"], theirs);
            assert_eq!(state(&installer.status(), Agent::Claude, STATUS_LINE), "disabled");
            installer.change_all(false, None, false, false, None).unwrap();
        }
        // What cannot be read is said once for the file, not for its hooks and its status line.
        std::fs::write(home.join(".claude/settings.json"), "[1]").unwrap();
        let report = installer.change_all(true, Some(vec![Agent::Claude]), false, false, None).unwrap();
        assert_eq!(report.steps.iter().filter(|s| s.change == "unreadable").count(), 1, "{:?}", report.steps);
        // Not in a project, and not on Windows.
        let elsewhere = |project, platform| Installer::new(Context { project, platform, ..context(&home, app_cli()) });
        for installer in [elsewhere(true, Platform::current()), elsewhere(false, Platform::Windows)] {
            assert!(installer.status().harnesses.iter().all(|h| h.items.iter().all(|i| i.kind != STATUS_LINE)));
        }
        let _ = std::fs::remove_dir_all(home);
    }

    #[test]
    fn a_foreign_skill_is_left_alone_unless_forced_and_bad_json_is_unreadable() {
        let home = temp_home("foreign");
        std::fs::create_dir_all(home.join(".claude/skills/fugue")).unwrap();
        std::fs::write(home.join(".claude/skills/fugue/SKILL.md"), "someone else's").unwrap();
        std::fs::write(home.join(".claude/settings.json"), "[1,2]").unwrap();
        let installer = Installer::new(context(&home, app_cli()));
        let report = installer.change(true, Some(vec![Agent::Claude]), false, false, None).unwrap();
        assert!(report.has_conflicts());
        assert_eq!(report.steps[0].change, "foreign");
        assert_eq!(report.steps[1].change, "unreadable");
        assert_eq!(std::fs::read_to_string(home.join(".claude/skills/fugue/SKILL.md")).unwrap(), "someone else's");
        let status = installer.status();
        assert_eq!(state(&status, Agent::Claude, "skill"), "foreign");
        assert_eq!(state(&status, Agent::Claude, "hook"), "unreadable");
        std::fs::write(home.join(".claude/settings.json"), "{}").unwrap();
        let forced = installer.change(true, Some(vec![Agent::Claude]), false, true, None).unwrap();
        assert!(!forced.has_conflicts(), "{:?}", forced.steps);
        assert_eq!(state(&installer.status(), Agent::Claude, "skill"), "current");
        let _ = std::fs::remove_dir_all(home);
    }

    #[test]
    fn agy_named_groups_and_shared_agents_skill() {
        let home = temp_home("agy");
        std::fs::create_dir_all(home.join(".gemini/config")).unwrap();
        std::fs::write(
            home.join(".gemini/config/hooks.json"),
            r#"{"island":{"enabled":true,"SessionStart":[{"type":"command","command":"island"}]}}"#,
        )
        .unwrap();
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        std::fs::create_dir_all(home.join(".cursor")).unwrap();
        let installer = Installer::new(context(&home, app_cli()));
        let report = installer.change(true, None, false, false, None).unwrap();
        // Codex and Cursor share `.agents/skills/fugue`: one step for both.
        let shared = report.steps.iter().find(|s| s.kind == "skill" && s.harnesses.len() == 2).unwrap();
        assert_eq!(shared.harnesses, [Agent::Codex, Agent::Cursor]);
        let hooks: Value = serde_json::from_slice(&std::fs::read(home.join(".gemini/config/hooks.json")).unwrap()).unwrap();
        assert_eq!(hooks["island"]["SessionStart"][0]["command"], "island");
        assert_eq!(hooks[AGY_HOOK_GROUP]["enabled"], true);
        let status = installer.status();
        assert_eq!(state(&status, Agent::Agy, "hook"), "current");
        assert_eq!(state(&status, Agent::Codex, "hook"), "current");
        installer.change(false, None, false, false, None).unwrap();
        let hooks: Value = serde_json::from_slice(&std::fs::read(home.join(".gemini/config/hooks.json")).unwrap()).unwrap();
        assert!(hooks.get(AGY_HOOK_GROUP).is_none());
        assert_eq!(hooks["island"]["SessionStart"][0]["command"], "island");
        let _ = std::fs::remove_dir_all(home);
    }

    /// `~/.claude` and `~/.gemini` with their own links to the skill of Codex and Cursor, in every
    /// way a link can be made, and all of it installed by an older Fugue.
    #[cfg(unix)]
    fn linked_home(tag: &str, link: &str) -> PathBuf {
        use std::os::unix::fs::symlink;
        let home = temp_home(tag);
        for dir in [".claude/skills", ".codex", ".cursor", ".gemini/config/skills", ".gemini/antigravity-cli"] {
            std::fs::create_dir_all(home.join(dir)).unwrap();
        }
        std::fs::write(home.join(".claude/settings.json"), r#"{"model":"opus","statusLine":{"type":"command","command":"~/bar.sh"}}"#).unwrap();
        let old = Installer::new(context(&home, Cli::App(PathBuf::from("/old/Fugue.app/Contents/Resources/bin/fugue"))));
        assert!(!old.change_all(true, None, false, false, Some(true)).unwrap().has_conflicts());
        let shared = home.join(".agents/skills/fugue");
        for (skills, up) in [(home.join(".claude/skills"), "../.."), (home.join(".gemini/config/skills"), "../../..")] {
            std::fs::remove_dir_all(skills.join("fugue")).unwrap();
            match link {
                "absolute" => symlink(&shared, skills.join("fugue")).unwrap(),
                "relative" => symlink(format!("{up}/.agents/skills/fugue"), skills.join("fugue")).unwrap(),
                "folder" => {
                    std::fs::remove_dir(&skills).unwrap();
                    symlink(home.join(".agents/skills"), &skills).unwrap();
                }
                _ => {
                    std::fs::create_dir(skills.join("fugue")).unwrap();
                    symlink(shared.join("SKILL.md"), skills.join("fugue/SKILL.md")).unwrap();
                }
            }
        }
        home
    }

    #[cfg(unix)]
    fn links(home: &Path) -> Vec<PathBuf> {
        let ways = [".claude/skills", ".claude/skills/fugue", ".claude/skills/fugue/SKILL.md", ".gemini/config/skills", ".gemini/config/skills/fugue", ".gemini/config/skills/fugue/SKILL.md"];
        ways.iter().filter_map(|way| std::fs::read_link(home.join(way)).ok()).collect()
    }

    /// The states of the agents here, without the agent that has none.
    fn states(report: &Report) -> Vec<&str> {
        let mut states: Vec<&str> = report.harnesses.iter().filter(|h| h.detected).flat_map(|h| &h.items).map(|i| i.state.as_str()).collect();
        states.sort();
        states.dedup();
        states
    }

    #[cfg(unix)]
    #[test]
    fn a_skill_linked_to_another_agents_is_that_one() {
        for link in ["absolute", "relative", "folder", "file"] {
            let home = linked_home("shared", link);
            let made = links(&home);
            assert_eq!(made.len(), 2, "{link}");
            let shared = home.join(".agents/skills/fugue/SKILL.md");
            let installer = Installer::new(context(&home, app_cli()));
            assert_eq!(states(&installer.status()), ["outdated"], "{link}");

            let update = installer.change_all(true, None, false, false, None).unwrap();
            assert!(!update.has_conflicts(), "{link}: {:?}", update.steps);
            let skills: Vec<_> = update.steps.iter().filter(|s| s.kind == "skill").collect();
            assert_eq!((skills.len(), skills[0].change.as_str(), skills[0].harnesses.len()), (1, "updated", 4), "{link}: {skills:?}");
            assert_eq!(states(&installer.status()), ["current"], "{link}");
            assert_eq!(std::fs::read(&shared).unwrap(), installer.stub(true), "{link}");
            let again = installer.change_all(true, None, false, false, None).unwrap();
            assert!(again.steps.iter().all(|s| s.change == "unchanged"), "{link}: {:?}", again.steps);

            // One agent off: the others keep the skill, whichever of them has the link.
            for off in [vec![Agent::Claude], vec![Agent::Codex, Agent::Cursor]] {
                let report = installer.change_all(false, Some(off.clone()), false, false, None).unwrap();
                assert!(!report.has_conflicts() && report.steps.iter().any(|s| s.kind == "skill" && s.change == "skipped" && s.reason.is_some()), "{link} {off:?}: {:?}", report.steps);
                assert!(off.iter().all(|a| state(&installer.status(), *a, "hook") == "missing"), "{link} {off:?}");
                assert!(shared.exists(), "{link} {off:?}");
            }
            // All of them off, and on again.
            assert!(!installer.change_all(false, None, false, false, None).unwrap().has_conflicts(), "{link}");
            assert_eq!(states(&installer.status()), ["missing"], "{link}");
            assert!(!shared.exists() && links(&home) == made, "{link}");
            assert!(!installer.change_all(true, None, false, false, None).unwrap().has_conflicts(), "{link}");
            assert_eq!(states(&installer.status()), ["current"], "{link}");
            assert_eq!(links(&home), made, "{link}");
            assert_eq!(settings(&home, ".claude/settings.json")["model"], "opus");
            let _ = std::fs::remove_dir_all(home);
        }
    }

    /// Only Claude Code is here, and its skill is a link to where Codex would have one: nobody else
    /// writes that, or needs it kept.
    #[cfg(unix)]
    #[test]
    fn a_skill_linked_to_an_absent_agents_is_installed_and_removed_there() {
        let home = temp_home("alone");
        std::fs::create_dir_all(home.join(".claude/skills")).unwrap();
        std::os::unix::fs::symlink("../../.agents/skills/fugue", home.join(".claude/skills/fugue")).unwrap();
        let installer = Installer::new(context(&home, app_cli()));
        assert_eq!(state(&installer.status(), Agent::Claude, "skill"), "missing");
        assert!(!installer.change_all(true, None, false, false, None).unwrap().has_conflicts());
        assert_eq!(states(&installer.status()), ["current"]);
        assert!(!home.join(".codex").exists());
        installer.change_all(false, Some(vec![Agent::Claude]), false, false, None).unwrap();
        assert_eq!(states(&installer.status()), ["missing"]);
        assert!(!home.join(".agents/skills/fugue").exists() && home.join(".claude/skills/fugue").is_symlink());
        let _ = std::fs::remove_dir_all(home);
    }

    #[cfg(unix)]
    #[test]
    fn a_skill_linked_elsewhere_is_the_users_own() {
        for there in [Some("mine"), Some(SKILL_MARKER), None] {
            let (home, elsewhere) = (temp_home("own"), temp_home("dotfiles"));
            std::fs::create_dir_all(home.join(".claude/skills")).unwrap();
            std::fs::create_dir_all(home.join(".codex")).unwrap();
            let theirs = elsewhere.join("fugue/SKILL.md");
            if let Some(text) = there {
                std::fs::create_dir_all(theirs.parent().unwrap()).unwrap();
                std::fs::write(&theirs, text).unwrap();
            }
            std::os::unix::fs::symlink(elsewhere.join("fugue"), home.join(".claude/skills/fugue")).unwrap();
            let installer = Installer::new(context(&home, app_cli()));
            for (install, force) in [(true, false), (true, true), (false, false), (true, false)] {
                let report = installer.change_all(install, None, false, force, None).unwrap();
                assert!(!report.has_conflicts(), "{:?}", report.steps);
                let step = report.steps.iter().find(|s| s.kind == "skill" && s.harnesses == [Agent::Claude]).unwrap();
                assert!(step.change == "skipped" && step.reason.is_some());
                assert_eq!(std::fs::read_to_string(&theirs).ok().as_deref(), there);
                assert!(home.join(".claude/skills/fugue").is_symlink());
                let status = installer.status();
                let others = if install { "current" } else { "missing" };
                assert_eq!((state(&status, Agent::Claude, "skill"), state(&status, Agent::Claude, "hook"), state(&status, Agent::Codex, "skill")), ("linked", others, others));
            }
            let _ = std::fs::remove_dir_all(home);
            let _ = std::fs::remove_dir_all(elsewhere);
        }
    }

    /// Each file is written whole or not at all, and one that cannot be stops no other.
    #[cfg(unix)]
    #[test]
    fn a_file_that_cannot_be_written_stops_no_other() {
        use std::os::unix::fs::PermissionsExt;
        let home = temp_home("locked");
        let claude = home.join(".claude");
        for dir in [".claude/skills", ".codex", ".cursor"] {
            std::fs::create_dir_all(home.join(dir)).unwrap();
        }
        std::fs::write(claude.join("settings.json"), "{\"model\": \"opus\"}").unwrap();
        let lock = |mode| std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(mode)).unwrap();
        lock(0o500);
        let installer = Installer::new(context(&home, app_cli()));
        let report = installer.change_all(true, None, false, false, None).unwrap();
        lock(0o700);
        let failed: Vec<_> = report.steps.iter().filter(|s| s.change == "failed").map(|s| (s.harnesses.clone(), s.kind.as_str(), s.problem)).collect();
        assert_eq!(failed, [(vec![Agent::Claude], "hook", Some("access")), (vec![Agent::Claude], STATUS_LINE, Some("access"))]);
        assert!(report.has_conflicts());
        assert_eq!(std::fs::read_to_string(claude.join("settings.json")).unwrap(), "{\"model\": \"opus\"}");
        let status = installer.status();
        assert_eq!((state(&status, Agent::Claude, "skill"), state(&status, Agent::Claude, "hook"), state(&status, Agent::Claude, STATUS_LINE)), ("current", "missing", "missing"));
        for agent in [Agent::Codex, Agent::Cursor] {
            assert_eq!((state(&status, agent, "skill"), state(&status, agent, "hook")), ("current", "current"), "{agent:?}");
        }
        // Read again just before it is written: a change of the user's in between is kept.
        let edit = |before: &str| Edit { path: claude.join("settings.json"), before: Some(before.into()), after: Some("{}".into()) };
        assert_eq!(problem(&installer.apply(&edit("{}")).unwrap_err()), "changed");
        installer.apply(&edit("{\"model\": \"opus\"}")).unwrap();
        std::fs::write(claude.join("settings.json"), "{broken").unwrap();
        let report = installer.change_all(true, Some(vec![Agent::Claude]), false, false, None).unwrap();
        assert_eq!(report.steps.iter().filter_map(|s| s.problem).collect::<Vec<_>>(), ["format"], "{:?}", report.steps);
        let _ = std::fs::remove_dir_all(home);
    }

    /// The settings file itself, or the agent's folder, behind a link: the hooks are left alone and
    /// say why.
    #[cfg(unix)]
    #[test]
    fn symlinked_configuration_is_left_unchanged() {
        let home = temp_home("link");
        let elsewhere = temp_home("elsewhere");
        std::os::unix::fs::symlink(&elsewhere, home.join(".claude")).unwrap();
        let installer = Installer::new(context(&home, app_cli()));
        let report = installer.change(true, Some(vec![Agent::Claude]), false, false, None).unwrap();
        let changes: Vec<_> = report.steps.iter().map(|s| (s.kind.as_str(), s.change.as_str(), s.problem)).collect();
        assert_eq!(changes, [("skill", "skipped", None), ("hook", "unreadable", Some("link"))]);
        assert!(std::fs::read_dir(&elsewhere).unwrap().next().is_none());
        let _ = std::fs::remove_dir_all(home);
        let _ = std::fs::remove_dir_all(elsewhere);
    }

    #[test]
    fn turn_hooks_install_status_and_remove() {
        let home = temp_home("turn");
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        std::fs::create_dir_all(home.join(".cursor")).unwrap();
        std::fs::write(home.join(".cursor/hooks.json"), r#"{"version":1,"hooks":{"stop":[{"command":"theirs"}]}}"#).unwrap();
        let turn = TurnHookInstaller { context: context(&home, app_cli()) };
        assert_eq!(TurnHookInstaller::supported(), [Agent::Claude, Agent::Codex, Agent::Agy, Agent::Cursor]);
        let lines = turn.change(true, None).unwrap();
        assert!(lines.iter().any(|l| l.starts_with("Codex: skipped")), "{lines:?}");
        let states: Vec<_> = turn.status().into_iter().map(|s| (s.agent, s.state)).collect();
        assert!(states.contains(&(Agent::Claude, "current".to_string())));
        assert!(states.contains(&(Agent::Cursor, "current".to_string())));
        assert!(states.contains(&(Agent::Codex, "absent".to_string())));
        assert!(home.join(".cursor/hooks.json.fugue-backup").exists());
        let claude: Value = serde_json::from_slice(&std::fs::read(home.join(".claude/settings.json")).unwrap()).unwrap();
        assert_eq!(claude["hooks"]["Stop"][0]["matcher"], "*");
        turn.change(false, None).unwrap();
        let cursor: Value = serde_json::from_slice(&std::fs::read(home.join(".cursor/hooks.json")).unwrap()).unwrap();
        assert_eq!(cursor["hooks"]["stop"].as_array().unwrap().len(), 1);
        assert_eq!(cursor["hooks"]["stop"][0]["command"], "theirs");
        let _ = std::fs::remove_dir_all(home);
    }

    #[test]
    fn the_skill_template_is_the_terminals() {
        assert!(SKILL_TEMPLATE.contains("{{FUGUE_CLI}}"));
        assert!(SKILL_TEMPLATE.contains("{{SESSION_NAMING}}"));
        assert!(SKILL_TEMPLATE.contains(SKILL_MARKER));
    }

    #[test]
    fn json_is_written_like_foundation() {
        let v = json!({"b": [1, {"x": "a/b"}], "a": true});
        assert_eq!(
            String::from_utf8(encode_json(&v, true)).unwrap(),
            "{\n  \"a\" : true,\n  \"b\" : [\n    1,\n    {\n      \"x\" : \"a\\/b\"\n    }\n  ]\n}\n"
        );
        assert!(String::from_utf8(encode_json(&v, false)).unwrap().contains("\"a/b\""));
    }
}
