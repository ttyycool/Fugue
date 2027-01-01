//! Running terminal settings belong to an exact pane, agent and thread.
//! The on-screen footer describes what is running. A user pick takes
//! precedence while the agent is busy or a command is in flight.
mod agy;
use super::*;
use crate::terminal::agent_prompt::{Agent, Failure};
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Clone, Debug, Eq, PartialEq)]
struct Reading {
    model: String,
    effort: Option<String>,
}
fn preset_for(agent: &Agent) -> Option<Preset> {
    let key = crate::terminal::agent_prompt::commands::cli(&agent.program);
    PRESETS.into_iter().find(|a| a.id == key)
}
fn footer(program: &str, screen: &str) -> Option<Reading> {
    let mut lines = screen.lines().rev().take(70).collect::<Vec<_>>();
    lines.reverse();
    match program {
        "codex" | "traex" => {
            let n = lines
                .iter()
                .rposition(|line| line.trim_start().starts_with(['›', '❯']))?;
            let line = lines[n + 1..]
                .iter()
                .map(|line| line.trim())
                .find(|l| !l.is_empty() && !l.starts_with('─'))?;
            let first = line.split(" · ").next()?.trim();
            let (label, word) = first.rsplit_once(' ')?;
            let effort = word.to_ascii_lowercase();
            if !matches!(
                effort.as_str(),
                "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max" | "ultra"
            ) || label.trim().is_empty()
            {
                return None;
            }
            Some(Reading {
                model: label.trim().into(),
                effort: Some(effort),
            })
        }
        "cursor" => {
            let n = lines
                .iter()
                .rposition(|l| l.trim_start().starts_with('→'))?;
            let mut line = lines[n + 1..]
                .iter()
                .map(|l| l.trim())
                .find(|l| !l.is_empty())?;
            let mut known = false;
            for mode in ["Run Everything", "Run in Sandbox", "Auto-review"] {
                if let Some(rest) = line.strip_suffix(mode).filter(|s| s.ends_with("   ")) {
                    line = rest.trim_end();
                    known = true;
                    break;
                }
            }
            let mut words = line.split(" · ").map(str::trim);
            let model = words.next()?;
            if model.is_empty() || model.starts_with(['~', '/']) {
                return None;
            }
            for word in words {
                if word != "MAX"
                    && !word.strip_suffix('%').is_some_and(|n| {
                        n.chars().all(|c| c.is_ascii_digit() || c == '.')
                            && n.parse::<f32>().is_ok()
                    })
                {
                    return None;
                }
                known = true;
            }
            known.then(|| Reading {
                model: model.into(),
                effort: None,
            })
        }
        "agy" => agy::status_line_model(screen)
            .map(|(model, effort)| Reading { model, effort }),
        _ => None,
    }
}
/// What runs, first as the agent's own line on the screen names it, then as its
/// server reads it. agy's line is whatever the user's command prints, so its
/// server's reading goes first once it names the level too (an older one does not).
fn running(
    selected: Preset,
    screen: &str,
    state: &crate::terminal::transcript::composer::Snapshot,
    models: &[Model],
    command: Option<&str>,
) -> Option<Reading> {
    let shown = || footer(selected.id, screen);
    let served = || {
        let id = state.model.as_ref()?;
        // Claude Code's settings add `[1m]` to an id, its log does not.
        let bare = |id: &str| id.split('[').next().unwrap_or(id).to_ascii_lowercase();
        let offered = || models.iter().filter(|m| m.agent == selected && m.command_id() == command);
        let known = offered()
            .find(|m| m.id.eq_ignore_ascii_case(id))
            .or_else(|| offered().find(|m| bare(&m.id) == bare(id)));
        Some(Reading {
            model: known
                .map(|m| m.label.clone())
                .or_else(|| state.model_label.clone())
                .unwrap_or_else(|| id.clone()),
            effort: state.effort.clone(),
        })
    };
    if selected.id == "agy" && state.effort.is_some() {
        return served().or_else(shown);
    }
    shown().or_else(served)
}
fn token(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 200
        && !s.starts_with('-')
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"._:/+[]@".contains(&c) || c == b'-')
}
fn commands(
    provider: &str,
    id: &str,
    effort: Option<&str>,
    model_changed: bool,
    level_changed: bool,
) -> Vec<String> {
    let mut result = vec![];
    let effort = effort.filter(|s| token(s)).map(str::to_ascii_lowercase);
    match provider {
        "codex" | "traex" if token(id) => {
            let suffix = effort
                .map(|e| format!(" --reasoning={e}"))
                .unwrap_or_default();
            result.push(format!("/model {id}{suffix}"));
        }
        "claude" | "agy" => {
            if model_changed {
                let name = if id.is_empty() && provider == "claude" {
                    "default"
                } else {
                    id
                };
                if !token(name) || provider == "agy" && name == "default" {
                    return vec![];
                }
                result.push(format!("/model {name}"));
            }
            if level_changed || provider == "agy" && model_changed {
                if let Some(e) = effort {
                    result.push(format!("/effort {e}"));
                }
            }
        }
        _ => {}
    }
    result
}
struct Held {
    resume: bool,
    text: String,
    epoch: u64,
    since: Instant,
}
pub(in crate::workspace_view::deck::pending) struct Live {
    pub(super) tab: Tab,
    pub(super) agent: Agent,
    read: Option<Reading>,
    requested: bool,
    hosted: Option<String>,
    tier_pick: Option<String>,
    explicit: bool,
    queue: std::collections::VecDeque<String>,
    flight: Option<Arc<AtomicBool>>,
    held: Option<Held>,
    failed: bool,
    confirm: Option<Instant>,
}
impl Drop for Live {
    fn drop(&mut self) {
        if let Some(token) = &self.flight {
            token.store(false, Ordering::Release);
        }
    }
}
// Once the user changes to a model without the chosen tier, explicitly
// request Standard on subsequent turns. Returning to a compatible model
// should not resurrect a previously discarded Fast selection.
fn reconcile_tier(choice: &mut Option<String>, model: &Model) {
    if let Some(tier) = choice {
        if tier.as_str() != "default" && !model.speeds.iter().any(|(id, _)| id == tier.as_str()) {
            *tier = "default".into();
        }
    }
}

