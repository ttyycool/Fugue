//! One operation at a time per terminal block: the port of the app's `waitForPaneIdleAndLock`,
//! `lockPane`, `unlockPane` and `describePaneLockHolder` (`FeishuTopicStore.swift`).
//!
//! The app polled every 25 ms on the main actor; here a waiter sleeps until a block is released
//! (or its timeout or the slow-wait warning comes). A cancelled wait is a dropped future: it
//! never takes the block, as the app's cancelled task returned false.

use parking_lot::Mutex;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::Notify;
use tokio::time::Instant;
use tracing::warn;

/// How long a wait for a block runs before it is logged as a warning, with what holds it.
pub const SLOW_LOCK_WARNING_AFTER: Duration = Duration::from_secs(10);

/// How long a message from Feishu waits for its block before it is reported as not delivered
/// (`inboundPaneLockTimeout`).
pub const INBOUND_LOCK_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
struct Holder {
    holder: String,
    since: Instant,
}

/// The blocks an operation is working on, with what holds each and since when.
#[derive(Debug, Default)]
pub struct BlockLocks {
    held: Mutex<HashMap<String, Arc<Holder>>>,
    released: Notify,
}

/// The task holding a block can be aborted at any await, including during a settings reload.
#[must_use = "dropping the guard releases the block"]
pub(crate) struct BlockGuard<'a> {
    locks: &'a BlockLocks,
    block_id: &'a str,
    owner: Arc<Holder>,
}

impl Drop for BlockGuard<'_> {
    fn drop(&mut self) {
        self.locks.release(self.block_id, Some(&self.owner));
    }
}

impl BlockLocks {
    pub fn new() -> Self {
        Self::default()
    }

    /// Takes a free block for the calling task, until its guard goes out of scope.
    pub(crate) fn try_acquire<'a>(&'a self, block_id: &'a str, holder: &str) -> Option<BlockGuard<'a>> {
        let owner = self.try_take(block_id, holder)?;
        Some(BlockGuard { locks: self, block_id, owner })
    }

    /// Waits up to the given limit for a guard. No operation holds the map lock while waiting.
    pub(crate) async fn acquire<'a>(&'a self, block_id: &'a str, holder: &str, timeout: Duration) -> Option<BlockGuard<'a>> {
        let owner = self.wait_for_holder(block_id, holder, Some(timeout)).await?;
        Some(BlockGuard { locks: self, block_id, owner })
    }

    /// Waits until no other operation works on the block, then takes it for `holder`. False,
    /// without the block, when `timeout` runs out. A wait past `SLOW_LOCK_WARNING_AFTER` is logged
    /// with what holds the block.
    pub async fn wait_for_idle_and_lock(&self, block_id: &str, holder: &str, timeout: Option<Duration>) -> bool {
        self.wait_for_holder(block_id, holder, timeout).await.is_some()
    }

    async fn wait_for_holder(&self, block_id: &str, holder: &str, timeout: Option<Duration>) -> Option<Arc<Holder>> {
        let started = Instant::now();
        let mut warned = false;
        loop {
            let released = self.released.notified();
            tokio::pin!(released);
            // Registered before the check, so a release between the check and the wait wakes it.
            released.as_mut().enable();
            if let Some(owner) = self.try_take(block_id, holder) {
                return Some(owner);
            }
            let waited = started.elapsed();
            if let Some(timeout) = timeout {
                if waited >= timeout {
                    warn!(
                        "{holder} gave up after {:.1}s waiting for block {block_id}: {}",
                        waited.as_secs_f64(),
                        self.describe_holder(block_id)
                    );
                    return None;
                }
            }
            if !warned && waited >= SLOW_LOCK_WARNING_AFTER {
                warned = true;
                warn!(
                    "{holder} has waited {:.1}s for block {block_id}: {}",
                    waited.as_secs_f64(),
                    self.describe_holder(block_id)
                );
            }
            let mut wake_at: Option<Instant> = timeout.map(|t| started + t);
            if !warned {
                let warn_at = started + SLOW_LOCK_WARNING_AFTER;
                wake_at = Some(wake_at.map_or(warn_at, |at| at.min(warn_at)));
            }
            match wake_at {
                Some(at) => {
                    let _ = tokio::time::timeout_at(at, released).await;
                }
                None => released.await,
            }
        }
    }

    /// Takes the block for `holder` if nothing holds it; whether it did.
    pub fn try_lock(&self, block_id: &str, holder: &str) -> bool {
        self.try_take(block_id, holder).is_some()
    }

    fn try_take(&self, block_id: &str, holder: &str) -> Option<Arc<Holder>> {
        let mut held = self.held.lock();
        if held.contains_key(block_id) {
            return None;
        }
        let owner = Arc::new(Holder { holder: holder.to_string(), since: Instant::now() });
        held.insert(block_id.to_string(), owner.clone());
        Some(owner)
    }

    /// Takes the block for `holder` without waiting (the app's `lockPane`: it is meant for a
    /// block seen free, and replaces the holder of a held one).
    pub fn lock(&self, block_id: &str, holder: &str) {
        self.held
            .lock()
            .insert(block_id.to_string(), Arc::new(Holder { holder: holder.to_string(), since: Instant::now() }));
    }

    /// Releases the block and wakes its waiters.
    pub fn unlock(&self, block_id: &str) {
        self.release(block_id, None);
    }

    fn release(&self, block_id: &str, owner: Option<&Arc<Holder>>) {
        let mut held = self.held.lock();
        let Some(current) = held.get(block_id) else { return };
        // A reset may have let a new operation take the same block.
        if owner.is_some_and(|owner| !Arc::ptr_eq(owner, current)) {
            return;
        }
        held.remove(block_id);
        drop(held);
        self.released.notify_waiters();
    }

    pub fn is_locked(&self, block_id: &str) -> bool {
        self.held.lock().contains_key(block_id)
    }

    /// `held by <holder> for <seconds>s`, or `held, holder unknown` for a block nobody holds.
    pub fn describe_holder(&self, block_id: &str) -> String {
        match self.held.lock().get(block_id) {
            Some(held) => format!("held by {} for {:.1}s", held.holder, held.since.elapsed().as_secs_f64()),
            None => "held, holder unknown".to_string(),
        }
    }

    /// Releases every block (the app's `resetForDisconnect`).
    pub fn clear(&self) {
        self.held.lock().clear();
        self.released.notify_waiters();
    }
}
