//! The `agent.*` requests (feature `agent_launch.v1`).
//!
//! - `agent.catalog {agents?, models?, refresh?, block_id?}`: the agents on this server's machine.
//!   Codex's models are those of the provider its config names (`model_provider`, in its entry
//!   too); with `block_id`, of the provider the Codex conversation in that tab runs on.
//! - `agent.launch {agent | command_id, cwd?, target, model?, effort?, permission_mode?, resume_id?,
//!   resume_args?, prompt?, prompt_delivery?, fast_mode?, speed?, skip_update_check?, agy_settings?,
//!   label?, session_label?, focus?, dry_run?, env?, require_cwd?, trust_folder?}`: starts it in a
//!   new session, tab or split (`env {NAME: value}` prefixes the command, e.g. the Feishu
//!   scheduler's `TZ`; `require_cwd: true` refuses a missing `cwd` instead of starting in home,
//!   `fs_rpc`; `trust_folder: true` answers the agent's "trust this folder?" (`folder_trust`)).
//!   Codex and TRAE are attached to the hosted app-server (`app_server/`) when the server hosts
//!   it, `dry_run` lines too (they are typed into this server's shells, which carry the token).
//!   A Codex model of the provider its config named before gives way to one the present provider
//!   has: `model_replaced {asked, used}` in the answer (`models::codex_model_instead`).
//!   `command_id` starts a registered command instead (`own_commands`), or nothing ([`launch`]).
//! - `agent.commands.*`: the registered commands (`own_commands`, `own_command_probe`).
//! - `agent.integrations.status|install|uninstall {root?, project?, cli?, agents?, dry_run?,
//!   force?, session_naming?, component?}`: the Fugue skill and hooks, and the wrapper around the
//!   agents' status lines that tells their quota. `component`: only the skill and session hooks
//!   (`session`) or the turn hooks (`turn_hooks`).

use super::agents::Agent;
use super::command::{self, LaunchOptions, Prompt};
use super::integrations::{Cli, Context, Installer, TurnHookInstaller};
use super::locate::{self, LocateEnv};
use super::models::{self, Prober};
use super::own_commands::OwnCommand;
use super::shell::{CommandLine, ShellKind, Word};
use crate::state::{BlockActor, ServerState};
use crate::state_dirs::Platform;
use anyhow::{anyhow, bail, Result};
use fugue_conversations::lf;
use fugue_conversations::own_command::OwnCommandError;
use fugue_protocol::AgentId;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Answers an `agent.*` method; None for any other.
pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> Option<Result<Value>> {
    Some(match method {
        "agent.catalog" => catalog(state, params),
        "agent.quota" => quota(state, params),
        "agent.launch" => launch(state, params),
        "agent.integrations.status" => integrations_status(params),
        "agent.integrations.install" => integrations_change(params, true),
        "agent.integrations.uninstall" => integrations_change(params, false),
        _ => return super::own_commands::dispatch(state, method, params).or_else(|| super::own_command_probe::dispatch(state, method, params)),
    })
}

fn str_arg<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str)
}

fn bool_arg(params: &Value, key: &str) -> Option<bool> {
    params.get(key).and_then(Value::as_bool)
}

fn agents_arg(params: &Value) -> Result<Option<Vec<Agent>>> {
    let Some(list) = params.get("agents") else { return Ok(None) };
    if list.is_null() {
        return Ok(None);
    }
    let arr = list.as_array().ok_or_else(|| anyhow!("agents must be a list of agent ids"))?;
    let mut out = Vec::new();
    for v in arr {
        let raw = v.as_str().ok_or_else(|| anyhow!("agents must be a list of agent ids"))?;
        let agent = Agent::parse(raw).ok_or_else(|| anyhow!("unknown agent: {raw}"))?;
        if !out.contains(&agent) {
            out.push(agent);
        }
    }
    Ok(Some(out))
}

fn platform_id(p: Platform) -> &'static str {
    match p {
        Platform::MacOS => "macos",
        Platform::Linux => "linux",
        Platform::Windows => "windows",
    }
}

// MARK: - agent.quota

/// Read-only local account quota query (`agent_quota.v1`). Optional `agents: [string]` filters the
/// returned map; unsupported agents are silently excluded so no quota data is ever returned for
/// them.
fn quota(state: &Arc<ServerState>, params: &Value) -> Result<Value> {
    let filter: Option<Vec<String>> = match params.get("agents") {
        None | Some(Value::Null) => None,
        Some(Value::Array(arr)) => {
            let mut out = Vec::with_capacity(arr.len());
            for v in arr {
                let raw = v.as_str().ok_or_else(|| anyhow!("agents must be a list of agent ids"))?;
                out.push(raw.to_string());
            }
            Some(out)
        }
        Some(_) => bail!("agents must be a list of agent ids"),
    };
    let response = state.query_agent_quota(filter.as_deref());
    Ok(serde_json::to_value(response)?)
}

