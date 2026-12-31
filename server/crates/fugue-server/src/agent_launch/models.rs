//! The models (and their reasoning efforts) each agent offers, read from the agent's own CLI on
//! the server's machine, with the lists the clients fell back to when the CLI says nothing.
//!
//! Ported from the Feishu launcher's live catalog (`AgentModelCatalog.discoverCatalogAsync` and
//! its parsers in `apps/macos/Sources/Terminal/FeishuAgentLauncher.swift`); TRAE's `models --json` comes from
//! Fugue Agents (`DeckModelCatalog.discover`).

use super::agents::Agent;
use super::codex_provider::{self, Configured};
use super::command::{is_safe_effort, is_safe_model_id, split_antigravity_embedded_effort, EFFORT_ORDER};
use super::locate::{self, LocateEnv};
use super::shell::posix;
use crate::state_dirs::Platform;
use parking_lot::Mutex;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ModelOption {
    pub id: String,
    pub label: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub description: String,
    pub efforts: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    pub is_default: bool,
    pub supports_fast_mode: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_window: Option<i64>,
    /// The service tiers ("speeds") the model offers besides the standard one, as Codex lists them
    /// (`service_tiers`: Fast is `priority`). Empty for every other agent.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub speeds: Vec<SpeedTier>,
    /// The tier the model runs on when none is asked for (`default_service_tier`); None: standard.
    pub default_speed: Option<String>,
}

/// One of a model's service tiers (`agent.catalog`'s `speeds`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SpeedTier {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub description: String,
}

/// Whether `id` may go into a command line or a request as a service tier.
pub fn is_safe_speed(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

/// A Codex models entry's tiers and default tier (`service_tiers`, `default_service_tier`; the
/// app-server's `model/list` names them in camelCase).
fn speeds_of(row: &Value) -> (Vec<SpeedTier>, Option<String>) {
    let tiers = row.get("service_tiers").or_else(|| row.get("serviceTiers")).and_then(Value::as_array).cloned().unwrap_or_default();
    let mut seen = BTreeSet::new();
    let speeds: Vec<SpeedTier> = tiers
        .iter()
        .filter_map(|t| {
            let id = str_of(t, "id").map(str::trim).filter(|id| is_safe_speed(id) && *id != "default")?;
            if !seen.insert(id.to_string()) {
                return None;
            }
            let name = str_of(t, "name").map(str::trim).filter(|n| !n.is_empty()).unwrap_or(id);
            Some(SpeedTier {
                id: id.to_string(),
                name: name.to_string(),
                description: str_of(t, "description").map(str::trim).unwrap_or("").to_string(),
            })
        })
        .collect();
    let default = row
        .get("default_service_tier")
        .or_else(|| row.get("defaultServiceTier"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| is_safe_speed(id))
        .map(String::from);
    (speeds, default)
}

impl ModelOption {
    fn new(id: &str, label: &str, efforts: &[&str]) -> Self {
        Self {
            id: id.to_string(),
            label: label.to_string(),
            description: String::new(),
            efforts: efforts.iter().map(|s| s.to_string()).collect(),
            default_effort: None,
            is_default: false,
            supports_fast_mode: false,
            context_window: None,
            speeds: Vec::new(),
            default_speed: None,
        }
    }
    fn default_model(mut self) -> Self {
        self.is_default = true;
        self
    }
    fn fast(mut self, fast: bool) -> Self {
        self.supports_fast_mode = fast;
        self
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Discovery {
    pub models: Vec<ModelOption>,
    /// Read from the CLI now, not a built-in list.
    pub live: bool,
}

/// What a selection allows when it is not a listed model (`AgentModelCatalog.capability`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Capability {
    pub efforts: Vec<String>,
    pub supports_fast_mode: bool,
}

// MARK: - Running a CLI

pub struct RunOutput {
    pub stdout: String,
    pub success: bool,
    pub timed_out: bool,
}

pub struct RunRequest<'a> {
    pub executable: &'a Path,
    pub args: &'a [&'a str],
    pub stdin: Option<String>,
    pub env: Vec<(String, String)>,
    pub search_path: String,
    pub timeout: Duration,
    /// Ends the run as soon as the output so far satisfies it.
    pub stop_when: Option<&'a (dyn Fn(&str) -> bool + Sync)>,
    /// Ends the run as soon as this is satisfied, asked with the child's pid.
    pub watch: Option<&'a (dyn Fn(u32) -> bool + Sync)>,
    /// Without `stdin`: the child waits for input that never comes, instead of having none.
    pub hold_stdin: bool,
    pub cwd: Option<&'a Path>,
}

impl<'a> RunRequest<'a> {
    pub fn new(executable: &'a Path, args: &'a [&'a str], search_path: &str, timeout: Duration) -> Self {
        Self {
            executable,
            args,
            stdin: None,
            env: Vec::new(),
            search_path: search_path.to_string(),
            timeout,
            stop_when: None,
            watch: None,
            hold_stdin: false,
            cwd: None,
        }
    }
}

/// Runs a CLI with no colour or terminal, killing it at `timeout`.
pub fn run(req: RunRequest<'_>) -> Option<RunOutput> {
    run_with_session(req, false)
}

#[cfg(unix)]
fn kill_process_group(pid: u32) {
    let pgid = pid as libc::pid_t;
    if pgid > 0 {
        // Child ran `setsid()`, so `-pgid` terminates the shell + wrapper + CLI subtree.
        // Daemons spawned by user rc files that detach into their own session stay untouched.
        unsafe {
            libc::kill(-pgid, libc::SIGKILL);
        }
    }
}

#[cfg(not(unix))]
fn kill_process_group(_pid: u32) {}

fn kill_child(child: &mut std::process::Child, process_group: bool) {
    if process_group {
        kill_process_group(child.id());
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// Never log raw stdout from this runner: shell probes may include user rc output.
pub(super) fn run_with_session(req: RunRequest<'_>, new_session: bool) -> Option<RunOutput> {
    let mut cmd = Command::new(req.executable);
    cmd.args(req.args)
        .env("PATH", &req.search_path)
        .env("NO_COLOR", "1")
        .env("CLICOLOR", "0")
        .env("TERM", "dumb")
        .stdin(if req.stdin.is_some() || req.hold_stdin { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for (k, v) in &req.env {
        cmd.env(k, v);
    }
    if let Some(cwd) = req.cwd {
        cmd.current_dir(cwd);
    }
    #[cfg(unix)]
    if new_session {
        use std::os::unix::process::CommandExt;
        // SAFETY: `setsid()` / `setpgid(0, 0)` are async-signal-safe; detaching from any
        // controlling tty keeps interactive shells from stopping on `SIGTTOU`.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() == -1 {
                    libc::setpgid(0, 0);
                }
                Ok(())
            });
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let mut child = cmd.spawn().ok()?;
    let child_pid = child.id();
    // (A held stdin stays open in `child` until it has ended.)
    if let Some(text) = req.stdin {
        if let Some(mut stdin) = child.stdin.take() {
            std::thread::spawn(move || {
                let _ = stdin.write_all(text.as_bytes());
            });
        }
    }
    let collected = Arc::new(Mutex::new(Vec::<u8>::new()));
    let mut stdout = child.stdout.take()?;
    let sink = Arc::clone(&collected);
    let (reader_done_tx, reader_done_rx) = std::sync::mpsc::channel::<()>();
    std::thread::spawn(move || {
        let mut buf = [0u8; 16384];
        loop {
            match stdout.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => sink.lock().extend_from_slice(&buf[..n]),
            }
        }
        let _ = reader_done_tx.send(());
    });
    let deadline = Instant::now() + req.timeout;
    let mut timed_out = false;
    let mut stopped_early = false;
    let status = loop {
        if let Some(stop) = req.stop_when {
            let text = String::from_utf8_lossy(&collected.lock()).into_owned();
            if stop(&text) {
                stopped_early = true;
                kill_child(&mut child, new_session);
                break None;
            }
        }
        if req.watch.is_some_and(|watch| watch(child_pid)) {
            stopped_early = true;
            kill_child(&mut child, new_session);
            break None;
        }
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {}
            Err(_) => break None,
        }
        if Instant::now() >= deadline {
            timed_out = true;
            kill_child(&mut child, new_session);
            break None;
        }
        std::thread::sleep(Duration::from_millis(25));
    };
    if !timed_out && !stopped_early {
        // Bound waiting for pipe EOF to the remaining timeout (and stop immediately once
        // `stop_when` matches, e.g. END marker arrived while an rc background job holds stdout).
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            let step = remaining.min(Duration::from_millis(25));
            match reader_done_rx.recv_timeout(step) {
                Ok(()) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    if let Some(stop) = req.stop_when {
                        let text = String::from_utf8_lossy(&collected.lock()).into_owned();
                        if stop(&text) {
                            if new_session {
                                kill_process_group(child_pid);
                            }
                            break;
                        }
                    }
                    if Instant::now() >= deadline {
                        if new_session {
                            kill_process_group(child_pid);
                        }
                        break;
                    }
                }
            }
        }
    } else {
        // A grandchild may hold the pipe open; take what arrived.
        std::thread::sleep(Duration::from_millis(50));
    }
    let stdout = String::from_utf8_lossy(&collected.lock()).into_owned();
    Some(RunOutput {
        stdout,
        success: stopped_early || status.is_some_and(|s| s.success()),
        timed_out,
    })
}

