//! The `fugue` command for the terminals this server hosts.
//!
//! A terminal the Terminal app opened itself got `FUGUE_CLI` and the CLI's folder at the front of
//! `PATH` from the app. A server-hosted terminal inherits only this server's environment, and a
//! server started by launchd or the menu bar helper has a bare `PATH`, so `fugue` was not found in
//! its terminals. The server now adds them itself: the app's `fugue` when this binary is the one
//! inside `Fugue.app/Contents/Helpers` (directly or in `Fugue Server.app`), else a `fugue` (`fugue.exe`) beside the binary.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

/// The `fugue` CLI that goes with the server binary at `exe`, when it exists.
pub fn cli_for_server_binary(exe: &Path) -> Option<PathBuf> {
    let dir = exe.parent()?;
    let mut candidates = Vec::new();
    // `Fugue.app/Contents/Helpers/fugue-server`, or the server inside the menu bar helper's
    // bundle (`Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server`), which
    // gives it its own macOS privacy identity.
    let helpers = if dir.file_name().is_some_and(|n| n == "MacOS") {
        crate::permissions_rpc::enclosing_bundle(exe).and_then(|b| b.parent().map(Path::to_path_buf))
    } else {
        Some(dir.to_path_buf())
    };
    if let Some(helpers) = helpers.filter(|h| h.file_name().is_some_and(|n| n == "Helpers")) {
        if let Some(contents) = helpers
            .parent()
            .filter(|c| c.file_name().is_some_and(|n| n == "Contents"))
        {
            candidates.push(contents.join("Resources/bin/fugue"));
        }
    }
    candidates.push(dir.join(if cfg!(windows) { "fugue.exe" } else { "fugue" }));
    candidates.into_iter().find(|p| p.is_file())
}

/// `PATH` with `dir` in front, unless it is already there.
pub fn path_with(dir: &Path, path: Option<OsString>) -> OsString {
    let mut parts: Vec<PathBuf> = path
        .as_deref()
        .map(|p| std::env::split_paths(p).collect())
        .unwrap_or_default();
    parts.retain(|p| p != dir);
    parts.insert(0, dir.to_path_buf());
    std::env::join_paths(parts).unwrap_or_else(|_| dir.as_os_str().to_owned())
}

/// `FUGUE_CLI` (when a CLI goes with this server) and `PATH` for a new terminal.
///
/// `PATH` is the user's login-shell `PATH` (plus the folders agent installers use), with the CLI's
/// folder in front. A server started by launchd, the menu bar helper or a GUI app has only
/// `/usr/bin:/bin:/usr/sbin:/sbin`, and a terminal opened with a command (`fugue split -- codex`,
/// `window new -- claude`) is spawned by name from this `PATH`: `claude` in `~/.local/bin` was
/// "not found", and a program that runs `node` would not find it either.
pub fn cli_environment() -> Vec<(String, String)> {
    // The CLI next to this binary does not change; the PATH is composed per terminal from the
    // server's current PATH and the (cached) login environment, so a changed HOME/PATH counts.
    static CLI: OnceLock<Option<PathBuf>> = OnceLock::new();
    let cli = CLI
        .get_or_init(|| std::env::current_exe().ok().and_then(|exe| cli_for_server_binary(&exe)))
        .clone();
    let base = terminal_path();
    let mut env = Vec::new();
    let path = match cli.as_deref().and_then(Path::parent) {
        Some(dir) => path_with(dir, base),
        None => base.unwrap_or_default(),
    };
    if let Some(cli) = &cli {
        env.push(("FUGUE_CLI".to_string(), cli.to_string_lossy().into_owned()));
    }
    if !path.is_empty() {
        env.push(("PATH".to_string(), path.to_string_lossy().into_owned()));
    }
    env
}

/// Starts finding the login-shell `PATH` in the background, so the first terminal does not wait.
pub fn warm() {
    std::thread::spawn(|| {
        let _ = login_environment();
    });
}