// MARK: - agent.catalog

fn catalog(state: &Arc<ServerState>, params: &Value) -> Result<Value> {
    let wanted = agents_arg(params)?.unwrap_or_else(|| Agent::ALL.to_vec());
    let with_models = bool_arg(params, "models").unwrap_or(true);
    let refresh = bool_arg(params, "refresh").unwrap_or(false);
    let prober = Arc::new(Prober::new(LocateEnv::current()));
    let provider = str_arg(params, "block_id")
        .filter(|_| with_models && wanted.contains(&Agent::Codex))
        .and_then(|id| codex_provider_of(state, id));
    // Each agent's CLI is asked at once; agy alone can take 18 seconds.
    let handles: Vec<_> = wanted
        .iter()
        .map(|agent| {
            let (agent, prober, provider) = (*agent, Arc::clone(&prober), provider.clone());
            std::thread::spawn(move || agent_entry(agent, &prober, with_models, refresh, provider.as_deref()))
        })
        .collect();
    let agents: Vec<Value> = handles.into_iter().filter_map(|h| h.join().ok()).collect();
    Ok(json!({
        "platform": platform_id(Platform::current()),
        "shell": ShellKind::platform_default().id(),
        "efforts": command::EFFORT_ORDER,
        "agents": agents,
    }))
}

/// The provider the Codex conversation in a tab runs on: its hosted thread's log, else the log
/// found for its process. None for another agent's tab and one without a conversation yet.
fn codex_provider_of(state: &Arc<ServerState>, block_id: &str) -> Option<String> {
    use fugue_conversations::codex_lookup::{codex_data_dir, find_rollout, rollout_provider};
    let block = state.get_block(block_id)?;
    let hosted = state.app_server_if_started().and_then(|h| h.tracker(&block.id)).and_then(|t| t.thread_id().map(String::from));
    let hosted = hosted.and_then(|thread| {
        let sessions = codex_data_dir("codex", |name| std::env::var_os(name))?.join("sessions");
        rollout_provider(&find_rollout(&sessions, &thread.to_lowercase())?)
    });
    hosted.or_else(|| fugue_conversations::dual_track::codex_block_provider(&block.snapshot()))
}

/// `codex_provider`: the provider to list Codex's models for, else the one its config names.
fn agent_entry(agent: Agent, prober: &Prober, with_models: bool, refresh: bool, codex_provider: Option<&str>) -> Value {
    let executable = agent
        .executables()
        .iter()
        .find_map(|name| prober.resolve(name).map(|p| (name, p)));
    let mut entry = json!({
        "id": agent.id(),
        "display_name": agent.display_name(),
        "option_label": agent.option_label(),
        "command": agent.launch_executable(),
        "installed": executable.is_some(),
        "executable": executable.as_ref().map(|(_, p)| p.to_string_lossy().into_owned()),
        "supports_model": agent.supports_model(),
        "supports_resume": agent.supports_resume(),
        "supports_prompt": agent.supports_prompt(),
        "supports_fast_mode": agent.supports_fast_mode(),
        "integration": agent.integration().is_some(),
        "permission_modes": agent.permission_modes(),
        "default_permission_mode": "default",
    });
    if with_models {
        let found = if agent == Agent::Codex {
            let (provider, found) = models::discover_codex_cached(prober, codex_provider, refresh);
            entry["model_provider"] = json!(provider);
            found
        } else {
            models::discover_cached(agent, prober, refresh)
        };
        entry["capabilities"] = json!({
            "default": models::capability(agent, "", &found.models),
            "custom": models::capability(agent, "__custom__", &found.models),
        });
        entry["models_live"] = json!(found.live);
        entry["models"] = json!(found.models);
    }
    entry
}

// MARK: - agent.launch

#[derive(Debug, Clone, PartialEq)]
pub enum Target {
    NewSession,
    NewWindow { session_id: String },
    Split { block_id: String, direction: String, ratio: f64 },
    /// A terminal that is there, at its shell's prompt or on the way to its first one: for a
    /// registered command alone. With `wait: false` the answer comes before the command is checked
    /// ([`start_in_terminal`]).
    Block { block_id: String },
}

