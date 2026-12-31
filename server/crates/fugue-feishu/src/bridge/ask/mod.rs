//! Agent questions answered from Feishu (`FeishuBridgeAskCoordinator.swift`).
//!
//! Claude Code's AskUserQuestion and Antigravity's ask_question run a hook before the question
//! shows (`fugue __internal ask-hook`, the control socket's `ask_open`), and one after it is
//! answered (`ask_close`). The question itself comes in the hook's payload: what the agent hands
//! over, not what the terminal shows. For a terminal with a topic the bridge then posts an Ask
//! card under the topic's cards, and the question can be answered in either place:
//!
//! - in Feishu, with a button or the form of the card (`ask_quick`, `ask_submit`) or with a text
//!   reply: the card turns into "Answered" at once and the answer is typed into the agent's
//!   picker as keys;
//! - in the terminal: the hook after the tool (or the agent's Stop hook) turns the card into
//!   "Answered in Terminal", or "Cancelled" when the tool failed.
//!
//! The picker is only typed into. The screen is looked at for one thing, to wait until the
//! picker is up before the first key goes in; nothing on a card is copied from it.
//!
//! Asks live in memory: one per terminal, gone when it is settled, when the terminal's topic
//! ends, or when the server restarts (the card of a lost ask answers "no longer active").

pub mod card;
pub mod protocol;

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use tokio::time::Instant;

use self::card::{AskCardContext, AskResolution};
use self::protocol::{compute_picker_actions, AskAnswer, AskQuestion, PickerAction, PickerKind};
use super::settings::{effective_owner_open_id, BridgeSettings};
use super::sync::agent_display_name;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use crate::FeishuService;
use fugue_conversations::i18n::l;
use fugue_conversations::ServerBridge;

/// The pauses of typing an answer into a picker (the coordinator's `keystrokeDelaySeconds`,
/// `interQuestionDelaySeconds`, `screenPollIntervalSeconds`, the bridge's `submitEnterDelay` and
/// `scheduleDelayedSync`). Tests set them to zero.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AskTiming {
    /// After a key other than Enter.
    pub keystroke: Duration,
    /// After Enter, and after text that is not submitted: the picker moves to its next question.
    pub after_enter: Duration,
    /// Between two looks at the screen while waiting for the picker.
    pub screen_poll: Duration,
    /// Between typed text and the Enter that submits it.
    pub submit_enter: Duration,
    /// When the topic is synced again after an answer went in.
    pub syncs_after_answer: [Duration; 3],
}

impl Default for AskTiming {
    fn default() -> Self {
        Self {
            keystroke: Duration::from_millis(55),
            after_enter: Duration::from_millis(180),
            screen_poll: Duration::from_millis(60),
            submit_enter: Duration::from_millis(250),
            syncs_after_answer: [Duration::from_millis(450), Duration::from_millis(1250), Duration::from_millis(2600)],
        }
    }
}

impl AskTiming {
    /// No pauses and no waiting for the screen.
    pub fn immediate() -> Self {
        Self {
            keystroke: Duration::ZERO,
            after_enter: Duration::ZERO,
            screen_poll: Duration::ZERO,
            submit_enter: Duration::ZERO,
            syncs_after_answer: [Duration::ZERO; 3],
        }
    }

    /// When the Enter after submitted text goes: once the picker's field shows the text and the
    /// screen is still, never sooner than `submit_enter` (`agent_input`); at once without pauses.
    fn submit_timing(&self, text: &str) -> fugue_conversations::agent_input::SubmitTiming {
        if self.submit_enter.is_zero() {
            return fugue_conversations::agent_input::SubmitTiming::immediate();
        }
        fugue_conversations::agent_input::SubmitTiming { min_delay: self.submit_enter, ..fugue_conversations::agent_input::SubmitTiming::for_text(text) }
    }

    /// How long the picker is given after submitted text, counted from the text.
    fn after_submitted_text(&self) -> Duration {
        if self.after_enter.is_zero() {
            return Duration::ZERO;
        }
        (self.after_enter + Duration::from_millis(160)).max(Duration::from_millis(340))
    }
}

