//! The activity pump: reads the screens of agent blocks after new output, runs their agent's
//! screen detectors (`fugue_agents::screen`) and feeds the facts to the block's activity
//! machine; it also runs the machine's timers (screen settle, Cursor's idle settle) (server-state
//! design 2.1), and sends the titles blocks held back once due (`meta_throttle`). Ctrl+C a user
//! types is applied where the input arrives, in `BlockActor::write_user_input`
//! (`activity_hints`), before it reaches the program.
//!
//! Cost rules:
//! - only blocks whose agent has detectors are read (`ActivityWatch::watched`);
//! - only after new output: a block is read once its output has been quiet for
//!   [`QUIET_MS`], or every [`STREAMING_MS`] while it keeps streaming (≤ ~3 reads/s);
//! - an unchanged screen is not run through the detectors again;
//! - one task per server wakes every [`PUMP_INTERVAL_MS`] and only touches atomics of blocks
//!   with nothing to do.

use super::{BlockActor, ServerState};
use chrono::Utc;
use fugue_agents::screen::{self, ScreenConfig};
use fugue_agents::{ActivityMachine, Signal};
use fugue_protocol::AgentId;
use parking_lot::Mutex;
use std::hash::{Hash, Hasher};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Weak};

/// How often the pump looks at the blocks.
pub const PUMP_INTERVAL_MS: u64 = 100;
/// A block's screen is read once its output has been quiet this long…
pub const QUIET_MS: i64 = 150;
/// …or this long after the first unread output, while it keeps streaming.
pub const STREAMING_MS: i64 = 300;

const NO_DEADLINE: i64 = i64::MAX;

/// What the pump needs to know about a block without taking its locks.
#[derive(Debug)]
pub struct ActivityWatch {
    /// The block's agent has screen detectors.
    watched: AtomicBool,
    /// When unread output first arrived (0: the screen has been read since).
    dirty_since: AtomicI64,
    last_output: AtomicI64,
    /// The machine's next deadline ([`NO_DEADLINE`]: none).
    deadline: AtomicI64,
    /// The last screen read, hashed: an unchanged screen is not read again.
    last_screen: AtomicU64,
    /// Screens read and run through the detectors (for tests and `block.activity {debug}`).
    reads: AtomicU64,
    /// The agent and foreground group last seen, to re-read when either changes.
    subject: Mutex<(Option<AgentId>, i32)>,
}

impl Default for ActivityWatch {
    fn default() -> Self {
        Self {
            watched: AtomicBool::new(false),
            dirty_since: AtomicI64::new(0),
            last_output: AtomicI64::new(0),
            deadline: AtomicI64::new(NO_DEADLINE),
            last_screen: AtomicU64::new(0),
            reads: AtomicU64::new(0),
            subject: Mutex::new((None, 0)),
        }
    }
}

impl ActivityWatch {
    fn mark_dirty(&self, now: i64) {
        self.last_output.store(now, Ordering::Relaxed);
        let _ = self
            .dirty_since
            .compare_exchange(0, now, Ordering::AcqRel, Ordering::Relaxed);
    }

    /// The block's program wrote output (the hot path: one atomic load for a block that is not
    /// watched, a clock read and two atomic stores for one that is).
    pub fn note_output(&self) {
        if self.watched.load(Ordering::Relaxed) {
            self.mark_dirty(Utc::now().timestamp_millis());
        }
    }

    /// After the machine took signals: whether to read the screen, and when to wake it.
    pub fn sync(&self, machine: &ActivityMachine, foreground_group: i32, now: i64) {
        let agent = machine.activity().agent.clone();
        let watched = screen::watches(agent.as_ref());
        self.watched.store(watched, Ordering::Relaxed);
        self.deadline.store(
            machine.next_deadline().unwrap_or(NO_DEADLINE),
            Ordering::Relaxed,
        );
        let mut subject = self.subject.lock();
        if subject.0 != agent || subject.1 != foreground_group {
            *subject = (agent, foreground_group);
            if watched {
                // A new agent or a restarted one: read what it shows now, output or not.
                self.last_screen.store(0, Ordering::Relaxed);
                self.mark_dirty(now);
            }
        }
    }

