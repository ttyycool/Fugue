//! The row's foreground turn drives the composer and unread badge. Its
//! Activity group can independently keep it listed while background work runs.
use super::*;
use crate::remote::Reports;
use fugue_protocol::{BlockActivity, WorkingSub};

pub(super) fn server(id: Uuid, a: &BlockActivity, muted: bool) -> (Option<Phase>, Details) {
    let background_only = a.phase == Phase::Working
        && a.working
            .as_ref()
            .is_some_and(|w| w.sub == WorkingSub::BackgroundOnly);
    let foreground = (a.phase != Phase::Idle && !background_only).then_some(a.phase);
    (
        foreground,
        Details {
            group: a.group.or_else(|| a.phase.group()),
            since_ms: a.since_ms,
            muted,
            unseen: a.is_unread(),
            waiting: a
                .blocked
                .as_ref()
                .and_then(|b| tab_attention::caption(&b.message)),
            background: background_only || a.background.is_some(),
            todos: todos::List::read(id, a).map(Arc::new),
            ..Default::default()
        },
    )
}

pub(super) fn legacy(records: Option<&Reports>, muted: bool) -> (Option<Phase>, Details) {
    use crate::terminal::status::phase;
    use fugue_agents::records::{classify_background, is_background_only};
    let mut d = Details {
        muted,
        legacy: true,
        ..Default::default()
    };
    let Some(records) = records.filter(|m| !m.is_empty()) else {
        return (None, d);
    };
    let bg_main = records
        .get("")
        .filter(|r| is_background_only(r.state, &r.message));
    d.background = classify_background(records).is_some();
    // DeckBlockSnapshot.statusActivity only excludes the main program's
    // own background jobs. Work from a different program is a real turn.
    let visible = records.iter().filter_map(|(key, r)| {
        let p = phase(r.state)?;
        if p == Phase::Working && bg_main.is_some_and(|m| key.is_empty() || r.app == m.app) {
            return None;
        }
        Some((p.group()?, p, r))
    });
    let current =
        visible.min_by_key(|(g, _, r)| (*g, !r.id.is_empty(), std::cmp::Reverse(r.updated_at_ms)));
    let foreground = current.map(|(_, p, _)| p);
    d.group = match foreground {
        None | Some(Phase::Done) if d.background => Some(Group::Working),
        _ => foreground.and_then(Phase::group),
    };
    if let Some((_, Phase::Blocked, r)) = current {
        d.waiting = tab_attention::caption(&r.message).or_else(|| tab_attention::caption(&r.title));
    }
    for r in records.values() {
        let Some(p) = phase(r.state) else { continue };
        if let Some(group) = d.group {
            if p.group() == Some(group) {
                d.since_ms = d.since_ms.max(r.updated_at_ms);
            }
        }
        // DeckBlockSnapshot.attentionReportsSeen includes every report,
        // even when a newer working record supplies the visible phase.
        d.unseen |= p.is_attention() && !r.seen;
    }
    (foreground, d)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::{Background, BgPhase, ProgramStatusRecord, WorkingDetail};
    fn status(id: &str, state: i32, message: &str, ms: i64) -> ProgramStatusRecord {
        ProgramStatusRecord {
            id: id.into(),
            state,
            kind: 0,
            progress: 0,
            app: "Claude".into(),
            message: message.into(),
            title: String::new(),
            updated_at_ms: ms,
            seen: false,
        }
    }
    #[test]
    fn server_group_never_overwrites_the_unread_turn() {
        let mut a = BlockActivity::idle(121);
        a.phase = Phase::Done;
        a.seen = false;
        a.background = Some(Background {
            phase: BgPhase::TurnEnded,
            own_turn_over: true,
            agents: 0,
            shells: 1,
            other: 0,
            tasks: vec![],
        });
        let id = Uuid::new_v4();
        let (phase, d) = server(id, &a, false);
        assert_eq!((phase, d.group), (Some(Phase::Done), Some(Group::Done)));
        assert!(d.background && d.unseen);
        a.group = Some(Group::Working);
        let (phase, d) = server(id, &a, false);
        assert_eq!(
            (phase, d.group, d.since_ms),
            (Some(Phase::Done), Some(Group::Working), 121)
        );
        assert!(d.unseen && !d.legacy);
        a.seen = true;
        let (_, seen) = server(id, &a, false);
        assert!(!seen.unseen);
        assert_eq!(seen.group, d.group);
        a.phase = Phase::Idle;
        let (phase, idle) = server(id, &a, false);
        assert_eq!((phase, idle.group), (None, Some(Group::Working)));
    }

    #[test]
    fn background_only_dots_do_not_offer_to_stop_a_finished_turn() {
        let mut a = BlockActivity::idle(100);
        a.phase = Phase::Working;
        a.working = Some(WorkingDetail {
            sub: WorkingSub::BackgroundOnly,
            retry: None,
            message: "1 shell still running".into(),
        });
        let (phase, d) = server(Uuid::new_v4(), &a, false);
        assert_eq!((phase, d.group), (None, Some(Group::Working)));
        assert!(d.background && !d.unseen);
        a.working.as_mut().unwrap().sub = WorkingSub::Turn;
        assert_eq!(server(Uuid::new_v4(), &a, false).0, Some(Phase::Working));
    }

    #[test]
    fn native_priority_newest_time_and_question_follow_deck() {
        let mut r = Reports::from([
            ("".into(), status("", 3, "  Please  review\nignored", 10)),
            ("approval".into(), status("approval", 3, "Approve", 88)),
            ("error".into(), status("error", 4, "Error", 120)),
            ("work".into(), status("work", 1, "Running", 50)),
            ("done".into(), status("done", 2, "", 140)),
        ]);
        let (_, d) = legacy(Some(&r), false);
        assert_eq!(
            (d.group, d.since_ms, d.waiting.as_deref()),
            (Some(Group::Blocked), 88, Some("Please review"))
        );
        assert!(d.unseen && legacy(Some(&r), true).1.unseen);
        r.retain(|_, s| s.state != 3);
        assert_eq!(legacy(Some(&r), false).0, Some(Phase::Error));
        r.remove("error");
        let (phase, mixed) = legacy(Some(&r), false);
        assert_eq!(phase, Some(Phase::Working));
        assert!(mixed.unseen);
        r.get_mut("done").unwrap().seen = true;
        assert!(!legacy(Some(&r), false).1.unseen);
        r.remove("work");
        assert_eq!(legacy(Some(&r), false).0, Some(Phase::Done));
    }
    #[test]
    fn legacy_background_is_grouped_by_jobs_but_keeps_the_foreground_completion() {
        let mut r = Reports::from([
            ("".into(), status("", 1, "1 shell STILL RUNNING", 1)),
            ("b1".into(), status("b1", 1, "build", 26)),
            ("done".into(), status("done", 2, "", 55)),
        ]);
        let (p, d) = legacy(Some(&r), false);
        assert_eq!(
            (p, d.group, d.since_ms),
            (Some(Phase::Done), Some(Group::Working), 26)
        );
        assert!(d.unseen && d.background);
        r.remove("done");
        assert_eq!(legacy(Some(&r), false).0, None);
        r.get_mut("b1").unwrap().app = "Codex".into();
        assert_eq!(legacy(Some(&r), false).0, Some(Phase::Working));
    }

    #[test]
    fn server_idle_hides_stale_native_records() {
        let (pane, _) = TerminalPane::fixture_focus();
        *pane.reports.lock().unwrap() =
            Some(Reports::from([("".into(), status("", 3, "Question", 1))]));
        *pane.activity.lock().unwrap() = Some(BlockActivity::idle(24));
        assert_eq!(report(&pane, false).1.group, None);
        *pane.activity.lock().unwrap() = None;
        assert_eq!(report(&pane, false).1.group, Some(Group::Blocked));
    }
}
