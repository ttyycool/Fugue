//! A trigger keeps its terminal between turns. Inspect processes and close PTYs on
//! the blocking pool, outside the ledger lock. A per-run gate covers the final close.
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

impl TriggerRun {
    fn available(&self) -> bool {
        !self.block_id.is_empty()
            && self.stopping == 0
            && self.current().is_some()
            && !self.turns.iter().any(|t| t.active() || t.delivery_pending || t.delivery.try_lock().is_err())
    }

    fn observe_owner(&mut self, block: &BlockSnapshot, input: Option<i64>) {
        let Some(turn) = self.current().filter(|t| !t.active()) else { return };
        let baseline = self.finished_own_turn.unwrap_or_else(|| turn.baseline_own_turn.saturating_add(1));
        self.taken_over |= input.is_some_and(|at| at >= turn.updated_at_ms)
            || (!self.awaiting_idle && sync::own_turn(block) > baseline)
            || self.session_id != block.session_id
            || (!self.window_id.is_empty() && self.window_id != block.window_id);
    }

    fn observe_idle(&mut self, block: &BlockSnapshot, input: Option<i64>, working: bool, single: bool, now: i64) {
        self.observe_owner(block, input);
        self.taken_over |= !single;
        if self.taken_over {
            return;
        }
        if self.window_id.is_empty() {
            self.window_id = block.window_id.clone();
        }
        let turn = self.current().unwrap();
        let own = sync::own_turn(block);
        let ended = turn.updated_at_ms;
        // A very fast reply can arrive before the first working report. Allow the
        // activity machine to catch up before using a later turn as evidence of takeover.
        let settling = self.awaiting_idle
            && own <= turn.baseline_own_turn
            && block.activity.is_some()
            && now.saturating_sub(ended) < 1500;
        if working || settling {
            self.idle_since_ms = None;
            self.finished_own_turn = None;
            self.awaiting_idle = true;
        } else {
            let legacy = !self.awaiting_idle && self.finished_own_turn.is_none();
            self.idle_since_ms.get_or_insert(if legacy { ended } else { now });
            self.finished_own_turn.get_or_insert(own);
            self.awaiting_idle = false;
        }
    }

    fn idle_state(&self) -> (bool, Option<i64>, Option<u64>, bool, bool) {
        (self.taken_over, self.idle_since_ms, self.finished_own_turn, self.awaiting_idle, self.window_id.is_empty())
    }
}

impl Ledger {
    fn idle_run(&mut self, id: &str, block: &str) -> Option<&mut TriggerRun> {
        if !self.managed_blocks.contains_key(block) {
            return None;
        }
        self.find_mut(id).filter(|r| r.block_id == block && r.available())
    }
}

impl FeishuService {
    /// No process probes on the reply path. A busy agent may wake up again to
    /// finish background work, so anchor its turn only after it settles.
    pub(super) fn finish_trigger_tab(&self, run: &mut TriggerRun) {
        let Some(turn) = run.current().filter(|t| !t.active()) else { return };
        let ended = turn.updated_at_ms;
        let baseline = turn.baseline_own_turn;
        run.awaiting_idle = true;
        run.finished_own_turn = None;
        run.idle_since_ms = None;
        if let Some(block) = self.bridge.get_block(&run.block_id) {
            let own = sync::own_turn(&block);
            if !busy(&block) && (block.activity.is_none() || own > baseline) {
                run.finished_own_turn = Some(own);
                run.idle_since_ms = Some(ended);
                run.awaiting_idle = false;
            }
        }
    }

    pub(super) fn observe_trigger_owner(&self, run: &mut TriggerRun, block: &BlockSnapshot) {
        run.observe_owner(block, self.bridge.block_last_user_input_ms(&run.block_id));
        run.taken_over |= !self.bridge.trigger_tab_is_single(block);
    }

    fn retire_trigger_tab(&self, book: &mut Ledger, id: &str, block: &str) {
        let Some(run) = book.find_mut(id).filter(|r| r.block_id == block) else { return };
        run.block_id.clear();
        run.session_token_sha256.clear();
        run.idle_since_ms = None;
        book.managed_blocks.remove(block);
        self.personal_trigger.managed_blocks.write().remove(block);
    }

