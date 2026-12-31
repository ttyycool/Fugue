use super::*;
use crate::bridge::proactive::split_body_for_delivery;

pub(super) fn footer(s: &BridgeSettings) -> String {
    super::super::settings::normalize_send_as_user_footer(&s.send_as_user_footer)
        .ok()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| l("🤖 AI reply, for reference only"))
}

fn parts(text: &str, title: &str, post: bool, footer: &str) -> Vec<String> {
    let mut body = text.trim_end();
    while let Some(rest) = body.strip_suffix(footer) {
        body = rest.trim_end();
    }
    if body.trim().is_empty() || title.len() > 1024 {
        return vec![];
    }
    let suffix = format!("\n\n{footer}");
    let limit = 8000 - title.len() - suffix.len();
    let mut chunks = split_body_for_delivery(body, limit, post);
    if chunks.len() > 3 {
        chunks.truncate(3);
        let tail = format!("\n\n{}", l("Read the full response in the Fugue terminal."));
        let last = &mut chunks[2];
        while last.len() + tail.len() > limit {
            last.pop();
        }
        last.push_str(&tail);
    }
    for chunk in &mut chunks {
        while chunk.len() > limit {
            chunk.pop();
        }
        chunk.push_str(&suffix);
    }
    chunks
}

#[derive(PartialEq, Eq, Clone, Copy)]
pub(super) enum Kind {
    Progress,
    Final,
    Fallback,
    Blocked,
    Working,
    Failure,
    Stop,
}

impl Kind {
    fn explicit(self) -> bool {
        matches!(self, Self::Progress | Self::Final)
    }
    fn ends(self) -> bool {
        matches!(self, Self::Final | Self::Fallback | Self::Failure)
    }
}

// The first group reply opens the trigger's topic. Every chunk and notice
// requests that same delivery mode, including after a provider falls back to a quote.
fn in_thread(run: &TriggerRun) -> bool {
    run.chat_type != "p2p"
}

fn turn_failed(book: &mut Ledger, id: &str) {
    if let Some(r) = book.find_mut(id) {
        r.fail_current();
    }
}

fn refused() -> CliFailure {
    CliFailure::new("No active trigger for this terminal.", "permission_denied")
}

impl FeishuService {
    pub(in crate::bridge) async fn trigger_reply(
        self: &Arc<Self>,
        args: &Value,
        block: Option<&str>,
    ) -> Result<Value, CliFailure> {
        let block = block.filter(|b| self.is_personal_trigger_block(b)).ok_or_else(refused)?;
        let allowed = ["session_token", "trigger_id", "progress", "text", "title", "mode"];
        if !args.as_object().is_some_and(|m| m.keys().all(|k| allowed.contains(&k.as_str())))
            || args.get("progress").is_some_and(|v| !v.is_boolean())
            || args.get("mode").is_some_and(|v| v != "text" && v != "post")
        {
            return Err(refused());
        }
        let token = field(args, "session_token");
        if token.is_empty() {
            return Err(refused());
        }
        let sha = ledger::digest(token);
        let id = {
            let book = self.personal_trigger.ledger.lock();
            let run = book
                .runs
                .iter()
                .rev()
                .find(|r| {
                    r.block_id == block
                        && r.valid(now_ms())
                        && crate::web_shell::constant_time_eq(&sha, &r.session_token_sha256)
                })
                .ok_or_else(refused)?;
            let turn = run.current().ok_or_else(refused)?;
            if turn.status != Status::Running || args.get("trigger_id").is_some_and(|v| *v != turn.trigger_id) {
                return Err(refused());
            }
            turn.trigger_id.clone()
        };
        let kind = if args["progress"] == true { Kind::Progress } else { Kind::Final };
        let message_id =
            self.deliver(&id, kind, field(args, "text"), field(args, "title"), args["mode"] == "post", None).await?;
        Ok(json!({"status":"sent","message_id":message_id,"trigger_id":id}))
    }