    pub fn reads(&self) -> u64 {
        self.reads.load(Ordering::Relaxed)
    }

    /// Read the screen on the next pass, output or not (a switch of the configuration changed).
    fn force_read(&self, now: i64) {
        if self.watched.load(Ordering::Relaxed) {
            self.last_screen.store(0, Ordering::Relaxed);
            self.last_output.store(0, Ordering::Relaxed);
            let _ = self
                .dirty_since
                .compare_exchange(0, now, Ordering::AcqRel, Ordering::Relaxed);
        }
    }
}

/// The pump's own bookkeeping, per server.
#[derive(Debug, Default)]
pub struct PumpStats {
    passes: AtomicU64,
    /// Time spent in passes, in nanoseconds.
    busy_ns: AtomicU64,
    /// The screen switches of the last pass: a change re-reads every screen.
    last_config: Mutex<Option<ScreenConfig>>,
}

impl PumpStats {
    /// (passes, nanoseconds spent in them) since the server started.
    pub fn totals(&self) -> (u64, u64) {
        (
            self.passes.load(Ordering::Relaxed),
            self.busy_ns.load(Ordering::Relaxed),
        )
    }
}

impl ServerState {
    /// Starts this server's activity pump, once (the first block spawned starts it). It stops
    /// when the server state is dropped.
    pub(crate) fn ensure_activity_pump(self: &Arc<Self>) {
        if self.activity_pump.set(PumpStats::default()).is_err() {
            return;
        }
        let weak: Weak<ServerState> = Arc::downgrade(self);
        tokio::spawn(async move {
            let mut interval =
                tokio::time::interval(std::time::Duration::from_millis(PUMP_INTERVAL_MS));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                interval.tick().await;
                let Some(state) = weak.upgrade() else { break };
                state.pump_activity_once(Utc::now().timestamp_millis());
            }
        });
    }

    /// One pass of the pump over every block.
    pub fn pump_activity_once(&self, now: i64) {
        let started = std::time::Instant::now();
        let config = self.activity_screen_config();
        let blocks: Vec<Arc<BlockActor>> = self.registry.read().blocks.values().cloned().collect();
        let stats = self.activity_pump.get();
        let config_changed = stats.is_some_and(|s| {
            let mut last = s.last_config.lock();
            let changed = last.as_ref().is_some_and(|l| *l != config);
            *last = Some(config.clone());
            changed
        });
        for block in blocks {
            if config_changed {
                block.activity_watch.force_read(now);
            }
            block.pump_activity(self, &config, now);
        }
        if let Some(stats) = stats {
            stats.passes.fetch_add(1, Ordering::Relaxed);
            stats
                .busy_ns
                .fetch_add(started.elapsed().as_nanos() as u64, Ordering::Relaxed);
        }
    }

    /// The activity pump's (passes, busy nanoseconds) so far; None before the first block.
    pub fn activity_pump_totals(&self) -> Option<(u64, u64)> {
        self.activity_pump.get().map(PumpStats::totals)
    }
}

// Per-PTY identity only. A different foreground process or agent is a
// launch, not a conversation rotation. Never publish or persist the ID.
#[derive(Default)]
pub(super) struct HookSession(Option<(crate::agent_launch::agents::Agent, i32, u64)>);

impl HookSession {
    fn observe(&mut self, agent: crate::agent_launch::agents::Agent, group: i32,
               source: &str, session: Option<&str>) -> bool {
        let Some(id) = session.map(str::trim).filter(|s| !s.is_empty() && s.len() <= 1024) else {
            if source != "startup" { self.0 = None; }
            return false;
        };
        let mut hash = std::collections::hash_map::DefaultHasher::new();
        id.hash(&mut hash);
        let key = hash.finish();
        let old = self.0.replace((agent, group, key));
        source == "startup" && old.is_some_and(|(a, g, k)| a == agent && g == group && k != key)
    }
}

