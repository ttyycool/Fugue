use super::*;
use crate::redact::redact_secrets;

pub(super) fn request(t: &Ticket) -> (String, Value) {
    let mut body =
        json!({"uuid":t.idempotency_uuid, "msg_type":t.payload.msg_type, "content":t.payload.frozen_content_json});
    let path = if let Some(id) = &t.target.reply_to {
        body["reply_in_thread"] = json!(t.target.reply_in_thread);
        format!("/open-apis/im/v1/messages/{id}/reply")
    } else {
        body["receive_id"] = json!(t.target.receive_id);
        let kind = t.target.receive_id_type.expect("validated message target");
        format!("/open-apis/im/v1/messages?receive_id_type={kind}")
    };
    (path, body)
}

pub(super) enum Outcome {
    Sent(String),
    Failed(String),
    Unknown,
}

pub(super) fn classify(response: anyhow::Result<(u16, Value)>) -> Outcome {
    let Ok((status, reply)) = response else { return Outcome::Unknown };
    let code = reply["code"].as_i64();
    // Never forward response text: it can contain credentials or echo the entire message.
    if (400..500).contains(&status) && status != 408 || (200..300).contains(&status) && code.is_some_and(|c| c != 0) {
        let hint = match code {
            Some(230027 | 99991672) => "Check user permissions and external sharing in the developer console.",
            Some(230013) => "Recipient unavailable.",
            Some(230055) => "Protected chats are unsupported.",
            _ => "Check the destination and the app's user permissions.",
        };
        return Outcome::Failed(redact_secrets(&format!("Feishu HTTP {status} ({}). {hint}", code.unwrap_or_default())));
    }
    if (200..300).contains(&status) && code == Some(0) {
        if let Some(id) = reply.pointer("/data/message_id").and_then(Value::as_str).filter(|id| resolve::valid_id(id, "om_"))
        {
            return Outcome::Sent(id.into());
        }
    }
    Outcome::Unknown
}

impl FeishuService {
    pub(super) async fn deliver_personally(&self, cfg: &FeishuConfigDto, t: &Ticket) -> Outcome {
        let credential = match self.send_credential(cfg, false).await {
            Ok(rec) => rec,
            Err(e) => return Outcome::Failed(redact_secrets(&e.message)),
        };
        // Consent, config and the source can change while a refresh is in flight.
        let current = self.get_config();
        if !t.matches(&current)
            || policy::owner(&current).is_err()
            || policy::target(&current, &t.target).is_err()
            || self.check_source(t.origin.as_deref()).is_err()
            || self.check_source(t.block.as_deref()).is_err()
            || credential.open_id != t.actor
            || t.generation != self.send_as_user.generation()
            || self.user_oauth.now() >= t.retry_until()
        {
            return Outcome::Failed("Authorization or sending policy changed.".into());
        }
        let (path, body) = request(t);
        classify(self.messenger().post_as_user(cfg, &credential.access_token, &path, body).await)
    }

    pub(super) async fn execute_user_send(self: &Arc<Self>, cfg: FeishuConfigDto, ticket: Ticket) {
        let outcome = match self.provider(&cfg, ticket.generation) {
            Ok(provider) => provider.deliver(&ticket).await,
            Err(e) => Outcome::Failed(e.message),
        };
        let settled = {
            let mut book = self.send_as_user.tickets.lock();
            let Some(t) = book.rows.get_mut(&ticket.id) else { return };
            if t.phase != Phase::Sending || t.attempt != ticket.attempt {
                return;
            }
            let now = self.user_oauth.now();
            let phase = match outcome {
                Outcome::Sent(id) => {
                    t.message_id = Some(id);
                    Phase::Sent
                }
                Outcome::Failed(err) => {
                    t.error = Some(err);
                    Phase::Failed
                }
                Outcome::Unknown if t.generation == self.send_as_user.generation() && now < t.retry_until() => {
                    Phase::Unknown
                }
                Outcome::Unknown => {
                    t.error = Some("Delivery unconfirmed. Check the destination before sending again.".into());
                    Phase::Failed
                }
            };
            t.transition(phase, now);
            t.clone()
        };
        self.patch_send_cards(&cfg, vec![settled]);
    }
}
