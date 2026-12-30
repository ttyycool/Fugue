use portable_pty::{native_pty_system, CommandBuilder, MasterPty, PtySize};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::PathBuf;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum PtyError {
    #[error("failed to open PTY: {0}")]
    Open(String),
    #[error("failed to spawn child process: {0}")]
    Spawn(String),
    #[error("failed to resize PTY: {0}")]
    Resize(String),
    #[error("pty IO error: {0}")]
    Io(#[from] std::io::Error),
}

/// Serialized for a PTY holder (`holder`): fields are only ever added, with defaults, so a holder
/// started from an older or newer binary still reads it.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct SpawnRequest {
    pub shell: Option<String>,
    pub command: Option<Vec<String>>,
    pub cwd: PathBuf,
    pub cols: u16,
    pub rows: u16,
    pub cell_width: u16,
    pub cell_height: u16,
    pub env: HashMap<String, String>,
    pub shell_integration_dir: Option<PathBuf>,
}

/// The parts both a directly hosted terminal and a PTY holder need. Only the
/// direct terminal takes a portable-pty writer: dropping it sends EOF, which
/// would interrupt a handover, and leaking it costs a descriptor per closed tab.
pub(crate) struct SpawnedPty {
    pub master: Box<dyn MasterPty + Send>,
    pub reader: Box<dyn Read + Send>,
    pub child: Box<dyn portable_pty::Child + Send + Sync>,
    pub pid: i32,
}

pub struct PtyHandle {
    pub master: Box<dyn MasterPty + Send>,
    pub reader: Box<dyn Read + Send>,
    pub writer: Box<dyn Write + Send>,
    pub child: Box<dyn portable_pty::Child + Send + Sync>,
    pub pid: i32,
}

pub fn default_shell_program_name() -> String {
    let shell = default_shell();
    #[cfg(windows)]
    {
        std::path::Path::new(&shell)
            .file_stem()
            .and_then(|s| s.to_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("powershell")
            .to_string()
    }
    #[cfg(not(windows))]
    {
        std::path::Path::new(&shell)
            .file_name()
            .and_then(|s| s.to_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(if cfg!(target_os = "macos") { "zsh" } else { "bash" })
            .to_string()
    }
}

fn default_shell() -> String {
    #[cfg(windows)]
    {
        if let Some(pwsh) = find_on_path("pwsh.exe") {
            return pwsh;
        }
        if let Some(ps) = find_on_path("powershell.exe") {
            return ps;
        }
        std::env::var("COMSPEC").unwrap_or_else(|_| "cmd.exe".to_string())
    }
    #[cfg(target_os = "macos")]
    {
        std::env::var("SHELL")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "/bin/zsh".to_string())
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Ok(sh) = std::env::var("SHELL") {
            if !sh.is_empty() && std::path::Path::new(&sh).exists() {
                return sh;
            }
        }
        for candidate in ["/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/bin/sh"] {
            if std::path::Path::new(candidate).exists() {
                return candidate.to_string();
            }
        }
        "/bin/sh".to_string()
    }
}

#[cfg(windows)]
fn find_on_path(executable: &str) -> Option<String> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(executable);
        if candidate.is_file() {
            return Some(candidate.to_string_lossy().into_owned());
        }
    }
    None
}

fn default_home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .filter(|p| p.is_dir())
}

impl PtyHandle {
    pub fn spawn(req: SpawnRequest) -> Result<Self, PtyError> {
        let SpawnedPty { master, reader, child, pid } = SpawnedPty::spawn(req)?;
        let writer = master.take_writer().map_err(|e| PtyError::Open(e.to_string()))?;
        // So that letting go of them closes the terminal at any moment, without a wait (`console`).
        #[cfg(windows)]
        let (master, writer): (Box<dyn MasterPty + Send>, Box<dyn Write + Send>) =
            (Box::new(crate::console::ConsoleMaster::new(master)), Box::new(crate::console::ConsoleInput::new(writer)));
        Ok(Self { master, reader, writer, child, pid })
    }
}

