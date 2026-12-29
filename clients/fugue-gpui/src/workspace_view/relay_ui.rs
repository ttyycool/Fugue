use super::*;
use crate::agents::Agent;
use crate::relay::{Destination, Packet, Query, Role, Snapshot};
use anyhow::{ensure, Context as _, Result};

pub(super) struct Delivery {
    pub(super) source: Uuid,
    pub(super) cwd: String,
    role: Role,
    pub(super) packet: Packet,
}

pub(super) struct Page {
    pub(super) source: Uuid,
    pub(super) query: String,
    pub(super) selected: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Action {
    Send(Agent, Destination),
    Return(Agent, Uuid),
    Compare,
    SetRole(Role),
}
// An existing partner can be replaced or receive new input while preparing
// a packet. Never append relay text to that replacement or a new draft.
fn receiver_current(live: &TerminalPane, captured: &TerminalPane, epoch: u64, cwd: &str) -> bool {
    live.shares_terminal(captured) && live.accepts_input()
        && live.input_epoch() == epoch && *live.cwd.lock().unwrap() == cwd
}

#[test]
fn pending_return_rejects_replaced_or_edited_terminals() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let (replacement, _other) = TerminalPane::fixture_focus();
    let epoch = pane.input_epoch();
    let cwd = pane.cwd.lock().unwrap().clone();
    assert!(receiver_current(&pane.mirror(), &pane, epoch, &cwd));
    assert!(!receiver_current(&replacement, &pane, epoch, &cwd));
    assert!(!receiver_current(&pane, &pane, epoch, "different directory"));
    pane.write_input(b"draft");
    assert!(!receiver_current(&pane, &pane, epoch, &cwd));
}

fn program_agent(raw: &str) -> Option<Agent> {
    let name = crate::program::normalize(raw.trim_matches('"'));
    let stem = name.strip_suffix(".cmd").or_else(|| name.strip_suffix(".bat")).unwrap_or(&name);
    Agent::parse(stem).or_else(|| Agent::ALL.into_iter().find(|agent| agent.executables().contains(&stem)))
}

pub(super) fn detect(pane: &TerminalPane) -> Option<Agent> {
    // A recent activity report can outlive the program that sent it.
    let program = program_agent(&pane.program_name.lock().unwrap());
    program.or_else(|| pane.deck_agent_name().and_then(Agent::parse))
        .or_else(|| {
            pane.activity.lock().unwrap().as_ref()?.agent.as_ref()
                .and_then(|agent| Agent::parse(agent.as_str()))
        })
        .or_else(|| Agent::parse(&pane.reported_title()))
}

// Use a title or badge for suggestions when the server only knows the shell.
// A custom label alone must not switch delivery from launch to raw PTY input.
fn suggested_agent(pane: &TerminalPane) -> Option<Agent> {
    detect(pane)
        .or_else(|| title_agent(&pane.program_title()))
        .or_else(|| title_agent(&pane.reported_title()))
        .or_else(|| title_agent(pane.label.lock().unwrap().as_deref()?))
}

fn title_agent(text: &str) -> Option<Agent> {
    let title = text.trim();
    let name = title.split_once(" · ").map_or(title, |(name, _)| name);
    Agent::parse(name).or_else(|| program_agent(name))
        .or_else(|| Agent::parse(name.split_whitespace().next()?))
}

// AgentRelay.siblingPanes visits local focus history before the remaining
// layout, including floating panes. A tab can still remember a moved pane.
fn sibling_ids(tab: &crate::model::TabModel, source: Uuid) -> Vec<Uuid> {
    let layout = tab.pane_ids();
    let mut remaining: std::collections::HashSet<_> = layout.iter().copied().collect();
    if !remaining.remove(&source) {
        return Vec::new();
    }
    tab.recent_focus.iter().chain(&layout).copied()
        .filter(|id| remaining.remove(id))
        .collect()
}