pub(super) fn next_probe_token() -> String {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    format!("{}_{}", std::process::id(), SEQ.fetch_add(1, Ordering::Relaxed))
}

pub(super) fn login_shell_flags(shell: &Path) -> &'static [&'static str] {
    match shell.file_name().and_then(|s| s.to_str()) {
        Some("sh" | "dash") => &["-l", "-c"],
        _ => &["-l", "-i", "-c"],
    }
}

/// One-line probe script portable across zsh, bash, and fish (note: fish interprets `\\` inside
/// single quotes; current probe args contain no backslashes). Brackets command stdout between
/// unique markers so shell rc startup/logout output is ignored.
fn build_shell_probe_script(
    name: &str,
    args: &[&str],
    stdin: Option<&str>,
    begin: &str,
    end: &str,
) -> String {
    let mut cmd = String::from(name);
    for arg in args {
        cmd.push(' ');
        cmd.push_str(&posix::quote(arg));
    }
    let body = match stdin {
        Some(input) => format!("command printf '%s' {} | {cmd}", posix::quote(input)),
        None => cmd,
    };
    format!(
        "command printf '%s\\n' {}; {body}; command printf '\\n%s\\n' {}",
        posix::quote(begin),
        posix::quote(end),
    )
}

/// Returns the text strictly after `begin` (up to `end` if present), or `None` if `begin` was
/// never printed (e.g. rc exited early or exec'd another program).
fn extract_between_markers<'a>(raw: &'a str, begin: &str, end: &str) -> Option<&'a str> {
    let pos = raw.find(begin)?;
    let mut after = &raw[pos + begin.len()..];
    if let Some(rest) = after.strip_prefix("\r\n") {
        after = rest;
    } else if let Some(rest) = after.strip_prefix('\n') {
        after = rest;
    }
    Some(match after.find(end) {
        Some(end_pos) => &after[..end_pos],
        None => after,
    })
}

// MARK: - Discovery

pub struct Prober {
    pub env: LocateEnv,
    pub search_path: String,
    /// User's login shell on Unix so aliases, functions, and profile environment apply as in a
    /// terminal; `None` on Windows (runs the resolved binary directly).
    pub shell: Option<PathBuf>,
    /// A command of the user's own (`own_commands`), run in place of the agent's name: as it is,
    /// and only by the shell, which knows its alias or function.
    pub own_command: Option<String>,
}

impl Prober {
    pub fn new(env: LocateEnv) -> Self {
        let is_current_host = env.platform == Platform::current()
            && env.home == locate::home_dir()
            && env.path == std::env::var("PATH").ok().filter(|v| !v.is_empty());
        let search_path = if is_current_host {
            crate::terminal_env::terminal_path()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|| locate::search_path_value(&env))
        } else {
            locate::search_path_value(&env)
        };
        #[cfg(unix)]
        let shell = (env.platform != Platform::Windows).then(crate::terminal_env::login_shell);
        #[cfg(not(unix))]
        let shell = None;
        Self { env, search_path, shell, own_command: None }
    }

    pub fn of_command(command: &str) -> Self {
        Self { own_command: Some(command.to_string()), ..Self::new(LocateEnv::current()) }
    }

    pub fn resolve(&self, name: &str) -> Option<PathBuf> {
        locate::resolve(name, &self.env)
    }

    /// Runs `name` through the user's login+interactive shell when installed (`resolve` gate),
    /// adding 5s to `timeout` to absorb rc startup. Falls back to the resolved binary only if
    /// the shell fails to spawn or exits without printing the begin marker — never on timeout.
    fn run_cli(
        &self,
        name: &str,
        args: &[&str],
        stdin: Option<&str>,
        timeout: Duration,
        stop_when: Option<&(dyn Fn(&str) -> bool + Sync)>,
    ) -> Option<RunOutput> {
        let own = self.own_command.as_deref();
        let exe = if own.is_none() { Some(self.resolve(name)?) } else { None };
        if let Some(shell) = &self.shell {
            let token = next_probe_token();
            let begin = format!("__FUGUE_PROBE_BEGIN_{token}__");
            let end = format!("__FUGUE_PROBE_END_{token}__");
            let script = build_shell_probe_script(own.unwrap_or(name), args, stdin, &begin, &end);
            let mut shell_args: Vec<&str> = login_shell_flags(shell).to_vec();
            shell_args.push(&script);

            let (b, e) = (begin.clone(), end.clone());
            // Stop as soon as the END marker arrives (so rc background jobs holding stdout never
            // stall the probe) or the caller's own early-stop condition is satisfied.
            let wrapped_stop = move |raw: &str| {
                raw.contains(&e)
                    || stop_when.is_some_and(|pred| extract_between_markers(raw, &b, &e).is_some_and(pred))
            };

            if let Some(mut out) = run_with_session(
                RunRequest {
                    stop_when: Some(&wrapped_stop),
                    ..RunRequest::new(shell, &shell_args, &self.search_path, timeout + Duration::from_secs(5))
                },
                true,
            ) {
                if out.timed_out {
                    return None;
                }
                if let Some(payload) = extract_between_markers(&out.stdout, &begin, &end) {
                    out.stdout = payload.to_string();
                    out.success = true;
                    return Some(out);
                }
            }
        }
        run(RunRequest {
            stdin: stdin.map(String::from),
            stop_when,
            ..RunRequest::new(&exe?, args, &self.search_path, timeout)
        })
    }

    /// The CLI's stdout when it exited successfully within `timeout`.
    pub(super) fn output(&self, name: &str, args: &[&str], timeout: f64) -> Option<String> {
        let out = self.run_cli(name, args, None, Duration::from_secs_f64(timeout), None)?;
        (out.success && !out.timed_out).then_some(out.stdout)
    }
}

const CLAUDE_LIST_MODELS_REQUEST_ID: &str = "fugue-feishu-list-models";

/// The models `agent` offers on this machine, read from its CLI.
pub fn discover(agent: Agent, prober: &Prober) -> Discovery {
    let live = |models: Vec<ModelOption>| Discovery { models, live: true };
    let fallback = Discovery { models: static_fallback(agent), live: false };
    match agent {
        Agent::Codex => discover_codex(prober, &codex_provider::read(&prober.env), None),
        Agent::Traex => {
            for args in [&["debug", "models"][..], &["debug", "models", "--bundled"][..]] {
                if let Some(m) = prober.output("traex", args, 8.0).map(|o| parse_codex(&o)).filter(|m| !m.is_empty()) {
                    return live(m);
                }
            }
            // Deck read TRAE's own listing.
            if let Some(m) = prober.output("traex", &["models", "--json"], 8.0).map(|o| parse_traex_models(&o)).filter(|m| !m.is_empty()) {
                return live(m);
            }
            fallback
        }
        Agent::Claude => {
            if let Some(models) = list_claude(prober) {
                return live(models);
            }
            let help = prober.output("claude", &["--help"], 3.0);
            Discovery { models: claude_static_catalog(help.as_deref()), live: false }
        }
        Agent::Agy => {
            let help = prober.output("agy", &["--help"], 3.0);
            prober
                .output("agy", &["models"], 18.0)
                .map(|o| parse_antigravity(&o, help.as_deref()))
                .filter(|m| !m.is_empty())
                .map(live)
                .unwrap_or(fallback)
        }
        // `cursor-agent`, else the `agent` link of its newer installs (its CLI calls itself Grok Build).
        Agent::Cursor => agent
            .executables()
            .iter()
            .find_map(|exe| prober.output(exe, &["models"], 15.0).map(|o| parse_cursor(&o)).filter(|m| !m.is_empty()))
            .map(live)
            .unwrap_or(fallback),
    }
}

/// What has Claude Code read requests from its standard input, with no hook, plugin or MCP server
/// started and no conversation kept.
pub(super) const CLAUDE_REQUESTS_ARGS: [&str; 12] = [
    "--print", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
    "--strict-mcp-config", "--no-session-persistence", "--setting-sources", "user", "--settings",
    "{\"disableAllHooks\":true,\"enabledPlugins\":{}}",
];