impl SpawnedPty {
    pub(crate) fn spawn(req: SpawnRequest) -> Result<Self, PtyError> {
        let pty_system = native_pty_system();
        let size = PtySize {
            rows: req.rows.max(1),
            cols: req.cols.max(1),
            pixel_width: req.cols.saturating_mul(req.cell_width.max(1)),
            pixel_height: req.rows.saturating_mul(req.cell_height.max(1)),
        };
        let pair = pty_system
            .openpty(size)
            .map_err(|e| PtyError::Open(e.to_string()))?;

        let resolved_shell = req
            .shell
            .clone()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(default_shell);

        let mut cmd = if let Some(argv) = req.command.as_ref().filter(|v| !v.is_empty()) {
            let mut c = CommandBuilder::new(&argv[0]);
            for arg in &argv[1..] {
                c.arg(arg);
            }
            c
        } else {
            let mut c = CommandBuilder::new(&resolved_shell);
            if !cfg!(windows) {
                // Login shell matching standard macOS/Linux terminal behavior
                c.arg("-l");
            } else if crate::process::is_powershell(&resolved_shell) {
                // Emit OSC 7 cwd + OSC 133;A prompt markers on every PowerShell prompt
                // (PowerShell's `cd` updates `$PWD`, not Win32 PEB CurrentDirectory),
                // while preserving the user's `$PROFILE` prompt and `$LASTEXITCODE`.
                c.arg("-NoLogo");
                c.arg("-NoExit");
                c.arg("-Command");
                c.arg(concat!(
                    "if (-not $global:__fugue_prompt_hooked) { ",
                    "$global:__fugue_prompt_hooked = $true; ",
                    "$global:__fugue_orig_prompt = if (Test-Path Function:\\prompt) { $function:prompt } ",
                    "else { { 'PS ' + $executionContext.SessionState.Path.CurrentLocation + ('>' * ($nestedPromptLevel + 1)) + ' ' } }; ",
                    "function global:prompt { ",
                    "$__fg_ec = $global:LASTEXITCODE; ",
                    "$__fg_e = [string][char]27; $__fg_b = [string][char]7; ",
                    "$__fg_out = ''; ",
                    "try { ",
                    "$__fg_loc = $executionContext.SessionState.Path.CurrentLocation; ",
                    "if ($__fg_loc.Provider.Name -eq 'FileSystem') { ",
                    "$__fg_p = $__fg_loc.ProviderPath -replace '\\\\', '/'; ",
                    "$__fg_esc = [System.Uri]::EscapeUriString($__fg_p); ",
                    "$__fg_out += $__fg_e + ']7;file://localhost/' + $__fg_esc + $__fg_b ",
                    "} ",
                    "} catch {}; ",
                    "$__fg_out += $__fg_e + ']133;A' + $__fg_b; ",
                    "try { [Console]::Write($__fg_out) } catch {}; ",
                    "$global:LASTEXITCODE = $__fg_ec; ",
                    "& $global:__fugue_orig_prompt ",
                    "} ",
                    "}"
                ));
            }
            c
        };

        if req.cwd.is_dir() {
            cmd.cwd(&req.cwd);
        } else if let Some(home) = default_home_dir() {
            cmd.cwd(home);
        }

        // Standard terminal environment. A server started from an agent's tool shell inherits its
        // NO_COLOR=1, and every pane would then run color-free programs; a pane asks for it in `req.env`.
        cmd.env_remove("NO_COLOR");
        cmd.env("TERM", "xterm-256color");
        cmd.env("COLORTERM", "truecolor");
        cmd.env("TERM_PROGRAM", "Fugue");
        for (k, v) in &req.env {
            cmd.env(k, v);
        }

        // Optional shell integration for zsh (ZDOTDIR) when no explicit command was given
        #[cfg(unix)]
        if req.command.is_none() {
            if let Some(dir) = &req.shell_integration_dir {
                if resolved_shell.ends_with("zsh") {
                    let zsh_dir = dir.join("zsh");
                    if zsh_dir.join(".zshenv").exists() {
                        if let Ok(orig) = std::env::var("ZDOTDIR") {
                            cmd.env("FUGUE_ORIGINAL_ZDOTDIR", orig);
                        }
                        cmd.env("ZDOTDIR", zsh_dir);
                    }
                }
            }
        }

        let child = pair
            .slave
            .spawn_command(cmd)
            .map_err(|e| PtyError::Spawn(e.to_string()))?;
        let pid = child.process_id().map(|p| p as i32).unwrap_or(0);
        drop(pair.slave);

        let reader = pair
            .master
            .try_clone_reader()
            .map_err(|e| PtyError::Open(e.to_string()))?;
        Ok(Self { master: pair.master, reader, child, pid })
    }
}

impl PtyHandle {
    pub fn resize(
        &self,
        cols: u16,
        rows: u16,
        cell_width: u16,
        cell_height: u16,
    ) -> Result<(), PtyError> {
        let size = PtySize {
            rows: rows.max(1),
            cols: cols.max(1),
            pixel_width: cols.saturating_mul(cell_width.max(1)),
            pixel_height: rows.saturating_mul(cell_height.max(1)),
        };
        self.master
            .resize(size)
            .map_err(|e| PtyError::Resize(e.to_string()))
    }

