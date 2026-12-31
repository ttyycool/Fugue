//! The one store of every Feishu topic the server handles: the port of the app's
//! `FeishuTopicStore` (`apps/macos/Sources/Terminal/FeishuTopicStore.swift`), keyed by the server's block ids.
//!
//! It holds the active topic bindings, the flat group bindings and each group's `/primary`
//! choice, the roots of topics whose agent exited, the topics archived for a resume (by
//! agent conversation and by block), the flat group bindings of closed tabs waiting for their
//! conversation to resume (`detached`), and the topic routes (`routes`: each routed block's group,
//! the groups recently chosen, each session's default group). Per-block locking is
//! `locks::BlockLocks`.
//!
//! Persistence: one file, `feishu-topics.json` in the server's state directory, replaced
//! atomically and readable by its owner only. As in the app, changes to group bindings, `/primary`
//! choices, exited roots, archives and routes are saved at once; changes to active bindings (which the
//! sync makes many times a second) only mark the store dirty, and the caller saves them with
//! `flush` (the app saved them 1.5 s later, and at stop). The first time the file is missing,
//! the server's old `feishu-bindings.json` is read into it once (and left in place).
//!
//! The server keeps the store behind one lock that every status RPC reads, and a save is an
//! fsync and a rename, which take seconds on a busy disk. So the server's store
//! (`save_in_background`) only encodes under the lock and hands the bytes to its own thread
//! (`saver`); `wait_for_saves` and dropping the store wait for the file.
//!
//! Left out of the port: the app's exit cache files (the terminal text kept for a topic whose
//! agent exited) and its per-pane runtime state (`FeishuPaneState`: stream buffers, tracked
//! transcript locations, acknowledgements), which belong to the sync engine; the generation
//! guards and off-main queue that kept UserDefaults writes in order (one owner, one file here);
//! the `onBoundTopicsChanged` observer (it pushed routes to the server, which now owns them).

pub mod binding;
pub mod detached;
pub mod legacy;
pub mod locks;
pub mod routes;

mod saver;
#[cfg(test)]
mod tests;

pub use binding::{
    compact_payload_hash, parse_segment_payload_signature, segment_payload_signature, GroupBinding, LastCard,
    ParsedSegmentSignature, SegmentSignatureInput, SessionLayout, ShownRecord, TopicActivityState, TopicBinding,
    ViewportOptions, SHA256_PREFIX,
};
pub use detached::{DetachedGroupBinding, DETACHED_GROUP_BINDING_TTL_SECS, MAX_DETACHED_GROUP_BINDINGS};
pub use legacy::{AppImportOutcome, AppTopicDefaults, LegacyServerBinding};
pub use locks::BlockLocks;
pub use routes::{PaneRoute, SessionDefaultRoute, MAX_RECENT_ROUTE_CHATS};

use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use chrono::{DateTime, Utc};
use fugue_conversations::private_file::write_private_file;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use tracing::{info, warn};

pub const TOPICS_FILE: &str = "feishu-topics.json";
/// The server's bindings before this store (`PersistedBinding`), read once.
pub const LEGACY_BINDINGS_FILE: &str = "feishu-bindings.json";
pub const MAX_EXITED_ROOT_MESSAGE_IDS: usize = 128;
pub const MAX_ARCHIVED_BINDINGS: usize = 64;
const FORMAT: &str = "fugue-feishu-topics-v1";

/// One topic's route: the block a reply to any of `message_ids` is for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TopicRoute {
    pub block_id: String,
    pub message_ids: Vec<String>,
}

/// Where the store's content came from when it was opened.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoadSource {
    /// In memory, or no file yet.
    Empty,
    TopicsFile,
    /// `feishu-bindings.json`, with this many bindings, now saved as `feishu-topics.json`.
    LegacyServerBindings(usize),
    /// `feishu-topics.json` did not decode: it was moved aside and the store starts empty.
    UnreadableSetAside,
}

/// The block a resume is for, and what the app's `TerminalPane` told about its past
/// (`restoredFromPaneID`, `restoredAgentSessionKey`), in block terms.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ResumeTarget<'a> {
    pub block_id: &'a str,
    /// The block this one replaces (a restored terminal of the previous run).
    pub restored_from_block_id: Option<&'a str>,
    /// The agent conversation the restored terminal resumes, known before the agent runs.
    pub restored_agent_session_key: Option<&'a str>,
}

/// Where `archive_binding_for_resume` finds the topic's conversation key when the binding has
/// none. In order: `explicit` (which wins even over the binding's own key), the binding's key,
/// `runtime` (the app's `activeAgentSessionKey`, else the tracked transcript's identity key), the
/// key of the topic archived earlier for the block, then `probe` (the app asked its
/// `sessionIdentityProvider`, else located the live pane's agent session; only for a live block).
#[derive(Clone, Copy, Default)]
pub struct SessionKeySources<'a> {
    pub explicit: Option<&'a str>,
    pub runtime: Option<&'a str>,
    pub probe: Option<&'a dyn Fn() -> Option<String>>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
