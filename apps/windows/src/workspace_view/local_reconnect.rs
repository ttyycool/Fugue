//! One local pipe per independent workspace. A mirrored window shares the
//! subscriptions and can outlive the workspace that opened the first pipe.
use super::*;
use crate::remote::StopNotice;
use std::{rc::Rc, time::Instant};
const RETRY: Duration = Duration::from_secs(3);
const CHECK: Duration = Duration::from_millis(180);

// ServerComebackPolicy: leave an announced handoff to its initiator first.
// An ordinary stop (including a user disconnect) must never start a server.
const LOOK_FOR: Duration = Duration::from_secs(30);
const WINDOW: Duration = Duration::from_secs(600);
const START_LIMIT: usize = 3;

#[derive(Default)]
struct Starts(Vec<((u32, i64), Instant)>);
impl gpui::Global for Starts {}
impl Starts {
    fn claim(&mut self, instance: (u32, i64), now: Instant) -> bool {
        self.0
            .retain(|(_, time)| now.saturating_duration_since(*time) < WINDOW);
        if self.0.len() >= START_LIMIT || self.0.iter().any(|(id, _)| *id == instance) {
            return false;
        }
        self.0.push((instance, now));
        true
    }
}

fn start_delay(reason: StopNotice, survived: bool) -> Option<Duration> {
    match reason {
        StopNotice::Stop => None,
        StopNotice::Handoff => Some(Duration::from_secs(10)),
        StopNotice::Silent if survived => Some(Duration::from_millis(1500)),
        StopNotice::Silent => None,
    }
}

struct Comeback {
    lost: std::sync::Weak<FugueClient>,
    instance: (u32, i64),
    dir: String,
    socket: String,
    after: Instant,
    until: Instant,
    tried: bool,
}

impl Comeback {
    fn new(client: &Arc<FugueClient>, info: &ServerInfoSummary, now: Instant) -> Option<Self> {
        let delay = start_delay(client.stop_notice(), client.last_info_survives())?;
        if client.host_id.is_some() || info.server_pid == 0 || info.started_at_ms <= 0 {
            return None;
        }
        Some(Self {
            lost: Arc::downgrade(client),
            instance: (info.server_pid, info.started_at_ms),
            dir: info.runtime_dir.clone(),
            socket: info.server_socket.clone(),
            after: now + delay,
            until: now + LOOK_FOR,
            tried: false,
        })
    }

    fn applies(&self, view: &FugueWorkspace, now: Instant) -> bool {
        now < self.until
            && view.sessions.iter().any(|s| {
                lost(s)
                    && s.client.as_ref().is_some_and(|c| {
                        self.lost.ptr_eq(&Arc::downgrade(c)) && c.stop_notice() != StopNotice::Stop
                    })
                    && s.panes.values().any(|p| !p.exit.finished())
            })
    }

    fn claim(&mut self, now: Instant, cx: &mut gpui::App) -> bool {
        if self.tried || now < self.after || now >= self.until {
            return false;
        }
        self.tried = true;
        if cx.try_global::<Starts>().is_none() {
            cx.set_global(Starts::default());
        }
        cx.global_mut::<Starts>().claim(self.instance, now)
    }
}

pub(super) fn lost(session: &SessionModel) -> bool {
    session.remote_host_id.is_none()
        && session.server_session_id.is_some()
        && session
            .client
            .as_ref()
            .is_some_and(|client| client.host_id.is_none() && !client.is_connected())
}

struct Connection {
    client: Arc<FugueClient>,
    events: tokio::sync::mpsc::UnboundedReceiver<ClientNotification>,
    info: ServerInfoSummary,
    sessions: HashMap<String, SessionSnapshot>,
}

impl Connection {
    fn read(client: Arc<FugueClient>, has_lost: bool) -> anyhow::Result<Self> {
        let events = client.subscribe_events();
        let info = client.fetch_info()?;
        // A complete enumeration distinguishes surviving subscriptions
        // from layouts lost during a confirmed non-handoff restart.
        let sessions = if has_lost || crate::agents_app() {
            client
                .fetch_state()?
                .sessions
                .into_iter()
                .map(|s| (s.session_id.clone(), s))
                .collect()
        } else {
            HashMap::new()
        };
        Ok(Self {
            client,
            events,
            info,
            sessions,
        })
    }
}

