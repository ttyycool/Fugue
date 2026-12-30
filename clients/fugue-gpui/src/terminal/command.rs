//! Terminal command metadata belongs to the server block, not the tab that
//! currently displays it. Mirrored panes share both dismissal and retry state.
use super::*;
use crate::language::Language;
use fugue_protocol::AgentCommandRun;
use serde_json::{json, Value};

fn retry_request(run: &AgentCommandRun, block: &str) -> Option<Value> {
    if run.state != "failed" || run.id.trim().is_empty() || block.trim().is_empty() {
        return None;
    }
    let mut params =
        json!({"command_id":run.id,"wait":false,"target":{"kind":"block","block_id":block}});
    if let Some(id) = &run.resume_id {
        params["resume_id"] = json!(id);
    }
    if let Some(mode) = &run.permission_mode {
        params["permission_mode"] = json!(mode);
    }
    Some(params)
}

fn failure_note(run: &AgentCommandRun, lang: Language) -> Option<String> {
    (run.state == "failed").then(|| {
        lang.text(if run.resume_id.is_some() {
            "Not reopened"
        } else {
            "Not started"
        })
        .to_owned()
    })
}

impl TerminalPane {
    pub(crate) fn command_run(&self) -> Option<Arc<AgentCommandRun>> {
        self.title.lock().unwrap().command.clone()
    }

