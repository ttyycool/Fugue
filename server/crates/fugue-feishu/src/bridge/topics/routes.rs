//! Topic routes in the store: where one block's Feishu topics open (`FeishuPaneRoute`), the
//! groups recently chosen for a route, and each session's default group for its new tabs
//! (`FeishuGroupDefaultRoute`, which the app kept on its workspace session).
//!
//! A routed block opens each agent session as its own topic in the route's group instead of
//! the default target; many blocks may route to one group. A route outlives the agent running
//! in the block and ends when the block closes. Like group bindings, every change is saved at
//! once.

use super::binding::flex_date;
use super::TopicStore;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};

/// The recently chosen groups kept (`recordRecentRouteChat`).
pub const MAX_RECENT_ROUTE_CHATS: usize = 50;

/// `FeishuPaneRoute`: the group one block's topics open in.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PaneRoute {
    #[serde(rename = "chatID")]
    pub chat_id: String,
    #[serde(rename = "chatName")]
    pub chat_name: String,
    /// The group's `chat_mode` when the route was set (`group` or `topic`), if Feishu told it.
    #[serde(rename = "chatMode", default, skip_serializing_if = "Option::is_none")]
    pub chat_mode: Option<String>,
    /// The server's block id (the app kept a pane UUID).
    #[serde(rename = "blockID", default)]
    pub block_id: String,
    #[serde(rename = "routedAt", with = "flex_date")]
    pub routed_at: DateTime<Utc>,
}

/// `FeishuGroupDefaultRoute`: the group the new tabs of one session inherit as their route.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionDefaultRoute {
    #[serde(rename = "chatID")]
    pub chat_id: String,
    #[serde(rename = "chatName")]
    pub chat_name: String,
    #[serde(rename = "chatMode", default, skip_serializing_if = "Option::is_none")]
    pub chat_mode: Option<String>,
}

impl SessionDefaultRoute {
    /// `displayName`: the group's name, else its id.
    pub fn display_name(&self) -> &str {
        let name = self.chat_name.trim();
        if name.is_empty() {
            &self.chat_id
        } else {
            name
        }
    }
}

fn clean_mode(chat_mode: Option<&str>) -> Option<String> {
    chat_mode.map(str::trim).filter(|m| !m.is_empty()).map(str::to_string)
}

impl TopicStore {
    // MARK: - Block routes

    pub fn pane_routes(&self) -> &BTreeMap<String, PaneRoute> {
        &self.state.pane_routes
    }

    pub fn pane_route(&self, block_id: &str) -> Option<&PaneRoute> {
        self.state.pane_routes.get(block_id)
    }

    /// `setPaneRoute`: `block_id`'s topics open in `chat_id` from now on, replacing any earlier
    /// route. An empty name becomes the chat id. `record_recent` also notes the group as
    /// recently chosen (a choice someone made; not a route handed back for a restored tab).
    pub fn set_pane_route(
        &mut self,
        chat_id: &str,
        chat_name: &str,
        chat_mode: Option<&str>,
        block_id: &str,
        now: DateTime<Utc>,
        record_recent: bool,
    ) -> PaneRoute {
        let clean_chat_id = chat_id.trim();
        let clean_name = chat_name.trim();
        let route = PaneRoute {
            chat_id: clean_chat_id.to_string(),
            chat_name: if clean_name.is_empty() { clean_chat_id.to_string() } else { clean_name.to_string() },
            chat_mode: clean_mode(chat_mode),
            block_id: block_id.to_string(),
            routed_at: now,
        };
        self.state.pane_routes.insert(block_id.to_string(), route.clone());
        if record_recent {
            self.note_recent_route_chat(clean_chat_id, now);
        }
        self.commit();
        route
    }

    /// `removePaneRoute`.
    pub fn remove_pane_route(&mut self, block_id: &str) -> Option<PaneRoute> {
        let removed = self.state.pane_routes.remove(block_id);
        if removed.is_some() {
            self.commit();
        }
        removed
    }

    /// `migratePaneRoute`: moves a route from a block of the previous run to the block restored
    /// in its place, unless the new block already has a route.
    pub fn migrate_pane_route(&mut self, from_block_id: &str, to_block_id: &str) {
        if from_block_id == to_block_id || self.state.pane_routes.contains_key(to_block_id) {
            return;
        }
        let Some(mut route) = self.state.pane_routes.remove(from_block_id) else { return };
        route.block_id = to_block_id.to_string();
        self.state.pane_routes.insert(to_block_id.to_string(), route);
        self.commit();
    }

