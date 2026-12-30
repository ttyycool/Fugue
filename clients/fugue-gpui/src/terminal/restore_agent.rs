//! Only new terminals run a saved agent. Rejoining a live server never types
//! anything. A conversation is identified by a store or a hosted thread, not
//! by the title, user label or working directory.
use super::*;
use crate::agents::Agent;
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};

const STARTUP_GRACE: Duration = Duration::from_secs(10);

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub(crate) struct SavedAgent {
    agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    command_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    thread: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    title: Option<String>,
}

fn known_agent(name: &str) -> Option<Agent> {
    Agent::parse(name).filter(|a| a.supports_resume() && a.id() == name)
}

fn usable_title(name: &str, text: &str) -> Option<String> {
    let text = text.trim();
    (!text.is_empty()
        && text.chars().count() <= 256
        && !text.chars().any(char::is_control)
        && !fugue_pty::is_known_shell(text)
        && !fugue_agents::titles::normalize::is_generic_agent_title(text, name))
    .then(|| text.to_owned())
}

impl SavedAgent {
    pub(crate) fn valid(&self) -> bool {
        known_agent(&self.agent).is_some()
            && self.command_id.as_ref().is_none_or(|id| {
                !id.is_empty() && id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            })
            && !self.thread.is_some_and(|id| id.is_nil())
            && self.title.as_ref().is_none_or(|t| {
                self.thread.is_some() && usable_title(&self.agent, t).as_ref() == Some(t)
            })
    }

    fn from_report(
        program: &str,
        name: &str,
        thread: Option<&str>,
        title: Option<&str>,
    ) -> Option<Self> {
        let agent = known_agent(name)?;
        let program = crate::program::normalize(program);
        // An activity hint (including one sent from a shell) is insufficient
        // evidence that the executable was launched in this pane.
        if !agent.executables().contains(&program.as_str()) {
            return None;
        }
        let thread = thread.map(Uuid::parse_str).transpose().ok()?;
        let title = thread.and_then(|_| usable_title(name, title?));
        let record = Self {
            agent: name.into(),
            command_id: None,
            permission_mode: None,
            thread,
            title,
        };
        record.valid().then_some(record)
    }

    // Registered commands are resolved only by the owning server. Never
    // reconstruct their shell command or fall back to the regular account.
    fn registered_launch(&self, block: &str) -> Option<serde_json::Value> {
        let id = self.command_id.as_ref()?;
        if block.is_empty() || !self.valid() { return None; }
        let mut request = serde_json::json!({
            "command_id": id, "agent": self.agent, "wait": false,
            "target": {"kind": "block", "block_id": block},
        });
        if let Some(thread) = self.thread {
            request["resume_id"] = serde_json::json!(thread);
        }
        if self.permission_mode.as_deref() == Some("bypass") {
            request["permission_mode"] = serde_json::json!("bypass");
        }
        Some(request)
    }

    fn local_line(&self) -> Option<String> {
        if self.command_id.is_some() { return None; }
        let agent = known_agent(&self.agent)?;
        let exe = agent.launch_executable();
        Some(match (agent, self.thread) {
            (_, None) => exe.to_string(),
            (Agent::Codex | Agent::Traex, Some(id)) => format!("{exe} resume {id}"),
            (Agent::Claude | Agent::Cursor, Some(id)) => format!("{exe} --resume {id}"),
            (Agent::Agy, Some(id)) => format!("{exe} --conversation {id}"),
        })
    }
}

#[derive(Default)]
pub(super) struct Restore {
    live: Option<SavedAgent>,
    pending: Option<SavedAgent>,
    observed: bool,
}

impl Restore {
    pub(super) fn title(&self) -> Option<&str> {
        self.pending.as_ref()?.title.as_deref()
    }

    fn record(&self) -> Option<SavedAgent> {
        self.pending.clone().or_else(|| self.live.clone())
    }