    #[cfg(unix)]
    pub fn master_raw_fd(&self) -> Option<i32> {
        self.master.as_raw_fd()
    }

    #[cfg(not(unix))]
    pub fn master_raw_fd(&self) -> Option<i32> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    #[test]
    fn spawns_command_and_reads_output() {
        let command = if cfg!(windows) {
            vec![
                "cmd.exe".to_string(),
                "/C".to_string(),
                "echo FUGUE_PTY_OK".to_string(),
            ]
        } else {
            vec![
                "/bin/sh".to_string(),
                "-c".to_string(),
                "printf 'FUGUE_PTY_OK\\n'".to_string(),
            ]
        };
        let mut handle = PtyHandle::spawn(SpawnRequest {
            shell: None,
            command: Some(command),
            cwd: std::env::temp_dir(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            env: HashMap::new(),
            shell_integration_dir: None,
        })
        .unwrap();

        let mut buf = [0u8; 4096];
        let mut collected = String::new();
        for _ in 0..20 {
            match handle.reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    collected.push_str(&String::from_utf8_lossy(&buf[..n]));
                    if collected.contains("FUGUE_PTY_OK") {
                        break;
                    }
                    // Windows' console asks where the cursor is and waits for the terminal's answer.
                    if cfg!(windows) && collected.ends_with("\x1b[6n") {
                        handle.writer.write_all(b"\x1b[1;1R").unwrap();
                        handle.writer.flush().unwrap();
                    }
                }
                Err(_) => break,
            }
        }
        assert!(collected.contains("FUGUE_PTY_OK"), "got: {collected:?}");
        let _ = handle.child.wait();
    }

    /// On Windows also before its console was told where the cursor is (`console`): this used to hang.
    #[test]
    fn a_terminal_can_be_closed_as_soon_as_it_is_open() {
        let (tell, closed) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let program = if cfg!(windows) { "cmd.exe" } else { "/bin/cat" };
            let PtyHandle { master, mut reader, writer, mut child, .. } = PtyHandle::spawn(SpawnRequest {
                command: Some(vec![program.to_string()]),
                cwd: std::env::temp_dir(),
                cols: 80,
                rows: 24,
                cell_width: 9,
                cell_height: 20,
                ..Default::default()
            })
            .unwrap();
            // Its output is read to the end, as the server does. On Windows that is when the
            // console's host process has ended.
            let output = std::thread::spawn(move || while matches!(reader.read(&mut [0u8; 4096]), Ok(n) if n > 0) {});
            drop(writer);
            drop(master);
            tell.send("let go").unwrap();
            let _ = child.kill();
            let _ = child.wait();
            tell.send("its program ended").unwrap();
            output.join().unwrap();
            tell.send("its output ended").unwrap();
        });
        for step in ["let go", "its program ended", "its output ended"] {
            assert_eq!(closed.recv_timeout(std::time::Duration::from_secs(30)), Ok(step), "waiting for: {step}");
        }
    }

    #[cfg(unix)]
    fn no_color_seen_by_pane(env: HashMap<String, String>) -> String {
        let mut handle = PtyHandle::spawn(SpawnRequest {
            shell: None,
            command: Some(vec![
                "/bin/sh".to_string(),
                "-c".to_string(),
                "printf 'NO_COLOR=[%s]\\n' \"${NO_COLOR-unset}\"".to_string(),
            ]),
            cwd: std::env::temp_dir(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            env,
            shell_integration_dir: None,
        })
        .unwrap();
        let mut buf = [0u8; 4096];
        let mut collected = String::new();
        for _ in 0..20 {
            match handle.reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    collected.push_str(&String::from_utf8_lossy(&buf[..n]));
                    if collected.contains("]") {
                        break;
                    }
                }
            }
        }
        let _ = handle.child.wait();
        collected
    }

    /// A server launched from an agent's tool shell carries NO_COLOR=1; its panes must not inherit it,
    /// but a pane that asks for it keeps it.
    #[cfg(unix)]
    #[test]
    fn pane_does_not_inherit_servers_no_color() {
        std::env::set_var("NO_COLOR", "1");
        let inherited = no_color_seen_by_pane(HashMap::new());
        assert!(inherited.contains("NO_COLOR=[unset]"), "got: {inherited:?}");

        let requested = no_color_seen_by_pane(HashMap::from([("NO_COLOR".to_string(), "1".to_string())]));
        assert!(requested.contains("NO_COLOR=[1]"), "got: {requested:?}");
    }
}
