//! A visible pane consumes both the block summary and individual reports.
//! Mirrors share these locks, so at most one view submits the same change.
use super::*;
use crate::remote::Reports;
use fugue_protocol::BlockActivity;

#[derive(Default)]
struct Seen {
    activity_rev: Option<u64>,
    reports: Vec<(String, i32, i64)>,
}

impl Seen {
    fn take(activity: Option<&mut BlockActivity>, reports: Option<&mut Reports>) -> Option<Self> {
        let mut seen = Self::default();
        if let Some(a) = activity.filter(|a| a.phase.is_attention() && !a.seen) {
            a.seen = true;
            seen.activity_rev = Some(a.rev);
        }
        if let Some(reports) = reports {
            for (key, r) in reports {
                if matches!(r.state, 2..=4) && !r.seen {
                    seen.reports.push((key.clone(), r.state, r.updated_at_ms));
                    r.seen = true;
                }
            }
        }
        (seen.activity_rev.is_some() || !seen.reports.is_empty()).then_some(seen)
    }

    fn restore(self, activity: Option<&mut BlockActivity>, reports: Option<&mut Reports>) -> bool {
        let mut changed = false;
        if let Some(a) = activity.filter(|a| Some(a.rev) == self.activity_rev && a.seen) {
            a.seen = false;
            changed = true;
        }
        if let Some(reports) = reports {
            for (key, state, since) in self.reports {
                if let Some(r) = reports.get_mut(&key) {
                    if r.seen && (r.state, r.updated_at_ms) == (state, since) {
                        r.seen = false;
                        changed = true;
                    }
                }
            }
        }
        changed
    }
}

impl TerminalPane {
    pub(crate) fn mark_visible(&self, client: Option<&Arc<FugueClient>>) {
        if self.exit.finished() { return; }
        let claim = {
            let mut raw = self.reports.lock().unwrap();
            let mut activity = self.activity.lock().unwrap();
            Seen::take(activity.as_mut(), raw.as_mut())
        };
        let Some(claim) = claim else { return };
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        if let Some(local) = &self.local_status {
            local.mark_seen();
            return;
        }
        let (Some(client), Some(block_id)) = (client.cloned(), self.block_id.clone()) else { return };
        // Keep the status slots alive across a mirror closing, never the PTY.
        let (reports, activity, dirty) =
            (self.reports.clone(), self.activity.clone(), self.dirty_rev.clone());
        crate::remote::runtime().spawn(async move {
            if let Err(err) = client.call_rpc_async(
                "block.mark_seen", serde_json::json!({"block_id": block_id}),
            ).await {
                tracing::warn!("Could not mark activity seen: {err}");
                // A visible pane can retry on its next render. A later turn
                // or replacement of a report must never inherit this failure.
                tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                let mut raw = reports.lock().unwrap();
                let mut activity = activity.lock().unwrap();
                if claim.restore(activity.as_mut(), raw.as_mut()) {
                    dirty.fetch_add(1, Ordering::Relaxed);
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn raw() -> Reports {
        [("task".into(), fugue_protocol::ProgramStatusRecord {
            id: "task".into(), state: 3, kind: 0, progress: 0,
            app: String::new(), message: String::new(), title: String::new(),
            updated_at_ms: 10, seen: false,
        })].into()
    }

    #[test]
    fn raw_attention_without_a_summary_is_claimed_once_and_can_retry() {
        let mut reports = raw();
        let claim = Seen::take(None, Some(&mut reports)).unwrap();
        assert!(reports["task"].seen);
        assert!(Seen::take(None, Some(&mut reports)).is_none());
        assert!(claim.restore(None, Some(&mut reports)));
        assert!(!reports["task"].seen);
        reports.get_mut("task").unwrap().state = 1;
        assert!(Seen::take(None, Some(&mut reports)).is_none());
    }

    #[test]
    fn failure_cannot_reopen_a_new_turn_or_a_recreated_report() {
        let mut reports = raw();
        let mut summary = BlockActivity::idle(0);
        summary.phase = fugue_protocol::Phase::Done;
        summary.seen = false;
        let claim = Seen::take(Some(&mut summary), Some(&mut reports)).unwrap();
        assert!(summary.seen && reports["task"].seen);
        summary.rev += 1;
        reports.get_mut("task").unwrap().updated_at_ms += 1;
        assert!(!claim.restore(Some(&mut summary), Some(&mut reports)));
        assert!(summary.seen && reports["task"].seen);
    }
}
