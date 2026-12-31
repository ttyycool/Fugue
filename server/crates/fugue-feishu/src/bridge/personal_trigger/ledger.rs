use super::*;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{collections::HashMap, path::PathBuf};

const TTL: i64 = 72 * 60 * 60 * 1000;
const LIMIT: usize = 2000;

pub(super) fn digest(token: &str) -> String {
    format!("{:x}", Sha256::digest(token.as_bytes()))
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
pub(super) enum Status {
    Preparing,
    Running,
    Completed,
    Stopped,
    Failed,
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct TriggerRun {
    pub run_id: String,
    pub block_id: String,
    pub session_id: String,
    #[serde(default)]
    pub window_id: String,
    pub provider_id: String,
    pub domain: String,
    pub account_id: String,
    pub chat_id: String,
    pub open_chat_id: String,
    #[serde(default)]
    pub external: Option<bool>,
    pub chat_type: String,
    pub is_thread_chat: bool,
    pub anchor_root_id: String,
    pub thread_id: String,
    pub session_token_sha256: String,
    pub sent_reply_ids: Vec<String>,
    pub turns: Vec<TriggerTurn>,
    #[serde(default)]
    pub idle_since_ms: Option<i64>,
    #[serde(default)]
    pub finished_own_turn: Option<u64>,
    #[serde(default)]
    pub awaiting_idle: bool,
    #[serde(skip)]
    pub closing: Arc<tokio::sync::Mutex<()>>,
    #[serde(default)]
    pub taken_over: bool,
    #[serde(skip)]
    pub stopping: usize,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct TriggerTurn {
    pub trigger_id: String,
    pub trigger_message_id: String,
    pub provider_reply_ref: Value,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub status: Status,
    pub baseline_own_turn: u64,
    pub baseline_transcript_turns: usize,
    pub explicit_reply_count: u32,
    pub reply_count: u32,
    pub final_reply_sent: bool,
    // A crash after a provider accepts a chunk must never cause a second fallback.
    #[serde(default)]
    pub delivery_pending: bool,
    pub working_notice_sent: bool,
    pub blocked_notice_sent: bool,
    // Preserve the existing ledger key for the incoming message's scope.
    #[serde(rename = "in_thread")]
    pub source_in_thread: bool,
    #[serde(skip)]
    pub delivery: Arc<tokio::sync::Mutex<()>>,
    #[serde(skip)]
    pub preparing: Option<tokio::task::AbortHandle>,
}

impl TriggerTurn {
    pub fn active(&self) -> bool {
        matches!(self.status, Status::Preparing | Status::Running)
    }
    pub fn new(msg: &Value, target: Value, now: i64) -> Self {
        let msg_id = field(msg, "message_id");
        let thread_id = field(msg, "thread_id");
        Self {
            trigger_id: format!("trg_{}", uuid::Uuid::new_v4().simple()),
            trigger_message_id: msg_id.into(),
            provider_reply_ref: target,
            created_at_ms: now,
            updated_at_ms: now,
            status: Status::Preparing,
            baseline_own_turn: 0,
            baseline_transcript_turns: 0,
            explicit_reply_count: 0,
            reply_count: 0,
            final_reply_sent: false,
            delivery_pending: false,
            working_notice_sent: false,
            blocked_notice_sent: false,
            // A top-level quote can have a parent and name itself as its thread.
            source_in_thread: msg["scope"] == "topic"
                || !field(msg, "root_id").is_empty()
                || (!thread_id.is_empty() && thread_id != msg_id),
            delivery: Arc::default(),
            preparing: None,
        }
    }
}

impl TriggerRun {
    pub fn fail_current(&mut self) {
        let Some(t) = self.turns.last_mut() else { return };
        t.delivery_pending = false;
        if t.status != Status::Stopped {
            t.preparing = None;
            t.status = Status::Failed;
            t.updated_at_ms = now_ms();
            self.idle_since_ms = None;
            self.finished_own_turn = None;
            self.awaiting_idle = true;
        }
    }

    pub fn contains(&self, id: &str) -> bool {
        !id.is_empty()
            && (self.anchor_root_id == id
                || self.sent_reply_ids.iter().any(|s| s == id)
                || self.turns.iter().any(|t| t.trigger_message_id == id))
    }
    pub fn current(&self) -> Option<&TriggerTurn> {
        self.turns.last()
    }
    pub fn valid(&self, now: i64) -> bool {
        self.current().is_some_and(|t| t.created_at_ms > now - TTL)
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct Ledger {
    pub runs: Vec<TriggerRun>,
    pub seen_trigger_message_ids: HashMap<String, i64>,
    pub sent_reply_ids: HashMap<String, i64>,
    pub managed_blocks: HashMap<String, i64>,
    #[serde(skip)]
    file: PathBuf,
    #[serde(skip)]
    unreadable: bool,
    #[serde(skip)]
    version: u64,
    #[serde(skip)]
    written: Arc<Mutex<u64>>,
}

/// Ordered snapshots let the owner drop the ledger lock before serialization,
/// fsync and rename. A late writer cannot replace a newer durable reservation.
pub(super) struct Save(Ledger);

impl Save {
    pub fn write(self) -> anyhow::Result<()> {
        let mut written = self.0.written.lock();
        if *written < self.0.version {
            self.0.save()?;
            *written = self.0.version;
        }
        Ok(())
    }

    pub async fn commit(self) -> anyhow::Result<()> {
        tokio::task::spawn_blocking(move || self.write()).await?
    }
}

impl Ledger {
    pub fn load(dir: &Path) -> Self {
        let file = dir.join("feishu-personal-trigger-ledger.json");
        let mut ledger: Self = match std::fs::read(&file) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Self::default(),
            data => data
                .ok()
                .and_then(|b| serde_json::from_slice(&b).ok())
                .unwrap_or_else(|| Self { unreadable: true, ..Self::default() }),
        };
        ledger.file = file;
        ledger.prune(now_ms());
        for run in &mut ledger.runs {
            if run
                .current()
                .is_some_and(|t| t.status == Status::Preparing || t.status == Status::Running && t.delivery_pending)
                || run.idle_since_ms.is_none() && run.finished_own_turn.is_some()
            {
                run.awaiting_idle = true;
                run.finished_own_turn = None;
                run.idle_since_ms = None;
            }
            for t in &mut run.turns {
                if t.status == Status::Preparing || t.status == Status::Running && t.delivery_pending {
                    t.status = Status::Failed;
                }
                // The old process cannot still be delivering. Never replay an ambiguous reply.
                t.delivery_pending = false;
            }
        }
        ledger
    }

    pub fn snapshot(&mut self) -> Save {
        self.version += 1;
        Save(self.clone())
    }

    pub fn save(&self) -> anyhow::Result<()> {
        anyhow::ensure!(!self.unreadable, "Trigger ledger is unavailable");
        crate::private_file::write_private_file(&self.file, &serde_json::to_vec(self)?)?;
        Ok(())
    }

    pub fn prune(&mut self, now: i64) {
        // A tab can outlive its messages (a long turn, a protected window or disabled
        // limits). Keep ownership and the latest turn until the tab actually goes away.
        let live: HashSet<_> =
            self.runs.iter().filter(|r| !r.block_id.is_empty()).map(|r| r.block_id.as_str()).collect();
        self.managed_blocks.retain(|id, at| live.contains(id.as_str()) || *at > now - TTL);
        for map in [&mut self.seen_trigger_message_ids, &mut self.sent_reply_ids] {
            map.retain(|_, at| *at > now - TTL);
            if map.len() > LIMIT {
                let mut times = map.values().copied().collect::<Vec<_>>();
                times.sort_unstable();
                let first = times[times.len() - LIMIT];
                map.retain(|_, at| *at >= first);
                let mut excess = map.len().saturating_sub(LIMIT);
                map.retain(|_, at| {
                    if excess > 0 && *at == first {
                        excess -= 1;
                        false
                    } else {
                        true
                    }
                });
            }
        }
        for run in &mut self.runs {
            let current =
                run.current().filter(|_| self.managed_blocks.contains_key(&run.block_id)).map(|t| t.trigger_id.clone());
            run.turns.retain(|t| {
                current.as_ref() == Some(&t.trigger_id)
                    || t.created_at_ms > now - TTL && self.seen_trigger_message_ids.contains_key(&t.trigger_message_id)
            });
            run.sent_reply_ids.retain(|id| self.sent_reply_ids.contains_key(id));
        }
        self.runs.retain(|r| !r.turns.is_empty());
    }

    pub fn find(&self, id: &str) -> Option<&TriggerRun> {
        self.runs.iter().rev().find(|r| r.current().is_some_and(|t| t.trigger_id == id))
    }
    pub fn find_mut(&mut self, id: &str) -> Option<&mut TriggerRun> {
        self.runs.iter_mut().rev().find(|r| r.current().is_some_and(|t| t.trigger_id == id))
    }
    pub fn turn_mut(&mut self, id: &str) -> Option<&mut TriggerTurn> {
        self.find_mut(id)?.turns.last_mut()
    }
    pub fn locate(&self, provider: &str, params: &Value) -> Option<usize> {
        let m = &params["message"];
        let root = field(m, "root_id");
        let thread = field(m, "thread_id");
        let parent = field(m, "parent_id");
        let now = now_ms();
        self.runs
            .iter()
            .enumerate()
            .filter(|(_, r)| {
                r.valid(now)
                    && r.provider_id == provider
                    && params["domain"] == r.domain
                    && params["account_id"] == r.account_id
                    && m["chat_id"] == r.chat_id
            })
            .filter_map(|(index, r)| {
                // A quoted parent is weaker evidence than an explicit topic.
                // The first follow-up can assign a thread ID to a top-level root.
                let different_thread = !thread.is_empty()
                    && thread != field(m, "message_id")
                    && thread != r.anchor_root_id
                    && !r.thread_id.is_empty()
                    && r.thread_id != r.anchor_root_id
                    && thread != r.thread_id;
                if (!root.is_empty() && root != r.anchor_root_id) || different_thread {
                    return None;
                }
                let rank = if !root.is_empty() && root == r.anchor_root_id {
                    3
                } else if !thread.is_empty()
                    && (thread == r.thread_id || (root.is_empty() && thread == r.anchor_root_id))
                {
                    2
                } else if r.contains(parent) {
                    1
                } else {
                    return None;
                };
                Some((rank, r.current()?.created_at_ms, index))
            })
            .max()
            .map(|(_, _, index)| index)
    }
    pub fn rate_limited(&self, chat: &str, now: i64) -> bool {
        self.runs
            .iter()
            .filter(|r| r.chat_id == chat)
            .flat_map(|r| &r.turns)
            .filter(|t| t.created_at_ms > now - 60_000)
            .take(5)
            .count()
            >= 5
    }
}