impl FugueWorkspace {
    pub(super) fn open_relay(&mut self, window: &Window) {
        if let Some(pane) = self.focused_pane() {
            self.filter_focused = false;
            self.overlay = ActiveOverlay::Relay(Page {
                source: pane.id,
                query: String::new(),
                selected: 0,
            });
            self.palette_query.start_edit("");
            self.menu_scroll = gpui::ScrollHandle::new();
            self.palette_mouse = Some(window.mouse_position());
        }
    }
    pub(super) fn relay_partner(&self, source: Uuid) -> Option<Arc<TerminalPane>> {
        let session = self.active_session()?;
        if let (Some(client), Some(key)) = (&session.client, &session.server_session_id) {
            return client
                .relay_partners(key, source)
                .into_iter()
                .find_map(|id| {
                    session
                        .panes
                        .get(&id)
                        .filter(|p| !p.exit.finished())
                        .cloned()
                });
        }
        self.relay_history.iter().rev().find_map(|&(a, b)| {
            let id = if a == source {
                b
            } else if b == source {
                a
            } else {
                return None;
            };
            session
                .panes
                .get(&id)
                .filter(|p| !p.exit.finished())
                .cloned()
        })
    }

    fn return_action(&self, source: Uuid, partner: &TerminalPane) -> Action {
        let agent = suggested_agent(partner).or_else(|| {
            let session = self.active_session()?;
            session.client.as_ref()?.relay_origin(
                session.server_session_id.as_deref()?, source, partner.id,
            )
        }).unwrap_or(Agent::Codex);
        Action::Return(agent, partner.id)
    }

    // A header command identifies its own source. As in AgentRelay.swift,
    // wait for the packet before focusing the receiver. No palette is opened.
    pub(super) fn return_findings(
        &mut self,
        source: Uuid,
        target: Uuid,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        let Some(partner) = self.relay_partner(source).filter(|p| p.id == target) else {
            return;
        };
        self.begin_relay(source, self.return_action(source, &partner), "", window, cx);
    }
    pub(super) fn relay_rows(&self, page: &Page) -> Vec<palette_results::Row> {
        use palette_results::{Row, Target};
        let Some(session) = self.active_session() else {
            return vec![];
        };
        let Some(source) = session.panes.get(&page.source).filter(|p| !p.exit.finished()) else {
            return vec![];
        };
        let Some(tab) = session.active_tab().filter(|tab| tab.focused_pane == page.source) else {
            return vec![];
        };
        let query = Query::parse(&page.query, suggested_agent(source));
        let role = self.prefs.relay_role;
        let mut rows = Vec::new();
        let subtitle = if query.note.is_empty() {
            self.tr(role.label()).to_string()
        } else {
            format!("“{}”", query.note)
        };
        let badge = self.tr(role.badge());
        let send = |section, title: String, detail: &str, action| Row {
            section: Some(section),
            title: title.into(),
            detail: detail.to_string(),
            target: Target::Relay(page.source, action),
            subtitle: subtitle.clone(),
            checked: false,
            more: false,
        };
        for id in sibling_ids(tab, page.source) {
            let Some(sibling) = session.panes.get(&id).filter(|p| !p.exit.finished()) else {
                continue;
            };
            rows.push(send(
                "Sibling Pane",
                self.tr("Send Handoff to Sibling Pane (%@)")
                    .replace("%@", &sibling.display_title()),
                badge,
                Action::Send(query.sibling_target(suggested_agent(sibling)), Destination::Existing(id)),
            ));
        }
        for (dest, format) in [
            (Destination::Split, "Relay to %@ in Split Pane"),
            (Destination::Tab, "Relay to %@ in New Tab"),
        ] {
            for agent in query.agents() {
                rows.push(send(
                    dest.label(),
                    self.tr(format).replace("%@", agent.display_name()),
                    if rows.is_empty() { "↩" } else { badge },
                    Action::Send(agent, dest),
                ));
            }
        }
        if let Some(partner) = self.relay_partner(source.id) {
            rows.push(send(
                "Multi-Agent Fusion",
                self.tr("Return Findings to %@")
                    .replace("%@", &partner.display_title()),
                self.tr("Relay Loop"),
                self.return_action(source.id, &partner),
            ));
        }
        rows.push(send(
            "Multi-Agent Fusion",
            self.tr("Compare Claude Code & Codex Side-by-Side").into(),
            badge,
            Action::Compare,
        ));
        for choice in Role::ALL {
            let badge = self.tr(choice.badge());
            rows.push(Row {
                section: Some("Handoff Role"),
                title: self
                    .tr("Role: %@")
                    .replace("%@", self.tr(choice.label()))
                    .into(),
                subtitle: String::new(),
                detail: if role == choice {
                    format!("✓ {badge}")
                } else {
                    badge.to_string()
                },
                target: Target::Relay(page.source, Action::SetRole(choice)),
                checked: false,
                more: false,
            });
        }
        rows.push(Row {
            section: Some("Export"),
            title: self
                .tr("Copy Handoff Packet (.fugue/relay/latest.md)")
                .into(),
            subtitle: source.short_cwd(),
            detail: String::new(),
            target: Target::Relay(page.source, Action::Send(query.target, Destination::Copy)),
            checked: false,
            more: false,
        });
        let mut previous = None;
        for row in &mut rows {
            if previous == row.section {
                row.section = None;
            } else {
                previous = row.section;
            }
        }
        rows
    }