    pub(super) fn reclaim_trigger_tabs(&self, now: i64) {
        let state = &self.personal_trigger;
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        if !cfg.enabled || !settings.personal_trigger_enabled || state.shutting_down.load(Ordering::Acquire) {
            return;
        }
        let ttl = i64::from(settings.personal_trigger_idle_close_minutes.min(4320)) * 60_000;
        let limit = settings.personal_trigger_max_idle_tabs.min(50) as usize;
        let targets: Vec<_> = {
            let book = state.ledger.lock();
            book.runs
                .iter()
                .filter(|r| r.available() && book.managed_blocks.contains_key(&r.block_id))
                .map(|r| (r.current().unwrap().trigger_id.clone(), r.block_id.clone()))
                .collect()
        };
        let mut candidates = Vec::new();
        let mut changed = false;
        for (id, key) in targets {
            if !self.is_personal_trigger_block(&key) {
                continue;
            }
            let Some(block) = self.bridge.get_block(&key) else {
                let mut book = state.ledger.lock();
                if book.idle_run(&id, &key).is_some() {
                    self.retire_trigger_tab(&mut book, &id, &key);
                    changed = true;
                }
                continue;
            };
            let single = self.bridge.trigger_tab_is_single(&block);
            let working = busy(&block)
                || (block.exited.is_none()
                    && block.agent.is_none()
                    && self.bridge.block_is_interactive_shell(&key) == Some(false));
            let viewed = self.bridge.trigger_tab_viewed(&block);
            let input = self.bridge.block_last_user_input_ms(&key);
            let mut book = state.ledger.lock();
            let Some(run) = book.idle_run(&id, &key) else { continue };
            let before = run.idle_state();
            run.observe_idle(&block, input, working, single, now);
            changed |= before != run.idle_state();
            if let Some(since) = run.idle_since_ms.filter(|_| !run.taken_over && !viewed) {
                candidates.push((since, id, block, input));
            }
        }

        // Stable sort preserves creation order for tabs that finished together.
        candidates.sort_by_key(|c| c.0);
        let expired = candidates.partition_point(|(since, ..)| ttl != 0 && now.saturating_sub(*since) >= ttl);
        let excess = if limit == 0 { 0 } else { (candidates.len() - expired).saturating_sub(limit) };
        for (since, id, block, input) in candidates.into_iter().take(expired + excess) {
            let cfg = self.get_config();
            let current = BridgeSettings::from_config(&cfg);
            if state.shutting_down.load(Ordering::Acquire)
                || !cfg.enabled
                || !current.personal_trigger_enabled
                || current.personal_trigger_max_idle_tabs != settings.personal_trigger_max_idle_tabs
                || current.personal_trigger_idle_close_minutes != settings.personal_trigger_idle_close_minutes
            {
                break;
            }
            let _gate = {
                let mut book = state.ledger.lock();
                let Some(run) = book.idle_run(&id, &block.block_id) else { continue };
                if run.taken_over || run.idle_since_ms != Some(since) {
                    continue;
                }
                let Ok(gate) = run.closing.clone().try_lock_owned() else { continue };
                gate
            };
            match self.bridge.close_idle_trigger_block(&block, input) {
                Ok(true) => {
                    self.retire_trigger_tab(&mut state.ledger.lock(), &id, &block.block_id);
                    changed = true;
                }
                Ok(false) => {
                    // A focus change only defers closing. A changed layout permanently
                    // transfers the tab to the user, even if it is put back later.
                    if let Some(live) = self.bridge.get_block(&block.block_id) {
                        if live.window_id != block.window_id
                            || live.session_id != block.session_id
                            || !self.bridge.trigger_tab_is_single(&live)
                        {
                            if let Some(run) = state.ledger.lock().find_mut(&id) {
                                run.taken_over = true;
                                changed = true;
                            }
                        }
                    }
                }
                Err(_) => tracing::warn!("Could not close an idle personal trigger tab"),
            }
        }
        if changed {
            let save = {
                let mut book = state.ledger.lock();
                book.prune(now);
                book.snapshot()
            };
            if save.write().is_err() {
                tracing::warn!("Could not save personal trigger tab state");
            }
            state.bump();
        }
    }
}
