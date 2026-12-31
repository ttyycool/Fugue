//! Serialize new tabs and splits per session without holding up the terminal event loop.
use super::*;
use std::collections::VecDeque;

#[derive(Default)]
pub(super) struct Pending {
    queues: HashMap<Uuid, VecDeque<Request>>,
    floating: std::collections::HashSet<Uuid>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) hold: Option<tokio::sync::oneshot::Receiver<()>>,
}

impl Pending {
    pub(super) fn placing_layer(&self, session: Uuid) -> bool {
        self.floating.contains(&session)
    }

    fn start(&mut self, id: Uuid, request: &Request, queue: VecDeque<Request>) {
        if matches!(
            request.operation,
            Operation::Split {
                placement: Some(_),
                ..
            }
        ) {
            self.floating.insert(id);
        }
        self.queues.insert(id, queue);
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Selection {
    session: Uuid,
    tab: Uuid,
    pane: Option<Uuid>,
    target_tab: Uuid,
    collapsed: bool,
}

impl Selection {
    fn capture(view: &FugueWorkspace, target: &SessionModel) -> Option<Self> {
        let active = view.active_session()?;
        Some(Self {
            session: active.id,
            tab: active.selected_tab,
            pane: active.active_tab().map(|t| t.focused_pane),
            target_tab: target.selected_tab,
            collapsed: target.collapsed,
        })
    }

    // A burst of Ctrl+T follows its own selections, never a user's navigation.
    fn follow(&mut self, before: Self, after: Self) {
        if *self == before {
            *self = after;
        }
    }
}

enum Operation {
    Tab {
        cwd: Option<String>,
        explicit: bool,
    },
    Split {
        direction: Direction,
        divider: Uuid,
        placement: Option<floating_ui::Placement>,
    },
}

struct Request {
    client: Arc<FugueClient>,
    server_id: String,
    operation: Operation,
    relay: Option<Box<relay_ui::Delivery>>,
    selection: Selection,
}

impl Request {
    // Compare creates both panes beside the original source, even though
    // selecting the first result advances the queue's focus guard.
    fn split_source(&self) -> Option<Uuid> {
        self.relay
            .as_ref()
            .map(|d| d.source)
            .or(self.selection.pane)
    }

    fn anchor(&self, session: &SessionModel) -> Option<Arc<TerminalPane>> {
        if !matches!(self.operation, Operation::Split { .. }) {
            return None;
        }
        let id = self.split_source()?;
        let tab = session
            .tabs
            .iter()
            .find(|t| t.id == self.selection.target_tab)?;
        if !tab.pane_ids().contains(&id) {
            return None;
        }
        session.panes.get(&id).cloned()
    }

    fn launch(
        &self,
        anchor: Option<Arc<TerminalPane>>,
    ) -> anyhow::Result<(Arc<TerminalPane>, String)> {
        let block = match &self.operation {
            Operation::Tab { cwd, .. } => {
                self.client
                    .new_window(&self.server_id, cwd.as_deref(), 100, 30)?
            }
            Operation::Split {
                direction, divider, ..
            } => {
                let source = anchor.ok_or_else(|| anyhow::anyhow!("Split source closed"))?;
                let block_id = source
                    .block_id
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("Missing server block_id"))?;
                let cwd = source.cwd.lock().unwrap().clone();
                self.client
                    .split_block_at(block_id, direction.wire(), *divider, Some(&cwd))?
            }
        };
        let pane = TerminalPane::attach_server_block(self.client.clone(), &block)?;
        Ok((pane, block.window_id))
    }

    fn install(
        &self,
        view: &mut FugueWorkspace,
        index: usize,
        pane: Arc<TerminalPane>,
        window: String,
        select: bool,
    ) -> bool {
        let session = &mut view.sessions[index];
        match self.operation {
            Operation::Tab { .. } => session.add_created_tab(pane, Some(window), select),
            Operation::Split {
                direction,
                divider,
                placement,
            } => {
                let Some(anchor) = self.split_source() else {
                    return false;
                };
                let Some(tab) = session.tabs.iter_mut().find(|t| {
                    t.id == self.selection.target_tab
                        && t.server_window_id.as_ref() == Some(&window)
                }) else {
                    return false;
                };
                let ids = tab.pane_ids();
                let new = pane.id;
                if !ids.contains(&new) {
                    if !ids.contains(&anchor) || session.panes.contains_key(&new) {
                        return false;
                    }
                    tab.insert_split(anchor, direction, new, divider);
                    session.panes.insert(new, pane);
                }
                // A peer notification can install this pane before the reply.
                if select {
                    tab.focus(new);
                }
                if let Some(placement) = placement {
                    let Some(transfer) = placement.apply(tab, new) else {
                        return false;
                    };
                    // Save the actual destination tab, even when the user has
                    // since selected another one. Queue before the next split.
                    if let Some(params) = tab.layout_request() {
                        self.client.queue_layout(params);
                    }
                    if select {
                        view.animate_transfer(transfer, true);
                    }
                }
            }
        }
        true
    }

    fn matches(&self, session: &SessionModel) -> bool {
        session.server_session_id.as_ref() == Some(&self.server_id)
            && session
                .client
                .as_ref()
                .is_some_and(|c| Arc::ptr_eq(c, &self.client))
    }
}

fn inherited_directory(cwd: Option<String>, initial: &str) -> Option<String> {
    cwd.filter(|s| !s.is_empty())
        .or_else(|| (!initial.is_empty()).then(|| initial.to_owned()))
}

impl FugueWorkspace {
    pub(super) fn new_session_tab(&mut self, id: Uuid, cx: &mut Context<Self>) {
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == id) else {
            return;
        };
        let dir = inherited_directory(
            s.focused_pane().map(|p| p.cwd.lock().unwrap().clone()),
            &s.cwd,
        );
        if s.client.is_some() {
            self.queue_server_tab(id, dir, false, cx);
            return;
        }
        let dir = dir.filter(|path| std::path::Path::new(path).is_dir());
        match s.new_tab_at(dir) {
            Ok(()) => {
                self.active_session = id;
                self.blur_find();
            }
            Err(e) => self.terminal_launch_error(e),
        }
    }

