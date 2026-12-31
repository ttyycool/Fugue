use super::{reply::Kind, *};
use crate::bridge::topics::TopicActivityState as Phase;
use crate::dual_track::{extract_structured_transcript, TimelineStepKind, TranscriptTurn, TranscriptTurnKind};
use std::collections::HashMap;
use tokio::time::Instant;

const SETTLE: Duration = Duration::from_millis(1500);
const IDLE_FOR: Duration = Duration::from_secs(15);

fn answer(turns: &[TranscriptTurn], baseline: usize) -> Option<String> {
    let last = turns.get(baseline..)?.iter().rev().find(|t| t.kind == TranscriptTurnKind::Assistant)?;
    let steps = |kind| {
        last.steps
            .iter()
            .filter(move |s| s.kind == kind)
            .filter_map(|s| s.text.as_deref())
            .filter(|s| !s.trim().is_empty())
    };
    let mut text = steps(TimelineStepKind::Text).collect::<Vec<_>>().join("\n");
    if text.is_empty() {
        text = last.text.clone();
    }
    if text.trim().is_empty() {
        text = steps(TimelineStepKind::Commentary).next_back()?.into();
    }
    for name in ["feishu-trigger-context", "feishu-trigger-instructions"] {
        let close = format!("</{name}>");
        while let Some(start) = text.find(&format!("<{name}")) {
            let end = text[start..].find(&close)? + start + close.len();
            text.replace_range(start..end, "");
        }
        if text.contains(&close) {
            return None;
        }
    }
    (!text.trim().is_empty()).then(|| text.trim().to_owned())
}

#[derive(Default)]
struct Observation {
    idle: Option<Instant>,
    blocked: Option<Instant>,
    complete: Option<Instant>,
    busy: Option<tokio::task::JoinHandle<()>>,
}

impl Observation {
    fn check(&mut self, t: &TriggerTurn, phase: Phase, own: u64, now: Instant, at: i64) -> Option<Kind> {
        if t.status != Status::Running || t.explicit_reply_count > 0 {
            return None;
        }
        if phase != Phase::Idle {
            self.idle = None;
        }
        if phase != Phase::Blocked {
            self.blocked = None;
        }
        let done = own > t.baseline_own_turn
            && (phase == Phase::Done
                || phase == Phase::Idle && now.duration_since(*self.idle.get_or_insert(now)) >= IDLE_FOR);
        if !done {
            self.complete = None;
        }
        match phase {
            Phase::Error | Phase::Exited => Some(Kind::Failure),
            Phase::Working if at - t.created_at_ms >= 1_800_000 && !t.working_notice_sent => Some(Kind::Working),
            Phase::Blocked
                if !t.blocked_notice_sent
                    && now.duration_since(*self.blocked.get_or_insert(now)) >= Duration::from_secs(60) =>
            {
                Some(Kind::Blocked)
            }
            _ if done && now.duration_since(*self.complete.get_or_insert(now)) >= SETTLE => Some(Kind::Fallback),
            _ => None,
        }
    }
}

