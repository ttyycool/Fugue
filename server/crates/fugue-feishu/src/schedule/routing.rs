//! Where a scheduled task posts and which groups it may use: a port of the Mac app's
//! `FeishuScheduleRouting.swift`, reading `ScheduleSettings` in place of the app's preferences.

use super::model::{AgentActivityState, ScheduledTask, TaskState};
use super::types::{ScheduleSettings, ScheduleTarget};
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use std::collections::{BTreeSet, HashSet};
use std::fmt;

/// `FeishuResolvedScheduleDestination`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ResolvedScheduleDestination {
    Direct { open_id: String },
    Group { chat_id: String },
}

impl ResolvedScheduleDestination {
    pub fn receive_id(&self) -> &str {
        match self {
            Self::Direct { open_id } => open_id,
            Self::Group { chat_id } => chat_id,
        }
    }

    /// `open_id` or `chat_id`, as Feishu's `receive_id_type` takes it.
    pub fn receive_id_type(&self) -> &'static str {
        match self {
            Self::Direct { .. } => "open_id",
            Self::Group { .. } => "chat_id",
        }
    }

    pub fn chat_type(&self) -> &'static str {
        match self {
            Self::Direct { .. } => "p2p",
            Self::Group { .. } => "group",
        }
    }

    pub fn group_chat_id(&self) -> Option<&str> {
        match self {
            Self::Group { chat_id } => Some(chat_id),
            Self::Direct { .. } => None,
        }
    }
}

/// `FeishuScheduleTargetResolutionError`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScheduleTargetResolutionError {
    MissingOwner,
    InvalidGroupChatId(String),
}

impl fmt::Display for ScheduleTargetResolutionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingOwner => f.write_str(&l("Cannot deliver scheduled task to Direct Message because no Feishu owner is configured. Send a DM to the bot in Feishu to pair first.")),
            Self::InvalidGroupChatId(raw) => f.write_str(&lf!("Group target chat ID must start with oc_: %@", raw)),
        }
    }
}

impl std::error::Error for ScheduleTargetResolutionError {}

/// `FeishuResolvedAlertDestination`: where an alert goes, and whether it fell back to the
/// owner's direct messages from a target it could not use.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedAlertDestination {
    pub destination: ResolvedScheduleDestination,
    pub used_fallback_to_direct: bool,
    pub fallback_reason: Option<String>,
}

/// Where `task` posts under `settings`.
pub fn resolve_destination(
    task: &ScheduledTask,
    settings: &ScheduleSettings,
) -> Result<ResolvedScheduleDestination, ScheduleTargetResolutionError> {
    resolve_destination_for_target(&task.target, settings)
}

/// - `Inherit` follows `settings.default_target` (falling back to `Direct`).
/// - `Direct` is the owner's `open_id` (or the default target when it is an `ou_…`), else
///   `MissingOwner`.
/// - `Group` is that group chat.
pub fn resolve_destination_for_target(
    target: &ScheduleTarget,
    settings: &ScheduleSettings,
) -> Result<ResolvedScheduleDestination, ScheduleTargetResolutionError> {
    match target.resolved(&settings.default_target) {
        ScheduleTarget::Inherit | ScheduleTarget::Direct => {
            let owner = resolved_direct_open_id(settings);
            if owner.is_empty() {
                return Err(ScheduleTargetResolutionError::MissingOwner);
            }
            Ok(ResolvedScheduleDestination::Direct { open_id: owner })
        }
        ScheduleTarget::Group(raw) => {
            let trimmed = raw.trim();
            if !ScheduleTarget::is_valid_group_chat_id(trimmed) {
                return Err(ScheduleTargetResolutionError::InvalidGroupChatId(raw));
            }
            Ok(ResolvedScheduleDestination::Group { chat_id: trimmed.to_string() })
        }
    }
}

