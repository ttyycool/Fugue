//! A choice of another provider is a launch in the same tab. It never
//! queues a /model command, or sends the new prompt to the old process.
use super::*;
use crate::terminal::agent_prompt::{Agent, Failure};
use handoff_history::Segment;
use std::collections::HashMap;

pub(in crate::workspace_view::deck) struct Stage {
    id: Uuid,
    pub(super) tab: Tab,
    source: Agent,
    origin: Option<String>,
    carry: bool,
}
struct Arrival {
    from: Key,
    block: String,
    agent: Preset,
    history: Vec<Segment>,
    draft: Option<Draft>,
    since: Instant,
}
#[derive(Default)]
pub(in crate::workspace_view::deck) struct Switches {
    pub(in crate::workspace_view::deck) staged: Option<Stage>,
    pub(super) inflight: HashSet<Key>,
    arrivals: Vec<Arrival>,
    // A block.closed event can remove the selected row before the launch reply.
    // A deliberate selection always wins over this pending navigation.
    follow: Option<Key>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    frame: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    drafts: HashMap<Key, (Preset, Draft)>,
    pub(in crate::workspace_view::deck) history: HashMap<Key, Vec<Segment>>,
}
impl Preset {
    pub(super) fn short(self) -> &'static str {
        if self.id == "claude" {
            "Claude"
        } else {
            self.title.split(" (").next().unwrap_or(self.title)
        }
    }
}

fn default_title(agent: Preset, cwd: &str) -> String {
    let dir = cwd
        .trim()
        .trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("");
    if dir.is_empty() || dir.ends_with(':') || dir == "~" {
        agent.short().to_owned()
    } else {
        format!("{} · {dir}", agent.short())
    }
}