/// A question waiting for its answer (`PendingAsk`).
#[derive(Debug, Clone)]
pub(crate) struct PendingAsk {
    pub(crate) ask_id: String,
    pub(crate) block_id: String,
    pub(crate) picker: PickerKind,
    /// The agent's id of the tool call, when the hook gave one.
    pub(crate) call_id: Option<String>,
    pub(crate) context: AskCardContext,
    pub(crate) questions: Vec<AskQuestion>,
    /// The Ask card, once it is posted.
    pub(crate) card_message_id: Option<String>,
}

#[derive(Default)]
struct AskState {
    asks: HashMap<String, PendingAsk>,
    ask_by_block: HashMap<String, String>,
    ask_by_card: HashMap<String, String>,
    /// Calls answered in Feishu: the hook that follows the keys must not turn the card into
    /// "Answered in Terminal".
    feishu_settled_calls: HashMap<String, HashSet<String>>,
    /// Answers whose first key has not gone in yet: `(ask id, call id)` by block. An answer in
    /// the terminal that comes first calls the typing off.
    before_first_key: HashMap<String, (String, Option<String>)>,
    cancelled_deliveries: HashSet<String>,
}

impl AskState {
    fn remove(&mut self, ask_id: &str) -> Option<PendingAsk> {
        let removed = self.asks.remove(ask_id)?;
        if self.ask_by_block.get(&removed.block_id).map(String::as_str) == Some(ask_id) {
            self.ask_by_block.remove(&removed.block_id);
        }
        if let Some(card) = &removed.card_message_id {
            if self.ask_by_card.get(card).map(String::as_str) == Some(ask_id) {
                self.ask_by_card.remove(card);
            }
        }
        Some(removed)
    }

    fn active_on(&self, block_id: &str) -> Option<&PendingAsk> {
        self.ask_by_block.get(block_id).and_then(|id| self.asks.get(id))
    }
}

/// The asks of one service.
#[derive(Default)]
pub struct AskRuntime {
    state: Mutex<AskState>,
    timing: RwLock<AskTiming>,
}

fn normalized_call_id(call_id: Option<&str>) -> Option<String> {
    call_id.map(str::trim).filter(|id| !id.is_empty()).map(str::to_string)
}

fn toast(kind: &str, content: &str) -> Value {
    json!({ "toast": { "type": kind, "content": content } })
}

/// The bytes of a key the picker plans name (`deliverKey`).
fn key_bytes(name: &str) -> Vec<u8> {
    match name.trim().to_lowercase().as_str() {
        "enter" | "return" | "cr" => b"\r".to_vec(),
        "esc" | "escape" => b"\x1b".to_vec(),
        "tab" => b"\t".to_vec(),
        "space" => b" ".to_vec(),
        "backspace" => b"\x7f".to_vec(),
        "up" => b"\x1b[A".to_vec(),
        "down" => b"\x1b[B".to_vec(),
        "right" => b"\x1b[C".to_vec(),
        "left" => b"\x1b[D".to_vec(),
        other => other.as_bytes().to_vec(),
    }
}

fn block_is_live(bridge: &dyn ServerBridge, block_id: &str) -> bool {
    bridge.get_block(block_id).is_some_and(|block| block.exited.is_none())
}

impl FeishuService {
    /// The pauses of typing an answer (tests shorten them).
    #[doc(hidden)]
    pub fn set_ask_timing(&self, timing: AskTiming) {
        *self.ask.timing.write() = timing;
    }

    /// Whether the terminal has a question waiting for its answer (`hasActiveAsk`). The sync
    /// then leaves the turn's completion alone: the Ask card is the message that asks for the
    /// user, and the turn goes on once it is answered.
    pub fn has_active_ask(&self, block_id: &str) -> bool {
        self.ask.state.lock().ask_by_block.contains_key(block_id)
    }

    /// The Ask card's message id of the terminal's waiting question, once it is posted.
    #[doc(hidden)]
    pub fn active_ask_card(&self, block_id: &str) -> Option<String> {
        self.ask.state.lock().active_on(block_id).and_then(|ask| ask.card_message_id.clone())
    }

