use fugue_conversations::private_file::write_private_file;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const DEFAULT_HTTP_PORT: u16 = 17777;

fn default_http_port() -> u16 {
    DEFAULT_HTTP_PORT
}

fn default_allow_lan() -> bool {
    true
}

fn default_true() -> bool {
    true
}

/// The server's one configuration, `server-config.json` in its persistent directory (see
/// `state_dirs.rs`). Everything that
/// decides how the server can be reached lives here: its HTTP port (the remote-host API `/v1/ws`,
/// the mobile page and the web terminal share it), whether it listens beyond this machine, the
/// token that guards it, and the relay it tunnels out to. The Mac app's settings, the Windows
/// UI and the Linux service installer all edit this file (live through `server.set_config`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PersistedServerConfig {
    #[serde(default = "default_http_port")]
    pub http_port: u16,
    #[serde(default = "default_allow_lan")]
    pub allow_lan: bool,
    #[serde(default)]
    pub auth_token: String,
    #[serde(default)]
    pub relay_enabled: bool,
    #[serde(default)]
    pub relay_url: String,
    /// The relay's registration token (`fugue_relay.py --auth-token`).
    #[serde(default)]
    pub relay_auth_token: String,
    #[serde(default)]
    pub tunnel_id: String,
    #[serde(default)]
    pub node_name: String,
    /// The activity screen readers: all off, or named detectors off (a kill switch for a
    /// misfiring detector that needs no client release).
    #[serde(default)]
    pub activity: fugue_agents::screen::ScreenConfig,
    /// Hosted app-server master switch (`codex_app_server.v1`); controls TRAE by default and
    /// gates Codex when `codex_hosted_app_server` is enabled. Off: both run on their own, read
    /// from screen and rollout.
    #[serde(default = "default_true")]
    pub codex_app_server: bool,
    /// Opt-in switch for running Codex CLIs on the hosted app-server (`--remote`). Off by default
    /// so Codex starts directly in the interactive shell (like Claude Code) and inherits shell
    /// functions and proxy settings.
    #[serde(default)]
    pub codex_hosted_app_server: bool,
}

impl Default for PersistedServerConfig {
    fn default() -> Self {
        Self {
            http_port: DEFAULT_HTTP_PORT,
            allow_lan: true,
            auth_token: String::new(),
            relay_enabled: false,
            relay_url: String::new(),
            relay_auth_token: String::new(),
            tunnel_id: String::new(),
            node_name: fugue_feishu::relay_client::default_node_name(),
            activity: Default::default(),
            codex_app_server: true,
            codex_hosted_app_server: false,
        }
    }
}

impl PersistedServerConfig {
    pub fn config_path(state_dir: &Path) -> PathBuf {
        state_dir.join("server-config.json")
    }

    pub fn load_if_exists(state_dir: &Path) -> Option<Self> {
        let data = std::fs::read_to_string(Self::config_path(state_dir)).ok()?;
        serde_json::from_str(&data).ok()
    }

    pub fn load_or_default(state_dir: &Path) -> Self {
        let mut cfg = Self::load_if_exists(state_dir).unwrap_or_default();
        if cfg.auth_token.trim().is_empty() {
            if let Ok(tok) = std::fs::read_to_string(state_dir.join("server.token")) {
                let trimmed = tok.trim();
                if !trimmed.is_empty() {
                    cfg.auth_token = trimmed.to_string();
                }
            }
        }
        if cfg.node_name.trim().is_empty() {
            cfg.node_name = fugue_feishu::relay_client::default_node_name();
        }
        cfg
    }

