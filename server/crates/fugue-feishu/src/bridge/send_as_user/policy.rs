use super::*;
use crate::bridge::proactive::normalize_block_id;
use sha2::{Digest, Sha256};

pub const MAX_USER_SEND_BYTES: usize = 8_000;

pub(super) fn owner(cfg: &FeishuConfigDto) -> Result<String, CliFailure> {
    if !cfg.enabled || !BridgeSettings::from_config(cfg).allow_send_as_user {
        return Err(denied("feature_disabled", "Enable personal sending in Feishu settings first."));
    }
    let owner = effective_owner_open_id(cfg);
    if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() || !resolve::valid_id(&owner, "ou_") {
        return Err(denied("not_paired", "Configure the Feishu app and pair its owner first."));
    }
    Ok(owner)
}

impl FeishuService {
    pub(crate) fn mark_block_collaborator_tainted(&self, block: &str) {
        self.send_as_user.collaborator_tainted_blocks.write().insert(normalize_block_id(block.trim()));
    }

    pub fn user_send_block_closed(&self, block: &str) {
        self.send_as_user.collaborator_tainted_blocks.write().remove(&normalize_block_id(block.trim()));
    }

    pub(super) fn check_source(&self, block: Option<&str>) -> Result<(), CliFailure> {
        let Some(block) = block else { return Ok(()) };
        if self.is_personal_trigger_block(block) {
            return Err(denied("personal_trigger_blocked", "Use trigger-reply in a personal trigger terminal."));
        }
        if self.topics.read().binding(block).is_some_and(|b| b.is_scheduled_task_topic())
            || self.is_schedule_run_block(block)
            || self.has_pending_silent_scheduled_topic(block)
        {
            return Err(denied("scheduled_task_blocked", "Scheduled tasks cannot send personal messages."));
        }
        if self.send_as_user.collaborator_tainted_blocks.read().contains(block) {
            return Err(denied(
                "collaborator_session_blocked",
                "This terminal received collaborator input. Start a new session to send personally.",
            ));
        }
        Ok(())
    }
}

pub(super) fn target(cfg: &FeishuConfigDto, target: &resolve::Target) -> Result<(), CliFailure> {
    let settings = BridgeSettings::from_config(cfg);
    if target.external == Some(true) && !settings.send_as_user_allow_external {
        return Err(denied("external_chat_blocked", "Personal sending to external chats is disabled."));
    }
    let allowed = settings.send_as_user_allowed_targets;
    if !allowed.is_empty() && !target.allowlist_candidates().any(|id| allowed.iter().any(|s| s == id)) {
        return Err(denied(
            "target_not_allowlisted",
            "The recipient could not be verified against the allowed targets.",
        ));
    }
    Ok(())
}

#[derive(Clone)]
pub(super) struct Payload {
    pub msg_type: &'static str,
    pub title: String,
    pub body: String,
    pub preview: String,
    pub frozen_content_json: String,
    pub payload_sha256: String,
}

pub(super) fn too_large() -> CliFailure {
    failure(
        "bad_request",
        "payload_too_large",
        "Split the message. The full title and body must fit in 8,000 UTF-8 bytes and one confirmation card.",
    )
}

pub(super) fn freeze(args: &Value, settings: &BridgeSettings) -> Result<Payload, CliFailure> {
    let allowed = [
        "as_user",
        "text",
        "title",
        "mode",
        "chat_id",
        "open_id",
        "reply_to",
        "reply_in_thread",
        "dry_run",
        "action",
        "wait",
        "timeout",
        "origin_block",
    ];
    if args["as_user"] != true || args.as_object().is_none_or(|map| map.keys().any(|k| !allowed.contains(&k.as_str()))) {
        return Err(bad("Personal sending supports only text or Markdown post, with one explicit target."));
    }
    for key in ["dry_run", "reply_in_thread", "wait"] {
        if args.get(key).is_some_and(|v| !v.is_boolean()) {
            return Err(bad("Invalid send flag."));
        }
    }
    for key in ["mode", "title", "text", "origin_block"] {
        if args.get(key).is_some_and(|v| !v.is_string()) {
            return Err(bad("Invalid message field."));
        }
    }
    if args["dry_run"] == true && args["wait"] == true
        || args.get("timeout").is_some_and(|v| args["wait"] != true || !v.as_u64().is_some_and(|s| (1..=600).contains(&s)))
    {
        return Err(bad("Use --timeout 1…600 only with --wait. A dry run does not wait."));
    }
    let body = args["text"].as_str().unwrap_or_default();
    let title = args["title"].as_str().unwrap_or_default();
    if body.trim().is_empty() {
        return Err(bad("Provide a non-empty message body."));
    }
    let footer = crate::bridge::settings::normalize_send_as_user_footer(&settings.send_as_user_footer).map_err(bad)?;
    let trimmed = body.trim_end();
    let body = if footer.is_empty() || trimmed.ends_with(footer) {
        body.to_owned()
    } else {
        format!("{trimmed}\n\n{footer}")
    };
    if title.len() + body.len() > MAX_USER_SEND_BYTES {
        return Err(too_large());
    }
    let mode = args["mode"].as_str().unwrap_or("text");
    if !matches!(mode, "post" | "text") {
        return Err(bad("Choose --text or --post."));
    }
    let (msg_type, content) = if mode == "post" || !title.is_empty() {
        ("post", json!({"zh_cn":{"title":title,"content":[[{"tag":"md","text":body}]]}}))
    } else {
        ("text", json!({"text":body}))
    };
    let preview = if title.is_empty() { body.clone() } else { format!("{title}\n{body}") };
    let frozen_content_json = content.to_string();
    let payload_sha256 = format!("{:x}", Sha256::digest(frozen_content_json.as_bytes()));
    Ok(Payload { msg_type, title: title.into(), body, preview, frozen_content_json, payload_sha256 })
}
