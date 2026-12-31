//! The bridge preferences the Mac app keeps (`FeishuBridgePreferences`) that the server's bridge
//! acts on, sent with `feishu.set_config` as `bridge` (snake_case). A server that never got them
//! (an older app, or none) uses the app's defaults.

use fugue_protocol::FeishuConfigDto;
use serde::{Deserialize, Serialize};

/// `FeishuSessionLayout`: how a group chat shows sessions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum GroupLayout {
    /// One topic (thread) per session.
    #[default]
    Topic,
    /// The group is bound to one terminal tab and messages go straight to it.
    Flat,
}

/// Keys of `bridge` that were settings once and are fixed now. Older clients still send them and
/// older settings files still hold them: they are accepted, kept as sent and never read (the
/// struct below has no field for them, and unknown keys are skipped).
///
/// - `user_oauth_keepalive_enabled`: the hosted user OAuth token is always kept fresh.
/// - `auto_rename_flat_groups`: a flat group always takes its session's name.
/// - `multi_bot_policy`: with other bots in a group the bot waits for an @mention, unless the
///   group chose with `/primary` (`group_mentions::ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE`).
/// - `show_card_usage`, `show_reply_timing`: the card footer always shows both.
/// - `web_terminal_agents_skip_permissions`: agents started from the web terminal always keep
///   their permission prompts.
pub const RETIRED_KEYS: &[&str] = &[
    "user_oauth_keepalive_enabled",
    "auto_rename_flat_groups",
    "multi_bot_policy",
    "show_card_usage",
    "show_reply_timing",
    "web_terminal_agents_skip_permissions",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct BridgeSettings {
    pub allow_send_as_user: bool,
    pub send_as_user_provider: String,
    pub send_as_user_footer: String,
    pub send_as_user_allow_external: bool,
    pub send_as_user_allowed_targets: Vec<String>,
    pub personal_trigger_enabled: bool,
    pub personal_trigger_prefixes: Vec<String>,
    pub personal_trigger_stop_prefixes: Vec<String>,
    pub personal_trigger_launcher: String,
    pub personal_trigger_model: String,
    pub personal_trigger_effort: String,
    pub personal_trigger_workspace: String,
    pub personal_trigger_cwd: String,
    pub personal_trigger_permission_mode: String,
    pub personal_trigger_allow_external: bool,
    pub personal_trigger_allowed_chats: Vec<String>,
    pub personal_trigger_blocked_chats: Vec<String>,
    pub personal_trigger_context_messages: u32,
    pub personal_trigger_idle_close_minutes: u32,
    pub personal_trigger_max_idle_tabs: u32,
    pub auto_bind_agent_panes: bool,
    pub allow_inbound_control: bool,
    /// The launcher's preselected agent (`FeishuLauncherAgent` raw value).
    pub default_launcher_agent: String,
    pub allow_guest_read_only_web_terminal: bool,
    pub group_session_layout: GroupLayout,
    pub group_mention_free: bool,
    pub repost_finished_turn_cards: bool,
    pub card_footer_extension_command: String,
    pub card_footer_extension_refresh_seconds: u32,
    /// `userOAuthCallbackPort`: the loopback port of the OAuth redirect URI.
    pub user_oauth_callback_port: u32,
}

impl Default for BridgeSettings {
    fn default() -> Self {
        Self {
            allow_send_as_user: false,
            send_as_user_provider: String::new(),
            send_as_user_footer: String::new(),
            send_as_user_allow_external: false,
            send_as_user_allowed_targets: Vec::new(),
            personal_trigger_enabled: false,
            personal_trigger_prefixes: vec!["/fugue".into(), "/ai".into()],
            personal_trigger_stop_prefixes: vec!["/stop".into(), "/停止".into(), "/停".into()],
            personal_trigger_launcher: String::new(),
            personal_trigger_model: String::new(),
            personal_trigger_effort: String::new(),
            personal_trigger_workspace: String::new(),
            personal_trigger_cwd: String::new(),
            personal_trigger_permission_mode: String::new(),
            personal_trigger_allow_external: false,
            personal_trigger_allowed_chats: Vec::new(),
            personal_trigger_blocked_chats: Vec::new(),
            personal_trigger_context_messages: 20,
            personal_trigger_idle_close_minutes: 60,
            personal_trigger_max_idle_tabs: 5,
            auto_bind_agent_panes: true,
            allow_inbound_control: true,
            default_launcher_agent: "codex".into(),
            allow_guest_read_only_web_terminal: false,
            group_session_layout: GroupLayout::Topic,
            group_mention_free: true,
            repost_finished_turn_cards: false,
            card_footer_extension_command: String::new(),
            card_footer_extension_refresh_seconds: 60,
            user_oauth_callback_port: u32::from(super::user_oauth::DEFAULT_CALLBACK_PORT),
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum ProviderSelection {
    BuiltInOpenApi,
    ExternalPlugin(String),
    Invalid,
}

/// Reject an invalid suffix instead of silently sending without the owner's marker.
pub(crate) fn normalize_send_as_user_footer(raw: &str) -> Result<&str, &'static str> {
    let footer = raw.trim();
    if footer.len() > 200 || footer.chars().any(char::is_control) {
        return Err("The fixed message suffix must fit in 200 UTF-8 bytes and contain no control characters.");
    }
    Ok(footer)
}

pub(crate) fn validate_personal_trigger(raw: &mut serde_json::Value) -> anyhow::Result<()> {
    use anyhow::ensure;
    if !raw.as_object().is_some_and(|m| m.keys().any(|k| k.starts_with("personal_trigger_"))) {
        return Ok(());
    }
    for (key, max) in [
        ("personal_trigger_context_messages", 50),
        ("personal_trigger_idle_close_minutes", 4320),
        ("personal_trigger_max_idle_tabs", 50),
    ] {
        if let Some(v) = raw.get_mut(key) {
            *v = v.as_i64().ok_or_else(|| anyhow::anyhow!("Expected an integer for {key}"))?.clamp(0, max).into();
        }
    }
    let settings: BridgeSettings = serde_json::from_value(raw.clone())?;
    let s = &settings;
    for prefixes in [&s.personal_trigger_prefixes, &s.personal_trigger_stop_prefixes] {
        ensure!((1..=10).contains(&prefixes.len()) && prefixes.iter().all(|p|
            p.starts_with('/') && (2..=32).contains(&p.chars().count())
            && !p.chars().any(|c| c.is_whitespace() || c.is_control())), "Invalid personal trigger prefixes");
    }
    let agent = &s.personal_trigger_launcher;
    ensure!(agent.is_empty() || crate::schedule::types::LauncherAgent::parse(agent).is_some()
        || agent.strip_prefix("cmd:").is_some_and(|id| !id.is_empty() && id.len() <= 128
            && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))), "Invalid trigger agent");
    ensure!(s.personal_trigger_model.is_empty() || super::launcher::is_safe_model_id(&s.personal_trigger_model), "Invalid trigger model");
    ensure!(s.personal_trigger_effort.is_empty() || super::launcher::is_safe_effort(&s.personal_trigger_effort), "Invalid trigger effort");
    ensure!(matches!(s.personal_trigger_permission_mode.as_str(), ""|"default"|"bypass"|"auto"|"acceptEdits"|"plan"|"manual"),
        "Invalid trigger permission mode");
    ensure!(!s.personal_trigger_workspace.chars().chain(s.personal_trigger_cwd.chars()).any(char::is_control), "Invalid trigger workspace or folder");
    for id in s.personal_trigger_allowed_chats.iter().chain(&s.personal_trigger_blocked_chats) {
        ensure!(super::send_as_user::resolve::valid_id(id, "oc_") || super::send_as_user::resolve::valid_numeric_id(id), "Invalid trigger chat ID");
    }
    Ok(())
}

impl BridgeSettings {
    pub fn normalized_send_as_user_provider(&self) -> ProviderSelection {
        match self.send_as_user_provider.as_str() {
            "" | "builtin:openapi" => ProviderSelection::BuiltInOpenApi,
            raw => match raw.strip_prefix("plugin:").filter(|id| fugue_plugins::validate_plugin_id(id)) {
                Some(id) => ProviderSelection::ExternalPlugin(id.into()),
                None => ProviderSelection::Invalid,
            },
        }
    }

    /// The settings in `cfg.bridge`, the defaults for what it lacks.
    pub fn from_config(cfg: &FeishuConfigDto) -> Self {
        cfg.bridge
            .as_ref()
            .and_then(|raw| serde_json::from_value(raw.clone()).ok())
            .unwrap_or_default()
    }
}

/// `effectiveOwnerOpenID`: the recorded owner, else the direct-message target.
pub fn effective_owner_open_id(cfg: &FeishuConfigDto) -> String {
    let explicit = cfg.owner_open_id.trim();
    if !explicit.is_empty() {
        return explicit.to_string();
    }
    if cfg.receive_id_type.trim() == "open_id" && !cfg.receive_id.trim().is_empty() {
        return cfg.receive_id.trim().to_string();
    }
    String::new()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn send_as_user_selection_fails_closed_for_unknown_providers() {
        for (raw, expected) in [
            ("", ProviderSelection::BuiltInOpenApi),
            ("builtin:openapi", ProviderSelection::BuiltInOpenApi),
            ("plugin:sample", ProviderSelection::ExternalPlugin("sample".into())),
            ("plugin:../sample", ProviderSelection::Invalid),
            ("sample", ProviderSelection::Invalid),
        ] {
            let settings: BridgeSettings = serde_json::from_value(json!({"send_as_user_provider":raw})).unwrap();
            assert_eq!(settings.normalized_send_as_user_provider(), expected);
        }
    }

    #[test]
    fn missing_settings_are_the_apps_defaults_and_sent_ones_are_read() {
        let mut cfg = FeishuConfigDto::default();
        assert_eq!(BridgeSettings::from_config(&cfg), BridgeSettings::default());
        cfg.bridge = Some(json!({
            "default_launcher_agent": "claude",
            "group_session_layout": "flat",
            "allow_inbound_control": false
        }));
        let s = BridgeSettings::from_config(&cfg);
        assert_eq!(s.default_launcher_agent, "claude");
        assert_eq!(s.group_session_layout, GroupLayout::Flat);
        assert!(!s.allow_inbound_control);
        assert!(s.auto_bind_agent_panes, "unsent fields keep their defaults");
    }

    #[test]
    fn retired_keys_are_accepted_and_never_read() {
        // What an older client sends and an older settings file holds, each switch turned the
        // way that is no longer offered.
        let old = json!({
            "user_oauth_keepalive_enabled": false,
            "auto_rename_flat_groups": false,
            "multi_bot_policy": "actAsPrimary",
            "show_card_usage": false,
            "show_reply_timing": false,
            "web_terminal_agents_skip_permissions": true,
            "default_launcher_agent": "claude",
            "repost_finished_turn_cards": true
        });
        for key in RETIRED_KEYS {
            assert!(old.get(key).is_some(), "{key} is in the old payload");
        }
        let mut cfg = FeishuConfigDto::default();
        cfg.bridge = Some(old);
        let read = BridgeSettings::from_config(&cfg);
        assert_eq!(read.default_launcher_agent, "claude", "the settings sent with them are still read");
        assert!(read.repost_finished_turn_cards);
        let written = serde_json::to_value(&read).unwrap();
        for key in RETIRED_KEYS {
            assert!(written.get(key).is_none(), "{key} is no setting of the bridge");
        }

        // A retired key with a value of another shape does not cost the other settings.
        cfg.bridge = Some(json!({
            "multi_bot_policy": "from-the-future", "show_card_usage": "yes", "web_terminal_agents_skip_permissions": 1,
            "group_session_layout": "flat"
        }));
        assert_eq!(BridgeSettings::from_config(&cfg).group_session_layout, GroupLayout::Flat);
    }

    #[test]
    fn the_owner_is_the_recorded_one_else_the_direct_message_target() {
        let mut cfg = FeishuConfigDto::default();
        assert_eq!(effective_owner_open_id(&cfg), "");
        cfg.receive_id = "ou_target".into();
        cfg.receive_id_type = "open_id".into();
        assert_eq!(effective_owner_open_id(&cfg), "ou_target");
        cfg.owner_open_id = " ou_owner ".into();
        assert_eq!(effective_owner_open_id(&cfg), "ou_owner");
        cfg.owner_open_id.clear();
        cfg.receive_id_type = "chat_id".into();
        assert_eq!(effective_owner_open_id(&cfg), "");
    }
}
