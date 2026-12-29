//! What the hosted app-server tells a block (`app_server/`): its activity report, its to-do list
//! (the thread's plan) and its conversation title. A child module of `state`, beside
//! `activity_hints`, so it works on the block's own machine and metadata.

use super::{BlockActor, ServerState};
use fugue_agents::facts::AppServerReport;
use fugue_agents::todos::TodoSnapshot;
use fugue_agents::Signal;

impl BlockActor {
    /// Feeds the thread's state (and its plan, when it changed) to the block's machine and tells
    /// clients what changed. A report repeated unchanged only renews its lease.
    pub(crate) fn apply_app_server(
        &self,
        state: &ServerState,
        report: AppServerReport,
        todos: Option<(String, Option<TodoSnapshot>)>,
    ) -> bool {
        let mut signals = vec![Signal::AppServer(report)];
        if let Some((session, snapshot)) = todos {
            signals.push(Signal::Todos { session, snapshot });
        }
        self.feed_and_publish(state, signals)
    }

    /// The thread's name as the block's conversation title (None: the title readers decide
    /// again).
    pub(crate) fn set_app_server_title(
        &self, state: &ServerState, agent: &str, thread: Option<String>, name: Option<String>,
    ) {
        let changed = {
            let mut meta = self.meta.write();
            if meta.canonical_agent() != Some(agent) {
                return;
            }
            let next = thread.map(|id| (agent.to_owned(), id));
            let title = name.filter(|_| next.is_some()).map(|n| (agent.to_owned(), n));
            let repaint = meta.agent_resume != next || (title.is_some() && meta.agent_title != title);
            if repaint {
                meta.agent_resume = next;
                meta.agent_title = title;
            }
            repaint
        };
        if changed {
            self.broadcast_meta(state);
        }
    }

    /// Whether the hosted app-server knows this block's thread (its readers of screens, rollouts
    /// and title stores then stand back).
    pub(crate) fn app_server_attached(&self, state: &ServerState) -> bool {
        state.app_server_if_started().is_some_and(|hub| hub.is_attached(&self.id))
    }
}
