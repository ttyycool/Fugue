use crate::{RpcError, StdioJsonRpcHost};
use std::{future::Future, sync::Arc, time::Duration};
use tokio::{
    sync::watch,
    time::{sleep, Instant},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResidentState {
    Stopped,
    Starting,
    Running,
    Backoff { attempt: usize },
    WaitingForAuth,
    Retired,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    Start,
    Wait,
    Stop,
    Retire,
}

/// Application hooks perform negotiation and report sanitized state. The supervisor
/// owns restart timing and observes the same connection used by on-demand calls.
pub struct ResidentSupervisor {
    host: Arc<StdioJsonRpcHost>,
    action: watch::Sender<Action>,
}

fn delay(attempt: usize) -> Duration {
    let base = [1, 2, 5, 10, 30, 60][attempt.min(5)];
    Duration::from_millis(base * rand::random_range(800..=1200))
}

impl ResidentSupervisor {
    pub fn new(host: Arc<StdioJsonRpcHost>) -> Self {
        Self { host, action: watch::channel(Action::Start).0 }
    }
    fn signal(&self, action: Action) {
        self.action.send_if_modified(|current| {
            if *current == Action::Retire || (*current == Action::Stop && action != Action::Retire) {
                return false;
            }
            *current = action;
            true
        });
    }
    pub fn login(&self) {
        self.signal(Action::Start);
    }
    pub fn unauthorized(&self) {
        self.signal(Action::Wait);
    }
    pub fn stop(&self, retire: bool) {
        self.signal(if retire { Action::Retire } else { Action::Stop });
    }

    pub async fn run<F: Future<Output = Result<(), RpcError>>>(
        &self,
        start: impl Fn() -> F,
        changed: impl Fn(ResidentState),
        stop_method: &str,
        stop_params: serde_json::Value,
    ) {
        let mut actions = self.action.subscribe();
        let mut attempt = 0;
        self.host.resident(true);
        loop {
            let action = *actions.borrow_and_update();
            match action {
                Action::Stop | Action::Retire => break,
                Action::Wait => {
                    changed(ResidentState::WaitingForAuth);
                    let _ = actions.changed().await;
                    attempt = 0;
                    continue;
                }
                Action::Start => {}
            }
            changed(ResidentState::Starting);
            let mut dead = self.host.disconnected();
            let result = tokio::select! {
                biased;
                _ = actions.changed() => { attempt = 0; continue; }
                r = start() => r,
            };
            match result {
                Ok(()) => {
                    changed(ResidentState::Running);
                    let since = Instant::now();
                    tokio::select! {
                        _ = actions.changed() => {attempt = 0; continue;}
                        _ = dead.changed() => if since.elapsed() >= Duration::from_secs(60) { attempt = 0; },
                    }
                }
                Err(RpcError::Remote { code, .. }) if code == "not_authorized" => {
                    if !actions.has_changed().unwrap_or(false) {
                        self.unauthorized();
                    }
                    continue;
                }
                Err(_) => {}
            }
            changed(ResidentState::Backoff { attempt });
            tokio::select! {
                _ = actions.changed() => attempt = 0,
                _ = sleep(delay(attempt)) => attempt = attempt.saturating_add(1),
            }
        }
        let budget = Duration::from_secs(2);
        let stop = self.host.duplex_call(stop_method, stop_params, budget, |_| true, false);
        let _ = tokio::time::timeout(budget, stop).await;
        self.host.resident(false);
        if *actions.borrow() == Action::Retire {
            self.host.shutdown().await;
            changed(ResidentState::Retired);
        } else {
            changed(ResidentState::Stopped);
        }
    }
}

#[test]
fn restart_delays_are_bounded() {
    for (i, base) in [1, 2, 5, 10, 30, 60, 60].into_iter().enumerate() {
        assert!((800 * base..=1200 * base).contains(&delay(i).as_millis()));
    }
}