    // MARK: - The hooks (Claude Code, Antigravity)

    /// `ask_open`: the hook before an agent's question. False when the request cannot be a
    /// question (no agent, no questions); true otherwise, whether or not a card is posted
    /// (`LocalControl`'s `accepted`).
    pub fn ask_hook_open(self: &Arc<Self>, block_id: &str, agent: &str, call_id: Option<&str>, questions_json: &str) -> bool {
        if block_id.trim().is_empty() || agent.is_empty() {
            return false;
        }
        let Some(questions) = protocol::decode_questions_json(questions_json).filter(|q| !q.is_empty()) else {
            return false;
        };
        self.open_hook_ask(block_id, agent, call_id, questions);
        true
    }

    /// `handleIncomingHookOpen`: a card for the question when the terminal has a topic, the
    /// bridge is on and may type into terminals.
    fn open_hook_ask(self: &Arc<Self>, block_id: &str, agent: &str, call_id: Option<&str>, questions: Vec<AskQuestion>) {
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        if !cfg.enabled || cfg.app_id.trim().is_empty() || !settings.allow_inbound_control || questions.is_empty() {
            return;
        }
        let Some(binding) = self.topics.read().binding(block_id).cloned() else { return };
        let Some(ctx) = self.block_context(block_id).filter(|ctx| ctx.block.exited.is_none()) else { return };
        let call_id = normalized_call_id(call_id);

        let existing = {
            let state = self.ask.state.lock();
            match state.active_on(block_id) {
                // The same call again (PreToolUse and PermissionRequest both fire): one card.
                Some(active) if call_id.is_some() && active.call_id == call_id => return,
                active => active.map(|ask| ask.ask_id.clone()),
            }
        };
        // A new question while one waits: the earlier one was answered where the agent runs.
        if let Some(existing) = existing {
            self.settle_ask(&existing, AskResolution::AnsweredInTerminal(None));
        }

        let agent_name = match agent.to_lowercase().as_str() {
            "claude" => "Claude Code".to_string(),
            "agy" => "Antigravity".to_string(),
            "codex" => "Codex".to_string(),
            _ => agent_display_name(&ctx.block),
        };
        let owner = effective_owner_open_id(&cfg);
        let mention = binding.notify_open_id.clone().or((!owner.is_empty()).then_some(owner));
        let pending = PendingAsk {
            ask_id: uuid::Uuid::new_v4().to_string().to_lowercase(),
            block_id: block_id.to_string(),
            picker: PickerKind::resolve(agent),
            call_id,
            context: AskCardContext {
                agent_name,
                workspace_name: ctx.session_label().to_string(),
                tab_title: ctx.tab_title_text(),
                mention_open_id: mention,
            },
            questions,
            card_message_id: None,
        };
        {
            let mut state = self.ask.state.lock();
            state.ask_by_block.insert(pending.block_id.clone(), pending.ask_id.clone());
            state.asks.insert(pending.ask_id.clone(), pending.clone());
        }
        let service = Arc::clone(self);
        tokio::spawn(async move { service.post_ask_card(pending).await });
    }

    /// `openAndPostCard`: the topic's cards are brought up to date first, so the Ask card lands
    /// under what the agent said before it asked.
    async fn post_ask_card(&self, pending: PendingAsk) {
        let ask_id = pending.ask_id.clone();
        self.sync_block_now(&pending.block_id).await;
        if !self.ask.state.lock().asks.contains_key(&ask_id) {
            return;
        }
        let Some(binding) = self.topics.read().binding(&pending.block_id).cloned() else {
            self.ask.state.lock().remove(&ask_id);
            return;
        };
        let card = card::pending_card(&ask_id, &pending.questions, &pending.context).to_json_value();
        let message_id = self.send_session_card_with_retry(&binding, &card).await.filter(|id| !id.is_empty());

        let mut state = self.ask.state.lock();
        if !state.asks.contains_key(&ask_id) {
            // Settled while the card was on its way: it must not stay "Waiting for Answer".
            drop(state);
            if let Some(message_id) = message_id {
                let resolved = card::resolved_card(&pending.questions, &AskResolution::AnsweredInTerminal(None), &pending.context);
                self.patch_ask_card(message_id, resolved.to_json_value());
            }
            return;
        }
        match message_id {
            Some(message_id) => {
                state.ask_by_card.insert(message_id.clone(), ask_id.clone());
                if let Some(ask) = state.asks.get_mut(&ask_id) {
                    ask.card_message_id = Some(message_id);
                }
            }
            None => {
                state.remove(&ask_id);
            }
        }
    }

