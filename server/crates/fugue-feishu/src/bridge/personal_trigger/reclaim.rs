//! A trigger keeps its own terminal between turns. Closing the terminal must not
//! forget the thread, its receipts or the messages already handled.
use super::*;
use fugue_protocol::{BlockSnapshot, Phase};

fn busy(block: &BlockSnapshot) -> bool {
    block.starting
        || block.activity.as_ref().is_some_and(|a| {
            matches!(a.phase, Phase::Working | Phase::Blocked)
                || a.background.is_some()
                || a.prompt_pending.is_some()
                || a.answering_since_ms.is_some()
        })
        || block.statuses.values().any(|s| matches!(s.state, 1 | 3))
}

impl FeishuService {
    /// A trigger can itself span several agent turns. Sample the actual turn
    /// when its final reply is confirmed instead of estimating it from launch.
    pub(super) fn finish_trigger_tab(&self, run: &mut TriggerRun) {
        let Some(turn) = run.current().filter(|t| !t.active()) else { return };
        let ended = turn.updated_at_ms;
        if let Some(block) = self.bridge.get_block(&run.block_id) {
            run.finished_own_turn = Some(sync::own_turn(&block));
            run.idle_since_ms = (!self.trigger_tab_busy(&block)).then_some(ended);
        }
    }

    fn trigger_tab_busy(&self, block: &BlockSnapshot) -> bool {
        busy(block)
            || (block.exited.is_none()
                && block.agent.is_none()
                && self.bridge.block_is_interactive_shell(&block.block_id) == Some(false))
    }

    /// Trigger follow-ups also write user input. Compare only against the end of
    /// the last trigger, and remember a takeover even if the user has since left.
    pub(super) fn observe_trigger_owner(&self, run: &mut TriggerRun) {
        if let Some(block) = self.bridge.get_block(&run.block_id) {
            let input = self.bridge.block_last_user_input_ms(&run.block_id);
            self.observe_idle(run, &block, input, now_ms());
        }
    }

    fn observe_idle(&self, run: &mut TriggerRun, block: &BlockSnapshot, input: Option<i64>, now: i64) {
        let Some(turn) = run.current().filter(|t| !t.active()) else { return };
        let ended = turn.updated_at_ms;
        let own = sync::own_turn(block);
        // Older ledgers only have the turn at launch and the last update time.
        let baseline = run.finished_own_turn.unwrap_or_else(|| turn.baseline_own_turn.saturating_add(1));
        run.taken_over |= input.is_some_and(|at| at > ended) || own > baseline;
        let first = run.finished_own_turn.is_none();
        run.finished_own_turn.get_or_insert(own);
        if self.trigger_tab_busy(block) {
            run.idle_since_ms = None;
        } else {
            run.idle_since_ms.get_or_insert(if first { ended } else { now });
        }
    }

    /// Run on a blocking worker. Serialize the final check and removal with
    /// accept_trigger, so a follow-up either reserves this tab or creates a fresh one.
    pub(super) fn reclaim_trigger_tabs(&self, now: i64) {
        let state = &self.personal_trigger;
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        if !cfg.enabled || !settings.personal_trigger_enabled || state.shutting_down.load(Ordering::Acquire) {
            return;
        }
        let ttl = i64::from(settings.personal_trigger_idle_close_minutes.min(4320)) * 60_000;
        let limit = settings.personal_trigger_max_idle_tabs.min(50) as usize;
        let mut book = state.ledger.lock();
        let mut candidates = Vec::new();
        let mut retired = Vec::new();
        let mut changed = false;
        let Ledger { runs, managed_blocks, .. } = &mut *book;
        for (index, run) in runs.iter_mut().enumerate() {
            if run.block_id.is_empty()
                || !managed_blocks.contains_key(&run.block_id)
                || !self.is_personal_trigger_block(&run.block_id)
                || run.current().is_none()
                || run.stopping != 0
                || run.turns.iter().any(|t| t.active() || t.delivery_pending || t.delivery.try_lock().is_err())
            {
                continue;
            }
            let Some(block) = self.bridge.get_block(&run.block_id) else {
                retired.push(index);
                continue;
            };
            if run.taken_over || block.session_id != run.session_id || block.block_id != run.block_id {
                continue;
            }
            let input = self.bridge.block_last_user_input_ms(&run.block_id);
            let before = (run.taken_over, run.idle_since_ms, run.finished_own_turn);
            self.observe_idle(run, &block, input, now);
            changed |= before != (run.taken_over, run.idle_since_ms, run.finished_own_turn);
            let Some(since) = run.idle_since_ms else { continue };
            if run.taken_over || self.bridge.trigger_tab_viewed(&block) {
                continue;
            }
            candidates.push((since, index, block, input));
        }

        // Expired tabs form a prefix. Then remove the oldest excess tabs among
        // the survivors, breaking ties by the order of creation.
        candidates.sort_unstable_by_key(|(since, index, ..)| (*since, *index));
        let expired = candidates.partition_point(|(since, ..)| ttl != 0 && now.saturating_sub(*since) >= ttl);
        let excess = if limit == 0 { 0 } else { (candidates.len() - expired).saturating_sub(limit) };
        for (_, index, block, input) in candidates.into_iter().take(expired + excess) {
            if state.shutting_down.load(Ordering::Acquire) {
                break;
            }
            match self.bridge.close_idle_trigger_block(&block, input) {
                Ok(true) => retired.push(index),
                Ok(false) => {}
                Err(_) => tracing::warn!("Could not close an idle personal trigger tab"),
            }
        }
        for index in retired {
            let run = &mut runs[index];
            managed_blocks.remove(&run.block_id);
            state.managed_blocks.write().remove(&run.block_id);
            run.block_id.clear();
            run.session_token_sha256.clear();
            run.idle_since_ms = None;
            changed = true;
        }
        if changed {
            book.prune(now);
            if book.save().is_err() {
                tracing::warn!("Could not save personal trigger tab state");
            }
            state.bump();
        }
    }
}
