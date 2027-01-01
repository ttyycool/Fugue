//! A single terminal's composer state. Keep the thread id with all
//! per-turn settings so a recycled block cannot inherit another thread's speed.
use super::*;
use serde_json::json;
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Snapshot {
    pub hosted: Option<String>,
    pub access_provider: Option<String>,
    pub permissions: Option<fugue_agents::app_server::ThreadPermissions>,
    pub goal: Option<fugue_conversations::dual_track::GoalStateSnapshot>,
    pub goal_thread: Option<String>,
    pub source_path: Option<String>,
    pub tail: earlier::Tail,
    pub name: String,
    pub background: Option<background::Roster>,
    pub conversation_id: Option<String>,
    pub model: Option<String>,
    /// The model's name for people, where `model` is an id.
    pub model_label: Option<String>,
    pub effort: Option<String>,
    pub git_branch: Option<String>,
    pub tier: Option<String>,
    pub usage: Option<Usage>,
    pub working: bool,
    pub gated: bool,
    pub pending_question: bool,
    pub approval: Option<super::approval::Approval>,
    pub questions: Option<super::questions::Request>,
    pub steps: Vec<Step>,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Step {
    pub title: String,
    pub done: bool,
    pub active: bool,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Usage {
    pub used: u64,
    pub total: Option<u64>,
}
impl Usage {
    pub fn fraction(self) -> Option<f32> {
        Some((self.used as f64 / self.total.filter(|n| *n > 0)? as f64).min(1.) as f32)
    }
    pub fn compact(n: u64) -> String {
        if n >= 1_000_000 {
            format!("{:.1}M", n as f64 / 1_000_000.)
        } else if n >= 1_000 {
            format!("{:.0}K", n as f64 / 1000.)
        } else {
            n.to_string()
        }
    }
    pub fn label(self) -> String {
        self.fraction().map_or_else(
            || Self::compact(self.used),
            |f| format!("{}%", (100. * f).round() as u32),
        )
    }
}
fn field(v: &Value) -> Option<String> {
    Some(v.as_str()?.trim())
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}
impl Snapshot {
    pub(crate) fn read(data: &Value) -> Self {
        let hosted = data["source"] == "track_a_app_server";
        let id = field(&data["conversation_id"]).filter(|_| hosted);
        let mut result = Self {
            hosted: id.clone(),
            working: data["activity"] == "working",
            pending_question: data["pending_question"].is_object(),
            gated: data["approval"].is_object()
                || data["interstitial"].is_object()
                || data["pending_question"].is_object(),
            ..Default::default()
        };
        let meta = &data["composer"];
        if hosted && (id.is_none() || field(&meta["thread_id"]) != id) {
            return result;
        }
        result.goal_thread =
            field(&data["conversation_id"]).or_else(|| field(&data["source_path"]));
        result.goal = serde_json::from_value::<fugue_conversations::dual_track::GoalStateSnapshot>(
            data["goal_state"].clone(),
        )
        .ok()
        .filter(|g| matches!(g.status.as_str(), "active" | "paused" | "complete"));
        result.source_path = field(&data["source_path"]);
        result.tail = earlier::Tail::read(data);
        result.name = field(&data["agent_name"]).unwrap_or_default();
        result.background = background::Roster::read(data);
        result.conversation_id = field(&data["conversation_id"]);
        if hosted {
            if meta["supports_access_mode"] == true {
                result.access_provider = field(&meta["provider"])
                    .filter(|id| matches!(id.as_str(), "codex" | "traex"));
                result.permissions = serde_json::from_value(meta["permissions"].clone()).ok();
            }
            result.git_branch =
                field(&meta["gitInfo"]["branch"]).or_else(|| field(&meta["git_branch"]));
        }
        result.model = field(&meta["model"]);
        result.model_label = field(&meta["model_label"]);
        result.effort = field(&meta["reasoning_effort"]);
        if hosted {
            result.approval = id
                .as_deref()
                .and_then(|id| super::approval::Approval::read(meta, id));
            result.questions = id
                .as_deref()
                .and_then(|id| super::questions::Request::read(meta, id));
            result.gated |= meta["request"].is_object();
            result.tier = field(&meta["service_tier"]);
            result.working |= meta["active_turn_id"].is_string();
            result.steps = meta["plan"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|s| {
                    Some(Step {
                        title: field(&s["step"])?,
                        done: s["status"] == "completed",
                        active: matches!(s["status"].as_str(), Some("in_progress" | "inProgress")),
                    })
                })
                .collect();
        }
        if result.questions.is_none() && result.approval.is_none() {
            result.questions = super::questions::Request::from_transcript(data);
        }
        let usage = &meta["token_usage"];
        let (used, total) = if hosted {
            (&usage["last"]["totalTokens"], &usage["modelContextWindow"])
        } else {
            (&meta["used"], &meta["window"])
        };
        result.usage = used.as_i64().map(|n| Usage {
            used: n.max(0) as u64,
            total: total.as_u64().filter(|n| *n > 0),
        });
        result
    }
}
impl Target {
    pub(crate) fn deck_snapshot(&self) -> Option<(Option<Vec<Message>>, Snapshot)> {
        if let Origin::Host(client, block) = &self.origin {
            let mut data = client
                .call_rpc(
                    "block.transcript",
                    json!({"block_id":block,"composer":true,"deck":true}),
                )
                .ok()?;
            if data["source"] == "track_a_app_server" && !data["composer"].is_object() {
                // Older servers expose these fields only on the thread view.
                if let Ok(mut reply) =
                    client.call_rpc("app_server.block", json!({"block_id":block}))
                {
                    if reply["attached"] == true && reply["thread"].is_object() {
                        data["composer"] = reply["thread"].take();
                    }
                }
            }
            return Some((deck_messages(&data), Snapshot::read(&data)));
        }
        if let Origin::Local(id) = self.origin {
            let home = std::env::var_os("CODEX_HOME")
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .or_else(|| dirs::home_dir().map(|p| p.join(".codex")))?;
            let path = rollout_path(&home, id)?;
            let mut tail = earlier::Tail::default();
            let messages = read_rollout(&path, id, Some(&mut tail))?;
            let pending = fugue_conversations::dual_track::codex_pending_question_in_log(&path, "codex");
            let mut state = Snapshot::default();
            if let Some(question) = pending {
                state = Snapshot::read(&json!({"conversation_id":id,"pending_question":question}));
            }
            state.tail = tail;
            state.name = "Codex".into();
            state.goal_thread = Some(id.to_string());
            state.conversation_id = Some(id.to_string());
            state.source_path = Some(path.to_string_lossy().into_owned());
            state.goal = fugue_conversations::dual_track::logged_goal("track_a_codex", &path);
            return Some((Some(messages), state));
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn transcript_never_borrows_another_threads_defaults_or_plan() {
        let mut raw = json!({"source":"track_a_app_server","conversation_id":"same","composer":{"thread_id":"other","model":"A","service_tier":"priority","plan":[{"step":"check","status":"in_progress"}],"token_usage":{"last":{"totalTokens":20},"modelContextWindow":80}}});
        raw["composer"]["gitInfo"] = json!({"branch":"main"});
        let stale = Snapshot::read(&raw);
        assert!(stale.git_branch.is_none());
        assert!(
            stale.model.is_none()
                && stale.tier.is_none()
                && stale.steps.is_empty()
                && stale.usage.is_none()
        );
        raw["composer"]["thread_id"] = json!("same");
        let state = Snapshot::read(&raw);
        assert_eq!(state.tier.as_deref(), Some("priority"));
        assert!(state.steps[0].active);
        assert_eq!(state.git_branch.as_deref(), Some("main"));
        assert_eq!(state.usage.unwrap().label(), "25%");
    }
    #[test]
    fn permissions_require_a_capable_host_and_matching_thread() {
        let mut data = json!({"source":"track_a_app_server","conversation_id":"main",
            "composer":{"thread_id":"stale","provider":"traex","supports_access_mode":true,
                "permissions":{"approval_policy":"on-request","sandbox":"readOnly"}}});
        assert!(Snapshot::read(&data).access_provider.is_none());
        data["composer"]["thread_id"] = json!("main");
        let snapshot = Snapshot::read(&data);
        assert_eq!(snapshot.access_provider.as_deref(), Some("traex"));
        assert_eq!(snapshot.permissions.unwrap().mode(), Some(fugue_agents::app_server::AccessMode::ReadOnly));
        data["composer"]["supports_access_mode"] = Value::Null;
        assert!(Snapshot::read(&data).access_provider.is_none());
        data["composer"]["supports_access_mode"] = json!(true);
        data["source"] = json!("track_a_codex");
        assert!(Snapshot::read(&data).access_provider.is_none());
    }

    #[test]
    fn goals_stay_with_the_originating_thread() {
        let mut data = json!({"source":"track_a_app_server","conversation_id":"first","composer":{"thread_id":"second"},
            "goal_state":{"objective":"Ship it","status":"paused"}});
        assert!(Snapshot::read(&data).goal.is_none());
        data["composer"]["thread_id"] = json!("first");
        let s = Snapshot::read(&data);
        assert_eq!(s.goal_thread.as_deref(), Some("first"));
        assert_eq!(s.goal.unwrap().objective, "Ship it");
        data["goal_state"]["status"] = json!("cleared");
        assert!(Snapshot::read(&data).goal.is_none());
    }
    #[test]
    fn context_uses_the_last_call_and_handles_unknown_capacity() {
        for (used, total, label) in [
            (42440, 0, "42K"),
            (101, 100, "100%"),
            (1_200_000, 0, "1.2M"),
            (0, 0, "0"),
            (25, 200, "13%"),
        ] {
            let raw = json!({"source":"track_a_codex","composer":{"used":used,"window":total}});
            assert_eq!(Snapshot::read(&raw).usage.unwrap().label(), label);
        }
        assert_eq!(
            Snapshot::read(&json!({"source":"track_b_terminal"})).usage,
            None
        );
    }
}
