//! A message the agent sends itself while it works on a turn (`fugue feishu send` into its own
//! topic or flat group): the card it was writing is closed above the message, and what it writes
//! next goes into a new one below (`FeishuBridgeSyncEngine.sealStreamAfterProactiveSend`).
//! Otherwise the end of the turn would go into the card above the message or, with finished cards
//! sent again, everything before the message would move below it.

use super::super::messenger::MessageTarget;
use super::super::proactive::TargetResolution;
use super::*;

/// How long a message waits for a sync of its topic to finish. It is sent anyway: the CLI waits
/// 30 seconds for it.
const LOCK_TIMEOUT: Duration = Duration::from_secs(5);

impl FeishuService {
    /// `targetsBoundConversation`: the message goes where the cards of the block's topic are, its
    /// thread or its flat group. Another chat, the group around the thread or a thread the topic
    /// was in before is somewhere else.
    pub(crate) fn sends_among_cards(&self, block_id: &str, to: &TargetResolution) -> bool {
        let topics = self.topics.read();
        let Some(binding) = topics.binding(block_id) else { return false };
        let root = &binding.root_message_id;
        let flat = binding.layout_for_root(root) == SessionLayout::Flat;
        let its_chat = || {
            let cfg = self.get_config();
            let chat = match binding.chat_id_for_root(root).filter(|c| !c.is_empty()) {
                Some(chat) => chat.to_string(),
                None if binding.chat_type_for_root(root) == Some("p2p") && !cfg.owner_open_id.trim().is_empty() => cfg.owner_open_id,
                None => cfg.receive_id,
            };
            chat.trim().to_string()
        };
        match &to.target {
            MessageTarget::Reply { message_id, in_thread: true } => !flat && message_id == root,
            MessageTarget::Reply { message_id, in_thread: false } => {
                flat && (binding.matches_message_id(message_id) || to.resolved_chat_id.as_ref().is_some_and(|chat| *chat == its_chat()))
            }
            MessageTarget::TopLevel { receive_id, .. } => flat && *receive_id == its_chat(),
        }
    }

    /// Before such a message: takes the block's topic, and brings its cards up to what the agent
    /// has written, which belongs above the message. False when the topic is busy, or topics are off.
    pub(crate) async fn hold_cards_for_message(&self, block_id: &str) -> bool {
        if !self.get_config().enabled {
            return false;
        }
        let Some(ctx) = self.block_context(block_id) else { return false };
        if !self.sync.locks.wait_for_idle_and_lock(block_id, "own_message", Some(LOCK_TIMEOUT)).await {
            return false;
        }
        let existing = self.topics.read().binding(block_id).cloned();
        if let Some(existing) = existing {
            if let Err(err) = self.sync_bound(&ctx, existing, true).await {
                warn!(block = %block_id, error = %err, "Feishu sync of a topic failed");
            }
        }
        true
    }

    /// After it: the messages that went out (`sent`) are the topic's own, as its cards are, so that
    /// a reply to one reaches the terminal; the card above them is closed, and the topic let go.
    pub(crate) async fn release_cards_after_message(&self, block_id: &str, sent: &[String]) {
        if !sent.is_empty() {
            let binding = self.topics.read().binding(block_id).cloned();
            if let Some(mut binding) = binding {
                sent.iter().for_each(|id| binding.append_historical_card_id(id));
                let mut topics = self.topics.write();
                topics.set_binding(binding);
                topics.flush();
            }
            self.close_card_above_message(block_id).await;
        }
        self.sync.locks.unlock(block_id);
    }

    async fn close_card_above_message(&self, block_id: &str) {
        let Some(mut binding) = self.topics.read().binding(block_id).cloned() else { return };
        let mut ps = self.sync.pane(block_id);
        // Only a turn under way goes on after the message. The card of a finished turn takes
        // nothing more anyway, one that waits for the user goes on asking, and one that did not
        // take all its text (`last_synced`) still has to.
        if binding.activity_state != TopicActivityState::Working || ps.finished_card.is_some() || ps.last_synced.is_none() {
            return;
        }
        let Some(buffer) = ps.buffer.as_mut() else { return };
        if let Some(card) = buffer.segment_card_ids.last().cloned() {
            // A card with nothing on it yet waits for the turn's first words.
            if buffer.shows_no_text(&card) {
                return;
            }
            self.patch_closed_card(&binding, buffer, &card).await;
            let written = buffer.all_lines();
            buffer.rebaseline_to_current_history(&written);
        }
        ps.last_observed_turn_text = Some(String::new());
        ps.last_synced = None;
        ps.last_patch_time = Some(Utc::now());
        // No card: the turn goes on below the message, or ends with it (`sync_bound`).
        binding.streaming_message_id = String::new();
        binding.last_updated_at = Utc::now();
        shown::set_last_card(&mut ps, &mut binding, LastCard::Done);
        self.sync.put_pane(block_id, ps);
        let mut topics = self.topics.write();
        if topics.binding(block_id).is_some_and(|b| b.root_message_id == binding.root_message_id) {
            topics.set_binding(binding);
            topics.flush();
        }
    }

    /// The card as it is, only closed.
    async fn patch_closed_card(&self, binding: &TopicBinding, buffer: &TerminalStreamBuffer, card: &str) {
        let Some(shown) = buffer.last_sent_payload_by_card_id.get(card).and_then(|s| parse_segment_payload_signature(s)) else { return };
        let cfg = self.get_config();
        let closed = SegmentCard {
            agent_name: &binding.agent_name,
            tab_title: &binding.tab_title,
            display_path: &binding.display_path,
            state: TopicActivityState::Done,
            text: &shown.terminal_text,
            index: shown.segment_index.max(1) as usize,
            sealed: true,
            pending_prompt: None,
            block_id: &binding.block_id,
            allow_inbound: BridgeSettings::from_config(&cfg).allow_inbound_control,
            mention: shown.mention_open_id.as_deref(),
            footer: None,
            question: None,
        };
        if let Err(err) = self.patch_session_card(&cfg, &binding.block_id, card, &closed.card(display_options(&cfg), None)).await {
            warn!(card = %card, error = %err, "failed to close the card above the agent's own message");
        }
    }
}