    pub(super) fn split_terminal(&mut self, direction: Direction, cx: &mut Context<Self>) {
        let Some(s) = self.active_session_mut() else {
            return;
        };
        if s.client.is_some() {
            let id = s.id;
            self.queue_launch(
                id,
                Operation::Split {
                    direction,
                    divider: Uuid::new_v4(),
                    placement: None,
                },
                None,
                cx,
            );
        } else if let Err(err) = s.split_focused(direction) {
            self.terminal_launch_error(err);
        } else {
            self.blur_find();
        }
    }

    pub(super) fn queue_floating_terminal(
        &mut self,
        placement: floating_ui::Placement,
        cx: &mut Context<Self>,
    ) {
        let Some(s) = self.active_session() else {
            return;
        };
        self.queue_launch(
            s.id,
            Operation::Split {
                direction: Direction::Right,
                divider: Uuid::new_v4(),
                placement: Some(placement),
            },
            None,
            cx,
        );
    }

    pub(super) fn queue_server_tab(
        &mut self,
        id: Uuid,
        cwd: Option<String>,
        explicit: bool,
        cx: &mut Context<Self>,
    ) {
        self.queue_launch(id, Operation::Tab { cwd, explicit }, None, cx);
    }

    pub(super) fn queue_relay(
        &mut self,
        id: Uuid,
        delivery: relay_ui::Delivery,
        cx: &mut Context<Self>,
    ) {
        let operation = match delivery.packet.dest {
            crate::relay::Destination::Tab => Operation::Tab {
                cwd: Some(delivery.cwd.clone()),
                explicit: true,
            },
            crate::relay::Destination::Split | crate::relay::Destination::Below => {
                Operation::Split {
                    direction: if delivery.packet.dest == crate::relay::Destination::Below {
                        Direction::Down
                    } else {
                        Direction::Right
                    },
                    divider: Uuid::new_v4(),
                    placement: None,
                }
            }
            _ => return,
        };
        self.queue_launch(id, operation, Some(Box::new(delivery)), cx);
    }