    pub(super) fn relay_key(
        &mut self,
        key: &gpui::Keystroke,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let ActiveOverlay::Relay(page) = &mut self.overlay else {
            return false;
        };
        self.palette_mouse = Some(window.mouse_position());
        if key.key == "backspace" && page.query.is_empty() {
            self.return_to_palette();
            return true;
        }
        if let Some(changed) = self.palette_query.key(&mut page.query, key, false, cx) {
            if changed {
                self.query_changed();
            }
            return true;
        }
        match key.key.as_str() {
            "escape" if page.query.is_empty() => self.return_to_palette(),
            "escape" => {
                self.palette_query.focus(&page.query, true);
                self.palette_query.commit(&mut page.query, None, "", false);
                self.query_changed();
            }
            "up" | "down" | "enter" => {
                let ActiveOverlay::Relay(page) = &self.overlay else {
                    return false;
                };
                let rows = self.relay_rows(page);
                let index = if page.selected < rows.len() {
                    page.selected
                } else {
                    0
                };
                if key.key == "enter" {
                    if let Some(palette_results::Target::Relay(source, action)) =
                        rows.get(index).map(|row| row.target)
                    {
                        self.select_relay(source, action, window, cx);
                    }
                } else if let ActiveOverlay::Relay(page) = &mut self.overlay {
                    page.selected = palette_results::navigate(index, rows.len(), key.key == "down");
                    self.menu_scroll.scroll_to_item(page.selected);
                }
            }
            _ => return false,
        }
        true
    }

    pub(super) fn select_relay(
        &mut self,
        source_id: Uuid,
        action: Action,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::Relay(page) = &self.overlay else {
            return;
        };
        // Keep the identity of the painted target across asynchronous pane updates.
        if page.source != source_id
            || self.palette_query.marked(&page.query).is_some()
            || !self
                .focused_pane()
                .is_some_and(|p| p.id == source_id && !p.exit.finished())
            || !self
                .relay_rows(page)
                .iter()
                .any(|r| r.target == palette_results::Target::Relay(source_id, action))
        {
            return;
        }
        if let Action::SetRole(role) = action {
            self.prefs.relay_role = role;
            self.prefs.save();
            cx.notify();
            return;
        }
        let text = page.query.clone();
        self.begin_relay(source_id, action, &text, window, cx);
    }