/// The `PATH` terminals start with ([`compose_path`] of this server's `PATH`, the login shell's
/// and the folders agent installers use, `agent_launch::locate::search_dirs`).
pub fn terminal_path() -> Option<OsString> {
    let split = |p: Option<OsString>| -> Vec<PathBuf> { p.map(|p| std::env::split_paths(&p).collect()).unwrap_or_default() };
    let parts = compose_path(
        &split(std::env::var_os("PATH")),
        &split(login_shell_path()),
        &crate::agent_launch::locate::search_dirs(&crate::agent_launch::locate::LocateEnv::current()),
    );
    std::env::join_paths(parts).ok().filter(|p| !p.is_empty())
}

/// The system's default folders: what a server started by launchd, a GUI app or a service has.
const SYSTEM_DIRS: &[&str] = &["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/usr/local/bin", "/usr/local/sbin"];

/// The terminals' `PATH`: folders this server was started with on purpose (anything in its `PATH`
/// beyond the system defaults: a test's stubs, a user's override) first, then the login shell's
/// `PATH` in its order, then the rest of the server's and the agent folders; each folder once.
pub fn compose_path(server: &[PathBuf], login: &[PathBuf], agent_dirs: &[PathBuf]) -> Vec<PathBuf> {
    let is_system = |p: &PathBuf| SYSTEM_DIRS.iter().any(|d| p == Path::new(d));
    let mut out: Vec<PathBuf> = Vec::new();
    let mut add = |p: &PathBuf| {
        if !p.as_os_str().is_empty() && !out.contains(p) {
            out.push(p.clone());
        }
    };
    server.iter().filter(|p| !is_system(p)).for_each(&mut add);
    login.iter().for_each(&mut add);
    server.iter().for_each(&mut add);
    agent_dirs.iter().for_each(&mut add);
    out
}

/// The user's login shell's `PATH`, from [`login_environment`].
fn login_shell_path() -> Option<OsString> {
    login_environment()
        .into_iter()
        .find(|(k, _)| k == "PATH")
        .map(|(_, v)| OsString::from(v))
        .filter(|v| !v.is_empty())
}

/// Variables of one shell, never handed on: they describe that shell, its terminal or Fugue.
const SHELL_LOCAL: &[&str] = &[
    "PWD", "OLDPWD", "SHLVL", "_", "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID",
    "COLORTERM", "COLUMNS", "LINES", "TTY", "ZDOTDIR", "PS1", "PS2", "PROMPT", "RPROMPT", "NO_COLOR",
];

/// The user's interactive login shell's environment (`$SHELL -lic env`: `.zprofile`, `.zshrc`,
/// proxies, LANG, nvm, Homebrew…), without one shell's own variables and Fugue's. Read in the
/// background when the server starts and again when over 60 s old (the last value is used
/// meanwhile); empty on Windows, without a shell, or when the shell takes over 6 s.
type LoginEnvKey = (Option<OsString>, Option<OsString>);
static LOGIN_ENV_CACHE: std::sync::Mutex<Option<(LoginEnvKey, std::time::Instant, Vec<(String, String)>)>> =
    std::sync::Mutex::new(None);

/// [`login_environment`] when it has been read already (its last value, never waited for);
/// None until then, or when the read gave nothing (failed or timed out). Starts reading it
/// otherwise.
pub fn login_environment_if_read() -> Option<Vec<(String, String)>> {
    let key: LoginEnvKey = (std::env::var_os("HOME"), std::env::var_os("SHELL"));
    let cached = LOGIN_ENV_CACHE.lock().ok().and_then(|c| c.clone()).filter(|(k, _, _)| *k == key);
    match cached {
        Some((_, _, env)) => (!env.is_empty()).then_some(env),
        None => {
            static WARMING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
            if !WARMING.swap(true, std::sync::atomic::Ordering::SeqCst) {
                warm();
            }
            None
        }
    }
}

