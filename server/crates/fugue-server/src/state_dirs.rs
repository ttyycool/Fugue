//! Where the server keeps its files.
//!
//! Two directories:
//!
//! - the **runtime directory** holds what lives only as long as the server: its sockets
//!   (`server.sock`, `control.sock`; Unix socket paths must stay short), `server.pid`,
//!   `server.lock`, `server.http`, `server-info.json`, `server.log`, and the GUI apps'
//!   per-process control sockets. macOS: `/tmp/fugue-<uid>`; Linux: `$XDG_RUNTIME_DIR/fugue`,
//!   else `/tmp/fugue-<uid>`; Windows: `%LOCALAPPDATA%\Fugue` (its sockets are named pipes).
//! - the **persistent directory** holds what must survive a reboot: `server-config.json` (the
//!   token, LAN and relay settings), `server.token`, `relay-tunnel.json` (the relay address's
//!   identity), `feishu-config.json`, `feishu-bindings.json` and `web-shell.json` (the permanent
//!   Web Shell link). macOS:
//!   `~/Library/Application Support/Fugue/server`; Linux: `$XDG_STATE_HOME/fugue`, else
//!   `~/.local/state/fugue`; Windows: `%LOCALAPPDATA%\Fugue\server`.
//!
//! `--state-dir DIR` puts both in `DIR`, as before (dev builds, tests, the Linux service and
//! remote hosts use it). Naming the default runtime directory there, as launchers written
//! before this split do, means the default layout.
//!
//! Older versions kept everything in what is now the runtime directory, which on macOS and
//! often on Linux is cleared at reboot. On start the persistent files found there are moved to
//! the persistent directory once (see [`migrate_persistent_files`]).

use std::collections::HashMap;
use std::path::{Path, PathBuf};

/// The files that must survive a reboot, all of them private to the user.
pub const PERSISTENT_FILES: &[&str] = &[
    "server-config.json",
    "server.token",
    "relay-tunnel.json",
    "feishu-config.json",
    "feishu-bindings.json",
    "web-shell.json",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    MacOS,
    Linux,
    Windows,
}

impl Platform {
    pub fn current() -> Self {
        if cfg!(target_os = "macos") {
            Platform::MacOS
        } else if cfg!(windows) {
            Platform::Windows
        } else {
            Platform::Linux
        }
    }
}

/// What the directories are derived from; [`PlatformEnv::current`] for this process, any
/// platform in tests.
#[derive(Debug, Clone)]
pub struct PlatformEnv {
    pub platform: Platform,
    pub uid: u32,
    pub vars: HashMap<String, String>,
    pub temp_dir: PathBuf,
}

impl PlatformEnv {
    pub fn current() -> Self {
        #[cfg(unix)]
        let uid = unsafe { libc::getuid() };
        #[cfg(not(unix))]
        let uid = 0;
        Self {
            platform: Platform::current(),
            uid,
            vars: std::env::vars().collect(),
            temp_dir: std::env::temp_dir(),
        }
    }

    fn var(&self, key: &str) -> Option<&str> {
        self.vars.get(key).map(|v| v.trim()).filter(|v| !v.is_empty())
    }

    /// An absolute Unix path from `key` (the XDG base directory spec ignores relative ones).
    fn unix_dir(&self, key: &str) -> Option<PathBuf> {
        self.var(key).filter(|v| v.starts_with('/')).map(PathBuf::from)
    }

    fn windows_local_app_data(&self) -> Option<PathBuf> {
        self.var("LOCALAPPDATA").map(PathBuf::from).or_else(|| {
            self.var("USERPROFILE").map(|p| PathBuf::from(p).join("AppData").join("Local"))
        })
    }

    pub fn runtime_dir(&self) -> PathBuf {
        match self.platform {
            Platform::MacOS => PathBuf::from(format!("/tmp/fugue-{}", self.uid)),
            Platform::Linux => self
                .unix_dir("XDG_RUNTIME_DIR")
                .map(|d| d.join("fugue"))
                .unwrap_or_else(|| PathBuf::from(format!("/tmp/fugue-{}", self.uid))),
            Platform::Windows => self
                .var("LOCALAPPDATA")
                .map(PathBuf::from)
                .unwrap_or_else(|| self.temp_dir.clone())
                .join("Fugue"),
        }
    }