#[test]
fn session_hook_distinguishes_rotation_from_launch_resume_and_compaction() {
    use crate::agent_launch::agents::Agent::{Claude, Codex};
    let mut hook = HookSession::default();
    assert!(!hook.observe(Codex, 7, "startup", Some("a")));
    assert!(!hook.observe(Codex, 7, "startup", Some("a")));
    assert!(hook.observe(Codex, 7, "startup", Some("b")));
    assert!(!hook.observe(Codex, 7, "resume", Some("c")));
    assert!(!hook.observe(Codex, 7, "startup", Some("c")));
    assert!(!hook.observe(Codex, 7, "compact", Some("d")));
    assert!(!hook.observe(Codex, 8, "startup", Some("e")));
    assert!(!hook.observe(Claude, 8, "startup", Some("f")));
    assert!(!hook.observe(Claude, 8, "clear", None));
    assert!(!hook.observe(Claude, 8, "startup", Some("g")));
}

// Only one outstanding clear per PTY. The temporary label belongs to
// the UI, so the hook's reply must not rename the server window.
pub(super) struct LabelReply {
    id: uuid::Uuid,
    sender: std::sync::mpsc::Sender<String>,
}

impl BlockActor {
    pub(crate) fn answer_session_label(&self, id: &str, label: &str) -> bool {
        let Ok(id) = uuid::Uuid::parse_str(id) else { return false };
        let mut pending = self.hook_reply.lock();
        if !pending.as_ref().is_some_and(|p| p.id == id) { return false; }
        let label = label.chars().filter(|c| !c.is_control()).take(128).collect();
        pending.take().unwrap().sender.send(label).is_ok()
    }

    pub(crate) fn session_start_hook(&self, state: &ServerState, agent: Option<&str>,
                                     source: Option<&str>, session: Option<&str>,
                                     return_label: bool) -> Option<serde_json::Value> {
        let agent = agent.and_then(crate::agent_launch::agents::Agent::parse)?;
        let source = source.unwrap_or_default().trim().to_ascii_lowercase();
        let source = match source.as_str() {
            "" | "startup" => "startup",
            "clear" | "resume" | "compact" => source.as_str(),
            _ => return None,
        };
        let (sid, wid, group) = {
            let meta = self.meta.read();
            // The first hook may precede the first foreground-program poll.
            // Never accept a nested agent's hook over a known different agent.
            let current = &meta.activity.activity().agent;
            if self.is_closed() || meta.exited.is_some()
                || current.is_some() && current != &fugue_agents::detect::agent_by_text(agent.id())
            { return None; }
            (meta.session_id.clone(), meta.window_id.clone(), meta.foreground_group)
        };
        let rotated = self.hook_session.lock().observe(agent, group, source, session);
        let mut payload = serde_json::json!({"agent": agent.id(), "source": source, "rotated": rotated});
        let reply = (return_label && (source == "clear" || rotated)).then(|| {
            let id = uuid::Uuid::new_v4();
            let (sender, receiver) = std::sync::mpsc::channel();
            self.hook_reply.lock().replace(LabelReply { id, sender });
            payload["reply_id"] = serde_json::json!(id);
            (id, receiver)
        });
        state.emit_event("block.agent_session_started", Some(sid), Some(wid.clone()), Some(self.id.clone()), payload);
        let mut result = serde_json::json!({"block_id": self.id, "handled": true});
        if let Some((id, receiver)) = reply {
            // Run on the blocking pool; never hold a registry or PTY lock
            // while waiting. A headless daemon still answers in 300 ms.
            let label = receiver.recv_timeout(std::time::Duration::from_millis(300)).ok();
            let mut pending = self.hook_reply.lock();
            if pending.as_ref().is_some_and(|p| p.id == id) { pending.take(); }
            drop(pending);
            result["window_label"] = serde_json::json!(label.or_else(|| state.window_label(&wid)));
        }
        Some(result)
    }

    pub fn activity_watch(&self) -> &ActivityWatch {
        &self.activity_watch
    }