/// `"new_session"`, or `{"kind"|"type": "new_window", "session_id"}` /
/// `{"kind": "split", "block_id", "direction"?, "ratio"?}` / `{"kind": "block", "block_id"}`; the ids may also sit beside `target`.
pub fn parse_target(params: &Value) -> Result<Target> {
    let raw = params.get("target").cloned().unwrap_or(json!("new_session"));
    let (kind, fields) = match &raw {
        Value::String(s) => (s.clone(), params.clone()),
        Value::Object(o) => {
            let kind = o
                .get("kind")
                .or_else(|| o.get("type"))
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("target needs a kind: new_session, new_window or split"))?
                .to_string();
            let mut merged = params.as_object().cloned().unwrap_or_default();
            for (k, v) in o {
                merged.insert(k.clone(), v.clone());
            }
            (kind, Value::Object(merged))
        }
        _ => bail!("target must be new_session, new_window or split"),
    };
    Ok(match kind.as_str() {
        "new_session" | "session" => Target::NewSession,
        "new_window" | "window" | "tab" => Target::NewWindow {
            session_id: str_arg(&fields, "session_id")
                .ok_or_else(|| anyhow!("new_window needs session_id"))?
                .to_string(),
        },
        "split" => Target::Split {
            block_id: str_arg(&fields, "block_id")
                .ok_or_else(|| anyhow!("split needs block_id"))?
                .to_string(),
            direction: str_arg(&fields, "direction").unwrap_or("right").to_string(),
            ratio: fields
                .get("ratio")
                .and_then(Value::as_f64)
                .map(|r| if r > 1.0 { r / 100.0 } else { r })
                .unwrap_or(0.5),
        },
        "block" => Target::Block {
            block_id: str_arg(&fields, "block_id").ok_or_else(|| anyhow!("block needs block_id"))?.to_string(),
        },
        other => bail!("unknown target {other:?}: use new_session, new_window, split or block"),
    })
}

pub fn launch_options(params: &Value) -> Result<LaunchOptions> {
    let resume_args = match params.get("resume_args") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(a)) => a
            .iter()
            .map(|v| v.as_str().map(String::from).ok_or_else(|| anyhow!("resume_args must be strings")))
            .collect::<Result<_>>()?,
        Some(_) => bail!("resume_args must be a list of strings"),
    };
    Ok(LaunchOptions {
        model: str_arg(params, "model").map(String::from),
        effort: str_arg(params, "effort").map(String::from),
        fast_mode: bool_arg(params, "fast_mode").unwrap_or(false),
        speed: str_arg(params, "speed").map(String::from),
        permission_mode: str_arg(params, "permission_mode").map(String::from).or_else(|| {
            bool_arg(params, "skip_permissions").filter(|b| *b).map(|_| "bypass".to_string())
        }),
        resume_id: str_arg(params, "resume_id").map(String::from),
        resume_args,
        prompt: None,
        skip_update_check: bool_arg(params, "skip_update_check").unwrap_or(false),
        joins_daemon: false,
        agy_settings: str_arg(params, "agy_settings").map(String::from),
        executable: None,
        agent_command: fugue_conversations::agent_command::normalized(str_arg(params, "agent_command").unwrap_or(""))?,
    })
}