    fn begin_relay(
        &mut self,
        source_id: Uuid,
        action: Action,
        text: &str,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        let Some(session) = self.active_session() else { return };
        let Some(source) = session.panes.get(&source_id).filter(|p| !p.exit.finished()) else { return };
        let Some(focused) = session.focused_pane() else { return };
        let origin = (session.id, session.selected_tab);
        let receiver = match action {
            Action::Return(_, id) | Action::Send(_, Destination::Existing(id)) => {
                let Some(pane) = session.panes.get(&id) else { return };
                Some((pane.clone(), pane.input_epoch()))
            }
            _ => None,
        };
        let local = session.remote_host_id.is_none();
        let agent = suggested_agent(source);
        let query = Query::parse(text, agent);
        let mut role = self.prefs.relay_role;
        let mut note = query.note.to_owned();
        let mut targets = match action {
            Action::Compare => {
                let pair = if agent == Some(Agent::Claude) {
                    [Agent::Codex, Agent::Claude]
                } else {
                    [Agent::Claude, Agent::Codex]
                };
                pair.into_iter().map(|a| (a, Destination::Split)).collect()
            }
            Action::Return(agent, partner) => {
                role = Role::ContinueTask;
                if note.is_empty() {
                    note = format!(
                        "Apply the review findings and verification feedback from {}.",
                        source.display_title()
                    );
                }
                vec![(agent, Destination::Existing(partner))]
            }
            Action::Send(agent, dest) => vec![(agent, dest)],
            Action::SetRole(_) => unreachable!(),
        };
        if let Some(mut tab) = session.active_tab().cloned() {
            for (_, dest) in &mut targets {
                if *dest != Destination::Split {
                    continue;
                }
                let actions = pane_actions::PaneActions::for_tab(
                    &tab,
                    self.floating_canvas(window),
                    self.prefs.pane_style.gap_px(),
                    window.scale_factor(),
                    &self.prefs,
                );
                if let Some(direction) = actions
                    .split(AppCommand::SplitColumns)
                    .or_else(|| actions.split(AppCommand::SplitBestFit))
                {
                    if direction == Direction::Down {
                        *dest = Destination::Below;
                    }
                    tab.insert_split(source.id, direction, Uuid::new_v4(), Uuid::new_v4());
                } else {
                    *dest = Destination::Tab;
                }
            }
        }
        let host = session
            .client
            .clone()
            .filter(|c| c.supports_relay_prepare() && source.block_id.is_some());
        let original = source.clone();
        let viewport = if host.is_some() {
            String::new()
        } else {
            source
                .snapshot_lines(&self.selected_theme(), self.prefs.terminal_colors)
                .0
                .into_iter()
                .map(|row| {
                    let line: String = row
                        .cells
                        .into_iter()
                        .map(|c| c.ch)
                        .filter(|ch| *ch != '\0')
                        .collect();
                    line.trim_end().to_string()
                })
                .collect::<Vec<_>>()
                .join("\n")
        };
        let snapshot = Snapshot {
            session: session.name.clone(),
            source: agent
                .map(|a| a.display_name().to_owned())
                .unwrap_or_else(|| source.display_title()),
            block: source
                .block_id
                .clone()
                .unwrap_or_else(|| source.id.to_string()),
            cwd: source.cwd.lock().unwrap().clone(),
            role,
            note,
            viewport,
        };
        if matches!(self.overlay, ActiveOverlay::Relay(_)) {
            self.palette_query.blur();
            self.palette_return = None;
            self.overlay = ActiveOverlay::None;
        }
        cx.notify();
        cx.spawn(async move |view, cx| {
            let role = snapshot.role;
            let cwd = snapshot.cwd.clone();
            let result = crate::remote::runtime()
                .spawn(async move {
                    if let Some(client) = host {
                        return snapshot.prepare_on_host(&client, &targets).await;
                    }
                    let git = if local {
                        snapshot.git_context().await
                    } else {
                        String::new()
                    };
                    tokio::task::spawn_blocking(move || {
                        targets
                            .into_iter()
                            .map(|(agent, dest)| snapshot.packet(agent, dest, &git, local))
                            .collect::<Result<Vec<_>>>()
                    })
                    .await?
                })
                .await;
            let _ = view.update(cx, |this, cx| {
                let delivered = result
                    .map_err(anyhow::Error::from)
                    .and_then(|r| r)
                    .and_then(|packets| {
                        let session = this.active_session().context("Session closed")?;
                        ensure!(
                            (session.id, session.selected_tab) == origin
                                && session.focused_pane().is_some_and(|p| p.shares_terminal(&focused))
                                && session.active_tab().is_some_and(|tab| tab.presents_pane(source_id))
                                && session.panes.get(&source_id).is_some_and(|p| p.shares_terminal(&original)
                                    && !p.exit.finished() && *p.cwd.lock().unwrap() == cwd),
                            "Source pane changed"
                        );
                        if let Some((peer, epoch)) = receiver {
                            ensure!(
                                session.panes.get(&peer.id).is_some_and(|p|
                                    receiver_current(p, &peer, epoch, &cwd))
                                    && !this.ime_preedit.as_ref().is_some_and(|mark| mark.owner == peer.id)
                                    && !this.destination_blocked(),
                                "Destination changed"
                            );
                            if matches!(action, Action::Send(_, Destination::Existing(_))) {
                                ensure!(session.active_tab().is_some_and(|tab| tab.pane_ids().contains(&peer.id)),
                                    "Sibling moved to another tab");
                            }
                            if let Action::Return(_, id) = action {
                                ensure!(this.relay_partner(source_id).is_some_and(|p| p.id == id),
                                    "Relay partner changed");
                            }
                        }
                        for packet in packets {
                            if packet.dest == Destination::Copy {
                                cx.write_to_clipboard(ClipboardItem::new_string(packet.body));
                            } else {
                                this.deliver_relay(source_id, &cwd, role, packet, cx)?;
                            }
                        }
                        Ok(())
                    });
                if let Err(e) = delivered {
                    this.status_toast = Some((e.to_string(), std::time::Instant::now()));
                }
                cx.notify();
            });
        })
        .detach();
    }
    fn deliver_relay(
        &mut self,
        source: Uuid,
        cwd: &str,
        role: Role,
        packet: Packet,
        cx: &mut Context<Self>,
    ) -> Result<()> {
        let previous = self.focused_pane().map(|pane| pane.id);
        let session = self.active_session_mut().context("Session closed")?;
        if session.client.is_some()
            && matches!(
                packet.dest,
                Destination::Tab | Destination::Split | Destination::Below
            )
        {
            let id = session.id;
            self.queue_relay(
                id,
                Delivery {
                    source,
                    cwd: cwd.into(),
                    role,
                    packet,
                },
                cx,
            );
            return Ok(());
        }
        match packet.dest {
            Destination::Copy => unreachable!(),
            Destination::Existing(id) => {
                let existing = session.panes.get(&id).context("Destination pane closed")?;
                ensure!(
                    *existing.cwd.lock().unwrap() == cwd,
                    "Select a pane in the same working directory"
                );
                let tab = session.tabs.iter().find(|t| t.pane_ids().contains(&id))
                    .context("Destination tab closed")?.id;
                ensure!(session.focus_in_tab(tab, id), "Destination pane closed");
            }
            Destination::Tab => session.new_tab_at(Some(cwd.into()))?,
            Destination::Split | Destination::Below => {
                let tab = session
                    .tabs
                    .iter_mut()
                    .find(|t| t.pane_ids().contains(&source))
                    .context("Source tab closed")?;
                tab.focus(source);
                session.selected_tab = tab.id;
                session.split_focused(if packet.dest == Destination::Below {
                    Direction::Down
                } else {
                    Direction::Right
                })?;
            }
        }
        let session_id = session.id;
        let target = session
            .focused_pane()
            .context("Destination pane closed")?
            .id;
        if matches!(packet.dest, Destination::Existing(_)) {
            self.follow_pane_change(previous);
        }
        self.finish_relay(
            session_id,
            target,
            Delivery {
                source,
                cwd: cwd.into(),
                role,
                packet,
            },
            cx,
        )
    }