impl Live {
    pub(super) fn reconcile_speed(&mut self) {
        if let Some(model) = self.tab.options.selected(self.tab.selected) {
            reconcile_tier(&mut self.tier_pick, model);
        }
    }

    pub(super) fn busy(&self) -> bool {
        !self.queue.is_empty() || self.flight.is_some()
    }
    fn sync_speed(&mut self, state: &crate::terminal::transcript::composer::Snapshot) {
        let o = &mut self.tab.options;
        let reported = state.tier.as_ref().filter(|_| self.hosted.is_some());
        let tier = self.tier_pick.as_ref().or(reported);
        o.speed = tier
            .filter(|id| {
                id.as_str() != "default"
                    && o.selected(self.tab.selected)
                        .is_some_and(|m| m.speeds.iter().any(|(s, _)| s == *id))
            })
            .cloned();
    }
    pub(super) fn choose_speed(&mut self, id: Option<String>) {
        self.tier_pick = Some(id.unwrap_or_else(|| "default".into()));
    }
    fn align(&mut self) {
        if self.explicit || self.busy() {
            return;
        }
        let o = &mut self.tab.options;
        let Some(read) = &self.read else {
            // A provider default is not proof that a terminal runs it.
            o.picked = None;
            o.effort = None;
            return;
        };
        let Some(i) = o.models.iter().position(|m| {
            m.agent == self.tab.selected && m.command_id() == o.commands.picked.as_deref()
                && (m.id.eq_ignore_ascii_case(&read.model)
                    || m.label.eq_ignore_ascii_case(&read.model))
        }) else {
            o.picked = None;
            o.effort = None;
            return;
        };
        o.choose(i, true);
        o.effort = read.effort.clone();
        o.speed = None;
    }
    pub(super) fn label(&self) -> (String, Option<String>) {
        if !self.explicit {
            if let Some(r) = &self.read {
                return (r.model.clone(), r.effort.clone());
            }
            return (self.tab.selected.title.to_owned(), None);
        }
        let o = &self.tab.options;
        (
            o.selected(self.tab.selected)
                .map_or_else(|| self.tab.selected.title.to_owned(), |m| m.label.clone()),
            o.effort.clone(),
        )
    }
    pub(super) fn picked(&mut self, changed_model: bool) {
        let o = &self.tab.options;
        let Some(m) = o.selected(self.tab.selected) else {
            return;
        };
        let model = changed_model || self.queue.iter().any(|s| s.starts_with("/model "));
        let level = !changed_model || self.queue.iter().any(|s| s.starts_with("/effort "));
        let steps = commands(m.agent.id, &m.id, o.effort.as_deref(), model, level);
        if steps.is_empty() {
            return;
        }
        self.explicit = true;
        self.failed = false;
        self.confirm = None;
        self.queue = steps.into();
    }
}
impl Pending {
    pub(super) fn model_mut(&mut self, key: Key) -> Option<&mut Tab> {
        if let Some(s) = self
            .switches
            .staged
            .as_mut()
            .filter(|s| s.tab.row.key == key)
        {
            return Some(&mut s.tab);
        }
        if let Some(item) = self.running.get_mut(&key) {
            return Some(&mut item.tab);
        }
        self.tabs.iter_mut().find(|t| t.row.key == key)
    }
}
impl Agents {
    pub(in crate::workspace_view::deck) fn set_thread_snapshot(
        &mut self,
        state: crate::terminal::transcript::composer::Snapshot,
        cx: &mut Context<Self>,
    ) {
        let Some(key) = self.selection else { return };
        if state.hosted != self.thread.snapshot.hosted || state.steps.is_empty() {
            self.thread.checklist = Default::default();
        }
        if let Some(live) = self.pending.running.get_mut(&key) {
            if live.hosted != state.hosted {
                let previous = live.hosted.is_some();
                live.hosted = state.hosted.clone();
                live.tier_pick = None;
                live.held = None;
                live.queue.clear();
                live.explicit = false;
                live.failed = false;
                live.confirm = None;
                live.read = None;
                if let Some(job) = live.flight.take() {
                    job.store(false, Ordering::Release);
                }
                if previous {
                    self.pending.picker = None;
                }
            }
            live.sync_speed(&state);
        }
        self.thread
            .checklist
            .set_active(state.steps.iter().any(|s| s.active));
        if self.thread.snapshot.approval != state.approval {
            self.thread.approval =
                super::super::super::approval::Card::for_request(state.approval.as_ref());
        }
        // Screen-driven forms are reconciled together with the latest VT below.
        self.thread.snapshot = state;
        self.sync_goal();
        self.thread.dialog_rev = None;
        if let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) {
            self.sync_dialog(&pane, cx);
        }
        cx.notify();
    }
    pub(in crate::workspace_view::deck) fn hosted_target(
        &self,
    ) -> Option<crate::terminal::agent_prompt::Hosted> {
        let thread = self.thread.snapshot.hosted.clone()?;
        let speed = self
            .selection
            .and_then(|key| self.pending.running.get(&key))
            .and_then(|l| {
                if l.hosted.as_ref() != Some(&thread)
                    || l.tab.selected.id != "codex"
                    || l.tier_pick.is_none()
                    || self.thread.snapshot.working
                {
                    return None;
                }
                Some(
                    l.tab
                        .options
                        .speed
                        .clone()
                        .unwrap_or_else(|| "default".into()),
                )
            });
        Some(crate::terminal::agent_prompt::Hosted {
            plan: self.composer.plans.enabled(self.selection?.host, &thread),
            access: self.picked_access(),
            thread,
            speed,
            images: Vec::new(),
        })
    }
    pub(super) fn model_tab(&self) -> Option<&Tab> {
        self.handoff_tab()
            .or_else(|| self.pending_tab())
            .or_else(|| Some(&self.pending.running.get(&self.selection?)?.tab))
    }
    pub(super) fn can_pick(&self, m: &Model) -> bool {
        if m.command.is_some() && !self.model_tab().is_some_and(|t| t.options.can_browse_model(m)) {
            return false;
        }
        let Some(live) = self.selection.and_then(|k| self.pending.running.get(&k)) else {
            return true;
        };
        if self.pending.switches.inflight.contains(&live.tab.row.key) {
            return false;
        }
        if live.tab.selected == m.agent && live.tab.options.commands.running.as_deref() != m.command_id() {
            return false;
        }
        if live.tab.selected != m.agent {
            return !live.busy()
                && live.held.is_none()
                && live.tab.target().is_some()
                && live
                    .tab
                    .row
                    .pane
                    .upgrade()
                    .is_some_and(|p| p.block_id.is_some());
        }
        if self.handoff_tab().is_some()
            && live.tab.options.picked.as_deref() == Some(m.key().as_str())
        {
            return true;
        }
        matches!(m.agent.id, "codex" | "traex" | "agy" | "claude")
            && (token(&m.id)
                || m.id.is_empty() && m.agent.id == "claude" && !m.label.ends_with("(CLI default)"))
    }
    pub(super) fn discover_running(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.selection else { return };
        let Some(live) = self.pending.running.get_mut(&key) else {
            return;
        };
        if live.requested || live.tab.options.pending.is_some() {
            return;
        }
        live.requested = true;
        self.refresh_models(key, false, cx);
    }
    pub(super) fn align_running(&mut self, key: Key) {
        if let Some(live) = self.pending.running.get_mut(&key) {
            live.align();
            live.sync_speed(&self.thread.snapshot);
        }
    }
    pub(in crate::workspace_view::deck) fn retain_live_models(&mut self, rows: &[Row]) {
        self.pending.running.retain(|k, live| {
            rows.iter()
                .any(|r| r.key == *k && r.pane.ptr_eq(&live.tab.row.pane))
        });
    }
    pub(in crate::workspace_view::deck) fn cancel_held_prompt(&mut self) {
        if let Some(live) = self
            .selection
            .and_then(|key| self.pending.running.get_mut(&key))
        {
            live.held = None;
        }
        self.restore_held_prompt();
    }
    pub(in crate::workspace_view::deck) fn leave_models(&mut self) {
        self.restore_held_prompt();
        self.pending.switches.staged = None;
        if let Some(live) = self
            .selection
            .and_then(|key| self.pending.running.get_mut(&key))
        {
            live.held = None;
            if let Some(token) = &live.flight {
                token.store(false, Ordering::Release);
            }
        }
    }
    pub(in crate::workspace_view::deck) fn read_model(
        &mut self,
        pane: &Arc<TerminalPane>,
        cx: &mut Context<Self>,
    ) {
        let Some(key) = self.selection else {
            return;
        };
        let command = pane.agent_command();
        let current = pane
            .agent()
            .and_then(|agent| Some((preset_for(&agent)?, agent)));
        if self.pending.running.get(&key).is_some_and(|live| {
            current
                .as_ref()
                .is_none_or(|(_, agent)| live.agent != *agent)
                || live.tab.options.commands.running.as_ref() != command.as_ref().map(|r| &r.0)
                || !live.tab.row.pane.ptr_eq(&Arc::downgrade(pane))
        }) {
            self.dismiss_permissions();
            self.pending.running.remove(&key);
            self.pending.switches.staged = None;
            self.pending.picker = None;
            self.pending.anchor.set(None);
            cx.notify();
        }
        let Some((selected, agent)) = current else {
            return;
        };
        if !self.pending.running.contains_key(&key) {
            let Some(row) = self.current().cloned() else {
                return;
            };
            let client = pane
                .agent_client()
                .filter(|client| client.host_id == key.host)
                .as_ref()
                .map(Arc::downgrade)
                .unwrap_or_default();
            let mut options = Options::default();
            options.replace(vec![Model::fallback(selected)], selected);
            if let Some((id, name)) = command {
                options.models.clear();
                options.commands.running = Some(id.clone());
                options.commands.picked = Some(id);
                options.commands.name = Some(name);
                options.picked = None;
            }
            let tab = Tab {
                initial_draft: false,
                custom_title: None,
                row,
                client,
                selected,
                host_name: None,
                session: None,
                catalog: Catalog::Ready(vec![selected]),
                status: Status::Ready,
                options,
            };
            self.pending.running.insert(
                key,
                Live {
                    tab,
                    agent,
                    read: None,
                    requested: false,
                    hosted: None,
                    tier_pick: None,
                    explicit: false,
                    queue: Default::default(),
                    flight: None,
                    held: None,
                    failed: false,
                    confirm: None,
                },
            );
            cx.notify();
        }
        let live = self.pending.running.get_mut(&key).unwrap();
        let state = &self.thread.snapshot;
        let options = &live.tab.options;
        let actual = running(selected, &self.screen.text, state, &options.models, options.commands.running.as_deref());
        if let Some(r) = actual {
            let changed = live.read.as_ref() != Some(&r);
            let expected = live.tab.options.selected(selected).is_some_and(|m| {
                m.label.eq_ignore_ascii_case(&r.model) || m.id.eq_ignore_ascii_case(&r.model)
            }) && live.tab.options.effort == r.effort;
            if !live.busy()
                && live.explicit
                && live
                    .confirm
                    .is_some_and(|at| expected || at.elapsed() >= Duration::from_millis(3500))
            {
                live.explicit = false;
                live.confirm = None;
                live.read = Some(r);
                live.align();
                cx.notify();
            } else if changed {
                live.read = Some(r);
                live.align();
                cx.notify();
            }
        }
        live.sync_speed(state);
        self.tick_setting(cx);
        if self
            .pending
            .running
            .get(&key)
            .is_none_or(|l| l.held.is_none())
            && self.restore_held_prompt()
        {
            cx.notify();
        }
    }

    pub(in crate::workspace_view::deck) fn model_notice(&self, zh: bool) -> Option<&'static str> {
        let live = self.pending.running.get(&self.selection?)?;
        if live.failed {
            return Some(if zh {
                "未确认切换，请检查终端"
            } else {
                "Check the model in the terminal"
            });
        }
        if live.held.is_some() {
            return Some(if zh {
                "等待切换后发送…"
            } else {
                "Waiting to send after switch…"
            });
        }
        if live.flight.is_some() {
            return Some(if zh {
                "正在切换模型…"
            } else {
                "Switching model…"
            });
        }
        if !live.queue.is_empty() {
            return Some(if zh {
                "等待输入框空闲…"
            } else {
                "Waiting for an empty prompt…"
            });
        }
        None
    }
    pub(in crate::workspace_view::deck) fn wait_for_model(
        &mut self,
        key: Key,
        epoch: u64,
        text: &str,
        side_question: bool,
        resume: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(live) = self.pending.running.get_mut(&key) else {
            return false;
        };
        // A queued model change waits for the main turn. A /btw can
        // run immediately, except while bytes are actually being written.
        if side_question && live.flight.is_none() {
            live.held = None;
            return false;
        }
        if !live.busy() {
            live.failed = false;
            return false;
        }
        live.held = Some(Held {
            resume,
            text: text.into(),
            epoch,
            since: Instant::now(),
        });
        cx.notify();
        true
    }
    fn tick_setting(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.selection else { return };
        if self.handoff_tab().is_some() || self.pending.switches.inflight.contains(&key) {
            return;
        }
        let Some(live) = self.pending.running.get_mut(&key) else {
            return;
        };
        if live.hosted != self.thread.snapshot.hosted
            || self.thread.snapshot.working
            || self.thread.side_panel
            || self.thread.snapshot.gated
            || self.thread.terminal_blocked()
        {
            return;
        }
        if live.flight.is_some() || live.queue.is_empty() && live.held.is_none() {
            return;
        }
        let Some(pane) = live.tab.row.pane.upgrade() else {
            return;
        };
        let epoch = pane.input_epoch();
        let input = self.composer.switch_draft();
        let saved = self.composer.draft().and_then(|d| d.held_text());
        if saved.is_some() && input.is_none() {
            return;
        }
        if live.held.as_ref().is_some_and(|h| {
            h.epoch != epoch
                || h.since.elapsed() >= Duration::from_secs(600)
                || if h.resume {
                    self.thread.goal.paused() != Some(h.text.as_str())
                } else {
                    saved.or(input.as_deref()) != Some(h.text.as_str())
                }
        }) {
            live.held = None;
            cx.notify();
        }
        if live.held.is_none() && !input.is_some_and(|s| s.is_empty()) {
            return;
        }
        if !pane.can_switch_model(&live.agent) {
            return;
        }
        let Some(cmd) = live.queue.pop_front() else {
            if let Some(held) = live.held.take() {
                if held.resume {
                    self.resume_goal(cx);
                } else {
                    self.submit_held_prompt(cx);
                }
            }
            return;
        };
        let active = Arc::new(AtomicBool::new(true));
        live.flight = Some(active.clone());
        let agent = live.agent.clone();
        let job = active.clone();
        let target = self.hosted_target();
        let worker = crate::remote::runtime().spawn_blocking(move || {
            pane.send_model_setting(&agent, epoch, &cmd, &job, target.as_ref())
        });
        cx.spawn(async move |weak, cx| {
            let result = worker.await.unwrap_or(Err(Failure::Unconfirmed));
            let _ = weak.update(cx, |v, cx| {
                let Some(live) = v.pending.running.get_mut(&key) else {
                    return;
                };
                if !live
                    .flight
                    .as_ref()
                    .is_some_and(|x| Arc::ptr_eq(&active, x))
                {
                    return;
                }
                live.flight = None;
                match result {
                    Ok(sent) if active.load(Ordering::Acquire) => {
                        if let Some(held) = &mut live.held {
                            if held.epoch == epoch {
                                held.epoch = sent;
                            } else {
                                live.held = None;
                            }
                        }
                        live.confirm = Some(Instant::now());
                    }
                    _ => {
                        live.held = None;
                        live.queue.clear();
                        live.failed = true;
                        live.explicit = false;
                        live.align();
                    }
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_change(&mut self, pending: bool) {
        let l = self
            .pending
            .running
            .get_mut(&self.selection.unwrap())
            .unwrap();
        assert_eq!(l.agent.program, "claude");
        l.queue.clear();
        if pending {
            l.queue.push_back("/model sonnet".into())
        }
    }
    pub(in crate::workspace_view) fn sample_running(&mut self, cx: &mut Context<Self>) {
        let key = self.selection.unwrap();
        let live = self.pending.running.get_mut(&key).unwrap();
        assert_eq!(live.agent.program, "codex");
        assert_eq!(
            live.tab.row.pane.upgrade().unwrap().block_id.as_deref(),
            Some("block:focus")
        );
        live.requested = true;
        live.tab.catalog = Catalog::Ready(PRESETS.to_vec());
        live.tab.options.replace(sample(), live.tab.selected);
        live.tab.options.permissions = permissions::Launch::sample();
        live.align();
        cx.notify();
    }
    pub(in crate::workspace_view) fn running_state(
        &self,
    ) -> (String, Option<String>, bool, bool, bool) {
        let l = &self.pending.running[&self.selection.unwrap()];
        let (label, effort) = l.label();
        (label, effort, l.busy(), l.held.is_some(), l.failed)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unsupported_speed_resets_only_an_explicit_choice() {
        let models = sample();
        let mut picked = Some("priority".to_owned());
        reconcile_tier(&mut picked, &models[4]);
        assert_eq!(picked.as_deref(), Some("priority"));
        reconcile_tier(&mut picked, &models[5]);
        reconcile_tier(&mut picked, &models[4]);
        assert_eq!(picked.as_deref(), Some("default"));
        let mut automatic = None;
        reconcile_tier(&mut automatic, &models[5]);
        assert!(automatic.is_none());
    }

    /// What a remote host's server reads stands for what the screen does not say:
    /// Claude Code names neither its model nor its level there.
    #[test]
    fn a_servers_reading_is_named_as_the_models_are_and_keeps_its_level() {
        let preset = |id: &str| PRESETS.into_iter().find(|p| p.id == id).unwrap();
        let state = |model: &str, label: Option<&str>, effort: Option<&str>| {
            crate::terminal::transcript::composer::Snapshot {
                model: Some(model.into()),
                model_label: label.map(Into::into),
                effort: effort.map(Into::into),
                ..Default::default()
            }
        };
        let read = |id: &str, screen: &str, state: &_, models: &[Model]| {
            running(preset(id), screen, state, models, None).map(|r| (r.model, r.effort))
        };
        let claude = state("claude-opus-9-1", Some("Opus 9.1"), Some("xhigh"));
        assert_eq!(read("claude", "", &claude, &[]), Some(("Opus 9.1".into(), Some("xhigh".into()))));
        // The list's own name goes first, also for an id that `[1m]` was added to.
        let mut offered = Model::fallback(preset("claude"));
        (offered.id, offered.label) = ("claude-opus-9-1[1m]".into(), "Opus 9.1 (1M)".into());
        assert_eq!(read("claude", "", &claude, &[offered]).unwrap().0, "Opus 9.1 (1M)");
        // An older server names only the id.
        assert_eq!(read("claude", "", &state("claude-opus-9-1", None, None), &[]), Some(("claude-opus-9-1".into(), None)));
        // agy's line is the user's own; its server knows better once it names the level.
        let line = "─────────────\n> \n─────────────\nGemini Neon (High) | repo";
        assert_eq!(read("agy", line, &state("Gemini Neon", None, Some("xhigh")), &[]).unwrap().1.as_deref(), Some("xhigh"));
        assert_eq!(read("agy", line, &state("gemini-4-neon-xhigh", None, None), &[]).unwrap().1.as_deref(), Some("high"));
        // Codex's footer follows a switch at once.
        let codex = state("gpt-test", None, Some("low"));
        assert_eq!(read("codex", "› \n────\n GPT Test xhigh · ~/repo", &codex, &[]), Some(("GPT Test".into(), Some("xhigh".into()))));
        assert_eq!(read("codex", "", &codex, &[]), Some(("gpt-test".into(), Some("low".into()))));
    }

    #[test]
    fn model_names_are_only_read_under_the_last_input() {
        assert_eq!(
            footer("codex", "GPT bad high\n› \n────\n GPT Test xhigh · ~/repo"),
            Some(Reading {
                model: "GPT Test".into(),
                effort: Some("xhigh".into())
            })
        );
        assert_eq!(
            footer("traex", "❯\nFake Model low\n❯\n──────\nWorking…"),
            None
        );
        assert_eq!(footer("codex", "Model high"), None);
        assert_eq!(
            footer("cursor", "→\nGemini 4 · MAX · 12.1%    Run in Sandbox")
                .unwrap()
                .model,
            "Gemini 4"
        );
        assert_eq!(footer("cursor", "→\nanswer · maybe"), None);
        assert_eq!(
            footer(
                "agy",
                "─────────────\n> \n─────────────\nGemini Neon (High) | repo"
            )
            .unwrap()
            .effort
            .as_deref(),
            Some("high")
        );
    }
    #[test]
    fn commands_reconcile_by_agent_and_never_introduce_line_breaks() {
        assert_eq!(
            commands("codex", "test", Some("high"), false, true),
            ["/model test --reasoning=high"]
        );
        assert_eq!(
            commands("traex", "test", None, true, false),
            ["/model test"]
        );
        assert_eq!(
            commands("agy", "gemini", Some("medium"), true, false),
            ["/model gemini", "/effort medium"]
        );
        assert_eq!(
            commands("claude", "", Some("high"), true, false),
            ["/model default"]
        );
        assert_eq!(
            commands("claude", "opus", Some("low"), false, true),
            ["/effort low"]
        );
        for id in ["model\nx", "model\r", "--flag", "bad other", "a\x1b", ""] {
            assert!(commands("codex", id, Some("high"), true, false).is_empty());
        }
        assert!(commands("cursor", "test", None, true, false).is_empty());
    }
}
