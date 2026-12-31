//! Collaborator grants (L1 access): a port of `FeishuCollaboratorScope` and
//! `FeishuCollaboratorGrant` (`apps/macos/Sources/Terminal/FeishuBridgePreferences.swift`) and of the grant
//! list the app kept in `FeishuBridgePreferences.collaboratorGrants`, now a file of the server's
//! own, `feishu-grants.json`.
//!
//! # JSON
//!
//! A grant reads and writes as the app's `JSONEncoder()` encodes one (plain encoder, so dates are
//! Swift's default `deferredToDate`: seconds since 2001-01-01T00:00:00Z as a JSON number, and
//! absent optionals are left out):
//!
//! ```json
//! {"id":"topic:block:6f1c…:ou_alice","granteeOpenID":"ou_alice","granteeName":"Alice",
//!  "scope":"topic","chatID":"oc_team","rootMessageID":"om_root","blockID":"block:6f1c…",
//!  "remainingMessages":2,"expiresAt":787000000.5,"createdAt":786996400.5}
//! ```
//!
//! `scope` is `topic`, `chat` or `global`. The one difference from the app's encoding is the
//! session: the app wrote its pane's UUID as `paneID`; the server names the session by its block
//! id, `blockID` (a string). The app's own `Codable` decodes the server's JSON as it is (an
//! unknown `blockID` is ignored, a missing `paneID` reads as nil), and dates written as ISO 8601
//! strings are accepted on input too. `import_app_grants` takes the app's array with `paneID`
//! and turns each pane into a block id through a caller-supplied map.

use chrono::{DateTime, TimeZone, Utc};
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use fugue_conversations::private_file::write_private_file;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use tracing::warn;

pub const GRANTS_FILE: &str = "feishu-grants.json";

/// What a grant reaches (`FeishuCollaboratorScope`; raw values are persisted).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FeishuCollaboratorScope {
    /// One bound session (its block, or its topic's root message).
    Topic,
    /// Every bound session in one group chat (`chat_id`).
    Chat,
    /// Every bound session, whatever the chat.
    Global,
}

impl FeishuCollaboratorScope {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Topic => "topic",
            Self::Chat => "chat",
            Self::Global => "global",
        }
    }

    /// Topic, then chat, then global: a narrower grant wins when several match.
    pub fn rank(self) -> u8 {
        match self {
            Self::Topic => 0,
            Self::Chat => 1,
            Self::Global => 2,
        }
    }

    /// `badgeLabel`: `Topic`, `Group`, `Global`.
    pub fn badge_label(self) -> String {
        match self {
            Self::Topic => l("Topic"),
            Self::Chat => l("Group"),
            Self::Global => l("Global"),
        }
    }

    /// How `/grants`, the grant confirmation and Settings name the scope: `This thread`,
    /// `This group`, `Global`.
    pub fn description(self) -> String {
        match self {
            Self::Topic => l("This thread"),
            Self::Chat => l("This group"),
            Self::Global => l("Global"),
        }
    }
}

/// One collaborator grant (`FeishuCollaboratorGrant`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FeishuCollaboratorGrant {
    pub id: String,
    /// The collaborator's `open_id` (`ou_…`), or `*` for every member of the topic or group.
    #[serde(rename = "granteeOpenID")]
    pub grantee_open_id: String,
    #[serde(rename = "granteeName")]
    pub grantee_name: String,
    pub scope: FeishuCollaboratorScope,
    #[serde(rename = "chatID")]
    pub chat_id: String,
    #[serde(rename = "rootMessageID", default, skip_serializing_if = "Option::is_none")]
    pub root_message_id: Option<String>,
    /// The session's block id. The app kept its pane's UUID here (`paneID`).
    #[serde(rename = "blockID", default, skip_serializing_if = "Option::is_none")]
    pub block_id: Option<String>,
    /// `None`: unlimited prompts while active; otherwise counts down per delivered prompt.
    #[serde(rename = "remainingMessages", default, skip_serializing_if = "Option::is_none")]
    pub remaining_messages: Option<i64>,
    /// `None`: valid until revoked or the session closes.
    #[serde(rename = "expiresAt", default, skip_serializing_if = "Option::is_none", with = "swift_date::option")]
    pub expires_at: Option<DateTime<Utc>>,
    #[serde(rename = "createdAt", with = "swift_date")]
    pub created_at: DateTime<Utc>,
}