    pub(super) fn finish_relay(
        &mut self,
        session_id: Uuid,
        target: Uuid,
        delivery: Delivery,
        cx: &mut Context<Self>,
    ) -> Result<()> {
        if matches!(delivery.packet.dest, Destination::Existing(_)) {
            return self.submit_relay(session_id, target, delivery, cx);
        }
        let pane = self
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .and_then(|s| s.panes.get(&target))
            .cloned()
            .context("Destination pane closed")?;
        cx.spawn(async move |view, cx| {
            // New Windows shells can discard text during startup. Give the
            // shell a chance to paint, bounding the wait for empty prompts.
            let start = std::time::Instant::now();
            while !pane.has_prompt_text()
                && pane.accepts_input()
                && pane.input_epoch() == 0
                && start.elapsed() < Duration::from_secs(4)
            {
                cx.background_executor()
                    .timer(Duration::from_millis(40))
                    .await;
            }
            let _ = view.update(cx, |this, cx| {
                let unchanged = this
                    .sessions
                    .iter()
                    .find(|s| s.id == session_id)
                    .and_then(|s| s.panes.get(&target))
                    .is_some_and(|p| p.shares_terminal(&pane) && p.input_epoch() == 0);
                if !unchanged {
                    this.status_toast =
                        Some(("Destination changed".into(), std::time::Instant::now()));
                } else if let Err(err) = this.submit_relay(session_id, target, delivery, cx) {
                    this.status_toast = Some((err.to_string(), std::time::Instant::now()));
                }
                cx.notify();
            });
        })
        .detach();
        Ok(())
    }