    pub fn save(&self, state_dir: &Path) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(self)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        write_private_file(&Self::config_path(state_dir), &bytes)?;
        if !self.auth_token.trim().is_empty() {
            let _ = write_private_file(
                &state_dir.join("server.token"),
                format!("{}\n", self.auth_token.trim()).as_bytes(),
            );
        }
        Ok(())
    }

    /// The relay to tunnel out to, when one is switched on.
    pub fn relay_endpoint(&self) -> Option<String> {
        let url = self.relay_url.trim();
        (self.relay_enabled && !url.is_empty()).then(|| url.to_string())
    }

    /// Reachable from other machines: through the relay, or listening on every interface.
    /// Such a server always has a token; without one, anyone who reached it could drive its
    /// terminals.
    pub fn exposed_remotely(&self) -> bool {
        self.relay_endpoint().is_some() || self.allow_lan
    }

    /// Adopts the relay that older versions kept in the Feishu settings (`feishu-config.json`),
    /// once: a configuration that names no relay of its own takes it. Returns whether it did.
    pub fn adopt_legacy_relay(&mut self, enabled: bool, host: &str, port: u16) -> bool {
        let host = host.trim();
        if !self.relay_url.trim().is_empty() || host.is_empty() {
            return false;
        }
        let has_scheme = host.contains("://");
        let has_port = host.rsplit_once(':').map(|(_, p)| p.parse::<u16>().is_ok()).unwrap_or(false);
        self.relay_url = if has_scheme || has_port || port == 0 {
            host.to_string()
        } else {
            format!("{host}:{port}")
        };
        self.relay_enabled = enabled;
        true
    }

    pub fn ensure_token(&mut self) -> &str {
        if self.auth_token.trim().is_empty() {
            self.auth_token = uuid::Uuid::new_v4().simple().to_string();
        }
        self.auth_token.trim()
    }

    pub fn bind_addr(&self) -> std::net::SocketAddr {
        // 0: any free port (a server only this machine uses, as the Mac app starts it).
        let port = self.http_port;
        if self.allow_lan {
            std::net::SocketAddr::from(([0, 0, 0, 0], port))
        } else {
            std::net::SocketAddr::from(([127, 0, 0, 1], port))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_server_config_file() {
        let dir = std::env::temp_dir().join(format!("fugue-cfg-test-{}", uuid::Uuid::new_v4()));
        let mut cfg = PersistedServerConfig::default();
        cfg.http_port = 18888;
        cfg.allow_lan = true;
        cfg.relay_enabled = true;
        cfg.relay_url = "192.0.2.22:8765".to_string();
        cfg.node_name = "My-Win-Box".to_string();
        cfg.ensure_token();
        cfg.save(&dir).unwrap();

        let loaded = PersistedServerConfig::load_if_exists(&dir).unwrap();
        assert_eq!(loaded, cfg);
        assert_eq!(loaded.bind_addr().port(), 18888);
        assert!(!loaded.bind_addr().ip().is_loopback());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn exposure_needs_relay_or_lan() {
        let mut cfg = PersistedServerConfig::default();
        cfg.allow_lan = false;
        assert!(!cfg.exposed_remotely());
        cfg.relay_url = "relay.example:8765".to_string();
        assert!(!cfg.exposed_remotely(), "a relay that is switched off does not expose it");
        cfg.relay_enabled = true;
        assert!(cfg.exposed_remotely());
        cfg.relay_enabled = false;
        cfg.allow_lan = true;
        assert!(cfg.exposed_remotely());
    }

    #[test]
    fn adopts_the_legacy_feishu_relay_once() {
        let mut cfg = PersistedServerConfig::default();
        assert!(cfg.adopt_legacy_relay(true, "10.0.0.5", 8765));
        assert_eq!(cfg.relay_url, "10.0.0.5:8765");
        assert!(cfg.relay_enabled);
        assert!(!cfg.adopt_legacy_relay(true, "other", 1), "its own relay wins");

        let mut https = PersistedServerConfig::default();
        assert!(https.adopt_legacy_relay(false, "https://relay.example/prefix", 8765));
        assert_eq!(https.relay_url, "https://relay.example/prefix");
        assert!(!https.relay_enabled);
        assert!(!PersistedServerConfig::default().adopt_legacy_relay(true, " ", 8765));
    }

    #[test]
    fn legacy_config_with_codex_app_server_true_defaults_codex_hosting_off() {
        let dir = std::env::temp_dir().join(format!("fugue-cfg-legacy-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            PersistedServerConfig::config_path(&dir),
            r#"{"http_port":17777,"allow_lan":false,"codex_app_server":true}"#,
        )
        .unwrap();
        let loaded = PersistedServerConfig::load_if_exists(&dir).unwrap();
        assert!(loaded.codex_app_server);
        assert!(!loaded.codex_hosted_app_server);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
