//! ServerStopConfirmation and AppDelegate.confirmServerStop. The server
//! knows about terminals attached to other clients, including hidden ones.
use super::{Action, Language};
use serde_json::Value;

const LISTED: usize = 6;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Policy {
    Confirmed,
    Preserve,
    Empty,
}

impl Policy {
    // A fresh, explicit refusal by the same server can be shown as a new
    // warning. An unknown capability or lost connection is not a refusal.
    pub(super) fn needs_restart_review(self, action: Action, pid: u64, info: &Value) -> bool {
        self == Self::Preserve && action.restarts()
            && fugue_protocol::restart_would_end_terminals(info, pid)
    }

    pub(super) fn allows(self, action: Action, info: &Value) -> bool {
        match self {
            Self::Confirmed => true,
            Self::Preserve => action.restarts() && fugue_protocol::terminals_survive_restart(info),
            Self::Empty => info["block_count"].as_u64() == Some(0),
        }
    }
}

pub(super) struct Impact {
    survives: bool,
    empty: bool,
    listed: Vec<(String, &'static str)>,
    total: u64,
}

impl Impact {
    pub(super) fn supports_list(info: &Value) -> bool {
        info["features"].as_array().is_some_and(|items| items.iter().any(|f| f == "busy_terminals.v1"))
    }

    pub(super) fn read(info: &Value, reply: Option<&Value>) -> Self {
        let items = reply.and_then(|v| v["terminals"].as_array());
        let listed = items.into_iter().flatten().take(LISTED).map(|item| {
            let name = item["name"].as_str().unwrap_or_default()
                .split_whitespace().collect::<Vec<_>>().join(" ");
            let reason = match item["reason"].as_str() {
                Some("blocked") => "is waiting on a response",
                Some("unseen") => "has a response you haven’t seen",
                _ => "is still working",
            };
            (name, reason)
        }).collect();
        let total = reply.and_then(|v| v["count"].as_u64()).unwrap_or(0)
            .max(items.map_or(0, |rows| rows.len() as u64));
        Self {
            survives: fugue_protocol::terminals_survive_restart(info),
            // A failed read from a server that advertises this RPC is
            // inconclusive. Don't silently treat the missing list as empty.
            empty: info["block_count"].as_u64() == Some(0) && total == 0
                && (items.is_some() || !Self::supports_list(info)),
            listed,
            total,
        }
    }

    pub(super) fn automatic(&self, action: Action) -> Option<Policy> {
        if action.restarts() && self.survives {
            Some(Policy::Preserve)
        } else if self.empty {
            Some(Policy::Empty)
        } else {
            None
        }
    }

    pub(super) fn detail(&self, action: Action, language: Language) -> String {
        if action == Action::Update {
            return language.text("The server restarts to finish the update. The terminal sessions hosted on it will be closed.").into();
        }
        if action == Action::Restart {
            return language.text("Restarting the server will close active terminal sessions hosted on it.").into();
        }
        let mut detail = language.text("Stopping the server will terminate active terminal sessions and pause Feishu sync.").to_owned();
        if self.survives {
            detail.push(' ');
            detail.push_str(language.text("Restarting the server instead keeps them running."));
        }
        detail
    }

