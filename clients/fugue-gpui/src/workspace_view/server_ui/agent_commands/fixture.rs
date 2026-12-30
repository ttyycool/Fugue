//! Native settings-window regression with a private in-memory registry.
use super::*;
impl State {
    pub(in crate::workspace_view::server_ui) fn fixture_command(
        &mut self,
        method: &str,
        mut params: Value,
        lang: Language,
    ) {
        assert_eq!(
            std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),
            Ok("agent-commands")
        );
        let value = match method {
            "agent.commands.check" => {
                json!({"agent":"claude","version":"2.1.0","config_dir":"~/.claude-work","models":6})
            }
            "agent.commands.add" | "agent.commands.update" => {
                if method == "agent.commands.add" {
                    params["id"] = json!("work");
                }
                if params.get("command").is_none() {
                    let old = self.registry().unwrap().get("work").unwrap();
                    params["agent"] = json!(old.agent);
                    params["command"] = json!(old.command);
                    params["name"] = json!(old.name);
                }
                params["display_name"] = params["name"].clone();
                json!({"command":params})
            }
            "agent.commands.remove" => json!({"ok":true}),
            _ => panic!("unexpected fixture request"),
        };
        if let Some(patch) = self.command_reply(Ok(value), lang) {
            self.fixture_command("agent.commands.update", patch, lang);
        }
        self.loaded = Some(Instant::now());
    }
}

#[cfg(debug_assertions)]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn command_frame(&mut self, stage: &str, cx: &mut Context<Self>) {
        assert!(self.local_server.is_none());
        assert_eq!(self.settings_page, SettingsTab::AgentCommands);
        let apply = |v: &mut Self, e: Edit, cx: &mut Context<Self>| {
            v.service_action(Action::Command(e), cx)
        };
        let id = || "work".to_owned();
        match stage {
            "unsupported" => {
                self.prefs.language = Language::English;
                self.services.report = Some(Report::empty());
                self.services.loaded = Some(Instant::now());
            }
            "empty" => {
                self.services.report.as_mut().unwrap().commands = Ok(Some(Registry {
                    config_dir_checked: vec!["claude".into(), "codex".into()],
                    ..Default::default()
                }));
            }
            "new" => {
                apply(self, Edit::New, cx);
                assert!(self.services.focus == Some(CommandText));
                self.services.insert("claude-work --profile team");
                assert!(!self.services.command_enabled(&Edit::Save));
            }
            "menu" => {
                assert!(self.command_key(&gpui::Keystroke::parse("tab").unwrap(), cx));
                self.services.insert("Studio");
                apply(self, Edit::Menu, cx);
                assert_eq!(self.services.commands.menu, Some(0));
            }
            "checked" => {
                self.command_key(&gpui::Keystroke::parse("enter").unwrap(), cx);
                apply(self, Edit::Check, cx);
                let d = self.services.commands.draft().unwrap();
                assert!(d.folder_read && d.agent == "claude" && d.name == "Studio");
                assert!(self.services.command_enabled(&Edit::Save));
            }
            "saved" => {
                self.command_key(&gpui::Keystroke::parse("enter").unwrap(), cx);
                assert_eq!(self.services.registry().unwrap().commands.len(), 1);
            }
            "details" => {
                apply(self, Edit::CheckRow(id()), cx);
                assert_eq!(self.services.commands.opened.as_deref(), Some("work"));
            }
            "duplicate" => {
                apply(self, Edit::New, cx);
                self.services.insert("claude-work --profile team");
                apply(self, Edit::Menu, cx);
                apply(self, Edit::Pick(0), cx);
                assert!(!self.services.command_enabled(&Edit::Save));
            }
            "cancelled" => {
                self.command_key(&gpui::Keystroke::parse("escape").unwrap(), cx);
            }
            "mismatch" => {
                self.prefs.language = Language::SimplifiedChinese;
                self.prefs.dark_mode = true;
                apply(self, Edit::Change(id()), cx);
                self.services.command_focus(CommandFolder);
                self.services.insert("-custom");
                apply(self, Edit::Check, cx);
                assert!(!self.services.commands.draft().unwrap().folder_read);
            }
            "updated" => {
                apply(self, Edit::UseFolder, cx);
                apply(self, Edit::Save, cx);
                assert!(
                    self.services
                        .registry()
                        .unwrap()
                        .get("work")
                        .unwrap()
                        .config_dir_read
                );
            }
            "remove" => {
                apply(self, Edit::Remove(id()), cx);
            }
            "removed" => {
                apply(self, Edit::Confirm, cx);
                assert!(self.services.registry().unwrap().commands.is_empty());
            }
            _ => unreachable!(),
        }
        cx.notify();
    }
}