/// `command_id` (`agent_commands.v1`): starts a registered command (`own_commands`) for its agent,
/// `agent` left out or the same. It is checked first (`own_command_probe::verify`): when it is gone
/// or not what is registered, the request fails with an `OwnCommandError`, no terminal is made
/// and nothing, the prompt least of all, is given to any agent.
pub fn launch(state: &Arc<ServerState>, params: &Value) -> Result<Value> {
    let own = match str_arg(params, "command_id") {
        Some(id) => Some(state.own_commands().get(id).ok_or(OwnCommandError::NotRegistered)?),
        None => None,
    };
    let agent = match (str_arg(params, "agent"), &own) {
        (Some(raw), own) => {
            let agent = Agent::parse(raw).ok_or_else(|| anyhow!("unknown agent: {raw}"))?;
            if own.as_ref().is_some_and(|own| own.agent != agent) {
                bail!("the command is not registered for {}", agent.display_name());
            }
            agent
        }
        (None, Some(own)) => own.agent,
        (None, None) => bail!("agent required"),
    };
    let mut opts = launch_options(params)?;
    if let Some(own) = &own {
        opts.agent_command = Some(own.command.clone());
    }
    let dry_run = bool_arg(params, "dry_run").unwrap_or(false);
    let target = if dry_run { None } else { Some(parse_target(params)?) };
    // `require_cwd: true`: a missing folder is an error before anything starts (`fs_rpc`).
    let mut cwd = if dry_run { None } else { crate::fs_rpc::required_cwd(params)?.filter(|c| !c.is_empty()) };
    // The block's shell: `shell_command` (argv) when given, else the server's default shell.
    let shell_command: Option<Vec<String>> = params.get("shell_command").and_then(Value::as_array).map(|a| {
        a.iter().filter_map(|v| v.as_str().map(String::from)).collect()
    });
    let shell = match str_arg(params, "shell") {
        Some(raw) => ShellKind::parse(raw).ok_or_else(|| anyhow!("shell must be posix, powershell or cmd"))?,
        None => match shell_command.as_ref().and_then(|c| c.first()) {
            Some(program) => ShellKind::from_program(program),
            None => ShellKind::platform_default(),
        },
    };
    if let Some(Target::Block { block_id }) = &target {
        let own = own.as_ref().ok_or_else(|| anyhow!("a terminal that is there takes a registered command (command_id) only"))?;
        let block = state.get_block(block_id).ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        let waits = bool_arg(params, "wait") != Some(false);
        if !(if waits { block.shell_in_front() } else { block.takes_a_command() }) {
            bail!("the terminal is running something else");
        }
        cwd = Some(block.snapshot().cwd);
        if !waits {
            if str_arg(params, "prompt").is_some() {
                bail!("a launch with a prompt is waited for");
            }
            let (session_id, window_id) = block.placement();
            start_in_terminal(state, Arc::clone(&block), own.clone(), opts, shell, prompt_fallback(params));
            return Ok(json!({
                "agent": agent.id(),
                "agent_command": { "id": own.id, "name": own.display_name() },
                "session_id": session_id,
                "window_id": window_id,
                "block_id": block.id,
            }));
        }
    }
    if let Some(own) = &own {
        let folder = if dry_run { given_cwd(params) } else { cwd.clone() };
        super::own_command_probe::verify(own, folder.as_deref().map(Path::new))?;
    }
    let prompt = str_arg(params, "prompt").map(str::trim).filter(|p| !p.is_empty());
    if let Some(prompt) = prompt {
        let inline = str_arg(params, "prompt_delivery") == Some("inline") || shell == ShellKind::Cmd;
        opts.prompt = Some(if inline || !agent.supports_prompt() {
            Prompt::Inline(prompt.to_string())
        } else {
            let text = command::prompt_argument(agent, prompt);
            Prompt::File(super::prompt_store::write_prompt(&state.state_dir.join("launch-prompts"), &text)?)
        });
    }
    let env = LocateEnv::current();
    // The user's command, and another CODEX_HOME, have a config of their own; a conversation reopened
    // keeps its provider.
    let own_config = opts.agent_command.is_some() || opts.resume_id.is_some() || params["env"].get("CODEX_HOME").is_some();
    let mut model_replaced = Value::Null;
    if agent == Agent::Codex && !own_config {
        if let Some((asked, model)) = models::codex_model_instead(&Prober::new(env.clone()), opts.model.as_deref()) {
            tracing::info!(%asked, used = %model.id, "Codex's provider changed: started on a model it has");
            model_replaced = json!({ "asked": asked, "used": model.id });
            take_model(&mut opts, &model);
        }
    }
    // A Codex that ended with its terminal (Fugue quit or crashed) leaves its conversation open in
    // Codex's background process for a while, or for as long as a turn runs there.
    opts.joins_daemon = agent == Agent::Codex && opts.resume_id.as_deref().is_some_and(|id| open_in_codex_daemon(id, params));
    // Cursor types `agent` where only that link of its CLI is installed.
    opts.executable = Some(agent.launch_executable_in(|name| locate::resolve(name, &env).is_some()));
    let mut built = command::build(agent, &opts)?;
    apply_env(&mut built.line, params)?;
    let line = built.line.render(shell);
    let mut result = json!({
        "agent": agent.id(),
        "command_line": line,
        "argv": built.line.argv(),
        "env": built.line.env.iter().map(|(k, v)| json!([k, v])).collect::<Vec<_>>(),
        "shell": shell.id(),
        "ignored": built.ignored,
    });
    if !model_replaced.is_null() {
        result["model_replaced"] = model_replaced;
    }
    if let Some(own) = &own {
        result["agent_command"] = json!({ "id": own.id, "name": own.display_name() });
    }
    // The app-server runs the agent's own CLI, not the account or gateway the user's command
    // is for.
    let hosted_url = || {
        if opts.agent_command.is_some() || opts.joins_daemon { None } else { hosted_url(state, agent, params) }
    };
    let Some(target) = target else {
        // The line is for this server's own shells, whose terminals carry the token: attached to
        // the hosted app-server as a real launch would be, in `cwd` when the caller names one
        // (else the proxy gives the thread the folder of the terminal the line runs in).
        let cwd = given_cwd(params);
        if let Some(url) = hosted_url() {
            if crate::app_server::rewrite::attach_line(&mut built.line, &url, cwd.as_deref()) {
                result["command_line"] = json!(built.line.render(shell));
                result["argv"] = json!(built.line.argv());
                result["app_server"] = json!(url);
            }
        }
        result["dry_run"] = json!(true);
        return Ok(result);
    };

    let label = str_arg(params, "label").map(String::from).filter(|l| !l.trim().is_empty());
    let focus = bool_arg(params, "focus").unwrap_or(true);
    let feishu_route = crate::feishu_routes::NewTabRoute::from_params(params)?;
    let cols = params.get("cols").and_then(Value::as_u64).map(|n| n.min(u16::MAX as u64) as u16).unwrap_or(80);
    let rows = params.get("rows").and_then(Value::as_u64).map(|n| n.min(u16::MAX as u64) as u16).unwrap_or(24);
    let (session_id, window_id, block_id) = match target {
        Target::NewSession => {
            let session_label = str_arg(params, "session_label").map(String::from);
            let snap = state.create_session(session_label, cwd, shell_command, cols, rows)?;
            let window = snap.windows.first().ok_or_else(|| anyhow!("the new session has no tab"))?;
            let block = window.blocks.first().ok_or_else(|| anyhow!("the new tab has no terminal"))?;
            if let Some(label) = &label {
                state.set_window_label(&window.window_id, label.clone())?;
            }
            (snap.session_id.clone(), window.window_id.clone(), block.block_id.clone())
        }
        Target::NewWindow { session_id } => {
            let block = state.new_window(Some(&session_id), label, cwd, shell_command, focus, cols, rows)?;
            // A tab someone opens (Deck's launcher, the Web Shell) inherits its session's
            // default Feishu group; the bridge's own launches pass `feishu_route: "none"`.
            crate::feishu_routes::apply_to_new_tab(state, &block, &feishu_route, false);
            (block.session_id, block.window_id, block.block_id)
        }
        Target::Split { block_id, direction, ratio } => {
            let block = state.split_block(&block_id, &direction, ratio, cwd, shell_command, label, focus)?;
            (block.session_id, block.window_id, block.block_id)
        }
        Target::Block { block_id } => {
            let block = state.get_block(&block_id).ok_or_else(|| anyhow!("the terminal has closed"))?;
            let (session_id, window_id) = block.placement();
            (session_id, window_id, block.id.clone())
        }
    };
    let block = state.get_block(&block_id).ok_or_else(|| anyhow!("the new terminal closed at once"))?;
    // Codex and TRAE run on the app-server the server hosts (`app_server/`), in the block's folder.
    let mut line = line;
    let launched_as = opts.agent_command.is_some().then(|| AgentId::from_id(agent.id()));
    if let Some(own) = &own {
        block.begin_command_run(state, own, &opts);
    }
    if let Some(url) = hosted_url() {
        let cwd = block.snapshot().cwd;
        if crate::app_server::rewrite::attach_line(&mut built.line, &url, Some(&cwd)) {
            line = built.line.render(shell);
            result["command_line"] = json!(line);
            result["argv"] = json!(built.line.argv());
            result["app_server"] = json!(url);
        }
    }
    if let Some(prompt) = prompt {
        block.last_prompt.set(prompt);
    }
    if bool_arg(params, "trust_folder") == Some(true) {
        block.folder_trust.ask_nothing();
    }
    type_at_first_prompt(state, block, line, prompt_fallback(params), launched_as);
    result["session_id"] = json!(session_id);
    result["window_id"] = json!(window_id);
    result["block_id"] = json!(block_id);
    Ok(result)
}