struct StoreState {
    #[serde(default)]
    format: String,
    /// Active topics by block id.
    #[serde(default)]
    bindings: BTreeMap<String, TopicBinding>,
    /// Flat group bindings by chat id.
    #[serde(rename = "groupBindings", default)]
    group_bindings: BTreeMap<String, GroupBinding>,
    /// `/primary` choices by chat id: true makes this bot the group's primary bot, false makes it
    /// wait for an @mention. Groups without one follow the multi-bot policy.
    #[serde(rename = "groupPrimaryBotOverrides", default)]
    group_primary_bot_overrides: BTreeMap<String, bool>,
    /// Roots of topics whose agent exited, oldest first.
    #[serde(rename = "exitedRootMessageIDs", default)]
    exited_root_message_ids: Vec<String>,
    /// Topics archived for resume, by agent conversation (`<agent>:<session id>`).
    #[serde(rename = "archivedBySessionKey", default)]
    archived_by_session_key: BTreeMap<String, TopicBinding>,
    /// Topics archived for resume, by the block they were bound to.
    #[serde(rename = "archivedByBlockID", default)]
    archived_by_block_id: BTreeMap<String, TopicBinding>,
    /// When the app's topics were imported (they are imported once).
    #[serde(rename = "appImportedAt", default, with = "binding::flex_date::option", skip_serializing_if = "Option::is_none")]
    app_imported_at: Option<DateTime<Utc>>,
    /// Where each routed block's topics open, by block id (`routes`). A file written before
    /// routes existed has none of the three keys below, and a server from before them skips them.
    #[serde(rename = "paneRoutes", default, skip_serializing_if = "BTreeMap::is_empty")]
    pane_routes: BTreeMap<String, PaneRoute>,
    /// When each group was last chosen for a route, by chat id (the newest 50).
    #[serde(rename = "recentRouteChats", default, skip_serializing_if = "BTreeMap::is_empty")]
    recent_route_chats: BTreeMap<String, DateTime<Utc>>,
    /// The group new tabs of a session inherit as their route, by session id.
    #[serde(rename = "sessionDefaultRoutes", default, skip_serializing_if = "BTreeMap::is_empty")]
    session_default_routes: BTreeMap<String, SessionDefaultRoute>,
    /// Flat group bindings released when their tab closed, kept for a while so the group follows
    /// the tab's agent conversation when it resumes in another tab, by chat id (`detached`).
    #[serde(rename = "detachedGroupBindings", default, skip_serializing_if = "BTreeMap::is_empty")]
    detached_group_bindings: BTreeMap<String, DetachedGroupBinding>,
}

/// `FeishuTopicStore`: the topics, in memory and (with a directory) in `feishu-topics.json`.
#[derive(Debug)]
pub struct TopicStore {
    path: Option<PathBuf>,
    state: StoreState,
    dirty: bool,
    load_source: LoadSource,
    /// Writes the file off the caller's thread (`save_in_background`); `None` writes in `flush`.
    saver: Option<saver::BackgroundSaver>,
}

impl TopicStore {
    /// The store kept in `dir`, loaded now (see the module documentation for the old file).
    pub fn open(dir: impl Into<PathBuf>) -> Self {
        let dir = dir.into();
        let mut store = Self {
            path: Some(dir.join(TOPICS_FILE)),
            state: StoreState::default(),
            dirty: false,
            load_source: LoadSource::Empty,
            saver: None,
        };
        store.load(&dir);
        store
    }

    /// A store that saves nothing.
    pub fn in_memory() -> Self {
        Self { path: None, state: StoreState::default(), dirty: false, load_source: LoadSource::Empty, saver: None }
    }

    /// From now on `flush` only encodes the store and a thread of its own writes the file, so
    /// a caller that holds the store's lock never waits for the disk. A store without a file
    /// stays as it is.
    pub fn save_in_background(&mut self) {
        if self.saver.is_none() {
            if let Some(path) = &self.path {
                self.saver = saver::BackgroundSaver::start(path.clone());
            }
        }
    }

    /// Waits until every save handed to the background thread is on disk (or has failed).
    /// Returns at once for a store that writes in `flush`.
    pub fn wait_for_saves(&self) {
        if let Some(saver) = &self.saver {
            saver.wait_idle();
        }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn load_source(&self) -> &LoadSource {
        &self.load_source
    }

    fn load(&mut self, dir: &Path) {
        let path = dir.join(TOPICS_FILE);
        match std::fs::read(&path) {
            Ok(data) => match serde_json::from_slice::<StoreState>(&data) {
                Ok(state) => {
                    self.state = state;
                    self.load_source = LoadSource::TopicsFile;
                    self.forget_shared_cursor_keys();
                }
                Err(err) => {
                    warn!(error = %err, "the Feishu topics file does not decode; set aside");
                    set_aside(&path);
                    self.load_source = LoadSource::UnreadableSetAside;
                }
            },
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                let legacy_path = dir.join(LEGACY_BINDINGS_FILE);
                let Ok(data) = std::fs::read(&legacy_path) else { return };
                match serde_json::from_slice::<Vec<LegacyServerBinding>>(&data) {
                    Ok(list) => {
                        let count = list.len();
                        let now = Utc::now();
                        for legacy in list {
                            let binding = TopicBinding::from_legacy_server_binding(legacy, now);
                            self.state.bindings.insert(binding.block_id.clone(), binding);
                        }
                        info!(count, "read the server's old Feishu bindings into the topic store");
                        self.load_source = LoadSource::LegacyServerBindings(count);
                        self.commit();
                    }
                    Err(err) => warn!(error = %err, "the server's old Feishu bindings do not decode; not read"),
                }
            }
            Err(err) => warn!(error = %err, "could not read the Feishu topics file"),
        }
    }

    // MARK: - Saving

    /// Whether changes wait for `flush` (a background save that failed counts: the next
    /// `flush` writes the store again).
    pub fn has_pending_save(&self) -> bool {
        self.dirty || self.saver.as_ref().is_some_and(|saver| saver.last_save_failed())
    }