fn list_claude(prober: &Prober) -> Option<Vec<ModelOption>> {
    let request = json!({
        "type": "control_request",
        "request_id": CLAUDE_LIST_MODELS_REQUEST_ID,
        "request": { "subtype": "list_models" },
    })
    .to_string()
        + "\n";
    let stop = |partial: &str| parse_claude_list_models(partial).is_some_and(|m| !m.is_empty());
    let out = prober.run_cli("claude", &CLAUDE_REQUESTS_ARGS, Some(&request), Duration::from_secs(15), Some(&stop))?;
    parse_claude_list_models(&out.stdout).filter(|m| !m.is_empty())
}

/// The models `prober`'s own command lists for its `agent`: the ones of the account and provider
/// that command chooses. None when it lists none; a built-in list would be another's.
fn list_own(agent: Agent, prober: &Prober) -> Option<Vec<ModelOption>> {
    let list = |args: &[&str], timeout: f64, parse: fn(&str) -> Vec<ModelOption>| prober.output("", args, timeout).map(|o| parse(&o)).filter(|m| !m.is_empty());
    match agent {
        Agent::Claude => list_claude(prober),
        // Without `--bundled`, which lists OpenAI's whatever the provider.
        Agent::Codex => list(&["debug", "models"], 15.0, parse_codex),
        Agent::Traex => list(&["debug", "models"], 15.0, parse_codex).or_else(|| list(&["models", "--json"], 8.0, parse_traex_models)),
        Agent::Agy => list(&["models"], 18.0, |o| parse_antigravity(o, None)),
        Agent::Cursor => list(&["models"], 15.0, parse_cursor),
    }
}

/// [`list_own`], from the cache while the script or program the command names is unchanged.
pub fn list_own_cached(agent: Agent, prober: &Prober, refresh: bool) -> Option<Vec<ModelOption>> {
    let command = prober.own_command.as_deref()?;
    let word = fugue_conversations::agent_command::command_word(command).unwrap_or_default();
    let fingerprint = prober.resolve(word).map(|p| locate::fingerprint(&p)).unwrap_or_default();
    let found = kept(cache(), (agent, format!("command {command}")), fingerprint, refresh, || {
        let models = list_own(agent, prober);
        Discovery { live: models.is_some(), models: models.unwrap_or_default() }
    });
    found.live.then_some(found.models)
}

/// The models Codex offers on `asked` (a conversation's own provider), else on the provider its
/// config names.
///
/// OpenAI's are the ones in the Codex binary (`--bundled`: no network). Any other provider's are
/// read as Codex reads them for its own `/model`, without `--bundled`: from the provider's catalog
/// (`model_catalog_url`), or `model_catalog_json`. `--bundled` was asked for whatever the provider,
/// so OpenAI's models were offered on a gateway that has none of them (user report 2026-12-23).
/// When such a provider does not answer the list is empty, never OpenAI's.
fn discover_codex(prober: &Prober, config: &Configured, asked: Option<&str>) -> Discovery {
    let provider = asked.unwrap_or(&config.provider);
    let list = |args: &[&str]| prober.output("codex", args, 8.0).map(|o| parse_codex(&o)).filter(|m| !m.is_empty());
    let openai = provider == codex_provider::OPENAI;
    if !openai || config.own_catalog {
        let choose = format!("model_provider=\"{provider}\"");
        let mut args = vec!["debug", "models"];
        if provider != config.provider {
            args.splice(0..0, ["-c", choose.as_str()]);
        }
        if let Some(models) = list(&args) {
            return Discovery { models, live: true };
        }
        if !openai {
            return Discovery { models: Vec::new(), live: false };
        }
    }
    match list(&["debug", "models", "--bundled"]) {
        Some(models) => Discovery { models, live: true },
        None => Discovery { models: static_fallback(Agent::Codex), live: false },
    }
}

/// Discoveries kept per agent (Codex's: per provider) until its CLI changes (`fingerprint`).
type Cache = Mutex<HashMap<(Agent, String), (String, Discovery)>>;

fn cache() -> &'static Cache {
    static CACHE: OnceLock<Cache> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// `discover`, from the cache while the agent's CLI is unchanged unless `refresh`.
pub fn discover_cached(agent: Agent, prober: &Prober, refresh: bool) -> Discovery {
    discover_cached_in(cache(), agent, prober, refresh)
}

/// Codex's models on `asked`, else on its configured provider, with that provider's name; from
/// the cache while the CLI and what the config says of the provider are unchanged.
pub fn discover_codex_cached(prober: &Prober, asked: Option<&str>, refresh: bool) -> (String, Discovery) {
    let config = codex_provider::read(&prober.env);
    let provider = asked.filter(|p| codex_provider::is_safe_provider(p)).unwrap_or(&config.provider).to_string();
    let cli = prober.resolve("codex").map(|p| locate::fingerprint(&p)).unwrap_or_default();
    let found = kept(cache(), (Agent::Codex, provider.clone()), format!("{cli}|{}", config.key), refresh, || {
        discover_codex(prober, &config, Some(&provider))
    });
    (provider, found)
}

/// The model Codex would start on (`asked`, else its config's `model`) and the one to start on
/// instead, when that one belongs to a provider the config named before: Codex sends it all the
/// same, and the new provider refuses every prompt ("model is not supported", user report
/// 2026-12-28). A client may have picked it from the list of the provider before.
///
/// Only with evidence: some provider's list read here has it, and the present one's, read now, has
/// not. A name that no list has is the user's own and stays.
pub fn codex_model_instead(prober: &Prober, asked: Option<&str>) -> Option<(String, ModelOption)> {
    let config = codex_provider::read(&prober.env);
    let asked = asked.map(str::trim).filter(|m| !m.is_empty()).or(config.model.as_deref())?.to_string();
    let has = |found: &Discovery, id: &str| found.models.iter().any(|m| m.id == id);
    let elsewhere = cache().lock().iter().any(|((agent, provider), (_, found))| {
        *agent == Agent::Codex && codex_provider::is_safe_provider(provider) && *provider != config.provider && has(found, &asked)
    });
    if !elsewhere {
        return None;
    }
    let (_, here) = discover_codex_cached(prober, None, false);
    if !here.live || has(&here, &asked) {
        return None;
    }
    let model = config
        .model
        .and_then(|own| here.models.iter().find(|m| m.id == own))
        .or_else(|| here.models.iter().find(|m| m.is_default))
        .or_else(|| here.models.first())?;
    Some((asked, model.clone()))
}

fn discover_cached_in(
    store: &Cache,
    agent: Agent,
    prober: &Prober,
    refresh: bool,
) -> Discovery {
    let fingerprint = agent
        .executables()
        .iter()
        .find_map(|name| prober.resolve(name))
        .map(|p| locate::fingerprint(&p))
        .unwrap_or_default();
    kept(store, (agent, String::new()), fingerprint, refresh, || discover(agent, prober))
}

fn kept(store: &Cache, key: (Agent, String), fingerprint: String, refresh: bool, ask: impl FnOnce() -> Discovery) -> Discovery {
    if !refresh {
        if let Some((fp, found)) = store.lock().get(&key) {
            if *fp == fingerprint {
                return found.clone();
            }
        }
    }
    let found = ask();
    // A fallback list is not kept, so a CLI that was slow once is asked again.
    if found.live {
        store.lock().insert(key, (fingerprint, found.clone()));
    }
    found
}