    /// `prunePaneRoutes`: drops the routes of blocks that are no longer open; the ones dropped.
    pub fn prune_pane_routes(&mut self, live_block_ids: &HashSet<String>) -> Vec<PaneRoute> {
        let stale: Vec<PaneRoute> = self
            .state
            .pane_routes
            .iter()
            .filter(|(block, _)| !live_block_ids.contains(block.as_str()))
            .map(|(_, route)| route.clone())
            .collect();
        if stale.is_empty() {
            return stale;
        }
        self.state.pane_routes.retain(|block, _| live_block_ids.contains(block.as_str()));
        self.commit();
        stale
    }

    // MARK: - Recently chosen groups

    /// `recentRouteDate`: when the group was last chosen for a route, if it is remembered.
    pub fn recent_route_date(&self, chat_id: &str) -> Option<DateTime<Utc>> {
        self.state.recent_route_chats.get(chat_id.trim()).copied()
    }

    /// `recordRecentRouteChat`: remembers that the group was chosen at `date` (the newest 50).
    pub fn record_recent_route_chat(&mut self, chat_id: &str, date: DateTime<Utc>) {
        if self.note_recent_route_chat(chat_id, date) {
            self.commit();
        }
    }

    /// Notes the choice without saving; false when an entry as new was already there.
    fn note_recent_route_chat(&mut self, chat_id: &str, date: DateTime<Utc>) -> bool {
        let clean_chat_id = chat_id.trim();
        if clean_chat_id.is_empty() || self.state.recent_route_chats.get(clean_chat_id).is_some_and(|existing| *existing >= date) {
            return false;
        }
        let recent = &mut self.state.recent_route_chats;
        recent.insert(clean_chat_id.to_string(), date);
        if recent.len() > MAX_RECENT_ROUTE_CHATS {
            let mut by_age: Vec<(DateTime<Utc>, String)> = recent.iter().map(|(chat, at)| (*at, chat.clone())).collect();
            by_age.sort_by(|a, b| b.0.cmp(&a.0));
            for (_, chat) in by_age.into_iter().skip(MAX_RECENT_ROUTE_CHATS) {
                recent.remove(&chat);
            }
        }
        true
    }

    // MARK: - Session defaults

    pub fn session_default_routes(&self) -> &BTreeMap<String, SessionDefaultRoute> {
        &self.state.session_default_routes
    }

    pub fn session_default_route(&self, session_id: &str) -> Option<&SessionDefaultRoute> {
        self.state.session_default_routes.get(session_id)
    }

    /// `setFeishuDefaultRoute`: the group new tabs of `session_id` inherit; `None`, or an empty
    /// chat id, clears it. What the session's default is afterwards.
    pub fn set_session_default_route(
        &mut self,
        session_id: &str,
        route: Option<(&str, &str, Option<&str>)>,
    ) -> Option<SessionDefaultRoute> {
        let next = route.and_then(|(chat_id, chat_name, chat_mode)| {
            let clean_chat_id = chat_id.trim();
            let clean_name = chat_name.trim();
            (!clean_chat_id.is_empty()).then(|| SessionDefaultRoute {
                chat_id: clean_chat_id.to_string(),
                chat_name: if clean_name.is_empty() { clean_chat_id.to_string() } else { clean_name.to_string() },
                chat_mode: clean_mode(chat_mode),
            })
        });
        if self.state.session_default_routes.get(session_id) == next.as_ref() {
            return next;
        }
        match &next {
            Some(route) => {
                self.state.session_default_routes.insert(session_id.to_string(), route.clone());
            }
            None => {
                self.state.session_default_routes.remove(session_id);
            }
        }
        self.commit();
        next
    }

    /// Drops the defaults of sessions that are gone; the ones dropped (by session id).
    pub fn prune_session_default_routes(&mut self, live_session_ids: &HashSet<String>) -> Vec<String> {
        let stale: Vec<String> = self
            .state
            .session_default_routes
            .keys()
            .filter(|session| !live_session_ids.contains(session.as_str()))
            .cloned()
            .collect();
        if stale.is_empty() {
            return stale;
        }
        self.state.session_default_routes.retain(|session, _| live_session_ids.contains(session.as_str()));
        self.commit();
        stale
    }
}