    /// The persistent directory, or `None` when there is no home to put it in (then the runtime
    /// directory keeps everything, as before).
    pub fn persistent_dir(&self) -> Option<PathBuf> {
        match self.platform {
            Platform::MacOS => self.unix_dir("HOME").map(|home| {
                home.join("Library").join("Application Support").join("Fugue").join("server")
            }),
            Platform::Linux => self
                .unix_dir("XDG_STATE_HOME")
                .or_else(|| self.unix_dir("HOME").map(|h| h.join(".local").join("state")))
                .map(|d| d.join("fugue")),
            Platform::Windows => self.windows_local_app_data().map(|d| d.join("Fugue").join("server")),
        }
    }
}

/// The directories one server uses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StateLayout {
    pub runtime_dir: PathBuf,
    pub persistent_dir: PathBuf,
    /// Where older versions kept the persistent files, to move them from (the default layout's
    /// runtime directory); `None` with `--state-dir`.
    pub legacy_dir: Option<PathBuf>,
}

impl StateLayout {
    /// The layout for `--state-dir` (`None`: not given).
    pub fn resolve(state_dir: Option<PathBuf>, env: &PlatformEnv) -> Self {
        let runtime_dir = env.runtime_dir();
        match state_dir {
            Some(dir) if !same_dir(&dir, &runtime_dir) => Self::single(dir),
            _ => {
                let persistent_dir = env.persistent_dir().unwrap_or_else(|| runtime_dir.clone());
                let legacy_dir = (persistent_dir != runtime_dir).then(|| runtime_dir.clone());
                Self { runtime_dir, persistent_dir, legacy_dir }
            }
        }
    }

    /// For this process: its platform and environment.
    pub fn resolve_current(state_dir: Option<PathBuf>) -> Self {
        Self::resolve(state_dir, &PlatformEnv::current())
    }

    /// Everything in one directory (`--state-dir`, tests).
    pub fn single(dir: PathBuf) -> Self {
        Self { runtime_dir: dir.clone(), persistent_dir: dir, legacy_dir: None }
    }

    pub fn is_split(&self) -> bool {
        !same_dir(&self.runtime_dir, &self.persistent_dir)
    }

    pub fn plugins_dir(&self, platform: Platform) -> PathBuf {
        let mut env = PlatformEnv::current();
        env.platform = platform;
        self.plugins_dir_for(&env)
    }

    fn plugins_dir_for(&self, env: &PlatformEnv) -> PathBuf {
        let isolated = self.persistent_dir.join("plugins");
        if !self.is_split() {
            return isolated;
        }
        if let Some(path) = env.var("FUGUE_PLUGINS_DIR").map(PathBuf::from).filter(|p| p.is_absolute()) {
            return path;
        }
        match env.platform {
            Platform::Windows => env.var("APPDATA").map(PathBuf::from)
                .or_else(|| env.var("USERPROFILE").map(|p| PathBuf::from(p).join("AppData").join("Roaming")))
                .map(|p| p.join("Fugue").join("plugins")),
            platform => (platform == Platform::Linux).then(|| env.unix_dir("XDG_CONFIG_HOME")).flatten()
                .or_else(|| env.unix_dir("HOME").map(|p| p.join(".config")))
                .map(|p| p.join("fugue").join("plugins")),
        }.unwrap_or(isolated)
    }

    /// Where the agents' status line reports are kept (`fugue __internal statusline` writes
    /// them, the Feishu card footer reads them). The server names it to its terminals as
    /// `FUGUE_STATUSLINE_DIR`. It is also where the CLI writes without that variable when the
    /// Fugue app started both: `<state dir>/statusline` under `--state-dir` (the app gives its
    /// terminals the same `FUGUE_STATE_DIR`), and on macOS otherwise
    /// `~/Library/Application Support/Fugue/statusline`, beside the persistent directory.
    pub fn statusline_dir(&self, platform: Platform) -> PathBuf {
        let beside = match platform {
            Platform::MacOS if self.is_split() => self.persistent_dir.parent(),
            _ => None,
        };
        beside.unwrap_or(&self.persistent_dir).join("statusline")
    }

    /// Creates both directories (owner only) and moves persistent files left in the legacy
    /// directory. Returns the names of the files it moved.
    pub fn prepare(&self) -> std::io::Result<Vec<String>> {
        create_private_dir(&self.runtime_dir)?;
        create_private_dir(&self.persistent_dir)?;
        Ok(match &self.legacy_dir {
            Some(legacy) if !same_dir(legacy, &self.persistent_dir) => {
                migrate_persistent_files(legacy, &self.persistent_dir)
            }
            _ => Vec::new(),
        })
    }
}