pub fn static_fallback(agent: Agent) -> Vec<ModelOption> {
    let full = ["low", "medium", "high", "xhigh", "max", "ultra"];
    let five = ["low", "medium", "high", "xhigh", "max"];
    let four = ["low", "medium", "high", "xhigh"];
    let three = ["low", "medium", "high"];
    match agent {
        Agent::Codex => vec![
            ModelOption::new("gpt-6.1-sol", "GPT-6.1-Sol", &full).fast(true),
            ModelOption::new("gpt-6.1-terra", "GPT-6.1-Terra", &full).fast(true),
            ModelOption::new("gpt-6-astra", "GPT-6-Astra", &full).fast(true),
            ModelOption::new("gpt-5.6-sol", "GPT-5.6-Sol", &full).fast(true),
            ModelOption::new("gpt-5.6-terra", "GPT-5.6-Terra", &full).fast(true),
            ModelOption::new("gpt-5.6-luna", "GPT-5.6-Luna", &five).fast(true),
            ModelOption::new("gpt-5.4", "GPT-5.4", &four).fast(true),
        ],
        Agent::Traex => vec![
            ModelOption::new("Seed-Evolving", "Seed-Evolving", &[]),
            ModelOption::new("GPT-6.1-Sol", "GPT-6.1-Sol", &four),
            ModelOption::new("GPT-6-Astra", "GPT-6-Astra", &four),
            ModelOption::new("DeepSeek-V4.1-Flash", "DeepSeek-V4.1-Flash", &["low", "medium", "high", "max"]),
            ModelOption::new("GPT-5.6-Sol", "GPT-5.6-Sol", &five).fast(true),
            ModelOption::new("GPT-5.6-Terra", "GPT-5.6-Terra", &five).fast(true),
            ModelOption::new("GPT-5.6-Luna", "GPT-5.6-Luna", &five).fast(true),
        ],
        Agent::Claude => claude_static_catalog(None),
        Agent::Agy => vec![
            ModelOption::new("gemini-4-carbon", "Gemini 4 Carbon", &three),
            ModelOption::new("gemini-4-argon", "Gemini 4 Argon", &three),
            ModelOption::new("gemini-4-hydrogen", "Gemini 4 Hydrogen", &four),
            ModelOption::new("gemini-pro-orchestrator", "Orchestrator (Carbon)", &[]),
            ModelOption::new("gemini-pro-orchestrator-argon", "Orchestrator (Argon)", &[]),
            ModelOption::new("gemini-3.8-flash", "Gemini 3.8 Flash", &three),
            ModelOption::new("claude-opus-5-5", "Claude Opus 5.5", &three),
            ModelOption::new("claude-sonnet-5-5", "Claude Sonnet 5.5", &three),
            ModelOption::new("gpt-oss-120b-medium", "GPT-OSS 120B (Medium)", &[]),
        ],
        Agent::Cursor => vec![ModelOption::new("auto", "Auto", &[]).default_model()],
    }
}

/// What the default selection (`""`/`"default"`) and a custom model id allow.
pub fn capability(agent: Agent, selection: &str, catalog: &[ModelOption]) -> Capability {
    let normalized = selection.trim();
    let cap = |efforts: &[&str], fast: bool| Capability {
        efforts: efforts.iter().map(|s| s.to_string()).collect(),
        supports_fast_mode: fast,
    };
    if !normalized.is_empty() && normalized != "default" && normalized != "__custom__" {
        if let Some(m) = catalog.iter().find(|m| m.id == normalized) {
            return Capability { efforts: m.efforts.clone(), supports_fast_mode: m.supports_fast_mode };
        }
    }
    if normalized == "__custom__" {
        return match agent {
            Agent::Codex | Agent::Traex => cap(&["low", "medium", "high", "xhigh", "max", "ultra"], true),
            Agent::Claude => cap(&["low", "medium", "high", "xhigh", "max"], true),
            Agent::Agy => cap(&["low", "medium", "high", "xhigh", "max"], false),
            Agent::Cursor => cap(&[], false),
        };
    }
    match agent {
        Agent::Codex | Agent::Traex => {
            let reference = catalog.iter().find(|m| m.is_default).or(catalog.first());
            Capability {
                efforts: reference
                    .map(|m| m.efforts.clone())
                    .unwrap_or_else(|| ["low", "medium", "high", "xhigh", "max", "ultra"].map(String::from).to_vec()),
                supports_fast_mode: catalog.is_empty() || catalog.iter().any(|m| m.supports_fast_mode),
            }
        }
        Agent::Claude => match catalog.iter().find(|m| m.is_default).or(catalog.first()) {
            Some(m) => Capability { efforts: m.efforts.clone(), supports_fast_mode: m.supports_fast_mode },
            None => cap(&["low", "medium", "high", "xhigh", "max"], true),
        },
        Agent::Agy => Capability {
            efforts: catalog
                .iter()
                .find(|m| !m.efforts.is_empty())
                .map(|m| m.efforts.clone())
                .unwrap_or_else(|| ["low", "medium", "high"].map(String::from).to_vec()),
            supports_fast_mode: false,
        },
        Agent::Cursor => cap(&[], false),
    }
}

// MARK: - Parsers

/// Removes ANSI escapes (CSI and OSC) and zero-width characters.
pub fn strip_ansi(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\u{1b}' => match chars.peek() {
                Some('[') => {
                    chars.next();
                    for d in chars.by_ref() {
                        if ('@'..='~').contains(&d) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    chars.next();
                    while let Some(d) = chars.next() {
                        if d == '\u{7}' {
                            break;
                        }
                        if d == '\u{1b}' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                _ => {
                    chars.next();
                }
            },
            '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}' => {}
            other => out.push(other),
        }
    }
    out
}

fn str_of<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

fn safe_efforts<'a>(raw: impl Iterator<Item = &'a str>) -> Vec<String> {
    let mut seen = BTreeSet::new();
    raw.map(str::trim)
        .filter(|e| is_safe_effort(e) && seen.insert(e.to_string()))
        .map(String::from)
        .collect()
}

/// `codex debug models --bundled` (TRAE prints the same shape).
pub fn parse_codex(output: &str) -> Vec<ModelOption> {
    let Ok(root) = serde_json::from_str::<Value>(output) else { return Vec::new() };
    let Some(rows) = root.get("models").and_then(Value::as_array) else { return Vec::new() };
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for row in rows {
        let Some(slug) = str_of(row, "slug").map(str::trim) else { continue };
        if !is_safe_model_id(slug) || str_of(row, "visibility") == Some("hide") || !seen.insert(slug.to_string()) {
            continue;
        }
        let display = str_of(row, "display_name").map(str::trim).unwrap_or("");
        let levels = row.get("supported_reasoning_levels").and_then(Value::as_array).cloned().unwrap_or_default();
        let efforts = safe_efforts(levels.iter().filter_map(|l| str_of(l, "effort")));
        let tiers = row.get("service_tiers").and_then(Value::as_array).cloned().unwrap_or_default();
        let extra = row.get("additional_speed_tiers").and_then(Value::as_array).cloned().unwrap_or_default();
        let fast = tiers.iter().any(|t| str_of(t, "id") == Some("priority"))
            || extra.iter().any(|t| t.as_str() == Some("priority"));
        let (speeds, default_speed) = speeds_of(row);
        out.push(ModelOption {
            id: slug.to_string(),
            label: if display.is_empty() { slug.to_string() } else { display.to_string() },
            description: str_of(row, "description").map(str::trim).unwrap_or("").to_string(),
            efforts,
            default_effort: str_of(row, "default_reasoning_level").map(String::from),
            // Deck took the first listed model as the CLI's default.
            is_default: out.is_empty(),
            supports_fast_mode: fast,
            context_window: row.get("context_window").and_then(Value::as_i64),
            speeds,
            default_speed,
        });
    }
    out
}

/// `traex models --json` (Deck).
pub fn parse_traex_models(output: &str) -> Vec<ModelOption> {
    let Ok(root) = serde_json::from_str::<Value>(output) else { return Vec::new() };
    let rows = match &root {
        Value::Array(a) => a.clone(),
        Value::Object(_) => root
            .get("models")
            .or_else(|| root.get("data"))
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default(),
        _ => return Vec::new(),
    };
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for row in &rows {
        let name = str_of(row, "name").map(str::trim).unwrap_or("");
        let config_name = str_of(row, "config_name").map(str::trim).unwrap_or("");
        let id = if name.is_empty() { config_name } else { name };
        if id.is_empty() || !seen.insert(id.to_string()) {
            continue;
        }
        let real = str_of(row, "real_name").map(str::trim).unwrap_or("");
        let levels = row.get("supported_reasoning_levels").and_then(Value::as_array).cloned().unwrap_or_default();
        let efforts = sort_efforts(levels.iter().filter_map(|l| str_of(l, "effort")).map(String::from).collect());
        let context = row
            .get("context_window")
            .and_then(Value::as_i64)
            .or_else(|| row.pointer("/_meta/trae/contextWindow").and_then(Value::as_i64));
        out.push(ModelOption {
            id: id.to_string(),
            label: if real.is_empty() { id.to_string() } else { real.to_string() },
            description: str_of(row, "description").map(str::trim).unwrap_or("").to_string(),
            default_effort: str_of(row, "default_reasoning_level").map(String::from).or_else(|| efforts.first().cloned()),
            efforts,
            is_default: out.is_empty(),
            supports_fast_mode: false,
            context_window: context,
            speeds: Vec::new(),
            default_speed: None,
        });
    }
    out
}

fn sort_efforts(efforts: Vec<String>) -> Vec<String> {
    let mut seen = BTreeSet::new();
    let mut unique: Vec<String> = efforts
        .into_iter()
        .filter(|e| !e.is_empty() && seen.insert(e.to_lowercase()))
        .collect();
    unique.sort_by_key(|e| {
        (
            EFFORT_ORDER.iter().position(|o| *o == e.to_lowercase()).unwrap_or(usize::MAX),
            e.clone(),
        )
    });
    unique
}