/// `model` in place of the one asked for, with what it has of the effort and speed picked for that.
fn take_model(opts: &mut LaunchOptions, model: &models::ModelOption) {
    opts.model = Some(model.id.clone());
    if opts.effort.as_ref().is_some_and(|e| !model.efforts.contains(e)) {
        opts.effort = model.default_effort.clone();
    }
    if opts.speed.as_ref().is_some_and(|s| s != "default" && !model.speeds.iter().any(|t| t.id == *s)) {
        opts.speed = None;
    }
    opts.fast_mode &= model.supports_fast_mode;
}

fn prompt_fallback(params: &Value) -> Duration {
    params.get("first_prompt_fallback_ms").and_then(Value::as_u64).map_or(Duration::from_secs(5), Duration::from_millis)
}

/// Reopens `opts.resume_id` (or starts anew) with the registered command `own` in `block`, a
/// terminal that is there: checked and typed on a thread of its own, as a client may bring back
/// many at once. When it does not check out the terminal only says why, and the block's
/// `agent_command` has it (`own_command_run`); the usual command is not started.
pub fn start_in_terminal(state: &Arc<ServerState>, block: Arc<BlockActor>, own: OwnCommand, opts: LaunchOptions, shell: ShellKind, fallback: Duration) {
    block.begin_command_run(state, &own, &opts);
    let state = Arc::clone(state);
    let _ = std::thread::Builder::new().name("agent-command-start".into()).spawn(move || {
        let cwd = block.snapshot().cwd;
        let opts = LaunchOptions { agent_command: Some(own.command.clone()), ..opts };
        let built = super::own_command_probe::verify(&own, Some(Path::new(&cwd)))
            .and_then(|()| command::build(own.agent, &opts).map_err(|_| OwnCommandError::DidNotStart));
        match built {
            Ok(built) => type_at_first_prompt(&state, block, built.line.render(shell), fallback, Some(AgentId::from_id(own.agent.id()))),
            Err(error) => {
                block.fail_command_run(&state, &error, true);
                let line = not_started_line(own.agent, opts.resume_id.as_deref(), &error, shell).render(shell);
                type_at_first_prompt(&state, block, line, fallback, None);
            }
        }
    });
}