    pub(crate) fn command_program(&self, program: &str) -> Option<&'static str> {
        let run = self.command_run()?;
        if title::coding_agent(program) {
            return None;
        }
        Some(crate::agents::Agent::parse(run.agent.as_deref()?)?.launch_executable())
    }

    fn conversation_title(&self, run: &AgentCommandRun) -> Option<String> {
        let text = self.program_title();
        let process = self.program_name.lock().unwrap().clone();
        if text.trim().is_empty()
            || text == title::display_program(&process)
            || run
                .agent
                .as_deref()
                .is_some_and(|a| text == title::display_program(a))
        {
            None
        } else {
            Some(text)
        }
    }

    pub(crate) fn command_caption(
        &self,
        label: Option<&str>,
        activity: bool,
        lang: Language,
    ) -> Option<(String, String)> {
        let run = self.command_run()?;
        let label = label.filter(|s| !s.trim().is_empty()).map(str::to_owned);
        let detail = if activity {
            label
                .or_else(|| self.conversation_title(&run))
                .unwrap_or_default()
        } else {
            failure_note(&run, lang)
                .or(label)
                .or_else(|| self.conversation_title(&run))
                .unwrap_or_else(|| self.short_cwd())
        };
        Some((run.name.clone(), detail))
    }

    pub(crate) fn header_caption(&self, lang: Language) -> (String, String) {
        let Some(run) = self.command_run() else {
            return (self.display_title(), self.title_directory());
        };
        let detail = failure_note(&run, lang).unwrap_or_else(|| {
            let label = self.label.lock().unwrap().clone().unwrap_or_default();
            [label, self.short_cwd()]
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" · ")
        });
        (run.name.clone(), detail)
    }

    pub(crate) fn failed_command(&self) -> Option<(Arc<AgentCommandRun>, bool)> {
        let state = self.title.lock().unwrap();
        let run = state.command.as_ref()?;
        (run.state == "failed" && !state.command_dismissed)
            .then(|| (run.clone(), state.command_retrying))
    }

    pub(crate) fn dismiss_command(&self, expected: &Arc<AgentCommandRun>) -> bool {
        let mut state = self.title.lock().unwrap();
        if expected.state != "failed"
            || !state
                .command
                .as_ref()
                .is_some_and(|r| Arc::ptr_eq(r, expected))
        {
            return false;
        }
        state.command_dismissed = true;
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        true
    }

    pub(crate) fn retry_command(self: &Arc<Self>, expected: &Arc<AgentCommandRun>) {
        let Some(client) = self.agent_client() else {
            return;
        };
        let Some(block) = self.block_id.as_deref() else {
            return;
        };
        let Some(params) = retry_request(expected, block) else {
            return;
        };
        {
            let mut state = self.title.lock().unwrap();
            if state.command_dismissed
                || state.command_retrying
                || !state
                    .command
                    .as_ref()
                    .is_some_and(|r| Arc::ptr_eq(r, expected))
            {
                return;
            }
            state.command_retrying = true;
        }
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        let weak = Arc::downgrade(self);
        let expected = expected.clone();
        crate::remote::runtime().spawn(async move {
            // The RPC only acknowledges the request. A fresh block report
            // drives the actual transition to starting, running or failed.
            let _ = client.call_rpc_async("agent.launch", params).await;
            if let Some(pane) = weak.upgrade() {
                let mut state = pane.title.lock().unwrap();
                if state
                    .command
                    .as_ref()
                    .is_some_and(|r| Arc::ptr_eq(r, &expected))
                {
                    state.command_retrying = false;
                    pane.dirty_rev.fetch_add(1, Ordering::Relaxed);
                }
            }
        });
    }

    #[cfg(any(test, all(windows, debug_assertions, feature = "visual-tests")))]
    pub(crate) fn sample_run(&self, run: Option<&AgentCommandRun>) {
        self.title.lock().unwrap().set_command(run);
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(state: &str) -> AgentCommandRun {
        AgentCommandRun {
            id: "cmd_project".into(),
            name: "Project".into(),
            state: state.into(),
            agent: Some("codex".into()),
            ..Default::default()
        }
    }

    #[test]
    fn command_captions_keep_the_agent_separate_from_tab_and_pane_labels() {
        let (p, _wire) = TerminalPane::fixture_focus();
        *p.program_name.lock().unwrap() = "pwsh.exe".into();
        *p.cwd.lock().unwrap() = r"C:\Meridian".into();
        *p.label.lock().unwrap() = Some("Console".into());
        let lang = Language::English;
        assert!(p.command_caption(None, false, lang).is_none());
        let mut command = run("starting");
        p.sample_run(Some(&command));
        assert_eq!(
            crate::program::for_pane(&p),
            crate::program::program("codex")
        );
        let caption = |label, activity| p.command_caption(label, activity, lang).unwrap();
        assert_eq!(caption(None, false), ("Project".into(), p.short_cwd()));
        assert_eq!(caption(None, true).1, "");
        assert_eq!(caption(Some("Docs"), false).1, "Docs");
        assert_eq!(
            p.header_caption(lang).1,
            format!("Console · {}", p.short_cwd())
        );
        command.state = "failed".into();
        p.sample_run(Some(&command));
        assert_eq!(caption(Some("Docs"), false).1, "Not started");
        assert_eq!(caption(Some("Docs"), true).1, "Docs");
        command.resume_id = Some("previous".into());
        p.sample_run(Some(&command));
        assert_eq!(p.header_caption(lang).1, "Not reopened");
        assert_eq!(p.header_caption(Language::SimplifiedChinese).1, "没有接回");
        p.sample_run(None);
        assert_eq!(p.header_caption(lang).0, "Console");
    }

    #[test]
    fn dismissal_is_shared_with_mirrors_and_does_not_discard_a_later_failure() {
        let (p, _wire) = TerminalPane::fixture_focus();
        let mirror = p.mirror();
        p.sample_run(Some(&run("failed")));
        let first = mirror.failed_command().unwrap().0;
        assert!(p.dismiss_command(&first));
        p.sample_run(Some(&run("failed")));
        assert!(mirror.failed_command().is_none());
        p.sample_run(Some(&run("starting")));
        assert!(p.failed_command().is_none());
        p.sample_run(Some(&run("failed")));
        assert!(!mirror.dismiss_command(&first));
        assert!(mirror.failed_command().is_some());
    }

    #[test]
    fn retry_reuses_only_the_failed_commands_block_and_options() {
        let mut command = run("failed");
        assert_eq!(
            retry_request(&command, "b").unwrap(),
            json!({"command_id":"cmd_project","target":{"kind":"block","block_id":"b"},"wait":false})
        );
        command.resume_id = Some("conversation".into());
        command.permission_mode = Some("default".into());
        let request = retry_request(&command, "b").unwrap();
        assert_eq!(request["resume_id"], "conversation");
        assert_eq!(request["permission_mode"], "default");
        assert!(retry_request(&command, "").is_none());
        assert!(retry_request(&run("running"), "b").is_none());
        assert!(retry_request(&run("starting"), "b").is_none());
    }
}