pub fn login_environment() -> Vec<(String, String)> {
    use std::time::{Duration, Instant};
    type Key = LoginEnvKey;
    static REFRESHING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let cache = &LOGIN_ENV_CACHE;
    // One cache per HOME and SHELL: another user's folder or shell reads its own environment.
    let key: Key = (std::env::var_os("HOME"), std::env::var_os("SHELL"));
    let cached = cache
        .lock()
        .ok()
        .and_then(|c| c.clone())
        .filter(|(k, _, _)| *k == key)
        .map(|(_, at, env)| (at, env));
    match cached {
        Some((at, env)) => {
            if at.elapsed() > Duration::from_secs(60)
                && !REFRESHING.swap(true, std::sync::atomic::Ordering::SeqCst)
            {
                let key = key.clone();
                std::thread::spawn(move || {
                    let fresh = read_login_environment();
                    if let (Some(fresh), Ok(mut c)) = (fresh, LOGIN_ENV_CACHE.lock()) {
                        *c = Some((key, Instant::now(), fresh));
                    }
                    REFRESHING.store(false, std::sync::atomic::Ordering::SeqCst);
                });
            }
            env
        }
        None => {
            let env = read_login_environment().unwrap_or_default();
            if let Ok(mut c) = cache.lock() {
                *c = Some((key, Instant::now(), env.clone()));
            }
            env
        }
    }
}

/// The user's login shell (`$SHELL` when it is an absolute path to a file, else `/bin/zsh`).
#[cfg(unix)]
pub fn login_shell() -> PathBuf {
    std::env::var("SHELL")
        .ok()
        .filter(|s| s.starts_with('/') && Path::new(s).is_file())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/bin/zsh"))
}

#[cfg(unix)]
fn read_login_environment() -> Option<Vec<(String, String)>> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    let shell = login_shell();
    let fish = shell.ends_with("fish");
    let script = if fish {
        "printf '__FUGUE_LOGIN_ENV__'; env -0".to_string()
    } else {
        "printf '__FUGUE_LOGIN_ENV__'; command env -0".to_string()
    };
    let mut child = Command::new(&shell)
        .args(["-l", "-i", "-c", &script])
        .env_remove("NO_COLOR")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut stdout = child.stdout.take()?;
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut out = Vec::new();
        let _ = stdout.read_to_end(&mut out);
        let _ = tx.send(out);
    });
    let out = match rx.recv_timeout(std::time::Duration::from_secs(6)) {
        Ok(out) => out,
        Err(_) => {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
    };
    let _ = child.wait();
    parse_login_environment(&String::from_utf8_lossy(&out))
}

#[cfg(not(unix))]
fn read_login_environment() -> Option<Vec<(String, String)>> {
    None
}