    pub(super) fn report(
        &mut self,
        program: &str,
        agent: Option<&str>,
        id: Option<&str>,
        title: Option<&str>,
    ) {
        // Keep a saved conversation title through the first ConPTY report,
        // including old servers that sent the executable as a store title.
        let title = title.filter(|t| !fugue_agents::titles::normalize::is_executable_title(t, program));
        self.live = agent.and_then(|name| SavedAgent::from_report(program, name, id, title));
        let Some(pending) = &self.pending else { return };
        if agent == Some(pending.agent.as_str()) {
            self.observed = true;
            // A slow CLI may show its product name before the store is read.
            if let Some(live) = &self.live {
                if live.thread.is_some() && (live.thread != pending.thread || live.title.is_some()) {
                    self.pending = None;
                } else if live.thread.is_none() && pending.thread.is_some() {
                    // The store can supply a real title before it supplies
                    // the ID. Keep the confirmed identity on the next save.
                    if let Some(name) = title.and_then(|t| usable_title(&pending.agent, t)) {
                        self.pending.as_mut().unwrap().title = Some(name);
                    }
                }
            }
        } else if self.observed || agent.is_some() {
            self.pending = None;
        }
    }

    fn expire(&mut self) -> bool {
        !self.observed && self.pending.take().is_some()
    }
}

impl TerminalPane {
    pub(crate) fn saved_agent(&self) -> Option<SavedAgent> {
        if self.exit.finished() {
            return None;
        }
        let title = self.title.lock().ok()?;
        // A failed reopen leaves a shell in front. Retain the original
        // conversation for a subsequent restore even after the notice closes.
        if let Some(run) = title.command.as_ref().filter(|run| run.state == "failed") {
            let record = SavedAgent {
                agent: run.agent.clone()?,
                command_id: Some(run.id.clone()),
                permission_mode: run.permission_mode.clone().filter(|m| m == "bypass"),
                thread: run.resume_id.as_deref().map(Uuid::parse_str).transpose().ok()?,
                title: None,
            };
            return record.valid().then_some(record);
        }
        let mut record = title.restore.record()?;
        if let Some(run) = &title.command {
            record.command_id = Some(run.id.clone());
        } else if title.own_account && record.command_id.is_none() {
            return None;
        }
        record.valid().then_some(record)
    }

