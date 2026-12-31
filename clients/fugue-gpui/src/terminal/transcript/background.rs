//! The activity stream owns the current phase. The Deck snapshot adds the
//! parent/child order and which running tasks have a readable conversation.
use super::*;
use fugue_protocol::{Background, BgPhase, BgTaskKind};
use serde_json::json;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Task {
    pub id: String,
    pub title: String,
    pub kind: BgTaskKind,
    pub depth: usize,
    pub log: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Roster {
    pub phase: BgPhase,
    pub tasks: Vec<Task>,
}

impl Roster {
    pub(super) fn read(data: &Value) -> Option<Self> {
        let bg = &data["background"];
        let phase = serde_json::from_value(bg["phase"].clone()).ok()?;
        let tasks: Vec<_> = bg["tasks"]
            .as_array()?
            .iter()
            .map(|v| {
                let kind = serde_json::from_value(v["kind"].clone()).unwrap_or(BgTaskKind::Other);
                let id = v["id"].as_str().unwrap_or_default().to_owned();
                let log = v["log"]
                    .as_str()
                    .filter(|s| {
                        !s.is_empty()
                            && kind == BgTaskKind::Agent
                            && fugue_conversations::deck_log::is_safe_agent_id(&id)
                    })
                    .map(str::to_owned);
                Task {
                    id,
                    title: v["title"].as_str().unwrap_or_default().to_owned(),
                    kind,
                    depth: v["depth"].as_u64().unwrap_or_default().min(4) as usize,
                    log,
                }
            })
            .collect();
        (!tasks.is_empty()).then_some(Self { phase, tasks })
    }
    pub(crate) fn live(bg: &Background, detail: Option<&Self>, fallback: &str) -> Option<Self> {
        let mut tasks: Vec<_> = bg
            .tasks
            .iter()
            .map(|t| Task {
                id: t.id.clone(),
                title: t.title.clone(),
                kind: t.kind,
                depth: 0,
                log: None,
            })
            .collect();
        if tasks.is_empty() {
            for (kind, count) in [
                (BgTaskKind::Agent, bg.agents),
                (BgTaskKind::Shell, bg.shells),
                (BgTaskKind::Other, bg.other),
            ] {
                for _ in 0..count.min(16) {
                    tasks.push(Task {
                        id: String::new(),
                        title: fallback.to_owned(),
                        kind,
                        depth: 0,
                        log: None,
                    });
                }
            }
        } else if let Some(known) = detail.filter(|d| d.tasks.len() == tasks.len()) {
            let mut nested = Vec::new();
            for source in &known.tasks {
                if let Some(i) = tasks
                    .iter()
                    .position(|t| t.id == source.id && t.kind == source.kind)
                {
                    let mut task = tasks.remove(i);
                    task.log = source.log.clone();
                    task.depth = source.depth;
                    nested.push(task);
                }
            }
            if !tasks.is_empty() {
                // An activity update overtook the poll. Do not display old nesting.
                return Self::live(bg, None, fallback);
            }
            tasks = nested;
        }
        (!tasks.is_empty()).then_some(Self {
            phase: bg.phase,
            tasks,
        })
    }
}

// The RPC uses forward slashes for the suffix even if the session directory
// uses Windows separators. Only accept the exact sibling named by the server.
pub(crate) fn wire_log(session: &str, path: &str) -> Option<String> {
    let name = Path::new(path).file_name()?.to_str()?;
    let id = name.strip_prefix("agent-")?.strip_suffix(".jsonl")?;
    let expected = fugue_conversations::deck_log::subagent_log_path(Path::new(session), id)?;
    if expected != Path::new(path) {
        return None;
    }
    Some(format!(
        "{}/subagents/{name}",
        Path::new(session).with_extension("").display()
    ))
}

#[derive(Default, PartialEq, Eq)]
pub(crate) struct TranscriptView {
    pub messages: Vec<Message>,
    pub title: String,
    pub subtitle: String,
    pub running: bool,
    pub found: bool,
}
impl Target {
    pub(crate) fn subagent(&self, log: &str) -> Option<TranscriptView> {
        let Origin::Host(client, block) = &self.origin else {
            return None;
        };
        let mut data = client
            .call_rpc(
                "block.deck_transcript",
                json!({"block_id":block,"subagent":log,"whole":true}),
            )
            .ok()?;
        let meta = &data["meta"];
        let title = meta["description"]
            .as_str()
            .unwrap_or_default()
            .trim()
            .to_owned();
        let subtitle = std::iter::once("Subagent")
            .chain(
                ["agentType", "model"]
                    .into_iter()
                    .filter_map(|k| meta[k].as_str().map(str::trim).filter(|s| !s.is_empty())),
            )
            .collect::<Vec<_>>()
            .join(" · ");
        data["source"] = json!("track_a_claude");
        data["agent_name"] = json!("Claude Code");
        Some(TranscriptView {
            messages: deck_messages(&data)?,
            title,
            subtitle,
            running: data["running"] == true,
            found: data["found"].as_bool()?,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::BgTask;
    #[test]
    fn parent_order_is_reused_only_for_the_same_tasks() {
        let d = Roster::read(&json!({"background":{"phase":"alongside","tasks":[
            {"id":"a1","kind":"agent","log":"a1.jsonl"},
            {"id":"a2","kind":"agent","depth":8},{"id":"s","kind":"shell","log":"ignore"}]}}))
        .unwrap();
        let mut bg = Background {
            phase: BgPhase::WaitingForAgents,
            own_turn_over: true,
            agents: 2,
            shells: 1,
            other: 0,
            tasks: d
                .tasks
                .iter()
                .rev()
                .map(|t| BgTask {
                    id: t.id.clone(),
                    title: "fresh".into(),
                    kind: t.kind,
                    since_ms: 0,
                })
                .collect(),
        };
        let rows = Roster::live(&bg, Some(&d), "").unwrap();
        assert_eq!(rows.phase, BgPhase::WaitingForAgents);
        assert_eq!(rows.tasks[0].id, "a1");
        assert_eq!(rows.tasks[1].depth, 4);
        assert!(rows.tasks[2].log.is_none());
        assert_eq!(rows.tasks[2].title, "fresh");
        bg.tasks[0].id = "b".into();
        let rows = Roster::live(&bg, Some(&d), "").unwrap();
        assert_eq!(rows.tasks[0].id, "b");
        assert!(rows.tasks.iter().all(|t| t.log.is_none() && t.depth == 0));
        bg.tasks.clear();
        assert_eq!(Roster::live(&bg, None, "working").unwrap().tasks.len(), 3);
    }
    #[test]
    fn local_log_uses_session_prefix_and_rpc_suffix() {
        let session = Path::new("test").join("session.jsonl");
        let path = fugue_conversations::deck_log::subagent_log_path(&session, "a15").unwrap();
        let session = session.to_str().unwrap();
        let log = wire_log(session, path.to_str().unwrap()).unwrap();
        assert!(fugue_conversations::deck_log::is_subagent_log_of(
            Path::new(session),
            &log
        ));
        assert!(wire_log(session, "test/other/subagents/agent-a15.jsonl").is_none());
    }
}