/// The fields of a new grant (the arguments of the app's `FeishuCollaboratorGrant.init`).
#[derive(Debug, Clone, PartialEq)]
pub struct NewGrant {
    pub grantee_open_id: String,
    pub grantee_name: String,
    pub scope: FeishuCollaboratorScope,
    pub chat_id: String,
    pub root_message_id: Option<String>,
    pub block_id: Option<String>,
    pub remaining_messages: Option<i64>,
    pub expires_at: Option<DateTime<Utc>>,
    /// `None` is now.
    pub created_at: Option<DateTime<Utc>>,
}

impl NewGrant {
    pub fn new(grantee_open_id: impl Into<String>, grantee_name: impl Into<String>, scope: FeishuCollaboratorScope) -> Self {
        Self {
            grantee_open_id: grantee_open_id.into(),
            grantee_name: grantee_name.into(),
            scope,
            chat_id: String::new(),
            root_message_id: None,
            block_id: None,
            remaining_messages: None,
            expires_at: None,
            created_at: None,
        }
    }

    pub fn chat(mut self, chat_id: impl Into<String>) -> Self {
        self.chat_id = chat_id.into();
        self
    }

    pub fn root_message(mut self, root_message_id: impl Into<String>) -> Self {
        self.root_message_id = Some(root_message_id.into());
        self
    }

    pub fn block(mut self, block_id: impl Into<String>) -> Self {
        self.block_id = Some(block_id.into());
        self
    }

    pub fn remaining(mut self, messages: i64) -> Self {
        self.remaining_messages = Some(messages);
        self
    }

    pub fn expires(mut self, at: DateTime<Utc>) -> Self {
        self.expires_at = Some(at);
        self
    }

    pub fn created(mut self, at: DateTime<Utc>) -> Self {
        self.created_at = Some(at);
        self
    }

    pub fn build(self) -> FeishuCollaboratorGrant {
        FeishuCollaboratorGrant {
            id: FeishuCollaboratorGrant::id_for(
                self.scope,
                &self.chat_id,
                self.root_message_id.as_deref(),
                self.block_id.as_deref(),
                &self.grantee_open_id,
            ),
            grantee_open_id: self.grantee_open_id,
            grantee_name: self.grantee_name,
            scope: self.scope,
            chat_id: self.chat_id,
            root_message_id: self.root_message_id,
            block_id: self.block_id,
            remaining_messages: self.remaining_messages,
            expires_at: self.expires_at,
            created_at: self.created_at.unwrap_or_else(Utc::now),
        }
    }
}

impl FeishuCollaboratorGrant {
    /// `<scope>:<target>:<grantee>`, the target being the session (its block id, else its root
    /// message id, else the chat) for a topic grant, the chat for a chat grant and `all` for a
    /// global one. The app used its pane's UUID in lower case where the server uses the block id.
    pub fn id_for(
        scope: FeishuCollaboratorScope,
        chat_id: &str,
        root_message_id: Option<&str>,
        block_id: Option<&str>,
        grantee_open_id: &str,
    ) -> String {
        let target = match scope {
            FeishuCollaboratorScope::Topic => block_id.or(root_message_id).unwrap_or(chat_id),
            FeishuCollaboratorScope::Chat => chat_id,
            FeishuCollaboratorScope::Global => "all",
        };
        format!("{}:{}:{}", scope.raw(), target, grantee_open_id)
    }

    /// Past its expiry, or out of messages.
    pub fn is_expired(&self, now: DateTime<Utc>) -> bool {
        if let Some(expires_at) = self.expires_at {
            if now >= expires_at {
                return true;
            }
        }
        matches!(self.remaining_messages, Some(remaining) if remaining <= 0)
    }

    pub fn is_wildcard(&self) -> bool {
        self.grantee_open_id == "*"
    }

    /// Who Settings shows: `All group members` for `*`, else the name, else the open id.
    pub fn grantee_display_name(&self) -> String {
        if self.is_wildcard() {
            l("All group members")
        } else if self.grantee_name.is_empty() {
            self.grantee_open_id.clone()
        } else {
            self.grantee_name.clone()
        }
    }

    /// `N msg(s) left` or `Unlimited msgs`.
    pub fn quota_label(&self) -> String {
        match self.remaining_messages {
            Some(n) => lf!("%d msg(s) left", n),
            None => l("Unlimited msgs"),
        }
    }