/// A line that only says why the registered command was not started, and how to go on by hand. It
/// prints nothing: typed, it is read already.
fn not_started_line(agent: Agent, resume_id: Option<&str>, error: &OwnCommandError, shell: ShellKind) -> CommandLine {
    let name = agent.display_name();
    let text = match resume_id.map(|id| agent.resume_words(id)) {
        Some(resume) => lf!("Fugue: this %@ conversation was not reopened with its registered command. %@ To reopen it by hand, start it the way you did, adding %@", name, error.text(), resume),
        None => lf!("Fugue: %@ was not started with its registered command. %@", name, error.text()),
    };
    let nothing = match shell {
        ShellKind::Posix => ":",
        ShellKind::PowerShell => "$null =",
        ShellKind::Cmd => "rem",
    };
    CommandLine { env: Vec::new(), words: vec![Word::Raw(nothing.into()), Word::Quoted(text)] }
}

/// `cwd` as a caller of a dry run names it: the folder its terminal is in.
fn given_cwd(params: &Value) -> Option<String> {
    str_arg(params, "cwd").filter(|c| !c.trim().is_empty()).map(|raw| {
        crate::fs_rpc::expand_path(raw, crate::fs_rpc::home_dir().as_deref())
            .map(|p| crate::fs_rpc::path_string(&p))
            .unwrap_or_else(|_| raw.to_string())
    })
}

/// Whether Codex's background process has conversation `id` open, in the launch's `CODEX_HOME`
/// (`env`) or the server's own. Unknown on Windows, where a process's open files are not read: no.
fn open_in_codex_daemon(id: &str, params: &Value) -> bool {
    let dir = params["env"]["CODEX_HOME"]
        .as_str()
        .filter(|home| !home.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| fugue_agents::titles::TitleDirs::from_env(|name| std::env::var_os(name)).codex);
    dir.is_some_and(|dir| {
        fugue_agents::titles::codex::daemon_holds_thread(&fugue_conversations::codex_lookup::PtyProbe, &dir, id.trim())
    })
}

/// The hosted app-server endpoint Codex or TRAE runs on (for the data directory `env` names,
/// e.g. `CODEX_HOME`); None for other agents and when the server hosts none.
fn hosted_url(state: &Arc<ServerState>, agent: Agent, params: &Value) -> Option<String> {
    let provider = crate::app_server::Provider::parse(agent.id())?;
    let home = provider
        .home_env()
        .and_then(|var| params.get("env").and_then(|e| e.get(var)).and_then(Value::as_str))
        .map(std::path::PathBuf::from);
    state.app_server().url_for(provider, home)
}