    pub(super) async fn deliver(
        self: &Arc<Self>,
        id: &str,
        kind: Kind,
        text: &str,
        title: &str,
        post: bool,
        receipt: Option<TriggerTurn>,
    ) -> Result<String, CliFailure> {
        let state = &self.personal_trigger;
        let lock = state
            .ledger
            .lock()
            .find(id)
            .and_then(TriggerRun::current)
            .map(|t| t.delivery.clone())
            .ok_or_else(refused)?;
        let _guard = lock.lock().await;
        let s = BridgeSettings::from_config(&self.get_config());
        let pieces = parts(text, title, post, &footer(&s));
        if pieces.is_empty() {
            return Err(CliFailure::new("Provide a reply and a short title.", "bad_request"));
        }
        let run = state.ledger.lock().find(id).cloned().ok_or_else(refused)?;
        if self.trigger_host(&run).is_none() {
            return Err(refused());
        }
        let mut last = String::new();
        let thread = in_thread(&run);
        let count = pieces.len();
        for (index, body) in pieces.into_iter().enumerate() {
            let (request, reservation) = {
                let mut book = state.ledger.lock();
                let turn = book.turn_mut(id).ok_or_else(refused)?;
                if turn.reply_count >= 20 || (index == 0 && turn.reply_count as usize + count > 20) {
                    return Err(refused());
                }
                if kind != Kind::Stop {
                    if index == 0 && turn.delivery_pending
                        || !(turn.status == Status::Running
                            || kind == Kind::Failure && turn.status == Status::Preparing)
                        || !kind.explicit() && turn.explicit_reply_count > 0
                        || turn.final_reply_sent
                        || kind == Kind::Blocked && turn.blocked_notice_sent
                        || kind == Kind::Working && turn.working_notice_sent
                    {
                        return Err(refused());
                    }
                    if index == 0 && kind.explicit() {
                        turn.explicit_reply_count += 1;
                    }
                    turn.blocked_notice_sent |= kind == Kind::Blocked;
                    turn.working_notice_sent |= kind == Kind::Working;
                }
                let target = receipt.as_ref().unwrap_or(turn);
                let params = json!({"trigger_id":target.trigger_id,"idempotency_key":format!("{}-{}",target.trigger_id,turn.reply_count),
                    "provider_reply_ref":target.provider_reply_ref,"reply_in_thread":thread,
                    "payload":{"msg_type":if post{"post"}else{"text"},"title":title,"text":body}});
                // Reserve before I/O. Never replay an ambiguous delivery after restart.
                turn.reply_count += 1;
                if kind != Kind::Stop {
                    turn.updated_at_ms = now_ms();
                }
                if kind.ends() {
                    turn.delivery_pending = true;
                }
                (params, book.snapshot())
            };
            if reservation.commit().await.is_err() {
                if kind != Kind::Stop {
                    turn_failed(&mut state.ledger.lock(), id);
                    state.reclaim.notify_one();
                }
                return Err(refused());
            }
            if !state
                .ledger
                .lock()
                .find(id)
                .and_then(TriggerRun::current)
                .is_some_and(|t| kind == Kind::Stop || t.active())
            {
                return Err(refused());
            }
            let result = self.trigger_call(&run, "reply", request, 15).await.ok();
            // A confirmed quote (used_thread=false) is also a successful delivery.
            let sent = result
                .as_ref()
                .filter(|r| r["status"] == "sent")
                .map(|r| field(r, "message_id"))
                .filter(|v| !v.is_empty());
            let Some(msg) = sent else {
                if kind.ends() {
                    turn_failed(&mut state.ledger.lock(), id);
                    state.reclaim.notify_one();
                    self.reactions(run.clone(), false);
                }
                let save = state.ledger.lock().snapshot();
                let _ = save.commit().await;
                state.bump();
                return Err(CliFailure::new("Reply delivery could not be confirmed.", "internal_error"));
            };
            last = msg.into();
            let save = {
                let mut book = state.ledger.lock();
                book.sent_reply_ids.insert(last.clone(), now_ms());
                if let Some(r) = book.runs.iter_mut().find(|r| r.run_id == run.run_id) {
                    r.sent_reply_ids.push(last.clone());
                    if let Some(t) = r.turns.iter_mut().find(|t| t.trigger_id == id) {
                        if kind.ends() && index + 1 == count {
                            t.delivery_pending = false;
                            t.final_reply_sent = true;
                            if t.status != Status::Stopped {
                                t.status = if kind == Kind::Failure { Status::Failed } else { Status::Completed };
                                t.updated_at_ms = now_ms();
                            }
                        }
                    }
                }
                if kind.ends() && index + 1 == count {
                    if let Some(r) = book.find_mut(id) {
                        self.finish_trigger_tab(r);
                    }
                }
                book.prune(now_ms());
                book.snapshot()
            };
            save.commit().await.map_err(|_| refused())?;
        }
        if kind.ends()
            && state.ledger.lock().find(id).and_then(TriggerRun::current).is_some_and(|t| t.status != Status::Stopped)
        {
            self.reactions(run, kind != Kind::Failure);
        }
        state.bump();
        drop(_guard);
        if kind.ends() {
            state.reclaim.notify_one();
        }
        Ok(last)
    }

