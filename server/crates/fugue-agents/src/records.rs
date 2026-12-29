//! The native signal (N): a terminal's OSC 7501 program status records, folded into one phase,
//! and the work the agent runs apart from its own turn (port of Swift's
//! `BackgroundWorkClassifier`, without the badge: rows show working dots for background work).

use fugue_protocol::{
    Background, BgPhase, BgTask, BgTaskKind, BlockedKind, Phase, ProgramStatusRecord, WorkingSub,
};
use std::collections::BTreeMap;

/// Record states (OSC 7501 `state=`).
pub const STATE_IDLE: i32 = 0;
pub const STATE_WORKING: i32 = 1;
pub const STATE_DONE: i32 = 2;
pub const STATE_BLOCKED: i32 = 3;
pub const STATE_ERROR: i32 = 4;

/// Background tasks listed in [`Background::tasks`] at most.
pub const MAX_TASKS: usize = 16;

/// Each record's effective app: its own `app`, or its nearest ancestor's (`build/test` → `build`
/// → `""`), per the Program Status Protocol and as Fugue resolves it.
pub fn effective_apps(records: &BTreeMap<String, ProgramStatusRecord>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (id, record) in records {
        let mut app = record.app.clone();
        if app.is_empty() {
            let mut current = id.as_str();
            while !current.is_empty() {
                current = current.rfind('/').map(|i| &current[..i]).unwrap_or("");
                if let Some(parent) = records.get(current) {
                    if !parent.app.is_empty() {
                        app = parent.app.clone();
                        break;
                    }
                }
            }
        }
        out.insert(id.clone(), app);
    }
    out
}

/// The main record (`""`) says only background work keeps it working ("1 shell still running").
pub fn is_background_only(state: i32, message: &str) -> bool {
    state == STATE_WORKING && message.to_lowercase().contains("still running")
}

/// Claude Code's task id prefixes (`local_agent` "a", `local_bash` "b", …).
pub fn task_kind(id: &str, app: &str) -> BgTaskKind {
    if !app.to_lowercase().contains("claude") {
        return BgTaskKind::Other;
    }
    match id.chars().next() {
        Some('a') => BgTaskKind::Agent,
        Some('b') => BgTaskKind::Shell,
        _ => BgTaskKind::Other,
    }
}

/// What runs apart from the agent's own turn, None when nothing does. Same rules as Swift's
/// `BackgroundWorkClassifier.classify`, so both apps and the server read records the same way
/// (checked against `Tests/FugueTests/Fixtures/background-badge-cases.json`).
///
/// Once the user has sent Claude Code a prompt while its shells run, its turns end with a main
/// record that says done (idle after `/clear`) beside theirs, no more with "1 shell still
/// running"; and what the user types drops a done record, so theirs may be all there is.
pub fn classify_background(records: &BTreeMap<String, ProgramStatusRecord>) -> Option<Background> {
    let main = records.get("");
    let at_rest = match main.map(|m| m.state) {
        Some(STATE_WORKING) => false,
        Some(STATE_IDLE | STATE_DONE) | None => true,
        Some(_) => return None,
    };
    let apps = effective_apps(records);
    let main_app = apps.get("");
    let mut tasks: Vec<BgTask> = records
        .iter()
        .filter(|(id, r)| {
            !id.is_empty() && r.state == STATE_WORKING && (main.is_none() || apps.get(*id) == main_app)
        })
        .map(|(id, r)| BgTask {
            id: id.clone(),
            kind: task_kind(id, &apps[id]),
            title: if r.title.is_empty() {
                r.message.clone()
            } else {
                r.title.clone()
            },
            since_ms: r.updated_at_ms,
        })
        .collect();
    let rank = |k: BgTaskKind| match k {
        BgTaskKind::Agent => 0,
        BgTaskKind::Shell => 1,
        BgTaskKind::Other => 2,
    };
    tasks.sort_by(|a, b| (rank(a.kind), a.since_ms, &a.id).cmp(&(rank(b.kind), b.since_ms, &b.id)));

    let message = main.map_or("", |m| m.message.as_str());
    let phase = if at_rest {
        // Only shells: a subagent is part of the turn, and of other work nothing is known.
        if tasks.is_empty() || tasks.iter().any(|t| t.kind != BgTaskKind::Shell) {
            return None;
        }
        BgPhase::TurnEnded
    } else if is_background_only(STATE_WORKING, message) {
        if tasks.is_empty() {
            // Only the count is known ("2 background agents still running").
            let low = message.to_lowercase();
            let kind = if low.contains("agent") {
                BgTaskKind::Agent
            } else if low.contains("shell") {
                BgTaskKind::Shell
            } else {
                BgTaskKind::Other
            };
            tasks.push(BgTask {
                id: String::new(),
                kind,
                title: message.to_string(),
                since_ms: main.map_or(0, |m| m.updated_at_ms),
            });
        }
        BgPhase::TurnEnded
    } else {
        if tasks.is_empty() {
            return None;
        }
        if message.trim().is_empty() && tasks.iter().any(|t| t.kind == BgTaskKind::Agent) {
            BgPhase::WaitingForAgents
        } else {
            BgPhase::Alongside
        }
    };

    let count = |k: BgTaskKind| {
        tasks
            .iter()
            .filter(|t| t.kind == k && !t.id.is_empty())
            .count() as u32
    };
    let (mut agents, mut shells, mut other) = (
        count(BgTaskKind::Agent),
        count(BgTaskKind::Shell),
        count(BgTaskKind::Other),
    );
    // A count the main record states ("1 background agent and 2 shells still running") may name
    // tasks that have no record of their own.
    let (said_agents, said_shells) = counts_in_message(message);
    agents = agents.max(said_agents);
    shells = shells.max(said_shells);
    if agents == 0 && shells == 0 && other == 0 && !tasks.is_empty() {
        other = 1;
    }
    tasks.truncate(MAX_TASKS);
    Some(Background {
        phase,
        own_turn_over: phase != BgPhase::Alongside,
        agents,
        shells,
        other,
        tasks,
    })
}