/// `env {NAME: value}`: variables set for the agent's command only, before the agent's own (the
/// Feishu scheduler passes the task's `TZ`, as the Mac app's launcher prefixed it).
fn apply_env(line: &mut super::shell::CommandLine, params: &Value) -> Result<()> {
    let Some(extra) = params.get("env") else { return Ok(()) };
    if extra.is_null() {
        return Ok(());
    }
    let Some(extra) = extra.as_object() else { bail!("env must be an object of strings") };
    let mut pairs: Vec<(String, String)> = Vec::new();
    for (name, value) in extra {
        let valid = !name.is_empty()
            && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
            && !name.starts_with(|c: char| c.is_ascii_digit());
        if !valid {
            bail!("invalid environment variable name: {name:?}");
        }
        let Some(value) = value.as_str() else { bail!("env values must be strings") };
        pairs.push((name.clone(), value.to_string()));
    }
    line.env.splice(0..0, pairs);
    Ok(())
}

const PROMPT_MARK: &[u8] = b"\x1b]133;A";
/// How long a shell still busy with its startup keeps the command waiting for its prompt.
const FIRST_PROMPT_LIMIT: Duration = Duration::from_secs(120);

/// Types `line` and Return once the block's shell draws its first prompt (OSC 133;A from Fugue's
/// shell integration), so it runs with the user's own PATH and the shell stays when it exits.
/// A shell without the integration gets it after `fallback`, once the shell itself is in the
/// foreground (`TerminalPane.typeAtFirstPrompt`). At once when it is at its prompt already. `launched_as`: the agent a command of the
/// user's own starts, for a program whose name does not say.
pub fn type_at_first_prompt(state: &Arc<ServerState>, block: Arc<BlockActor>, line: String, fallback: Duration, launched_as: Option<AgentId>) {
    let state = Arc::clone(state);
    let mut rx = block.subscribe_raw();
    let started = Instant::now();
    let _ = std::thread::Builder::new()
        .name("agent-launch-type".into())
        .spawn(move || {
            let mut tail: Vec<u8> = Vec::new();
            loop {
                if block.at_prompt() {
                    break;
                }
                match rx.try_recv() {
                    Ok(bytes) => {
                        tail.extend_from_slice(&bytes);
                        if tail.windows(PROMPT_MARK.len()).any(|w| w == PROMPT_MARK) {
                            break;
                        }
                        let keep = tail.len().saturating_sub(PROMPT_MARK.len());
                        tail.drain(..keep);
                        continue;
                    }
                    Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => continue,
                    Err(tokio::sync::broadcast::error::TryRecvError::Closed) => return,
                    Err(tokio::sync::broadcast::error::TryRecvError::Empty) => {}
                }
                if block.is_closed() {
                    return;
                }
                let elapsed = started.elapsed();
                if elapsed >= fallback {
                    let snap = block.snapshot();
                    if snap.exited.is_some() {
                        return;
                    }
                    if snap.foreground_group == snap.pid || snap.foreground_group <= 0 {
                        break;
                    }
                    if elapsed >= FIRST_PROMPT_LIMIT {
                        block.fail_command_run(&state, &OwnCommandError::DidNotStart, false);
                        block.folder_trust.done();
                        return;
                    }
                }
                std::thread::sleep(Duration::from_millis(30));
            }
            if let Some(agent) = launched_as {
                block.note_launched_as(&state, agent);
            }
            let _ = block.write_input(format!("{line}\r").as_bytes());
            super::folder_trust::answer(&block);
        });
}

// MARK: - agent.integrations.*

fn integration_context(params: &Value) -> Result<Context> {
    let project = bool_arg(params, "project").unwrap_or(false);
    let root = match str_arg(params, "root").filter(|r| !r.is_empty()) {
        Some(r) => PathBuf::from(r),
        None if project => bail!("a project install needs root (the project folder)"),
        None => locate::home_dir().ok_or_else(|| anyhow!("this machine has no home folder (HOME/USERPROFILE)"))?,
    };
    if !root.is_absolute() {
        bail!("root must be an absolute path");
    }
    let root = std::fs::canonicalize(&root).unwrap_or(root);
    let cli = match str_arg(params, "cli").filter(|c| !c.is_empty()) {
        Some(path) => Cli::App(PathBuf::from(path)),
        None => Cli::server_default(),
    };
    Ok(Context {
        root,
        project,
        cli,
        platform: Platform::current(),
        path_env: std::env::var("PATH").ok(),
    })
}