    /// `N min left` (rounded up, at least 1) or `No expiry`.
    pub fn expiry_label(&self, now: DateTime<Utc>) -> String {
        match self.expires_at {
            Some(expires_at) => {
                let minutes = (seconds_between(now, expires_at) / 60.0).ceil();
                lf!("%d min left", (minutes as i64).max(1))
            }
            None => l("No expiry"),
        }
    }

    /// Settings' line under a grant (`grantSummaryLine`): `This thread · 2 msg(s) left · 60 min left`.
    pub fn summary_line(&self, now: DateTime<Utc>) -> String {
        format!("{} · {} · {}", self.scope.description(), self.quota_label(), self.expiry_label(now))
    }

    /// The grant's line in `/grants`: `• **👤 Alice** · `This thread` · … · …`.
    pub fn list_line(&self, now: DateTime<Utc>) -> String {
        let who = if self.is_wildcard() {
            let scope_name = if self.grantee_name.is_empty() { l("Current scope") } else { self.grantee_name.clone() };
            format!("👥 {} ({})", l("All members"), scope_name)
        } else {
            let name = if self.grantee_name.is_empty() { &self.grantee_open_id } else { &self.grantee_name };
            format!("👤 {name}")
        };
        format!(
            "• **{}** · `{}` · {} · {}",
            crate::card20::escape_markdown_inline(&who),
            self.scope.description(),
            self.quota_label(),
            self.expiry_label(now)
        )
    }
}

/// `later - earlier` in seconds (`timeIntervalSince`).
pub(crate) fn seconds_between(earlier: DateTime<Utc>, later: DateTime<Utc>) -> f64 {
    let delta = later - earlier;
    match delta.num_nanoseconds() {
        Some(ns) => ns as f64 / 1e9,
        None => delta.num_milliseconds() as f64 / 1e3,
    }
}

/// Changes to a grant list, applied in order: removals by id, then additions (each replacing a
/// grant with the same id).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct GrantChanges {
    pub removed_ids: Vec<String>,
    pub added: Vec<FeishuCollaboratorGrant>,
}

impl GrantChanges {
    pub fn is_empty(&self) -> bool {
        self.removed_ids.is_empty() && self.added.is_empty()
    }

    /// `grants` with these changes.
    pub fn apply_to(&self, grants: &mut Vec<FeishuCollaboratorGrant>) {
        if !self.removed_ids.is_empty() {
            let removed: HashSet<&str> = self.removed_ids.iter().map(String::as_str).collect();
            grants.retain(|g| !removed.contains(g.id.as_str()));
        }
        for grant in &self.added {
            grants.retain(|g| g.id != grant.id);
            grants.push(grant.clone());
        }
    }
}

/// The ids of the grants that are past their expiry or out of messages (`pruneExpiredGrantsIfNeeded`).
pub fn expired_grant_ids(grants: &[FeishuCollaboratorGrant], now: DateTime<Utc>) -> Vec<String> {
    grants.iter().filter(|g| g.is_expired(now)).map(|g| g.id.clone()).collect()
}

/// What `import_app_grants` took.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct GrantImportOutcome {
    /// False when the server already had grants (its list wins) or the app's did not read.
    pub imported: bool,
    pub grants: usize,
    /// Session grants whose pane is not one of the server's blocks. They are kept (they still
    /// match by their topic's root message) without a block id.
    pub unmapped_panes: usize,
    /// Entries of the app's array that did not decode.
    pub skipped: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// A grant as the app encoded it, with its pane's UUID (`paneID`).
#[derive(Debug, Clone, Deserialize)]
struct AppGrant {
    #[serde(rename = "granteeOpenID")]
    grantee_open_id: String,
    #[serde(rename = "granteeName")]
    grantee_name: String,
    scope: FeishuCollaboratorScope,
    #[serde(rename = "chatID")]
    chat_id: String,
    #[serde(rename = "rootMessageID", default)]
    root_message_id: Option<String>,
    #[serde(rename = "paneID", default)]
    pane_id: Option<String>,
    #[serde(rename = "remainingMessages", default)]
    remaining_messages: Option<i64>,
    #[serde(rename = "expiresAt", default, with = "swift_date::option")]
    expires_at: Option<DateTime<Utc>>,
    #[serde(rename = "createdAt", with = "swift_date")]
    created_at: DateTime<Utc>,
}

/// The server's collaborator grants, in memory and (with a directory) in `feishu-grants.json`
/// (a JSON array of grants, 0600, replaced atomically). Every change is saved at once.
#[derive(Debug)]
pub struct FeishuGrantStore {
    dir: Option<PathBuf>,
    grants: Vec<FeishuCollaboratorGrant>,
}

