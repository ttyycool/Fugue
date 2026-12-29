//! Deck timeline fields. An unfinished assistant turn can consist entirely of work.
use serde::Deserialize;
use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Sequence {
    pub id: String,
    pub agent: String,
    pub steps: Vec<Step>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Step {
    pub id: String,
    pub kind: Kind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Kind {
    Text(String),
    Commentary(String),
    Thought(String),
    Tool(Box<Tool>),
}
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct Tool {
    pub name: String,
    pub detail: String,
    pub output: Option<String>,
    pub exit_code: Option<i64>,
    pub duration_ms: Option<u64>,
    pub is_error: Option<bool>,
    pub result_summary: Option<String>,
    pub subagent_log: Option<String>,
    pub file_changes: Vec<Change>,
    pub todos: Vec<Todo>,
}
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct Change {
    pub path: String,
    pub hunks: Vec<Hunk>,
    pub additions: usize,
    pub deletions: usize,
    pub omitted_lines: usize,
}
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct Hunk {
    pub old_start: Option<i64>,
    pub new_start: Option<i64>,
    pub lines: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub(crate) struct Todo {
    pub text: String,
    pub status: String,
}

fn content(v: &Value) -> Option<String> {
    v.as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}
fn tool(v: &Value) -> Option<Kind> {
    let mut t = Tool::deserialize(v).ok()?;
    if t.name.is_empty() {
        return None;
    }
    if !t.file_changes.is_empty() && t.is_error != Some(true) {
        t.output = None;
    }
    t.output = t.output.filter(|s| !s.trim().is_empty()).map(|mut s| {
        // Deck keeps the last 10,000 characters, where commands report the result.
        if s.len() > 10_000 {
            use unicode_segmentation::UnicodeSegmentation;
            if let Some((start, _)) = s.grapheme_indices(true).rev().nth(9999) {
                s.drain(..start);
            }
        }
        s
    });
    Some(Kind::Tool(Box::new(t)))
}
impl Sequence {
    pub(super) fn read(turn: &Value, agent: &str, text: &str) -> Option<Self> {
        let id = content(&turn["id"]).unwrap_or_default();
        let mut steps = Vec::new();
        if let Some(recorded) = turn["steps"].as_array().filter(|s| !s.is_empty()) {
            for (i, raw) in recorded.iter().enumerate() {
                let kind = match raw["kind"].as_str() {
                    Some("thinking") => content(&raw["text"]).map(Kind::Thought),
                    Some("commentary") => content(&raw["text"]).map(Kind::Commentary),
                    Some("text") => content(&raw["text"]).map(Kind::Text),
                    Some("tool") => tool(&raw["tool"]),
                    _ => None,
                };
                if let Some(kind) = kind {
                    steps.push(Step {
                        id: content(&raw["id"]).unwrap_or_else(|| format!("step-{i}")),
                        kind,
                    });
                }
            }
        } else {
            if let Some(s) = content(&turn["thinking"]) {
                steps.push(Step {
                    id: "thought".into(),
                    kind: Kind::Thought(s),
                })
            }
            for (i, v) in turn["tools"].as_array().into_iter().flatten().enumerate() {
                if let Some(kind) = tool(v) {
                    steps.push(Step {
                        id: format!("tool-{i}"),
                        kind,
                    })
                }
            }
        }
        if !text.trim().is_empty() && !steps.iter().any(|s| matches!(s.kind, Kind::Text(_))) {
            steps.push(Step {
                id: "answer".into(),
                kind: Kind::Text(text.trim().into()),
            })
        }
        (!steps.is_empty()).then(|| Self {
            id,
            agent: agent.into(),
            steps,
        })
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn long_output_ends_with_the_final_diagnostic_without_splitting_graphemes() {
        let input = format!("drop{}end", "👩‍💻".repeat(9997));
        let Some(Kind::Tool(t)) = tool(&json!({"name":"Bash","output":input})) else {
            panic!()
        };
        assert_eq!(t.output.unwrap(), &input[4..]);
    }
    #[test]
    fn prefer_recorded_order_and_keep_work_only_turns() {
        let v = json!({"id":"a","tools":[{"name":"duplicate"}],"steps":[{"kind":"commentary","text":" first "},{"kind":"thinking","text":"  "},{"id":"t","kind":"tool","tool":{"name":"Bash","detail":"check","exitCode":1,"output":"失败"}}]});
        let s = Sequence::read(&v, "Codex", "").unwrap();
        assert_eq!(s.steps.len(), 2);
        assert_eq!(s.steps[0].kind, Kind::Commentary("first".into()));
        assert!(
            matches!(&s.steps[1].kind,Kind::Tool(t) if t.exit_code==Some(1) && t.output.as_deref()==Some("失败"))
        );
        assert_eq!(s.steps[1].id, "t");
    }
    #[test]
    fn legacy_work_keeps_answer_separate_and_suppresses_successful_edit_receipt() {
        let v = json!({"thinking":"Review", "tools":[{"name":"Edit","fileChanges":[{"path":"main.rs","hunks":[{"oldStart":8,"lines":["-a","+b"]}]}],"output":"edited"}]});
        let s = Sequence::read(&v, "Claude", "Done").unwrap();
        assert!(matches!(&s.steps[0].kind, Kind::Thought(_)));
        assert!(
            matches!(&s.steps[1].kind,Kind::Tool(t) if t.output.is_none() && t.file_changes[0].hunks[0].old_start==Some(8))
        );
        assert_eq!(s.steps[2].kind, Kind::Text("Done".into()));
        let v = json!({"steps":[{"kind":"text","text":"Done"}]});
        assert_eq!(Sequence::read(&v, "", "Done").unwrap().steps.len(), 1);
    }
}
