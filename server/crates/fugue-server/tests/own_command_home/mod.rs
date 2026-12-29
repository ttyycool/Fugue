//! A home, in /tmp, of someone with commands of their own for their agents: an alias, a function
//! and scripts, in a real zsh. The agents they start are stand-ins whose environment can be read
//! (`stub_agent`). The usual `claude` and `codex` only write down that they were started: a test
//! asserts that they were not. One per test program, as it changes the process's HOME.
#![allow(dead_code)]

use crate::stub_agent;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

pub const THREAD: &str = "01a2b3c4-0000-4000-8000-00000000c0de";

pub struct Home {
    pub root: PathBuf,
    pub home: PathBuf,
}

/// The prompt mark is what Fugue's shell integration draws, with the marks of a command's
/// beginning and end.
const ZSHRC: &str = r#"
PS1=$'%{\e]133;A\a%}%# '
preexec() { printf '\e]133;C\a' }
precmd() { printf '\e]133;D\a' }
path=($HOME/bin $path)
alias codex-alias='CODEX_HOME=~/.codex-lab codex-tui'
claude-function() { CLAUDE_CONFIG_DIR=$HOME/.claude-work claude-tui "$@" }
"#;

/// The stand-in itself, which answers the requests for its version and models, too.
const TUI: &str = r#"#!/bin/sh
case " $* " in
  *" --version "*) echo "1.2.3"; exit ;;
  *" debug "*) cat "$HOME/lab-models"; exit ;;
  *" --print "*) if read -r -t 1 request; then echo '{"type":"control_response","response":{"subtype":"success","response":{"models":[{"value":"claude-work-1","displayName":"Work 1"}]}}}'; exit; fi ;;
esac
export STUB_THREAD="${STUB_THREAD:-THREAD}"
RUN
"#;

/// `codex-lab`: a company's Codex. What it was started with goes to `~/lab-args`; its folder is
/// what `~/lab-folder` says, so that a test can change the command behind Fugue's back.
const LAB: &str = r#"#!/bin/sh
printf '%s\n' "$*" >> "$HOME/lab-args"
thread=$STUB_THREAD
for word; do
  case "$word" in
    --version) echo "codex-cli 0.180.0"; exit ;;
    debug) cat "$HOME/lab-models"; exit ;;
  esac
  case " $* " in *" resume "*) thread=$word ;; esac
done
export CODEX_HOME="$(cat "$HOME/lab-folder")" STUB_THREAD="${thread:-THREAD}"
exec codex-tui
"#;

/// `agy-lab`: a company's Antigravity, in the folder `~/lab-gemini` says.
const AGY_LAB: &str = r#"#!/bin/sh
printf '%s\n' "$*" >> "$HOME/lab-args"
exec agy-tui --gemini_dir="$(cat "$HOME/lab-gemini")" "$@"
"#;

/// The same folder as a word of its own, behind other options.
const AGY_LATE: &str = r#"#!/bin/sh
exec agy-tui --mode auto --effort high --model gemini-lab-1 --log-file /dev/null --gemini_dir "$HOME/.gemini-lab" "$@"
"#;