    fn submit_relay(
        &mut self,
        session_id: Uuid,
        target: Uuid,
        delivery: Delivery,
        cx: &mut Context<Self>,
    ) -> Result<()> {
        // Resolve by identity, never by whatever terminal happens to be
        // selected when a delayed server response reaches this window.
        let Delivery {
            source,
            cwd,
            role,
            packet,
        } = delivery;
        let session = self
            .sessions
            .iter_mut()
            .find(|s| s.id == session_id)
            .context("Session closed")?;
        let from = session.panes.get(&source).context("Source pane closed")?;
        ensure!(
            !from.exit.finished() && *from.cwd.lock().unwrap() == cwd,
            "Source pane changed"
        );
        let pane = session
            .panes
            .get(&target)
            .cloned()
            .context("Destination pane closed")?;
        ensure!(
            pane.id != source && pane.accepts_input() && *pane.cwd.lock().unwrap() == cwd,
            "Destination unavailable"
        );
        let badge = format!("{} · {}", packet.agent.display_name(), role.badge());
        if packet.dest == Destination::Tab {
            let tab = session
                .tabs
                .iter_mut()
                .find(|t| t.pane_ids().contains(&target))
                .context("Destination tab closed")?;
            tab.label = Some(badge.clone());
            if let (Some(client), Some(window_id)) = (&session.client, &tab.server_window_id) {
                client.queue_session_edit(
                    "window.rename",
                    serde_json::json!({"window_id":window_id, "label":badge}),
                    |err| tracing::debug!("Could not label relay tab: {err}"),
                );
            }
        }
        let receipt = match (
            &session.client,
            &session.server_session_id,
            from.block_id.as_deref(),
            pane.block_id.as_deref(),
        ) {
            (Some(client), Some(key), Some(a), Some(b)) => packet
                .note(role, a, b)
                .map(|note| (client.clone(), key.clone(), note)),
            _ => None,
        };
        let running = matches!(packet.dest, Destination::Existing(_)) && detect(&pane).is_some();
        if !running {
            if let (Some(client), Some(block_id)) = (&session.client, &pane.block_id) {
                client.queue_session_edit(
                    "block.rename",
                    serde_json::json!({"block_id":block_id, "label":badge}),
                    |err| tracing::debug!("Could not label relay pane: {err}"),
                );
            }
            *pane.label.lock().unwrap() = Some(badge);
        }
        let input = packet.input(running);
        #[cfg(feature = "visual-tests")]
        let input = if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            format!("echo ('fixture-' + (6*7) + ' {input}')")
        } else {
            input
        };
        if let (Some(client), Some(block)) = (
            session
                .client
                .clone()
                .filter(|c| c.supports_submit_prompt()),
            pane.block_id.clone(),
        ) {
            // Match TerminalPane.submitThroughServer. Once dispatched, an
            // ambiguous failure must never cause the same command to run twice.
            let bracketed = pane.bracketed();
            pane.note_prompt_submission();
            cx.spawn(async move |view, cx| {
                let result = crate::remote::runtime()
                    .spawn(async move {
                        client
                            .call_rpc_async(
                                "block.submit_prompt",
                                serde_json::json!({
                                    "block_id":block, "text":input, "bracketed":bracketed
                                }),
                            )
                            .await
                    })
                    .await;
                match result {
                    Ok(Ok(reply)) if reply["submitted"] == true => {
                        if let Some((client, key, note)) = receipt {
                            client.note_relay(&key, note);
                        }
                    }
                    _ => {
                        let _ = view.update(cx, |this, cx| {
                            this.status_toast = Some((
                                "Could not confirm handoff".into(),
                                std::time::Instant::now(),
                            ));
                            cx.notify();
                        });
                    }
                }
            })
            .detach();
            return Ok(());
        }
        let before = pane.input_epoch();
        ensure!(pane.paste_if_current(&input, true, Some(before)), "Destination unavailable");
        let epoch = before.wrapping_add(1);
        cx.spawn(async move |view, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(120))
                .await;
            let _ = view.update(cx, |this, cx| {
                if !pane.write_input_if_current(b"\r", Some(epoch)) {
                    return;
                }
                if let Some((client, key, note)) = receipt {
                    client.note_relay(&key, note);
                } else {
                    this.relay_history.push((source, pane.id));
                    if this.relay_history.len() > 100 {
                        this.relay_history.remove(0);
                    }
                }
                cx.notify();
            });
        })
        .detach();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn siblings_follow_local_recency_then_layout_without_moved_or_duplicate_panes() {
        let [source, a, b, c, moved] = [1, 2, 3, 4, 5].map(Uuid::from_u128);
        let mut tab = crate::model::TabModel::single(source);
        for (anchor, id) in [(source, a), (a, b), (b, c)] {
            tab.insert_split(anchor, Direction::Right, id, Uuid::new_v4());
        }
        tab.recent_focus = vec![source, c, moved, c, a];
        assert_eq!(sibling_ids(&tab, source), [c, a, b]);
        assert!(sibling_ids(&tab, moved).is_empty());
        tab.focus(b);
        tab.focus(source);
        assert_eq!(sibling_ids(&tab, source), [b, c, a]);
    }

    #[test]
    fn program_precedes_titles_and_labels_only_suggest_a_target() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = r"C:\Program Files\Cursor\agent.EXE".into();
        *pane.label.lock().unwrap() = Some("Claude Code · Relay · Continue".into());
        assert_eq!(suggested_agent(&pane), Some(Agent::Cursor));
        *pane.program_name.lock().unwrap() = "pwsh.exe".into();
        assert_eq!(detect(&pane), None);
        assert_eq!(suggested_agent(&pane), Some(Agent::Claude));
        assert_eq!(title_agent("TRAE · Review"), Some(Agent::Traex));
        assert_eq!(title_agent("pipeline build"), None);
        assert_eq!(program_agent("TRAe-cli.cmd"), Some(Agent::Traex));
    }

    #[test]
    fn intervening_mirror_input_cancels_the_delayed_enter() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let mirror = pane.mirror();
        assert!(pane.paste_if_current("first", true, Some(0)));
        assert!(mirror.write_input(b"x"));
        assert!(!pane.write_input_if_current(b"\r", Some(1)));
        assert!(!pane.paste_if_current("stale", true, Some(1)));
        assert_eq!(pane.input_epoch(), 2);
        pane.expect_input(&mut wire, &[b"first", b"x"]);
    }

    #[test]
    fn launch_waits_for_printed_prompt_and_respects_typing_in_mirrors() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        assert!(!pane.has_prompt_text());
        pane.fixture_output(b"\x1b[2J\x1b[1;3H");
        assert!(!pane.has_prompt_text());
        pane.fixture_output(b"Welcome\r\n");
        assert!(!pane.has_prompt_text());
        pane.fixture_output(b"PS C:\\> \x1b[?2004h");
        assert!(pane.has_prompt_text());
        assert!(pane.bracketed());
        assert_eq!(pane.input_epoch(), 0);
        pane.mirror().write_input(b"whoami");
        assert_eq!(pane.input_epoch(), 1);
    }
}
