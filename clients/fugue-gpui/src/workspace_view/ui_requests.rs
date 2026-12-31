//! Local server UI requests are application-wide. Independent windows each
//! subscribe to the same server, so listen once and resolve the owner here.
use super::*;
use gpui::{App, WindowHandle};
use std::time::Instant;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Target {
    Pane(Uuid),
    Tab(Uuid),
}

#[derive(Debug, PartialEq)]
struct Request {
    target: Target,
    reveal: bool,
    session: Option<String>,
}

fn uuid(id: &str, prefix: &str) -> Option<Uuid> {
    Uuid::parse_str(id.strip_prefix(prefix).unwrap_or(id)).ok()
}

impl Request {
    fn parse(event: fugue_protocol::ServerEvent) -> Option<Self> {
        let reveal = match event.event.as_str() {
            "ui.focus" => false,
            "ui.reveal" => true,
            _ => return None,
        };
        let target = match event.block_id {
            Some(id) => Target::Pane(uuid(&id, "block:")?),
            None if !reveal => Target::Tab(uuid(event.window_id.as_deref()?, "window:")?),
            None => return None,
        };
        Some(Self {
            target,
            reveal,
            session: event.session_id,
        })
    }

    fn locate(&self, sessions: &[SessionModel]) -> Option<(Uuid, Uuid)> {
        sessions.iter().find_map(|session| {
            if session.remote_host_id.is_some() || session.server_session_id.is_none() {
                return None;
            }
            let tab = session.tabs.iter().find(|tab| match self.target {
                Target::Pane(id) => {
                    tab.pane_ids().contains(&id)
                        && session.panes.get(&id).is_some_and(|pane| {
                            pane.block_id.is_some() && !pane.exit.finished()
                        })
                }
                Target::Tab(id) => {
                    tab.server_window_id
                        .as_deref()
                        .and_then(|key| uuid(key, "window:"))
                        == Some(id)
                }
            })?;
            Some((session.id, tab.id))
        })
    }

    fn select(&self, cx: &mut App) -> bool {
        let preferred = desktop::workspace(cx);
        let Some((handle, session, tab)) = cx
            .windows()
            .into_iter()
            .filter_map(|w| w.downcast::<FugueWorkspace>())
            .filter_map(|w| {
                let view = w.read(cx).ok()?;
                let (session, tab) = self.locate(&view.sessions)?;
                let preferred = preferred.is_some_and(|p| p.window_id() == w.window_id());
                Some(((view.destination_blocked(), !preferred), (w, session, tab)))
            })
            .min_by_key(|(rank, _)| *rank)
            .map(|(_, destination)| destination)
        else {
            return false;
        };
        if self.reveal && quit_alert::bring_forward(cx) {
            return true;
        }
        let _ = handle.update(cx, |view, window, cx| {
            if !self.reveal && !view.prefs.server_focus_requests_enabled {
                return;
            }
            // A pending paste or close belongs to the original pane.
            if view.destination_blocked() {
                return;
            }
            let previous = view.focused_pane().map(|pane| pane.id);
            let Some(owner) = view.sessions.iter_mut().find(|s| s.id == session) else {
                return;
            };
            // A repeat reveal of the zoomed pane keeps the current zoom.
            if let Target::Pane(id) = self.target {
                if !owner.focus_in_tab(tab, id) {
                    return;
                }
            } else if owner.selected_tab != tab && !owner.select_tab_unzoomed(tab) {
                return;
            }
            owner.collapsed = false;
            view.active_session = session;
            view.tab_preview.clear();
            if self.reveal {
                view.focus_destination(window);
                hotkey::show(window, cx);
            } else {
                view.follow_pane_change(previous);
            }
            cx.notify();
        });
        true
    }
}

struct Listener {
    client: Arc<FugueClient>,
    events: tokio::sync::mpsc::UnboundedReceiver<ClientNotification>,
}
struct Requests {
    listener: Option<Listener>,
    generation: u64,
    waiting: Option<(Request, Instant)>,
    retry: Option<Instant>,
    start_on_launch: bool,
}
impl gpui::Global for Requests {}

pub(super) fn init(isolated: bool, tray_only: bool, cx: &mut App) {
    cx.set_global(Requests {
        listener: None,
        generation: 0,
        waiting: None,
        retry: (!isolated).then(Instant::now),
        start_on_launch: !isolated && tray_only,
    });
}