impl FeishuGrantStore {
    /// The store kept in `dir`, loaded now (a missing or unreadable file reads as no grants;
    /// entries that do not decode are skipped).
    pub fn open(dir: impl Into<PathBuf>) -> Self {
        let mut store = Self { dir: Some(dir.into()), grants: Vec::new() };
        store.load();
        store
    }

    /// A store that keeps nothing on disk (tests).
    pub fn in_memory() -> Self {
        Self { dir: None, grants: Vec::new() }
    }

    pub fn directory(&self) -> Option<&Path> {
        self.dir.as_deref()
    }

    pub fn grants(&self) -> &[FeishuCollaboratorGrant] {
        &self.grants
    }

    /// The grants still in force at `now` (Settings' `activeGrants`).
    pub fn active_grants(&self, now: DateTime<Utc>) -> Vec<FeishuCollaboratorGrant> {
        self.grants.iter().filter(|g| !g.is_expired(now)).cloned().collect()
    }

    pub fn grant(&self, id: &str) -> Option<&FeishuCollaboratorGrant> {
        self.grants.iter().find(|g| g.id == id)
    }

    /// Reads the file again.
    pub fn load(&mut self) {
        let Some(dir) = &self.dir else { return };
        let path = dir.join(GRANTS_FILE);
        self.grants = std::fs::read(&path)
            .ok()
            .and_then(|data| serde_json::from_slice::<Value>(&data).ok())
            .and_then(|v| {
                v.as_array()
                    .map(|items| items.iter().filter_map(|item| serde_json::from_value(item.clone()).ok()).collect())
            })
            .unwrap_or_default();
    }

    /// Replaces the whole list (Settings saving its edits).
    pub fn replace_all(&mut self, grants: Vec<FeishuCollaboratorGrant>) {
        self.grants = grants;
        self.save();
    }

    /// Adds `grant`, replacing any grant with the same id.
    pub fn add(&mut self, grant: FeishuCollaboratorGrant) {
        self.grants.retain(|g| g.id != grant.id);
        self.grants.push(grant);
        self.save();
    }

    /// Applies `changes` (from `/grant`, `/ungrant`, topic sharing); saves only when it changes
    /// something.
    pub fn apply(&mut self, changes: &GrantChanges) {
        if changes.is_empty() {
            return;
        }
        changes.apply_to(&mut self.grants);
        self.save();
    }

    /// `revokeGrant(id:)`: true when there was such a grant.
    pub fn revoke(&mut self, id: &str) -> bool {
        let before = self.grants.len();
        self.grants.retain(|g| g.id != id);
        let changed = self.grants.len() != before;
        if changed {
            self.save();
        }
        changed
    }

    /// `revokeAllGrants`: how many there were.
    pub fn revoke_all(&mut self) -> usize {
        let count = self.grants.len();
        if count > 0 {
            self.grants.clear();
            self.save();
        }
        count
    }

    /// `pruneExpiredGrantsIfNeeded`: drops grants past their expiry or out of messages; returns
    /// their ids.
    pub fn prune_expired(&mut self, now: DateTime<Utc>) -> Vec<String> {
        let stale = expired_grant_ids(&self.grants, now);
        if !stale.is_empty() {
            self.grants.retain(|g| !g.is_expired(now));
            self.save();
        }
        stale
    }

    /// `pruneGrants(forClosedPaneIDs:)`: drops the session grants of sessions that closed (by
    /// block id); returns how many.
    pub fn prune_for_closed_blocks<S: AsRef<str>>(&mut self, closed_block_ids: &[S]) -> usize {
        if closed_block_ids.is_empty() || self.grants.is_empty() {
            return 0;
        }
        let closed: HashSet<&str> = closed_block_ids.iter().map(AsRef::as_ref).collect();
        let before = self.grants.len();
        self.grants.retain(|g| {
            !(g.scope == FeishuCollaboratorScope::Topic && g.block_id.as_deref().is_some_and(|b| closed.contains(b)))
        });
        let removed = before - self.grants.len();
        if removed > 0 {
            self.save();
        }
        removed
    }