/// The numbers before "agent(s)" and "shell(s)" in a main record's message.
fn counts_in_message(message: &str) -> (u32, u32) {
    let low = message.to_lowercase();
    let words: Vec<&str> = low
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    let (mut agents, mut shells) = (0, 0);
    for (i, w) in words.iter().enumerate() {
        let Ok(n) = w.parse::<u32>() else { continue };
        // "<n> agents", "<n> background agents", "<n> shells".
        for next in words.iter().skip(i + 1).take(2) {
            if next.starts_with("agent") {
                agents += n;
                break;
            }
            if next.starts_with("shell") {
                shells += n;
                break;
            }
        }
    }
    (agents, shells)
}

/// The identity of one report: which record, and since when it is in its state. A new turn's
/// done has a newer `since` than the last one, even when no working report was seen between.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ReportId {
    pub id: String,
    pub since_ms: i64,
}

impl ReportId {
    fn of(r: &ProgramStatusRecord) -> Self {
        Self {
            id: r.id.clone(),
            since_ms: r.updated_at_ms,
        }
    }
}

/// The native records folded into one phase: blocked > error > working > done > idle, where a
/// main record working only for background work still counts as working (decision D5).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NativeFold {
    pub phase: Phase,
    /// The record that decided the phase (main record preferred), when one did.
    pub decided_by: Option<ReportId>,
    pub working_sub: Option<WorkingSub>,
    pub blocked_kind: Option<BlockedKind>,
    pub message: String,
    pub background: Option<Background>,
    /// Effective apps of the records (non-empty ones), for agent detection and ownership.
    pub apps: Vec<String>,
}

impl NativeFold {
    pub fn empty() -> Self {
        Self {
            phase: Phase::Idle,
            decided_by: None,
            working_sub: None,
            blocked_kind: None,
            message: String::new(),
            background: None,
            apps: Vec::new(),
        }
    }
}

pub fn blocked_kind(kind: i32) -> BlockedKind {
    match kind {
        1 => BlockedKind::Permission,
        2 => BlockedKind::Question,
        3 => BlockedKind::Auth,
        _ => BlockedKind::Other,
    }
}

/// Folds records; `ignored` are done/error reports the user already acknowledged.
pub fn fold(records: &BTreeMap<String, ProgramStatusRecord>, ignored: &[ReportId]) -> NativeFold {
    let apps = effective_apps(records);
    let mut app_list: Vec<String> = apps.values().filter(|a| !a.is_empty()).cloned().collect();
    app_list.sort();
    app_list.dedup();
    let background = classify_background(records);
    let live: Vec<&ProgramStatusRecord> = records
        .values()
        .filter(|r| {
            !(matches!(r.state, STATE_DONE | STATE_ERROR) && ignored.contains(&ReportId::of(r)))
        })
        .collect();
    // The main record first, then the newest: the one whose message best says what happens.
    let pick = |state: i32| -> Option<&ProgramStatusRecord> {
        live.iter()
            .copied()
            .filter(|r| r.state == state)
            .max_by_key(|r| (r.id.is_empty(), r.updated_at_ms))
    };
    let text = |r: &ProgramStatusRecord| {
        if r.message.is_empty() {
            r.title.clone()
        } else {
            r.message.clone()
        }
    };

    let mut out = NativeFold {
        apps: app_list,
        background: background.clone(),
        ..NativeFold::empty()
    };
    if let Some(r) = pick(STATE_BLOCKED) {
        out.phase = Phase::Blocked;
        out.blocked_kind = Some(blocked_kind(r.kind));
        out.message = text(r);
        out.decided_by = Some(ReportId::of(r));
    } else if let Some(r) = pick(STATE_ERROR) {
        out.phase = Phase::Error;
        out.message = text(r);
        out.decided_by = Some(ReportId::of(r));
    } else if let Some(r) = pick(STATE_WORKING) {
        out.phase = Phase::Working;
        let own_turn_over = background.as_ref().is_some_and(|b| b.own_turn_over);
        out.working_sub = Some(if own_turn_over {
            WorkingSub::BackgroundOnly
        } else if r.message.to_lowercase().contains("compacting") {
            WorkingSub::Compacting
        } else {
            WorkingSub::Turn
        });
        out.message = match &background {
            // The main record does not say so: in the agent's own words.
            Some(b) if b.phase == BgPhase::TurnEnded && !r.id.is_empty() => {
                format!("{} shell{} still running", b.shells, if b.shells == 1 { "" } else { "s" })
            }
            _ if own_turn_over && r.id.is_empty() && r.message.trim().is_empty() => String::new(),
            _ => r.message.clone(),
        };
        out.decided_by = Some(ReportId::of(r));
    } else if let Some(r) = pick(STATE_DONE) {
        out.phase = Phase::Done;
        out.message = text(r);
        out.decided_by = Some(ReportId::of(r));
    }
    out
}