    // Used once, after the complete layout has been accepted. Do not retain
    // a closed pane or send a command after the user has begun typing.
    pub(crate) fn restore_agent(
        self: &Arc<Self>,
        record: &SavedAgent,
        client: Option<&Arc<FugueClient>>,
    ) {
        if !record.valid()
            || self.input_epoch() != 0
            || !self.accepts_input()
            || client.is_some_and(|c| c.host_id.is_some())
        {
            return;
        }
        if record.command_id.is_some() && (client.is_none() || self.block_id.is_none()) {
            return;
        }
        let cwd = self.cwd.lock().unwrap().clone();
        let mut pending = record.clone();
        if let Some(agent) = known_agent(&pending.agent) {
            pending.title = pending.title.filter(|t| !agent.executables().iter()
                .any(|name| fugue_agents::titles::normalize::is_executable_title(t, name)));
        }
        self.title.lock().unwrap().restore.pending = Some(pending);
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        let weak = Arc::downgrade(self);
        let client = client.cloned();
        let record = record.clone();
        crate::remote::runtime().spawn(async move {
            let mut sent = false;
            let line = if record.command_id.is_some() {
                if let Some(client) = client {
                    let supports = client.settings_features().await.is_ok_and(|features|
                        features.iter().any(|f| f == crate::server_settings::commands::FEATURE));
                    let request = weak.upgrade().filter(|p| supports && p.input_epoch() == 0 && p.accepts_input())
                        .and_then(|p| record.registered_launch(p.block_id.as_deref()?));
                    if let Some(request) = request {
                        sent = client.call_rpc_async("agent.launch", request).await.is_ok();
                    }
                }
                None
            } else if let Some(client) = client {
                client.call_rpc_async("agent.launch", serde_json::json!({
                    "agent": record.agent, "cwd":cwd, "dry_run":true, "resume_id":record.thread,
                })).await.ok().and_then(|reply| {
                    if reply["dry_run"] != true || reply["agent"] != record.agent { return None; }
                    reply["command_line"].as_str().filter(|s| !s.is_empty() && !s.chars().any(char::is_control)).map(str::to_owned)
                })
            } else {
                record.local_line()
            };
            if let Some(line) = line {
                let deadline = Instant::now() + STARTUP_GRACE;
                while Instant::now() < deadline {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    let Some(pane) = weak.upgrade() else { return };
                    if pane.input_epoch() != 0 || !pane.accepts_input() { break; }
                    if !pane.has_prompt_text() || !fugue_pty::is_known_shell(&pane.program_name.lock().unwrap()) {
                        continue;
                    }
                    sent = pane.write_input_if_current(format!("{line}\r").as_bytes(), Some(0));
                    break;
                }
            }
            if sent { tokio::time::sleep(STARTUP_GRACE).await; }
            if let Some(pane) = weak.upgrade() {
                if pane.title.lock().unwrap().restore.expire() {
                    pane.dirty_rev.fetch_add(1, Ordering::Relaxed);
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seed() -> SavedAgent {
        SavedAgent {
            agent: "codex".into(),
            command_id: None,
            permission_mode: None,
            thread: Some(Uuid::new_v4()),
            title: Some("移动端标题".into()),
        }
    }

    #[test]
    fn command_restores_by_id_on_the_new_block_without_a_shell_fallback() {
        let mut saved = seed();
        let old = serde_json::to_value(&saved).unwrap();
        assert!(old.get("command_id").is_none());
        assert!(saved.registered_launch("block:1").is_none());
        saved.command_id = Some("cmd_0123".into());
        let saved: SavedAgent = serde_json::from_value(serde_json::to_value(saved).unwrap()).unwrap();
        let params = saved.registered_launch("block:1").unwrap();
        assert_eq!(params["target"], serde_json::json!({"kind":"block","block_id":"block:1"}));
        assert_eq!(params["command_id"], "cmd_0123");
        assert_eq!(params["resume_id"], saved.thread.unwrap().to_string());
        assert_eq!(params["wait"], false);
        assert!(saved.local_line().is_none());
        let mut fresh = saved;
        fresh.thread = None;
        fresh.title = None;
        assert!(fresh.registered_launch("b").unwrap().get("resume_id").is_none());
        fresh.command_id = Some(String::new());
        assert!(!fresh.valid());
        assert!(fresh.local_line().is_none());
        assert!(fresh.registered_launch("b").is_none());
    }

    #[test]
    fn only_exact_foreground_agents_can_be_reopened() {
        for program in ["powershell.exe", "node", "codex-helper", "vim"] {
            assert!(SavedAgent::from_report(program, "codex", None, None).is_none());
        }
        let id = Uuid::new_v4().to_string();
        for (program, agent, subcommand) in [
            ("codex", "codex", "resume"),
            ("traex", "traex", "resume"),
            ("claude", "claude", "--resume"),
            ("agy", "agy", "--conversation"),
            ("cursor-agent", "cursor", "--resume"),
        ] {
            let saved = SavedAgent::from_report(program, agent, Some(&id), Some("Review")).unwrap();
            assert_eq!(
                saved.local_line().unwrap(),
                format!("{program} {subcommand} {id}")
            );
        }
        let fresh = SavedAgent::from_report("Codex.exe", "codex", None, Some("Working")).unwrap();
        assert!(fresh.thread.is_none() && fresh.title.is_none());
        assert_eq!(fresh.local_line().as_deref(), Some("codex"));
        assert!(SavedAgent::from_report("codex", "codex", Some("other; echo"), None).is_none());
        for generic in [
            "Codex",
            "pwsh.exe",
            "PowerShell",
            "OpenAI Codex",
            "  ",
            "a\nb",
        ] {
            assert_eq!(usable_title("codex", generic), None);
        }
    }

    #[test]
    fn executable_placeholder_does_not_overwrite_saved_title_or_thread() {
        let old = seed();
        let mut state = Restore { pending: Some(old.clone()), ..Default::default() };
        let thread = old.thread.unwrap().to_string();
        for id in [None, Some(thread.as_str())] {
            state.report("codex", Some("codex"), id, Some(r"C:\Program Files\Codex.exe"));
            assert_eq!(state.record(), Some(old.clone()));
        }
        state.report("codex", Some("codex"), Some(&thread), Some("Review installer.exe"));
        assert_eq!(state.record().unwrap().title.as_deref(), Some("Review installer.exe"));
    }

    #[test]
    fn seed_survives_startup_until_observed_and_clears_on_exit_or_switch() {
        for event in ["exit", "switch", "title", "delayed_id"] {
            let old = seed();
            let mut state = Restore {
                pending: Some(old.clone()),
                ..Default::default()
            };
            state.report("powershell", None, None, None);
            assert_eq!(state.record(), Some(old.clone()));
            state.report("codex", Some("codex"), None, None);
            assert!(!state.expire());
            assert_eq!(state.title(), old.title.as_deref());
            if event == "delayed_id" {
                state.report("codex", Some("codex"), None, Some("Confirmed title"));
                assert_eq!(state.title(), Some("Confirmed title"));
                assert_eq!(state.record().unwrap().thread, old.thread);
                continue;
            }
            match event {
                "exit" => state.report("pwsh", None, None, None),
                "switch" => state.report(
                    "codex",
                    Some("codex"),
                    Some(&Uuid::new_v4().to_string()),
                    None,
                ),
                _ => state.report(
                    "codex",
                    Some("codex"),
                    Some(&old.thread.unwrap().to_string()),
                    Some("New"),
                ),
            }
            assert!(state.title().is_none());
            if event == "exit" {
                assert!(state.record().is_none());
            }
            if event == "title" {
                assert_eq!(state.record().unwrap().title.as_deref(), Some("New"));
            }
        }
        let mut unstarted = Restore {
            pending: Some(seed()),
            ..Default::default()
        };
        assert!(unstarted.expire() && unstarted.record().is_none());
    }

    #[test]
    fn snapshot_records_the_server_id_and_never_the_registration_text() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        {
            let mut title = pane.title.lock().unwrap();
            title.restore.live = Some(seed());
            title.set_own_account(true);
        }
        assert!(pane.saved_agent().is_none());
        pane.title.lock().unwrap().set_command(Some(&fugue_protocol::AgentCommandRun {
            id: "cmd_team".into(), name: "Work".into(), state: "running".into(), ..Default::default()
        }));
        let saved = pane.saved_agent().unwrap();
        assert_eq!(saved.command_id.as_deref(), Some("cmd_team"));
        assert!(!serde_json::to_string(&saved).unwrap().contains("Work"));
        let (local, _wire) = TerminalPane::fixture_focus();
        local.restore_agent(&saved, None);
        assert!(local.saved_agent().is_none());
    }

    #[test]
    fn failed_reopen_survives_snapshot_after_the_notice_was_closed() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let id = Uuid::new_v4();
        let mut run = fugue_protocol::AgentCommandRun {
            id: "cmd_work".into(), agent: Some("codex".into()), state: "failed".into(),
            resume_id: Some(id.to_string()), permission_mode: Some("bypass".into()),
            ..Default::default()
        };
        pane.sample_run(Some(&run));
        assert!(pane.dismiss_command(&pane.failed_command().unwrap().0));
        let record = pane.saved_agent().unwrap();
        let request = record.registered_launch("block:restored").unwrap();
        assert_eq!(request["command_id"], "cmd_work");
        assert_eq!(request["resume_id"], id.to_string());
        assert_eq!(request["permission_mode"], "bypass");
        assert!(record.local_line().is_none());
        run.resume_id = Some("invalid".into());
        pane.sample_run(Some(&run));
        assert!(pane.saved_agent().is_none());
    }

    #[test]
    fn startup_keeps_mirrors_in_sync_and_user_typing_wins() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mirror = pane.mirror();
        let saved = seed();
        *pane.program_name.lock().unwrap() = "pwsh".into();
        pane.restore_agent(&saved, None);
        assert_eq!(mirror.program_title(), "移动端标题");
        mirror.write_input(b"x");
        crate::remote::runtime().block_on(async {
            tokio::time::timeout(Duration::from_secs(2), async {
                while pane.saved_agent().is_some() {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await
            .unwrap();
        });
        assert_eq!(pane.input_epoch(), 1);
        assert_eq!(pane.program_title(), "PowerShell");
        pane.restore_agent(&saved, None);
        assert!(pane.saved_agent().is_none());
    }
}