    /// Saves pending changes. False when the write failed (they stay pending). With
    /// `save_in_background` the write happens later: true means the store was encoded and
    /// handed over, and a failed write is retried by the next `flush`.
    pub fn flush(&mut self) -> bool {
        if !self.has_pending_save() {
            return true;
        }
        let Some(path) = &self.path else {
            self.dirty = false;
            return true;
        };
        self.state.format = FORMAT.to_string();
        let bytes = match serde_json::to_vec_pretty(&self.state) {
            Ok(bytes) => bytes,
            Err(err) => {
                warn!(error = %err, "could not encode the Feishu topics");
                return false;
            }
        };
        if let Some(saver) = &self.saver {
            saver.submit(bytes);
            self.dirty = false;
            return true;
        }
        match write_private_file(path, &bytes) {
            Ok(()) => {
                self.dirty = false;
                true
            }
            Err(err) => {
                warn!(error = %err, "could not save the Feishu topics");
                false
            }
        }
    }

    /// A change the sync makes often: saved by the next `flush`.
    fn touch(&mut self) {
        self.dirty = true;
    }

    /// A change saved at once.
    fn commit(&mut self) {
        self.dirty = true;
        self.flush();
    }

    // MARK: - Active topic bindings

    pub fn bindings(&self) -> &BTreeMap<String, TopicBinding> {
        &self.state.bindings
    }

    pub fn binding(&self, block_id: &str) -> Option<&TopicBinding> {
        self.state.bindings.get(block_id)
    }

    /// Binds `binding.block_id` to the topic, replacing its previous binding.
    pub fn set_binding(&mut self, binding: TopicBinding) {
        self.state.bindings.insert(binding.block_id.clone(), binding);
        self.touch();
    }

    /// Changes the block's binding, if it has one (it stays under the same block). True when
    /// it had one.
    pub fn update_binding(&mut self, block_id: &str, mutate: impl FnOnce(&mut TopicBinding)) -> bool {
        let Some(binding) = self.state.bindings.get_mut(block_id) else { return false };
        let before = binding.clone();
        mutate(binding);
        binding.block_id = block_id.to_string();
        if *binding != before {
            self.touch();
        }
        true
    }

    pub fn remove_binding(&mut self, block_id: &str) -> Option<TopicBinding> {
        let removed = self.state.bindings.remove(block_id);
        if removed.is_some() {
            self.touch();
        }
        removed
    }

    /// The topic a message is in: the first binding (by block id) one of its root, parent or own
    /// message id belongs to (`matches_message_id`).
    pub fn find_binding_for_message(&self, message: &FeishuInboundMessage) -> Option<&TopicBinding> {
        let candidates: Vec<&str> = [message.root_id.as_deref(), message.parent_id.as_deref(), Some(message.message_id.as_str())]
            .into_iter()
            .flatten()
            .collect();
        self.find_binding_matching(&candidates)
    }

    /// The first binding (by block id) one of `ids` belongs to.
    pub fn find_binding_matching(&self, ids: &[&str]) -> Option<&TopicBinding> {
        if ids.is_empty() {
            return None;
        }
        self.state
            .bindings
            .values()
            .find(|binding| ids.iter().any(|id| binding.matches_message_id(id)))
    }

