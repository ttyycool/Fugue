//! A prompt belongs to the agent and thread that were visible when editing
//! began. A shell taking over a block must never inherit a queued Enter.
pub(crate) mod commands;
pub(crate) mod dialog;
mod model;
pub(crate) mod queue;
pub(crate) mod side;
use super::*;
use serde_json::{json, Value};
use std::time::Duration;

#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub(crate) struct Agent {
    pub program: String,
    group: i32,
    thread: Option<Uuid>,
}

impl Agent {
    pub(crate) fn matches_handoff(&self, block: &Value) -> bool {
        let current = block["agent"]
            .as_str()
            .or_else(|| block["program_name"].as_str())
            .unwrap_or("");
        commands::cli(&crate::program::normalize(current)) == commands::cli(&self.program)
            && block["exited"].is_null()
            && (self.group <= 0 || block["foreground_group"].as_i64() == Some(self.group as i64))
            && self
                .thread
                .zip(
                    block["title"]
                        .as_str()
                        .and_then(super::transcript::full_thread_id),
                )
                .is_none_or(|(a, b)| a == b)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Failure {
    Changed,
    Gate,
    TooLong,
    Unconfirmed,
    UnsafePaste,
    Attachment,
    Handoff,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Hosted {
    pub thread: String,
    pub plan: bool,
    pub access: Option<fugue_agents::app_server::AccessMode>,
    pub speed: Option<String>,
    pub images: Vec<String>,
}
impl Hosted {
    pub(crate) fn request(
        &self,
        id: &str,
        prompt: Option<&str>,
        working: bool,
    ) -> (&'static str, Value) {
        let mut args = json!({"block_id":id,"expected_thread_id":self.thread});
        if let Some(text) = prompt {
            args["text"] = json!(text);
            if !self.images.is_empty() {
                args["images"] = json!(self.images);
            }
            // A turn can end after the transcript read. Do not silently start
            // a new turn without the selected policy when steering races it.
            args["mode"] = json!(if working && self.access.is_some() { "steer" } else { "auto" });
            if !working {
                if let Some(mode) = self.access {
                    args["access_mode"] = json!(mode);
                }
                if self.plan {
                    args["plan"] = json!(true);
                }
                if let Some(speed) = &self.speed {
                    args["speed"] = json!(speed);
                }
            }
            ("app_server.prompt", args)
        } else {
            ("app_server.interrupt", args)
        }
    }
    fn access_supported(&self, state: &Value, program: &str) -> bool {
        let meta = &state["composer"];
        self.access.is_none() || (meta["supports_access_mode"] == true
            && meta["thread_id"] == self.thread && meta["provider"] == commands::cli(program))
    }
    fn matches(&self, data: &Value) -> bool {
        data["source"] == "track_a_app_server"
            && data["conversation_id"] == self.thread
            && !self.thread.is_empty()
    }
}

fn waits_for_answer(snapshot: &Value) -> bool {
    snapshot["interstitial"].is_object()
        || snapshot["approval"].is_object()
        || (snapshot["pending_question"].is_object()
            && !snapshot["pending_question"]["picker_kind"]
                .as_str()
                .is_some_and(fugue_agents::codex_ask::is_async_picker))
}

impl TerminalPane {
    pub(crate) fn agent(&self) -> Option<Agent> {
        if self.exit.finished() {
            return None;
        }
        let program = self.program_name.lock().ok()?.clone();
        if !title::coding_agent(&program) {
            return None;
        }
        let title = self.title.lock().ok()?;
        Some(Agent {
            program: crate::program::normalize(&program),
            group: title.group,
            thread: super::transcript::full_thread_id(title.current_report()),
        })
    }

    // Run on the blocking executor, never while the workspace is locked.
    // None is the explicit Stop action. Once a write has been dispatched
    // even a timeout is ambiguous, so never fall back to a second write.
    pub(crate) fn agent_action(
        &self,
        agent: &Agent,
        epoch: u64,
        prompt: Option<&str>,
        target: Option<&Hosted>,
    ) -> std::result::Result<(), Failure> {
        let epoch = if prompt.is_some() && target.is_none() {
            self.close_before_prompt(agent, epoch)?
        } else {
            epoch
        };
        self.deliver(agent, epoch, prompt, None, target)
    }
    fn deliver(
        &self,
        agent: &Agent,
        epoch: u64,
        prompt: Option<&str>,
        switch: Option<&std::sync::atomic::AtomicBool>,
        target: Option<&Hosted>,
    ) -> std::result::Result<(), Failure> {
        use Failure::*;
        let current = || {
            self.accepts_input()
                && self.input_epoch() == epoch
                && self.agent().as_ref() == Some(agent)
        };
        if !current() {
            return Err(Changed);
        }
        let blocked = || {
            let frame = self.agents_frame(false);
            dialog::waiting(&agent.program, &frame.text)
                || (commands::cli(&agent.program) == "claude"
                    && side::Panel::parse(&frame).is_some())
        };
        let ready = || {
            switch
                .is_none_or(|active| active.load(Ordering::Acquire) && self.can_switch_model(agent))
        };
        if !ready() {
            return Err(Gate);
        }
        if let Some(text) = prompt {
            if text.trim().is_empty() {
                return Err(Changed);
            }
            if text.chars().count() > 32_000 {
                return Err(TooLong);
            }
        }
        let closed;
        let prompt = match prompt {
            Some(s) if switch.is_none() && commands::close_list(&agent.program, s) => {
                closed = format!("{} ", s.trim());
                Some(closed.as_str())
            }
            _ => prompt,
        };
        let server = match self.backend.lock().map_err(|_| Changed)?.as_ref() {
            Some(Backend::Server {
                client, block_id, ..
            }) if client.supports_submit_prompt() || client.supports_transcript() => {
                Some((client.clone(), block_id.clone()))
            }
            _ => None,
        };
        if target.is_some()
            && !server
                .as_ref()
                .is_some_and(|(client, _)| client.supports_transcript())
        {
            return Err(Changed);
        }
        if let Some((client, id)) = server {
            let block = json!({"block_id":id});
            let mut hosted = false;
            let mut working = false;
            if client.supports_transcript() {
                let mut query = block.clone();
                let check_access = switch.is_none() && target.is_some_and(|t| t.access.is_some())
                    && prompt.is_some_and(|s| !commands::terminal_command(&agent.program, s));
                if check_access {
                    query["composer"] = json!(true);
                }
                let state = client
                    .call_rpc("block.transcript", query)
                    .map_err(|_| Changed)?;
                if prompt.is_some() && waits_for_answer(&state) {
                    return Err(Gate);
                }
                hosted = state["source"] == "track_a_app_server";
                if target.is_some_and(|t| !t.matches(&state)
                    || check_access && !t.access_supported(&state, &agent.program)) {
                    return Err(Changed);
                }
                working = state["activity"] == "working";
                if switch.is_some()
                    && ((hosted && (target.is_none() || !client.supports_submit_prompt()))
                        || matches!(
                            state["activity"].as_str(),
                            Some("working" | "waiting_for_user")
                        ))
                {
                    return Err(Gate);
                }
            }
            let live = client
                .call_rpc("block.inspect", block.clone())
                .map_err(|_| Changed)?;
            let program = live["agent"]
                .as_str()
                .or_else(|| live["program_name"].as_str())
                .unwrap_or("");
            if !live["exited"].is_null()
                || crate::program::normalize(program) != agent.program
                || live["foreground_group"]
                    .as_i64()
                    .is_some_and(|g| agent.group > 0 && g != agent.group as i64)
                || agent
                    .thread
                    .zip(
                        live["title"]
                            .as_str()
                            .and_then(super::transcript::full_thread_id),
                    )
                    .is_some_and(|(a, b)| a != b)
                || !current()
            {
                return Err(Changed);
            }
            if !ready() {
                return Err(Gate);
            }
            // Settings are CLI commands even when its thread is hosted.
            // Only an ordinary message goes through the app-server.
            let cli_command = prompt.is_some_and(|s| commands::terminal_command(&agent.program, s));
            if hosted && cli_command && switch.is_none() {
                // Never fall back to a model prompt or send bytes into a
                // different thread if the verified submission is unavailable.
                if target.is_none() || !client.supports_submit_prompt() {
                    return Err(Changed);
                }
                if working {
                    return Err(Gate);
                }
            }
            if hosted && switch.is_none() && !cli_command {
                let Some(target) = target else {
                    return Err(Changed);
                };
                let (method, args) = target.request(&id, prompt, working);
                self.note_prompt_submission();
                return client
                    .call_rpc(method, args)
                    .map(|_| ())
                    .map_err(|_| Unconfirmed);
            }
            if blocked() {
                return Err(Gate);
            }
            if let Some(text) = prompt.filter(|_| client.supports_submit_prompt()) {
                let bracketed = self.bracketed();
                if !bracketed && self.paste_needs_confirmation(text) {
                    return Err(UnsafePaste);
                }
                self.note_prompt_submission();
                let mut args = json!({"block_id":id,"text":text,"bracketed":bracketed});
                if let Some(target) = target {
                    args["expected_thread_id"] = json!(target.thread);
                }
                let reply = client
                    .call_rpc("block.submit_prompt", args)
                    .map_err(|_| Unconfirmed)?;
                return if reply["submitted"] == true {
                    Ok(())
                } else {
                    Err(Unconfirmed)
                };
            }
        }
        if !current() {
            return Err(Changed);
        }
        if blocked() {
            return Err(Gate);
        }
        let Some(text) = prompt else {
            let key = if matches!(
                agent.program.as_str(),
                "codex" | "traex" | "trae" | "trae-cli" | "traecli"
            ) {
                b"\x1b"
            } else {
                b"\x03"
            };
            if !self.write_input_if_current(key, Some(epoch)) {
                return Err(Unconfirmed);
            }
            return Ok(());
        };
        // Direct PTYs and older hosts have no submit RPC. Do not allow
        // unbracketed multiline text to be interpreted as several commands.
        if self.paste_needs_confirmation(text) {
            return Err(UnsafePaste);
        }
        if !ready() {
            return Err(Gate);
        }
        if !self.paste_if_current(text, false, Some(epoch)) {
            return Err(Unconfirmed);
        }
        std::thread::sleep(Duration::from_millis(120));
        if switch.is_some_and(|active| {
            !active.load(Ordering::Acquire)
                || self.activity_phase().is_some_and(|p| {
                    matches!(
                        p,
                        fugue_protocol::Phase::Blocked | fugue_protocol::Phase::Working
                    )
                })
        }) || self.input_epoch() != epoch.wrapping_add(1)
            || self.agent().as_ref() != Some(agent)
            || blocked()
            || !self.write_input_if_current(b"\r", Some(epoch.wrapping_add(1)))
        {
            return Err(Unconfirmed);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hosted_images_are_only_sent_with_a_message() {
        let t = Hosted {
            thread: "session".into(),
            plan: false,
            access: None,
            images: vec!["C:/shot.png".into()],
            speed: None,
        };
        assert_eq!(
            t.request("block", Some("explain"), false).1["images"],
            json!(["C:/shot.png"])
        );
        assert!(t.request("block", None, false).1.get("images").is_none());
    }
    #[test]
    fn hosted_plan_only_applies_to_a_new_turn() {
        let target = Hosted {
            thread: "thread-a".into(),
            plan: true,
            access: None,
            images: vec!["diagram.png".into()],
            speed: Some("priority".into()),
        };
        let (_, start) = target.request("block", Some("propose steps"), false);
        assert_eq!(start, json!({
            "block_id":"block","expected_thread_id":"thread-a","mode":"auto",
            "text":"propose steps","plan":true,"images":["diagram.png"],"speed":"priority"
        }));
        for (text, working) in [(Some("follow up"), true), (None, false), (None, true)] {
            let (_, args) = target.request("block", text, working);
            assert!(args.get("plan").is_none());
            assert!(args.get("speed").is_none());
        }
    }
    #[test]
    fn hosted_access_and_plan_share_a_turn_and_never_modify_steer_or_stop() {
        let target = Hosted {
            thread: "main".into(),
            plan: true,
            access: Some(fugue_agents::app_server::AccessMode::ReadOnly),
            speed: None,
            images: Vec::new(),
        };
        let meta = json!({"composer":{"provider":"traex","thread_id":"main","supports_access_mode":true}});
        assert!(target.access_supported(&meta, "trae-cli"));
        assert!(!target.access_supported(&meta, "codex"));
        assert!(!target.access_supported(&json!({}), "traex"));
        let (_, start) = target.request("block", Some("review"), false);
        assert_eq!(start["access_mode"], "readOnly");
        assert_eq!(start["plan"], true);
        let (_, steer) = target.request("block", Some("prioritize this"), true);
        assert_eq!(steer["mode"], "steer");
        assert!(steer.get("access_mode").is_none());
        assert!(target.request("block", None, false).1.get("access_mode").is_none());
    }

    #[test]
    fn hosted_speed_only_on_new_turns_and_never_on_stop() {
        let mut target = Hosted {
            thread: "current".into(),
            plan: false,
            access: None,
            images: Vec::new(),
            speed: Some("priority".into()),
        };
        assert!(!target
            .matches(&json!({"source":"track_a_app_server","conversation_id":"replacement"})));
        assert!(!target.matches(&json!({"source":"track_a_codex","conversation_id":"current"})));
        assert!(target.matches(&json!({"source":"track_a_app_server","conversation_id":"current"})));
        let (method, params) = target.request("b", Some("hello"), false);
        assert_eq!(method, "app_server.prompt");
        assert_eq!(
            params,
            json!({"text":"hello","block_id":"b","expected_thread_id":"current","mode":"auto","speed":"priority"})
        );
        assert!(target
            .request("b", Some("follow up"), true)
            .1
            .get("speed")
            .is_none());
        let stop = target.request("b", None, false);
        assert_eq!(stop.0, "app_server.interrupt");
        assert_eq!(
            stop.1,
            json!({"block_id":"b","expected_thread_id":"current"})
        );
        target.speed = Some("default".into());
        assert_eq!(
            target.request("b", Some("next"), false).1["speed"],
            "default"
        );
    }
    #[test]
    fn direct_delivery_brackets_once_and_interruption_preserves_the_box() {
        let (p, mut wire) = TerminalPane::fixture_focus();
        let target = p.agent().unwrap();
        assert_eq!(
            p.agent_action(&target, p.input_epoch(), Some("一\n二"), None),
            Err(Failure::UnsafePaste)
        );
        p.fixture_output(b"\x1b[?2004h");
        p.agent_action(&target, p.input_epoch(), Some("一\n二"), None)
            .unwrap();
        p.agent_action(&target, p.input_epoch(), None, None)
            .unwrap();
        p.expect_input(
            &mut wire,
            &["\x1b[200~一\n二\x1b[201~".as_bytes(), b"\r", b"\x1b"],
        );
    }
    #[test]
    fn ignore_superseded_input_and_never_send_into_a_shell() {
        let (p, mut wire) = TerminalPane::fixture_focus();
        let target = p.agent().unwrap();
        let epoch = p.input_epoch();
        p.write_input(b"a");
        assert_eq!(
            p.agent_action(&target, epoch, Some("later"), None),
            Err(Failure::Changed)
        );
        *p.program_name.lock().unwrap() = "pwsh".into();
        assert_eq!(
            p.agent_action(&target, p.input_epoch(), Some("later"), None),
            Err(Failure::Changed)
        );
        assert!(p.agent().is_none());
        p.expect_input(&mut wire, &[b"a"]);
    }
    #[test]
    fn enter_cannot_answer_an_approval_dialog() {
        for key in ["approval", "interstitial", "pending_question"] {
            assert!(waits_for_answer(&json!({(key):{}})));
        }
        assert!(!waits_for_answer(
            &json!({"pending_question":{"picker_kind":"codex_async"}})
        ));
        assert!(!waits_for_answer(
            &json!({"approval":null,"interstitial":null})
        ));
    }
}