    /// Has the pump read the screen anew, changed or not.
    pub(crate) fn read_screen_again(&self) {
        self.activity_watch.force_read(Utc::now().timestamp_millis());
    }

    /// Whether a hook that names `agent` is this block's agent's own: an agent run by another
    /// agent's tool reports from the same terminal.
    pub fn is_hook_of_own_agent(&self, agent: Option<&str>) -> bool {
        let Some(agent) = agent else { return true };
        let named = fugue_agents::detect::agent_by_text(agent);
        named.is_none() || named == self.meta.read().activity.activity().agent
    }

    /// An agent's hook (`block.agent_hook`): a Cursor "stop" ends its turn at once (design 1.4).
    /// `agent`, when given, must be the block's own. Whether the activity changed.
    pub fn agent_hook(&self, state: &ServerState, agent: Option<&str>, event: &str) -> bool {
        if !self.is_hook_of_own_agent(agent) {
            return false;
        }
        self.feed_and_publish(
            state,
            vec![Signal::AgentHook {
                event: event.to_string(),
            }],
        )
    }

    /// Feeds signals and tells clients what changed (BlockMeta when the activity or the outbound
    /// records changed, then `block.activity_changed`). Whether the activity changed.
    pub(super) fn feed_and_publish(&self, state: &ServerState, signals: Vec<Signal>) -> bool {
        let (transition, records_changed) = {
            let mut meta = self.meta.write();
            let before = meta.outbound_statuses();
            let transition = meta.feed_activity(signals);
            (transition, meta.outbound_statuses() != before)
        };
        if transition.is_some() || records_changed {
            self.broadcast_meta(state);
        }
        let changed = transition.is_some();
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
        changed
    }

    /// Reads the screen if due, runs due timers; publishes a change.
    pub(crate) fn pump_activity(&self, state: &ServerState, config: &ScreenConfig, now: i64) {
        if self.is_closed() {
            return;
        }
        // A title held back is sent once due (`meta_throttle`).
        self.flush_held_title(state);
        let w = &self.activity_watch;
        let dirty_since = w.dirty_since.load(Ordering::Acquire);
        let read_due = dirty_since > 0
            && (now - w.last_output.load(Ordering::Relaxed) >= QUIET_MS
                || now - dirty_since >= STREAMING_MS);
        let timer_due = w.deadline.load(Ordering::Relaxed) <= now;
        if !read_due && !timer_due {
            return;
        }

        let mut signals = Vec::new();
        if read_due {
            w.dirty_since.store(0, Ordering::Release);
            let (agent, title) = {
                let meta = self.meta.read();
                (meta.activity.activity().agent.clone(), meta.title.clone())
            };
            if let Some(agent) = agent.filter(|a| screen::watches(Some(a))) {
                let text = if config.enabled {
                    self.vt
                        .lock()
                        .terminal
                        .viewport_plain(true)
                        .unwrap_or_default()
                } else {
                    String::new()
                };
                let mut hasher = std::collections::hash_map::DefaultHasher::new();
                // A flipped switch re-reads every screen.
                (&text, &title, config).hash(&mut hasher);
                let hash = hasher.finish() | 1;
                if w.last_screen.swap(hash, Ordering::AcqRel) != hash {
                    w.reads.fetch_add(1, Ordering::Relaxed);
                    if let Some(mut reading) = screen::read_screen(&agent, &text, &title, config) {
                        // Being answered (`agent_launch/folder_trust`): not the user's to do.
                        if self.folder_trust.is_pending() && reading.facts.interstitial.as_deref() == Some("folder_trust") {
                            reading.facts.interstitial = None;
                            reading.facts.interstitial_message = None;
                            reading.facts.fired.retain(|name| name != screen::INTERSTITIAL);
                        }
                        signals.push(Signal::Screen(reading.facts));
                        if let Some(observation) = reading.cursor {
                            signals.push(Signal::Cursor(observation));
                        }
                    }
                }
            }
        }

        self.feed_and_publish(state, signals);
    }
}