fn integrations_status(params: &Value) -> Result<Value> {
    let context = integration_context(params)?;
    let mut report = serde_json::to_value(Installer::new(context.clone()).status())?;
    report["turn_hooks"] = serde_json::to_value(TurnHookInstaller { context }.status())?;
    Ok(report)
}

fn integrations_change(params: &Value, install: bool) -> Result<Value> {
    let context = integration_context(params)?;
    let agents = agents_arg(params)?;
    match str_arg(params, "component").unwrap_or("all") {
        component @ ("all" | "session" | "skill") => {
            let dry_run = bool_arg(params, "dry_run").unwrap_or(false);
            let force = bool_arg(params, "force").unwrap_or(false);
            if force && !install {
                bail!("force applies to install only");
            }
            let naming = bool_arg(params, "session_naming");
            if naming.is_some() && !install {
                bail!("session_naming applies to install only");
            }
            let installer = Installer::new(context);
            let report = match component {
                "all" => installer.change_all(install, agents, dry_run, force, naming)?,
                _ => installer.change(install, agents, dry_run, force, naming)?,
            };
            let mut value = serde_json::to_value(&report)?;
            value["status"] = serde_json::to_value(installer.status())?;
            Ok(value)
        }
        "turn_hooks" => {
            let installer = TurnHookInstaller { context };
            let lines = installer.change(install, agents)?;
            Ok(json!({ "lines": lines, "turn_hooks": installer.status() }))
        }
        other => bail!("unknown component {other:?}: use session or turn_hooks, or none for the skill, session hooks and status line"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn targets_parse_from_strings_and_objects() {
        assert_eq!(parse_target(&json!({})).unwrap(), Target::NewSession);
        assert_eq!(
            parse_target(&json!({ "target": "new_window", "session_id": "session:A" })).unwrap(),
            Target::NewWindow { session_id: "session:A".into() }
        );
        assert_eq!(
            parse_target(&json!({ "target": { "kind": "split", "block_id": "block:B", "direction": "down", "ratio": 30 } })).unwrap(),
            Target::Split { block_id: "block:B".into(), direction: "down".into(), ratio: 0.3 }
        );
        assert!(parse_target(&json!({ "target": "new_window" })).is_err());
        assert!(parse_target(&json!({ "target": { "kind": "elsewhere" } })).is_err());
    }

    #[test]
    fn env_prefixes_the_command_for_each_shell() {
        let mut line = super::super::shell::CommandLine { env: Vec::new(), words: Vec::new() };
        apply_env(&mut line, &json!({"env": {"TZ": "Asia/Shanghai"}})).unwrap();
        assert_eq!(line.env, vec![("TZ".to_string(), "Asia/Shanghai".to_string())]);
        assert!(line.render(ShellKind::Posix).starts_with("TZ="));
        assert!(line.render(ShellKind::PowerShell).starts_with("$env:TZ = "));
        assert!(apply_env(&mut line, &json!({"env": {"BAD NAME": "x"}})).is_err());
        assert!(apply_env(&mut line, &json!({"env": {"N": 1}})).is_err());
        apply_env(&mut line, &json!({})).unwrap();
    }

    #[test]
    fn why_a_command_was_not_started_is_a_line_that_prints_nothing() {
        let error = OwnCommandError::Missing { word: "it's $HOME; `gone`".into() };
        let line = |shell| not_started_line(Agent::Codex, Some("t-1"), &error, shell).render(shell);
        assert!(line(ShellKind::PowerShell).starts_with("$null = '") && line(ShellKind::Cmd).starts_with("rem \""), "{} {}", line(ShellKind::PowerShell), line(ShellKind::Cmd));
        #[cfg(unix)]
        for shell in ["/bin/sh", "/bin/bash", "/bin/zsh"].iter().filter(|s| Path::new(s).exists()) {
            let ran = std::process::Command::new(shell).args(["-c", &line(ShellKind::Posix)]).output().unwrap();
            assert!(ran.status.success() && ran.stdout.is_empty() && ran.stderr.is_empty(), "{shell}: {ran:?}");
        }
    }

    #[test]
    fn options_take_skip_permissions_as_bypass() {
        let opts = launch_options(&json!({ "skip_permissions": true, "resume_args": ["--model", "x"] })).unwrap();
        assert_eq!(opts.permission_mode.as_deref(), Some("bypass"));
        assert_eq!(opts.resume_args, ["--model", "x"]);
        assert!(launch_options(&json!({ "resume_args": "x" })).is_err());
    }
}
