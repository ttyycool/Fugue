use super::*;
use chrono::{DateTime, Duration, Utc};
use fugue_protocol::FeishuDomain;
use std::collections::{HashMap, VecDeque};
use uuid::Uuid;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Phase {
    Pending,
    Approved,
    Sending,
    Sent,
    Failed,
    Unknown,
    Rejected,
    Expired,
    Cancelled,
}

impl Phase {
    pub fn name(self) -> &'static str {
        match self {
            Self::Pending => "pending_confirmation",
            Self::Approved => "approved",
            Self::Sending => "sending",
            Self::Sent => "sent",
            Self::Failed => "failed",
            Self::Unknown => "unknown",
            Self::Rejected => "rejected",
            Self::Expired => "expired",
            Self::Cancelled => "cancelled",
        }
    }
}

#[derive(Clone)]
pub(super) struct Ticket {
    pub id: String,
    pub idempotency_uuid: String,
    pub generation: u64,
    pub app_id: String,
    pub domain: FeishuDomain,
    pub actor: String,
    pub provider_id: String,
    pub provider_name: String,
    pub provider_account_id: Option<String>,
    pub supports_idempotency: bool,
    pub name: Option<String>,
    pub block: Option<String>,
    pub origin: Option<String>,
    pub source: String,
    pub target: resolve::Target,
    pub payload: policy::Payload,
    pub phase: Phase,
    pub card_id: Option<String>,
    pub message_id: Option<String>,
    pub error: Option<String>,
    pub created: DateTime<Utc>,
    pub changed: DateTime<Utc>,
    pub attempt: u32,
}

impl Ticket {
    pub fn new(
        cfg: &FeishuConfigDto,
        actor: String,
        target: resolve::Target,
        payload: policy::Payload,
        now: DateTime<Utc>,
    ) -> Self {
        Self {
            id: Uuid::new_v4().to_string(),
            idempotency_uuid: format!("fsu-{}", Uuid::new_v4().simple()),
            generation: 0,
            app_id: cfg.app_id.trim().into(),
            domain: cfg.domain.clone(),
            provider_id: provider::active_provider_id(cfg),
            provider_name: String::new(),
            provider_account_id: None,
            supports_idempotency: true,
            actor,
            name: None,
            block: None,
            origin: None,
            source: String::new(),
            target,
            payload,
            phase: Phase::Pending,
            card_id: None,
            message_id: None,
            error: None,
            created: now,
            changed: now,
            attempt: 0,
        }
    }

    pub fn matches(&self, cfg: &FeishuConfigDto) -> bool {
        self.provider_id == provider::active_provider_id(cfg)
            && self.app_id == cfg.app_id.trim()
            && self.domain == cfg.domain
            && self.actor == effective_owner_open_id(cfg)
    }

    pub fn expires(&self) -> DateTime<Utc> {
        self.created + Duration::minutes(5)
    }
    pub fn retry_until(&self) -> DateTime<Utc> {
        self.created + Duration::minutes(55)
    }

    pub fn transition(&mut self, phase: Phase, now: DateTime<Utc>) {
        self.phase = phase;
        self.changed = now;
        // No body, user-supplied text, target name, credential or HTTP error in the audit trail.
        tracing::info!(ticket_id = %self.id, phase = phase.name(), payload_sha256 = %self.payload.payload_sha256,
            target_kind = self.target.kind, external = ?self.target.external, attempt = self.attempt, "Feishu personal send");
    }

    fn expire(&mut self, now: DateTime<Utc>) -> bool {
        if self.phase == Phase::Pending && now >= self.expires() {
            self.transition(Phase::Expired, now);
        } else if self.phase == Phase::Unknown && self.supports_idempotency && now >= self.retry_until() {
            self.error = Some("Retry window closed. Check the chat before sending again.".into());
            self.transition(Phase::Failed, now);
        } else {
            return false;
        }
        true
    }

