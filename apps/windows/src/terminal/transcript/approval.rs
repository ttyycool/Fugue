//! A hosted approval is a reply to one specific request, never terminal input.
use super::*;
use serde_json::json;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Decision {
    Once,
    Session,
    Decline,
    Cancel,
}
impl Decision {
    fn wire(self) -> &'static str {
        match self {
            Self::Once => "accept",
            Self::Session => "accept_for_session",
            Self::Decline => "decline",
            Self::Cancel => "cancel",
        }
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Kind {
    Command,
    Files,
    Permissions,
}
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct Approval {
    thread: String,
    id: Value,
    pub instance: Uuid,
    pub provider: &'static str,
    pub kind: Kind,
    pub detail: String,
    pub reason: Option<String>,
    pub choices: Vec<Decision>,
}
fn text(v: &Value) -> Option<&str> {
    v.as_str().filter(|s| !s.trim().is_empty())
}
impl Approval {
    pub(super) fn read(meta: &Value, thread: &str) -> Option<Self> {
        let r = &meta["request"];
        let pending = &r["pending"];
        let id = &pending["id"];
        if !(id.is_i64() || id.is_u64() || id.is_string()) || text(&meta["thread_id"])? != thread {
            return None;
        }
        let instance = Uuid::parse_str(text(&r["instance"])?).ok()?;
        let provider = match text(&meta["provider"])? {
            "codex" => "Codex",
            "traex" => "TRAE",
            _ => return None,
        };
        let reason = text(&pending["reason"]);
        let root = text(&pending["grant_root"]);
        let (kind, detail, reason) = match text(&pending["kind"])? {
            "command" => {
                let cmd = text(&pending["command"]);
                (
                    Kind::Command,
                    cmd.or(reason)
                        .or_else(|| text(&pending["message"]))?
                        .to_string(),
                    reason.filter(|_| cmd.is_some()),
                )
            }
            "file_change" => (
                Kind::Files,
                reason
                    .or(root)
                    .or_else(|| text(&pending["message"]))?
                    .to_string(),
                root.filter(|_| reason.is_some()),
            ),
            "permissions" => {
                let profile = pending["permissions"].as_object()?;
                (
                    Kind::Permissions,
                    serde_json::to_string_pretty(profile).ok()?,
                    reason,
                )
            }
            _ => return None,
        };
        // Never present a persistent policy change as session-only access.
        let available = pending["available_decisions"].as_array();
        let has =
            |word: &str| available.is_none_or(|a| a.is_empty() || a.iter().any(|d| d == word));
        let legacy = matches!(
            pending["method"].as_str(),
            Some("execCommandApproval" | "applyPatchApproval")
        );
        let mut choices = Vec::new();
        if has(if legacy { "approved" } else { "accept" }) {
            choices.push(Decision::Once);
        }
        if has(if legacy {
            "approved_for_session"
        } else {
            "acceptForSession"
        }) {
            choices.push(Decision::Session);
        }
        if has(if legacy { "denied" } else { "decline" }) {
            choices.push(Decision::Decline);
        } else if !legacy && has("cancel") {
            choices.push(Decision::Cancel);
        }
        Some(Self {
            thread: thread.to_owned(),
            id: id.clone(),
            instance,
            provider,
            kind,
            detail,
            reason: reason.map(str::to_owned),
            choices,
        })
    }
    pub(crate) fn params(&self, block: &str, choice: Decision) -> Option<Value> {
        self.choices.contains(&choice).then(|| {
            json!({
                "block_id":block,"expected_thread_id":self.thread,"request_id":self.id,
                "expected_request_instance":self.instance,"decision":choice.wire()
            })
        })
    }
}
impl Target {
    pub(crate) fn respond(&self, approval: &Approval, choice: Decision) -> bool {
        let Origin::Host(client, block) = &self.origin else {
            return false;
        };
        let Some(params) = approval.params(block, choice) else {
            return false;
        };
        client
            .call_rpc("app_server.respond", params)
            .is_ok_and(|reply| {
                reply["block_id"] == *block
                    && reply["request_id"] == approval.id
                    && reply["result"].is_object()
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample(pending: Value) -> Value {
        json!({"thread_id":"t","provider":"codex","request":{"instance":"b9221fac-8646-440f-bec7-93079a67de5c","pending":pending}})
    }
    #[test]
    fn scoped_choices_cannot_grant_a_persistent_rule() {
        let m = sample(
            json!({"kind":"command","id":"7","command":"git status","available_decisions":["accept",{"acceptWithExecpolicyAmendment":{}},"cancel"]}),
        );
        let a = Approval::read(&m, "t").unwrap();
        assert_eq!(a.choices, [Decision::Once, Decision::Cancel]);
        assert!(a.params("b", Decision::Session).is_none());
        let p = a.params("b", Decision::Cancel).unwrap();
        assert_eq!(p["decision"], "cancel");
        assert_eq!(p["request_id"], "7");
        assert_eq!(p["expected_request_instance"], m["request"]["instance"]);
        assert_eq!(p["expected_thread_id"], "t");
    }
    #[test]
    fn request_type_and_instance_are_required() {
        let mut m = sample(
            json!({"kind":"file_change","id":7,"reason":"edit files","grant_root":"C:/test"}),
        );
        let a = Approval::read(&m, "t").unwrap();
        assert_eq!(a.reason.as_deref(), Some("C:/test"));
        assert_eq!(
            a.params("b", Decision::Session).unwrap()["decision"],
            "accept_for_session"
        );
        assert!(Approval::read(&m, "other").is_none());
        m["request"]["instance"] = Value::Null;
        assert!(Approval::read(&m, "t").is_none());
        for kind in ["elicitation", "user_input", "permissions", "unknown"] {
            assert!(Approval::read(&sample(json!({"kind":kind,"id":1})), "t").is_none());
        }
    }
    #[test]
    fn permissions_use_the_structured_profile_and_an_integer_request_id() {
        let m = sample(
            json!({"kind":"permissions","id":2,"permissions":{"network":{"enabled":true}},"reason":"download"}),
        );
        let a = Approval::read(&m, "t").unwrap();
        assert_eq!(a.params("b", Decision::Once).unwrap()["request_id"], 2);
        assert_eq!(
            serde_json::from_str::<Value>(&a.detail).unwrap(),
            m["request"]["pending"]["permissions"]
        );
        assert_eq!(a.reason.as_deref(), Some("download"));
    }
}
