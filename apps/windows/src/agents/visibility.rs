//! Match DeckStore.visibleSessions and DeckWindowSnapshot.splitIntoAgentPanes.
//! Terminal owns the complete layout. Filtering here must never rewrite it.
use super::*;
use crate::model::TabModel;

#[derive(Default)]
pub(super) struct Launches(Vec<Launch>);

struct Launch {
    host: Option<Uuid>,
    window: String,
    block: Option<String>,
    since: Instant,
    running: Option<Instant>,
    listed: bool,
}

impl Launches {
    pub(super) fn remember(&mut self, host: Option<Uuid>, window: &str, block: Option<&str>) {
        self.0.retain(|l| l.host != host || l.window != window);
        self.0.push(Launch {
            host,
            window: window.to_owned(),
            block: block.map(str::to_owned),
            since: Instant::now(),
            running: None,
            listed: false,
        });
    }

    fn observe(
        &mut self,
        host: Option<Uuid>,
        window: &str,
        active: bool,
        now: Instant,
    ) -> Option<&Launch> {
        let launch = self
            .0
            .iter_mut()
            .find(|l| l.host == host && l.window == window)?;
        launch.listed = true;
        if active {
            launch.running.get_or_insert(now);
        }
        // A wrapper can briefly report its shell again as the agent starts.
        if launch.settled(now) {
            None
        } else {
            Some(launch)
        }
    }

    pub(super) fn finish_listing(&mut self, now: Instant) {
        self.0.retain_mut(|launch| {
            let listed = std::mem::take(&mut launch.listed);
            if listed {
                !launch.settled(now)
            } else {
                launch.running.is_none()
                    && now.saturating_duration_since(launch.since) < Duration::from_secs(10)
            }
        });
    }

    pub(super) fn panes(
        &mut self,
        session: &SessionModel,
        tab: &TabModel,
        now: Instant,
    ) -> Vec<Uuid> {
        let mut ids = tab.pane_ids();
        ids.retain(|id| {
            session
                .panes
                .get(id)
                .is_some_and(|pane| pane.is_deck_agent())
        });
        let Some(launch) = tab
            .server_window_id
            .as_deref()
            .and_then(|w| self.observe(session.remote_host_id, w, !ids.is_empty(), now))
        else {
            return ids;
        };
        if ids.is_empty() {
            // Match the block returned by agent.launch even if focus changed
            // before the workspace installed the new layout.
            let block = match launch.block.as_ref() {
                Some(block) => tab.pane_ids().into_iter().find(|id| {
                    session
                        .panes
                        .get(id)
                        .is_some_and(|p| p.block_id.as_ref() == Some(block))
                }),
                None => Some(tab.focused_pane),
            };
            ids.extend(block);
        }
        ids
    }
}
impl Launch {
    fn settled(&self, now: Instant) -> bool {
        self.running
            .is_some_and(|t| now.saturating_duration_since(t) > Duration::from_secs(8))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn launch_tracks_one_host_and_survives_shell_handover() {
        let mut marks = Launches::default();
        let host = Some(Uuid::new_v4());
        marks.remember(host, "w", Some("b"));
        let now = Instant::now();
        assert!(marks.observe(None, "w", true, now).is_none());
        assert!(marks.observe(host, "other", true, now).is_none());
        assert!(marks.observe(host, "w", false, now).is_some());
        marks.finish_listing(now);
        let start = now + Duration::from_secs(20);
        assert!(marks.observe(host, "w", true, start).is_some());
        marks.finish_listing(start);
        for t in [1, 6, 8] {
            let at = start + Duration::from_secs(t);
            assert!(marks.observe(host, "w", false, at).is_some());
            marks.finish_listing(at);
        }
        let end = start + Duration::from_secs(9);
        assert!(marks.observe(host, "w", false, end).is_none());
        marks.finish_listing(end);
        assert!(marks.0.is_empty());
    }
    #[test]
    fn disappearing_launch_does_not_grant_its_replacement_visibility() {
        let mut marks = Launches::default();
        marks.remember(None, "1", Some("old"));
        marks.remember(None, "1", Some("replacement"));
        marks.remember(None, "2", None);
        let now = Instant::now();
        assert_eq!(
            marks
                .observe(None, "1", true, now)
                .unwrap()
                .block
                .as_deref(),
            Some("replacement")
        );
        marks.finish_listing(now);
        marks.finish_listing(now + Duration::from_secs(1));
        assert!(marks.observe(None, "1", false, now).is_none());
        marks.finish_listing(now + Duration::from_secs(11));
        assert!(marks.0.is_empty());
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn visible_panes(&self) -> Vec<(Uuid, Option<(usize, usize)>)> {
        self.rows
            .iter()
            .map(|row| (row.key.pane, row.split))
            .collect()
    }

    // Advance the same launch timer used by pending drafts and handoffs.
    pub(in crate::workspace_view) fn sample_wrapper(
        &mut self,
        window: &str,
        block: &str,
        elapsed: Option<u64>,
        cx: &mut Context<Self>,
    ) {
        match elapsed {
            None => self.launches.remember(None, window, Some(block)),
            Some(seconds) => {
                self.launches
                    .0
                    .iter_mut()
                    .find(|l| l.window == window)
                    .unwrap()
                    .running = Some(Instant::now() - Duration::from_secs(seconds))
            }
        }
        self.sync(cx);
        cx.notify();
    }
}