/// Where an alert (failure, blocked, missed, calendar) for `target` goes: a group it cannot use
/// (invalid, or refused by `group_validator`) falls back to the owner's direct messages.
pub fn resolve_alert_destination(
    target: &ScheduleTarget,
    settings: &ScheduleSettings,
    group_validator: Option<&dyn Fn(&str) -> Option<String>>,
) -> Result<ResolvedAlertDestination, ScheduleTargetResolutionError> {
    match target.resolved(&settings.default_target) {
        ScheduleTarget::Inherit | ScheduleTarget::Direct => Ok(ResolvedAlertDestination {
            destination: resolve_destination_for_target(&ScheduleTarget::Direct, settings)?,
            used_fallback_to_direct: false,
            fallback_reason: None,
        }),
        ScheduleTarget::Group(raw) => {
            let trimmed = raw.trim().to_string();
            let failure_reason = if !ScheduleTarget::is_valid_group_chat_id(&trimmed) {
                ScheduleTargetResolutionError::InvalidGroupChatId(raw.clone()).to_string()
            } else if let Some(rejection) = group_validator.and_then(|v| v(&trimmed)).filter(|r| !r.is_empty()) {
                rejection
            } else {
                return Ok(ResolvedAlertDestination {
                    destination: ResolvedScheduleDestination::Group { chat_id: trimmed },
                    used_fallback_to_direct: false,
                    fallback_reason: None,
                });
            };
            Ok(ResolvedAlertDestination {
                destination: resolve_destination_for_target(&ScheduleTarget::Direct, settings)?,
                used_fallback_to_direct: true,
                fallback_reason: Some(failure_reason),
            })
        }
    }
}

/// The owner's `open_id`, else the bridge's default target when it is a person (`ou_…`).
pub fn resolved_direct_open_id(settings: &ScheduleSettings) -> String {
    let owner = settings.trimmed_owner_open_id();
    if !owner.is_empty() {
        return owner;
    }
    let target = settings.trimmed_target_id();
    if target.starts_with("ou_") && target.chars().count() > 3 && !target.chars().any(char::is_whitespace) {
        return target;
    }
    String::new()
}

/// One root of a topic as the session-bound check reads it (`FeishuTopicBinding.chatID(forRoot:)`
/// and `chatType(forRoot:)` already resolved).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SessionTopicRoot {
    pub root_message_id: String,
    pub chat_id: Option<String>,
    pub chat_type: Option<String>,
}

/// A topic binding as the session-bound check reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionBoundTopic {
    /// Set for a topic a scheduled run created.
    pub scheduled_task_id: Option<String>,
    pub activity_state: AgentActivityState,
    /// The binding's own chat (used when it lists no roots).
    pub chat_id: Option<String>,
    pub chat_type: Option<String>,
    pub roots: Vec<SessionTopicRoot>,
}

impl SessionBoundTopic {
    pub fn is_scheduled_task_topic(&self) -> bool {
        self.scheduled_task_id.as_deref().is_some_and(|id| !id.trim().is_empty())
    }
}

/// Whether `chat_id` is a regular session's group: a flat group binding (`group_binding_chat_ids`,
/// their keys and chat ids), or a live topic not created by a scheduled task with a root in that
/// group (roots in `exited_root_message_ids` and direct-message roots do not count).
pub fn is_session_bound_group(
    chat_id: &str,
    group_binding_chat_ids: &[String],
    bound_topics: &[SessionBoundTopic],
    exited_root_message_ids: &HashSet<String>,
) -> bool {
    let clean = chat_id.trim();
    if !ScheduleTarget::is_valid_group_chat_id(clean) {
        return false;
    }
    if group_binding_chat_ids.iter().any(|c| c.trim() == clean) {
        return true;
    }
    for binding in bound_topics {
        if binding.is_scheduled_task_topic() || binding.activity_state == AgentActivityState::Exited {
            continue;
        }
        if binding.roots.is_empty() {
            let bound_chat = binding.chat_id.as_deref().unwrap_or("").trim();
            if bound_chat == clean && binding.chat_type.as_deref() != Some("p2p") {
                return true;
            }
            continue;
        }
        for root in &binding.roots {
            if exited_root_message_ids.contains(&root.root_message_id) {
                continue;
            }
            let bound_chat = root.chat_id.as_deref().unwrap_or("").trim();
            if bound_chat == clean && root.chat_type.as_deref() != Some("p2p") {
                return true;
            }
        }
    }
    false
}