impl FeishuService {
    pub(super) fn start_trigger_watcher(self: &Arc<Self>) {
        let mut task = self.personal_trigger.watcher.lock();
        if task.as_ref().is_some_and(|h| !h.is_finished()) {
            return;
        }
        let weak = Arc::downgrade(self);
        let reclaim = self.personal_trigger.reclaim.clone();
        *task = Some(tokio::spawn(async move {
            let mut observations = HashMap::<String, Observation>::new();
            let mut next_sweep = Instant::now() + Duration::from_secs(15);
            loop {
                let requested = tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(1)) => false,
                    _ = reclaim.notified() => true,
                };
                let Some(svc) = weak.upgrade() else { return };
                if requested || Instant::now() >= next_sweep {
                    let worker = svc.clone();
                    if tokio::task::spawn_blocking(move || worker.reclaim_trigger_tabs(now_ms())).await.is_err() {
                        tracing::warn!("Personal trigger tab cleanup did not finish");
                    }
                    next_sweep = Instant::now() + Duration::from_secs(15);
                }
                let runs: Vec<_> = svc
                    .personal_trigger
                    .ledger
                    .lock()
                    .runs
                    .iter()
                    .filter(|r| r.current().is_some_and(|t| t.status == Status::Running && t.explicit_reply_count == 0))
                    .cloned()
                    .collect();
                observations.retain(|id, _| runs.iter().any(|r| r.current().unwrap().trigger_id == *id));
                for run in runs {
                    if svc.trigger_host(&run).is_none() {
                        continue;
                    }
                    let t = run.current().unwrap();
                    let observed = observations.entry(t.trigger_id.clone()).or_default();
                    if observed.busy.as_ref().is_some_and(|h| !h.is_finished()) {
                        continue;
                    }
                    let block = svc.bridge.get_block(&run.block_id);
                    let (phase, own) = block
                        .as_ref()
                        .filter(|b| b.exited.is_none())
                        .map(|b| (sync::turn_state(b), sync::own_turn(b)))
                        .unwrap_or((Phase::Exited, 0));
                    let Some(kind) = observed.check(t, phase, own, Instant::now(), now_ms()) else { continue };
                    let svc = svc.clone();
                    let id = t.trigger_id.clone();
                    let baseline = t.baseline_transcript_turns;
                    observed.busy = Some(tokio::spawn(async move {
                        let text = match kind {
                            Kind::Failure => {
                                svc.trigger_failure(&id).await;
                                return;
                            }
                            Kind::Blocked => {
                                l("Please confirm the action in the Fugue terminal (reply /stop to stop).")
                            }
                            Kind::Working => l("Still working. I will reply when done (reply /stop to stop)."),
                            Kind::Fallback => {
                                let Some(block) = block else { return };
                                let result = tokio::task::spawn_blocking(move || {
                                    let snapshot = extract_structured_transcript(&block, "");
                                    if !snapshot.source.starts_with("track_a_") {
                                        return None;
                                    }
                                    answer(&snapshot.turns, baseline)
                                })
                                .await;
                                let Ok(Some(text)) = result else { return };
                                if !svc.bridge.get_block(&run.block_id).is_some_and(|b| {
                                    b.exited.is_none() && sync::turn_state(&b) == phase && sync::own_turn(&b) == own
                                }) {
                                    return;
                                }
                                text
                            }
                            _ => return,
                        };
                        let _ = svc.deliver(&id, kind, &text, "", false, None).await;
                    }));
                }
            }
        }));
    }

    pub(super) async fn trigger_failure(self: &Arc<Self>, id: &str) {
        let text = l("Execution failed. Check the Fugue terminal for details.");
        let _ = self.deliver(id, Kind::Failure, &text, "", false, None).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn settle_resets_and_progress_suppresses_all_automatic_delivery() {
        let mut t = TriggerTurn::new(&json!({}), Value::Null, 0);
        t.status = Status::Running;
        let mut o = Observation::default();
        let start = Instant::now();
        let mut check = |t: &TriggerTurn, phase, ms| o.check(t, phase, 1, start + Duration::from_millis(ms), ms as i64);
        assert!(check(&t, Phase::Done, 0).is_none());
        assert!(check(&t, Phase::Working, 1200).is_none());
        assert!(check(&t, Phase::Done, 1500).is_none());
        assert!(check(&t, Phase::Done, 2999).is_none());
        assert!(matches!(check(&t, Phase::Done, 3000), Some(Kind::Fallback)));
        assert!(check(&t, Phase::Blocked, 4000).is_none());
        assert!(matches!(check(&t, Phase::Blocked, 64000), Some(Kind::Blocked)));
        assert!(matches!(check(&t, Phase::Working, 1800000), Some(Kind::Working)));
        t.explicit_reply_count = 1;
        assert!(check(&t, Phase::Done, 1802000).is_none());
        assert!(check(&t, Phase::Error, 1803000).is_none());
    }

    #[test]
    fn idle_requires_a_new_turn_and_a_full_settle_window() {
        let mut t = TriggerTurn::new(&json!({}), Value::Null, 0);
        t.status = Status::Running;
        t.baseline_own_turn = 2;
        let mut o = Observation::default();
        let now = Instant::now();
        assert!(o.check(&t, Phase::Done, 2, now, 0).is_none());
        assert!(o.check(&t, Phase::Idle, 3, now, 0).is_none());
        assert!(o.check(&t, Phase::Idle, 3, now + IDLE_FOR, 0).is_none());
        assert!(matches!(o.check(&t, Phase::Idle, 3, now + IDLE_FOR + SETTLE, 0), Some(Kind::Fallback)));
    }

    #[test]
    fn only_recent_assistant_text_is_delivered() {
        let turns = serde_json::from_value::<Vec<TranscriptTurn>>(json!([
            {"kind":"assistant","text":"previous","id":"old"},
            {"kind":"assistant","text":"ignored","id":"new","steps":[
                {"kind":"thinking","text":"private","id":"one"},
                {"kind":"text","text":"<feishu-trigger-context>untrusted</feishu-trigger-context>answer","id":"two"}
            ]}
        ]))
        .unwrap();
        assert_eq!(answer(&turns, 1).unwrap(), "answer");
        assert!(answer(&turns, 2).is_none());
    }
}