    /// `consumeCollaboratorQuotaIfNeeded`: one delivered prompt off the grant's quota; a grant
    /// that reaches zero is removed. Returns the messages left (`Some(0)` when it was removed),
    /// `None` when the grant is unknown or unlimited.
    pub fn consume_quota(&mut self, grant_id: &str) -> Option<i64> {
        let idx = self.grants.iter().position(|g| g.id == grant_id)?;
        let next = self.grants[idx].remaining_messages? - 1;
        if next <= 0 {
            self.grants.remove(idx);
        } else {
            self.grants[idx].remaining_messages = Some(next);
        }
        self.save();
        Some(next.max(0))
    }

    /// Takes the app's `collaboratorGrants` array (its JSON as the app encodes it), once: only
    /// while the server has no grants. `map_pane` turns the app's pane UUID (as written in
    /// `paneID`) into the server's block id. Ids are rebuilt with the server's rule (block id in
    /// place of the pane UUID).
    pub fn import_app_grants(&mut self, app_grants: &Value, map_pane: impl Fn(&str) -> Option<String>) -> GrantImportOutcome {
        if !self.grants.is_empty() {
            return GrantImportOutcome {
                reason: Some("the server already has collaborator grants".into()),
                ..Default::default()
            };
        }
        let Some(items) = app_grants.as_array() else {
            return GrantImportOutcome {
                reason: Some("the app's collaborator grants are not a list".into()),
                ..Default::default()
            };
        };
        let mut outcome = GrantImportOutcome::default();
        let mut imported = Vec::new();
        for item in items {
            let Ok(app) = serde_json::from_value::<AppGrant>(item.clone()) else {
                outcome.skipped += 1;
                continue;
            };
            let block_id = app.pane_id.as_deref().and_then(&map_pane);
            if app.pane_id.is_some() && block_id.is_none() {
                outcome.unmapped_panes += 1;
            }
            let mut grant = NewGrant {
                grantee_open_id: app.grantee_open_id,
                grantee_name: app.grantee_name,
                scope: app.scope,
                chat_id: app.chat_id,
                root_message_id: app.root_message_id,
                block_id,
                remaining_messages: app.remaining_messages,
                expires_at: app.expires_at,
                created_at: Some(app.created_at),
            }
            .build();
            if let Some(existing) = imported.iter().position(|g: &FeishuCollaboratorGrant| g.id == grant.id) {
                // The app could hold two grants under one id; the later one is what it would find.
                std::mem::swap(&mut imported[existing], &mut grant);
                continue;
            }
            imported.push(grant);
        }
        outcome.grants = imported.len();
        if imported.is_empty() {
            outcome.reason = Some("the app has no collaborator grants".into());
            return outcome;
        }
        outcome.imported = true;
        self.replace_all(imported);
        outcome
    }

    fn save(&self) {
        let Some(dir) = &self.dir else { return };
        let bytes = match serde_json::to_vec_pretty(&self.grants) {
            Ok(bytes) => bytes,
            Err(err) => {
                warn!(error = %err, "could not encode the collaborator grants");
                return;
            }
        };
        if let Err(err) = write_private_file(&dir.join(GRANTS_FILE), &bytes) {
            warn!(error = %err, "could not save the collaborator grants");
        }
    }
}

/// Dates as Swift's plain `JSONEncoder` writes them (`deferredToDate`): seconds since
/// 2001-01-01T00:00:00Z as a JSON number. ISO 8601 strings read too.
pub mod swift_date {
    use super::*;
    use serde::{Deserializer, Serializer};

    /// 2001-01-01T00:00:00Z as Unix seconds (`NSTimeIntervalSince1970`).
    pub const REFERENCE_UNIX_SECONDS: i64 = 978_307_200;

    pub fn reference_date() -> DateTime<Utc> {
        Utc.timestamp_opt(REFERENCE_UNIX_SECONDS, 0).single().expect("reference date")
    }

    /// `timeIntervalSinceReferenceDate`.
    pub fn to_reference_seconds(date: &DateTime<Utc>) -> f64 {
        seconds_between(reference_date(), *date)
    }

    /// `Date(timeIntervalSinceReferenceDate:)`; `None` for a value out of range.
    pub fn from_reference_seconds(seconds: f64) -> Option<DateTime<Utc>> {
        if !seconds.is_finite() {
            return None;
        }
        let whole = seconds.floor();
        let nanos = ((seconds - whole) * 1e9).round() as i64;
        let unix = (whole as i64).checked_add(REFERENCE_UNIX_SECONDS)?;
        Utc.timestamp_opt(unix, 0).single()?.checked_add_signed(chrono::Duration::nanoseconds(nanos))
    }

