//! `feishu.update_config {patch}` (feature `feishu_config_patch.v1`): a client changes only the
//! Feishu settings it names, merged into the server's copy as it is at that moment, instead of
//! sending back a whole copy it read earlier (which would undo a change another client made in
//! between). The read, the merge and the save happen under the service's settings lock
//! (`FeishuService::update_config`).
//!
//! Merge rules: top-level keys replace the server's; the `bridge` and `schedule` objects are
//! merged key by key (a `null` value removes that key, so the server's default applies); `saved`
//! and the legacy `web_terminal_relay_*` keys are ignored (the relay is `server.set_config`'s).
//!
//! `bridge` is kept as the clients send it. A key that is no setting any more
//! (`settings::RETIRED_KEYS`) is merged and saved like any other, so an older client reads back
//! what it wrote, and nothing acts on it.

use anyhow::{anyhow, Result};
use serde_json::{Map, Value};

pub const FEATURE: &str = "feishu_config_patch.v1";

/// The sections merged key by key.
const MERGED_SECTIONS: &[&str] = &["bridge", "schedule"];

fn ignored(key: &str) -> bool {
    key == "saved" || key.starts_with("web_terminal_relay_")
}

/// `current` with `patch` merged in (see the module notes).
pub fn merge_config_patch(current: &Value, patch: &Value) -> Result<Value> {
    let patch = match patch {
        Value::Object(p) => p,
        Value::Null => return Ok(current.clone()),
        _ => return Err(anyhow!("patch must be an object")),
    };
    let mut out: Map<String, Value> = current.as_object().cloned().unwrap_or_default();
    for (key, value) in patch {
        if ignored(key) {
            continue;
        }
        if MERGED_SECTIONS.contains(&key.as_str()) {
            match value {
                Value::Object(fields) => {
                    let mut section = out.get(key).and_then(Value::as_object).cloned().unwrap_or_default();
                    for (field, v) in fields {
                        if v.is_null() {
                            section.remove(field);
                        } else {
                            section.insert(field.clone(), v.clone());
                        }
                    }
                    out.insert(key.clone(), Value::Object(section));
                }
                // A section is never dropped whole: the server would fall back to an older
                // copy's. Clear its keys one by one instead.
                Value::Null => {}
                _ => return Err(anyhow!("{key} must be an object")),
            }
            continue;
        }
        out.insert(key.clone(), value.clone());
    }
    Ok(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::launcher_flow_tests::fixture;
    use crate::bridge::settings::BridgeSettings;
    use crate::FeishuService;
    use serde_json::json;

    #[test]
    fn top_level_keys_replace_and_sections_merge_key_by_key() {
        let current = json!({
            "enabled": true, "app_id": "cli_a", "show_tools": true,
            "bridge": { "group_mention_free": false, "default_launcher_agent": "claude" },
            "schedule": { "max_run_hours": 4.0 }
        });
        let merged = merge_config_patch(&current, &json!({
            "show_tools": false,
            "bridge": { "repost_finished_turn_cards": true, "default_launcher_agent": null },
            "saved": false,
            "web_terminal_relay_host": "relay.example",
            "web_terminal_relay_enabled": true
        }))
        .unwrap();
        assert_eq!(merged["show_tools"], json!(false));
        assert_eq!(merged["app_id"], json!("cli_a"), "unnamed fields are kept");
        assert_eq!(merged["bridge"]["group_mention_free"], json!(false), "other bridge keys are kept");
        assert_eq!(merged["bridge"]["repost_finished_turn_cards"], json!(true));
        assert!(merged["bridge"].get("default_launcher_agent").is_none(), "null removes the key");
        assert_eq!(merged["schedule"]["max_run_hours"], json!(4.0));
        assert!(merged.get("saved").is_none());
        assert!(merged.get("web_terminal_relay_host").is_none(), "the relay is not the Feishu settings'");
        assert!(merge_config_patch(&current, &json!([1])).is_err());
        assert!(merge_config_patch(&current, &json!({"bridge": 3})).is_err());
        assert_eq!(merge_config_patch(&current, &json!({"bridge": null})).unwrap()["bridge"], current["bridge"]);
    }

    #[tokio::test]
    async fn two_clients_patches_both_stay_and_survive_a_restart() {
        let fx = fixture();
        let mut cfg = fx.svc.get_config();
        cfg.enabled = false;
        cfg.bridge = Some(json!({ "group_mention_free": false }));
        fx.svc.replace_config_quietly(cfg);

        // Two clients, each changing one thing from the copy they read before the other wrote.
        fx.svc.update_config(&json!({ "bridge": { "repost_finished_turn_cards": true } })).unwrap();
        fx.svc.update_config(&json!({ "bridge": { "card_footer_extension_command": "echo hi" }, "show_thinking": false })).unwrap();
        fx.svc.update_config(&json!({ "web_terminal_relay_host": "relay.example", "web_terminal_relay_enabled": true })).unwrap();

        let settings = BridgeSettings::from_config(&fx.svc.get_config());
        assert!(settings.repost_finished_turn_cards);
        assert_eq!(settings.card_footer_extension_command, "echo hi");
        assert!(!settings.group_mention_free);
        assert!(!fx.svc.get_config().show_thinking);
        assert_eq!(fx.svc.get_config().web_terminal_relay_host, "");
        assert!(!fx.svc.get_config().web_terminal_relay_enabled);

        // Saved in the state directory: a restarted server reads the same.
        let reloaded = FeishuService::new(fx.dir.join("state"), fx.bridge.clone() as std::sync::Arc<dyn fugue_conversations::ServerBridge>);
        let settings = BridgeSettings::from_config(&reloaded.get_config());
        assert!(settings.repost_finished_turn_cards);
        assert_eq!(settings.card_footer_extension_command, "echo hi");
        assert!(reloaded.has_saved_config());

        fx.svc.update_config(&json!({ "bridge": { "repost_finished_turn_cards": null } })).unwrap();
        assert!(!BridgeSettings::from_config(&fx.svc.get_config()).repost_finished_turn_cards, "null: the default");
    }

    /// The settings that are fixed now (`settings::RETIRED_KEYS`): an older client's patch that
    /// names them is taken without an error, the settings sent with it apply, and what the
    /// bridge acts on is the same as if they had never been sent. So is a settings file an older
    /// server saved them in.
    #[tokio::test]
    async fn a_patch_naming_retired_settings_is_accepted_and_changes_nothing_the_bridge_acts_on() {
        use crate::bridge::settings::RETIRED_KEYS;
        let fx = fixture();
        let mut cfg = fx.svc.get_config();
        cfg.enabled = false;
        fx.svc.replace_config_quietly(cfg);
        let before = BridgeSettings::from_config(&fx.svc.get_config());

        // Each switch turned the way that is no longer offered.
        let old_client = json!({
            "user_oauth_keepalive_enabled": false,
            "auto_rename_flat_groups": false,
            "multi_bot_policy": "actAsPrimary",
            "show_card_usage": false,
            "show_reply_timing": false,
            "web_terminal_agents_skip_permissions": true,
        });
        assert_eq!(old_client.as_object().unwrap().len(), RETIRED_KEYS.len());
        fx.svc.update_config(&json!({ "bridge": old_client })).expect("an older client's patch is not an error");
        assert_eq!(BridgeSettings::from_config(&fx.svc.get_config()), before, "nothing the bridge acts on changed");

        // One by one too, with a setting that is still one beside it.
        for key in RETIRED_KEYS {
            fx.svc.update_config(&json!({ "bridge": { *key: true, "default_launcher_agent": "claude" } })).expect(key);
            fx.svc.update_config(&json!({ "bridge": { *key: null } })).expect(key);
        }
        let after = BridgeSettings::from_config(&fx.svc.get_config());
        assert_eq!(after.default_launcher_agent, "claude", "the setting sent with them applies");
        assert_eq!(BridgeSettings { default_launcher_agent: before.default_launcher_agent.clone(), ..after }, before);

        // A settings file that holds them (this one, as saved): a restarted server reads it.
        fx.svc.update_config(&json!({ "bridge": {
            "web_terminal_agents_skip_permissions": true, "show_card_usage": false, "multi_bot_policy": "actAsPrimary"
        } })).unwrap();
        let reloaded = FeishuService::new(fx.dir.join("state"), fx.bridge.clone() as std::sync::Arc<dyn fugue_conversations::ServerBridge>);
        assert!(reloaded.has_saved_config());
        assert_eq!(reloaded.get_config().bridge.unwrap()["web_terminal_agents_skip_permissions"], json!(true), "kept as sent");
        assert_eq!(BridgeSettings::from_config(&reloaded.get_config()).default_launcher_agent, "claude");
    }
}