/// Claude Code's `list_models` control response.
pub fn parse_claude_list_models(output: &str) -> Option<Vec<ModelOption>> {
    for line in output.lines() {
        let Ok(obj) = serde_json::from_str::<Value>(line) else { continue };
        if str_of(&obj, "type") != Some("control_response") {
            continue;
        }
        let Some(envelope) = obj.get("response") else { continue };
        if let Some(id) = str_of(envelope, "request_id") {
            if id != CLAUDE_LIST_MODELS_REQUEST_ID {
                continue;
            }
        }
        if str_of(envelope, "subtype") != Some("success") {
            return None;
        }
        let rows = envelope.pointer("/response/models").and_then(Value::as_array)?;
        let mut entries: Vec<ModelOption> = Vec::new();
        let mut default_row: Option<(String, Vec<String>, bool)> = None;
        for row in rows {
            if row.get("disabled").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            let value = str_of(row, "value").map(str::trim).unwrap_or("");
            let resolved = str_of(row, "resolvedModel").map(str::trim).unwrap_or("");
            let id = if resolved.is_empty() { value } else { resolved };
            if !is_safe_model_id(id) {
                continue;
            }
            let efforts = if row.get("supportsEffort").and_then(Value::as_bool) == Some(false) {
                Vec::new()
            } else {
                let levels = row.get("supportedEffortLevels").and_then(Value::as_array).cloned().unwrap_or_default();
                safe_efforts(levels.iter().filter_map(Value::as_str))
            };
            let fast = row.get("supportsFastMode").and_then(Value::as_bool) == Some(true);
            if value == "default" {
                default_row = Some((id.to_string(), efforts, fast));
                continue;
            }
            if entries.iter().any(|e| e.id == id) {
                continue;
            }
            let display = str_of(row, "displayName").map(str::trim).unwrap_or("");
            let mut option = ModelOption::new(id, &claude_display_label(display, id), &[]).fast(fast);
            option.efforts = efforts;
            option.description = str_of(row, "description").map(str::trim).unwrap_or("").to_string();
            entries.push(option);
        }
        if let Some((id, efforts, fast)) = default_row {
            if let Some(entry) = entries.iter_mut().find(|e| e.id == id) {
                entry.is_default = true;
                if fast {
                    entry.supports_fast_mode = true;
                }
            } else {
                let mut option = ModelOption::new(&id, &id, &[]).default_model().fast(fast);
                option.efforts = efforts;
                entries.insert(0, option);
            }
        }
        return Some(entries);
    }
    None
}

fn claude_display_label(display: &str, id: &str) -> String {
    if display.is_empty() {
        return id.to_string();
    }
    if display.chars().any(|c| c.is_ascii_digit()) {
        return display.to_string();
    }
    match claude_version(id) {
        Some(v) => format!("{display} {v}"),
        None => display.to_string(),
    }
}

fn claude_version(id: &str) -> Option<String> {
    let base = id.split('[').next().unwrap_or(id);
    let parts: Vec<&str> = base.split('-').collect();
    let is_num = |s: &str| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit());
    let start = parts.iter().position(|p| is_num(p))?;
    let nums: Vec<&str> = parts[start..].iter().take_while(|p| is_num(p) && p.len() <= 2).copied().collect();
    (!nums.is_empty()).then(|| nums.join("."))
}

/// The efforts a CLI's `--help` lists for `flag`: `--effort <level> … (low, medium, high)`.
pub fn parse_help_efforts(output: &str, flag: &str) -> Vec<String> {
    let Some(start) = output.find(flag) else { return Vec::new() };
    let tail = &output[start..];
    let Some(open) = tail.find('(') else { return Vec::new() };
    let Some(close) = tail[open..].find(')') else { return Vec::new() };
    let inner = &tail[open + 1..open + close];
    safe_efforts(inner.split([',', '|']))
}

pub fn claude_static_catalog(help: Option<&str>) -> Vec<ModelOption> {
    let full = ["low", "medium", "high", "xhigh", "max"];
    let no_xhigh = ["low", "medium", "high", "max"];
    let advertised: Option<BTreeSet<String>> = help
        .filter(|h| !h.is_empty())
        .map(|h| parse_help_efforts(h, "--effort"))
        .filter(|e| !e.is_empty())
        .map(|e| e.into_iter().collect());
    let rows: [(&str, &str, &[&str], bool, bool); 15] = [
        ("claude-opus-5-6", "Opus 5.6", &full, false, true),
        ("claude-sonnet-5-6", "Sonnet 5.6", &full, false, false),
        ("claude-opus-5-5", "Opus 5.5", &full, true, true),
        ("claude-fable-5-2", "Fable 5.2", &full, false, true),
        ("claude-sonnet-5-5", "Sonnet 5.5", &full, false, false),
        ("claude-haiku-5-5", "Haiku 5.5", &full, false, false),
        ("claude-fable-5-1", "Fable 5.1", &full, false, false),
        ("claude-opus-5", "Opus 5", &full, false, true),
        ("claude-sonnet-5", "Sonnet 5", &full, false, false),
        ("claude-fable-5", "Fable 5", &full, false, false),
        ("claude-opus-4-8", "Opus 4.8", &full, false, true),
        ("claude-opus-4-7", "Opus 4.7", &full, false, true),
        ("claude-opus-4-6", "Opus 4.6", &no_xhigh, false, true),
        ("claude-sonnet-4-6", "Sonnet 4.6", &no_xhigh, false, false),
        ("claude-haiku-4-5-20251001", "Haiku 4.5", &[], false, false),
    ];
    rows.iter()
        .map(|(id, label, efforts, is_default, fast)| {
            let kept: Vec<&str> = efforts
                .iter()
                .copied()
                .filter(|e| advertised.as_ref().is_none_or(|a| a.contains(*e)))
                .collect();
            let mut m = ModelOption::new(id, label, &kept).fast(*fast);
            m.is_default = *is_default;
            m
        })
        .collect()
}

/// `agy models`: `<id> <label>` rows; an effort family (`gemini-4-carbon-{low,medium,high}`)
/// becomes one model with those efforts, as agy's own picker shows it.
pub fn parse_antigravity(output: &str, help: Option<&str>) -> Vec<ModelOption> {
    let allowed: Option<BTreeSet<String>> = help
        .map(|h| parse_help_efforts(h, "--effort"))
        .filter(|e| !e.is_empty())
        .map(|e| e.into_iter().collect());
    let normalized = strip_ansi(output).replace("\r\n", "\n").replace('\r', "\n");
    let mut seen = BTreeSet::new();
    let mut rows: Vec<(String, String)> = Vec::new();
    for raw in normalized.lines() {
        let line = raw.trim();
        if line.is_empty() || line.ends_with("...") {
            continue;
        }
        let mut parts = line.splitn(2, char::is_whitespace);
        let id = parts.next().unwrap_or("");
        if !is_safe_model_id(id) || !(id.contains('-') || id.contains('/')) || !seen.insert(id.to_string()) {
            continue;
        }
        let label = parts.next().map(str::trim).filter(|l| !l.is_empty()).unwrap_or(id);
        rows.push((id.to_string(), label.to_string()));
    }
    let mut efforts_by_base: HashMap<String, BTreeSet<String>> = HashMap::new();
    for (id, _) in &rows {
        if let Some((base, effort)) = split_antigravity_embedded_effort(id) {
            efforts_by_base.entry(base).or_default().insert(effort);
        }
    }
    let mut emitted = BTreeSet::new();
    let mut out = Vec::new();
    for (id, label) in &rows {
        if let Some((base, _)) = split_antigravity_embedded_effort(id) {
            if let Some(group) = efforts_by_base.get(&base).filter(|g| g.len() >= 2) {
                if !emitted.insert(base.clone()) {
                    continue;
                }
                let ordered: Vec<&str> = EFFORT_ORDER
                    .iter()
                    .copied()
                    .filter(|e| group.contains(*e) && allowed.as_ref().is_none_or(|a| a.contains(*e)))
                    .collect();
                out.push(ModelOption::new(&base, &strip_effort_label_suffix(label), &ordered));
                continue;
            }
        }
        if !emitted.contains(id) {
            out.push(ModelOption::new(id, label, &[]));
        }
    }
    out
}

