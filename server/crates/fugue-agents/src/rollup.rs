//! A window's (tab's) activity: the rollup over its blocks (decision D2). Both apps' tab rows and
//! Activity use it, in place of Fugue's focused pane and Deck's agent block.

use fugue_protocol::{BlockActivity, Phase, WindowActivity};
use std::cmp::Reverse;

/// The best block by group order (blocked > failed > working > done > none, D3), then an agent
/// block over a shell, then the newest `since`; ties keep layout order. None for no blocks.
pub fn rollup<'a>(
    blocks: impl IntoIterator<Item = (&'a str, &'a BlockActivity)>,
) -> Option<WindowActivity> {
    let blocks: Vec<(&str, &BlockActivity)> = blocks.into_iter().collect();
    let unread = blocks.iter().any(|(_, a)| a.is_unread());
    let (best_id, best) = blocks
        .iter()
        .enumerate()
        .min_by_key(|(i, (_, a))| {
            (
                a.group.map(|g| g as u8).unwrap_or(u8::MAX),
                a.agent.is_none(),
                Reverse(a.since_ms),
                *i,
            )
        })
        .map(|(_, b)| *b)?;
    Some(WindowActivity {
        phase: best.phase,
        since_ms: best.since_ms,
        group: best.group,
        seen: !unread,
        block_id_of_best: Some(best_id.to_string()),
    })
}

/// The rollup of a window with no activity known for any block.
pub fn idle_window(since_ms: i64) -> WindowActivity {
    WindowActivity {
        phase: Phase::Idle,
        since_ms,
        group: None,
        seen: true,
        block_id_of_best: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::AgentId;

    fn act(phase: Phase, since: i64, agent: bool, seen: bool) -> BlockActivity {
        let mut a = BlockActivity::idle(since);
        a.phase = phase;
        a.group = phase.group();
        a.agent = agent.then_some(AgentId::Claude);
        a.seen = seen;
        a
    }

    #[test]
    fn blocked_beats_error_beats_working_beats_done() {
        let done = act(Phase::Done, 5, true, true);
        let working = act(Phase::Working, 1, true, true);
        let error = act(Phase::Error, 1, false, true);
        let blocked = act(Phase::Blocked, 1, false, true);
        let w = rollup([("d", &done), ("w", &working)]).unwrap();
        assert_eq!(
            (w.phase, w.block_id_of_best.as_deref()),
            (Phase::Working, Some("w"))
        );
        let w = rollup([("d", &done), ("w", &working), ("e", &error)]).unwrap();
        assert_eq!(w.phase, Phase::Error);
        let w = rollup([("e", &error), ("b", &blocked)]).unwrap();
        assert_eq!(w.phase, Phase::Blocked);
    }

    #[test]
    fn an_agent_block_beats_a_shell_then_the_newest_wins() {
        let shell = act(Phase::Working, 9, false, true);
        let agent = act(Phase::Working, 1, true, true);
        assert_eq!(
            rollup([("s", &shell), ("a", &agent)])
                .unwrap()
                .block_id_of_best
                .as_deref(),
            Some("a")
        );
        let old = act(Phase::Done, 1, true, true);
        let new = act(Phase::Done, 2, true, true);
        assert_eq!(
            rollup([("o", &old), ("n", &new)])
                .unwrap()
                .block_id_of_best
                .as_deref(),
            Some("n")
        );
        let idle_a = act(Phase::Idle, 3, false, true);
        let idle_b = act(Phase::Idle, 3, false, true);
        assert_eq!(
            rollup([("x", &idle_a), ("y", &idle_b)])
                .unwrap()
                .block_id_of_best
                .as_deref(),
            Some("x")
        );
    }

    #[test]
    fn any_unread_block_makes_the_window_unread() {
        let working = act(Phase::Working, 5, true, true);
        let done = act(Phase::Done, 1, false, false);
        let w = rollup([("w", &working), ("d", &done)]).unwrap();
        assert_eq!(w.phase, Phase::Working);
        assert!(!w.seen);
        assert!(rollup(std::iter::empty()).is_none());
    }
}
