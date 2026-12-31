//! Who owns the bot, as the server records it: the owner recorded the first time someone the
//! app would trust acts (`ownerOpenID = …` in the app's launcher, `/share` and DM handling),
//! and an unpaired bot paired with its owner's conversation (`applyAutoPairIfNeeded`). The
//! Terminal app reads the server's owner and target from `feishu.status` (`pairing_revision`)
//! and keeps its settings in step.

use std::sync::atomic::Ordering;
use std::sync::Arc;

use tracing::{info, warn};

use crate::FeishuService;

impl FeishuService {
    /// Records `open_id` as the owner when none is recorded yet (the app's
    /// `if trimmedOwnerOpenID.isEmpty { ownerOpenID = … }`).
    pub(crate) fn record_owner_if_missing(&self, open_id: &str) {
        let open_id = open_id.trim();
        if open_id.is_empty() {
            return;
        }
        let saved = {
            let mut cfg = self.config.write();
            if !cfg.owner_open_id.trim().is_empty() {
                return;
            }
            cfg.owner_open_id = open_id.to_string();
            serde_json::to_vec_pretty(&*cfg)
        };
        info!("recorded the Feishu bot's owner");
        self.pairing_revision.fetch_add(1, Ordering::Relaxed);
        match saved {
            Ok(raw) => {
                if let Err(err) = fugue_conversations::private_file::write_private_file(&Self::config_path(&self.state_dir), &raw) {
                    warn!(error = %err, "could not save the Feishu settings with the new owner");
                }
            }
            Err(err) => warn!(error = %err, "could not encode the Feishu settings"),
        }
    }

    /// Moves when the server records an owner or pairs the bot with a conversation itself.
    pub fn pairing_revision(&self) -> u64 {
        self.pairing_revision.load(Ordering::Relaxed)
    }
}

/// What `pair_if_needed` did with an event that reached an unpaired bot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PairOutcome {
    /// The bot has a target already, or the event cannot pair it.
    NotNeeded,
    /// The bot paired with the event's conversation; a message that did it is used up.
    Paired,
    /// Pairing would make the sender the owner: only the Mac's user may allow that, so the
    /// event goes to the Terminal app (its owner question), or is refused with no app.
    NeedsConfirmation,
}

impl FeishuService {
    /// `applyAutoPairIfNeeded` for a bot with no target yet. With an owner recorded, the
    /// owner's event pairs the bot with its conversation (and a welcome card goes there). An
    /// event that would make its sender the owner needs the Mac user's answer, which only the
    /// Terminal app can ask for; without it the event pairs nothing (as the app refuses when it
    /// has no way to ask).
    pub(crate) async fn pair_if_needed(&self, event: &crate::inbound::FeishuInboundEvent) -> PairOutcome {
        let settings = self.auth_settings();
        if !settings.trimmed_target_id().is_empty() || !self.get_config().enabled {
            return PairOutcome::NotNeeded;
        }
        let Some(transition) = super::auth::evaluate_auto_pair_transition(event, &settings) else {
            return PairOutcome::NotNeeded;
        };
        if settings.trimmed_owner_open_id().is_empty() {
            if !self.app_inbound.is_subscribed() {
                warn!("refused owner pairing: no Terminal app to confirm it on this machine");
            } else {
                *self.asked_owner.lock() = Some(transition.owner_open_id.clone());
            }
            return PairOutcome::NeedsConfirmation;
        }
        let saved = {
            let mut cfg = self.config.write();
            if !cfg.receive_id.trim().is_empty() {
                return PairOutcome::NotNeeded;
            }
            cfg.receive_id = transition.target_id.clone();
            cfg.receive_id_type = transition.receive_id_type.raw().to_string();
            if cfg.owner_open_id.trim().is_empty() {
                cfg.owner_open_id = transition.owner_open_id.clone();
            }
            serde_json::to_vec_pretty(&*cfg)
        };
        self.pairing_revision.fetch_add(1, Ordering::Relaxed);
        if let Ok(raw) = saved {
            if let Err(err) = fugue_conversations::private_file::write_private_file(&Self::config_path(&self.state_dir), &raw) {
                warn!(error = %err, "could not save the Feishu settings after pairing");
            }
        }
        info!(target_type = transition.receive_id_type.raw(), "{}", transition.status_message);
        self.post_welcome_card(&transition.target_id, transition.receive_id_type.raw()).await;
        PairOutcome::Paired
    }

    /// `sendWelcomeCard`: the bot says it is ready where it was paired.
    async fn post_welcome_card(&self, receive_id: &str, receive_id_type: &str) {
        let cfg = self.get_config();
        let bound = self.topics.read().bindings().len();
        let bot = self.runtime.read().bot_identity.bot_open_id.clone();
        let mention = super::auth::resolved_mention_open_id(None, true, &self.auth_settings(), bot.as_deref());
        let card = super::cards::build_connection_ready_card_object(bound, mention.as_deref());
        if let Err(err) = self.messenger().post_card(&cfg, receive_id, receive_id_type, &card).await {
            warn!(error = %err, "could not post the welcome card after pairing");
        }
    }

    /// After a settings change: the Mac's user allowed the person the app asked about
    /// (`PairOutcome::NeedsConfirmation`), and the app stored them as the owner with a target.
    /// The bot says it is ready there.
    pub(crate) fn welcome_confirmed_owner(self: &Arc<Self>) {
        let cfg = self.get_config();
        {
            let mut asked = self.asked_owner.lock();
            if cfg.receive_id.trim().is_empty() || asked.is_none() {
                return;
            }
            if asked.take().as_deref() != Some(cfg.owner_open_id.trim()) {
                return;
            }
        }
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        let service = Arc::clone(self);
        tokio::spawn(async move { service.post_welcome_card(&cfg.receive_id, &cfg.receive_id_type).await });
    }
}