    pub(super) fn lines(&self, language: Language) -> Vec<(String, &'static str)> {
        let mut rows = self.listed.iter().map(|(name, reason)| {
            let title = if name.is_empty() { language.text("Terminal").to_string() } else { name.clone() };
            (title, language.text(*reason))
        }).collect::<Vec<_>>();
        let more = self.total.saturating_sub(rows.len() as u64);
        if more > 0 {
            rows.push((language.text("and %d more").replace("%d", &more.to_string()), ""));
        }
        rows
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn lost_handoff_needs_a_fresh_warning_only_for_the_original_server() {
        let mut info = json!({
            "server_pid": 51, "features":["pty_holders.v1"], "block_count":1,
            "pty_holders":{"terminals_survive_restart":false}
        });
        let needs = |v: &Value| Policy::Preserve.needs_restart_review(Action::Restart, 51, v);
        assert!(needs(&info));
        assert!(Impact::read(&info, None).automatic(Action::Restart).is_none());
        assert!(!Policy::Confirmed.needs_restart_review(Action::Restart, 51, &info));
        assert!(!Policy::Preserve.needs_restart_review(Action::Stop, 51, &info));
        assert!(!Policy::Preserve.needs_restart_review(Action::Restart, 52, &info));
        info["block_count"] = json!(0);
        assert!(!needs(&info));
        info["block_count"] = json!(1);
        info["pty_holders"]["terminals_survive_restart"] = json!(true);
        assert!(!needs(&info));
        info["pty_holders"] = Value::Null;
        assert!(!needs(&info));
    }

    #[test]
    fn stopping_a_holder_server_warns_but_restarting_preserves_terminals() {
        let mut info = json!({
            "features":["busy_terminals.v1", "pty_holders.v1"],
            "pty_holders":{"terminals_survive_restart":true},
            "block_count":1
        });
        let report = Impact::read(&info, Some(&json!({"terminals":[]})));
        assert_eq!(report.automatic(Action::Stop), None);
        assert_eq!(report.automatic(Action::Restart), Some(Policy::Preserve));
        assert_eq!(report.automatic(Action::Update), Some(Policy::Preserve));
        assert!(report.detail(Action::Stop, Language::English).contains("instead keeps them running"));
        assert!(!report.detail(Action::Restart, Language::English).contains("instead"));
        assert!(!Policy::Preserve.allows(Action::Stop, &info));
        assert!(Policy::Preserve.allows(Action::Restart, &info));
        info["pty_holders"]["terminals_survive_restart"] = json!(false);
        assert!(!Policy::Preserve.allows(Action::Restart, &info));
        let direct = Impact::read(&info, None);
        assert!(direct.automatic(Action::Restart).is_none());
        assert!(direct.automatic(Action::Update).is_none());
        assert!(!direct.detail(Action::Stop, Language::English).contains("instead"));
    }

    #[test]
    fn only_a_known_empty_server_skips_destructive_confirmation() {
        let legacy = json!({"block_count":0});
        assert_eq!(Impact::read(&legacy, None).automatic(Action::Stop), Some(Policy::Empty));
        let mut info = json!({"block_count":0, "features":["busy_terminals.v1"]});
        for reply in [None, Some(json!({})), Some(json!({"count":1, "terminals":[]})),
                      Some(json!({"count":0, "terminals":[{"name":"Build"}]}))] {
            assert_eq!(Impact::read(&info, reply.as_ref()).automatic(Action::Stop), None);
        }
        let empty = json!({"count":0, "terminals":[]});
        let report = Impact::read(&info, Some(&empty));
        assert_eq!(report.automatic(Action::Stop), Some(Policy::Empty));
        assert_eq!(report.automatic(Action::Restart), Some(Policy::Empty));
        assert!(Policy::Empty.allows(Action::Stop, &info));
        for count in [json!(1), Value::Null] {
            info["block_count"] = count;
            assert!(!Policy::Empty.allows(Action::Stop, &info));
            assert_eq!(Impact::read(&info, Some(&empty)).automatic(Action::Stop), None);
        }
    }

    #[test]
    fn names_six_agents_in_server_order_and_localizes_reasons_at_render_time() {
        let items = json!({"terminals":[
            {"name":"  Build\nUI ","reason":"working"},
            {"name":"Review","reason":"blocked"},
            {"name":"Draft","reason":"unseen"},
            {"name":"Worker","reason":"other"},
            {"name":"Job 5"}, {"name":"Job 6"}, {"name":"Job 7"}, {"name":"Job 8"}
        ]});
        let report = Impact::read(&json!({"block_count":8}), Some(&items));
        let en = report.lines(Language::English);
        assert_eq!(en.len(), 7);
        assert_eq!(en[0], ("Build UI".into(), "is still working"));
        assert_eq!(en[1].1, "is waiting on a response");
        assert_eq!(en[2].1, "has a response you haven’t seen");
        assert_eq!(en[5].0, "Job 6");
        assert_eq!(en[6].0, "and 2 more");
        let zh = report.lines(Language::SimplifiedChinese);
        assert_eq!(zh[1].1, "正在等待响应");
        assert_eq!(zh[2].1, "有你尚未查看的回复");
        assert_eq!(zh[6].0, "以及另外 2 个");
    }
}
