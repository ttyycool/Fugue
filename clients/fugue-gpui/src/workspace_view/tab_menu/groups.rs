//! Feishu actions are scoped to the server block captured by the tab menu.
use super::*;
use serde_json::{json, Value};

#[derive(Default)]
pub(super) struct Groups {
    block: String,
    bound: Option<String>,
    chats: Vec<(String, String)>,
    pub(super) rows: Vec<Row>,
}
fn offered(config: &Value) -> bool {
    let has = |field: &str| config[field].as_str().is_some_and(|v| !v.trim().is_empty());
    let bridge = &config["bridge"];
    config["enabled"] == true
        && has("app_id")
        && has("app_secret")
        && has("receive_id")
        && bridge["group_session_layout"] == "flat"
        && bridge["allow_inbound_control"].as_bool().unwrap_or(true)
}
impl Groups {
    pub(super) fn fetch(client: &FugueClient, block: String) -> Option<Self> {
        let status = client.call_rpc("feishu.status", json!({})).ok()?;
        if status["enabled"] != true || !status["group_bindings"].is_array() {
            return None;
        }
        if !offered(&client.call_rpc("feishu.get_config", json!({})).ok()?) {
            return None;
        }
        let bound = status["group_bindings"]
            .as_array()?
            .iter()
            .find(|entry| entry["block_id"] == block)
            .and_then(|entry| entry["chat_id"].as_str())
            .map(str::to_owned);
        let chats = server_ui::feishu::tab_chats(client);
        Some(Self {
            block,
            bound,
            chats,
            rows: vec![],
        })
    }
    pub(super) fn request(&self, action: Action, block: &str) -> Option<(&'static str, Value)> {
        if self.block != block {
            return None;
        }
        Some(match action {
            Action::GroupNew => ("feishu.groups.create_and_bind", json!({"block_id":block})),
            Action::GroupBind(index) => {
                let (id, name) = self.chats.get(index)?;
                if self.bound.as_ref() == Some(id) {
                    return None;
                }
                (
                    "feishu.groups.bind",
                    json!({"chat_id":id,"chat_name":name,"block_id":block}),
                )
            }
            Action::Unbind => (
                "feishu.groups.unbind",
                json!({"chat_id":self.bound.as_deref()?}),
            ),
            _ => return None,
        })
    }
}
impl Menu {
    pub(super) fn install_groups(&mut self, mut groups: Groups, language: Language) {
        let start = 2 + usize::from(self.web.is_some());
        self.root.insert(
            start,
            Row::new(
                Action::Groups,
                language.text("Bind to Feishu Group"),
                "pin",
                true,
                false,
            ),
        );
        if groups.bound.is_some() {
            self.root.insert(
                start + 1,
                Row::new(
                    Action::Unbind,
                    language.text("Unbind from Feishu Group"),
                    "unpin",
                    true,
                    false,
                ),
            );
        }
        groups.rows.push(Row::new(
            Action::GroupNew,
            language.text("New Group"),
            "＋",
            true,
            false,
        ));
        for (i, (id, name)) in groups.chats.iter().enumerate() {
            let bound = groups.bound.as_ref() == Some(id);
            groups.rows.push(Row::new(
                Action::GroupBind(i),
                if name.is_empty() { id } else { name },
                if bound { "check" } else { "" },
                !bound,
                i == 0,
            ))
        }
        self.groups = groups;
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_groups(&mut self, language: Language) {
        self.web = Some("https://example.invalid/".into());
        self.root.insert(
            2,
            Row::new(
                Action::Web,
                language.text("Copy Web Shell Link"),
                "link",
                true,
                false,
            ),
        );
        self.install_groups(
            Groups {
                block: "block:fixture".into(),
                bound: Some("bound".into()),
                chats: vec![
                    ("bound".into(), "Engineering".into()),
                    ("other".into(), "Build review".into()),
                ],
                rows: vec![],
            },
            language,
        );
    }
}
impl FugueWorkspace {
    pub(super) fn send_group_request(
        &self,
        client: Arc<FugueClient>,
        method: &'static str,
        params: Value,
        cx: &mut Context<Self>,
    ) {
        cx.spawn(async move |view, cx| {
            let response = cx
                .background_executor()
                .spawn(async move { client.call_rpc(method, params) })
                .await;
            if let Err(error) = response {
                let _ = view.update(cx, |v, cx| {
                    v.status_toast = Some((error.to_string(), Instant::now()));
                    cx.notify();
                });
            }
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_configured_flat_groups_are_offered() {
        let mut config = json!({"app_id":"fixture","app_secret":"fixture","enabled":true,"receive_id":"fixture","bridge":{"group_session_layout":"flat"}});
        assert!(offered(&config));
        config["bridge"]["allow_inbound_control"] = json!(false);
        assert!(!offered(&config));
        config["bridge"] = json!({"group_session_layout":"topic"});
        assert!(!offered(&config));
        config["bridge"] = json!({"group_session_layout":"flat"});
        config["enabled"] = json!(false);
        assert!(!offered(&config));
    }
    #[test]
    fn requests_use_original_block_and_disallow_rebinding_the_same_group() {
        let g = Groups {
            block: "block:a".into(),
            bound: Some("current".into()),
            chats: vec![
                ("current".into(), "Existing".into()),
                ("other".into(), "Target".into()),
            ],
            rows: vec![],
        };
        assert!(g.request(Action::GroupBind(0), "block:a").is_none());
        assert!(g.request(Action::GroupBind(1), "block:b").is_none());
        assert_eq!(
            g.request(Action::GroupBind(1), "block:a"),
            Some((
                "feishu.groups.bind",
                json!({"block_id":"block:a","chat_id":"other","chat_name":"Target"})
            ))
        );
        assert_eq!(
            g.request(Action::Unbind, "block:a"),
            Some(("feishu.groups.unbind", json!({"chat_id":"current"})))
        );
        assert_eq!(
            g.request(Action::GroupNew, "block:a"),
            Some((
                "feishu.groups.create_and_bind",
                json!({"block_id":"block:a"})
            ))
        );
    }
}
