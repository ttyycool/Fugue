//! Keep all untrusted text in plain-text components, including Markdown source.
use super::*;
use crate::{
    card20::{make_button_element, Config},
    i18n::l,
};
use chrono::Local;

fn text(s: &str) -> Value {
    json!({"tag":"div","text":{"tag":"plain_text","content":s}})
}

fn button(t: &Ticket, label: &str, kind: &str, operation: &str) -> Value {
    let value = [
        ("op".into(), format!("send_as_user_{operation}")),
        ("ticket_id".into(), t.id.clone()),
        ("hash".into(), t.payload.payload_sha256[..16].to_owned()),
        ("attempt".into(), t.attempt.to_string()),
    ]
    .into();
    json!(make_button_element(&l(label), kind, value, None, None, "fill", "medium", "0px"))
}

pub(super) fn render(t: &Ticket) -> Value {
    let (title, mut color) = match t.phase {
        Phase::Pending => ("Confirm personal Feishu message", "blue"),
        Phase::Sending | Phase::Approved => ("Sending as you…", "blue"),
        Phase::Unknown => ("Delivery unconfirmed", "orange"),
        Phase::Sent => ("Sent as you", "green"),
        Phase::Failed => ("Personal send failed", "red"),
        Phase::Rejected => ("Message rejected", "grey"),
        Phase::Expired => ("Confirmation expired", "grey"),
        Phase::Cancelled => ("Confirmation cancelled", "grey"),
    };
    let title = l(title);
    let mut elements = Vec::new();
    let target = &t.target;
    if matches!(t.phase, Phase::Pending | Phase::Unknown) {
        for warning in target.warnings() {
            let msg = match warning {
                "external_chat" => l("External chat. People outside your organization will see this message."),
                "large_chat" => format!("{} · {}", l("Large group"), target.member_count.unwrap_or_default()),
                "unknown_recipient" => l("Name unavailable. Verify the Open ID yourself."),
                _ => l("External membership could not be verified. Check the destination ID yourself."),
            };
            let tone = if warning == "external_chat" { "red" } else { "orange" };
            if color != "red" {
                color = tone;
            }
            elements.push(json!({"tag":"markdown","content":format!("<font color='{tone}'>⚠️ **{msg}**</font>")}));
        }
    }
    let time = if t.phase == Phase::Pending { t.expires() } else { t.changed };
    let stamp = time.with_timezone(&Local).format("%Y-%m-%d %H:%M:%S %Z");
    let when = if t.phase == Phase::Pending { l("Confirm within 5 minutes, by") } else { title.clone() };
    elements.push(text(&format!("{when} {stamp}")));
    let name = t.name.as_deref().unwrap_or_default();
    let account = t.provider_account_id.as_deref().unwrap_or(&t.actor);
    let suffix = &account[account.len().saturating_sub(8)..];
    let name =
        if t.provider_id == provider::BUILTIN { name.to_owned() } else { format!("{name} · {}", t.provider_name) };
    elements.push(text(&format!("{}  {name} (…{suffix})", l("From"))));
    let mut destination = format!(
        "{}  {} ({})",
        l("To"),
        target.display_name.as_deref().unwrap_or_default(),
        target.recipient().unwrap_or("?")
    );
    if let Some(n) = target.member_count {
        destination.push_str(&format!(" · 👥 {n}"));
    }
    elements.push(text(&destination));
    if let Some(id) = &target.reply_to {
        let how = if target.reply_in_thread { l("Reply in thread") } else { l("Reply to message") };
        elements.push(text(&format!("{how}  {id}\n{}", target.reply_preview.as_deref().unwrap_or_default())));
    }
    elements.push(text(&format!(
        "{}  {}\n{}  {}",
        l("Source"),
        t.source,
        l("Format"),
        if t.payload.msg_type == "post" { "Markdown (post)" } else { "text" }
    )));
    elements.push(json!({"tag":"hr"}));
    elements.push(text(&t.payload.preview));
    elements.push(json!({"tag":"hr"}));
    if let Some(id) = &t.message_id {
        elements.push(text(id));
    }
    if let Some(error) = &t.error {
        elements.push(text(error));
    }
    match t.phase {
        Phase::Pending => {
            elements.push(button(t, "Send as me", "primary_filled", "approve"));
            elements.push(button(t, "Reject message", "danger", "reject"));
        }
        Phase::Unknown if !t.supports_idempotency => {
            elements.push(text(&l("Delivery is unconfirmed. This provider cannot safely retry. Check the destination before sending again.")));
            elements.push(button(t, "Dismiss", "default", "abandon"));
        }
        Phase::Unknown => {
            let deadline = t.retry_until().with_timezone(&Local).format("%H:%M:%S %Z");
            elements.push(text(&format!(
                "{} {deadline}",
                l("Check the destination first. Only retry if missing. Retry with the same ID by")
            )));
            elements.push(button(t, "Retry with same ID", "primary_filled", "retry"));
            elements.push(button(t, "Stop retrying", "default", "abandon"));
        }
        _ => {}
    }
    let mut config = json!(Config::new(&title));
    config["enable_forward"] = false.into();
    json!({"schema":"2.0","config":config,
        "header":{"title":{"tag":"plain_text","content":title},"template":color},
        "body":{"elements":elements}})
}

pub(super) fn render_qr_login_card(
    id: &str,
    source: &str,
    expires: &str,
    image: Option<&str>,
    result: &Value,
) -> Value {
    let title = l("Personal sending sign-in");
    let mut config = json!(Config::new(&title));
    config["enable_forward"] = false.into();
    let mut elements = vec![text(&format!("{}  {source}", l("Source")))];
    if let Some(key) = image {
        elements.push(text(&format!("{}  {expires}", l("Expires"))));
        elements.push(json!({"tag":"img","img_key":key,"alt":{"tag":"plain_text","content":title}}));
        let value = [("op".into(), "send_as_user_login_cancel".into()), ("login_id".into(), id.into())].into();
        elements.push(json!(make_button_element(&l("Cancel"), "default", value, None, None, "fill", "medium", "0px")));
    } else {
        let status = match result["status"].as_str() {
            Some("completed") => l("Signed in"),
            Some("expired") => l("Sign-in expired"),
            Some("cancelled") => l("Sign-in cancelled"),
            _ => l("Sign-in failed"),
        };
        let account = &result["account"];
        let name = account["display_name"].as_str().unwrap_or_default();
        let account_id = account["account_id"].as_str().unwrap_or_default();
        elements.push(text(&format!("{status}  {name}  {account_id}")));
    }
    json!({"schema":"2.0","config":config,
        "header":{"title":{"tag":"plain_text","content":title},"template":"blue"},
        "body":{"elements":elements}})
}