pub fn script(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

pub fn home() -> &'static Home {
    static HOME: OnceLock<Home> = OnceLock::new();
    HOME.get_or_init(|| {
        let root = PathBuf::from(format!("/private/tmp/fg-cmd-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
        let home = root.join("home");
        let bin = home.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(home.join(".zshrc"), ZSHRC).unwrap();
        std::fs::write(home.join(".profile"), "PATH=\"$HOME/bin:$PATH\"\nalias codex-alias='CODEX_HOME=~/.codex-lab codex-tui'\n").unwrap();
        for agent in ["claude", "codex"] {
            let program = stub_agent::link(&root.join("agents"), agent);
            let run = format!("exec '{}' {}", program.display(), stub_agent::TUI.join(" "));
            script(&bin.join(format!("{agent}-tui")), &TUI.replace("THREAD}", &format!("{THREAD}}}")).replace("RUN", &run));
            script(&bin.join(agent), &format!("#!/bin/sh\nprintf '{agent} %s\\n' \"$*\" >> \"$HOME/usual-started\"\n"));
        }
        script(&bin.join("codex-lab"), &LAB.replace("THREAD}", &format!("{THREAD}}}")));
        script(&bin.join("agy-tui"), &format!("#!/bin/sh\nexec '{}' \"$@\"\n", stub_agent::link(&root.join("agents"), "agy").display()));
        script(&bin.join("agy"), "#!/bin/sh\nprintf 'agy %s\\n' \"$*\" >> \"$HOME/usual-started\"\n");
        script(&bin.join("agy-lab"), AGY_LAB);
        script(&bin.join("agy-late"), AGY_LATE);
        script(&bin.join("codex-refuses"), "#!/bin/sh\necho 'no such profile' >&2\nexit 1\n");
        std::env::set_var("HOME", &home);
        std::env::set_var("SHELL", "/bin/zsh");
        std::env::set_var("PATH", "/usr/bin:/bin");
        for var in ["ZDOTDIR", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"] {
            std::env::remove_var(var);
        }
        extern "C" fn remove() {
            let _ = std::fs::remove_dir_all(&self::home().root);
        }
        // SAFETY: `remove` only deletes a folder.
        unsafe { libc::atexit(remove) };
        let made = Home { root, home };
        made.reset();
        made
    })
}

impl Home {
    /// `codex-lab` as it was at first, and nothing started yet.
    pub fn reset(&self) {
        std::fs::write(self.home.join("lab-folder"), self.home.join(".codex-lab").to_string_lossy().as_bytes()).unwrap();
        std::fs::write(self.home.join("lab-models"), r#"{"models":[{"slug":"lab-large","display_name":"Lab Large"},{"slug":"lab-small"}]}"#).unwrap();
        std::fs::write(self.home.join("lab-gemini"), self.home.join(".gemini-lab").to_string_lossy().as_bytes()).unwrap();
        for file in ["lab-args", "usual-started"] {
            let _ = std::fs::remove_file(self.home.join(file));
        }
        if !self.home.join("bin/codex-lab").exists() {
            std::fs::rename(self.home.join("codex-lab.gone"), self.home.join("bin/codex-lab")).unwrap();
        }
    }

    /// `codex-lab` was renamed or deleted.
    pub fn lose_lab(&self) {
        std::fs::rename(self.home.join("bin/codex-lab"), self.home.join("codex-lab.gone")).unwrap();
    }

    /// `codex-lab` was changed to use another folder.
    pub fn change_lab_folder(&self, folder: &str) {
        std::fs::write(self.home.join("lab-folder"), self.home.join(folder).to_string_lossy().as_bytes()).unwrap();
    }

    pub fn lab_args(&self) -> String {
        std::fs::read_to_string(self.home.join("lab-args")).unwrap_or_default()
    }

    /// How the usual `claude` and `codex` were started, if at all.
    pub fn usual_started(&self) -> String {
        std::fs::read_to_string(self.home.join("usual-started")).unwrap_or_default()
    }

    pub fn server(&self, name: &str) -> Arc<ServerState> {
        // Read in the background otherwise, and nothing is known of the usual folders before.
        fugue_server::terminal_env::login_environment();
        ServerState::new(self.root.join(name), None)
    }
}

pub fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    if resp.ok { Ok(resp.result.unwrap()) } else { Err(resp.error.unwrap_or_default()) }
}

pub fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    call(state, method, params).unwrap_or_else(|e| panic!("{method} failed: {e}"))
}

/// Registers a command and returns its id.
pub fn register(state: &Arc<ServerState>, params: Value) -> String {
    rpc(state, "agent.commands.add", params)["command"]["id"].as_str().unwrap().to_string()
}

/// Ends every terminal of `state`.
pub fn end(state: &Arc<ServerState>) {
    state.shutdown_all();
}

pub fn wait_for<T>(what: &str, mut ready: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(value) = ready() {
            return value;
        }
        assert!(Instant::now() < deadline, "timed out: {what}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

pub fn block(state: &Arc<ServerState>, id: &str) -> Value {
    json!(state.get_block(id).unwrap().snapshot())
}

pub fn screen(state: &Arc<ServerState>, id: &str) -> String {
    rpc(state, "block.capture", json!({ "block_id": id }))["output"].as_str().unwrap_or_default().to_string()
}