    /// `ask_close`: the hook after an agent's question (`handleIncomingHookClose`). The question
    /// was answered or cancelled where the agent runs, unless the answer was the one Feishu typed.
    pub fn ask_hook_close(&self, block_id: &str, call_id: Option<&str>, failed: bool, summary: Option<&str>) {
        let call_id = normalized_call_id(call_id);
        let ask_id = {
            let mut state = self.ask.state.lock();
            // An answer from Feishu whose keys have not started: the terminal was first.
            let calls_off = state
                .before_first_key
                .get(block_id)
                .is_some_and(|(_, pending_call)| call_id.is_none() || pending_call.is_none() || *pending_call == call_id);
            if calls_off {
                if let Some((ask, _)) = state.before_first_key.remove(block_id) {
                    state.cancelled_deliveries.insert(ask);
                }
            }
            // The hook that follows the keys Feishu's answer typed.
            if let Some(call) = &call_id {
                if let Some(settled) = state.feishu_settled_calls.get_mut(block_id) {
                    if settled.remove(call) {
                        if settled.is_empty() {
                            state.feishu_settled_calls.remove(block_id);
                        }
                        return;
                    }
                }
            }
            let Some(active) = state.active_on(block_id).filter(|ask| ask.picker != PickerKind::Codex) else { return };
            if let (Some(call), Some(active_call)) = (&call_id, &active.call_id) {
                if call != active_call {
                    return;
                }
            }
            active.ask_id.clone()
        };
        let summary = summary.map(str::to_string);
        self.settle_ask(&ask_id, if failed { AskResolution::Cancelled(None) } else { AskResolution::AnsweredInTerminal(summary) });
    }

    /// The agent's Stop hook (`handleAgentTurnStopped`): a turn that ended has no question open.
    pub fn ask_turn_stopped(&self, block_id: &str) {
        let ask_id = {
            let state = self.ask.state.lock();
            let Some(active) = state.active_on(block_id).filter(|ask| ask.picker != PickerKind::Codex) else { return };
            active.ask_id.clone()
        };
        self.settle_ask(&ask_id, AskResolution::AnsweredInTerminal(None));
    }

    // MARK: - The answer from Feishu

    /// Whether a card action is the Ask card's.
    pub(crate) fn is_ask_op(op: &str) -> bool {
        matches!(op, card::OP_QUICK | card::OP_SUBMIT | card::OP_PASSTHROUGH)
    }

    /// `handleCardAction`: a button or the form of an Ask card.
    pub(crate) fn handle_ask_card_action(self: &Arc<Self>, action: &FeishuInboundCardAction) -> Option<Value> {
        let value = |key: &str| action.value_map.get(key).map(|v| v.trim()).unwrap_or("");
        let op = value("op");
        let ask = {
            let state = self.ask.state.lock();
            let ask_id = match value("ask_id") {
                "" => state.ask_by_card.get(&action.open_message_id).cloned().unwrap_or_default(),
                id => id.to_string(),
            };
            state.asks.get(&ask_id).cloned()
        };
        let Some(ask) = ask else {
            return Some(toast("warning", &l("This question is no longer active.")));
        };
        let answer = match op {
            card::OP_PASSTHROUGH => {
                return Some(toast("info", &l("This question is already open in your Fugue terminal.")));
            }
            card::OP_QUICK => card::quick_answer(&ask.questions, action.value_map.get("opt_index").map(String::as_str)),
            card::OP_SUBMIT => card::parse_form_submission(&ask.questions, &action.form_value),
            _ => return None,
        };
        let Some(answer) = answer else {
            return Some(toast("warning", &l("Please select an option or enter an answer.")));
        };
        // Two clicks at once: the first one answered.
        Some(
            self.apply_answered_ask(ask, answer, Some(&action.open_message_id))
                .unwrap_or_else(|| toast("warning", &l("This question is no longer active."))),
        )
    }