/// Every `oc_…` group the default target or a task that is not completed names.
pub fn dedicated_schedule_group_ids(default_target: &ScheduleTarget, tasks: &[ScheduledTask]) -> BTreeSet<String> {
    let mut result = BTreeSet::new();
    let mut add = |target: &ScheduleTarget| {
        if let ScheduleTarget::Group(raw) = target {
            let trimmed = raw.trim();
            if ScheduleTarget::is_valid_group_chat_id(trimmed) {
                result.insert(trimmed.to_string());
            }
        }
    };
    add(default_target);
    for task in tasks.iter().filter(|t| t.state != TaskState::Completed) {
        add(&task.target);
    }
    result
}

/// Whether `chat_id` is reserved for scheduled tasks.
pub fn is_schedule_dedicated_group(chat_id: &str, default_target: &ScheduleTarget, tasks: &[ScheduledTask]) -> bool {
    let trimmed = chat_id.trim();
    ScheduleTarget::is_valid_group_chat_id(trimmed) && dedicated_schedule_group_ids(default_target, tasks).contains(trimmed)
}

pub fn session_bound_group_rejection_message(chat_id: &str) -> String {
    lf!(
        "Group %@ is already bound to a regular session and cannot be used as a scheduled task target. Unbind or close its session first, or use a dedicated group.",
        chat_id
    )
}

pub fn session_bound_group_execution_rejection_message(chat_id: &str) -> String {
    lf!(
        "Group %@ is already bound to a regular session and cannot be used for scheduled task delivery. Please change this task's target to Direct Message or another dedicated group.",
        chat_id
    )
}