/// `Gemini 4 Carbon (High)` → `Gemini 4 Carbon`.
fn strip_effort_label_suffix(label: &str) -> String {
    let trimmed = label.trim_end();
    if let Some(open) = trimmed.rfind('(') {
        if trimmed.ends_with(')') {
            let inner = trimmed[open + 1..trimmed.len() - 1].trim().to_lowercase();
            let inner = inner.split_whitespace().collect::<Vec<_>>().join(" ");
            if ["none", "minimal", "low", "medium", "high", "xhigh", "extra high", "extra", "max", "ultra"].contains(&inner.as_str()) {
                let stripped = trimmed[..open].trim();
                if !stripped.is_empty() {
                    return stripped.to_string();
                }
            }
        }
    }
    label.to_string()
}

/// `cursor-agent models`: `<id> - <label>` rows (`auto - Auto (default)`).
pub fn parse_cursor(output: &str) -> Vec<ModelOption> {
    let normalized = strip_ansi(output).replace('\r', "\n");
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for raw in normalized.lines() {
        let line = raw.trim();
        let Some(sep) = line.find(" - ") else { continue };
        let id = &line[..sep];
        if !is_safe_model_id(id) || !seen.insert(id.to_string()) {
            continue;
        }
        let mut label = line[sep + 3..].replace("  ", " ").trim().to_string();
        let is_default = label.ends_with("(default)") || label.ends_with("(current)");
        for suffix in ["(default)", "(current)"] {
            if let Some(stripped) = label.strip_suffix(suffix) {
                label = stripped.trim().to_string();
            }
        }
        let mut m = ModelOption::new(id, if label.is_empty() { id } else { &label }, &[]);
        m.is_default = is_default;
        out.push(m);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_listing_keeps_visible_models_with_efforts_and_fast_tiers() {
        let out = r#"{"models":[
          {"slug":"gpt-6.1-sol","display_name":"GPT-6.1-Sol","description":"Frontier","default_reasoning_level":"high",
           "supported_reasoning_levels":[{"effort":"low"},{"effort":"high"},{"effort":"high"}],
           "service_tiers":[{"id":"priority"}],"context_window":400000},
          {"slug":"hidden-one","visibility":"hide"},
          {"slug":"gpt-5.4","additional_speed_tiers":["priority"]},
          {"slug":"bad slug"}]}"#;
        let models = parse_codex(out);
        assert_eq!(models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["gpt-6.1-sol", "gpt-5.4"]);
        assert_eq!(models[0].efforts, ["low", "high"]);
        assert!(models[0].supports_fast_mode && models[1].supports_fast_mode);
        assert!(models[0].is_default && !models[1].is_default);
        assert_eq!(models[0].default_effort.as_deref(), Some("high"));
        assert_eq!(models[0].context_window, Some(400000));
        assert_eq!(models[1].label, "gpt-5.4");
    }

    #[test]
    fn codex_listing_carries_each_models_speed_tiers() {
        let out = r#"{"models":[
          {"slug":"gpt-6.1-sol","service_tiers":[{"id":"priority","name":"Fast","description":"2x speed, increased usage"},
             {"id":"default","name":"Standard"},{"id":"bad tier"},{"id":"priority","name":"Again"}],
           "default_service_tier":null,"additional_speed_tiers":["fast"]},
          {"slug":"gpt-6.1-flux","service_tiers":[{"id":"priority","name":"Fast"}],"default_service_tier":"priority"},
          {"slug":"gpt-5.4-mini","service_tiers":[]},
          {"slug":"camel","serviceTiers":[{"id":"flex","name":"Flex"}],"defaultServiceTier":"flex"}]}"#;
        let models = parse_codex(out);
        let tiers = |i: usize| models[i].speeds.iter().map(|t| (t.id.as_str(), t.name.as_str(), t.description.as_str())).collect::<Vec<_>>();
        assert_eq!(tiers(0), [("priority", "Fast", "2x speed, increased usage")]);
        assert_eq!(models[0].default_speed, None);
        assert_eq!(tiers(1), [("priority", "Fast", "")]);
        assert_eq!(models[1].default_speed.as_deref(), Some("priority"));
        assert!(models[2].speeds.is_empty() && models[2].default_speed.is_none());
        assert_eq!(tiers(3), [("flex", "Flex", "")]);
        assert_eq!(models[3].default_speed.as_deref(), Some("flex"));
        // As agent.catalog sends them: `speeds` left out when there are none, `default_speed` always.
        let json = serde_json::to_value(&models).unwrap();
        assert_eq!(json[0]["speeds"], json!([{"id": "priority", "name": "Fast", "description": "2x speed, increased usage"}]));
        assert_eq!(json[0]["default_speed"], Value::Null);
        assert!(json[2].get("speeds").is_none());
        assert!(static_fallback(Agent::Claude).iter().all(|m| m.speeds.is_empty()));
    }

    #[test]
    fn claude_list_models_marks_the_default_and_labels_versions() {
        let out = concat!(
            "{\"type\":\"system\"}\n",
            "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"fugue-feishu-list-models\",\"response\":{\"models\":[",
            "{\"value\":\"default\",\"resolvedModel\":\"claude-opus-5-5\",\"supportsFastMode\":true},",
            "{\"value\":\"opus\",\"resolvedModel\":\"claude-opus-5-5\",\"displayName\":\"Opus\",\"supportedEffortLevels\":[\"low\",\"high\"]},",
            "{\"value\":\"haiku\",\"resolvedModel\":\"claude-haiku-4-5-20251001\",\"displayName\":\"Haiku\",\"supportsEffort\":false},",
            "{\"value\":\"x\",\"disabled\":true}]}}}\n"
        );
        let models = parse_claude_list_models(out).unwrap();
        assert_eq!(models.len(), 2);
        assert_eq!(models[0].label, "Opus 5.5");
        assert!(models[0].is_default && models[0].supports_fast_mode);
        assert_eq!(models[1].label, "Haiku 4.5");
        assert!(models[1].efforts.is_empty());
        assert!(parse_claude_list_models("{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\"}}").is_none());
        assert!(parse_claude_list_models("nothing").is_none());
    }

    #[test]
    fn claude_static_catalog_keeps_only_efforts_the_help_lists() {
        let help = "  --effort <level>  Effort level for the session (low, medium, high, max)\n";
        let models = claude_static_catalog(Some(help));
        assert_eq!(models[0].id, "claude-opus-5-6");
        assert_eq!(models[1].id, "claude-sonnet-5-6");
        assert_eq!(models[0].efforts, ["low", "medium", "high", "max"]);
        assert!(models.iter().any(|m| m.id == "claude-opus-5-5" && m.is_default));
        assert_eq!(claude_static_catalog(None)[0].efforts.len(), 5);
    }

    #[test]
    fn antigravity_groups_effort_families() {
        let out = "\u{1b}[1mModels\u{1b}[0m\ngemini-4-carbon-low Gemini 4 Carbon (Low)\ngemini-4-carbon-high Gemini 4 Carbon (High)\n\
                   gpt-oss-120b-medium GPT-OSS 120B (Medium)\ngemini-pro-orchestrator Orchestrator\nloading...\nstatus\n";
        let models = parse_antigravity(out, Some("--effort <e> (low, medium)"));
        assert_eq!(models.len(), 3);
        assert_eq!(models[0].id, "gemini-4-carbon");
        assert_eq!(models[0].label, "Gemini 4 Carbon");
        assert_eq!(models[0].efforts, ["low"]);
        assert_eq!(models[1].id, "gpt-oss-120b-medium");
        assert!(models[1].efforts.is_empty());
        assert_eq!(models[2].label, "Orchestrator");
    }

    #[test]
    fn cursor_listing() {
        let cursor = parse_cursor("auto - Auto  (default)\ngpt-5.3-codex-high - Codex 5.3 High\n\u{200b}junk\n");
        assert_eq!(cursor.len(), 2);
        assert!(cursor[0].is_default);
        assert_eq!(cursor[0].label, "Auto");
    }

    #[test]
    fn traex_json_listing() {
        let models = parse_traex_models(r#"{"models":[{"name":"GPT-6.1-Sol","real_name":"GPT 6.1 Sol","supported_reasoning_levels":[{"effort":"high"},{"effort":"low"}],"_meta":{"trae":{"contextWindow":200000}}}]}"#);
        assert_eq!(models[0].label, "GPT 6.1 Sol");
        assert_eq!(models[0].efforts, ["low", "high"]);
        assert_eq!(models[0].default_effort.as_deref(), Some("low"));
        assert_eq!(models[0].context_window, Some(200000));
    }

    #[test]
    fn capabilities_for_default_and_custom_selections() {
        let codex = static_fallback(Agent::Codex);
        assert_eq!(capability(Agent::Codex, "", &codex).efforts.len(), 6);
        assert!(capability(Agent::Codex, "default", &[]).supports_fast_mode);
        assert_eq!(capability(Agent::Codex, "gpt-5.4", &codex).efforts, ["low", "medium", "high", "xhigh"]);
        assert_eq!(capability(Agent::Claude, "__custom__", &[]).efforts.len(), 5);
        assert!(capability(Agent::Cursor, "", &[]).efforts.is_empty());
        assert_eq!(capability(Agent::Agy, "", &static_fallback(Agent::Agy)).efforts, ["low", "medium", "high"]);
    }

    #[cfg(unix)]
    #[test]
    fn discovery_runs_the_cli_found_on_the_search_path() {
        use std::os::unix::fs::PermissionsExt;
        let bin = std::env::temp_dir().join(format!("fugue-models-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&bin).unwrap();
        let write = |name: &str, body: &str| {
            let p = bin.join(name);
            std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        };
        write("codex", r#"echo '{"models":[{"slug":"stub-model","display_name":"Stub"}]}'"#);
        write("cursor-agent", "exit 3");
        let mut prober = Prober::new(LocateEnv {
            platform: crate::state_dirs::Platform::current(),
            home: None,
            path: Some(bin.to_string_lossy().into_owned()),
            pathext: None,
            appdata: None,
            local_appdata: None,
        });
        prober.shell = None;
        let codex = discover(Agent::Codex, &prober);
        assert!(codex.live);
        assert_eq!(codex.models[0].id, "stub-model");
        // A failing CLI gives the built-in list.
        let cursor = discover(Agent::Cursor, &prober);
        assert!(!cursor.live);
        assert_eq!(cursor.models[0].id, "auto");
        let _ = std::fs::remove_dir_all(bin);
    }

    #[cfg(unix)]
    #[test]
    fn a_hung_cli_is_killed_at_its_timeout() {
        let started = Instant::now();
        let sh = Path::new("/bin/sh");
        let out = run(RunRequest::new(sh, &["-c", "echo partial; sleep 30"], "/usr/bin:/bin", Duration::from_millis(400))).unwrap();
        assert!(out.timed_out);
        assert!(started.elapsed() < Duration::from_secs(5));
        let early = run(RunRequest {
            stop_when: Some(&|s: &str| s.contains("ready")),
            ..RunRequest::new(sh, &["-c", "echo ready; sleep 30"], "/usr/bin:/bin", Duration::from_secs(20))
        })
        .unwrap();
        assert!(early.success && early.stdout.contains("ready"));
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn claude_list_models_preserves_one_m_variant_alongside_base_model() {
        let out = concat!(
            "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"fugue-feishu-list-models\",\"response\":{\"models\":[",
            "{\"value\":\"default\",\"resolvedModel\":\"claude-opus-5-6\",\"displayName\":\"Default (recommended)\",\"supportedEffortLevels\":[\"low\",\"high\"]},",
            "{\"value\":\"opus\",\"resolvedModel\":\"claude-opus-5-6\",\"displayName\":\"Opus\",\"supportedEffortLevels\":[\"low\",\"high\"]},",
            "{\"value\":\"opus[1m]\",\"resolvedModel\":\"claude-opus-5-6[1m]\",\"displayName\":\"Opus (1M context)\",\"supportedEffortLevels\":[\"low\",\"high\"]},",
            "{\"value\":\"sonnet\",\"resolvedModel\":\"claude-sonnet-5-6\",\"displayName\":\"Sonnet\",\"supportedEffortLevels\":[\"low\",\"high\"]}",
            "]}}}\n"
        );
        let models = parse_claude_list_models(out).unwrap();
        assert_eq!(
            models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
            ["claude-opus-5-6", "claude-opus-5-6[1m]", "claude-sonnet-5-6"]
        );
        assert!(models[0].is_default);
        assert_eq!(models[0].label, "Opus 5.6");
        assert_eq!(models[2].label, "Sonnet 5.6");
    }

    #[cfg(unix)]
    fn write_test_exe(path: &Path, body: &str) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[cfg(unix)]
    fn isolated_prober(bin: &Path, shell: Option<PathBuf>) -> Prober {
        let mut p = Prober::new(LocateEnv {
            platform: Platform::current(),
            home: None,
            path: Some(format!("{}:/usr/bin:/bin", bin.display())),
            pathext: None,
            appdata: None,
            local_appdata: None,
        });
        p.shell = shell;
        p
    }

    #[cfg(unix)]
    #[test]
    fn login_shell_probe_ordinary_user_and_wrapper_alias_and_real_zsh() {
        let root = std::env::temp_dir().join(format!("fugue-shell-models-{}", uuid::Uuid::new_v4().simple()));
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let payload = r#"{"type":"control_response","response":{"subtype":"success","request_id":"fugue-feishu-list-models","response":{"models":[{"value":"default","resolvedModel":"claude-opus-5-6","displayName":"Default"},{"value":"opus","resolvedModel":"claude-opus-5-6","displayName":"Opus","supportedEffortLevels":["low","high"]},{"value":"sonnet","resolvedModel":"claude-sonnet-5-6","displayName":"Sonnet","supportedEffortLevels":["low","high"]}]}}}"#;

        // 1. Ordinary user: plain binary on PATH, no rc, env vars untouched (remain unset).
        let plain_log = root.join("plain.log");
        write_test_exe(
            &bin.join("claude"),
            &format!(
                "printf 'NE=%s\\nDT=%s\\nARGS=%s\\n' \"${{CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC-<unset>}}\" \"${{DISABLE_TELEMETRY-<unset>}}\" \"$*\" > '{}'\nprintf '%s\\n' '{}'",
                plain_log.display(),
                payload,
            ),
        );
        let plain_shell = root.join("plain-shell");
        write_test_exe(
            &plain_shell,
            "unset CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC DISABLE_TELEMETRY\neval \"$4\"",
        );
        let plain = discover(Agent::Claude, &isolated_prober(&bin, Some(plain_shell)));
        assert!(plain.live);
        assert_eq!(plain.models[0].id, "claude-opus-5-6");
        let rec = std::fs::read_to_string(&plain_log).unwrap();
        assert!(rec.contains("NE=<unset>") && rec.contains("DT=<unset>"), "{rec}");
        assert!(!rec.contains("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC") && !rec.contains("DISABLE_TELEMETRY"), "{rec}");

        // 2. User with shell function wrapper + rc startup noise + user-exported env var.
        let wrap_log = root.join("wrap.log");
        let wrapper = root.join("my-claude-wrapper");
        write_test_exe(
            &wrapper,
            &format!(
                "printf 'WRAP=1\\nNE=%s\\n' \"${{CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC-<unset>}}\" > '{}'\nprintf '%s\\n' '{}'",
                wrap_log.display(),
                payload,
            ),
        );
        let wrap_shell = root.join("wrap-shell");
        write_test_exe(
            &wrap_shell,
            &format!(
                "echo 'shell startup noise'\nexport CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1\nclaude() {{ '{}' \"$@\"; }}\neval \"$4\"",
                wrapper.display(),
            ),
        );
        let wrapped = discover(Agent::Claude, &isolated_prober(&bin, Some(wrap_shell)));
        assert!(wrapped.live);
        assert_eq!(wrapped.models[0].id, "claude-opus-5-6");
        let wrec = std::fs::read_to_string(&wrap_log).unwrap();
        assert!(wrec.contains("WRAP=1") && wrec.contains("NE=1"), "{wrec}");

        // 3. Real `/bin/zsh -l -i -c` with isolated HOME/ZDOTDIR alias + startup noise.
        if Path::new("/bin/zsh").is_file() {
            let zhome = root.join("zhome");
            std::fs::create_dir_all(&zhome).unwrap();
            let zlog = root.join("zsh.log");
            let zwrap = root.join("zsh-claude-wrapper");
            write_test_exe(&zwrap, &format!("echo ZSH_ALIAS > '{}'\nprintf '%s\\n' '{}'", zlog.display(), payload));
            std::fs::write(
                zhome.join(".zshrc"),
                format!("echo 'rc greeting'\nalias claude='{}'\n", zwrap.display()),
            )
            .unwrap();
            let zlauncher = root.join("zsh-isolated");
            write_test_exe(
                &zlauncher,
                &format!("export HOME='{}' ZDOTDIR='{}'\nexec /bin/zsh \"$@\"", zhome.display(), zhome.display()),
            );
            let via_zsh = discover(Agent::Claude, &isolated_prober(&bin, Some(zlauncher)));
            assert!(via_zsh.live);
            assert_eq!(via_zsh.models[0].id, "claude-opus-5-6");
            assert_eq!(std::fs::read_to_string(&zlog).unwrap().trim(), "ZSH_ALIAS");
        }

        // 4. Shell exits before BEGIN marker -> falls back to direct binary and succeeds.
        let early_exit_shell = root.join("early-exit-shell");
        write_test_exe(&early_exit_shell, "exit 1");
        let via_fallback = discover(Agent::Claude, &isolated_prober(&bin, Some(early_exit_shell)));
        assert!(via_fallback.live);
        assert_eq!(via_fallback.models[0].id, "claude-opus-5-6");

        let _ = std::fs::remove_dir_all(root);
    }

    #[cfg(unix)]
    #[test]
    fn uninstalled_agents_never_spawn_login_shell() {
        let root = std::env::temp_dir().join(format!("fugue-no-shell-{}", uuid::Uuid::new_v4().simple()));
        let empty_bin = root.join("empty");
        std::fs::create_dir_all(&empty_bin).unwrap();
        let calls = root.join("shell-calls");
        let counting_shell = root.join("counting-shell");
        write_test_exe(&counting_shell, &format!("echo x >> '{}'\nexit 0", calls.display()));

        let prober = isolated_prober(&empty_bin, Some(counting_shell));
        for agent in Agent::ALL {
            let _ = discover(agent, &prober);
        }
        assert!(!calls.exists(), "uninstalled agents must not spawn any login shell");
        let _ = std::fs::remove_dir_all(root);
    }

    /// Codex on a gateway: its own models, never OpenAI's, even when it does not answer; a
    /// conversation still on OpenAI keeps OpenAI's.
    #[cfg(unix)]
    #[test]
    fn codex_lists_the_models_of_the_provider_it_runs_on() {
        let root = std::env::temp_dir().join(format!("fugue-codex-provider-{}", uuid::Uuid::new_v4().simple()));
        let (bin, home) = (root.join("bin"), root.join("home"));
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let (calls, down) = (root.join("calls"), root.join("down"));
        write_test_exe(
            &bin.join("codex"),
            &format!(
                r#"echo "$*" >> '{}'
case "$*" in
*--bundled*) echo '{{"models":[{{"slug":"gpt-a","display_name":"GPT-A"}}]}}';;
*) [ -e '{}' ] && exit 1; echo '{{"models":[{{"slug":"gate-one","display_name":"Gate One","visibility":"list"}},{{"slug":"gate-two"}}]}}';;
esac"#,
                calls.display(),
                down.display(),
            ),
        );
        let mut prober = isolated_prober(&bin, None);
        prober.env.home = Some(home.clone());
        let config = |text: &str| std::fs::write(home.join(".codex/config.toml"), text).unwrap();
        let ids = |d: &Discovery| d.models.iter().map(|m| m.id.clone()).collect::<Vec<_>>();
        let asked = || std::fs::read_to_string(&calls).unwrap().lines().map(String::from).collect::<Vec<_>>();

        let (provider, found) = discover_codex_cached(&prober, None, false);
        assert_eq!((provider.as_str(), ids(&found)), ("openai", vec!["gpt-a".to_string()]));

        // The config changes: the new provider's models, without a refresh.
        config("model_provider = \"gate\"\n[model_providers.gate]\nmodel_catalog_url = \"https://a\"\n");
        let (provider, found) = discover_codex_cached(&prober, None, false);
        assert_eq!((provider.as_str(), found.live), ("gate", true));
        assert_eq!(ids(&found), ["gate-one", "gate-two"]);
        assert_eq!(asked(), ["debug models --bundled", "debug models"]);
        // Kept, and a conversation's own provider beside it.
        discover_codex_cached(&prober, Some("gate"), false);
        assert_eq!(asked().len(), 2);
        assert_eq!(ids(&discover_codex_cached(&prober, Some("openai"), false).1), ["gpt-a"]);
        assert_eq!(ids(&discover_codex_cached(&prober, Some("other"), false).1), ["gate-one", "gate-two"]);
        assert_eq!(asked().last().unwrap(), "-c model_provider=\"other\" debug models");

        // A model of the provider before: this one's instead, its config's own choice first.
        let instead = |asked: Option<&str>| codex_model_instead(&prober, asked).map(|(asked, m)| (asked, m.id));
        let of = |asked: &str, used: &str| Some((asked.to_string(), used.to_string()));
        assert_eq!(instead(Some("gpt-a")), of("gpt-a", "gate-one"));
        assert_eq!((instead(Some("gate-two")), instead(Some("my-own")), instead(None)), (None, None, None));
        let gate = |model: &str| format!("model = \"{model}\"\nmodel_provider = \"gate\"\n[model_providers.gate]\nmodel_catalog_url = \"https://a\"\n");
        config(&gate("gate-two"));
        assert_eq!((instead(Some("gpt-a")), instead(None)), (of("gpt-a", "gate-two"), None));
        config(&gate("gpt-a"));
        assert_eq!(instead(None), of("gpt-a", "gate-one"), "left in the config by the provider before");
        config("model_provider = \"openai\"\n");
        assert_eq!(instead(Some("gate-one")), of("gate-one", "gpt-a"));
        config(&gate("gate-one"));

        // The provider does not answer: no list, and it is asked again the next time.
        std::fs::write(&down, "").unwrap();
        let (_, found) = discover_codex_cached(&prober, None, true);
        assert_eq!((ids(&found), found.live), (Vec::new(), false));
        config("");
        assert_eq!(ids(&discover_codex_cached(&prober, None, true).1), ["gpt-a"]);
        let _ = std::fs::remove_dir_all(root);
    }

    #[cfg(unix)]
    #[test]
    fn shell_timeout_does_not_fall_back_to_direct_binary_or_cache() {
        let root = std::env::temp_dir().join(format!("fugue-timeout-no-fb-{}", uuid::Uuid::new_v4().simple()));
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let direct_ran = root.join("direct-ran");
        // Direct binary would return stale data if shell timeout wrongly fell back to it.
        write_test_exe(
            &bin.join("codex"),
            &format!(
                "echo ran > '{}'\necho '{{\"models\":[{{\"slug\":\"old-model\",\"display_name\":\"Old\"}}]}}'",
                direct_ran.display(),
            ),
        );
        let hung_shell = root.join("hung-shell");
        write_test_exe(&hung_shell, "sleep 30");

        let store: Cache = Mutex::new(HashMap::new());
        let first = discover_cached_in(&store, Agent::Codex, &isolated_prober(&bin, Some(hung_shell)), false);
        assert!(!first.live, "timed-out shell must return non-live fallback");
        assert!(!direct_ran.exists(), "shell timeout must not fall back to direct binary");
        assert!(store.lock().is_empty(), "timed-out non-live result must not be cached");

        // Once the shell works again, the next unrefreshed call probes and gets live models.
        let good_shell = root.join("good-shell");
        write_test_exe(
            &good_shell,
            r#"codex() { echo '{"models":[{"slug":"new-model","display_name":"New"}]}'; }; eval "$4""#,
        );
        let second = discover_cached_in(&store, Agent::Codex, &isolated_prober(&bin, Some(good_shell)), false);
        assert!(second.live);
        assert_eq!(second.models[0].id, "new-model");
        let _ = std::fs::remove_dir_all(root);
    }

    #[cfg(unix)]
    #[test]
    fn rc_background_job_holding_stdout_does_not_hang_discovery() {
        let root = std::env::temp_dir().join(format!("fugue-bg-stdout-{}", uuid::Uuid::new_v4().simple()));
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        write_test_exe(
            &bin.join("codex"),
            r#"echo '{"models":[{"slug":"stub-gpt","display_name":"Stub GPT"}]}'"#,
        );
        // Simulate a user's rc starting a background job (`sleep 30 &`) that inherits stdout.
        let shell = if Path::new("/bin/zsh").is_file() {
            let zhome = root.join("zhome");
            std::fs::create_dir_all(&zhome).unwrap();
            std::fs::write(zhome.join(".zshrc"), "sleep 30 &\n").unwrap();
            let launcher = root.join("zsh-bg");
            write_test_exe(
                &launcher,
                &format!("export HOME='{}' ZDOTDIR='{}'\nexec /bin/zsh \"$@\"", zhome.display(), zhome.display()),
            );
            launcher
        } else {
            let fake = root.join("fake-bg-shell");
            write_test_exe(&fake, "sleep 30 &\neval \"$4\"");
            fake
        };

        let started = Instant::now();
        let found = discover(Agent::Codex, &isolated_prober(&bin, Some(shell)));
        let elapsed = started.elapsed();
        assert!(found.live, "codex discovery must succeed despite background job in rc");
        assert_eq!(found.models[0].id, "stub-gpt");
        assert!(
            elapsed < Duration::from_secs(5),
            "background job holding stdout must not stall discovery (took {elapsed:?})"
        );
        let _ = std::fs::remove_dir_all(root);
    }
}
