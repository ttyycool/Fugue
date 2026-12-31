//! Settings actions that wait on Feishu or a script, answered off the connection's loop (the
//! server's transport sends them here, as it does `feishu.registration.*`):
//!
//! - `feishu.permissions.audit {}` (`feishu_permissions.v1`, see `bridge::permissions`).
//! - `feishu.card_footer.test {command, refresh_seconds?}` (`feishu_card_footer_test.v1`): runs
//!   the card footer extension command once on the server's machine, as cards would run it, and
//!   answers `{ok, segments: [..], message?}` (Settings' "Test Script"). Changes nothing.

use std::sync::Arc;

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use super::card_footer::{run_command, FooterContext, FooterExtensionConfig, COMMAND_TIMEOUT, DEFAULT_REFRESH_SECONDS};
use crate::i18n::l;
use crate::FeishuService;

pub const CARD_FOOTER_TEST_FEATURE: &str = "feishu_card_footer_test.v1";

pub fn handles(method: &str) -> bool {
    matches!(method, "feishu.personal_trigger.status" | "feishu.send_as_user.providers" | "feishu.send_as_user.status" | "feishu.permissions.audit" | "feishu.card_footer.test")
}

impl FeishuService {
    pub async fn handle_settings_rpc(self: &Arc<Self>, method: &str, params: &Value) -> Result<Value> {
        match method {
            "feishu.personal_trigger.status" => Ok(self.personal_trigger_status()),
            "feishu.send_as_user.providers" => Ok(self.user_send_providers()),
            "feishu.send_as_user.status" => self.user_send_cli(&json!({"action":"auth_status","probe":false}), None).await
                .map_err(|e| anyhow!(e.message)),
            "feishu.permissions.audit" => Ok(self.audit_permissions().await),
            "feishu.card_footer.test" => Ok(self.test_card_footer(params).await),
            other => Err(anyhow!("unknown method {other}")),
        }
    }

    /// `feishu.card_footer.test`.
    pub async fn test_card_footer(&self, params: &Value) -> Value {
        let command = params.get("command").and_then(Value::as_str).unwrap_or("");
        let refresh = params.get("refresh_seconds").and_then(Value::as_i64).unwrap_or(DEFAULT_REFRESH_SECONDS);
        let Some(config) = FooterExtensionConfig::new(command, refresh) else {
            // As the app's Settings: an empty command, or one over 1,024 characters, runs nothing.
            return json!({ "ok": false, "segments": [], "message": l("Script failed or timed out."), "detail": "invalid command" });
        };
        let context = FooterContext {
            app_id: self.get_config().app_id.trim().to_string(),
            agent_name: "Agent".into(),
            ..FooterContext::default()
        };
        match run_command(&config.command, &context.environment_overrides(), COMMAND_TIMEOUT).await {
            Ok(stdout) => json!({ "ok": true, "segments": FooterExtensionConfig::parse_output(&stdout) }),
            Err(err) => json!({ "ok": false, "segments": [], "message": l("Script failed or timed out."), "detail": err.to_string() }),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::launcher_flow_tests::fixture;

    #[tokio::test]
    async fn an_empty_command_is_refused_without_running_anything() {
        let fx = fixture();
        let reply = fx.svc.handle_settings_rpc("feishu.card_footer.test", &json!({ "command": "  " })).await.unwrap();
        assert_eq!(reply["ok"], json!(false));
        assert_eq!(reply["segments"], json!([]));
        assert!(reply["message"].as_str().is_some_and(|m| !m.is_empty()));
        let long = "x".repeat(1_025);
        let reply = fx.svc.test_card_footer(&json!({ "command": long })).await;
        assert_eq!(reply["ok"], json!(false));
        assert!(handles("feishu.card_footer.test") && handles("feishu.permissions.audit") && !handles("feishu.get_config"));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_script_runs_once_with_the_cards_environment() {
        let fx = fixture();
        let ok = fx
            .svc
            .test_card_footer(&json!({ "command": "printf 'build green\\n%s\\n' \"$FUGUE_FEISHU_APP_ID\"" }))
            .await;
        assert_eq!(ok["ok"], json!(true));
        assert_eq!(ok["segments"], json!(["build green", "cli_test"]));

        let empty = fx.svc.test_card_footer(&json!({ "command": "true" })).await;
        assert_eq!(empty, json!({ "ok": true, "segments": [] }));

        let failed = fx.svc.test_card_footer(&json!({ "command": "exit 3" })).await;
        assert_eq!(failed["ok"], json!(false));
        assert_eq!(failed["message"], json!("Script failed or timed out."));
    }
}