pub(super) fn attach(client: &Arc<FugueClient>, cx: &mut App) {
    if crate::agents_app() || client.host_id.is_some() {
        return;
    }
    let state = cx.global_mut::<Requests>();
    if state
        .listener
        .as_ref()
        .is_some_and(|l| Arc::ptr_eq(&l.client, client))
    {
        return;
    }
    state.start_on_launch = false;
    state.generation += 1;
    state.waiting = None;
    state.listener = Some(Listener {
        client: client.clone(),
        events: client.subscribe_events(),
    });
}

pub(super) fn poll(cx: &mut App) {
    let state = cx.global_mut::<Requests>();
    if state
        .listener
        .as_ref()
        .is_some_and(|l| !l.client.is_connected())
    {
        state.listener = None;
        state.waiting = None;
        state.generation += 1;
    }
    let Some(listener) = &mut state.listener else {
        // Tray-only startup and server restarts have no workspace to attach us.
        if state.retry.is_some_and(|next| Instant::now() >= next) {
            state.retry = None;
            // A hidden launch gets the same single startup attempt as a
            // visible window. Subsequent polls respect an explicit Stop.
            let launch = std::mem::take(&mut state.start_on_launch);
            let connect = cx.background_executor().spawn(async move {
                if launch {
                    diagnostics::connect_for_launch()
                } else {
                    FugueClient::connect_local().map(|(client, _)| client)
                }
            });
            cx.spawn(async move |cx| {
                let result = connect.await;
                let _ = cx.update(|cx| {
                    let state = cx.global_mut::<Requests>();
                    state.retry = Some(Instant::now() + Duration::from_secs(3));
                    if state.listener.is_none() {
                        if let Ok(client) = result {
                            attach(&client, cx);
                        }
                    }
                });
            })
            .detach();
        }
        return;
    };
    let mut requests = Vec::new();
    while let Ok(note) = listener.events.try_recv() {
        if let ClientNotification::Event(event) = note {
            if let Some(req) = Request::parse(event) {
                requests.push(req);
            }
        }
    }
    // A focus event can follow window.new or block.split on the same pipe
    // before the background snapshot has attached that terminal.
    if requests.is_empty() {
        if let Some((req, until)) = state.waiting.take() {
            if Instant::now() < until && !req.select(cx) {
                cx.global_mut::<Requests>().waiting = Some((req, until));
            }
        }
        return;
    }
    for req in requests {
        if !req.reveal
            && desktop::workspace(cx).is_none_or(|w| {
                !w.read(cx)
                    .is_ok_and(|v| v.prefs.server_focus_requests_enabled)
            })
        {
            continue;
        }
        let state = cx.global_mut::<Requests>();
        state.generation += 1;
        state.waiting = None;
        let generation = state.generation;
        if req.select(cx) {
            continue;
        }
        let Some(session) = req.session.clone() else {
            continue;
        };
        if !req.reveal
            || cx
                .windows()
                .into_iter()
                .filter_map(|w| w.downcast::<FugueWorkspace>())
                .any(|w| {
                    w.read(cx).is_ok_and(|v| {
                        v.sessions.iter().any(|s| {
                            s.remote_host_id.is_none()
                                && s.server_session_id.as_ref() == Some(&session)
                        })
                    })
                })
        {
            cx.global_mut::<Requests>().waiting =
                Some((req, Instant::now() + Duration::from_secs(3)));
            continue;
        }
        let Some(listener) = &cx.global::<Requests>().listener else {
            continue;
        };
        let client = listener.client.clone();
        let fetch = cx.background_executor().spawn(async move {
            let snapshot: SessionSnapshot = serde_json::from_value(
                client.call_rpc("session.view", serde_json::json!({"session_id":session}))?,
            )?;
            anyhow::ensure!(snapshot.session_id == session, "Unexpected session");
            SessionModel::from_server_snapshot(&snapshot, client)
        });
        cx.spawn(async move |cx| {
            let Ok(session) = fetch.await else { return };
            let _ = cx.update(|cx| {
                // A later request, reconnect or manual attachment wins the race.
                if cx.global::<Requests>().generation != generation
                    || req.select(cx)
                    || req.locate(std::slice::from_ref(&session)).is_none()
                {
                    return;
                }
                if let Some(window) = desktop::workspace(cx) {
                    adopt(window, session, &req, cx);
                } else if let Err(error) = desktop::show_session(session, cx) {
                    tracing::warn!("Unable to reveal terminal: {error}");
                } else {
                    req.select(cx);
                }
            });
        })
        .detach();
    }
}

