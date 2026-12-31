//! The launcher's model catalogs fetched ahead of time: a port of the app's
//! `prewarmModelCatalogsIfNeeded`, which `startAppFeishuEngines` ran when the bridge started. A
//! few seconds after the Feishu connection starts, each launcher agent's models are read from
//! `agent.catalog` (one agent at a time, the ones already known skipped), so the first launcher
//! card shows them at once instead of after the CLI answers.

use std::sync::Arc;
use std::time::Duration;

use crate::FeishuService;
use fugue_schedules::types::LauncherAgent;

/// `startupPrewarmDelayNs`.
pub const STARTUP_DELAY: Duration = Duration::from_secs(5);
/// The pause between two agents.
const BETWEEN_AGENTS: Duration = Duration::from_millis(200);
/// How long one agent's CLI may take.
const PER_AGENT_TIMEOUT: Duration = Duration::from_secs(60);

impl FeishuService {
    /// Fetches every launcher agent's models not yet cached, after `delay`; how many it fetched.
    pub(crate) async fn prewarm_launcher_catalogs(self: &Arc<Self>, delay: Duration) -> usize {
        if !delay.is_zero() {
            tokio::time::sleep(delay).await;
        }
        let mut fetched = 0;
        for agent in LauncherAgent::ALL {
            let cfg = self.get_config();
            if !cfg.enabled || cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
                return fetched;
            }
            if self.launcher_catalog_is_cached(agent) {
                continue;
            }
            if self.fetch_catalog(agent, PER_AGENT_TIMEOUT).await.is_some() {
                fetched += 1;
            }
            tokio::time::sleep(BETWEEN_AGENTS).await;
        }
        fetched
    }

    /// Starts the prewarm in the background (the bridge just started).
    pub(crate) fn start_launcher_prewarm(self: &Arc<Self>) {
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        let svc = Arc::clone(self);
        tokio::spawn(async move {
            svc.prewarm_launcher_catalogs(STARTUP_DELAY).await;
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::launcher_flow_tests::fixture;

    #[tokio::test]
    async fn the_launchers_catalogs_are_fetched_once_ahead_of_the_first_card() {
        let fx = fixture();
        let first = fx.svc.prewarm_launcher_catalogs(Duration::ZERO).await;
        assert_eq!(first, LauncherAgent::ALL.len(), "every agent's models fetched");
        let calls = fx.bridge.catalog_calls();
        assert_eq!(calls, LauncherAgent::ALL.len(), "one agent per question");
        assert_eq!(fx.svc.prewarm_launcher_catalogs(Duration::ZERO).await, 0, "known catalogs are not fetched again");
        assert_eq!(fx.bridge.catalog_calls(), calls);

        // With the bridge off nothing is fetched.
        let fx = fixture();
        let mut cfg = fx.svc.get_config();
        cfg.enabled = false;
        fx.svc.replace_config_quietly(cfg);
        assert_eq!(fx.svc.prewarm_launcher_catalogs(Duration::ZERO).await, 0);
        assert_eq!(fx.bridge.catalog_calls(), 0);
    }
}