    /// The topic a card's button is in: the one its card belongs to, else the block the button
    /// names (`value.block`): a server block id, or the app's `block:<pane uuid>` of an imported
    /// topic. (The app parsed a pane UUID out of `value.block`.)
    pub fn find_binding_for_card_action(&self, action: &FeishuInboundCardAction) -> Option<&TopicBinding> {
        if !action.open_message_id.is_empty() {
            if let Some(found) = self.find_binding_matching(&[action.open_message_id.as_str()]) {
                return Some(found);
            }
        }
        let block = action.value_map.get("block").map(String::as_str).filter(|b| !b.is_empty())?;
        if let Some(found) = self.state.bindings.get(block) {
            return Some(found);
        }
        let app_block = block.to_ascii_lowercase();
        let app_block = if app_block.starts_with("block:") { app_block } else { format!("block:{app_block}") };
        self.state
            .bindings
            .values()
            .find(|b| b.app_block_id.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(&app_block)))
    }

    /// `FeishuServerTopicRoutes.routes`: one route per bound block (by block id), listing every
    /// message id of its topic it owns. An id two topics claim belongs to the one it is a root
    /// of, or to neither.
    pub fn topic_routes(&self) -> Vec<TopicRoute> {
        let routable: Vec<(&String, Vec<String>)> = self
            .state
            .bindings
            .iter()
            .filter(|(block, _)| !block.trim().is_empty())
            .map(|(block, binding)| (block, binding.routable_message_ids()))
            .collect();
        routable
            .iter()
            .filter_map(|(block, ids)| {
                let owned: Vec<String> = ids
                    .iter()
                    .filter(|id| self.owner_of(id).is_some_and(|owner| owner == block.as_str()))
                    .cloned()
                    .collect();
                (!owned.is_empty()).then(|| TopicRoute { block_id: block.trim().to_string(), message_ids: owned })
            })
            .collect()
    }

    /// The block whose topic owns one of `ids` (the first that has an owner), by the rule of
    /// `topic_routes`. Ids are trimmed; empty and `None` ones are skipped.
    pub fn block_for_message_ids(&self, ids: &[Option<&str>]) -> Option<String> {
        ids.iter()
            .flatten()
            .map(|id| id.trim())
            .filter(|id| !id.is_empty())
            .find_map(|id| self.owner_of(id).map(str::to_string))
    }

    /// The block that owns `id`: the one topic that claims it, else the one claimant it is a
    /// root of.
    fn owner_of(&self, id: &str) -> Option<&str> {
        let claimants: Vec<(&String, &TopicBinding)> = self
            .state
            .bindings
            .iter()
            .filter(|(block, binding)| {
                !block.trim().is_empty() && binding.routable_message_ids().iter().any(|claimed| claimed == id)
            })
            .collect();
        match claimants.as_slice() {
            [] => None,
            [(block, _)] => Some(block.as_str()),
            _ => {
                let roots: Vec<&String> = claimants
                    .iter()
                    .filter(|(_, binding)| binding.all_root_message_ids().iter().any(|root| root == id))
                    .map(|(block, _)| *block)
                    .collect();
                match roots.as_slice() {
                    [block] => Some(block.as_str()),
                    _ => None,
                }
            }
        }
    }

    // MARK: - Flat group bindings

    pub fn group_bindings(&self) -> &BTreeMap<String, GroupBinding> {
        &self.state.group_bindings
    }

    pub fn group_binding_for_chat(&self, chat_id: &str) -> Option<&GroupBinding> {
        self.state.group_bindings.get(chat_id.trim())
    }

    pub fn group_binding_for_block(&self, block_id: &str) -> Option<&GroupBinding> {
        self.state
            .group_bindings
            .values()
            .find(|b| b.block_id == block_id || b.block_id.eq_ignore_ascii_case(block_id))
    }

    /// Binds the group to the block, replacing the group's previous block and the block's
    /// previous group; the bindings it replaced, so their groups stop streaming. Rebinding the
    /// same block keeps its bound time and renaming history; an empty name keeps the old one
    /// (else the chat id). A binding of the group detached from a closed tab is void from now on.
    pub fn set_group_binding(&mut self, chat_id: &str, chat_name: &str, block_id: &str, now: DateTime<Utc>) -> Vec<GroupBinding> {
        let clean_chat_id = chat_id.trim();
        if clean_chat_id.is_empty() {
            return Vec::new();
        }
        let displaced: Vec<GroupBinding> = self
            .state
            .group_bindings
            .values()
            .filter(|b| {
                (b.chat_id == clean_chat_id && b.block_id != block_id) || (b.block_id == block_id && b.chat_id != clean_chat_id)
            })
            .cloned()
            .collect();
        for binding in &displaced {
            self.state.group_bindings.remove(&binding.chat_id);
        }
        let name = chat_name.trim();
        let existing = self
            .state
            .group_bindings
            .get(clean_chat_id)
            .filter(|b| b.block_id == block_id)
            .cloned();
        let chat_name = if name.is_empty() {
            self.state
                .group_bindings
                .get(clean_chat_id)
                .map(|b| b.chat_name.clone())
                .unwrap_or_else(|| clean_chat_id.to_string())
        } else {
            name.to_string()
        };
        let binding = GroupBinding {
            chat_id: clean_chat_id.to_string(),
            chat_name,
            block_id: block_id.to_string(),
            bound_at: existing.as_ref().map_or(now, |e| e.bound_at),
            observed_session_name: existing.as_ref().and_then(|e| e.observed_session_name.clone()),
            expected_chat_name: existing.as_ref().and_then(|e| e.expected_chat_name.clone()),
            auto_rename_stopped: existing.as_ref().and_then(|e| e.auto_rename_stopped),
            pane_id: existing.as_ref().and_then(|e| e.pane_id.clone()),
            agent_session_key: existing.as_ref().and_then(|e| e.agent_session_key.clone()),
            agent_own_setup: existing.as_ref().and_then(|e| e.agent_own_setup),
            agent_command_id: existing.as_ref().and_then(|e| e.agent_command_id.clone()),
        };
        self.state.group_bindings.insert(clean_chat_id.to_string(), binding);
        self.state.detached_group_bindings.remove(clean_chat_id);
        self.commit();
        displaced
    }

    /// Changes the group's binding, if it still exists; saved when it changed.
    pub fn update_group_binding(&mut self, chat_id: &str, mutate: impl FnOnce(&mut GroupBinding)) {
        let clean_chat_id = chat_id.trim();
        let Some(current) = self.state.group_bindings.get(clean_chat_id) else { return };
        let mut binding = current.clone();
        mutate(&mut binding);
        if binding == *current {
            return;
        }
        self.state.group_bindings.insert(clean_chat_id.to_string(), binding);
        self.commit();
    }

    pub fn remove_group_binding(&mut self, chat_id: &str) -> Option<GroupBinding> {
        let removed = self.state.group_bindings.remove(chat_id.trim());
        if removed.is_some() {
            self.commit();
        }
        removed
    }

    /// Moves a group binding from a block of the previous run to the block restored in its
    /// place, unless the new block already has a group. Returns the migrated chat id.
    pub fn migrate_group_binding(&mut self, from_block_id: &str, to_block_id: &str) -> Option<String> {
        if from_block_id.eq_ignore_ascii_case(to_block_id) || self.group_binding_for_block(to_block_id).is_some() {
            return None;
        }
        let mut binding = self.group_binding_for_block(from_block_id)?.clone();
        let chat_id = binding.chat_id.clone();
        binding.block_id = to_block_id.to_string();
        self.state.group_bindings.insert(chat_id.clone(), binding);
        self.state.detached_group_bindings.remove(&chat_id);
        self.commit();
        Some(chat_id)
    }

    pub fn primary_bot_override(&self, chat_id: &str) -> Option<bool> {
        self.state.group_primary_bot_overrides.get(chat_id.trim()).copied()
    }

    /// Records a group's `/primary` choice; `None` returns the group to the global policy.
    pub fn set_primary_bot_override(&mut self, value: Option<bool>, chat_id: &str) {
        let clean_chat_id = chat_id.trim();
        if clean_chat_id.is_empty() {
            return;
        }
        match value {
            Some(value) => {
                self.state.group_primary_bot_overrides.insert(clean_chat_id.to_string(), value);
            }
            None => {
                self.state.group_primary_bot_overrides.remove(clean_chat_id);
            }
        }
        self.commit();
    }

    // MARK: - Exited roots

    pub fn exited_root_message_ids(&self) -> &[String] {
        &self.state.exited_root_message_ids
    }

    pub fn is_exited_root_message_id(&self, id: &str) -> bool {
        self.state.exited_root_message_ids.iter().any(|e| e == id)
    }

    /// Remembers roots whose agent exited (the newest 128).
    pub fn record_exited_root_message_ids<S: AsRef<str>>(&mut self, ids: &[S]) {
        let mut changed = false;
        for id in ids.iter().map(AsRef::as_ref).filter(|id| !id.is_empty()) {
            if !self.is_exited_root_message_id(id) {
                self.state.exited_root_message_ids.push(id.to_string());
                changed = true;
            }
        }
        let list = &mut self.state.exited_root_message_ids;
        if list.len() > MAX_EXITED_ROOT_MESSAGE_IDS {
            let excess = list.len() - MAX_EXITED_ROOT_MESSAGE_IDS;
            list.drain(..excess);
            changed = true;
        }
        if changed {
            self.commit();
        }
    }

    pub fn clear_exited_root_message_ids<S: AsRef<str>>(&mut self, ids: &[S]) {
        let targets: Vec<&str> = ids.iter().map(AsRef::as_ref).filter(|id| !id.is_empty()).collect();
        if targets.is_empty() {
            return;
        }
        let before = self.state.exited_root_message_ids.len();
        self.state.exited_root_message_ids.retain(|id| !targets.contains(&id.as_str()));
        if self.state.exited_root_message_ids.len() != before {
            self.commit();
        }
    }

    // MARK: - Archived bindings for resume

    pub fn archived_by_session_key(&self) -> &BTreeMap<String, TopicBinding> {
        &self.state.archived_by_session_key
    }

    /// Whether a topic archived for conversation `key` waits to be revived
    /// (`take_resumable_binding`'s first rule).
    pub fn has_resumable_binding(&self, key: Option<&str>) -> bool {
        key.filter(|k| !k.is_empty()).is_some_and(|k| self.state.archived_by_session_key.contains_key(k))
    }

    /// Builds before 2026-12-17 keyed every Cursor conversation `cursor:store.db` (the chat's
    /// store file, not its folder). Such a key names no conversation: a resume would match any
    /// Cursor tab's topic, so it is dropped (an archived topic keeps its block id).
    fn forget_shared_cursor_keys(&mut self) {
        const SHARED: &str = "cursor:store.db";
        let mut changed = self.state.archived_by_session_key.remove(SHARED).is_some();
        for binding in self
            .state
            .bindings
            .values_mut()
            .chain(self.state.archived_by_block_id.values_mut())
            .chain(self.state.archived_by_session_key.values_mut())
        {
            if binding.agent_session_key.as_deref() == Some(SHARED) {
                binding.agent_session_key = None;
                changed = true;
            }
        }
        if changed {
            self.touch();
        }
    }

    pub fn archived_by_block_id(&self) -> &BTreeMap<String, TopicBinding> {
        &self.state.archived_by_block_id
    }

    /// Keeps a topic whose agent exited (or that the server is stopping with) so a resume of the
    /// same conversation, or the block restored in its place, continues in it. Archived under
    /// its block and, when it has one, its conversation key (`sources`), as idle with no turn in
    /// progress. `persist`: save now (false while archiving many, as at shutdown).
    pub fn archive_binding_for_resume(
        &mut self,
        binding: &TopicBinding,
        sources: SessionKeySources<'_>,
        persist: bool,
        now: DateTime<Utc>,
    ) {
        if binding.root_message_id.is_empty() {
            return;
        }
        let resolved_key: Option<String> = sources
            .explicit
            .map(str::to_string)
            .or_else(|| binding.agent_session_key.clone())
            .or_else(|| sources.runtime.map(str::to_string))
            .or_else(|| {
                self.state
                    .archived_by_block_id
                    .get(&binding.block_id)
                    .and_then(|a| a.agent_session_key.clone())
            })
            .or_else(|| sources.probe.and_then(|probe| probe()).filter(|k| !k.is_empty()));
        let mut archived = binding.clone();
        archived.agent_session_key = resolved_key.clone();
        archived.activity_state = TopicActivityState::Idle;
        archived.pending_turn_prompt = None;
        archived.previous_turn_prompt_baseline = None;
        archived.pending_turn_sent_at = None;
        archived.pending_completion_notify_open_id = None;
        archived.pending_completion_is_local_turn = None;
        archived.pending_turn_started_at = None;
        archived.has_observed_turn_working_or_output = None;
        archived.turn_launch_command = None;
        archived.has_observed_foreground_agent = None;
        archived.launched_from_shell_at = None;
        archived.last_updated_at = now;

        self.state.archived_by_block_id.insert(binding.block_id.clone(), archived.clone());
        if let Some(key) = resolved_key.filter(|k| !k.is_empty()) {
            self.state.archived_by_session_key.insert(key, archived);
        }
        if persist {
            self.persist_archived_bindings();
        } else {
            self.touch();
        }
    }

    /// Archives every active topic, as when the server stops, and saves. `runtime_session_key`
    /// and `probe` give `SessionKeySources::runtime` and `::probe` for a block (`probe` is asked
    /// only when nothing else gave a key, and should answer `None` for a block that is gone).
    pub fn archive_all_active_bindings_for_shutdown(
        &mut self,
        runtime_session_key: impl Fn(&str) -> Option<String>,
        probe: impl Fn(&str) -> Option<String>,
        now: DateTime<Utc>,
    ) {
        if self.state.bindings.is_empty() {
            return;
        }
        let bindings: Vec<TopicBinding> = self.state.bindings.values().cloned().collect();
        for binding in &bindings {
            let runtime = runtime_session_key(&binding.block_id);
            let block_id = binding.block_id.clone();
            let probe_block = || probe(&block_id);
            self.archive_binding_for_resume(
                binding,
                SessionKeySources { explicit: None, runtime: runtime.as_deref(), probe: Some(&probe_block) },
                false,
                now,
            );
        }
        self.persist_archived_bindings();
    }

    /// Forgets archived topics: the one archived under `block_id`, the one under `session_key`,
    /// and every one rooted at `matching_root_id`.
    pub fn prune_archived_bindings(&mut self, matching_root_id: Option<&str>, block_id: Option<&str>, session_key: Option<&str>) {
        let mut changed = false;
        if let Some(block_id) = block_id {
            changed |= self.state.archived_by_block_id.remove(block_id).is_some();
        }
        if let Some(key) = session_key.filter(|k| !k.is_empty()) {
            changed |= self.state.archived_by_session_key.remove(key).is_some();
        }
        if let Some(root) = matching_root_id.filter(|r| !r.is_empty()) {
            let before = self.state.archived_by_block_id.len() + self.state.archived_by_session_key.len();
            self.state.archived_by_block_id.retain(|_, b| b.root_message_id != root);
            self.state.archived_by_session_key.retain(|_, b| b.root_message_id != root);
            changed |= self.state.archived_by_block_id.len() + self.state.archived_by_session_key.len() != before;
        }
        if changed {
            self.persist_archived_bindings();
        }
    }

    /// Keeps the newest 64 archived topics of each kind, and saves.
    fn persist_archived_bindings(&mut self) {
        trim_to_newest(&mut self.state.archived_by_session_key, MAX_ARCHIVED_BINDINGS);
        trim_to_newest(&mut self.state.archived_by_block_id, MAX_ARCHIVED_BINDINGS);
        self.commit();
    }

    /// The topic an earlier run of this conversation, or the block this one was restored from,
    /// was bound to: from the archives or from an active binding left by a block that is gone.
    /// Resuming then continues in that topic instead of opening another. In order: the probed
    /// conversation key, the restored conversation key (only when nothing else was probed, or
    /// the same), the restored-from block (when its key does not contradict the probed one).
    /// A topic another live block streams is never taken; dead blocks bound to the same root are
    /// unbound (`on_clear_stale_block` for each), and the archives of that root forgotten.
    /// The binding comes back as it was stored (its old `block_id`).
    pub fn take_resumable_binding(
        &mut self,
        target: ResumeTarget<'_>,
        probed_session_key: Option<&str>,
        is_block_live: impl Fn(&str) -> bool,
        mut on_clear_stale_block: impl FnMut(&str),
    ) -> Option<TopicBinding> {
        let is_live: &dyn Fn(&str) -> bool = &is_block_live;
        let on_clear: &mut dyn FnMut(&str) = &mut on_clear_stale_block;

        // 1. The live conversation's key (`claude:<id>`, `codex:<id>`, ...).
        if let Some(key) = probed_session_key.filter(|k| !k.is_empty()) {
            if let Some(found) = self.take_by_session_key(target, key, is_live, on_clear) {
                return Some(found);
            }
        }

        // 2. The conversation the restored terminal resumes, before its agent opened its transcript.
        if let Some(restored_key) = target.restored_agent_session_key.filter(|k| !k.is_empty()) {
            if probed_session_key.is_none() || probed_session_key == Some(restored_key) {
                if let Some(found) = self.take_by_session_key(target, restored_key, is_live, on_clear) {
                    return Some(found);
                }
            }
        }

        // 3. The block this one was restored from (agents without a probeable session).
        if let Some(previous) = target.restored_from_block_id {
            let compatible = |candidate: &TopicBinding| match (
                probed_session_key.filter(|k| !k.is_empty()),
                candidate.agent_session_key.as_deref().filter(|k| !k.is_empty()),
            ) {
                (Some(probed), Some(saved)) => probed == saved,
                _ => true,
            };
            if let Some(archived) = self.state.archived_by_block_id.get(previous).cloned() {
                if compatible(&archived) && !self.root_in_use_by_other_live_block(&archived.root_message_id, target.block_id, None, is_live) {
                    self.clear_stale_bindings_sharing_root(&archived.root_message_id, target.block_id, is_live, on_clear);
                    self.prune_archived_bindings(Some(&archived.root_message_id), Some(previous), archived.agent_session_key.as_deref());
                    return Some(archived);
                }
            }
            if let Some(stale) = self.state.bindings.get(previous).cloned() {
                if !is_live(previous)
                    && compatible(&stale)
                    && !self.root_in_use_by_other_live_block(&stale.root_message_id, target.block_id, Some(previous), is_live)
                {
                    self.clear_stale_bindings_sharing_root(&stale.root_message_id, target.block_id, is_live, on_clear);
                    self.prune_archived_bindings(Some(&stale.root_message_id), Some(previous), stale.agent_session_key.as_deref());
                    return Some(stale);
                }
            }
        }
        None
    }

    /// Steps 1 and 2 of `take_resumable_binding`: the topic archived under `key`, else an active
    /// binding of a dead block that followed the same conversation.
    fn take_by_session_key(
        &mut self,
        target: ResumeTarget<'_>,
        key: &str,
        is_live: &dyn Fn(&str) -> bool,
        on_clear: &mut dyn FnMut(&str),
    ) -> Option<TopicBinding> {
        if let Some(archived) = self.state.archived_by_session_key.get(key).cloned() {
            if !self.root_in_use_by_other_live_block(&archived.root_message_id, target.block_id, None, is_live) {
                self.clear_stale_bindings_sharing_root(&archived.root_message_id, target.block_id, is_live, on_clear);
                self.prune_archived_bindings(Some(&archived.root_message_id), Some(&archived.block_id), Some(key));
                return Some(archived);
            }
        }
        let stale = self
            .state
            .bindings
            .iter()
            .find(|(block, b)| block.as_str() != target.block_id && b.agent_session_key.as_deref() == Some(key) && !is_live(block))
            .map(|(_, b)| b.clone())?;
        if self.root_in_use_by_other_live_block(&stale.root_message_id, target.block_id, Some(&stale.block_id), is_live) {
            return None;
        }
        self.clear_stale_bindings_sharing_root(&stale.root_message_id, target.block_id, is_live, on_clear);
        self.prune_archived_bindings(Some(&stale.root_message_id), Some(&stale.block_id), Some(key));
        Some(stale)
    }

    /// Whether a live block other than `target` (and `ignoring`) streams `root`. An empty root
    /// counts as in use: it is never resumed.
    fn root_in_use_by_other_live_block(&self, root: &str, target: &str, ignoring: Option<&str>, is_live: &dyn Fn(&str) -> bool) -> bool {
        if root.is_empty() {
            return true;
        }
        self.state.bindings.iter().any(|(block, b)| {
            b.root_message_id == root && block.as_str() != target && Some(block.as_str()) != ignoring && is_live(block)
        })
    }

    /// Unbinds every dead block other than `keeping` bound to `root`.
    fn clear_stale_bindings_sharing_root(&mut self, root: &str, keeping: &str, is_live: &dyn Fn(&str) -> bool, on_clear: &mut dyn FnMut(&str)) {
        if root.is_empty() {
            return;
        }
        let stale: Vec<String> = self
            .state
            .bindings
            .iter()
            .filter(|(block, b)| b.root_message_id == root && block.as_str() != keeping && !is_live(block))
            .map(|(block, _)| block.clone())
            .collect();
        for block in stale {
            self.state.bindings.remove(&block);
            self.touch();
            on_clear(&block);
        }
    }

    // MARK: - Disconnect

    /// Forgets every topic, group, `/primary` choice, exited root and archive (the bot was
    /// disconnected), and saves. The record of the app import stays, so it is not imported again;
    /// so do the routes, which say where tabs' topics open once a bot is connected again (the
    /// app's `resetForDisconnect` keeps them too).
    pub fn reset_for_disconnect(&mut self) {
        let app_imported_at = self.state.app_imported_at;
        let pane_routes = std::mem::take(&mut self.state.pane_routes);
        let recent_route_chats = std::mem::take(&mut self.state.recent_route_chats);
        let session_default_routes = std::mem::take(&mut self.state.session_default_routes);
        self.state = StoreState { app_imported_at, pane_routes, recent_route_chats, session_default_routes, ..StoreState::default() };
        self.commit();
    }

    // MARK: - Import from the app

    /// When the app's topics were imported, if they were.
    pub fn app_imported_at(&self) -> Option<DateTime<Utc>> {
        self.state.app_imported_at
    }

    /// Takes the app's topics once (see `legacy` for the values). `map_pane` turns an app pane
    /// UUID into the server's block id (`None`: not one of the server's blocks). Active topics,
    /// archives by pane and group bindings of a pane without a block are dropped; topics archived
    /// by conversation are kept even then (with an empty block id), since a resume finds them by
    /// conversation. The server's own bindings win over the app's for the same block or group.
    /// Entries that do not decode are skipped (the app lost a whole key when one did not).
    pub fn import_app_defaults(
        &mut self,
        app: &AppTopicDefaults,
        map_pane: impl Fn(&str) -> Option<String>,
        now: DateTime<Utc>,
    ) -> AppImportOutcome {
        if self.state.app_imported_at.is_some() {
            return AppImportOutcome { reason: Some("the app's topics were already imported".into()), ..Default::default() };
        }
        let mut outcome = AppImportOutcome { imported: true, ..Default::default() };
        let mut undecodable = 0usize;

        let import_binding = |pane_hint: Option<&str>, value: &Value, undecodable: &mut usize| -> Option<(TopicBinding, Option<String>)> {
            let mut binding: TopicBinding = match serde_json::from_value(value.clone()) {
                Ok(binding) => binding,
                Err(_) => {
                    *undecodable += 1;
                    return None;
                }
            };
            let pane = pane_hint.map(str::to_string).or_else(|| binding.pane_id.clone());
            let app_block = std::mem::take(&mut binding.block_id);
            binding.app_block_id = (!app_block.is_empty()).then_some(app_block);
            binding.pane_id = pane.clone();
            if binding.binding_id.is_empty() {
                binding.binding_id = uuid::Uuid::new_v4().to_string();
            }
            let block = pane.as_deref().and_then(&map_pane);
            Some((binding, block))
        };

        // Active topics, keyed by pane.
        for (pane, value) in decode_entries(&app.topic_bindings, &mut undecodable) {
            let Some((mut binding, block)) = import_binding(Some(&pane), &value, &mut undecodable) else { continue };
            let Some(block) = block else {
                outcome.topics_dropped_unmapped += 1;
                continue;
            };
            if self.state.bindings.contains_key(&block) {
                outcome.topics_kept_existing += 1;
                continue;
            }
            binding.block_id = block.clone();
            self.state.bindings.insert(block, binding);
            outcome.topics += 1;
        }

        // Archived by conversation.
        for (key, value) in decode_entries(&app.archived_by_session_key, &mut undecodable) {
            let Some((mut binding, block)) = import_binding(None, &value, &mut undecodable) else { continue };
            if key.is_empty() || self.state.archived_by_session_key.contains_key(&key) {
                continue;
            }
            match block {
                Some(block) => binding.block_id = block,
                None => outcome.archived_by_session_key_unmapped += 1,
            }
            self.state.archived_by_session_key.insert(key, binding);
            outcome.archived_by_session_key += 1;
        }

        // Archived by pane.
        for (pane, value) in decode_entries(&app.archived_by_pane_id, &mut undecodable) {
            let Some((mut binding, block)) = import_binding(Some(&pane), &value, &mut undecodable) else { continue };
            let Some(block) = block else {
                outcome.archived_by_block_dropped_unmapped += 1;
                continue;
            };
            if self.state.archived_by_block_id.contains_key(&block) {
                continue;
            }
            binding.block_id = block.clone();
            self.state.archived_by_block_id.insert(block, binding);
            outcome.archived_by_block += 1;
        }
        trim_to_newest(&mut self.state.archived_by_session_key, MAX_ARCHIVED_BINDINGS);
        trim_to_newest(&mut self.state.archived_by_block_id, MAX_ARCHIVED_BINDINGS);

        // Flat group bindings, keyed by chat.
        for (chat, value) in decode_entries(&app.group_bindings, &mut undecodable) {
            let mut group: GroupBinding = match serde_json::from_value(value) {
                Ok(group) => group,
                Err(_) => {
                    undecodable += 1;
                    continue;
                }
            };
            let Some(block) = group.pane_id.as_deref().and_then(&map_pane) else {
                outcome.group_bindings_dropped_unmapped += 1;
                continue;
            };
            let chat_id = if group.chat_id.trim().is_empty() { chat.trim().to_string() } else { group.chat_id.trim().to_string() };
            if chat_id.is_empty()
                || self.state.group_bindings.contains_key(&chat_id)
                || self.state.group_bindings.values().any(|g| g.block_id == block)
            {
                outcome.group_bindings_kept_existing += 1;
                continue;
            }
            group.chat_id = chat_id.clone();
            group.block_id = block;
            self.state.group_bindings.insert(chat_id, group);
            outcome.group_bindings += 1;
        }

        // `/primary` choices.
        if let Value::Object(map) = &app.group_primary_bot {
            for (chat, value) in map {
                let chat = chat.trim();
                let Some(value) = value.as_bool() else {
                    undecodable += 1;
                    continue;
                };
                if chat.is_empty() || self.state.group_primary_bot_overrides.contains_key(chat) {
                    continue;
                }
                self.state.group_primary_bot_overrides.insert(chat.to_string(), value);
                outcome.primary_bot_overrides += 1;
            }
        }

        // Exited roots (oldest first, the newest 128 kept).
        if let Value::Array(items) = &app.exited_root_message_ids {
            for id in items {
                match id.as_str() {
                    Some(id) if !id.is_empty() && !self.is_exited_root_message_id(id) => {
                        self.state.exited_root_message_ids.push(id.to_string());
                        outcome.exited_root_message_ids += 1;
                    }
                    Some(_) => {}
                    None => undecodable += 1,
                }
            }
            let list = &mut self.state.exited_root_message_ids;
            if list.len() > MAX_EXITED_ROOT_MESSAGE_IDS {
                let excess = list.len() - MAX_EXITED_ROOT_MESSAGE_IDS;
                list.drain(..excess);
            }
        }

        outcome.undecodable = undecodable;
        self.state.app_imported_at = Some(now);
        self.commit();
        info!(?outcome, "imported the app's Feishu topics");
        outcome
    }
}

/// The entries of one of the app's dictionaries (`legacy::dictionary_entries`); a value of
/// another shape counts as one undecodable entry.
fn decode_entries(value: &Value, undecodable: &mut usize) -> Vec<(String, Value)> {
    match legacy::dictionary_entries(value, undecodable) {
        Some(entries) => entries,
        None => {
            *undecodable += 1;
            Vec::new()
        }
    }
}

/// Keeps the `max` most recently updated entries.
fn trim_to_newest(map: &mut BTreeMap<String, TopicBinding>, max: usize) {
    if map.len() <= max {
        return;
    }
    let mut by_age: Vec<(DateTime<Utc>, String)> = map.iter().map(|(k, b)| (b.last_updated_at, k.clone())).collect();
    by_age.sort_by(|a, b| b.0.cmp(&a.0));
    for (_, key) in by_age.into_iter().skip(max) {
        map.remove(&key);
    }
}

fn set_aside(path: &Path) {
    let stamp = Utc::now().format("%Y%m%dT%H%M%SZ");
    let mut aside = path.as_os_str().to_owned();
    aside.push(format!(".unreadable-{stamp}"));
    let _ = std::fs::rename(path, PathBuf::from(aside));
}