/// `NAME=value` entries (NUL-separated) after the marker, without shell-local and Fugue variables.
fn parse_login_environment(out: &str) -> Option<Vec<(String, String)>> {
    const MARK: &str = "__FUGUE_LOGIN_ENV__";
    let start = out.rfind(MARK)? + MARK.len();
    let vars: Vec<(String, String)> = out[start..]
        .split('\0')
        .filter_map(|entry| {
            let (k, v) = entry.split_once('=')?;
            let k = k.trim_start_matches('\n');
            let valid = !k.is_empty() && k.chars().all(|c| c == '_' || c.is_ascii_alphanumeric());
            (valid && !SHELL_LOCAL.contains(&k) && !k.starts_with("FUGUE_")).then(|| (k.to_string(), v.to_string()))
        })
        .collect();
    (!vars.is_empty()).then_some(vars)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Scratch(PathBuf);
    impl Scratch {
        fn new() -> Self {
            let dir =
                std::env::temp_dir().join(format!("fugue-terminal-env-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir_all(&dir).unwrap();
            Scratch(dir)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn touch(path: &Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"").unwrap();
    }

    #[test]
    fn the_app_bundles_cli_goes_with_the_helper_server() {
        let root = Scratch::new();
        let app = root.path().join("Fugue.app/Contents");
        touch(&app.join("Helpers/fugue-server"));
        touch(&app.join("Resources/bin/fugue"));
        assert_eq!(
            cli_for_server_binary(&app.join("Helpers/fugue-server")),
            Some(app.join("Resources/bin/fugue"))
        );
    }

    #[test]
    fn the_app_bundles_cli_goes_with_the_server_in_the_helper_bundle() {
        let root = Scratch::new();
        let app = root.path().join("Fugue.app/Contents");
        let exe = app.join("Helpers/Fugue Server.app/Contents/MacOS/fugue-server");
        touch(&exe);
        touch(&app.join("Resources/bin/fugue"));
        assert_eq!(cli_for_server_binary(&exe), Some(app.join("Resources/bin/fugue")));
    }

    #[test]
    fn a_standalone_server_uses_the_fugue_beside_it_or_none() {
        let root = Scratch::new();
        let exe = root.path().join("bin/fugue-server");
        touch(&exe);
        assert_eq!(cli_for_server_binary(&exe), None);
        let sibling = root.path().join(if cfg!(windows) {
            "bin/fugue.exe"
        } else {
            "bin/fugue"
        });
        touch(&sibling);
        assert_eq!(cli_for_server_binary(&exe), Some(sibling));
    }

    #[test]
    fn the_login_environment_is_read_after_profile_noise_without_shell_locals() {
        let out = "Welcome!\n__FUGUE_LOGIN_ENV__HTTPS_PROXY=http://127.0.0.1:7890\0LANG=zh_CN.UTF-8\0PWD=/tmp\0SHLVL=2\0FUGUE_PANE=block:x\0MULTI=a\nb\0_=/usr/bin/env\0";
        let vars = parse_login_environment(out).unwrap();
        assert_eq!(
            vars,
            vec![
                ("HTTPS_PROXY".to_string(), "http://127.0.0.1:7890".to_string()),
                ("LANG".to_string(), "zh_CN.UTF-8".to_string()),
                ("MULTI".to_string(), "a\nb".to_string()),
            ]
        );
        assert_eq!(parse_login_environment("no marker"), None);
    }

    #[cfg(unix)]
    #[test]
    fn terminals_get_the_login_shells_path_and_the_agent_folders() {
        // The login shell is the real one here; whatever it is, the server's own PATH and the
        // agent installer folders that exist are in, each once.
        let path = terminal_path().expect("a PATH");
        let parts: Vec<PathBuf> = std::env::split_paths(&path).collect();
        for own in std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()) {
            if !own.as_os_str().is_empty() {
                assert!(parts.contains(&own), "{own:?} missing from {parts:?}");
            }
        }
        let mut seen = std::collections::HashSet::new();
        assert!(parts.iter().all(|p| seen.insert(p.clone())), "no folder twice: {parts:?}");
    }

    #[test]
    fn folders_the_server_was_started_with_on_purpose_come_before_the_login_path() {
        let p = |v: &[&str]| v.iter().map(PathBuf::from).collect::<Vec<_>>();
        // A test (or a user) puts stubs first: they stay first.
        let composed = compose_path(
            &p(&["/tmp/stubs", "/usr/bin", "/bin"]),
            &p(&["/Users/u/.local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin"]),
            &p(&["/Users/u/.local/bin", "/Users/u/.bun/bin"]),
        );
        assert_eq!(
            composed,
            p(&["/tmp/stubs", "/Users/u/.local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", "/Users/u/.bun/bin"])
        );
        // launchd's bare PATH: the login shell's order wins (Homebrew git before /usr/bin/git).
        let composed = compose_path(&p(&["/usr/bin", "/bin", "/usr/sbin", "/sbin"]), &p(&["/opt/homebrew/bin", "/usr/bin", "/bin"]), &[]);
        assert_eq!(composed, p(&["/opt/homebrew/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]));
    }

    #[test]
    fn the_cli_folder_goes_first_in_path_once() {
        let dir = PathBuf::from(if cfg!(windows) {
            r"C:\Fugue\bin"
        } else {
            "/Applications/Fugue.app/Contents/Resources/bin"
        });
        let base = std::env::join_paths([
            PathBuf::from(if cfg!(windows) {
                r"C:\Windows"
            } else {
                "/usr/bin"
            }),
            dir.clone(),
        ])
        .unwrap();
        let joined = path_with(&dir, Some(base));
        let parts: Vec<PathBuf> = std::env::split_paths(&joined).collect();
        assert_eq!(parts.first(), Some(&dir));
        assert_eq!(parts.iter().filter(|p| **p == dir).count(), 1);
        assert_eq!(path_with(&dir, None), dir.as_os_str());
    }
}