    pub(super) async fn react(&self, run: &TriggerRun, msg: &str, reaction: &str, op: &str) {
        let _ = self.trigger_call(run, "react", json!({"message_id":msg,"reaction":reaction,"op":op}), 5).await;
    }

    pub(super) fn reactions(self: &Arc<Self>, run: TriggerRun, done: bool) {
        let svc = self.clone();
        tokio::spawn(async move {
            let msg = &run.current().unwrap().trigger_message_id;
            svc.react(&run, msg, "OnIt", "delete").await;
            if done {
                svc.react(&run, msg, "DONE", "add").await;
            }
        });
    }

    pub(super) async fn stop_turn(self: &Arc<Self>, run: TriggerRun, receipt: TriggerTurn, previous: Status) {
        let turn = run.current().unwrap();
        let active = matches!(previous, Status::Preparing | Status::Running);
        if previous == Status::Running {
            let bridge = self.bridge.clone();
            let block = run.block_id.clone();
            let _ = tokio::task::spawn_blocking(move || {
                crate::agent_input::with_trigger_input(&block, || {
                    if bridge.app_server_thread(&block).is_some() {
                        let _ = bridge.app_server_interrupt(&block);
                    } else if bridge.get_block(&block).is_some_and(|b| b.exited.is_none()) {
                        let _ = crate::interrupt::interrupt(bridge, &block, b"\x03");
                    }
                });
            })
            .await;
        }
        if active {
            self.reactions(run.clone(), false);
        }
        let text = if active { l("Stopped.") } else { l("Already finished.") };
        let _ = self.deliver(&turn.trigger_id, Kind::Stop, &text, "", false, Some(receipt)).await;
        let mut book = self.personal_trigger.ledger.lock();
        if let Some(r) = book.runs.iter_mut().find(|r| r.run_id == run.run_id) {
            r.stopping = r.stopping.saturating_sub(1);
        }
        self.personal_trigger.reclaim.notify_one();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn suffix_is_mandatory_once_per_bounded_utf8_part() {
        let suffix = footer(&BridgeSettings::default());
        assert!(!suffix.is_empty());
        let text = format!("ok\n\n{suffix}\n{suffix}");
        assert_eq!(parts(&text, "", false, &suffix), [format!("ok\n\n{suffix}")]);
        let chunks = parts(&"🚀".repeat(10000), "title", true, &suffix);
        assert_eq!(chunks.len(), 3);
        assert!(chunks.iter().all(|s| s.ends_with(&suffix) && s.len() + 5 <= 8000));
    }

    #[test]
    fn only_direct_messages_use_quotes() {
        for (chat_type, is_thread_chat, expected) in
            [("group", false, true), ("group", true, true), ("p2p", false, false)]
        {
            let run = TriggerRun { chat_type: chat_type.into(), is_thread_chat, ..Default::default() };
            assert_eq!(in_thread(&run), expected);
        }
    }
}