fn adopt(window: WindowHandle<FugueWorkspace>, session: SessionModel, req: &Request, cx: &mut App) {
    if cx
        .windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
        .any(|w| {
            w.read(cx).is_ok_and(|v| {
                v.sessions
                    .iter()
                    .any(|s| s.remote_host_id.is_none() && s.id == session.id)
            })
        })
    {
        return;
    }
    let _ = window.update(cx, |v, _, cx| {
        if !session.client.as_ref().is_some_and(|c| c.is_connected()) {
            return;
        }
        if let Some(client) = &session.client {
            if !v
                .local_server
                .as_ref()
                .is_some_and(|c| Arc::ptr_eq(c, client))
                && !v
                    .sessions
                    .iter()
                    .any(|s| s.client.as_ref().is_some_and(|c| Arc::ptr_eq(c, client)))
            {
                forward_events(
                    None,
                    client.subscribe_events(),
                    v.async_tx.clone(),
                    Arc::downgrade(client),
                );
            }
        }
        let slot = v
            .sessions
            .iter()
            .rposition(|s| s.remote_host_id.is_none())
            .map_or(v.sessions.len(), |last| last + 1);
        v.sessions.insert(slot, session);
        cx.notify();
    });
    req.select(cx);
}
#[cfg(test)]
mod tests {
    use super::*;

    fn event(name: &str, pane: Option<String>, tab: Option<String>) -> fugue_protocol::ServerEvent {
        fugue_protocol::ServerEvent {
            seq: 1,
            event: name.into(),
            payload: serde_json::json!({}),
            session_id: Some("session:example".into()),
            window_id: tab,
            block_id: pane,
        }
    }

    #[test]
    fn requests_require_explicit_local_targets_and_respect_preference_defaults() {
        let id = Uuid::new_v4();
        let tab = Some(format!("window:{id}"));
        for name in ["window.focus_noted", "window.focus_changed", "ui.reveal"] {
            assert!(Request::parse(event(name, None, tab.clone())).is_none());
        }
        let block = Some(format!("block:{id}"));
        assert!(Request::parse(event("window.focus_noted", block.clone(), tab.clone())).is_none());
        assert!(
            Request::parse(event("ui.focus", Some("block:invalid".into()), tab.clone())).is_none()
        );
        let request = Request::parse(event("ui.reveal", block, tab)).unwrap();
        assert_eq!(request.target, Target::Pane(id));
        assert!(request.reveal);
        let prefs: FuguePreferences = serde_json::from_str("{}").unwrap();
        assert!(prefs.server_focus_requests_enabled);
        let prefs: FuguePreferences =
            serde_json::from_str(r#"{"serverFocusRequestsEnabled":false}"#).unwrap();
        assert!(!prefs.server_focus_requests_enabled);
    }

    #[test]
    fn target_uses_wire_window_id_and_rejects_remote_or_exited_panes() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut tab = crate::model::TabModel::single(pane.id);
        let wire_id = Uuid::new_v4();
        tab.server_window_id = Some(format!("window:{wire_id}"));
        let owner = Uuid::new_v4();
        let expected = Some((owner, tab.id));
        let mut sessions = [SessionModel {
            id: owner,
            server_session_id: Some("session:example".into()),
            name: String::new(),
            cwd: String::new(),
            selected_tab: tab.id,
            tabs: vec![tab],
            collapsed: false,
            remote_host_id: None,
            remote_host_name: None,
            client: None,
            panes: HashMap::from([(pane.id, pane.clone())]),
        }];
        let focus = Request::parse(event("ui.focus", None, Some(wire_id.to_string()))).unwrap();
        let reveal = Request::parse(event("ui.reveal", Some(pane.id.to_string()), None)).unwrap();
        assert_eq!(focus.locate(&sessions), expected);
        assert_eq!(reveal.locate(&sessions), expected);
        sessions[0].remote_host_id = Some(Uuid::new_v4());
        assert!(focus.locate(&sessions).is_none() && reveal.locate(&sessions).is_none());
        sessions[0].remote_host_id = None;
        pane.exit.record(0);
        assert!(reveal.locate(&sessions).is_none());
    }
}