// Match DeckStore.renameDefaultTabLabel. Re-read the label after the launch: a
// rename made on another computer during CLI startup must survive the switch.
fn replacement_title(
    original: &str,
    window: &Value,
    block: &str,
    previous: Preset,
    next: Preset,
    cwd: &str,
) -> Option<String> {
    let label = original.trim();
    let blocks = window["blocks"].as_array()?;
    if blocks.len() != 1
        || blocks[0]["block_id"] != block
        || window["label"].as_str()?.trim() != label
    {
        return None;
    }
    let folder = blocks[0]["cwd"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap_or(cwd);
    if label != previous.short()
        && label != default_title(previous, cwd)
        && label != default_title(previous, folder)
    {
        return None;
    }
    Some(default_title(
        next,
        if cwd.is_empty() { folder } else { cwd },
    ))
}

fn same_tab(original: &Value, other: &Value) -> bool {
    ["session_id", "window_id"].iter().all(|&field| {
        original[field]
            .as_str()
            .is_some_and(|id| !id.is_empty() && other[field] == id)
    })
}
// Sending a handoff can end the current reply. It does not authorize
// ending a later turn, answering a gate, or replacing a different process.
#[derive(Clone, Copy, Default)]
struct SourceTurn {
    number: Option<u64>,
    working: bool,
}
impl SourceTurn {
    fn accepts(self, phase: Option<Phase>, number: Option<u64>) -> bool {
        self.number.is_none_or(|turn| Some(turn) == number)
            && phase != Some(Phase::Blocked)
            && (phase != Some(Phase::Working) || self.working && self.number.is_some())
    }
    fn matches(self, data: &Value) -> bool {
        let activity = &data["activity"];
        let phase = match activity["phase"].as_str() {
            Some("working") => Some(Phase::Working),
            Some("blocked" | "waiting_for_user") => Some(Phase::Blocked),
            Some("idle" | "done" | "error") | None => None,
            _ => return false,
        };
        self.accepts(phase, activity["turn"].as_u64())
    }
}
fn is_target(data: &Value, agent: Preset, block: &str) -> bool {
    let name = data["agent"]
        .as_str()
        .or_else(|| data["program_name"].as_str())
        .unwrap_or("");
    data["block_id"] == block
        && data["exited"].is_null()
        && crate::terminal::agent_prompt::commands::cli(&crate::program::normalize(name))
            == agent.id
}

struct Launch {
    pane: Arc<TerminalPane>,
    epoch: u64,
    turn: SourceTurn,
    client: Arc<FugueClient>,
    source: Agent,
    target: Preset,
    original_label: Option<(Preset, String)>,
    origin: Option<String>,
    params: Value,
}
impl Launch {
    fn current(&self) -> bool {
        self.pane.accepts_input()
            && self.pane.input_epoch() == self.epoch
            && self.pane.agent().as_ref() == Some(&self.source)
            && self
                .pane
                .agent_client()
                .is_some_and(|client| Arc::ptr_eq(&client, &self.client))
            && {
                let activity = self.pane.activity.lock().unwrap();
                self.turn.accepts(
                    activity.as_ref().map(|a| a.phase),
                    activity.as_ref().map(|a| a.turn),
                )
            }
    }
    fn same_source(&self, block: &str, data: &Value) -> bool {
        data["block_id"] == block && self.source.matches_handoff(data) && self.turn.matches(data)
    }
    async fn run(mut self) -> Result<Created, Failure> {
        use Failure::*;
        let block = self.pane.block_id.clone().ok_or(Changed)?;
        if self.params["prompt"].is_string() {
            let required = format!("agent_launch.{}_prompt.v1", self.target.id);
            if !self
                .client
                .settings_features()
                .await
                .is_ok_and(|f| f.contains(&required))
            {
                return Err(Handoff);
            }
        }
        let inspect = |id: &str| {
            self.client
                .call_rpc_async("block.inspect", json!({"block_id":id}))
        };
        let original = inspect(&block).await.map_err(|_| Changed)?;
        if !self.same_source(&block, &original) || !self.current() {
            return Err(Changed);
        }
        if let Some(id) = self.origin.as_ref() {
            let latest = self
                .client
                .call_rpc_async("block.transcript", json!({"block_id":block}))
                .await
                .map_err(|_| Changed)?;
            let snapshot = crate::terminal::transcript::composer::Snapshot::read(&latest);
            if snapshot.goal_thread.as_ref() != Some(id)
                || snapshot.gated
                || matches!(latest["activity"].as_str(), Some("waiting_for_user" | "blocked"))
                || snapshot.working && !self.turn.working
                || !self.current()
            {
                return Err(Changed);
            }
        }
        if let Some(path) = original["cwd"].as_str().filter(|s| !s.trim().is_empty()) {
            self.params["cwd"] = json!(path);
            self.params["require_cwd"] = json!(true);
        }
        self.params["target"] = json!({"kind":"split","block_id":block,"direction":"right"});
        // After dispatch, an ambiguous outcome must never trigger a second launch.
        let reply = self
            .client
            .call_rpc_async("agent.launch", self.params.take())
            .await
            .map_err(|_| Unconfirmed)?;
        let created = Created::read(&reply).ok_or(Unconfirmed)?;
        let out = created
            .block
            .as_deref()
            .filter(|id| *id != block && same_tab(&original, &reply))
            .ok_or(Unconfirmed)?;
        // agent.launch acknowledges a shell before the executable is running.
        // Keep the previous process and every sibling until the new CLI is observed.
        let replacement = loop {
            let next = inspect(out).await.map_err(|_| Unconfirmed)?;
            if !same_tab(&original, &next)
                || !next["exited"].is_null()
                || created.since.elapsed() > Duration::from_secs(20)
            {
                return Err(Unconfirmed);
            }
            if is_target(&next, self.target, out) {
                break next;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        };
        let old = inspect(&block).await.map_err(|_| Unconfirmed)?;
        if !self.current()
            || !self.same_source(&block, &old)
            || !same_tab(&original, &old)
            || old["activity"]["turn"] != original["activity"]["turn"]
            || ["pid", "foreground_group", "agent_resume_id"]
                .iter()
                .any(|&field| old[field] != original[field])
        {
            return Err(Unconfirmed);
        }
        // Updated servers recheck both ends while removing the old block.
        // Older servers still get all the client-side checks above.
        let mut close = json!({"block_id":block});
        if let Some(turn) = old["activity"]["turn"].as_u64() {
            close["handoff"] = json!({
                "window_id":old["window_id"], "session_id":old["session_id"],
                "pid":old["pid"], "foreground_group":old["foreground_group"],
                "program":old["agent"].as_str().unwrap_or_else(|| old["program_name"].as_str().unwrap_or("")),
                "turn":turn, "working":self.turn.working,
                "replacement":out,
                "target":replacement["agent"].as_str().unwrap_or_else(|| replacement["program_name"].as_str().unwrap_or("")),
            });
        }
        let closed = self
            .client
            .call_rpc_async("block.close", close)
            .await
            .map_err(|_| Unconfirmed)?;
        if closed["ok"] != true {
            return Err(Unconfirmed);
        }
        if let Some((previous, label)) = &self.original_label {
            let cwd = original["cwd"].as_str().unwrap_or("");
            if let Ok(session) = self
                .client
                .call_rpc_async("session.view", json!({"session_id":created.session}))
                .await
            {
                if let Some(window) = session["windows"]
                    .as_array()
                    .and_then(|windows| windows.iter().find(|w| w["window_id"] == created.window))
                {
                    if let Some(name) =
                        replacement_title(label, window, out, *previous, self.target, cwd)
                    {
                        let _ = self
                            .client
                            .call_rpc_async(
                                "window.rename",
                                json!({"window_id":created.window,"label":name}),
                            )
                            .await;
                    }
                }
            }
        }
        Ok(created)
    }
}

impl Agents {
    fn active_handoff(&self) -> Option<&Stage> {
        self.pending
            .switches
            .staged
            .as_ref()
            .filter(|s| Some(s.tab.row.key) == self.selection)
    }
    pub(in crate::workspace_view::deck) fn handoff_tab(&self) -> Option<&Tab> {
        self.active_handoff().map(|s| &s.tab)
    }
    pub(in crate::workspace_view::deck) fn cancel_handoff(
        &mut self,
        expected: Option<Uuid>,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(stage) = self.active_handoff() else {
            return false;
        };
        // Escape belongs to the handoff even while a launch is in flight.
        // Never forward it to the process that is about to be replaced.
        if expected.is_some_and(|id| id != stage.id)
            || self.pending.switches.inflight.contains(&stage.tab.row.key)
        {
            return true;
        }
        self.pending.switches.staged = None;
        if let Some(d) = self.composer.draft_mut() {
            d.failure = None;
        }
        cx.notify();
        true
    }
    pub(super) fn stage_handoff(&mut self, key: Key, m: &Model, cx: &mut Context<Self>) -> bool {
        let Some(live) = self.pending.running.get(&key) else {
            return false;
        };
        if self.selection != Some(key) || self.pending.switches.inflight.contains(&key) {
            return true;
        }
        let old = self.pending.switches.staged.take();
        if m.agent == live.tab.selected {
            if old.is_some() {
                if let Some(d) = self.composer.draft_mut() {
                    d.failure = None
                }
                cx.notify();
                if live.tab.options.picked.as_deref() == Some(m.key().as_str()) {
                    return true;
                }
            }
            return false;
        }
        let direct = self.thread.transcript_read
            && self.thread.messages.is_empty()
            && !self.thread.snapshot.working
            && !self.thread.snapshot.gated
            && !self.thread.terminal_blocked()
            && !self
                .current()
                .is_some_and(|r| matches!(r.phase, Some(Phase::Blocked | Phase::Working)));
        let id = Uuid::new_v4();
        let mut stage = old.unwrap_or_else(|| Stage {
            id,
            source: live.agent.clone(),
            origin: self.thread.snapshot.goal_thread.clone(),
            carry: !direct,
            tab: Tab {
                initial_draft: false,
                custom_title: None,
                row: live.tab.row.clone(),
                client: live.tab.client.clone(),
                session: None,
                host_name: None,
                selected: live.tab.selected,
                options: live.tab.options.clone(),
                catalog: live.tab.catalog.clone(),
                status: Status::Ready,
            },
        });
        let Some(index) = stage.tab.options.models.iter().position(|a| a.key() == m.key()) else {
            return true;
        };
        stage.id = id;
        let t = &mut stage.tab;
        t.options.pending = None;
        t.options.choose(index, t.selected == m.agent);
        t.selected = m.agent;
        t.row.icon = m.agent.icon();
        self.pending.switches.staged = Some(stage);
        if let Some(d) = self.composer.draft_mut() {
            d.failure = None
        }
        if direct {
            self.hide_models(cx);
            self.send_handoff(true, cx);
        }
        cx.notify();
        true
    }

    pub(in crate::workspace_view::deck) fn send_handoff(
        &mut self,
        empty: bool,
        cx: &mut Context<Self>,
    ) {
        let Some(s) = self.pending.switches.staged.as_ref() else {
            return;
        };
        let stage_id = s.id;
        let t = &s.tab;
        let key = t.row.key;
        if self.selection != Some(key) || self.pending.switches.inflight.contains(&key) {
            return;
        }
        let Some(d) = self.composer.draft() else {
            return;
        };
        if d.pending || d.line.composition_id().is_some() {
            return;
        }
        let source = s.source.clone();
        let target = t.selected;
        let Some(row) = self.current().cloned() else {
            return;
        };
        let Some(pane) = row.pane.upgrade() else {
            return;
        };
        let turn = {
            let activity = pane.activity.lock().unwrap();
            SourceTurn {
                number: activity.as_ref().map(|a| a.turn),
                working: !empty && (self.thread.snapshot.working || row.phase == Some(Phase::Working)),
            }
        };
        if self.thread.snapshot.gated
            || self.thread.terminal_blocked()
            || self.thread.side_panel
            || row.phase == Some(Phase::Blocked)
            || empty && (self.thread.snapshot.working || row.phase == Some(Phase::Working))
            || pane.agent().as_ref() != Some(&source)
            || s.origin.is_some() && s.origin != self.thread.snapshot.goal_thread
        {
            self.composer.draft_mut().unwrap().failure = Some(Failure::Changed);
            cx.notify();
            return;
        }
        let Some(client) = t.target() else {
            self.composer.draft_mut().unwrap().failure = Some(Failure::Handoff);
            cx.notify();
            return;
        };
        let previous = self.pending.running[&key].tab.selected;
        let sent = if empty { None } else { self.composer.handoff_prompt() };
        let request_text = sent.as_ref().map_or("", |s| s.prompt.as_str());
        if !empty && request_text.trim().is_empty() {
            return;
        }
        let state = &self.thread.snapshot;
        let prompt = if !empty && s.carry {
            handoff_history::summary(
                request_text,
                previous.short(),
                &row.title,
                state.conversation_id.as_deref(),
                state.source_path.as_deref(),
                self.current_turns(),
            )
        } else {
            request_text.to_owned()
        };
        if prompt.chars().count() > 32000 {
            self.composer.draft_mut().unwrap().failure = Some(Failure::TooLong);
            cx.notify();
            return;
        }
        let mut history = self
            .pending
            .switches
            .history
            .get(&key)
            .cloned()
            .unwrap_or_default();
        handoff_history::append(
            &mut history,
            self.current_turns(),
            previous.short(),
            target.short(),
        );
        let mut params = request(target, None, "", &prompt);
        t.options.apply(target, &mut params);
        let original_label = row
            .window
            .read(cx)
            .ok()
            .and_then(|owner| owner.sessions.iter().find(|s| s.id == row.session))
            .and_then(|session| {
                session
                    .tabs
                    .iter()
                    .find(|t| t.id == row.tab && t.pane_ids().len() == 1)
            })
            .and_then(|tab| tab.label.clone())
            .filter(|label| {
                label.trim() == previous.short()
                    || label.trim() == default_title(previous, &row.directory)
            })
            .map(|label| (previous, label));
        let launch = Launch {
            original_label,
            epoch: pane.input_epoch(),
            turn,
            pane,
            source: source.clone(),
            client: client.clone(),
            target,
            params,
            origin: state.goal_thread.clone(),
        };
        let images = self.composer.pending_images();
        self.pending.switches.inflight.insert(key);
        self.pending.switches.follow = Some(key);
        let draft = self.composer.draft_mut().unwrap();
        draft.failure = None;
        draft.pending = true;
        self.composer.blur();
        cx.notify();
        let job = crate::remote::runtime().spawn(async move {
            if !empty
                && !crate::remote::runtime()
                    .spawn_blocking(move || images.prepare(false))
                    .await
                    .unwrap_or(false)
            {
                return Err(Failure::Attachment);
            }
            launch.run().await
        });
        cx.spawn(async move |weak, cx| {
            let result = job.await.unwrap_or(Err(Failure::Unconfirmed));
            let _ = weak.update(cx, |v, cx| {
                v.pending.switches.inflight.remove(&key);
                if result.is_err() && v.pending.switches.follow == Some(key) {
                    v.pending.switches.follow = None
                }
                let done = result.as_ref().map(|_| ()).map_err(|e| *e);
                let draft = v.composer.finish_handoff(key, source, done, sent);
                if let Ok(created) = result {
                    if v.active_handoff().is_some_and(|s| s.id == stage_id) {
                        v.pending.switches.staged = None;
                    }
                    v.launches.remember(key.host, &created.window, created.block.as_deref());
                    v.pending.switches.arrivals.push(Arrival {
                        from: key,
                        agent: target,
                        history,
                        draft,
                        block: created.block.unwrap(),
                        since: Instant::now(),
                    });
                    let _ = row.window.update(cx, |owner, _, cx| {
                        owner
                            .structures
                            .reattach(&client, &created.session, &owner.sessions);
                        cx.notify()
                    });
                }
                v.sync(cx);
                cx.notify()
            });
        })
        .detach();
    }

    pub(in crate::workspace_view::deck) fn leave_handoff(&mut self) {
        if self.current().is_some() {
            self.pending.switches.follow = None;
        }
    }
    pub(in crate::workspace_view::deck) fn merge_handoffs(&mut self, rows: &[Row]) -> Option<Key> {
        let switches = &mut self.pending.switches;
        switches
            .history
            .retain(|key, _| rows.iter().any(|r| r.key == *key));
        switches
            .drafts
            .retain(|key, _| rows.iter().any(|r| r.key == *key));
        let mut follow = None;
        for arrival in std::mem::take(&mut switches.arrivals) {
            let dest = rows.iter().find(|r| {
                r.key.host == arrival.from.host
                    && r.pane
                        .upgrade()
                        .is_some_and(|p| p.block_id.as_ref() == Some(&arrival.block))
            });
            if let Some(row) = dest {
                if !arrival.history.is_empty() {
                    switches.history.insert(row.key, arrival.history);
                }
                if let Some(d) = arrival.draft {
                    switches.drafts.insert(row.key, (arrival.agent, d));
                }
                if switches.follow == Some(arrival.from) || self.selection == Some(row.key) {
                    if switches.follow == Some(arrival.from) {
                        switches.follow = None
                    }
                    follow = Some(row.key);
                    self.thread = Conversation::default();
                    self.revision = None;
                }
            } else if arrival.since.elapsed() < Duration::from_secs(90) {
                switches.arrivals.push(arrival)
            } else if switches.follow == Some(arrival.from) {
                switches.follow = None
            }
        }
        follow
    }
    pub(in crate::workspace_view::deck) fn bind_handoff(&mut self, pane: &TerminalPane) {
        let Some(key) = self.selection else { return };
        if let Some((target, _)) = self.pending.switches.drafts.get(&key) {
            if pane.agent().is_some_and(|a| {
                crate::terminal::agent_prompt::commands::cli(&a.program) == target.id
            }) {
                let (_, draft) = self.pending.switches.drafts.remove(&key).unwrap();
                self.composer.adopt_handoff(draft);
            }
        }
        if self.thread.messages.is_empty() && self.pending.switches.history.contains_key(&key) {
            let messages = self.with_carried_history(vec![]);
            self.thread.timeline.update(&[], &messages);
            self.thread.messages = messages;
            self.thread.follow_latest();
        }
    }
}

fn tint(agent: Preset, p: Palette) -> Hsla {
    let (light, dark) = match agent.id {
        "claude" => (0xc75c24, 0xe88f57),
        "codex" => (0x148f69, 0x30c796),
        "trae" => (0x2470e6, 0x61a3ff),
        "agy" | "antigravity" => (0x7d47d6, 0xb385fa),
        "cursor" => (0x474740, 0xccccc2),
        _ => return p.accent(),
    };
    rgb(if p.canvas.l < 0.5 { dark } else { light }).into()
}

impl Agents {
    pub(in crate::workspace_view::deck) fn handoff_divider(
        &self,
        width: f32,
        p: Palette,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let stage = self.active_handoff()?;
        let id = stage.id;
        let t = &stage.tab;
        if self.thread.transcript_read && self.thread.messages.is_empty() {
            return None;
        }
        let key = t.row.key;
        let live = self.pending.running.get(&key)?;
        let src = live.tab.selected;
        let zh = self.language.is_chinese();
        let on = stage.carry;
        let disabled = self.pending.switches.inflight.contains(&key);
        let line = || div().h(px(1.)).flex_1().bg(p.card_border());
        let tag = |agent: Preset, name: String, strong: bool| {
            div()
                .flex()
                .items_center()
                .gap(px(6.))
                .min_w_0()
                .child(inline_icon_at(agent.icon(), self.theme.dark, 13.))
                .child(
                    div()
                        .min_w_0()
                        .max_w(px(138.))
                        .truncate()
                        .text_color(tint(agent, p))
                        .when(strong, |s| s.font_weight(FontWeight::SEMIBOLD))
                        .child(name),
                )
        };
        let checkbox = div()
            .id(gpui::ElementId::Name(format!("handoff-summary-{id}").into()))
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(3.5))
            .text_color(if on { p.muted } else { p.tertiary() })
            .text_size(px(10.8))
            .child(
                div()
                    .size(px(11.))
                    .rounded(px(2.))
                    .border_1()
                    .border_color(if on { p.accent() } else { p.tertiary() })
                    .when(on, |s| {
                        s.bg(p.accent()).child(
                            gpui::canvas(
                                |_, _, _| (),
                                move |b, _, w, _| {
                                    let pt = |x, y| b.origin + gpui::point(px(x), px(y));
                                    let mut path = gpui::PathBuilder::stroke(px(1.2));
                                    path.move_to(pt(1., 4.));
                                    path.line_to(pt(3.8, 7.));
                                    path.line_to(pt(8., 2.));
                                    if let Ok(path) = path.build() {
                                        w.paint_path(path, rgb(0xffffff))
                                    }
                                },
                            )
                            .size_full(),
                        )
                    }),
            )
            .child(if zh {
                "携带摘要"
            } else {
                "Include summary"
            })
            .when(!disabled, |s| {
                s.cursor_pointer()
                    .hover(move |s| s.text_color(p.accent()))
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if v.selection != Some(key) || v.pending.switches.inflight.contains(&key) {
                            return;
                        }
                        if let Some(s) = v
                            .pending
                            .switches
                            .staged
                            .as_mut()
                            .filter(|s| s.id == id)
                        {
                            s.carry = !s.carry;
                            cx.notify()
                        }
                    }))
            });
        let theme = self.theme;
        let help = if zh {
            format!("取消切换，继续使用当前 {} 会话", src.short())
        } else {
            format!("Cancel switch and continue the current {} session", src.short())
        };
        let cancel = div()
            .id(gpui::ElementId::Name(format!("handoff-cancel-{id}").into()))
            .size(px(16.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .bg(p.hover)
            .child(sized_glyph("close-pane", p.tertiary(), false, 12.))
            .when(!disabled, |s| {
                s.cursor_pointer()
                    .hover(move |s| s.bg(p.ink.opacity(0.13)))
                    .tooltip(move |_, cx| crate::workspace_view::update_notice::detail(help.clone(), theme, cx))
                    .on_click(cx.listener(move |v, _, _, cx| {
                        v.cancel_handoff(Some(id), cx);
                    }))
            });
        let pill = div()
            .relative()
            .flex()
            .items_center()
            .gap(px(6.))
            .h(px(26.))
            .max_w(px(width - 16.))
            .px(px(10.))
            .rounded_full()
            .bg(p.card())
            .border_1()
            .border_color(p.card_border())
            .text_color(p.tertiary())
            .text_size(px(11.))
            .line_height(px(14.))
            .font_weight(FontWeight::MEDIUM)
            .child(div().text_color(p.accent()).child("⇄"))
            .when(width > 440., |s| {
                s.child(div().flex_shrink_0().child(if zh {
                    "上下文交接"
                } else {
                    "Context handoff"
                }))
            })
            .child(tag(src, live.label().0, false))
            .child("→")
            .child(tag(
                t.selected,
                t.options
                    .selected(t.selected)
                    .map(|m| m.label.clone())
                    .unwrap_or_else(|| t.selected.short().into()),
                true,
            ))
            .child("·")
            .child(checkbox)
            .child(cancel)
            .when(disabled, |s| s.opacity(0.56));
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let pill = {
            let frame = self.pending.switches.frame.clone();
            pill.child(
                gpui::canvas(|_, _, _| (), move |bounds, _, _, _| frame.set(Some(bounds)))
                    .absolute()
                    .inset_0(),
            )
        };
        Some(
            div()
                .w(px(width))
                .h(px(26.))
                .mb(px(8.))
                .flex_shrink_0()
                .flex()
                .items_center()
                .gap(px(8.))
                .child(line())
                .child(pill)
                .child(line())
                .into_any_element(),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn has_live_switch_model(&self, id: &str) -> bool {
        self.model_tab().is_some_and(|t| {
            t.options
                .models
                .iter()
                .any(|m| m.agent.id == "claude" && m.id == id)
        })
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn switch_state(&self) -> Option<(bool, f32, f32)> {
        let stage = self.pending.switches.staged.as_ref()?;
        let bounds = self.pending.switches.frame.get()?;
        Some((stage.carry, bounds.right().into(), bounds.center().y.into()))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn switch_sample(&mut self, mode: u8, cx: &mut Context<Self>) {
        let key = self.selection.unwrap();
        assert_eq!(
            self.current()
                .unwrap()
                .pane
                .upgrade()
                .unwrap()
                .block_id
                .as_deref(),
            Some("block:focus")
        );
        let mut messages = vec![
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::User,
                text: "Check the corner radius.".into(),
            },
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::Assistant(None),
                text: "The window keeps its outline while moving.".into(),
            },
        ];
        if mode == 2 {
            let mut history = vec![];
            handoff_history::append(&mut history, &messages, "Codex", "Claude Code");
            self.pending.switches.history.insert(key, history);
            messages=vec![Message {id:String::new(),images:Vec::new(),role:Role::User,text:"[Context handoff from Codex: Working tree]\nUser: Check the corner radius.\n\n[Current request]\nContinue with the title bar.".into()}];
        } else {
            self.pending.switches.history.remove(&key);
            if mode == 0 {
                messages.clear()
            }
        }
        self.thread.transcript_read = mode != 0;
        let shown = self.with_carried_history(messages);
        self.thread.timeline.update(&self.thread.messages, &shown);
        self.thread.messages = shown;
        cx.notify()
    }
}

#[cfg(any(test, all(windows, debug_assertions, feature = "visual-tests")))]
async fn peer(wire: &mut tokio::io::DuplexStream, mode: &str) -> Value {
    use fugue_protocol::{Frame, FrameKind};
    let mut answer = Value::Null;
    let mut original = json!({"block_id":"block:focus","session_id":"session:test","window_id":"window:test","program_name":"codex","foreground_group":0,"cwd":"C:/work","pid":100});
    if matches!(mode, "working" | "new-turn" | "gate" | "ended") {
        original["activity"] = json!({"phase":"working","turn":7});
    }
    let mut progress = 0;
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(3), Frame::read_from(&mut *wire))
            .await
            .expect("handoff RPC did not arrive")
            .unwrap()
            .unwrap();
        assert_ne!(frame.kind, FrameKind::PtyInput);
        if frame.kind != FrameKind::RpcRequest {
            continue;
        }
        let req: Value = serde_json::from_slice(&frame.payload).unwrap();
        let params = &req["params"];
        let method = req["method"].as_str().unwrap();
        if method == "server.version" {
            let reply = json!({"id":req["id"],"ok":true,"result":{"features":["agent_launch.claude_prompt.v1"]}});
            Frame::json(FrameKind::RpcResponse, frame.stream_id, &reply)
                .unwrap()
                .write_to(&mut *wire)
                .await
                .unwrap();
            continue;
        }
        let (result, last) = match (progress, method) {
            (0, "block.inspect") => {
                assert_eq!(params["block_id"], "block:focus");
                (original.clone(), false)
            }
            (1, "agent.launch") => {
                assert_eq!(
                    params["target"],
                    json!({"kind":"split","block_id":"block:focus","direction":"right"})
                );
                assert_eq!(params["agent"], "claude");
                assert_eq!(params["cwd"], "C:/work");
                answer = params.clone();
                let mut new = original.clone();
                new["block_id"] = json!("block:new");
                if mode == "wrong-window" {
                    new["window_id"] = json!("window:other")
                }
                (new, matches!(mode, "failed" | "wrong-window"))
            }
            (2, "block.inspect") => {
                assert_eq!(params["block_id"], "block:new");
                let mut data = original.clone();
                data["block_id"] = json!("block:new");
                data["agent"] = json!("claude");
                (data, false)
            }
            (3, "block.inspect") => {
                assert_eq!(params["block_id"], "block:focus");
                match mode {
                    "changed" => original["pid"] = json!(4321),
                    "new-turn" => original["activity"]["turn"] = json!(8),
                    "gate" => original["activity"]["phase"] = json!("blocked"),
                    "ended" => original["activity"]["phase"] = json!("done"),
                    _ => {}
                }
                (original.clone(), matches!(mode, "changed" | "new-turn" | "gate"))
            }
            (4, "block.close") => {
                assert_eq!(params["block_id"], "block:focus");
                if matches!(mode, "working" | "ended") {
                    assert_eq!(params["handoff"]["turn"], 7);
                    assert_eq!(params["handoff"]["working"], true);
                    assert_eq!(params["handoff"]["replacement"], "block:new");
                    assert_eq!(params["handoff"]["target"], "claude");
                }
                (json!({"ok":true}), true)
            }
            (_, other) => panic!("unexpected request {other} at stage {progress}"),
        };
        let response = if last && mode == "failed" {
            json!({"id":req["id"],"ok":false,"error":"fixture unavailable"})
        } else {
            json!({"id":req["id"],"ok":true,"result":result})
        };
        Frame::json(FrameKind::RpcResponse, frame.stream_id, &response)
            .unwrap()
            .write_to(&mut *wire)
            .await
            .unwrap();
        if last {
            return answer;
        }
        progress += 1;
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn failed_switch(wire: &mut tokio::io::DuplexStream) -> Value {
        crate::remote::runtime().block_on(peer(wire, "failed"))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rename_only_default_labels_and_only_on_the_replacement_tab() {
        let mut w = json!({"label":"Codex · Meridian","blocks":[{"block_id":"b","cwd":"C:/work/Meridian"}]});
        let renamed = |s: &str, w: &Value| {
            replacement_title(s, w, "b", PRESETS[1], PRESETS[0], r"C:\work\Meridian\")
        };
        assert_eq!(
            renamed("Codex · Meridian", &w).as_deref(),
            Some("Claude · Meridian")
        );
        w["label"] = json!("Roadmap");
        assert!(renamed("Roadmap", &w).is_none());
        assert!(renamed("Codex · Meridian", &w).is_none());
        w["label"] = json!("Codex");
        assert_eq!(renamed("Codex", &w).as_deref(), Some("Claude · Meridian"));
        w["blocks"]
            .as_array_mut()
            .unwrap()
            .push(json!({"block_id":"sibling"}));
        assert!(renamed("Codex", &w).is_none());
        assert_eq!(default_title(PRESETS[1], r"C:\"), "Codex");
        assert_eq!(default_title(PRESETS[0], "/work/状态/"), "Claude · 状态");
    }
    #[test]
    fn an_idle_switch_cannot_stop_a_turn_that_started_later() {
        let turn = SourceTurn { number: Some(4), working: false };
        assert!(turn.accepts(Some(Phase::Done), Some(4)));
        assert!(!turn.accepts(Some(Phase::Working), Some(4)));
        assert!(!turn.accepts(Some(Phase::Blocked), Some(4)));
        assert!(!turn.accepts(Some(Phase::Idle), Some(5)));
        assert!(!turn.accepts(None, None));
        assert!(!SourceTurn::default().accepts(Some(Phase::Working), None));
    }

    #[test]
    fn replace_only_after_new_cli_confirmation_on_same_host_and_tab() {
        for mode in ["ok", "changed", "wrong-window", "failed", "empty", "working", "new-turn", "gate", "ended"] {
            let (pane, mut wire) = TerminalPane::fixture_focus();
            let client = pane.agent_client().unwrap();
            let turn = if matches!(mode, "working" | "new-turn" | "gate" | "ended") {
                let mut activity = fugue_protocol::BlockActivity::idle(0);
                activity.phase = Phase::Working;
                activity.turn = 7;
                *pane.activity.lock().unwrap() = Some(activity);
                SourceTurn { number: Some(7), working: true }
            } else {
                SourceTurn::default()
            };
            let params = request(
                PRESETS[0],
                None,
                "",
                if mode == "empty" { "" } else { "go" },
            );
            let launch = Launch {
                epoch: pane.input_epoch(),
                turn,
                source: pane.agent().unwrap(),
                target: PRESETS[0],
                original_label: None,
                origin: None,
                client,
                pane,
                params,
            };
            let task = crate::remote::runtime().spawn(launch.run());
            crate::remote::runtime().block_on(async {
                let sent = peer(&mut wire, mode).await;
                assert_eq!(sent["prompt"].is_null(), mode == "empty");
                let result = task.await.unwrap();
                if matches!(mode, "ok" | "empty" | "working" | "ended") {
                    assert_eq!(result.unwrap().block.as_deref(), Some("block:new"));
                } else {
                    assert!(matches!(result, Err(Failure::Unconfirmed)));
                }
            })
        }
    }
}