pub(super) fn observe(
    view: &FugueWorkspace,
    cx: &mut Context<FugueWorkspace>,
    connect: impl Fn(bool) -> anyhow::Result<Arc<FugueClient>> + Send + Sync + 'static,
    start: impl Fn(&str, &str) -> anyhow::Result<()> + Send + Sync + 'static,
) {
    let group = Rc::downgrade(&view.mirrors);
    let peers = move || {
        group
            .upgrade()
            .map(|g| {
                g.borrow()
                    .iter()
                    .filter_map(|e| e.upgrade())
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default()
    };
    let connect = Arc::new(connect);
    let start = Arc::new(start);
    let mut comeback: Option<Comeback> = None;
    let mut retry = Instant::now();
    cx.spawn(async move |_, cx| {
        loop {
            cx.background_executor().timer(CHECK).await;
            let Ok(step) = cx.update(|cx| {
                let windows = peers();
                let first = windows.first()?.read(cx);
                let current = first.local_server.clone();
                let alive = current.as_ref().is_some_and(|c| c.is_connected());
                if alive {
                    comeback = None;
                }
                if alive && first.local_server_info.is_some() {
                    return Some(None);
                }
                let has_lost = first.sessions.iter().any(lost);
                let manual = windows.iter().any(|w| w.read(cx).services.connecting());
                let now = Instant::now();
                if let Some(client) = current.as_ref().filter(|_| !alive) {
                    comeback = first
                        .local_server_info
                        .as_ref()
                        .and_then(|info| Comeback::new(client, info, now))
                        .filter(|plan| plan.applies(first, now));
                    if diagnostics::managing_service(cx) {
                        // Diagnostics owns this restart. Keep probing for the
                        // new pipe, but do not race it with another launch.
                        if let Some(plan) = &mut comeback {
                            plan.tried = true;
                        }
                    }
                    for window in &windows {
                        window.update(cx, |v, cx| {
                            v.recovery.disconnected(v.local_server_info.as_ref());
                            v.local_server = None;
                            v.local_server_info = None;
                            v.services.disconnected();
                            if comeback.is_some() {
                                v.services.begin_connection();
                            }
                            cx.notify();
                        });
                    }
                    retry = Instant::now();
                }
                // A new terminal is an explicit request, unlike a status refresh.
                // Let an ongoing Stop or Restart finish before acting on it.
                let requested = windows.iter().any(|w| w.read(cx).needs_local_server())
                    && !diagnostics::managing_service(cx);
                if !requested && !manual && comeback.is_none() && Instant::now() < retry {
                    return Some(None);
                }
                Some(Some((current.filter(|_| alive), has_lost, requested)))
            }) else {
                break;
            };
            let Some(step) = step else { break };
            let Some((existing, has_lost, requested)) = step else {
                continue;
            };
            let connect = connect.clone();
            let (result, missing) = cx
                .background_executor()
                .spawn(async move {
                    // Only a missing pipe warrants a launch. A failed RPC
                    // after opening the pipe must never start a second daemon.
                    match existing.map(Ok).unwrap_or_else(|| connect(requested)) {
                        Ok(client) => (Connection::read(client, has_lost), false),
                        Err(error) => {
                            let missing = error
                                .downcast_ref::<std::io::Error>()
                                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound);
                            (Err(error), missing)
                        }
                    }
                })
                .await;
            if requested {
                // The explicit attempt already covered startup. Never let
                // recovery race it or retry a failed launch on every poll.
                comeback = None;
            }
            if let Some(plan) = &mut comeback {
                let now = Instant::now();
                let Ok(wanted) = cx.update(|cx| {
                    let windows = peers();
                    let first = windows.first()?.read(cx);
                    if first.local_server.is_some() || !plan.applies(first, now) {
                        return None;
                    }
                    if diagnostics::managing_service(cx) {
                        plan.tried = true;
                    }
                    Some(missing && plan.claim(now, cx))
                }) else {
                    break;
                };
                if wanted == Some(true) {
                    let starter = start.clone();
                    let dir = plan.dir.clone();
                    let pipe = plan.socket.clone();
                    match cx
                        .background_executor()
                        .spawn(async move { starter(&dir, &pipe) })
                        .await
                    {
                        // The failed probe predates this start. Don't flash
                        // Offline while waiting for the first fresh probe.
                        Ok(()) => continue,
                        Err(error) => tracing::warn!(
                            "Could not bring back the local Fugue server: {error}"
                        ),
                    }
                }
                if wanted.is_none() || result.is_ok() {
                    comeback = None;
                }
            }
            retry = Instant::now() + RETRY;
            if cx
                .update(|cx| {
                    let windows = peers();
                    let Some(first) = windows.first() else { return };
                    let result = result.and_then(|link| {
                        if link.client.is_connected() {
                            Ok(link)
                        } else {
                            Err(std::io::Error::from(std::io::ErrorKind::BrokenPipe).into())
                        }
                    });
                    if let Err(error) = &result {
                        // A short gap is normal during a handoff. Keep the
                        // settings spinner and the last terminal frame until
                        // the initiator has had time to bring up its server.
                        if comeback.as_ref().is_some_and(|p| Instant::now() < p.after) {
                            return;
                        }
                        for window in windows {
                            if window.read(cx).services.connecting() || requested {
                                window.update(cx, |v, cx| {
                                    if requested {
                                        v.local_start_failed();
                                    }
                                    if v.services.connecting() {
                                        v.services.connection_failed(error);
                                    }
                                    cx.notify();
                                });
                            }
                        }
                        return;
                    }
                    let Ok(link) = result else { return };
                    // A tray reveal can already own the local pipe but have no
                    // cached capabilities. It only needs its info filled in.
                    if let Some(active) = first.read(cx).local_server.as_ref() {
                        if !Arc::ptr_eq(active, &link.client) {
                            return;
                        }
                    } else {
                        forward_events(
                            None,
                            link.events,
                            first.read(cx).async_tx.clone(),
                            Arc::downgrade(&link.client),
                        );
                    }
                    ui_requests::attach(&link.client, cx);
                    // Mirrors share the subscription queue. Keep the disconnected
                    // session intact until all of its replacement streams exist.
                    let mut surviving = link.sessions;
                    for (index, window) in windows.iter().enumerate() {
                        window.update(cx, |v, cx| {
                            v.local_server = Some(link.client.clone());
                            v.local_server_info = Some(link.info.clone());
                            v.services.reconnected(v.settings_page);
                            if index == 0 {
                                v.reconnect_registry();
                                // Only Terminal owns the saved layout and recovery store.
                                if !crate::agents_app() {
                                    v.resume_startup(cx);
                                    v.restore_planned(&surviving, cx);
                                }
                                for session in v.sessions.iter().filter(|s| lost(s)) {
                                    if let Some(snap) = session.server_session_id.as_ref()
                                        .and_then(|id| surviving.remove(id))
                                    {
                                        v.structures.rejoin(&link.client, session.id, snap);
                                    }
                                }
                                if crate::agents_app() {
                                    // Catch up on sessions created while Agents had no stream.
                                    for id in surviving.keys() {
                                        v.structures.discover(&link.client, id.clone(), &v.sessions);
                                    }
                                }
                            }
                            cx.notify();
                        });
                    }
                })
                .is_err()
            {
                break;
            }
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stop_and_direct_terminals_never_restart() {
        assert_eq!(start_delay(StopNotice::Stop, true), None);
        assert_eq!(start_delay(StopNotice::Stop, false), None);
        assert_eq!(start_delay(StopNotice::Silent, false), None);
        assert_eq!(
            start_delay(StopNotice::Silent, true),
            Some(Duration::from_millis(1500))
        );
        assert_eq!(
            start_delay(StopNotice::Handoff, false),
            Some(Duration::from_secs(10))
        );
    }

    #[test]
    fn windows_share_a_start_per_instance_and_three_per_ten_minutes() {
        let now = Instant::now();
        let mut starts = Starts::default();
        assert!(starts.claim((100, 1), now));
        assert!(!starts.claim((100, 1), now + Duration::from_secs(1)));
        // Windows may reuse the PID for a later daemon.
        assert!(starts.claim((100, 2), now + Duration::from_secs(2)));
        assert!(starts.claim((200, 3), now + Duration::from_secs(3)));
        assert!(!starts.claim((300, 4), now + WINDOW - Duration::from_millis(1)));
        assert!(starts.claim((300, 4), now + WINDOW));
        assert!(!starts.claim((400, 5), now + WINDOW + Duration::from_secs(1)));
    }
}