/// What the agent's log (or screen) says about its own turn, applied to the background phase
/// (Deck's `DeckBackgroundWork.refined(ownTurnOver:)`): a turn still going is not waiting for its
/// subagents, and one that is over is, when subagents run. "Still running" work after the turn
/// (`turn_ended`) is left as it is. The working sub follows: background only while waiting.
pub fn refine_own_turn(fold: &mut NativeFold, own_turn_over: bool) {
    let Some(bg) = fold.background.as_mut() else {
        return;
    };
    let phase = match bg.phase {
        BgPhase::WaitingForAgents if !own_turn_over => BgPhase::Alongside,
        BgPhase::Alongside if own_turn_over && bg.agents > 0 => BgPhase::WaitingForAgents,
        _ => return,
    };
    bg.phase = phase;
    bg.own_turn_over = phase != BgPhase::Alongside;
    if fold.phase == Phase::Working
        && matches!(
            fold.working_sub,
            Some(WorkingSub::Turn) | Some(WorkingSub::BackgroundOnly)
        )
    {
        fold.working_sub = Some(if bg.own_turn_over {
            WorkingSub::BackgroundOnly
        } else {
            WorkingSub::Turn
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn rec(
        id: &str,
        state: i32,
        app: &str,
        message: &str,
        since: i64,
    ) -> ProgramStatusRecord {
        ProgramStatusRecord {
            id: id.into(),
            state,
            kind: 0,
            progress: -1,
            app: app.into(),
            message: message.into(),
            title: String::new(),
            updated_at_ms: since,
            seen: false,
        }
    }

    fn map(records: Vec<ProgramStatusRecord>) -> BTreeMap<String, ProgramStatusRecord> {
        records.into_iter().map(|r| (r.id.clone(), r)).collect()
    }

    #[test]
    fn children_inherit_their_nearest_ancestors_app() {
        let records = map(vec![
            rec("", 1, "claude-code", "", 1),
            rec("build", 1, "make", "", 1),
            rec("build/test", 1, "", "", 1),
            rec("x/y", 1, "", "", 1),
        ]);
        let apps = effective_apps(&records);
        assert_eq!(apps["build/test"], "make");
        assert_eq!(apps["x/y"], "claude-code", "falls back to the root record");
    }

    #[test]
    fn counts_come_from_the_main_message_when_tasks_have_no_records() {
        let records = map(vec![rec(
            "",
            1,
            "claude-code",
            "1 background agent and 2 shells still running",
            5,
        )]);
        let bg = classify_background(&records).unwrap();
        assert_eq!(bg.phase, BgPhase::TurnEnded);
        assert_eq!((bg.agents, bg.shells), (1, 2));
        assert_eq!(bg.tasks.len(), 1);
        assert_eq!(bg.tasks[0].id, "");
    }

    #[test]
    fn fold_prefers_blocked_then_error_then_working_then_done() {
        let r = map(vec![rec("", 2, "x", "", 1), rec("a", 1, "x", "", 2)]);
        assert_eq!(fold(&r, &[]).phase, Phase::Working);
        let r = map(vec![rec("", 1, "x", "", 1), rec("a", 4, "x", "boom", 2)]);
        assert_eq!(fold(&r, &[]).phase, Phase::Error);
        let mut blocked = rec("b", 3, "x", "", 3);
        blocked.kind = 1;
        let r = map(vec![rec("", 4, "x", "", 1), blocked]);
        let f = fold(&r, &[]);
        assert_eq!(f.phase, Phase::Blocked);
        assert_eq!(f.blocked_kind, Some(BlockedKind::Permission));
        let r = map(vec![rec("", 0, "x", "", 1)]);
        assert_eq!(fold(&r, &[]).phase, Phase::Idle);
    }

    #[test]
    fn acknowledged_reports_are_left_out() {
        let r = map(vec![rec("", 2, "x", "", 7)]);
        let ack = vec![ReportId {
            id: String::new(),
            since_ms: 7,
        }];
        assert_eq!(fold(&r, &ack).phase, Phase::Idle);
        let newer = map(vec![rec("", 2, "x", "", 9)]);
        assert_eq!(
            fold(&newer, &ack).phase,
            Phase::Done,
            "a newer done is a new report"
        );
    }
}