    fn queue_launch(
        &mut self,
        id: Uuid,
        operation: Operation,
        relay: Option<Box<relay_ui::Delivery>>,
        cx: &mut Context<Self>,
    ) {
        let Some(target) = self.sessions.iter().find(|s| s.id == id) else {
            return;
        };
        let (Some(client), Some(server_id), Some(selection)) = (
            target.client.clone(),
            target.server_session_id.clone(),
            Selection::capture(self, target),
        ) else {
            return;
        };
        let request = Request {
            client,
            server_id,
            operation,
            relay,
            selection,
        };
        // An empty deque still has one request in flight.
        if let Some(queue) = self.tab_launches.queues.get_mut(&id) {
            queue.push_back(request);
            return;
        }
        let mut anchor = request.anchor(target);
        self.tab_launches.start(id, &request, VecDeque::new());
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let mut hold = self.tab_launches.hold.take();
        cx.spawn(async move |view, cx| {
            let mut job = request;
            loop {
                let (request, result) = cx
                    .background_executor()
                    .spawn(async move {
                        let result = job.launch(anchor);
                        (job, result)
                    })
                    .await;
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                if let Some(hold) = hold.take() {
                    let _ = hold.await;
                }
                let Ok(Some((next, source))) = view.update(cx, |v, cx| {
                    v.tab_launches.floating.remove(&id);
                    let mut queue = v.tab_launches.queues.remove(&id)?;
                    let index = v.sessions.iter().position(|s| s.id == id)?;
                    let target = &v.sessions[index];
                    if request.matches(target) {
                        let select = Selection::capture(v, target) == Some(request.selection);
                        match result {
                            Ok((pane, window)) if request.client.is_connected() => {
                                let target_id = pane.id;
                                let installed = request.install(v, index, pane, window, select);
                                if !installed {
                                    // The anchor moved or closed. Trust the live server layout.
                                    v.structures.reattach(
                                        &request.client,
                                        &request.server_id,
                                        &v.sessions,
                                    );
                                }
                                if let Some(delivery) = request.relay {
                                    let sent = if installed {
                                        v.finish_relay(id, target_id, *delivery, cx)
                                    } else {
                                        Err(anyhow::anyhow!("Destination unavailable"))
                                    };
                                    if let Err(err) = sent {
                                        v.status_toast =
                                            Some((err.to_string(), std::time::Instant::now()));
                                    }
                                }
                                if installed && select {
                                    if matches!(request.operation, Operation::Tab { .. }) {
                                        v.active_session = id;
                                    }
                                    // A split also hands input to a new terminal. A peer
                                    // may already have attached its own Find editor.
                                    if matches!(v.overlay, ActiveOverlay::Find { pane, .. } if pane != target_id) {
                                        v.blur_find();
                                    }
                                    if let Some(now) = Selection::capture(v, &v.sessions[index]) {
                                        for later in &mut queue {
                                            later.selection.follow(request.selection, now);
                                        }
                                    }
                                }
                            }
                            Err(_)
                                if select
                                    && matches!(
                                        request.operation,
                                        Operation::Tab { explicit: true, .. }
                                    )
                                    && target.remote_host_id.is_some() =>
                            {
                                v.status_toast = Some((
                                    v.tr("Could not open the remote folder.").into(),
                                    std::time::Instant::now(),
                                ));
                            }
                            Err(err) if select => v.terminal_launch_error(err),
                            _ => {}
                        }
                        cx.notify();
                    }
                    // A reconnect may have replaced the client while waiting.
                    while let Some(next) = queue.pop_front() {
                        if next.matches(&v.sessions[index]) && next.client.is_connected() {
                            v.tab_launches.start(id, &next, queue);
                            let source = next.anchor(&v.sessions[index]);
                            return Some((next, source));
                        }
                    }
                    None
                }) else {
                    break;
                };
                job = next;
                anchor = source;
            }
        })
        .detach();
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Selection {
        Selection {
            session: Uuid::new_v4(),
            tab: Uuid::new_v4(),
            pane: Some(Uuid::new_v4()),
            target_tab: Uuid::new_v4(),
            collapsed: true,
        }
    }

    #[test]
    fn repeated_new_tabs_follow_earlier_successes() {
        let (first, second, third) = (sample(), sample(), sample());
        let mut later = first;
        later.follow(first, second);
        later.follow(second, third);
        assert!(later == third);
    }

    #[test]
    fn manual_navigation_breaks_the_chain() {
        let before = sample();
        let after = sample();
        for change in [
            Selection {
                session: after.session,
                ..before
            },
            Selection {
                tab: after.tab,
                ..before
            },
            Selection {
                pane: after.pane,
                ..before
            },
            Selection {
                target_tab: after.target_tab,
                ..before
            },
            Selection {
                collapsed: false,
                ..before
            },
        ] {
            let mut later = change;
            later.follow(before, after);
            assert!(later == change);
        }
    }

    #[test]
    fn inherit_the_pane_directory_without_probing_the_remote_filesystem() {
        assert_eq!(
            inherited_directory(Some("/opt/remote folder".into()), "/home").as_deref(),
            Some("/opt/remote folder")
        );
        assert_eq!(
            inherited_directory(Some(String::new()), "/home").as_deref(),
            Some("/home")
        );
        assert!(inherited_directory(None, "").is_none());
    }
}