/// The default runtime directory: where the sockets of a server started without
/// `--state-dir` are (the `fugue` CLI looks there).
pub fn default_runtime_dir() -> PathBuf {
    PlatformEnv::current().runtime_dir()
}

/// The default persistent directory (the runtime directory when there is no home).
pub fn default_persistent_dir() -> PathBuf {
    let env = PlatformEnv::current();
    env.persistent_dir().unwrap_or_else(|| env.runtime_dir())
}

fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

/// Whether two paths name the same directory (`/tmp` and `/private/tmp` on macOS do).
pub fn same_dir(a: &Path, b: &Path) -> bool {
    a == b || canonical(a) == canonical(b)
}

fn canonical(path: &Path) -> PathBuf {
    if let Ok(p) = std::fs::canonicalize(path) {
        return p;
    }
    let trimmed: PathBuf = path.components().collect();
    match (trimmed.parent(), trimmed.file_name()) {
        (Some(parent), Some(name)) if !parent.as_os_str().is_empty() => {
            std::fs::canonicalize(parent).map(|p| p.join(name)).unwrap_or(trimmed)
        }
        _ => trimmed,
    }
}

/// Moves each of [`PERSISTENT_FILES`] from `from` to `to` when `to` lacks it: copied to a
/// private temporary file, linked into place only if nothing is there yet, then removed from
/// `from`. A file `to` already has wins and the old one is left alone. Returns the names moved.
pub fn migrate_persistent_files(from: &Path, to: &Path) -> Vec<String> {
    let mut moved = Vec::new();
    for name in PERSISTENT_FILES {
        let src = from.join(name);
        let dst = to.join(name);
        let is_file = std::fs::symlink_metadata(&src).map(|m| m.file_type().is_file()).unwrap_or(false);
        if !is_file || std::fs::symlink_metadata(&dst).is_ok() {
            continue;
        }
        match move_file_once(&src, &dst) {
            Ok(true) => moved.push(name.to_string()),
            Ok(false) => {}
            Err(err) => tracing::warn!(file = %src.display(), error = %err, "could not move a server file to its persistent directory"),
        }
    }
    moved
}