pub fn dedicated_schedule_group_rejection_message() -> String {
    l("This group is dedicated to scheduled tasks and cannot be used for regular sessions. Reply inside a scheduled task's topic to continue that session, or use another group.")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::schedule::types::ScheduleTrigger;
    use fugue_conversations::i18n::{l_in, Language};

    fn task(id: &str, target: ScheduleTarget) -> ScheduledTask {
        let mut t = ScheduledTask::new(
            id,
            "Daily Brief",
            ScheduleTrigger::Cron { expression: "30 9 * * *".into(), time_zone_id: Some("Asia/Shanghai".into()) },
            "Summarize today's updates",
        );
        t.target = target;
        t
    }

    fn settings(owner: &str, target_id: &str, receive_type: &str, default_target: ScheduleTarget) -> ScheduleSettings {
        ScheduleSettings {
            owner_open_id: owner.into(),
            target_id: target_id.into(),
            receive_id_type: receive_type.into(),
            default_target,
            ..ScheduleSettings::default()
        }
    }

    // FeishuScheduleRoutingTests.testResolveDestinationCoversInheritDirectFallbackMissingOwnerAndGroup
    #[test]
    fn resolve_destination_covers_inherit_direct_fallback_missing_owner_and_group() {
        let mut prefs = settings("ou_owner_explicit", "oc_some_other_group", "chat_id", ScheduleTarget::Direct);
        let inherit = task("task-1", ScheduleTarget::Inherit);
        let dest1 = resolve_destination(&inherit, &prefs).unwrap();
        assert_eq!(dest1, ResolvedScheduleDestination::Direct { open_id: "ou_owner_explicit".into() });
        assert_eq!(dest1.receive_id(), "ou_owner_explicit");
        assert_eq!(dest1.receive_id_type(), "open_id");
        assert_eq!(dest1.chat_type(), "p2p");
        assert_eq!(dest1.group_chat_id(), None);

        prefs.default_target = ScheduleTarget::Group("oc_sched_default".into());
        let dest2 = resolve_destination(&inherit, &prefs).unwrap();
        assert_eq!(dest2, ResolvedScheduleDestination::Group { chat_id: "oc_sched_default".into() });
        assert_eq!(dest2.receive_id(), "oc_sched_default");
        assert_eq!(dest2.receive_id_type(), "chat_id");
        assert_eq!(dest2.chat_type(), "group");
        assert_eq!(dest2.group_chat_id(), Some("oc_sched_default"));

        let fallback = settings("", "ou_fallback_owner", "chat_id", ScheduleTarget::Direct);
        let direct = task("task-1", ScheduleTarget::Direct);
        assert_eq!(
            resolve_destination(&direct, &fallback).unwrap(),
            ResolvedScheduleDestination::Direct { open_id: "ou_fallback_owner".into() }
        );

        let no_owner = settings("", "oc_group_only", "chat_id", ScheduleTarget::Direct);
        let err = resolve_destination(&direct, &no_owner).unwrap_err();
        assert_eq!(err, ScheduleTargetResolutionError::MissingOwner);
        let key = "Cannot deliver scheduled task to Direct Message because no Feishu owner is configured. Send a DM to the bot in Feishu to pair first.";
        assert!(l_in(Language::English, key).to_lowercase().contains("owner"));
        assert!(l_in(Language::SimplifiedChinese, key).contains("未配置 owner"));

        let direct_default = settings("ou_owner", "", "chat_id", ScheduleTarget::Direct);
        assert_eq!(
            resolve_destination(&task("t", ScheduleTarget::Group("oc_specific_sched".into())), &direct_default).unwrap(),
            ResolvedScheduleDestination::Group { chat_id: "oc_specific_sched".into() }
        );
        assert!(matches!(
            resolve_destination(&task("t", ScheduleTarget::Group("bad".into())), &direct_default),
            Err(ScheduleTargetResolutionError::InvalidGroupChatId(raw)) if raw == "bad"
        ));
    }

    fn topic(scheduled: Option<&str>, state: AgentActivityState, roots: &[(&str, &str, &str)]) -> SessionBoundTopic {
        SessionBoundTopic {
            scheduled_task_id: scheduled.map(String::from),
            activity_state: state,
            chat_id: roots.first().map(|r| r.1.to_string()),
            chat_type: roots.first().map(|r| r.2.to_string()),
            roots: roots
                .iter()
                .map(|(root, chat, kind)| SessionTopicRoot {
                    root_message_id: root.to_string(),
                    chat_id: Some(chat.to_string()),
                    chat_type: Some(kind.to_string()),
                })
                .collect(),
        }
    }

    // FeishuScheduleRoutingTests.testSessionBoundGroupAndDedicatedScheduleGroupPredicates
    #[test]
    fn session_bound_group_and_dedicated_schedule_group_predicates() {
        let groups = vec!["oc_flat_bound".to_string()];
        let topics = vec![
            topic(None, AgentActivityState::Idle, &[("om_reg_1", "oc_regular_topic", "group"), ("om_reg_shared", "oc_shared_topic", "group")]),
            topic(Some("task-123"), AgentActivityState::Working, &[("om_sched_1", "oc_sched_only", "group")]),
            topic(None, AgentActivityState::Exited, &[("om_exited_1", "oc_exited_group", "group")]),
            topic(None, AgentActivityState::Idle, &[("om_dead_root", "oc_dead_root_group", "group")]),
            topic(None, AgentActivityState::Working, &[("om_dm_1", "oc_dm_chat_id", "p2p")]),
        ];
        let exited: HashSet<String> = ["om_dead_root".to_string()].into_iter().collect();
        let bound = |chat: &str| is_session_bound_group(chat, &groups, &topics, &exited);
        assert!(bound("oc_flat_bound"));
        assert!(bound("oc_regular_topic"));
        assert!(bound("oc_shared_topic"));
        assert!(!bound("oc_sched_only"), "topics created by scheduled tasks do not bind the group");
        assert!(!bound("oc_exited_group"));
        assert!(!bound("oc_dead_root_group"));
        assert!(!bound("oc_dm_chat_id"), "a p2p topic does not make an oc_ chat a session group");
        assert!(!bound("oc_unused"));
        assert!(!bound("not_a_group"));

        // A binding with no roots listed falls back to its own chat.
        let rootless = vec![SessionBoundTopic {
            scheduled_task_id: Some("  ".into()),
            activity_state: AgentActivityState::Working,
            chat_id: Some("oc_rootless".into()),
            chat_type: Some("group".into()),
            roots: vec![],
        }];
        assert!(is_session_bound_group("oc_rootless", &[], &rootless, &HashSet::new()));

        let tasks = vec![
            task("t1", ScheduleTarget::Inherit),
            task("t2", ScheduleTarget::Direct),
            task("t3", ScheduleTarget::Group("oc_task_group".into())),
        ];
        let dedicated = dedicated_schedule_group_ids(&ScheduleTarget::Group("oc_default_sched".into()), &tasks);
        assert_eq!(dedicated, ["oc_default_sched".to_string(), "oc_task_group".to_string()].into_iter().collect());
        assert!(is_schedule_dedicated_group("oc_default_sched", &ScheduleTarget::Group("oc_default_sched".into()), &tasks));
        assert!(is_schedule_dedicated_group("oc_task_group", &ScheduleTarget::Direct, &tasks));
        assert!(!is_schedule_dedicated_group("oc_other", &ScheduleTarget::Direct, &tasks));

        // A completed task no longer reserves its group.
        let mut completed = task("t4", ScheduleTarget::Group("oc_done_group".into()));
        completed.state = TaskState::Completed;
        assert!(!is_schedule_dedicated_group("oc_done_group", &ScheduleTarget::Direct, &[completed]));
    }

    // FeishuScheduleMissedAlertTests.testPureAlertDestinationResolutionAndFallback
    #[test]
    fn pure_alert_destination_resolution_and_fallback() {
        let mut prefs = settings("ou_owner_pure", "", "chat_id", ScheduleTarget::Group("oc_default_sched".into()));
        let r1 = resolve_alert_destination(&ScheduleTarget::Inherit, &prefs, None).unwrap();
        assert_eq!(r1.destination, ResolvedScheduleDestination::Group { chat_id: "oc_default_sched".into() });
        assert!(!r1.used_fallback_to_direct);
        let r2 = resolve_alert_destination(&ScheduleTarget::Direct, &prefs, None).unwrap();
        assert_eq!(r2.destination, ResolvedScheduleDestination::Direct { open_id: "ou_owner_pure".into() });
        assert!(!r2.used_fallback_to_direct);
        prefs.default_target = ScheduleTarget::Direct;
        let r3 = resolve_alert_destination(&ScheduleTarget::Group("oc_task_only".into()), &prefs, None).unwrap();
        assert_eq!(r3.destination, ResolvedScheduleDestination::Group { chat_id: "oc_task_only".into() });
        assert!(!r3.used_fallback_to_direct);
        let r4 = resolve_alert_destination(&ScheduleTarget::Group("bad_group".into()), &prefs, None).unwrap();
        assert_eq!(r4.destination, ResolvedScheduleDestination::Direct { open_id: "ou_owner_pure".into() });
        assert!(r4.used_fallback_to_direct);
        assert!(r4.fallback_reason.is_some());
        let validator = |chat: &str| (chat == "oc_session_bound").then(|| "Group is bound to a regular session".to_string());
        let r5 = resolve_alert_destination(&ScheduleTarget::Group("oc_session_bound".into()), &prefs, Some(&validator)).unwrap();
        assert_eq!(r5.destination, ResolvedScheduleDestination::Direct { open_id: "ou_owner_pure".into() });
        assert!(r5.used_fallback_to_direct);
        assert_eq!(r5.fallback_reason.as_deref(), Some("Group is bound to a regular session"));
        prefs.owner_open_id.clear();
        prefs.target_id = "oc_group_only".into();
        assert_eq!(
            resolve_alert_destination(&ScheduleTarget::Group("bad_group".into()), &prefs, None).unwrap_err(),
            ScheduleTargetResolutionError::MissingOwner
        );
    }

    #[test]
    fn rejection_messages_name_the_group() {
        assert!(session_bound_group_rejection_message("oc_x").contains("oc_x"));
        assert!(session_bound_group_execution_rejection_message("oc_y").contains("oc_y"));
        assert!(!dedicated_schedule_group_rejection_message().is_empty());
    }
}