    pub fn report(&self) -> Value {
        let mut out = json!({"ticket_id": self.id, "status":self.phase.name(), "expires_at":self.expires(),
            "actor_open_id":self.actor,"actor_name":self.name,"target":self.target,"msg_type":self.payload.msg_type,
            "payload_sha256":self.payload.payload_sha256, "confirmation_channel":"feishu_dm_card",
            "provider":self.provider_id,"retryable":self.phase == Phase::Unknown && self.supports_idempotency,
            "warnings":self.target.warnings()});
        let reason = match self.phase {
            Phase::Sent => {
                out["message_id"] = json!(self.message_id);
                out["sent_at"] = json!(self.changed);
                None
            }
            Phase::Unknown => {
                if self.supports_idempotency {
                    out["retry_deadline"] = json!(self.retry_until());
                }
                Some("send_outcome_unknown")
            }
            Phase::Failed => Some("send_failed"),
            Phase::Rejected | Phase::Expired | Phase::Cancelled => Some(self.phase.name()),
            _ => None,
        };
        if let Some(reason) = reason {
            out["reason"] = reason.into();
        }
        if let Some(message) = &self.error {
            out["detail"] = json!(message);
        }
        out
    }

    /// Called only while holding the ticket book lock. Bind retries to the specific unknown
    /// attempt so even a delayed redelivery cannot approve the next attempt.
    pub fn decide(&mut self, cfg: &FeishuConfigDto, a: &FeishuInboundCardAction, now: DateTime<Utc>) -> bool {
        let field = |key: &str| a.value_map.get(key).map(String::as_str).unwrap_or("");
        if !self.matches(cfg)
            || policy::owner(cfg).is_err()
            || self.actor != a.operator_open_id
            || a.open_message_id.is_empty()
            || self.card_id.as_deref() != Some(&a.open_message_id)
            || field("ticket_id") != self.id
            || field("hash") != &self.payload.payload_sha256[..16]
        {
            return false;
        }
        if self.expire(now) {
            return true;
        }
        match (self.phase, field("op")) {
            (Phase::Pending, "send_as_user_reject") => self.transition(Phase::Rejected, now),
            (Phase::Unknown, "send_as_user_abandon") => self.transition(Phase::Cancelled, now),
            (Phase::Pending, "send_as_user_approve") => {
                self.transition(Phase::Approved, now);
                self.attempt = 1;
                self.transition(Phase::Sending, now);
            }
            (Phase::Unknown, "send_as_user_retry")
                if self.supports_idempotency && field("attempt") == self.attempt.to_string() =>
            {
                self.attempt += 1;
                self.transition(Phase::Sending, now);
            }
            _ => return false,
        }
        true
    }
}

#[derive(Default)]
pub(super) struct Book {
    pub rows: HashMap<String, Ticket>,
    recent: VecDeque<DateTime<Utc>>,
}

impl Book {
    pub fn pending_count(&self) -> usize {
        self.rows.values().filter(|t| t.phase == Phase::Pending).count()
    }

    pub fn check_limit(&mut self, now: DateTime<Utc>) -> Result<(), CliFailure> {
        self.recent.retain(|date| *date > now - Duration::seconds(60));
        if self.pending_count() >= 3 || self.recent.len() >= 5 {
            return Err(failure(
                "conflict",
                "rate_limited",
                "At most three pending requests and five per minute are allowed.",
            ));
        }
        Ok(())
    }

    pub fn reserve(&mut self, mut t: Ticket) -> Result<(), CliFailure> {
        self.check_limit(t.created)?;
        self.recent.push_back(t.created);
        t.transition(Phase::Pending, t.created);
        self.rows.insert(t.id.clone(), t);
        Ok(())
    }

    pub fn sweep(&mut self, now: DateTime<Utc>) -> Vec<Ticket> {
        let mut expired = Vec::new();
        self.rows.retain(|_, t| {
            if t.expire(now) {
                expired.push(t.clone());
            }
            t.phase == Phase::Sending || now - t.changed < Duration::hours(1)
        });
        expired
    }
}