/// Copies `src` to `dst` (mode 0600) unless `dst` appears meanwhile, then removes `src`.
/// Whether it placed the file.
fn move_file_once(src: &Path, dst: &Path) -> std::io::Result<bool> {
    use std::io::Write;
    let bytes = std::fs::read(src)?;
    let dir = dst.parent().unwrap_or(Path::new("."));
    let name = dst.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = dir.join(format!(".{name}.migrate-{}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    {
        let mut file = fugue_feishu::private_file::open_private(&tmp)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
    }
    // A hard link never replaces an existing file, so a file written meanwhile wins.
    let placed = match std::fs::hard_link(&tmp, dst) {
        Ok(()) => true,
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => false,
        Err(_) if !dst.exists() => std::fs::rename(&tmp, dst).map(|_| true)?,
        Err(_) => false,
    };
    let _ = std::fs::remove_file(&tmp);
    if placed {
        fugue_feishu::private_file::restrict_permissions(dst);
        let _ = std::fs::remove_file(src);
    }
    Ok(placed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(platform: Platform, vars: &[(&str, &str)]) -> PlatformEnv {
        PlatformEnv {
            platform,
            uid: 501,
            vars: vars.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
            temp_dir: PathBuf::from("/var/tmp"),
        }
    }

    #[test]
    fn plugins_follow_config_unless_isolated() {
        for (platform, expected) in [
            (Platform::MacOS, "/home/sample/.config/fugue/plugins"),
            (Platform::Linux, "/config/fugue/plugins"),
            (Platform::Windows, "/roaming/Fugue/plugins"),
        ] {
            let mut e = env(platform, &[("HOME", "/home/sample"), ("XDG_CONFIG_HOME", "/config"),
                ("APPDATA", "/roaming"), ("LOCALAPPDATA", "/local"), ("FUGUE_PLUGINS_DIR", "relative")]);
            let layout = StateLayout::resolve(None, &e);
            assert_eq!(layout.plugins_dir_for(&e), PathBuf::from(expected));
            e.vars.insert("FUGUE_PLUGINS_DIR".into(), std::env::temp_dir().to_string_lossy().into());
            assert_eq!(layout.plugins_dir_for(&e), std::env::temp_dir());
            assert_eq!(StateLayout::single("test".into()).plugins_dir_for(&e), Path::new("test/plugins"));
        }
    }

    fn temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-state-dirs-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn macos_keeps_sockets_in_tmp_and_settings_in_application_support() {
        let mac = env(Platform::MacOS, &[("HOME", "/Users/me")]);
        let layout = StateLayout::resolve(None, &mac);
        assert_eq!(layout.runtime_dir, PathBuf::from("/tmp/fugue-501"));
        assert_eq!(
            layout.persistent_dir,
            PathBuf::from("/Users/me/Library/Application Support/Fugue/server")
        );
        assert_eq!(layout.legacy_dir, Some(PathBuf::from("/tmp/fugue-501")));
        assert!(layout.is_split());
        // XDG variables mean nothing on macOS.
        let with_xdg = env(Platform::MacOS, &[("HOME", "/Users/me"), ("XDG_RUNTIME_DIR", "/run/user/501")]);
        assert_eq!(StateLayout::resolve(None, &with_xdg), layout);
    }

    #[test]
    fn status_line_reports_are_where_the_cli_writes_them_for_the_app() {
        // The installed app's default: the Swift CLI's `~/Library/Application Support/Fugue/statusline`.
        let mac = StateLayout::resolve(None, &env(Platform::MacOS, &[("HOME", "/Users/me")]));
        assert_eq!(mac.statusline_dir(Platform::MacOS), PathBuf::from("/Users/me/Library/Application Support/Fugue/statusline"));
        // `--state-dir`: with everything else, as the CLI's `<FUGUE_STATE_DIR>/statusline`.
        let single = StateLayout::single(PathBuf::from("/scratch/state"));
        assert_eq!(single.statusline_dir(Platform::MacOS), PathBuf::from("/scratch/state/statusline"));
        assert_eq!(single.statusline_dir(Platform::Linux), PathBuf::from("/scratch/state/statusline"));
        // Elsewhere: with the server's settings.
        let linux = StateLayout::resolve(None, &env(Platform::Linux, &[("HOME", "/home/me")]));
        assert_eq!(linux.statusline_dir(Platform::Linux), PathBuf::from("/home/me/.local/state/fugue/statusline"));
    }

    #[test]
    fn linux_follows_xdg() {
        let full = env(
            Platform::Linux,
            &[("HOME", "/home/me"), ("XDG_RUNTIME_DIR", "/run/user/501"), ("XDG_STATE_HOME", "/data/state")],
        );
        let layout = StateLayout::resolve(None, &full);
        assert_eq!(layout.runtime_dir, PathBuf::from("/run/user/501/fugue"));
        assert_eq!(layout.persistent_dir, PathBuf::from("/data/state/fugue"));

        // A devbox without XDG variables: /tmp and ~/.local/state/fugue, where the service and
        // remote hosts already keep their server (`--state-dir ~/.local/state/fugue`).
        let bare = env(Platform::Linux, &[("HOME", "/home/me"), ("XDG_STATE_HOME", "relative")]);
        let layout = StateLayout::resolve(None, &bare);
        assert_eq!(layout.runtime_dir, PathBuf::from("/tmp/fugue-501"));
        assert_eq!(layout.persistent_dir, PathBuf::from("/home/me/.local/state/fugue"));
        assert_eq!(layout.legacy_dir, Some(PathBuf::from("/tmp/fugue-501")));
    }

    #[test]
    fn windows_keeps_settings_under_local_app_data() {
        let win = env(Platform::Windows, &[("LOCALAPPDATA", r"C:\Users\me\AppData\Local")]);
        let layout = StateLayout::resolve(None, &win);
        let base = PathBuf::from(r"C:\Users\me\AppData\Local").join("Fugue");
        assert_eq!(layout.runtime_dir, base);
        assert_eq!(layout.persistent_dir, base.join("server"));
        assert_eq!(layout.legacy_dir, Some(base), "older versions kept everything in %LOCALAPPDATA%\\Fugue");

        let no_local = env(Platform::Windows, &[]);
        let layout = StateLayout::resolve(None, &no_local);
        assert_eq!(layout.runtime_dir, PathBuf::from("/var/tmp").join("Fugue"));
        assert_eq!(layout.persistent_dir, layout.runtime_dir, "no home: one directory, as before");
        assert_eq!(layout.legacy_dir, None);
    }

    #[test]
    fn state_dir_override_keeps_everything_in_one_directory() {
        let mac = env(Platform::MacOS, &[("HOME", "/Users/me")]);
        let dev = PathBuf::from("/Users/me/Library/Application Support/Fugue Dev");
        let layout = StateLayout::resolve(Some(dev.clone()), &mac);
        assert_eq!(layout, StateLayout::single(dev));
        assert!(!layout.is_split());

        // Launchers written before the split pass the default runtime directory explicitly.
        let explicit_default = StateLayout::resolve(Some(PathBuf::from("/tmp/fugue-501/")), &mac);
        assert_eq!(explicit_default, StateLayout::resolve(None, &mac));

        let linux = env(Platform::Linux, &[("HOME", "/home/me")]);
        let service = StateLayout::resolve(Some(PathBuf::from("/home/me/.local/state/fugue")), &linux);
        assert_eq!(service, StateLayout::single(PathBuf::from("/home/me/.local/state/fugue")));
    }

    #[test]
    fn the_default_runtime_directory_matches_through_symlinks() {
        let real = temp_dir();
        let link = real.parent().unwrap().join(format!("fugue-state-link-{}", uuid::Uuid::new_v4()));
        #[cfg(unix)]
        std::os::unix::fs::symlink(&real, &link).unwrap();
        #[cfg(unix)]
        assert!(same_dir(&link, &real));
        assert!(same_dir(&real.join("missing"), &real.join("missing/")));
        let _ = std::fs::remove_file(&link);
        let _ = std::fs::remove_dir_all(&real);
    }

    #[test]
    fn prepare_moves_the_old_files_once_and_keeps_them_private() {
        let home = temp_dir();
        let legacy = home.join("tmp-fugue");
        std::fs::create_dir_all(&legacy).unwrap();
        for (name, body) in [
            ("server-config.json", r#"{"auth_token":"old-token"}"#),
            ("server.token", "old-token\n"),
            ("relay-tunnel.json", r#"{"tunnel_id":"mac-123456789abc","secret":"0123456789abcdef0123"}"#),
            ("feishu-config.json", r#"{"app_id":"cli_x"}"#),
            ("feishu-bindings.json", "[]"),
            ("web-shell.json", r#"{"enabled":true,"token":"0123456789abcdef0123456789abcdef"}"#),
            ("server.pid", "42\n"),
            ("server.log", "log\n"),
        ] {
            std::fs::write(legacy.join(name), body).unwrap();
        }
        let persistent = home.join("Library/Application Support/Fugue/server");
        let layout = StateLayout {
            runtime_dir: legacy.clone(),
            persistent_dir: persistent.clone(),
            legacy_dir: Some(legacy.clone()),
        };

        let moved = layout.prepare().unwrap();
        assert_eq!(moved, PERSISTENT_FILES.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(std::fs::read_to_string(persistent.join("server.token")).unwrap(), "old-token\n");
        assert!(!legacy.join("server-config.json").exists(), "moved, not copied");
        assert!(legacy.join("server.pid").exists() && legacy.join("server.log").exists(), "runtime files stay");
        assert!(!persistent.join("server.pid").exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for name in PERSISTENT_FILES {
                let mode = std::fs::metadata(persistent.join(name)).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "{name}");
            }
            let mode = std::fs::metadata(&persistent).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700);
        }
        let config = crate::config::PersistedServerConfig::load_or_default(&persistent);
        assert_eq!(config.auth_token, "old-token", "the server keeps its token");

        // Once: what the persistent directory has wins over a file that shows up again.
        std::fs::write(legacy.join("server.token"), "newer-but-stale\n").unwrap();
        assert!(layout.prepare().unwrap().is_empty());
        assert_eq!(std::fs::read_to_string(persistent.join("server.token")).unwrap(), "old-token\n");
        assert!(legacy.join("server.token").exists(), "left alone");
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn prepare_with_one_directory_moves_nothing() {
        let dir = temp_dir();
        std::fs::write(dir.join("server.token"), "t\n").unwrap();
        assert!(StateLayout::single(dir.clone()).prepare().unwrap().is_empty());
        assert!(dir.join("server.token").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn migration_skips_symlinks() {
        let home = temp_dir();
        let legacy = home.join("legacy");
        let persistent = home.join("persistent");
        std::fs::create_dir_all(&legacy).unwrap();
        std::fs::create_dir_all(&persistent).unwrap();
        std::fs::write(home.join("elsewhere"), "secret").unwrap();
        std::os::unix::fs::symlink(home.join("elsewhere"), legacy.join("server.token")).unwrap();
        assert!(migrate_persistent_files(&legacy, &persistent).is_empty());
        assert!(!persistent.join("server.token").exists());
        let _ = std::fs::remove_dir_all(&home);
    }
}