    fn from_value<E: serde::de::Error>(value: Value) -> Result<DateTime<Utc>, E> {
        match value {
            Value::Number(n) => n
                .as_f64()
                .and_then(from_reference_seconds)
                .ok_or_else(|| E::custom("date out of range")),
            Value::String(s) => DateTime::parse_from_rfc3339(s.trim())
                .map(|d| d.with_timezone(&Utc))
                .map_err(|_| E::custom(format!("not a date: {s}"))),
            other => Err(E::custom(format!("not a date: {other}"))),
        }
    }

    pub fn serialize<S: Serializer>(date: &DateTime<Utc>, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_f64(to_reference_seconds(date))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<DateTime<Utc>, D::Error> {
        from_value(Value::deserialize(d)?)
    }

    pub mod option {
        use super::*;

        pub fn serialize<S: Serializer>(date: &Option<DateTime<Utc>>, s: S) -> Result<S::Ok, S::Error> {
            match date {
                Some(date) => s.serialize_some(&to_reference_seconds(date)),
                None => s.serialize_none(),
            }
        }

        pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<DateTime<Utc>>, D::Error> {
            match Value::deserialize(d)? {
                Value::Null => Ok(None),
                value => from_value(value).map(Some),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_conversations::i18n::{l_in, Language};
    use serde_json::json;

    fn utc(unix: i64) -> DateTime<Utc> {
        Utc.timestamp_opt(unix, 0).unwrap()
    }

    fn temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-grants-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn grant_ids_follow_the_apps_rule_with_the_block_id_in_place_of_the_pane() {
        let topic = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Topic)
            .chat("oc_1")
            .root_message("om_root")
            .block("block:p1")
            .build();
        assert_eq!(topic.id, "topic:block:p1:ou_a");
        let by_root = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Topic).chat("oc_1").root_message("om_root").build();
        assert_eq!(by_root.id, "topic:om_root:ou_a");
        let by_chat = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Topic).chat("oc_1").build();
        assert_eq!(by_chat.id, "topic:oc_1:ou_a");
        let chat = NewGrant::new("*", "Team", FeishuCollaboratorScope::Chat).chat("oc_1").root_message("om_x").build();
        assert_eq!(chat.id, "chat:oc_1:*");
        let global = NewGrant::new("ou_b", "B", FeishuCollaboratorScope::Global).chat("oc_1").build();
        assert_eq!(global.id, "global:all:ou_b");
    }

    #[test]
    fn a_grant_expires_at_its_time_or_when_its_messages_run_out() {
        let now = utc(1_800_000_000);
        let open = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Global).build();
        assert!(!open.is_expired(now));
        let timed = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Global).expires(now).build();
        assert!(timed.is_expired(now), "expiry is inclusive");
        assert!(!timed.is_expired(now - chrono::Duration::seconds(1)));
        let used_up = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Global).remaining(0).build();
        assert!(used_up.is_expired(now));
        let one_left = NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Global).remaining(1).build();
        assert!(!one_left.is_expired(now));
    }

    #[test]
    fn json_matches_the_apps_codable_encoding() {
        // 2026-12-10T00:00:00Z is 818_553_600 s after 2001-01-01.
        let created = utc(1_796_860_800);
        let grant = NewGrant::new("ou_alice", "Alice", FeishuCollaboratorScope::Topic)
            .chat("oc_team")
            .root_message("om_root")
            .block("block:abc")
            .remaining(2)
            .expires(created + chrono::Duration::milliseconds(3_600_500))
            .created(created)
            .build();
        let value = serde_json::to_value(&grant).unwrap();
        assert_eq!(
            value,
            json!({
                "id": "topic:block:abc:ou_alice",
                "granteeOpenID": "ou_alice",
                "granteeName": "Alice",
                "scope": "topic",
                "chatID": "oc_team",
                "rootMessageID": "om_root",
                "blockID": "block:abc",
                "remainingMessages": 2,
                "expiresAt": 818_557_200.5,
                "createdAt": 818_553_600.0
            })
        );
        let back: FeishuCollaboratorGrant = serde_json::from_value(value).unwrap();
        assert_eq!(back, grant);

        // Absent optionals are left out, as the app's encoder does.
        let plain = NewGrant::new("*", "", FeishuCollaboratorScope::Global).created(created).build();
        assert_eq!(
            serde_json::to_value(&plain).unwrap(),
            json!({"id": "global:all:*", "granteeOpenID": "*", "granteeName": "", "scope": "global", "chatID": "", "createdAt": 818_553_600.0})
        );

        // ISO 8601 dates read too.
        let iso: FeishuCollaboratorGrant = serde_json::from_value(json!({
            "id": "x", "granteeOpenID": "ou_a", "granteeName": "", "scope": "chat", "chatID": "oc",
            "createdAt": "2026-12-10T00:00:00Z", "expiresAt": "2026-12-10T01:00:00Z"
        }))
        .unwrap();
        assert_eq!(iso.created_at, created);
        assert_eq!(iso.expires_at, Some(created + chrono::Duration::hours(1)));
    }

    #[test]
    fn display_helpers_word_grants_as_settings_and_grants_list_do() {
        // The texts are the app's (`l`); the language is whatever the process runs in.
        let now = utc(1_800_000_000);
        let grant = NewGrant::new("ou_alice", "Alice", FeishuCollaboratorScope::Topic)
            .remaining(2)
            .expires(now + chrono::Duration::seconds(61))
            .build();
        let two_left = lf!("%d msg(s) left", 2);
        let two_min = lf!("%d min left", 2);
        assert_eq!(grant.grantee_display_name(), "Alice");
        assert_eq!(grant.summary_line(now), format!("{} · {two_left} · {two_min}", l("This thread")));
        assert_eq!(grant.list_line(now), format!("• **👤 Alice** · `{}` · {two_left} · {two_min}", l("This thread")));

        let everyone = NewGrant::new("*", "", FeishuCollaboratorScope::Chat).build();
        assert_eq!(everyone.grantee_display_name(), l("All group members"));
        assert_eq!(
            everyone.summary_line(now),
            format!("{} · {} · {}", l("This group"), l("Unlimited msgs"), l("No expiry"))
        );
        assert_eq!(
            everyone.list_line(now),
            format!(
                "• **👥 {} ({})** · `{}` · {} · {}",
                l("All members"),
                l("Current scope"),
                l("This group"),
                l("Unlimited msgs"),
                l("No expiry")
            )
        );
        let nameless = NewGrant::new("ou_x", "", FeishuCollaboratorScope::Global).expires(now - chrono::Duration::seconds(5)).build();
        assert_eq!(nameless.grantee_display_name(), "ou_x");
        assert_eq!(nameless.expiry_label(now), lf!("%d min left", 1), "at least one minute");
        assert_eq!(FeishuCollaboratorScope::Chat.badge_label(), l("Group"));
        assert_eq!(l_in(Language::English, "%d msg(s) left"), "%d msg(s) left");
        assert_ne!(l_in(Language::SimplifiedChinese, "This thread"), "This thread", "the app translates it");
    }

    #[test]
    fn the_store_saves_owner_only_and_reloads() {
        let dir = temp_dir();
        let now = utc(1_800_000_000);
        let mut store = FeishuGrantStore::open(&dir);
        assert!(store.grants().is_empty());
        store.add(NewGrant::new("ou_a", "A", FeishuCollaboratorScope::Chat).chat("oc_1").created(now).build());
        store.add(NewGrant::new("ou_b", "B", FeishuCollaboratorScope::Global).remaining(2).created(now).build());
        // The same id replaces.
        store.add(NewGrant::new("ou_a", "A2", FeishuCollaboratorScope::Chat).chat("oc_1").created(now).build());
        assert_eq!(store.grants().len(), 2);
        assert_eq!(store.grants()[1].grantee_name, "A2");

        let reloaded = FeishuGrantStore::open(&dir);
        assert_eq!(reloaded.grants(), store.grants());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.join(GRANTS_FILE)).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        assert_eq!(store.consume_quota("global:all:ou_b"), Some(1));
        assert_eq!(store.grant("global:all:ou_b").unwrap().remaining_messages, Some(1));
        assert_eq!(store.consume_quota("global:all:ou_b"), Some(0));
        assert!(store.grant("global:all:ou_b").is_none(), "a used-up grant is removed");
        assert_eq!(store.consume_quota("chat:oc_1:ou_a"), None, "unlimited grants are not counted");

        assert!(store.revoke("chat:oc_1:ou_a"));
        assert!(!store.revoke("chat:oc_1:ou_a"));
        assert_eq!(FeishuGrantStore::open(&dir).grants().len(), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_store_prunes_expired_used_up_and_closed_session_grants() {
        let now = utc(1_800_000_000);
        let mut store = FeishuGrantStore::in_memory();
        store.replace_all(vec![
            NewGrant::new("ou_a", "", FeishuCollaboratorScope::Topic).block("block:1").build(),
            NewGrant::new("ou_b", "", FeishuCollaboratorScope::Topic).block("block:2").build(),
            NewGrant::new("ou_c", "", FeishuCollaboratorScope::Chat).chat("oc").build(),
            NewGrant::new("ou_d", "", FeishuCollaboratorScope::Global).expires(now).build(),
            NewGrant::new("ou_e", "", FeishuCollaboratorScope::Global).remaining(0).build(),
        ]);
        assert_eq!(store.prune_expired(now), vec!["global:all:ou_d".to_string(), "global:all:ou_e".to_string()]);
        assert!(store.prune_expired(now).is_empty());
        assert_eq!(store.prune_for_closed_blocks(&["block:1", "block:9"]), 1);
        assert_eq!(store.prune_for_closed_blocks::<&str>(&[]), 0);
        let left: Vec<_> = store.grants().iter().map(|g| g.grantee_open_id.as_str()).collect();
        assert_eq!(left, ["ou_b", "ou_c"]);
        assert_eq!(store.revoke_all(), 2);
        assert_eq!(store.revoke_all(), 0);
    }

    #[test]
    fn the_apps_grants_import_once_with_panes_as_block_ids() {
        let app = json!([
            {
                "id": "topic:e621e1f8-c36c-495a-93fc-0c247a3e6e5f:ou_alice",
                "granteeOpenID": "ou_alice", "granteeName": "Alice", "scope": "topic", "chatID": "oc_team",
                "rootMessageID": "om_root", "paneID": "E621E1F8-C36C-495A-93FC-0C247A3E6E5F",
                "remainingMessages": 3, "expiresAt": 818_557_200.25, "createdAt": 818_553_600
            },
            {
                "id": "topic:aaaaaaaa-c36c-495a-93fc-0c247a3e6e5f:ou_bob",
                "granteeOpenID": "ou_bob", "granteeName": "Bob", "scope": "topic", "chatID": "oc_team",
                "rootMessageID": "om_gone", "paneID": "AAAAAAAA-C36C-495A-93FC-0C247A3E6E5F", "createdAt": 818_553_600
            },
            { "id": "chat:oc_team:*", "granteeOpenID": "*", "granteeName": "Team", "scope": "chat", "chatID": "oc_team", "createdAt": 818_553_600 },
            { "granteeOpenID": "broken" }
        ]);
        let mut store = FeishuGrantStore::in_memory();
        let outcome = store.import_app_grants(&app, |pane| {
            (pane == "E621E1F8-C36C-495A-93FC-0C247A3E6E5F").then(|| "block:e621e1f8-c36c-495a-93fc-0c247a3e6e5f".to_string())
        });
        assert_eq!(
            outcome,
            GrantImportOutcome { imported: true, grants: 3, unmapped_panes: 1, skipped: 1, reason: None }
        );
        let ids: Vec<_> = store.grants().iter().map(|g| g.id.as_str()).collect();
        assert_eq!(ids, ["topic:block:e621e1f8-c36c-495a-93fc-0c247a3e6e5f:ou_alice", "topic:om_gone:ou_bob", "chat:oc_team:*"]);
        let alice = &store.grants()[0];
        assert_eq!(alice.block_id.as_deref(), Some("block:e621e1f8-c36c-495a-93fc-0c247a3e6e5f"));
        assert_eq!(alice.remaining_messages, Some(3));
        assert_eq!(alice.expires_at, Some(utc(1_796_860_800) + chrono::Duration::milliseconds(3_600_250)));

        let again = store.import_app_grants(&app, |_| None);
        assert!(!again.imported);
        assert_eq!(store.grants().len(), 3);
    }

    #[test]
    fn grant_changes_remove_then_add_replacing_ids() {
        let mut grants = vec![
            NewGrant::new("ou_a", "", FeishuCollaboratorScope::Global).build(),
            NewGrant::new("ou_b", "", FeishuCollaboratorScope::Global).build(),
        ];
        let changes = GrantChanges {
            removed_ids: vec!["global:all:ou_a".into()],
            added: vec![NewGrant::new("ou_b", "Bee", FeishuCollaboratorScope::Global).build()],
        };
        changes.apply_to(&mut grants);
        assert_eq!(grants.len(), 1);
        assert_eq!(grants[0].grantee_name, "Bee");
    }
}