    /// `tryConsumeTextReply`: the owner's text is the answer when it replies to an Ask card, or
    /// when the terminal's waiting question takes typed answers throughout.
    pub(crate) fn try_consume_ask_text_reply(self: &Arc<Self>, msg: &FeishuInboundMessage, block_id: Option<&str>) -> bool {
        let text = msg.text.trim();
        if text.is_empty() || text.starts_with('/') {
            return false;
        }
        let ask = {
            let state = self.ask.state.lock();
            let replied_to = msg.parent_id.as_deref().map(str::trim).filter(|id| !id.is_empty()).and_then(|id| state.ask_by_card.get(id));
            let ask_id = replied_to.cloned().or_else(|| {
                let ask = state.active_on(block_id?)?;
                let typed = !ask.questions.is_empty() && ask.questions.iter().all(|q| q.is_text_only || q.allow_custom_input);
                typed.then(|| ask.ask_id.clone())
            });
            ask_id.and_then(|id| state.asks.get(&id).cloned())
        };
        let Some(ask) = ask else { return false };
        let count = ask.questions.len();
        let customs = if count == 1 { vec![Some(text.to_string())] } else { vec![None; count] };
        let mut answer = AskAnswer::answered(vec![Vec::new(); count], customs);
        answer.freeform_reply = Some(text.to_string());
        self.apply_answered_ask(ask, answer, None).is_some()
    }

    /// `applyAnsweredAsk`: the card says "Answered" at once (in the callback's own reply when a
    /// card action brought the answer) and the keys follow. None when the question was settled
    /// meanwhile: an answer is typed once.
    fn apply_answered_ask(self: &Arc<Self>, ask: PendingAsk, answer: AskAnswer, callback_message_id: Option<&str>) -> Option<Value> {
        let removed = {
            let mut state = self.ask.state.lock();
            let removed = state.remove(&ask.ask_id)?;
            if let Some(call) = &removed.call_id {
                state.feishu_settled_calls.entry(removed.block_id.clone()).or_default().insert(call.clone());
            }
            removed
        };
        let resolved = self.show_settled(removed, &AskResolution::AnsweredInFeishu(answer.clone()), callback_message_id);
        let service = Arc::clone(self);
        tokio::spawn(async move { service.deliver_ask_answer(ask, answer).await });
        let mut reply = toast("success", &l("Answer submitted."));
        reply["card"] = json!({ "type": "raw", "data": resolved });
        Some(reply)
    }

