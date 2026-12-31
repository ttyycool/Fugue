//! Conversation questions keep the originating transport throughout their lifetime.
mod picker;
use super::*;
pub(crate) use picker::Picker;
#[cfg(feature = "agents-ui")]
pub(crate) use picker::Reply;
use serde_json::json;
use std::collections::HashSet;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Choice {
    pub label: String,
    pub description: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Question {
    pub id: String,
    pub header: String,
    pub text: String,
    pub options: Vec<Choice>,
    pub multi: bool,
    pub custom: bool,
    pub secret: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Request {
    pub instance: Uuid,
    pub picker: Option<Picker>,
    start: usize,
    total: usize,
    screen: bool,
    thread: String,
    id: Value,
    pub questions: Vec<Question>,
}

impl Request {
    pub(super) fn read(meta: &Value, thread: &str) -> Option<Self> {
        let envelope = &meta["request"];
        let pending = &envelope["pending"];
        let id = &pending["id"];
        if pending["kind"] != "user_input"
            || pending["method"] != "item/tool/requestUserInput"
            || !(id.is_string() || id.is_u64() || id.is_i64())
            || thread.is_empty()
            || meta["thread_id"] != thread
        {
            return None;
        }
        let instance = Uuid::parse_str(envelope["instance"].as_str()?).ok()?;
        let mut questions = Vec::new();
        let mut seen = HashSet::new();
        for q in pending["questions"].as_array()? {
            let id = q["id"].as_str()?;
            if id.trim().is_empty() || !seen.insert(id) {
                return None;
            }
            let options: Vec<_> = q["options"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|o| {
                    Some(Choice {
                        label: o["label"].as_str().filter(|s| !s.is_empty())?.to_owned(),
                        description: o["description"].as_str().unwrap_or_default().to_owned(),
                    })
                })
                .collect::<Option<_>>()?;
            let text = q["question"].as_str()?;
            let header = q["header"].as_str().unwrap_or_default();
            if text.is_empty() && header.is_empty() {
                return None;
            }
            questions.push(Question {
                id: id.to_owned(),
                header: header.to_owned(),
                text: text.to_owned(),
                multi: false,
                custom: options.is_empty() || q["is_other"] == true,
                secret: q["is_secret"] == true,
                options,
            });
        }
        if questions.is_empty() {
            return None;
        }
        Some(Self {
            instance,
            picker: None,
            start: 0,
            total: 0,
            screen: false,
            thread: thread.into(),
            id: id.clone(),
            questions,
        })
    }
    pub(crate) fn params(&self, block: &str, answers: &[String]) -> Option<Value> {
        if self.picker.is_some() || self.questions.len() != answers.len() {
            return None;
        }
        let mut map = serde_json::Map::new();
        for (q, a) in self.questions.iter().zip(answers) {
            if !q.custom && !q.options.iter().any(|o| o.label == *a) {
                return None;
            }
            map.insert(q.id.clone(), json!([a]));
        }
        Some(
            json!({"block_id":block,"request_id":self.id,"expected_thread_id":self.thread,
            "expected_request_instance":self.instance,"answers":map}),
        )
    }
}

impl Target {
    pub(crate) fn answer(&self, request: &Request, answers: &[String]) -> bool {
        let Origin::Host(client, block) = &self.origin else {
            return false;
        };
        let Some(params) = request.params(block, answers) else {
            return false;
        };
        client
            .call_rpc("app_server.respond", params)
            .is_ok_and(|reply| {
                reply["block_id"] == *block
                    && reply["request_id"] == request.id
                    && request
                        .questions
                        .iter()
                        .zip(answers)
                        .all(|(q, a)| reply["result"]["answers"][&q.id]["answers"] == json!([a]))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn request() -> Value {
        json!({"thread_id":"topic","request":{"instance":"0c51d60f-f0e8-49aa-b494-0cc12e25c387",
            "pending":{"id":"9","kind":"user_input","method":"item/tool/requestUserInput",
            "questions":[{"id":"size","question":"Size","options":[{"label":"M"},{"label":"L"}]},
            {"id":"where","question":"Where?","is_secret":true}]}}})
    }
    #[test]
    fn responses_preserve_typed_ids_and_serialize_each_answer_once() {
        let m = request();
        let req = Request::read(&m, "topic").unwrap();
        assert!(req.questions[1].custom && req.questions[1].secret);
        assert!(req.params("block", &["L".into()]).is_none());
        assert!(req
            .params("block", &["other".into(), "ok".into()])
            .is_none());
        let p = req.params("block", &["M".into(), "上海".into()]).unwrap();
        assert_eq!(p["answers"], json!({"size":["M"],"where":["上海"]}));
        assert_eq!(p["expected_thread_id"], "topic");
        assert_eq!(p["expected_request_instance"], m["request"]["instance"]);
        assert_eq!(p["request_id"], "9");
        assert!(p.get("decision").is_none());
    }
    #[test]
    fn a_missing_identity_or_ambiguous_question_never_produces_a_partial_form() {
        let mut m = request();
        assert!(Request::read(&m, "other").is_none());
        m["request"]["pending"]["questions"][1]["id"] = json!("size");
        assert!(Request::read(&m, "topic").is_none());
        let mut m = request();
        m["request"]["instance"] = Value::Null;
        assert!(Request::read(&m, "topic").is_none());
        let mut m = request();
        m["request"]["pending"]["kind"] = json!("elicitation");
        assert!(Request::read(&m, "topic").is_none());
    }
}
