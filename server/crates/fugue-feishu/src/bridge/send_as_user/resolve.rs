use super::*;
use serde::Serialize;

#[derive(Clone, Serialize)]
pub(super) struct Target {
    pub kind: &'static str,
    pub receive_id: Option<String>,
    pub receive_id_type: Option<&'static str>,
    pub reply_to: Option<String>,
    pub reply_in_thread: bool,
    pub chat_id: Option<String>,
    pub display_name: Option<String>,
    pub external: Option<bool>,
    pub member_count: Option<u64>,
    pub reply_preview: Option<String>,
}

impl Target {
    pub fn recipient(&self) -> Option<&str> {
        self.chat_id.as_deref().or(self.receive_id.as_deref())
    }

    pub fn warnings(&self) -> Vec<&'static str> {
        let mut warnings = Vec::new();
        if self.kind == "person" {
            if self.display_name.is_none() {
                warnings.push("unknown_recipient");
            }
        } else {
            match self.external {
                Some(true) => warnings.push("external_chat"),
                None => warnings.push("unverified_chat"),
                _ => {}
            }
            if self.member_count.is_some_and(|n| n >= 50) {
                warnings.push("large_chat");
            }
        }
        warnings
    }
}

pub(super) fn valid_id(s: &str, prefix: &str) -> bool {
    s.len() > prefix.len()
        && s.len() <= 128
        && s.starts_with(prefix)
        && s.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

fn summary(item: &Value) -> Option<String> {
    let details = crate::bridge::quoted::extract_content_details(
        item.pointer("/body/content")?.as_str()?,
        item["msg_type"].as_str().unwrap_or("text"),
        item["message_id"].as_str().unwrap_or_default(),
    );
    (!details.text.is_empty()).then(|| crate::redact::redact_secrets(&details.text).chars().take(120).collect())
}

pub(super) async fn resolve(svc: &FeishuService, cfg: &FeishuConfigDto, args: &Value) -> Result<Target, CliFailure> {
    let ids = [("chat_id", "oc_"), ("open_id", "ou_"), ("reply_to", "om_")];
    let mut present = ids.iter().filter(|(k, _)| args.get(*k).is_some());
    let error = || bad("Specify exactly one --chat oc_…, --open-id ou_… or --reply-to om_….");
    let &(key, prefix) = present.next().ok_or_else(error)?;
    let id = args[key].as_str().filter(|s| valid_id(s, prefix)).ok_or_else(error)?;
    let reply = key == "reply_to";
    let person = key == "open_id";
    if present.next().is_some() || (!reply && args["reply_in_thread"] == true) {
        return Err(error());
    }
    let mut target = Target {
        kind: if reply {
            "reply"
        } else if person {
            "person"
        } else {
            "chat"
        },
        receive_id: (!reply).then(|| id.into()),
        receive_id_type: (!reply).then_some(key),
        reply_to: reply.then(|| id.into()),
        reply_in_thread: args["reply_in_thread"] == true,
        chat_id: (key == "chat_id").then(|| id.into()),
        display_name: None,
        external: None,
        member_count: None,
        reply_preview: None,
    };
    // Best-effort metadata must fit alongside the DM post within the CLI's 30-second budget.
    let timeout = Duration::from_secs(4);
    let messenger = svc.messenger();
    if person {
        target.display_name = if id == effective_owner_open_id(cfg) {
            Some(crate::i18n::l("Yourself"))
        } else {
            tokio::time::timeout(timeout, messenger.contact_name(cfg, id)).await.ok().flatten()
        };
    }
    if reply {
        if let Ok(Ok(items)) = tokio::time::timeout(timeout, messenger.fetch_message_items(cfg, id, false)).await {
            if let Some(item) = items.first().filter(|i| i["message_id"].as_str().is_none_or(|v| v == id)) {
                target.chat_id = item["chat_id"].as_str().filter(|s| valid_id(s, "oc_")).map(String::from);
                target.reply_preview = summary(item);
            }
        }
    }
    if let Some(chat) = &target.chat_id {
        if let Ok(Ok(info)) = tokio::time::timeout(timeout, messenger.fetch_chat_info(cfg, chat)).await {
            target.external = info.external;
            target.member_count = info.user_count;
            target.display_name = Some(info.name).filter(|n| !n.trim().is_empty());
        }
    }
    Ok(target)
}