    /// `deliverTUIPickerAnswer`: types the answer into the agent's picker.
    async fn deliver_ask_answer(self: Arc<Self>, ask: PendingAsk, answer: AskAnswer) {
        if !block_is_live(self.bridge.as_ref(), &ask.block_id) {
            return;
        }
        let actions = compute_picker_actions(ask.picker, &ask.questions, &answer);
        self.ask.state.lock().before_first_key.insert(ask.block_id.clone(), (ask.ask_id.clone(), ask.call_id.clone()));
        let typed = self.type_picker_actions(&ask, actions).await;
        {
            let mut state = self.ask.state.lock();
            if state.before_first_key.get(&ask.block_id).is_some_and(|(id, _)| *id == ask.ask_id) {
                state.before_first_key.remove(&ask.block_id);
            }
            state.cancelled_deliveries.remove(&ask.ask_id);
        }
        if typed {
            // The agent goes on with the answer: its cards follow without waiting for the next pass.
            for delay in self.ask.timing.read().syncs_after_answer {
                let service = Arc::clone(&self);
                let block_id = ask.block_id.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(delay).await;
                    service.sync_block_now(&block_id).await;
                });
            }
        }
    }

    /// Whether every step went in. Stops when the terminal is gone, and before the first key
    /// when the question was answered in the terminal meanwhile.
    async fn type_picker_actions(&self, ask: &PendingAsk, actions: Vec<PickerAction>) -> bool {
        let timing = *self.ask.timing.read();
        let called_off = |sent_any_key: bool| !sent_any_key && self.ask.state.lock().cancelled_deliveries.contains(&ask.ask_id);
        let first_key = |sent_any_key: &mut bool| {
            if !*sent_any_key {
                *sent_any_key = true;
                let mut state = self.ask.state.lock();
                if state.before_first_key.get(&ask.block_id).is_some_and(|(id, _)| *id == ask.ask_id) {
                    state.before_first_key.remove(&ask.block_id);
                }
            }
        };
        let pause = |duration: Duration| async move {
            if !duration.is_zero() {
                tokio::time::sleep(duration).await;
            }
        };
        let mut sent_any_key = false;
        for action in actions {
            if !block_is_live(self.bridge.as_ref(), &ask.block_id) || called_off(sent_any_key) {
                return false;
            }
            match action {
                PickerAction::WaitForScreen { tokens, timeout_ms } => {
                    self.wait_for_picker(ask, &tokens, timeout_ms, sent_any_key, timing.screen_poll).await;
                }
                PickerAction::Key(name) => {
                    first_key(&mut sent_any_key);
                    let _ = self.bridge.write_block(&ask.block_id, &key_bytes(&name));
                    let is_enter = matches!(name.trim().to_lowercase().as_str(), "enter" | "return" | "cr");
                    pause(if is_enter { timing.after_enter } else { timing.keystroke }).await;
                }
                PickerAction::Text { text, submit } => {
                    first_key(&mut sent_any_key);
                    if submit && !text.is_empty() {
                        // Enter once the field shows the text (`agent_input`): after a fixed pause
                        // an agent that reads its input late gets both at once, a paste.
                        let bridge = Arc::clone(&self.bridge);
                        let (block_id, submit_timing) = (ask.block_id.clone(), timing.submit_timing(&text));
                        let typed = tokio::task::spawn_blocking(move || {
                            fugue_conversations::agent_input::type_and_submit(bridge.as_ref(), &block_id, &text, &submit_timing)
                        })
                        .await;
                        if !matches!(typed, Ok(Ok(_))) {
                            return false;
                        }
                        pause(timing.after_submitted_text().saturating_sub(timing.submit_enter)).await;
                    } else if submit {
                        let _ = self.bridge.write_block(&ask.block_id, b"\r");
                        pause(timing.after_submitted_text()).await;
                    } else {
                        if !text.is_empty() {
                            let _ = self.bridge.write_block(&ask.block_id, text.as_bytes());
                        }
                        pause(timing.after_enter).await;
                    }
                }
            }
        }
        true
    }

    /// `waitForViewportTokens`: waits until the picker shows one of its own words, so the first
    /// key is not typed into the agent's stream. The screen is only searched, never copied.
    async fn wait_for_picker(&self, ask: &PendingAsk, tokens: &[String], timeout_ms: u64, sent_any_key: bool, poll: Duration) {
        if tokens.is_empty() || timeout_ms == 0 {
            return;
        }
        let tokens: Vec<String> = tokens.iter().map(|t| t.to_lowercase()).collect();
        let deadline = Instant::now() + Duration::from_millis(timeout_ms);
        loop {
            if !block_is_live(self.bridge.as_ref(), &ask.block_id) {
                return;
            }
            if !sent_any_key && self.ask.state.lock().cancelled_deliveries.contains(&ask.ask_id) {
                return;
            }
            let screen = self.bridge.capture_viewport(&ask.block_id, false).unwrap_or_default().to_lowercase();
            if tokens.iter().any(|token| screen.contains(token)) {
                return;
            }
            if poll.is_zero() || Instant::now() >= deadline {
                return;
            }
            tokio::time::sleep(poll).await;
        }
    }

    // MARK: - Settling

    /// The terminal's topic ended or its session was cleared (`handlePaneClearedOrClosed`).
    pub(crate) fn ask_block_cleared_or_closed(&self, block_id: &str) {
        let ask_id = {
            let mut state = self.ask.state.lock();
            state.feishu_settled_calls.remove(block_id);
            if let Some((ask, _)) = state.before_first_key.remove(block_id) {
                state.cancelled_deliveries.insert(ask);
            }
            state.ask_by_block.get(block_id).cloned()
        };
        if let Some(ask_id) = ask_id {
            self.settle_ask(&ask_id, AskResolution::Cancelled(None));
        }
    }

    /// Every waiting question is cancelled (`resetAll`): the bridge was switched off.
    pub(crate) fn ask_reset_all(&self) {
        let ask_ids: Vec<String> = self.ask.state.lock().asks.keys().cloned().collect();
        for ask_id in ask_ids {
            self.settle_ask(&ask_id, AskResolution::Cancelled(None));
        }
        let mut state = self.ask.state.lock();
        state.feishu_settled_calls.clear();
        state.before_first_key.clear();
        state.cancelled_deliveries.clear();
    }

    /// The ask is over; its card says how.
    fn settle_ask(&self, ask_id: &str, resolution: AskResolution) {
        let removed = self.ask.state.lock().remove(ask_id);
        if let Some(removed) = removed {
            self.show_settled(removed, &resolution, None);
        }
    }

    /// `settleAskAndBuildCard`'s card: how a settled ask ended. It is returned for a card
    /// callback to carry, whose card then needs no update of its own (`skip_update_of`).
    fn show_settled(&self, settled: PendingAsk, resolution: &AskResolution, skip_update_of: Option<&str>) -> Value {
        let resolved = card::resolved_card(&settled.questions, resolution, &settled.context).to_json_value();
        if let Some(message_id) = settled.card_message_id.filter(|id| !id.is_empty() && Some(id.as_str()) != skip_update_of) {
            self.patch_ask_card(message_id, resolved.clone());
        }
        resolved
    }

    /// `patchCardBestEffort`.
    fn patch_ask_card(&self, message_id: String, card: Value) {
        // Outside the runtime (a setting saved by a test) there is no card to update either.
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let messenger = self.messenger();
        let cfg = self.get_config();
        runtime.spawn(async move {
            if let Err(err) = messenger.patch_card(&cfg, &message_id, &card).await {
                tracing::warn!(error = %err, "updating an Ask card failed");
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_are_the_bytes_a_terminal_sends() {
        assert_eq!(key_bytes("enter"), b"\r");
        assert_eq!(key_bytes(" Down "), b"\x1b[B");
        assert_eq!(key_bytes("up"), b"\x1b[A");
        assert_eq!(key_bytes("space"), b" ");
        assert_eq!(key_bytes("esc"), b"\x1b");
        assert_eq!(key_bytes("2"), b"2");
    }

    #[test]
    fn submitted_text_is_given_time_to_land_before_the_next_key() {
        let timing = AskTiming::default();
        assert_eq!(timing.after_submitted_text(), Duration::from_millis(340));
        assert!(timing.after_submitted_text() > timing.submit_enter);
        assert_eq!(AskTiming::immediate().after_submitted_text(), Duration::ZERO);
    }

    #[test]
    fn an_ask_is_found_by_its_terminal_and_its_card_until_it_is_removed() {
        let mut state = AskState::default();
        let ask = PendingAsk {
            ask_id: "a1".into(),
            block_id: "block:1".into(),
            picker: PickerKind::Claude,
            call_id: Some("toolu_1".into()),
            context: AskCardContext::default(),
            questions: Vec::new(),
            card_message_id: Some("om_1".into()),
        };
        state.ask_by_block.insert("block:1".into(), "a1".into());
        state.ask_by_card.insert("om_1".into(), "a1".into());
        state.asks.insert("a1".into(), ask);
        assert_eq!(state.active_on("block:1").map(|a| a.ask_id.as_str()), Some("a1"));
        assert!(state.remove("a1").is_some());
        assert!(state.active_on("block:1").is_none());
        assert!(state.ask_by_card.is_empty());
        assert!(state.remove("a1").is_none());
        assert_eq!(normalized_call_id(Some("  ")), None);
        assert_eq!(normalized_call_id(Some(" c ")).as_deref(), Some("c"));
    }
}
